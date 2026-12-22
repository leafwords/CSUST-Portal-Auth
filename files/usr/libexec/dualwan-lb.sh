#!/bin/sh
# Lightweight UA3F-safe sticky dual-WAN load balancing controller.
# - Uses independent nftables table: inet dualwan
# - Runs at priority 100 (strictly after common TPROXY hooks at priority 20)
# - Uses high-bit ct/meta mark 0x20000/0x20000 to avoid colliding with low-bit marks
# - Main routing table is never modified.

TABLE_NAME="dualwan"
MARK_HEX="0x00020000"
RULE_PRIO="32764"
SRC_RULE_PRIO="32760"
STATE_FILE="/tmp/dualwan-lb.state"
PORTAL_FALLBACK_IP="192.168.7.221"

uci_get() {
	local val
	val=$(uci -q get "campus_portal.${1}")
	[ -n "$val" ] && echo "$val" || echo "$2"
}

load_cfg() {
	MAIN_IF=$(uci_get "main.interface" "wan")
	AUX_IF=$(uci_get "dualwan.interface" "wan2")
	ROUTE_TABLE=$(uci_get "dualwan.route_table" "200")
	WEIGHT_MOD=$(uci_get "dualwan.weight_mod" "5")
	DRAIN_TIMEOUT=$(uci_get "dualwan.drain_timeout" "15")

	case "$WEIGHT_MOD" in
		2|3|4|5|6) ;;
		*) WEIGHT_MOD=5 ;;
	esac
	case "$ROUTE_TABLE" in
		''|*[!0-9]*) ROUTE_TABLE=200 ;;
	esac
	case "$DRAIN_TIMEOUT" in
		''|*[!0-9]*) DRAIN_TIMEOUT=15 ;;
	esac
}

weight_label() {
	local mod="$1"
	local main_w=$((mod - 1))
	[ "$main_w" -lt 1 ] && main_w=1
	echo "${main_w}:1"
}

get_iface_ip() {
	ip -4 addr show dev "$1" 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n1
}

get_aux_gw() {
	local gw
	gw=$(ip route show table "$ROUTE_TABLE" 2>/dev/null | awk '/^default / {print $3; exit}')
	if [ -z "$gw" ]; then
		gw=$(ip route show table main 2>/dev/null | awk '/^default / {print $3; exit}')
	fi
	echo "$gw"
}

sync_routes() {
	local ip2="$1" gw="$2" subnet
	subnet=$(ip route show dev "$AUX_IF" scope link 2>/dev/null | awk '{print $1; exit}')
	[ -z "$subnet" ] && subnet=$(ip route show table main dev "$MAIN_IF" scope link 2>/dev/null | awk '{print $1; exit}')

	if [ -n "$ip2" ] && [ -n "$gw" ]; then
		[ -n "$subnet" ] && ip route replace "$subnet" dev "$AUX_IF" src "$ip2" table "$ROUTE_TABLE" 2>/dev/null || true
		ip route replace "${PORTAL_FALLBACK_IP}/32" via "$gw" dev "$AUX_IF" src "$ip2" table "$ROUTE_TABLE" 2>/dev/null || true
		ip route replace default via "$gw" dev "$AUX_IF" src "$ip2" table "$ROUTE_TABLE" 2>/dev/null || true

		while ip rule show | grep -q "^${SRC_RULE_PRIO}:"; do
			ip rule del priority "$SRC_RULE_PRIO" 2>/dev/null || break
		done
		ip rule add priority "$SRC_RULE_PRIO" from "$ip2" lookup "$ROUTE_TABLE" 2>/dev/null || true
	fi
}

apply_nft() {
	local ip2="$1" mode="$2"
	local new_conn_rule=""
	if [ "$mode" = "active" ]; then
		new_conn_rule="ct state new numgen random mod ${WEIGHT_MOD} == 0 ct mark set ct mark | ${MARK_HEX}"
	fi

	cat > /tmp/dualwan.nft << NFTEOF
table inet ${TABLE_NAME} {
	set bypass_v4 {
		type ipv4_addr
		flags interval
		auto-merge
		elements = {
			0.0.0.0/8,
			10.0.0.0/8,
			100.64.0.0/10,
			127.0.0.0/8,
			169.254.0.0/16,
			172.16.0.0/12,
			192.168.0.0/16,
			224.0.0.0/3
		}
	}

	chain prerouting_lb {
		type filter hook prerouting priority 100; policy accept;
		meta nfproto != ipv4 return
		iifname != "br-lan" return
		ip daddr @bypass_v4 return
		ct direction reply return
		meta mark 0x000001c9 return
		meta mark 0x00000162 return
		meta mark 0x00001ed4 return
		tcp dport { 22, 802, 51080, 51090 } return
		udp dport { 53, 123, 500, 4500, 51820 } return
		${new_conn_rule}
		ct mark & ${MARK_HEX} == ${MARK_HEX} meta mark set meta mark | ${MARK_HEX}
	}

	chain output_lb {
		type route hook output priority 100; policy accept;
		meta nfproto != ipv4 return
		ip daddr @bypass_v4 return
		ct direction reply return
		meta mark 0x000001c9 return
		meta mark 0x00000c91 return
		meta mark 0x00000162 return
		meta mark 0x00001ed4 return
		tcp dport { 22, 802, 51080, 51090 } return
		udp dport { 53, 123, 500, 4500, 51820 } return
		ip saddr ${ip2} return
		${new_conn_rule}
		ct mark & ${MARK_HEX} == ${MARK_HEX} meta mark set meta mark | ${MARK_HEX}
	}

	chain forward_aux {
		type filter hook forward priority -1; policy accept;
		iifname "br-lan" oifname "${AUX_IF}" accept
		iifname "${AUX_IF}" oifname "br-lan" ct state established,related accept
	}

	chain srcnat_aux {
		type nat hook postrouting priority srcnat; policy accept;
		oifname "${AUX_IF}" meta nfproto ipv4 masquerade
	}

	chain postrouting_ttl {
		type filter hook postrouting priority 150; policy accept;
		oifname "${AUX_IF}" meta nfproto ipv4 ip ttl set 64
	}
}
NFTEOF
	nft delete table inet "$TABLE_NAME" 2>/dev/null || true
	nft -f /tmp/dualwan.nft
	rm -f /tmp/dualwan.nft
}

count_active_aux_tcp() {
	local c
	c=$(grep 'ESTABLISHED' /proc/net/nf_conntrack 2>/dev/null | grep -c 'mark=131072' 2>/dev/null)
	[ -z "$c" ] && c=0
	echo "$c"
}

enable_lb() {
	load_cfg
	local ip2 gw
	ip2=$(get_iface_ip "$AUX_IF")
	gw=$(get_aux_gw)
	if [ -z "$ip2" ] || [ -z "$gw" ]; then
		echo "dualwan-lb: cannot enable, ${AUX_IF} ip/gw missing" >&2
		return 1
	fi

	sync_routes "$ip2" "$gw"

	while ip rule show | grep -q "^${RULE_PRIO}:"; do
		ip rule del priority "$RULE_PRIO" 2>/dev/null || break
	done
	ip rule add priority "$RULE_PRIO" fwmark "${MARK_HEX}/${MARK_HEX}" lookup "$ROUTE_TABLE"

	apply_nft "$ip2" "active"
	echo "enabled" > "$STATE_FILE"
	logger -t dualwan-lb "Load balancing ENABLED (${AUX_IF}=${ip2} gw=${gw}, weight=$(weight_label "$WEIGHT_MOD"), mod=${WEIGHT_MOD}, TTL=64)"
}

drain_lb() {
	load_cfg
	local max_wait="${1:-$DRAIN_TIMEOUT}"
	local ip2
	ip2=$(get_iface_ip "$AUX_IF")
	if ! nft list table inet "$TABLE_NAME" >/dev/null 2>&1 || [ -z "$ip2" ]; then
		disable_lb
		return 0
	fi

	apply_nft "$ip2" "drain"
	echo "draining" > "$STATE_FILE"
	logger -t dualwan-lb "Draining existing ${AUX_IF} flows (max ${max_wait}s, new flows -> ${MAIN_IF})"

	local waited=0 active=0
	while [ "$waited" -lt "$max_wait" ]; do
		active=$(count_active_aux_tcp)
		if [ "${active:-0}" -eq 0 ]; then
			logger -t dualwan-lb "Drain complete early after ${waited}s (0 active ESTABLISHED TCP on ${AUX_IF})"
			break
		fi
		sleep 1
		waited=$((waited + 1))
	done
	logger -t dualwan-lb "Drain finished after ${waited}s (remaining ESTABLISHED TCP on ${AUX_IF}=${active})"
}

disable_lb() {
	nft delete table inet "$TABLE_NAME" 2>/dev/null || true
	while ip rule show | grep -q "^${RULE_PRIO}:"; do
		ip rule del priority "$RULE_PRIO" 2>/dev/null || break
	done
	echo "disabled" > "$STATE_FILE"
	logger -t dualwan-lb "Load balancing DISABLED (100% traffic on ${MAIN_IF:-wan})"
}

set_weight() {
	local mod="$1"
	case "$mod" in
		2|3|4|5|6) ;;
		*)
			echo "dualwan-lb: invalid weight_mod '${mod}' (expected 2..6)" >&2
			return 1
			;;
	esac
	uci set campus_portal.dualwan.weight_mod="$mod"
	uci commit campus_portal
	if [ "$(cat "$STATE_FILE" 2>/dev/null)" = "enabled" ]; then
		enable_lb
	fi
}

case "$1" in
	enable) enable_lb ;;
	drain) drain_lb "$2" ;;
	disable) disable_lb ;;
	sync)
		load_cfg
		ip2=$(get_iface_ip "$AUX_IF")
		gw=$(get_aux_gw)
		sync_routes "$ip2" "$gw"
		;;
	set-weight) set_weight "$2" ;;
	status)
		load_cfg
		echo "state=$(cat "$STATE_FILE" 2>/dev/null || echo unknown)"
		echo "aux_if=${AUX_IF}"
		echo "aux_ip=$(get_iface_ip "$AUX_IF")"
		echo "weight_mod=${WEIGHT_MOD}"
		echo "weight_label=$(weight_label "$WEIGHT_MOD")"
		echo "active_tcp_aux=$(count_active_aux_tcp)"
		nft list table inet "$TABLE_NAME" >/dev/null 2>&1 && echo "nft=active" || echo "nft=inactive"
		;;
	*)
		echo "Usage: $0 {enable|drain [secs]|disable|sync|set-weight <2..6>|status}"
		exit 1
		;;
esac
