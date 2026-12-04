# forkop

Переезд роутера OpenWrt с podkop + [naive](https://github.com/shtiher/naive) на [Forkop](https://github.com/ushan0v/forkop) с эталонной настройкой маршрутизации.

## Запуск

На роутере по SSH:

```sh
wget -qO /tmp/i.sh https://raw.githubusercontent.com/shtiher/forkop/master/install.sh
sh /tmp/i.sh            # показать, что будет сделано — ничего не меняет
sh /tmp/i.sh --clean    # удалить naive и podkop со всеми остатками
sh /tmp/i.sh --full     # то же + установить Forkop с эталонным конфигом
```

| Параметр | Что делает |
| --- | --- |
| *(без параметров)* | просмотр: что найдено и что будет удалено или установлено |
| `--clean` | бэкап → удаление naive → удаление podkop → чистка cron, сети и firewall |
| `--full` | всё из `--clean` + установка Forkop, эталонный конфиг, запрос ссылки на подписку, запуск и проверка |
| `--sub URL` | ссылка на подписку для `--full` без вопроса |
| `--export` | вывести текущий конфиг Forkop в формате `config/forkop.uci` (без секретов) |

## Что удаляется

Перед изменениями всё затрагиваемое сохраняется в `/root/forkop-migrate-<дата>.tar.gz`; вернуть файлы: `tar xzf <архив> -C /`.

**naive** — служба `naiveproxy`, `/usr/bin/naive*`, `/etc/naiveproxy/`, страница LuCI, строки в `/etc/sysupgrade.conf`, SSH-ключи Home Assistant с `command="/usr/bin/naive-ha"`, старый конфиг naive в `/usr/bin/config.json`.

**podkop** — пакеты `podkop`, `luci-app-podkop`, `luci-i18n-podkop-*`, пакет `sing-box` вместе с его конфигами, если он больше никому не нужен, файлы и конфиги podkop; настройки dnsmasq, которые менял podkop (`server 127.0.0.42`, `noresolv`, `cachesize`, `podkop_*`) — только в секциях, которых podkop касался; nft-таблица `PodkopTable`, `ip rule` и таблица 105, строка `podkop` в `/etc/iproute2/rt_tables`. Forkop — форк podkop с той же таблицей 105 и тем же DNS-адресом 127.0.0.42, поэтому при установленном Forkop таблица 105 и dnsmasq не трогаются.

**cron** — задачи `naive-failover`, `naive-watchdog.sh`, `podkop list_update` во всех `/etc/crontabs/*`.

**сеть и firewall** — include'ы `pbr`/`homeproxy` от удалённых пакетов, зоны без живых сетей с их форвардингами и правилами, интерфейсы `proto none` без устройства и без привязки к Wi-Fi в `/etc/config/wireless` (вроде `tun0`). Перед перезагрузкой — `fw4 check`, при ошибке firewall и network возвращаются из бэкапа.

## Эталонный конфиг Forkop

`config/forkop.uci` — копия настроенного роутера, секции сверху вниз:

| Секция | Действие | Что |
| --- | --- | --- |
| `ru_direct` | Bypass | зоны `.ru`, `.su`, `.рф` и встроенный список `ru_only` |
| `ru_ip` | Connection через WAN | российские IP: [geoip-ru](https://github.com/SagerNet/sing-geoip) |
| `main` | Connection через подписку | весь трафик LAN, свои домены и подсети, списки `ru_blocked_all`, `ai`, `google_play`, `github`; российские серверы подписки исключены, URLTest выбирает быстрый |

BitTorrent идёт напрямую. `ru_ip` сделана секцией Connection через WAN, а не Bypass: в Bypass Forkop 2.0.0 неверно собирает DNS-правило для наборов с подсетями, и ядро такой набор отвергает.

При установке подставляются значения роутера:

| Плейсхолдер | Значение |
| --- | --- |
| `__SUB_URL__` | ссылка на подписку (вопрос при установке или `--sub`) |
| `__LAN_CIDR__` | подсеть LAN из `network.lan` |
| `__WAN_DEVICE__` | устройство WAN из `ifstatus wan` |

Заголовки подписки (`User-Agent`, `X-HWID` и др.) берутся из `forkop get_subscription_default_headers`: у каждого роутера свой HWID. Без них сервисы с привязкой устройств отдают заглушки вместо серверов. Если сервис отвечает «превышен лимит устройств», установщик покажет HWID роутера — освободите устройство у провайдера, и серверы появятся при следующем обновлении подписки (раз в час).

## Обновить эталон

Секции, нужные только на роутере, с которого снимается эталон, перечислены в `LOCAL_SECTIONS` в начале `install.sh` (сейчас `brevo_direct`): `--export` их пропускает вместе с их подписками, URLTest и интерфейсами.

На настроенном роутере:

```sh
sh /tmp/i.sh --export > forkop.uci
```

и замените им `config/forkop.uci` в репозитории.
