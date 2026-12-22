#!/bin/sh
# Idempotently create/sync a macvlan secondary WAN interface based on campus_portal.main.interface.
# Never modifies the main WAN interface itself.

set -e

uci_get() {
	local val
	val=$(uci -q get "campus_portal.${1}")
	[ -n "$val" ] && echo "$val" || echo "$2"
}

MAIN_IF=$(uci_get "main.interface" "wan")
AUX_IF=$(uci_get "dualwan.interface" "wan2")
ROUTE_TABLE=$(uci_get "dualwan.route_table" "200")

if [ "$MAIN_IF" = "$AUX_IF" ]; then
	printf '{"ok":false,"error":"副线接口名称不能与主线接口 (%s) 相同"}\n' "$MAIN_IF"
	exit 1
fi

case "$ROUTE_TABLE" in
	''|*[!0-9]*) ROUTE_TABLE=200 ;;
esac

# Ensure macvlan kernel module is available
if ! lsmod | grep -qw macvlan && ! modprobe macvlan 2>/dev/null; then
	printf '{"ok":false,"error":"未检测到 macvlan 内核模块，请先安装 kmod-macvlan"}\n'
	exit 1
fi

MAIN_DEV=$(uci -q get "network.${MAIN_IF}.device")
[ -z "$MAIN_DEV" ] && MAIN_DEV="$MAIN_IF"

# Derive a stable locally-administered unicast MAC from main device MAC
MAIN_MAC=$(cat "/sys/class/net/${MAIN_DEV}/address" 2>/dev/null | head -n1)
if [ -z "$MAIN_MAC" ]; then
	MAIN_MAC=$(uci -q get "network.${MAIN_IF}.macaddr")
fi
if [ -z "$MAIN_MAC" ]; then
	printf '{"ok":false,"error":"无法读取主线设备 %s 的 MAC 地址"}\n' "$MAIN_DEV"
	exit 1
fi

# Increment last byte and set locally-administered unicast bits (0x02) using pure POSIX sh math
OLD_IFS="$IFS"
IFS=':'
set -- $MAIN_MAC
IFS="$OLD_IFS"
b1=$(( (0x${1:-00} & 0xfe) | 0x02 ))
b6=$(( (0x${6:-00} + 1) % 256 ))
DERIVED_MAC=$(printf "%02x:%s:%s:%s:%s:%02x" "$b1" "$2" "$3" "$4" "$5" "$b6")

DEV_SEC="${AUX_IF}_dev"
EXISTING_MAC=$(uci -q get "network.${DEV_SEC}.macaddr")
[ -n "$EXISTING_MAC" ] && DERIVED_MAC="$EXISTING_MAC"

uci set "network.${DEV_SEC}=device"
uci set "network.${DEV_SEC}.type=macvlan"
uci set "network.${DEV_SEC}.ifname=${MAIN_DEV}"
uci set "network.${DEV_SEC}.name=${AUX_IF}"
uci set "network.${DEV_SEC}.mode=bridge"
uci set "network.${DEV_SEC}.macaddr=${DERIVED_MAC}"

uci set "network.${AUX_IF}=interface"
uci set "network.${AUX_IF}.device=${AUX_IF}"
uci set "network.${AUX_IF}.proto=dhcp"
uci set "network.${AUX_IF}.defaultroute=0"
uci set "network.${AUX_IF}.peerdns=0"
uci set "network.${AUX_IF}.ip4table=${ROUTE_TABLE}"
uci set "network.${AUX_IF}.metric=20"
uci commit network

# Ensure aux interface is in wan firewall zone (idempotent)
ZONE_IDX=0
while uci -q get "firewall.@zone[${ZONE_IDX}]" >/dev/null 2>&1; do
	if [ "$(uci -q get "firewall.@zone[${ZONE_IDX}].name")" = "wan" ]; then
		if ! uci -q get "firewall.@zone[${ZONE_IDX}].network" | grep -qw "$AUX_IF"; then
			uci add_list "firewall.@zone[${ZONE_IDX}].network=${AUX_IF}"
			uci commit firewall
		fi
		break
	fi
	ZONE_IDX=$((ZONE_IDX + 1))
done

ubus call network reload >/dev/null 2>&1 || true
fw4 reload >/dev/null 2>&1 || /etc/init.d/firewall reload >/dev/null 2>&1 || true

printf '{"ok":true,"main_if":"%s","main_dev":"%s","aux_if":"%s","mac":"%s","route_table":%d}\n' \
	"$MAIN_IF" "$MAIN_DEV" "$AUX_IF" "$DERIVED_MAC" "$ROUTE_TABLE"
