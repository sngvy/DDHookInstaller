#!/bin/bash
# Главное меню: только при интерактивном запуске без аргументов.
if [[ $# == 0 && -t 0 ]]; then
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'DDHookInstaller' 'Выпуск и продление сертификатов DuckDNS' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    else
        printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'DDHookInstaller' 'Выпуск и продление сертификатов DuckDNS' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
    fi
    printf '%s\n' '  1. Установить / обновить' '  2. Удалить / очистить данные установщика' '  0. Выход'
    read -r -p 'Выберите действие [0–2]: ' _ui_action || exit 1
    case "$_ui_action" in 1) ;; 2) set -- --uninstall ;; 0) exit 0 ;; *) printf '[ERROR] Неверный выбор.\n' >&2; exit 2 ;; esac
    unset _ui_action
fi
# DuckDNS Wildcard Hook: DNS-01, безопасное обновление lineage и автопродление.
set -u
set -o pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077
BOLD='\033[1m'; B_CYAN='\033[1;36m'; B_GREEN='\033[1;32m'; B_YELLOW='\033[1;33m'; B_RED='\033[1;31m'; NC='\033[0m'
if [[ ! -t 1 || ${TERM:-dumb} == dumb || -n ${NO_COLOR+x} ]]; then
    BOLD=''; B_CYAN=''; B_GREEN=''; B_YELLOW=''; B_RED=''; NC=''
fi
info(){ printf '%b\n' "${B_CYAN}[INFO]${NC} $*"; }
ok(){ printf '%b\n' "${B_GREEN}[OK]${NC} $*"; }
warn(){ printf '%b\n' "${B_YELLOW}[WARN]${NC} $*" >&2; }
die(){ printf '%b\n' "${B_RED}[ERROR]${NC} $*" >&2; exit 1; }
LE=/etc/letsencrypt
CRED_DIR=$LE/duckdns
BACKUP_ROOT=/var/backups/duckdns-wildcard
VENV=/opt/duckdns-certbot
UNIT_DIR=/etc/systemd/system
STAGING_WORK=''
BACKUP_DIR=''
CB=''; KIND=''; CREATED_VENV=0
ask_yes(){ local a; read -r -p "$1 [y/N]: " a || return 1; [[ $a =~ ^[Yy]$ ]]; }
valid_domain(){ [[ $1 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.duckdns\.org$ ]]; }
valid_name(){ [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,200}$ ]]; }
valid_unit(){ [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.@:-]*\.service$ ]]; }
# Только доверенные каталоги и обычные файлы. Ссылки на live/*.pem обрабатывает Certbot.
trusted_dir(){
    local p=$1 owner mode
    [[ -d $p && ! -L $p ]] || return 1
    owner=$(stat -c %u -- "$p") && mode=$(stat -c %a -- "$p") || return 1
    [[ $owner == 0 ]] && (( (8#$mode & 0022) == 0 ))
}
private_dir(){
    local p=$1
    [[ ! -L $p ]] || return 1
    if [[ ! -e $p ]]; then mkdir -m 700 -- "$p" || return 1; fi
    trusted_dir "$p" && chmod 700 -- "$p"
}
safe_file(){
    local p=$1 owner mode links
    [[ ! -L $p ]] || return 1
    [[ -e $p ]] || return 0
    [[ -f $p ]] || return 1
    owner=$(stat -c %u -- "$p") && mode=$(stat -c %a -- "$p") && links=$(stat -c %h -- "$p") || return 1
    [[ $owner == 0 && $links == 1 ]] && (( (8#$mode & 0022) == 0 ))
}
atomic_install(){
    local source=$1 dest=$2 mode=$3 tmp
    trusted_dir "$(dirname -- "$dest")" && safe_file "$dest" || return 1
    tmp=$(mktemp "${dest}.tmp.XXXXXXXX") || return 1
    if ! install -m "$mode" -- "$source" "$tmp" || ! mv -fT -- "$tmp" "$dest"; then rm -f -- "$tmp"; return 1; fi
}
backup_file(){
    local p=$1 name=$2
    [[ -e $p || -L $p ]] || return 0
    safe_file "$p" && cp -a -- "$p" "$BACKUP_DIR/$name"
}
cleanup(){
    local rc=$?
    [[ -z $STAGING_WORK ]] || rm -rf -- "$STAGING_WORK"
    if ((rc!=0)) && [[ -n $BACKUP_DIR ]]; then warn "Операция завершилась с ошибкой. Резервные копии: $BACKUP_DIR"; fi
}
read_value(){ # Не исполняем INI/renewal как shell-код.
    awk -v key="$2" ' { sub(/\r$/, ""); p=index($0,"="); if(!p) next; k=substr($0,1,p-1); gsub(/^[ \t]+|[ \t]+$/,"",k); if(k==key){v=substr($0,p+1);gsub(/^[ \t]+|[ \t]+$/,"",v);print v;exit}}' "$1"
}
cert_sans(){
    openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | \
        awk 'NR>1 {gsub(/^[ \t]+|[ \t]+$/,"",$0); n=split($0,a,",");for(i=1;i<=n;i++){gsub(/^[ \t]+|[ \t]+$/,"",a[i]); if(a[i] ~ /^DNS:/){sub(/^DNS:/,"",a[i]);print tolower(a[i])} else if(a[i]!="") print "!UNSUPPORTED!" a[i]}}' | sort -u
}
verify_cert(){
    local d=$1 cert=$2 priv=$3 sans pub1 pub2
    [[ -r $cert && -r $priv ]] || return 1
    sans=$(cert_sans "$cert") || return 1
    [[ $sans == "$(printf '%s\n' "$d" "*.$d" | sort -u)" ]] || return 1
    openssl x509 -in "$cert" -noout -checkend 0 >/dev/null || return 1
    local fingerprint fullfingerprint fullchain="$(dirname -- "$cert")/fullchain.pem"
    fingerprint=$(openssl x509 -in "$cert" -noout -fingerprint -sha256) || return 1
    fullfingerprint=$(openssl x509 -in "$fullchain" -noout -fingerprint -sha256) || return 1
    [[ $fingerprint == "$fullfingerprint" ]] || return 1
    pub1=$(openssl x509 -in "$cert" -noout -pubkey | openssl pkey -pubin -outform DER | sha256sum) || return 1
    pub2=$(openssl pkey -in "$priv" -passin pass: -pubout -outform DER | sha256sum) || return 1
    [[ -n $pub1 && $pub1 == "$pub2" ]]
}
cb(){ timeout --signal=TERM --kill-after=30s 20m "$CB" "$@"; }
# Сценарий оригинального установщика: реальный выпуск, не более трёх попыток.
issue_certificate(){
    local attempt
    for attempt in 1 2 3; do
        info "Попытка $attempt из 3..."
        if cb certonly --server https://acme-v02.api.letsencrypt.org/directory \
            --force-renewal "$@" -d "$FULL_DOMAIN" -d "*.$FULL_DOMAIN"; then
            return 0
        fi
        if ((attempt<3)); then
            warn 'Ошибка при выпуске. Повтор через 10 секунд...'
            sleep 10 || return 1
        fi
    done
    return 1
}
has_plugin(){ local o; o=$(cb plugins 2>&1) || return 1; grep -Eq '^\*?[[:space:]]*dns-duckdns([[:space:]]|$)' <<< "$o"; }
apt_install(){ DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -- "$@"; }
find_certbot(){
    local p r
    # Явный путь позволяет выбрать уже существующее venv, не подменяя /usr/bin.
    if [[ -n ${CERTBOT_BIN:-} ]]; then
        p=$CERTBOT_BIN; [[ $p == /* && -x $p ]] || die 'CERTBOT_BIN должен быть абсолютным путём к исполняемому Certbot.'
    else
        p=$(command -v certbot || true)
        if [[ -z $p && -x $VENV/bin/certbot && -f $VENV/pyvenv.cfg ]]; then p=$VENV/bin/certbot; fi
    fi
    if [[ -z $p ]]; then
        [[ ! -e $VENV && ! -L $VENV ]] || die "Найден незавершённый или неизвестный venv $VENV. Проверьте вручную."
        # Не начинаем вторую установку поверх оставшихся lineage.
        if compgen -G "$LE/renewal/*.conf" >/dev/null; then die 'Есть действующие lineage, но Certbot не найден. Сначала восстановите прежний Certbot.'; fi
        ask_yes 'Certbot не найден. Установить Certbot и плагин в отдельное venv?' || die 'Установка отменена.'
        apt_install python3-venv ca-certificates || die 'Не удалось установить зависимости venv.'
        trusted_dir /opt || die 'Небезопасный каталог /opt.'
        python3 -m venv "$VENV" || die "Не удалось создать $VENV."
        CREATED_VENV=1
        printf '%s\n' 'Managed by DDHookInstaller' > "$VENV/.ddhook-managed" || die 'Не удалось отметить выделенное окружение.'
        "$VENV/bin/pip" install --disable-pip-version-check 'certbot>=2.3' certbot-dns-duckdns || die 'Не удалось установить совместимую пару Certbot/плагин в venv.'
        p=$VENV/bin/certbot
    fi
    [[ $p =~ ^/[A-Za-z0-9_./-]+$ ]] || die 'Необычный путь к Certbot; требуется ручная настройка.'
    r=$(readlink -f -- "$p") || die 'Не удалось разрешить путь Certbot.'
    if [[ $p == /snap/bin/certbot || $r == /usr/bin/snap ]]; then
        CB=/snap/bin/certbot; KIND=snap
    elif [[ -f $(dirname -- "$p")/../pyvenv.cfg ]]; then
        CB=$p; KIND=venv
    elif [[ -f $(dirname -- "$r")/../pyvenv.cfg ]]; then
        CB=$r; KIND=venv
    elif [[ $r == /usr/bin/certbot ]] && dpkg-query -W -f='${Status}' certbot 2>/dev/null | grep -qx 'install ok installed'; then
        CB=$r; KIND=apt
    else CB=$p; KIND=other; fi
    cb --version || die 'Certbot не запускается.'
    if ! has_plugin; then
        case $KIND in
            snap)
                ask_yes 'Установить и подключить сторонний Snap-плагин certbot-dns-duckdns?' || die 'Плагин не установлен.'
                snap set certbot trust-plugin-with-root=ok || die 'Не удалось разрешить Snap-плагины.'
                snap list certbot-dns-duckdns >/dev/null 2>&1 || snap install certbot-dns-duckdns || die 'Не удалось установить Snap-плагин.'
                snap connect certbot:plugin certbot-dns-duckdns || die 'Не удалось подключить Snap-плагин.' ;;
            apt)
                # Не смешиваем системный Certbot с pip; не заменяем backend других сертификатов.
                DEBIAN_FRONTEND=noninteractive apt-get update -qq || die 'Ошибка обновления APT.'
                local candidate
                candidate=$(apt-cache policy python3-certbot-dns-duckdns | awk '/Candidate:/{print $2;exit}') || die 'Не удалось проверить пакет.'
                [[ -n $candidate && $candidate != '(none)' ]] || die 'Для системного Certbot нет APT-плагина. Нужна отдельная согласованная миграция Certbot и планировщика на Snap/venv. Действующие сертификаты не изменены.'
                ask_yes 'Установить APT-плагин python3-certbot-dns-duckdns?' || die 'Плагин не установлен.'
                DEBIAN_FRONTEND=noninteractive apt-get install -y python3-certbot-dns-duckdns || die 'Ошибка установки APT-плагина.' ;;
            venv)
                local pipbin="$(dirname -- "$CB")/pip"
                [[ -x $pipbin ]] || die 'В существующем venv нет pip.'
                local version
                version=$(cb --version 2>&1 | awk '/^certbot [0-9]/{print $2;exit}') || die 'Не удалось определить версию Certbot.'
                [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+([A-Za-z0-9.+-]*)$ ]] || die 'Неизвестная версия Certbot.'
                ask_yes 'Установить плагин в существующее venv без обновления версии Certbot?' || die 'Плагин не установлен.'
                "$pipbin" install --disable-pip-version-check "certbot==$version" certbot-dns-duckdns || die 'Не удалось подобрать совместимый плагин.' ;;
            *) die 'Неизвестный способ установки Certbot; не буду менять его окружение. Установите совместимый плагин тем же способом.' ;;
        esac
    fi
    has_plugin || die "Плагин dns-duckdns не обнаружен в $CB."
    ok "Certbot: $CB ($KIND); dns-duckdns обнаружен."
}
# Определяем расписания до изменения сертификата; неизвестные механизмы не удаляем.
read_root_cron(){
    local out=$1 error=$2
    if crontab -l > "$out" 2> "$error"; then return 0; fi
    if grep -qi 'no crontab for' "$error"; then : > "$out"; return 0; fi
    return 1
}
legacy_cron_line(){ [[ $1 =~ ^[[:space:]]*0[[:space:]]+0,12[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+certbot[[:space:]]+renew[[:space:]]+--quiet[[:space:]]*$ ]]; }
scan_schedulers(){
    local t s status exec line f
    MATCH_TIMER=''; DISABLED_TIMER=''; UNKNOWN_SCHEDULE=0; FOREIGN_TIMER=0; ROOT_LEGACY=0; ROOT_RENEW=0; CRON_MATCH=0
    for t in certbot.timer snap.certbot.renew.timer "$TIMER"; do
        status=$(systemctl show -p LoadState --value "$t" 2>/dev/null || true)
        [[ $status == loaded ]] || continue
        s=${t%.timer}.service
        exec=$(systemctl show -p ExecStart --value "$s" 2>/dev/null || true)
        if [[ $t == snap.certbot.renew.timer && $KIND == snap && $exec == *certbot.renew* ]] ||
           [[ $t != snap.certbot.renew.timer && $exec == *"$CB"* && $exec == *renew* ]]; then
            if systemctl is-active --quiet "$t" && systemctl is-enabled --quiet "$t"; then
                if [[ -n $MATCH_TIMER && $MATCH_TIMER != "$t" ]]; then UNKNOWN_SCHEDULE=1; fi
                MATCH_TIMER=$t
            elif systemctl is-active --quiet "$t" || systemctl is-enabled --quiet "$t"; then DISABLED_TIMER=$t
            else [[ -n $DISABLED_TIMER ]] || DISABLED_TIMER=$t; fi
        elif systemctl is-active --quiet "$t" || systemctl is-enabled --quiet "$t"; then
            warn "Обнаружен планировщик другого Certbot: $t"; UNKNOWN_SCHEDULE=1; FOREIGN_TIMER=1
        fi
    done
    if command -v crontab >/dev/null; then
        read_root_cron "$STAGING_WORK/root.cron" "$STAGING_WORK/cron.err" || die 'Не удалось прочитать crontab root.'
        while IFS= read -r line; do
            [[ $line =~ ^[[:space:]]*# || -z $line ]] && continue
            if [[ $line =~ certbot.*[[:space:]]renew([[:space:]]|$) ]]; then
                ROOT_RENEW=$((ROOT_RENEW+1))
                if legacy_cron_line "$line"; then
                    ROOT_LEGACY=$((ROOT_LEGACY+1))
                    # Исходное задание использует bare certbot. Подтверждаем только системный APT путь.
                    [[ $KIND != apt ]] || CRON_MATCH=1
                else UNKNOWN_SCHEDULE=1; fi
            fi
        done < "$STAGING_WORK/root.cron"
        if ((ROOT_RENEW>0)) && ! systemctl is-active --quiet cron.service; then CRON_MATCH=0; UNKNOWN_SCHEDULE=1; fi
    fi
    for f in /etc/crontab /etc/cron.d/*; do
        [[ -f $f ]] || continue
        # Штатный Debian /etc/cron.d/certbot не запускает Certbot под systemd.
        if [[ $f == /etc/cron.d/certbot ]] && grep -qF '! -d /run/systemd/system' "$f" && [[ -d /run/systemd/system ]]; then continue; fi
        if grep -Ev '^[[:space:]]*(#|$)' "$f" | grep -Eq 'certbot.*[[:space:]]renew([[:space:]]|$)'; then
            warn "Найдено дополнительное задание: $f"; UNKNOWN_SCHEDULE=1
        fi
    done
}
setup_scheduler(){
    scan_schedulers
    if [[ -n $MATCH_TIMER ]]; then
        ok "Автопродление уже включено: $MATCH_TIMER."
        if ((ROOT_LEGACY>0)); then
            if ask_yes 'Удалить только точное старое задание «0 0,12 * * * certbot renew --quiet»?'; then
                local line
                cp -- "$STAGING_WORK/root.cron" "$BACKUP_DIR/root.crontab" || die 'Не удалось сохранить crontab.'
                : > "$STAGING_WORK/new.cron"
                while IFS= read -r line || [[ -n $line ]]; do legacy_cron_line "$line" || printf '%s\n' "$line" >> "$STAGING_WORK/new.cron"; done < "$STAGING_WORK/root.cron"
                read_root_cron "$STAGING_WORK/check.cron" "$STAGING_WORK/cron.err" && cmp -s "$STAGING_WORK/check.cron" "$STAGING_WORK/root.cron" || die 'Crontab изменился параллельно; оставляю его без изменений.'
                crontab "$STAGING_WORK/new.cron" || die 'Не удалось обновить crontab.'
                if ! read_root_cron "$STAGING_WORK/check.cron" "$STAGING_WORK/cron.err" || ! cmp -s "$STAGING_WORK/check.cron" "$STAGING_WORK/new.cron"; then
                    crontab "$BACKUP_DIR/root.crontab" || warn 'Не удалось восстановить crontab автоматически.'
                    die 'Проверка crontab не пройдена.'
                fi
                ok 'Старые дубли удалены; прочие задания сохранены.'
            fi
        fi
        scan_schedulers
        if ((UNKNOWN_SCHEDULE || ROOT_RENEW)); then warn 'Остались другие/неоднозначные задания Certbot; не изменены. Проверьте отсутствие дублей.'; fi
        return 0
    fi
    if ((CRON_MATCH==1 && UNKNOWN_SCHEDULE==0)); then ok 'Существующее автопродление через cron сохранено.'; return 0; fi
    if ((UNKNOWN_SCHEDULE || ROOT_RENEW)); then warn 'Найдено непроверенное расписание Certbot. Новое не создаю, чтобы не было дублей.'; return 2; fi
    ask_yes 'Включить автоматическое продление сертификата?' || { warn 'Автопродление не включено по вашему выбору.'; return 0; }
    if [[ -n $DISABLED_TIMER ]]; then
        systemctl enable --now "$DISABLED_TIMER" || die 'Не удалось включить существующий таймер.'
        systemctl is-enabled --quiet "$DISABLED_TIMER" && systemctl is-active --quiet "$DISABLED_TIMER" || die 'Таймер не подтверждён.'
        ok "Автопродление: $DISABLED_TIMER."; return 0
    fi
    local svc=${TIMER%.timer}.service target
    for target in "$UNIT_DIR/$svc" "$UNIT_DIR/$TIMER"; do
        [[ ! -e $target && ! -L $target ]] || die "Неизвестный существующий юнит: $target."
    done
    cat > "$STAGING_WORK/service" <<EOF
[Unit]
Description=Renew DuckDNS certificate $CERT_NAME
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$CB renew --quiet --cert-name $CERT_NAME
TimeoutStartSec=20min
EOF
    cat > "$STAGING_WORK/timer" <<EOF
[Unit]
Description=Renew DuckDNS certificate $CERT_NAME twice daily
[Timer]
OnCalendar=*-*-* 00,12:00:00
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
    # Верификация с правильными именами файлов и разрешением связанных юнитов.
    cp "$STAGING_WORK/service" "$STAGING_WORK/$svc" && cp "$STAGING_WORK/timer" "$STAGING_WORK/$TIMER" || die 'Не удалось подготовить юниты.'
    systemd-analyze verify "$STAGING_WORK/$svc" "$STAGING_WORK/$TIMER" || die 'Проверка юнитов systemd не пройдена.'
    if ! atomic_install "$STAGING_WORK/service" "$UNIT_DIR/$svc" 0644 || ! atomic_install "$STAGING_WORK/timer" "$UNIT_DIR/$TIMER" 0644 ||
       ! systemctl daemon-reload || ! systemctl enable --now "$TIMER" || ! systemctl is-enabled --quiet "$TIMER" || ! systemctl is-active --quiet "$TIMER"; then
        systemctl disable --now "$TIMER" >/dev/null 2>&1 || :
        rm -f -- "$UNIT_DIR/$svc" "$UNIT_DIR/$TIMER"
        systemctl daemon-reload || :
        die 'Не удалось создать/включить таймер. Выполнен откат его файлов.'
    fi
    ok "Автопродление: $TIMER."
}
configure_hook(){
    local unit action can state raw
    local -a entries=() units=()
    HOOK="$LE/renewal-hooks/deploy/duckdns-${CERT_NAME}.sh"
    if [[ -e $HOOK || -L $HOOK ]]; then
        safe_file "$HOOK" && grep -Fxq '# Managed by DuckDNS Wildcard Hook' "$HOOK" || die 'Небезопасный или посторонний существующий deploy-hook; не перезаписываю.'
        if ! ask_yes 'Найден существующий deploy-hook этого сертификата. Изменить его?'; then ok 'Существующий deploy-hook сохранён.'; return 0; fi
    elif ! ask_yes 'Настроить применение нового сертификата через systemd deploy-hook?'; then return 0; fi
    info 'Укажите службы, например nginx caddy haproxy x-ui. Пустая строка сохраняет существующий hook.'
    read -r -p 'Службы через пробел: ' raw || die 'Ввод прерван.'
    [[ -n $raw ]] || return 0
    read -ra units <<< "$raw"
    local -A seen=()
    for unit in "${units[@]}"; do
        [[ $unit == *.service ]] || unit+=.service
        valid_unit "$unit" || die "Некорректное имя службы: $unit"
        [[ -z ${seen[$unit]+x} ]] || continue; seen[$unit]=1
        state=$(systemctl show -p LoadState --value "$unit") || die "Не удалось проверить $unit."
        [[ $state == loaded ]] || die "Служба $unit не найдена."
        can=$(systemctl show -p CanReload --value "$unit") || die "Не удалось проверить $unit."
        if [[ $can == yes ]]; then action=reload
        else
            warn "$unit не поддерживает reload. Restart может разорвать соединения."
            ask_yes "Разрешить restart для $unit после продления?" || continue
            action=restart
        fi
        entries+=("$action $unit")
    done
    ((${#entries[@]})) || { warn 'Ни одной службы не выбрано.'; return 0; }
    for raw in "$LE/renewal-hooks" "$LE/renewal-hooks/deploy"; do
        if [[ ! -e $raw ]]; then mkdir -m 700 -- "$raw" || die 'Не удалось создать каталог hooks.'; fi
        trusted_dir "$raw" || die "Небезопасный каталог $raw."
    done
    backup_file "$HOOK" deploy-hook.sh || die 'Не удалось сохранить предыдущий hook.'
    {
        printf '#!/bin/bash\n# Managed by DuckDNS Wildcard Hook\nset -u\n'
        printf 'lineage=${RENEWED_LINEAGE:-}\n'
        printf '[[ ${lineage%%/} == %q ]] || exit 0\n' "$LE/live/$CERT_NAME"
        printf 'rc=0\n'
        for raw in "${entries[@]}"; do
            read -r action unit <<< "$raw"
            printf 'if systemctl is-active --quiet %q; then\n  systemctl %q %q || { logger -t duckdns-deploy %q; rc=1; }\nfi\n' "$unit" "$action" "$unit" "Ошибка $action $unit"
        done
        printf 'exit "$rc"\n'
    } > "$STAGING_WORK/hook"
    # Проверяем синтаксис до установки; hook выполняется только для своего lineage.
    bash -n "$STAGING_WORK/hook" && atomic_install "$STAGING_WORK/hook" "$HOOK" 0700 || die 'Не удалось установить deploy-hook.'
    ok "Deploy-hook установлен: $HOOK."
    if ((CERT_CHANGED)); then
        if ask_yes 'Применить только что выпущенный сертификат к выбранным службам сейчас?'; then
            RENEWED_LINEAGE="$LE/live/$CERT_NAME" RENEWED_DOMAINS="$FULL_DOMAIN *.$FULL_DOMAIN" "$HOOK" || die 'Сертификат выпущен, но применение к службам завершилось ошибкой.'
        fi
    fi
}
no_mount_tree(){ local p=$1; [[ -r /proc/self/mountinfo ]] && awk -v p="$p" '$5==p || index($5,p "/")==1 {found=1} END{exit found?1:0}' /proc/self/mountinfo; }

# Certbot owns issued lineages and their renewal dependencies.
# Uninstall must never delete, revoke, overwrite or stop renewal of an existing lineage.
lineage_present(){
    local name=$1 p
    for p in "$LE/renewal/$name.conf" "$LE/live/$name" "$LE/archive/$name"; do
        [[ ! -e $p && ! -L $p ]] || return 0
    done
    return 1
}
purge_install_copies(){
    local p
    for p in "$@"; do
        trusted_dir "$p" && no_mount_tree "$p" || die "Небезопасная копия $p"
    done
    for p in "$@"; do
        trusted_dir "$p" && no_mount_tree "$p" && rm -rf --one-file-system -- "$p" || die "Не удалена копия $p"
    done
}
uninstall_hook() (
    local name=${1:-} f p svc timer hook answer exec_line bin fragment dropins
    local timer_enabled=0 timer_active=0 service_active=0 uninstall_committed=0
    local -a owned_files=() copies=()
    shopt -s nullglob
    for p in "$LE" "$LE/renewal" "$LE/live" "$LE/archive" "$LE/renewal-hooks" "$LE/renewal-hooks/deploy" "$BACKUP_ROOT" "$UNIT_DIR"; do
        [[ ! -e $p && ! -L $p ]] || trusted_dir "$p" || die "Небезопасный каталог $p"
    done
    if [[ -z $name ]]; then
        info 'Существующие сертификаты DuckDNS защищены от удаления:'
        for f in "$LE"/renewal/*.conf; do
            safe_file "$f" || die "Небезопасный renewal-файл $f"
            [[ $(read_value "$f" authenticator) != dns-duckdns ]] || printf '  %s\n' "$(basename "$f" .conf)"
        done
        info 'Можно также указать имя отсутствующего сертификата для очистки оставшихся hook/служб.'
        read -r -p 'Точное имя сертификата (lineage): ' name || die 'Ввод прерван.'
    fi
    valid_name "$name" || die 'Некорректное имя сертификата.'
    timer="duckdns-certbot-$name.timer"; svc="duckdns-certbot-$name.service"
    hook="$LE/renewal-hooks/deploy/duckdns-$name.sh"
    for p in "$BACKUP_ROOT/$name."????????; do
        [[ -e $p || -L $p ]] || continue
        trusted_dir "$p" && no_mount_tree "$p" || die "Небезопасная копия $p"
        copies+=("$p")
    done
    # Даже одного из трёх путей (включая оборванную ссылку) достаточно для защиты.
    if lineage_present "$name"; then
        info "Сертификат $name или его файлы существуют. Сертификат, ключи, renewal, токены, hook, службы и расписание продления сохраняются."
        if ((${#copies[@]}==0)); then
            ok 'Собственных временных копий нет. Сертификат и продление не изменены.'
            return 0
        fi
        warn 'Будут удалены только временные резервные копии установщика выбранного lineage.'
        read -r -p "Для подтверждения введите CLEAN $name: " answer || die 'Ввод прерван.'
        [[ $answer == "CLEAN $name" ]] || { info 'Очистка отменена.'; return 0; }
        purge_install_copies "${copies[@]}"
        rmdir "$BACKUP_ROOT" 2>/dev/null || :
        ok 'Временные копии удалены. Сертификат и продление не изменены.'
        return 0
    fi

    # Если lineage отсутствует, допускается удаление только его подтверждённых осиротевших файлов.
    # Общие Certbot, venv, токены и чужие задания не изменяются даже в этом режиме.
    for p in "$hook" "$UNIT_DIR/$timer" "$UNIT_DIR/$svc"; do safe_file "$p" || die "Небезопасный файл $p"; done
    if [[ -f $hook ]]; then
        grep -Fxq '# Managed by DuckDNS Wildcard Hook' "$hook" && grep -Fq "$LE/live/$name" "$hook" || die 'Посторонний deploy-hook.'
        owned_files+=("$hook")
    fi
    if [[ -f $UNIT_DIR/$svc ]]; then
        exec_line=$(sed -n 's/^ExecStart=//p' "$UNIT_DIR/$svc")
        [[ $exec_line == *" renew --quiet --cert-name $name" ]] || die 'Не подтверждена собственная служба.'
        bin=${exec_line% renew --quiet --cert-name $name}
        [[ $bin =~ ^/[A-Za-z0-9_./-]+$ && $bin != *[[:space:]]* ]] || die 'Неизвестный Certbot в службе.'
        grep -Fxq "Description=Renew DuckDNS certificate $name" "$UNIT_DIR/$svc" || die 'Неизвестная служба.'
        owned_files+=("$UNIT_DIR/$svc")
    fi
    if [[ -f $UNIT_DIR/$timer ]]; then
        grep -Fxq "Description=Renew DuckDNS certificate $name twice daily" "$UNIT_DIR/$timer" && grep -Fxq 'OnCalendar=*-*-* 00,12:00:00' "$UNIT_DIR/$timer" || die 'Неизвестный таймер.'
        owned_files+=("$UNIT_DIR/$timer")
    fi
    if ((${#owned_files[@]}==0 && ${#copies[@]}==0)); then
        ok 'Осиротевшие файлы и временные копии не найдены. Сертификаты не изменены.'
        return 0
    fi
    warn "Lineage $name отсутствует. Удаляются только подтверждённые осиротевшие hook/юниты и временные копии."
    read -r -p "Для подтверждения введите CLEAN $name: " answer || die 'Ввод прерван.'
    [[ $answer == "CLEAN $name" ]] || { info 'Очистка отменена.'; return 0; }
    ! lineage_present "$name" || die 'Lineage появился параллельно; удаление остановлено.'
    if ((${#owned_files[@]}==0)); then
        purge_install_copies "${copies[@]}"
        rmdir "$BACKUP_ROOT" 2>/dev/null || :
        ok 'Временные копии удалены. Сертификаты не изменены.'
        return 0
    fi
    for p in "$timer" "$svc"; do
        fragment=$(systemctl show -p FragmentPath --value "$p") || die "Не удалось проверить $p"
        dropins=$(systemctl show -p DropInPaths --value "$p") || die "Не удалось проверить drop-in $p"
        [[ -z $dropins && ( -z $fragment || $fragment == "$UNIT_DIR/$p" ) ]] || die "Сторонняя конфигурация $p"
    done
    private_dir "$BACKUP_ROOT" || die 'Небезопасный каталог копий.'
    BACKUP_DIR=$(mktemp -d "$BACKUP_ROOT/$name.XXXXXXXX") || die 'Не удалось создать копию.'
    for p in "${owned_files[@]}"; do backup_file "$p" "${p##*/}" || die "Не удалось сохранить $p"; done
    systemctl is-enabled --quiet "$timer" && timer_enabled=1 || :
    systemctl is-active --quiet "$timer" && timer_active=1 || :
    systemctl is-active --quiet "$svc" && service_active=1 || :
    rollback_uninstall(){
        local rc=$? p f
        trap - EXIT INT TERM
        if ((rc!=0 && uninstall_committed==0)); then
            warn "Очистка не завершена. Копии: $BACKUP_DIR"
            for p in "${owned_files[@]}"; do
                f="$BACKUP_DIR/${p##*/}"
                if [[ ! -e $p && ! -L $p && -f $f ]]; then
                    trusted_dir "$(dirname "$p")" && safe_file "$p" && cp -a -- "$f" "$p" || warn "Не восстановлен $p"
                fi
            done
            systemctl daemon-reload || warn 'Не выполнен daemon-reload.'
            ((timer_enabled==0)) || systemctl enable "$timer" || warn 'Не восстановлен автозапуск таймера.'
            ((timer_active==0)) || systemctl start "$timer" || warn 'Не восстановлен таймер.'
            ((service_active==0)) || systemctl start --no-block "$svc" || warn 'Не восстановлена служба.'
        fi
        exit "$rc"
    }
    trap rollback_uninstall EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
    ! lineage_present "$name" || die 'Lineage появился параллельно; удаление остановлено.'
    if [[ -f $UNIT_DIR/$timer ]]; then systemctl disable --now "$timer" || die 'Не удалось отключить таймер.'; fi
    if [[ -f $UNIT_DIR/$svc ]]; then systemctl stop "$svc" || die 'Не удалось остановить продление.'; fi
    ! lineage_present "$name" || die 'Lineage появился параллельно; удаление остановлено.'
    for p in "${owned_files[@]}"; do
        ! lineage_present "$name" || die 'Lineage появился параллельно; удаление остановлено.'
        safe_file "$p" && cmp -s "$p" "$BACKUP_DIR/${p##*/}" && rm -- "$p" || die "Не удалён $p"
    done
    systemctl daemon-reload || die 'Не удалось перечитать systemd.'
    for p in "$timer" "$svc"; do
        if systemctl is-active --quiet "$p" || systemctl is-enabled --quiet "$p"; then die "Остался активный юнит $p"; fi
    done
    ! lineage_present "$name" || die 'Lineage появился параллельно; удаление остановлено.'
    uninstall_committed=1
    # Удаление текущего снимка разрешено только после успешной очистки.
    for p in "${copies[@]}"; do purge_install_copies "$p"; done
    trusted_dir "$BACKUP_DIR" && no_mount_tree "$BACKUP_DIR" && rm -rf --one-file-system -- "$BACKUP_DIR" || die 'Не удалён текущий снимок.'
    rmdir "$BACKUP_ROOT" 2>/dev/null || :
    BACKUP_DIR=''
    ok 'Осиротевшие ресурсы удалены. Сертификаты, ключи, токены и общие компоненты Certbot не изменены.'
)

main(){
    [[ $EUID == 0 ]] || die 'Запустите от имени root.'
    local cmd f d a san existing=0 old_cred='' old_token='' input='' token='' old_server='' email='' cert_before='' cert_after='' rc=0
    local -a matches=() domains=() opts=() account=()
    if [[ $# == 0 ]] && ! command -v openssl >/dev/null; then
        info 'Установка OpenSSL...'
        apt_install openssl || die 'Не удалось установить OpenSSL.'
    fi
    for cmd in flock timeout openssl systemctl systemd-analyze awk stat mktemp sha256sum sort cmp install readlink; do command -v "$cmd" >/dev/null || die "Не найдена команда $cmd."; done
    [[ -d /run/systemd/system ]] || die 'Требуется работающий systemd.'
    exec 9>/run/lock/duckdns-wildcard.lock || die 'Не удалось открыть блокировку.'
    flock -n 9 || die 'Другой экземпляр установщика уже работает.'
    STAGING_WORK=$(mktemp -d) || die 'Не удалось создать временный каталог.'
    trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
    if [[ ${1:-} == --uninstall ]]; then [[ $# -le 2 ]] || die 'Лишние аргументы.'; uninstall_hook "${2:-}"; return $?; fi
    [[ $# == 0 ]] || die 'Использование: DDHookInstaller.sh [--uninstall [ИМЯ_СЕРТИФИКАТА]]'
    # Экран установки.
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'DDHookInstaller' 'Выпуск и продление сертификатов DuckDNS' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    else
        printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'DDHookInstaller' 'Выпуск и продление сертификатов DuckDNS' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
    fi
    shopt -s nullglob
    if [[ -e $LE || -L $LE ]]; then trusted_dir "$LE" || die 'Небезопасный каталог Certbot.'; fi
    for f in "$LE/renewal" "$LE/live" "$LE/archive"; do
        if [[ -e $f || -L $f ]]; then trusted_dir "$f" || die "Небезопасный каталог $f."; fi
    done
    # Подсказка домена при однозначной предыдущей установке.
    for f in "$LE"/renewal/*.conf; do
        d=${f##*/}; d=${d%.conf}; d=${d%-[0-9][0-9][0-9][0-9]}
        valid_domain "$d" && domains+=("$d")
    done
    d=$(printf '%s\n' "${domains[@]}" | sort -u)
    [[ $d != *$'\n'* ]] || d=''
    read -r -p "Введите домен DuckDNS${d:+ (Enter — $d)}: " FULL_DOMAIN || die 'Ввод прерван.'
    FULL_DOMAIN=${FULL_DOMAIN:-$d}; FULL_DOMAIN=${FULL_DOMAIN,,}; FULL_DOMAIN=${FULL_DOMAIN%.}
    valid_domain "$FULL_DOMAIN" || die 'Ожидается имя вида domain.duckdns.org, без URL, wildcard или вложенных поддоменов.'
    CERT_NAME=$FULL_DOMAIN
    for f in "$LE"/renewal/*.conf; do
        a=${f##*/}; a=${a%.conf}; valid_name "$a" || continue
        [[ -r $LE/live/$a/cert.pem ]] || continue
        san=$(cert_sans "$LE/live/$a/cert.pem") || continue
        if grep -Fxq -- "$FULL_DOMAIN" <<< "$san" || grep -Fxq -- "*.$FULL_DOMAIN" <<< "$san"; then matches+=("$a"); fi
    done
    if ((${#matches[@]}==1)); then CERT_NAME=${matches[0]}
    elif ((${#matches[@]}>1)); then
        info "Найдены несколько lineage: ${matches[*]}"
        read -r -p 'Укажите точное имя существующего сертификата: ' CERT_NAME || die 'Ввод прерван.'
        local found=0; for a in "${matches[@]}"; do [[ $a != "$CERT_NAME" ]] || found=1; done
        ((found)) || die 'Неизвестный lineage.'
        warn 'Несколько сертификатов используют один DuckDNS TXT. Не запускайте их валидацию одновременно на разных VPS.'
    fi
    valid_name "$CERT_NAME" || die 'Некорректное имя сертификата.'
    RENEWAL_FILE="$LE/renewal/$CERT_NAME.conf"
    CERT_PATH="$LE/live/$CERT_NAME/cert.pem"; KEY_PATH="$LE/live/$CERT_NAME/privkey.pem"
    TIMER="duckdns-certbot-${CERT_NAME}.timer"
    if [[ -e $RENEWAL_FILE || -L $RENEWAL_FILE ]]; then
        safe_file "$RENEWAL_FILE" || die 'Небезопасный renewal-конфиг.'
        existing=1
        san=$(cert_sans "$CERT_PATH") || die 'Не удалось прочитать существующий сертификат.'
        if [[ $san != "$(printf '%s\n' "$FULL_DOMAIN" "*.$FULL_DOMAIN" | sort -u)" ]]; then
            if [[ $san == "$FULL_DOMAIN" || $san == "*.$FULL_DOMAIN" ]]; then
                ask_yes "Добавить недостающее имя в существующий сертификат $CERT_NAME (один перевыпуск)?" || die 'Изменение SAN отменено.'
            else die 'Существующий сертификат содержит другие SAN; не буду удалять их или менять его состав автоматически.'; fi
        fi
        old_cred=$(read_value "$RENEWAL_FILE" dns_duckdns_credentials)
        old_server=$(read_value "$RENEWAL_FILE" server)
        [[ -z $old_server || $old_server == https://acme-v02.api.letsencrypt.org/directory ]] || die 'Существующий lineage использует другой ACME-сервер. Автоматически CA не меняю.'
        if [[ -n $old_cred && $old_cred == /* && -f $old_cred ]] && safe_file "$old_cred"; then old_token=$(read_value "$old_cred" dns_duckdns_token); fi
        info "Использую существующий lineage: $CERT_NAME."
        if grep -Eq '^[[:space:]]*(pre_hook|post_hook|renew_hook|deploy_hook)[[:space:]]*=' "$RENEWAL_FILE"; then
            warn 'Существующие pre/post/deploy hooks сохраняются; Certbot может вызвать их при выпуске.'
        fi
    elif [[ -e $LE/live/$CERT_NAME || -L $LE/live/$CERT_NAME || -e $LE/archive/$CERT_NAME || -L $LE/archive/$CERT_NAME ]]; then die 'Есть файлы lineage без renewal-конфигурации. Не создаю дубликат.'; fi
    if [[ -z $old_token && $existing == 1 && -f $LE/duckdns.ini ]] && safe_file "$LE/duckdns.ini"; then
        if ask_yes 'Использовать токен из старого общего duckdns.ini (только прочитать, не менять)?'; then old_token=$(read_value "$LE/duckdns.ini" dns_duckdns_token); fi
    fi
    read -r -s -p "DuckDNS Token${old_token:+ (Enter — сохранить текущий)}: " input || die 'Ввод прерван.'; printf '\n'
    token=${input:-$old_token}; unset input
    [[ $token =~ ^[A-Za-z0-9_-]{16,128}$ ]] || die 'Некорректный токен DuckDNS.'
    warn 'DuckDNS допускает один TXT на домен. Не запускайте выпуск/продление этого домена одновременно на других VPS.'
    find_certbot
    # certbot plugins на новой установке может уже создать каталог LE.
    if [[ ! -e $LE ]]; then mkdir -m 755 -- "$LE" || die 'Не удалось создать каталог Certbot.'; fi
    trusted_dir "$LE" && private_dir "$CRED_DIR" || die 'Небезопасный каталог учётных данных.'
    if [[ ! -e $BACKUP_ROOT ]]; then mkdir -m 700 -- "$BACKUP_ROOT" || die 'Не удалось создать каталог резервных копий.'; fi
    private_dir "$BACKUP_ROOT" || die 'Небезопасный каталог резервных копий.'
    BACKUP_DIR=$(mktemp -d "$BACKUP_ROOT/${CERT_NAME}.XXXXXXXX") || die 'Не удалось создать резервную копию.'
    backup_file "$RENEWAL_FILE" renewal.conf || die 'Не удалось сохранить renewal-конфиг.'
    if ((existing)); then
        # Копируем содержимое только выбранного lineage; общую конфигурацию не трогаем.
        for f in cert.pem chain.pem fullchain.pem privkey.pem; do
            cp -L -- "$LE/live/$CERT_NAME/$f" "$BACKUP_DIR/$f" || die "Не удалось сохранить $f."
            chmod 600 "$BACKUP_DIR/$f" || die 'Не удалось защитить резервную копию.'
        done
        cert_before=$(sha256sum "$CERT_PATH" | awk '{print $1}') || die 'Не удалось прочитать сертификат.'
    fi
    scan_schedulers
    ((FOREIGN_TIMER==0)) || die 'Активный/включённый планировщик использует другой Certbot. Сначала согласуйте его с выбранным backend; сертификат не изменён.'
    if [[ -z $MATCH_TIMER && $UNKNOWN_SCHEDULE == 1 ]]; then
        warn 'Есть непроверенный планировщик. После выпуска автопродление может потребовать ручной настройки.'
        ask_yes 'Продолжить, не изменяя чужие расписания?' || die 'Операция отменена.'
    fi
    # Не перезаписываем даже собственный файл, пока старый lineage может на него ссылаться.
    printf 'dns_duckdns_token = %s\n' "$token" > "$STAGING_WORK/credentials" || die 'Не удалось подготовить токен.'
    CRED_FILE=''
    for f in "$CRED_DIR/$FULL_DOMAIN.ini" "$CRED_DIR/$FULL_DOMAIN."*.ini; do
        [[ -f $f ]] && safe_file "$f" || continue
        if cmp -s -- "$f" "$STAGING_WORK/credentials"; then CRED_FILE=$f; break; fi
    done
    if [[ -z $CRED_FILE ]]; then
        CRED_FILE="$CRED_DIR/$FULL_DOMAIN.ini"
        if [[ -e $CRED_FILE || -L $CRED_FILE ]]; then
            CRED_FILE=$(mktemp "$CRED_DIR/$FULL_DOMAIN.XXXXXXXX.ini") || die 'Не удалось выделить файл токена.'
        fi
        atomic_install "$STAGING_WORK/credentials" "$CRED_FILE" 0600 || die 'Не удалось сохранить токен.'
    else chmod 600 -- "$CRED_FILE" || die 'Не удалось защитить токен.'; fi
    unset token old_token
    rm -f -- "$STAGING_WORK/credentials"
    opts=(--non-interactive --cert-name "$CERT_NAME" --authenticator dns-duckdns --preferred-challenges dns --dns-duckdns-credentials "$CRED_FILE" --dns-duckdns-propagation-seconds 120)
    # При новой установке сохраняем возможность указать email. Для прежнего
    # lineage используем существующий ACME-аккаунт и исходные параметры регистрации.
    account=(--agree-tos --register-unsafely-without-email)
    if ((existing==0)); then
        read -r -p 'Email для уведомлений ACME (Enter — без email): ' email || die 'Ввод прерван.'
        if [[ -n $email ]]; then
            [[ $email =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die 'Некорректный email.'
            account=(--agree-tos --email "$email")
        fi
    fi
    info 'Реальный выпуск сертификата (до трёх попыток, без staging).'
    warn "Принудительный выпуск выполняется при каждом запуске установщика и учитывается в лимитах Let's Encrypt."
    issue_certificate "${opts[@]}" "${account[@]}" || die 'Не удалось выпустить сертификат после 3 попыток.'
    CERT_CHANGED=1
    verify_cert "$FULL_DOMAIN" "$CERT_PATH" "$KEY_PATH" || die 'Проверка SAN, срока действия или соответствия приватного ключа не пройдена.'
    safe_file "$RENEWAL_FILE" || die 'Не удалось подтвердить renewal-конфигурацию.'
    [[ $(read_value "$RENEWAL_FILE" authenticator) == dns-duckdns && $(read_value "$RENEWAL_FILE" dns_duckdns_credentials) == "$CRED_FILE" && $(read_value "$RENEWAL_FILE" dns_duckdns_propagation_seconds) == 120 ]] || die 'Certbot не сохранил ожидаемые параметры продления.'
    cert_after=$(sha256sum "$CERT_PATH" | awk '{print $1}') || die 'Не удалось проверить сертификат.'
    [[ $cert_after == "$cert_before" ]] || CERT_CHANGED=1
    ok "Сертификат проверен: $CERT_NAME (SAN, срок, приватный ключ, renewal)."
    configure_hook
    setup_scheduler || rc=$?
    if ((rc)); then die 'Сертификат настроен, но автопродление не подтверждено. Проверьте существующие расписания.'; fi
    printf '%b\n' "${B_GREEN}${BOLD}DuckDNS Wildcard Hook настроен.${NC}"
    info "Сертификат: $LE/live/$CERT_NAME/fullchain.pem"
    info "Приватный ключ: $KEY_PATH"
    info "Certbot: $CB"
    rm -rf --one-file-system -- "$BACKUP_DIR" || die 'Не удалось удалить временную копию миграции.'
    BACKUP_DIR=''
    printf 'Проверка сертификата: %q certificates --cert-name %q\n' "$CB" "$CERT_NAME"
}
main "$@"
