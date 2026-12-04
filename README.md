# DDHookInstaller

## Описание

Выпуск и продление wildcard-сертификатов Let's Encrypt для DuckDNS через Certbot и DNS-01. Поддерживает автоматическое применение обновлённых сертификатов к выбранным службам.

Поддерживаемые системы: Debian/Ubuntu; root, systemd.

## Установка

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/DDHookInstaller/main/DDHookInstaller.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s")'
```

## Настройка

- **Домен и токен:** данные DuckDNS.
- **Сертификат:** при наличии нескольких вариантов — имя существующего сертификата.
- **Email:** необязательный адрес для уведомлений ACME при выпуске.
- **Автопродление:** включить или отключить.
- **Deploy-hook:** выбрать службы для применения сертификата; для служб без reload разрешить или запретить restart.

## Удаление

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/DDHookInstaller/main/DDHookInstaller.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s") --uninstall'
```

Если сертификат или его файлы существуют, удаляются только временные копии установщика; сертификат, ключи, токены, hook, службы и расписание продления сохраняются. При отсутствии сертификата могут удаляться подтверждённые осиротевшие hook и службы этого сертификата. Имя можно указать дополнительным аргументом после `--uninstall`.

## Файлы и службы

| Путь | Назначение |
|---|---|
| `/etc/letsencrypt/duckdns/` | Токены DuckDNS |
| `/etc/letsencrypt/live/` | Актуальные сертификаты и ключи |
| `/etc/letsencrypt/archive/` | Архив сертификатов и ключей |
| `/etc/letsencrypt/renewal/` | Настройки продления |
| `/etc/letsencrypt/renewal-hooks/deploy/` | Применение обновлённых сертификатов |
| `/opt/duckdns-certbot/` | Отдельное окружение Certbot (если создано) |
| `/var/backups/duckdns-wildcard/` | Временные резервные копии для отката при ошибках |

| Служба | Назначение |
|---|---|
| `duckdns-certbot-ИМЯ.service` | Продление сертификата (при необходимости) |
| `duckdns-certbot-ИМЯ.timer` | Проверка дважды в сутки (при необходимости) |

## Диагностика

```bash
# Таймеры продления
sudo systemctl list-timers --all | grep -i certbot

# Список настроек продления
sudo ls /etc/letsencrypt/renewal/
```
