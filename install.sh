#!/bin/sh
# Переезд роутера OpenWrt с podkop + naive (github.com/shtiher/naive) на Forkop.
#
#   sh install.sh                 — показать, что будет сделано (ничего не меняет)
#   sh install.sh --clean         — удалить naive и podkop со всеми остатками
#   sh install.sh --full          — --clean + установить Forkop с эталонным конфигом
#   sh install.sh --full --sub URL — то же, ссылка на подписку без вопроса
#   sh install.sh --export        — вывести текущий конфиг Forkop как эталон (config/forkop.uci)
#
# Перед изменениями всё затрагиваемое сохраняется в /root/forkop-migrate-<дата>.tar.gz.

REPO_RAW=https://raw.githubusercontent.com/shtiher/forkop/master
FORKOP_INSTALLER=https://raw.githubusercontent.com/ushan0v/forkop/main/install.sh
FORKOP_LIB=/usr/lib/forkop

MODE=preview SUB_URL='' APPLY=0 CHANGED=0 BACKUP=''
TMP=/tmp/forkop-migrate.$$

die() { echo "Ошибка: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }
note() { echo "   $*"; }
# act ОПИСАНИЕ КОМАНДА...: в режиме просмотра только печатает, иначе выполняет
act() {
	echo "   - $1"
	shift
	CHANGED=1
	[ "$APPLY" = 1 ] || return 0
	"$@"
}

usage() {
	cat <<'EOF'
Использование: sh install.sh [--clean | --full [--sub URL] | --export]
  без параметров  показать, что будет сделано (ничего не меняет)
  --clean         удалить naive и podkop со всеми остатками
  --full          --clean + установить Forkop с эталонным конфигом
  --sub URL       ссылка на подписку для --full без вопроса
  --export        вывести текущий конфиг Forkop как эталон (config/forkop.uci)
EOF
	exit "${1:-0}"
}

while [ $# -gt 0 ]; do
	case "$1" in
	--clean) MODE=clean ;;
	--full) MODE=full ;;
	--export) MODE=export ;;
	--render) MODE=render ;;
	--sub) shift; SUB_URL="${1:-}" ;;
	--sub=*) SUB_URL="${1#--sub=}" ;;
	-h | --help) usage 0 ;;
	*) echo "Неизвестный параметр: $1" >&2; usage 2 ;;
	esac
	shift
done
case "$MODE" in clean | full) APPLY=1 ;; esac

[ -f /etc/openwrt_release ] || die "это не OpenWrt"
[ "$(id -u)" = 0 ] || die "нужны права root"
mkdir -p "$TMP" && trap 'rm -rf "$TMP"' EXIT

# --- пакеты ----------------------------------------------------------------------------------

if command -v apk >/dev/null 2>&1; then PM=apk; else PM=opkg; fi

pkg_list() {
	if [ "$PM" = apk ]; then apk info 2>/dev/null; else opkg list-installed 2>/dev/null | awk '{print $1}'; fi
}
pkg_installed() { pkg_list | grep -qx "$1"; }
pkg_remove() {
	if [ "$PM" = apk ]; then apk del "$@"; else opkg remove "$@"; fi
}
pkg_install() {
	if [ "$PM" = apk ]; then apk add "$@"; else opkg update >/dev/null && opkg install "$@"; fi
}
# пакеты, которым нужен $1, кроме перечисленных в $2 (regex)
pkg_dependents() {
	if [ "$PM" = apk ]; then
		# apk печатает имена с версией: podkop-0.7.10-r1
		apk info -r "$1" 2>/dev/null | tail -n +2 | awk 'NF {print $1}' | sed -E 's/-[0-9][^-]*-r[0-9]+$//'
	else
		# первая строка opkg — заголовок «What depends on root set»
		opkg whatdepends "$1" 2>/dev/null | awk '/depends on/ && $1 != "What" {print $1}'
	fi | grep -vE "${2:-^$}"
}

fetch() { # fetch URL ФАЙЛ
	if command -v curl >/dev/null 2>&1; then curl -fsSL -m 60 -o "$2" "$1"; else wget -qO "$2" "$1"; fi
}

exists() { [ -e "$1" ] || [ -L "$1" ]; }
# существующие пути из списка (с раскрытием масок)
existing() { for p in $*; do exists "$p" && echo "$p"; done; }

# --- сеть роутера ----------------------------------------------------------------------------

lan_cidr() {
	local addr mask NETWORK='' PREFIX=''
	# 24.10: ipaddr + netmask; 25.12: ipaddr '192.168.1.1/24'
	addr=$(uci -q get network.lan.ipaddr | awk '{print $1}')
	mask=$(uci -q get network.lan.netmask)
	[ -n "$addr" ] || return 1
	case "$addr" in
	*/*) eval "$(/bin/ipcalc.sh "$addr" 2>/dev/null)" ;;
	*) case "${mask:-24}" in
		*.*) eval "$(/bin/ipcalc.sh "$addr" "$mask" 2>/dev/null)" ;;
		*) eval "$(/bin/ipcalc.sh "$addr/${mask:-24}" 2>/dev/null)" ;;
		esac ;;
	esac
	echo "$NETWORK/$PREFIX" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$'
}

wan_device() {
	local dev
	dev=$(ifstatus wan 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)
	[ -n "$dev" ] || dev=$(uci -q get network.wan.device)
	[ -n "$dev" ] || dev=$(uci -q get network.wan.ifname)
	echo "$dev"
}

# --- эталонный конфиг ------------------------------------------------------------------------

# Секции, которые нужны только на роутере, где снимается эталон: --export их пропускает
# вместе с их подписками, ссылками, URLTest и интерфейсами.
LOCAL_SECTIONS="brevo_direct"

# Текущий конфиг Forkop без секретов, привязки к роутеру и локальных секций.
export_config() {
	local lan wan
	lan=$(lan_cidr) wan=$(wan_device)
	uci export forkop | awk -v lan="$lan" -v wan="$wan" -v local_sections="$LOCAL_SECTIONS" '
		BEGIN { n = split(local_sections, l, " "); for (i = 1; i <= n; i++) skip[l[i]] = 1 }
		function flush() { if (block != "" && !drop) printf "%s", block; block = ""; drop = 0 }
		/^package / { next }
		/^config / {
			flush(); type = $2; name = $3; gsub(/'\''/, "", name)
			if (name in skip) drop = 1
		}
		/^[[:space:]]*option section / { s = $3; gsub(/'\''/, "", s); if (s in skip) drop = 1 }
		type == "subscription_url" && /^[[:space:]]*list header / { next }
		type == "subscription_url" && /^[[:space:]]*option url / { $0 = "\toption url '\''__SUB_URL__'\''" }
		/^[[:space:]]*list fully_routed_ips / && index($0, "'\''" lan "'\''") { $0 = "\tlist fully_routed_ips '\''__LAN_CIDR__'\''" }
		type == "section_interface" && /^[[:space:]]*option name / && index($0, "'\''" wan "'\''") { $0 = "\toption name '\''__WAN_DEVICE__'\''" }
		{ block = block $0 "\n" }
		END { flush() }
	' | sed '1{/^$/d}'
}

template_file() {
	local dir
	dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
	if [ -f "$dir/config/forkop.uci" ]; then
		echo "$dir/config/forkop.uci"
	else
		fetch "$REPO_RAW/config/forkop.uci" "$TMP/forkop.uci" || die "не удалось скачать $REPO_RAW/config/forkop.uci"
		echo "$TMP/forkop.uci"
	fi
}

render_config() { # render_config ШАБЛОН
	SUB_URL="$SUB_URL" LAN_CIDR="$(lan_cidr)" WAN_DEVICE="$(wan_device)" awk '
		{
			gsub(/__LAN_CIDR__/, ENVIRON["LAN_CIDR"])
			gsub(/__WAN_DEVICE__/, ENVIRON["WAN_DEVICE"])
			i = index($0, "__SUB_URL__")
			if (i) $0 = substr($0, 1, i - 1) ENVIRON["SUB_URL"] substr($0, i + 11)
			print
		}' "$1"
}

case "$MODE" in
export) export_config; exit 0 ;;
render) template=$(template_file); render_config "$template"; exit 0 ;;
esac

# --- что затрагиваем -------------------------------------------------------------------------

NAIVE_FILES="/usr/bin/naive /usr/bin/naive-switch /usr/bin/naive-switch.* /usr/bin/naive-failover
/usr/bin/naive-ha /usr/bin/naive-watchdog.sh /etc/init.d/naiveproxy /etc/rc.d/*naiveproxy /etc/naiveproxy
/tmp/naive-failover /tmp/naive-install /usr/share/luci/menu.d/luci-app-naive-switch.json
/usr/share/rpcd/acl.d/luci-app-naive-switch.json /www/luci-static/resources/view/naive-switch"
PODKOP_FILES="/etc/config/podkop* /usr/lib/podkop /usr/bin/podkop* /etc/init.d/podkop /etc/rc.d/*podkop
/tmp/podkop*"
SINGBOX_FILES="/etc/sing-box /etc/config/sing-box /etc/config/sing-box-opkg /tmp/sing-box"
AUTH_KEYS="/etc/dropbear/authorized_keys /root/.ssh/authorized_keys"
CRON_RE='naive-failover|naive-watchdog|/usr/bin/podkop'

forkop_installed() { pkg_installed forkop; }
podkop_packages() { pkg_list | grep -E '^(podkop|luci-app-podkop|luci-i18n-podkop-.+)$'; }
# старый ручной конфиг naive, который клали в /usr/bin
naive_stray_config() {
	[ -f /usr/bin/config.json ] && grep -q '"listen"' /usr/bin/config.json && grep -q '"proxy"' /usr/bin/config.json
}

backup() {
	BACKUP=/root/forkop-migrate-$(date +%Y%m%d-%H%M%S).tar.gz
	# shellcheck disable=SC2086
	set -- $(existing $NAIVE_FILES $PODKOP_FILES $SINGBOX_FILES /usr/bin/config.json /etc/crontabs/* \
		/etc/config/dhcp /etc/config/firewall /etc/config/network /etc/sysupgrade.conf \
		/etc/iproute2/rt_tables $AUTH_KEYS)
	tar czf "$BACKUP" "$@" 2>/dev/null || die "не удалось создать бэкап $BACKUP"
	chmod 600 "$BACKUP"
	echo "   бэкап: $BACKUP"
}

# --- cron ------------------------------------------------------------------------------------

cron_lines() { grep -HE "$CRON_RE" /etc/crontabs/* 2>/dev/null; }
cron_strip() {
	for f in /etc/crontabs/*; do
		[ -f "$f" ] && grep -qE "$CRON_RE" "$f" || continue
		grep -vE "$CRON_RE" "$f" > "$f.tmp"; cat "$f.tmp" > "$f"; rm -f "$f.tmp"
	done
	/etc/init.d/cron restart >/dev/null 2>&1
}

# --- naive -----------------------------------------------------------------------------------

naive_stop() {
	/etc/init.d/naiveproxy stop >/dev/null 2>&1
	/etc/init.d/naiveproxy disable >/dev/null 2>&1
	killall naive naive-failover 2>/dev/null
	return 0
}
remove_paths() { for p in "$@"; do rm -rf "$p"; done; }
sysupgrade_strip() { sed -i -e '/naive/d' -e '\#/usr/bin/podkop#d' /etc/sysupgrade.conf; }
authkeys_strip() { for f in $AUTH_KEYS; do [ -f "$f" ] && sed -i '\#command="/usr/bin/naive-ha"#d' "$f"; done; return 0; }
luci_refresh() {
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
	/etc/init.d/rpcd reload >/dev/null 2>&1
	return 0
}

clean_naive() {
	step "naive"
	local files keys
	files=$(existing $NAIVE_FILES)
	[ -x /etc/init.d/naiveproxy ] || pgrep -x naive >/dev/null && act "остановить и отключить службу naiveproxy" naive_stop
	# shellcheck disable=SC2086
	[ -n "$files" ] && act "удалить файлы: $(echo $files)" remove_paths $files
	naive_stray_config && act "удалить старый конфиг naive /usr/bin/config.json" rm -f /usr/bin/config.json
	grep -q naive /etc/sysupgrade.conf 2>/dev/null && act "убрать строки naive из /etc/sysupgrade.conf" sysupgrade_strip
	keys=$(grep -c 'command="/usr/bin/naive-ha"' $AUTH_KEYS 2>/dev/null | awk -F: '{s += $NF} END {print s + 0}')
	[ "$keys" -gt 0 ] && act "удалить SSH-ключи Home Assistant для naive-ha ($keys шт.)" authkeys_strip
	[ -n "$files" ] && act "сбросить кэш LuCI" luci_refresh
}

# --- podkop ----------------------------------------------------------------------------------

podkop_stop() {
	/etc/init.d/podkop stop >/dev/null 2>&1
	/etc/init.d/podkop disable >/dev/null 2>&1
	return 0
}

# dnsmasq: вернуть то, что podkop менял (он хранит прежние значения в podkop_*).
# 127.0.0.42 — адрес DNS и у Forkop 1.x, поэтому при установленном Forkop dnsmasq не трогаем.
dnsmasq_dirty() {
	uci -q show dhcp | grep -qE "\.podkop_|\.server=.*127\.0\.0\.42"
}
dnsmasq_fix() {
	local s pn pc had
	for s in $(uci -q show dhcp | sed -n 's/^dhcp\.\([^.=]*\)=dnsmasq$/\1/p'); do
		pn=$(uci -q get "dhcp.$s.podkop_noresolv")
		pc=$(uci -q get "dhcp.$s.podkop_cachesize")
		had=0
		uci -q get "dhcp.$s.server" | grep -q '127\.0\.0\.42' && had=1
		# секции, которых podkop не касался, остаются как есть
		[ -n "$pn$pc" ] || [ "$had" = 1 ] || continue
		uci -q del_list "dhcp.$s.server=127.0.0.42"
		if [ -n "$pn" ]; then
			uci set "dhcp.$s.noresolv=$pn"
		elif [ "$(uci -q get "dhcp.$s.noresolv")" = 1 ]; then
			uci -q delete "dhcp.$s.noresolv"
		fi
		# 0 podkop записывает поверх своего же значения: тогда возвращаем умолчание OpenWrt
		if [ -n "$pc" ] && [ "$pc" != 0 ]; then
			uci set "dhcp.$s.cachesize=$pc"
		elif [ -n "$pc" ] || [ "$(uci -q get "dhcp.$s.cachesize")" = 0 ]; then
			uci -q delete "dhcp.$s.cachesize"
		fi
		uci -q delete "dhcp.$s.podkop_noresolv"
		uci -q delete "dhcp.$s.podkop_cachesize"
	done
	uci commit dhcp
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
}

# Таблица 105 у Forkop та же, что у podkop (он его форк), только называется forkop:
# при установленном Forkop её правила и маршруты не трогаем.
podkop_rules() {
	forkop_installed && return 0
	{ ip rule show; ip -6 rule show; } 2>/dev/null | grep -E 'lookup (podkop|105)( |$)'
}
routing_fix() {
	nft delete table inet PodkopTable 2>/dev/null
	local fam p
	forkop_installed || for fam in -4 -6; do
		for p in $(ip $fam rule show 2>/dev/null | grep -E 'lookup (podkop|105)( |$)' | cut -d: -f1); do
			ip $fam rule del priority "$p" 2>/dev/null
		done
		ip $fam route flush table 105 2>/dev/null
	done
	sed -i '/[[:space:]]podkop$/d' /etc/iproute2/rt_tables
	return 0
}

singbox_user_remove() {
	local f
	for f in /etc/passwd /etc/group /etc/shadow /etc/passwd- /etc/shadow- /etc/group-; do
		[ -f "$f" ] && sed -i '/^sing-box:/d' "$f"
	done
	return 0
}

clean_podkop() {
	step "podkop"
	local pkgs files deps sb_gone
	pkgs=$(podkop_packages)
	[ -x /etc/init.d/podkop ] && act "остановить podkop (штатно восстанавливает dnsmasq) и отключить автозапуск" podkop_stop
	# shellcheck disable=SC2086
	[ -n "$pkgs" ] && act "удалить пакеты: $(echo $pkgs)" pkg_remove $pkgs
	sb_gone=1
	if pkg_installed sing-box; then
		deps=$(pkg_dependents sing-box '^(podkop|luci-app-podkop|luci-i18n-podkop-.+)$')
		if [ -z "$deps" ]; then
			act "удалить пакет sing-box (больше никому не нужен)" pkg_remove sing-box
		else
			note "sing-box оставлен вместе с его конфигами, он нужен: $(echo $deps)"
			sb_gone=0
		fi
	fi
	files=$(existing $PODKOP_FILES)
	# конфиги sing-box — только если его пакет уходит и их не использует Forkop
	! forkop_installed && [ "$sb_gone" = 1 ] && files="$files $(existing $SINGBOX_FILES)"
	files=$(echo $files)
	# shellcheck disable=SC2086
	[ -n "$files" ] && act "удалить файлы: $files" remove_paths $files
	grep -q '^sing-box:' /etc/passwd 2>/dev/null && [ "$sb_gone" = 1 ] && ! pkg_list | grep -q '^sing-box-' &&
		act "удалить системного пользователя и группу sing-box" singbox_user_remove
	if dnsmasq_dirty; then
		if forkop_installed; then
			note "dnsmasq ссылается на 127.0.0.42, но Forkop установлен и сам управляет dnsmasq — не трогаю"
		else
			act "dnsmasq: вернуть noresolv/cachesize, убрать server 127.0.0.42 и podkop_*" dnsmasq_fix
		fi
	fi
	if nft list table inet PodkopTable >/dev/null 2>&1 || [ -n "$(podkop_rules)" ] ||
		grep -qE '[[:space:]]podkop$' /etc/iproute2/rt_tables 2>/dev/null; then
		act "маршрутизация: удалить nft PodkopTable, ip rule и таблицу 105 podkop, строку в rt_tables" routing_fix
	fi
	grep -q '/usr/bin/podkop' /etc/sysupgrade.conf 2>/dev/null && act "убрать /usr/bin/podkop из /etc/sysupgrade.conf" sysupgrade_strip
}

# --- cron, сеть, firewall --------------------------------------------------------------------

clean_cron() {
	step "cron"
	local lines
	lines=$(cron_lines)
	if [ -n "$lines" ]; then
		echo "$lines" | sed 's/^/     /'
		act "удалить эти задачи и перезапустить cron" cron_strip
	else
		note "задач naive/podkop нет"
	fi
}

# include'ы firewall от удалённых пакетов
fw_orphan_includes() {
	local s path pkg
	for s in $(uci -q -X show firewall | sed -n 's/^firewall\.\([^.=]*\)=include$/\1/p'); do
		path=$(uci -q get "firewall.$s.path")
		case "$s $path" in
		*pbr*) pkg=pbr ;; *homeproxy*) pkg=homeproxy ;; *podkop*) pkg=podkop ;; *) continue ;;
		esac
		pkg_installed "$pkg" || echo "$s"
	done
}

net_exists() { [ "$(uci -q get "network.$1")" = interface ]; }

# зоны, у которых нет ни одной существующей сети и никаких других признаков трафика
fw_orphan_zones() {
	local s nets n alive
	for s in $(uci -q -X show firewall | sed -n 's/^firewall\.\([^.=]*\)=zone$/\1/p'); do
		[ -n "$(uci -q get "firewall.$s.device")$(uci -q get "firewall.$s.subnet")" ] && continue
		nets=$(uci -q get "firewall.$s.network") alive=0
		for n in $nets; do net_exists "$n" && ! net_orphan "$n" && alive=1; done
		[ "$alive" = 0 ] && echo "$s"
	done
}

# интерфейс без протокола и без устройства (остатки туннелей вроде tun0); устройство Wi-Fi-сети
# без IP назначает /etc/config/wireless, такие интерфейсы живые
net_orphan() {
	[ "$(uci -q get "network.$1.proto")" = none ] &&
		[ -z "$(uci -q get "network.$1.device")$(uci -q get "network.$1.ifname")" ] &&
		! uci -q show wireless | grep -qE "\.network='([^']* )?$1( [^']*)?'$"
}
net_orphans() {
	local s
	for s in $(uci -q show network | sed -n 's/^network\.\([^.=]*\)=interface$/\1/p'); do
		[ "$s" = loopback ] && continue
		net_orphan "$s" && echo "$s"
	done
}

fw_names() { for s in "$@"; do uci -q get "firewall.$s.name" || echo "$s"; done | tr '\n' ' '; }

fw_fix() {
	local s z kind
	for z in $ORPHAN_ZONE_NAMES; do
		for kind in forwarding rule redirect; do
			for s in $(uci -q -X show firewall | sed -n "s/^firewall\.\([^.=]*\)=$kind\$/\1/p"); do
				[ "$(uci -q get "firewall.$s.src")" = "$z" ] || [ "$(uci -q get "firewall.$s.dest")" = "$z" ] &&
					uci -q delete "firewall.$s"
			done
		done
	done
	for s in $ORPHAN_ZONES $ORPHAN_INCLUDES; do uci -q delete "firewall.$s"; done
	for n in $ORPHAN_NETS; do
		for s in $(uci -q -X show firewall | sed -n 's/^firewall\.\([^.=]*\)=zone$/\1/p'); do
			uci -q del_list "firewall.$s.network=$n"
		done
		uci -q delete "network.$n"
	done
	uci commit firewall
	uci commit network
	if fw4 check >/dev/null 2>&1; then
		/etc/init.d/firewall reload >/dev/null 2>&1
		/etc/init.d/network reload >/dev/null 2>&1
	else
		echo "   fw4 check не прошёл — возвращаю firewall и network из бэкапа" >&2
		tar xzf "$BACKUP" -C / etc/config/firewall etc/config/network 2>/dev/null
		/etc/init.d/firewall reload >/dev/null 2>&1
	fi
}

clean_network() {
	step "сеть и firewall"
	ORPHAN_INCLUDES=$(fw_orphan_includes | tr '\n' ' ')
	ORPHAN_NETS=$(net_orphans | tr '\n' ' ')
	ORPHAN_ZONES=$(fw_orphan_zones | tr '\n' ' ')
	ORPHAN_ZONE_NAMES=$(fw_names $ORPHAN_ZONES)
	if [ -z "$ORPHAN_INCLUDES$ORPHAN_NETS$ORPHAN_ZONES" ]; then
		note "остатков нет"
		return
	fi
	[ -n "$ORPHAN_INCLUDES" ] && note "include от удалённых пакетов: $ORPHAN_INCLUDES"
	[ -n "$ORPHAN_ZONES" ] && note "зоны без живых сетей: $ORPHAN_ZONE_NAMES(с их форвардингами и правилами)"
	[ -n "$ORPHAN_NETS" ] && note "интерфейсы без устройства: $ORPHAN_NETS"
	act "удалить это, проверить fw4 check и перезагрузить firewall/network" fw_fix
}

# --- Forkop ----------------------------------------------------------------------------------

ask_sub() {
	[ -n "$SUB_URL" ] && return
	( : </dev/tty ) 2>/dev/null || die "нет терминала для вопроса, передайте ссылку параметром --sub URL"
	while :; do
		printf 'Ссылка на подписку (https://…): ' >/dev/tty
		read -r SUB_URL </dev/tty || die "ссылка не введена"
		SUB_URL=$(printf '%s' "$SUB_URL" | tr -d ' \t\r')
		case "$SUB_URL" in http://* | https://*) break ;; esac
		echo "Нужна ссылка http:// или https://" >/dev/tty
	done
}

forkop_validate() {
	(cd /tmp && ucode -L "$FORKOP_LIB/*.uc" -e '
		try { require("config.validator").validate(); print("OK\n"); }
		catch (e) { print(e, "\n"); exit(1); }')
}

clash() { # clash ПУТЬ
	local api key
	api=$(jsonfilter -i /etc/sing-box/config.json -e '@.experimental.clash_api.external_controller' 2>/dev/null)
	key=$(jsonfilter -i /etc/sing-box/config.json -e '@.experimental.clash_api.secret' 2>/dev/null)
	curl -s -m 15 -H "Authorization: Bearer $key" "http://${api:-127.0.0.1:9090}$1"
}

check_subscription() {
	local h
	set --
	echo "$HEADERS" > "$TMP/hdr"
	while IFS= read -r h; do [ -n "$h" ] && set -- "$@" -H "$h"; done < "$TMP/hdr"
	curl -s -m 20 -D "$TMP/sub.h" -o "$TMP/sub.b" "$@" "$SUB_URL"
	if grep -qi '^x-hwid-max-devices-reached: *true' "$TMP/sub.h"; then
		echo "   ВНИМАНИЕ: сервис отвечает «превышен лимит устройств»."
		echo "   HWID этого роутера: $(echo "$HEADERS" | sed -n 's/^X-HWID: //p')"
		echo "   Освободите устройство у провайдера — серверы появятся при следующем обновлении подписки (раз в час)."
		return 1
	fi
	echo "   подписка отвечает: $(sed -n '1s/\r//p' "$TMP/sub.h")"
}

install_forkop() {
	step "Forkop"
	command -v curl >/dev/null 2>&1 || { echo "   ставлю curl"; pkg_install curl >/dev/null || die "не удалось установить curl"; }
	fetch "$FORKOP_INSTALLER" "$TMP/forkop-install.sh" || die "не удалось скачать установщик Forkop"
	sh "$TMP/forkop-install.sh" --variant base --lang ru </dev/null || die "установщик Forkop завершился с ошибкой"
	forkop_installed || die "Forkop не установился"

	local template lan wan s i
	template=$(template_file)
	lan=$(lan_cidr) wan=$(wan_device)
	[ -n "$lan" ] || die "не удалось определить подсеть LAN"
	[ -n "$wan" ] || die "не удалось определить устройство WAN"
	echo "   LAN: $lan, WAN: $wan"

	forkop stop >/dev/null 2>&1
	cp -p /etc/config/forkop "/etc/config/forkop.bak-$(date +%Y%m%d-%H%M%S)" 2>/dev/null
	render_config "$template" > "$TMP/forkop.new" || die "не удалось подготовить конфиг"
	cat "$TMP/forkop.new" > /etc/config/forkop

	# Заголовки подписки (свой X-HWID у каждого роутера): без них сервис отдаёт заглушки
	HEADERS=$(forkop get_subscription_default_headers | jsonfilter -e '@[*]')
	s=$(uci -q -X show forkop | sed -n 's/^forkop\.\([^.=]*\)=subscription_url$/\1/p' | head -n 1)
	[ -n "$s" ] || die "в шаблоне нет подписки"
	uci -q delete "forkop.$s.header"
	echo "$HEADERS" | while IFS= read -r i; do [ -n "$i" ] && uci add_list "forkop.$s.header=$i"; done
	uci commit forkop
	check_subscription

	printf '   проверка конфига: '
	forkop_validate || die "конфиг не прошёл проверку Forkop"
	forkop enable >/dev/null 2>&1
	forkop restart >/dev/null 2>&1
	for i in 1 2 3 4 5 6 7 8 9 10; do
		forkop get_status 2>/dev/null | grep -q '"running": *1' && break
		sleep 2
	done
	forkop get_status | grep -q '"running": *1' || die "Forkop не запустился, см. logread -e forkop"
	echo "   Forkop запущен и включён в автозапуск"
	for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
		s=$(clash /providers/proxies | jsonfilter -e '@.providers[*].proxies[*].name' 2>/dev/null | grep -vc '^$')
		[ "${s:-0}" -gt 0 ] && break
		sleep 2
	done
	echo "   серверов в подписке: ${s:-0}"
	echo "   URLTest выбрал: $(clash /proxies/main%2FAuto | jsonfilter -e '@.now' 2>/dev/null)"
}

# --- запуск ----------------------------------------------------------------------------------

if [ "$APPLY" = 0 ]; then
	echo "Просмотр: ничего не меняется. Реальный запуск: --clean (очистка) или --full (очистка + Forkop)."
else
	if [ "$MODE" = full ]; then
		# всё, без чего Forkop не настроить, проверяем до того, как что-то удалить
		[ -n "$(lan_cidr)" ] || die "не удалось определить подсеть LAN (network.lan) — ничего не изменено"
		[ -n "$(wan_device)" ] || die "не удалось определить устройство WAN — ничего не изменено"
		ask_sub
	fi
	step "бэкап"
	backup
fi

clean_naive
clean_podkop
clean_cron
clean_network

if [ "$MODE" = full ]; then
	install_forkop
elif [ "$APPLY" = 0 ]; then
	step "Forkop (только с --full)"
	note "установка Forkop $(forkop_installed && echo '(уже установлен — обновится при необходимости)')"
	note "эталонный конфиг config/forkop.uci, LAN $(lan_cidr), WAN $(wan_device)"
	note "запрос ссылки на подписку, заголовки с HWID роутера, запуск и проверка"
fi

step "итог"
if [ "$APPLY" = 0 ]; then
	[ "$CHANGED" = 1 ] && note "выше — что будет сделано" || note "naive и podkop не найдены, очищать нечего"
else
	note "бэкап: $BACKUP (вернуть файлы: tar xzf $BACKUP -C /)"
	note "cron сейчас: $(cat /etc/crontabs/* 2>/dev/null | grep -vc '^$') задач"
	[ "$MODE" = full ] && note "проверка VPN с устройства в сети: https://icanhazip.com; LuCI → Службы → Forkop"
fi
exit 0
