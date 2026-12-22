#!/bin/sh
# Standalone secondary-line (e.g. wan2) CSUST Portal Auth daemon.
# Defaults to terminal_type=2 so it does not preempt main wan (terminal_type=1).
# Automatically enables dualwan-lb when healthy and gracefully drains on logout/pause.

APP="campus-portal-wan2"
PORTAL_IP="192.168.7.221"
PAUSED_FILE="/tmp/campus-portal-wan2.paused"
MANUAL_PAUSE_FILE="/tmp/campus-portal-wan2.manual"
STATUS_FILE="/tmp/campus-portal-wan2.status"
LB_STATE_FILE="/tmp/dualwan-lb.state"
LB_SCRIPT="/usr/libexec/dualwan-lb.sh"

uci_get() {
	local val
	val=$(uci -q get "campus_portal.${1}")
	[ -n "$val" ] && echo "$val" || echo "$2"
}

load_cfg() {
	IFACE=$(uci_get "dualwan.interface" "wan2")
	TERMINAL_TYPE=$(uci_get "dualwan.terminal_type" "2")
	PROBE_ENABLED=$(uci_get "main.probe_enabled" "1")
	PROBE_HOST=$(uci_get "main.probe_host" "223.5.5.5")
	PROBE_INTERVAL=$(uci_get "main.probe_interval" "5")
	PORTAL_CHECK_INTERVAL=$(uci_get "main.interval" "180")
	DRAIN_TIMEOUT=$(uci_get "dualwan.drain_timeout" "15")

	case "$PROBE_INTERVAL" in ''|*[!0-9]*) PROBE_INTERVAL=5 ;; esac
	case "$PORTAL_CHECK_INTERVAL" in ''|*[!0-9]*) PORTAL_CHECK_INTERVAL=180 ;; esac
	case "$DRAIN_TIMEOUT" in ''|*[!0-9]*) DRAIN_TIMEOUT=15 ;; esac
}

log_msg() {
	logger -t "$APP" "$1"
}

get_ip() {
	ip -4 addr show dev "$IFACE" 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n1
}

get_mac_upper() {
	cat "/sys/class/net/${IFACE}/address" 2>/dev/null | tr -d ':' | tr 'a-f' 'A-F'
}

get_user() {
	local sync u
	sync=$(uci_get "dualwan.sync_account" "1")
	if [ "$sync" = "0" ]; then
		u=$(uci -q get campus_portal.dualwan.username)
	fi
	[ -z "$u" ] && u=$(uci -q get campus_portal.main.username)
	echo "${u%%@*}"
}

get_pass() {
	local sync p
	sync=$(uci_get "dualwan.sync_account" "1")
	if [ "$sync" = "0" ]; then
		p=$(uci -q get campus_portal.dualwan.password)
	fi
	[ -z "$p" ] && p=$(uci -q get campus_portal.main.password)
	echo "$p"
}

write_status() {
	local state="$1" msg="$2" ip="$3"
	local paused="false" manual="false" user="" sync=""
	[ -f "$PAUSED_FILE" ] && paused="true"
	[ -f "$MANUAL_PAUSE_FILE" ] && manual="true"
	sync=$(uci_get "dualwan.sync_account" "1")
	user=$(get_user)
	printf '{"state":"%s","message":"%s","ip":"%s","interface":"%s","terminal_type":"%s","account":"%s","sync_account":%s,"timestamp":%d,"paused":%s,"manual_paused":%s}\n' \
		"$state" "$msg" "$ip" "$IFACE" "$TERMINAL_TYPE" "$user" "$([ "$sync" = "1" ] && echo true || echo false)" "$(date +%s)" "$paused" "$manual" > "$STATUS_FILE"
}

check_online() {
	local ip="$1" resp
	resp=$(curl -4 -sS --noproxy '*' --interface "$ip" \
		--resolve "login.csust.edu.cn:443:${PORTAL_IP}" \
		--connect-timeout 3 --max-time 6 --get \
		--data-urlencode 'callback=dr_status' \
		--data-urlencode 'jsVersion=4.2.1' \
		--data-urlencode "v=$(date +%s)" \
		'https://login.csust.edu.cn/drcom/chkstatus' 2>/dev/null)
	echo "$resp" | grep -q '"result":1'
}

do_login() {
	load_cfg
	local ip mac user pass resp
	ip=$(get_ip)
	mac=$(get_mac_upper)
	user=$(get_user)
	pass=$(get_pass)
	if [ -z "$ip" ] || [ -z "$mac" ] || [ -z "$user" ] || [ -z "$pass" ]; then
		log_msg "login skipped: missing ip/mac/credentials"
		write_status "error" "缺少接口 IP/MAC 或主线账号密码" "$ip"
		return 1
	fi

	"$LB_SCRIPT" sync >/dev/null 2>&1 || true

	resp=$(curl -4 -sS --noproxy '*' --interface "$ip" \
		--resolve "login.csust.edu.cn:802:${PORTAL_IP}" \
		--connect-timeout 5 --max-time 10 --get \
		--data-urlencode 'callback=dr_login' \
		--data-urlencode 'login_method=1' \
		--data-urlencode "user_account=,0,${user}" \
		--data-urlencode "user_password=${pass}" \
		--data-urlencode "wlan_user_ip=${ip}" \
		--data-urlencode 'wlan_user_ipv6=' \
		--data-urlencode "wlan_user_mac=${mac}" \
		--data-urlencode 'wlan_ac_ip=192.168.130.254' \
		--data-urlencode 'wlan_ac_name=ME60-X8-1' \
		--data-urlencode 'jsVersion=4.2.1' \
		--data-urlencode "terminal_type=${TERMINAL_TYPE}" \
		--data-urlencode 'lang=zh-cn' \
		--data-urlencode "v=$(date +%s)" \
		'https://login.csust.edu.cn:802/eportal/portal/login' 2>/dev/null)

	if echo "$resp" | grep -qE '"result":1|已经在线'; then
		log_msg "login OK (if=${IFACE}, ip=${ip}, terminal_type=${TERMINAL_TYPE})"
		write_status "online" "副线已在线" "$ip"
		return 0
	fi

	log_msg "login FAILED (if=${IFACE}, ip=${ip}): $(echo "$resp" | tr '\r\n' ' ' | cut -c1-120)"
	write_status "error" "副线认证失败" "$ip"
	return 1
}

do_logout() {
	load_cfg
	local mode="${1:-manual}"
	local ip mac
	ip=$(get_ip)
	mac=$(get_mac_upper)
	[ -z "$mac" ] && mac="000000000000"

	touch "$PAUSED_FILE"
	if [ "$mode" = "manual" ]; then
		touch "$MANUAL_PAUSE_FILE"
	fi
	write_status "draining" "正在优雅排空副线旧连接（新连接已切回主线）" "$ip"
	"$LB_SCRIPT" drain "$DRAIN_TIMEOUT" >/dev/null 2>&1 || true
	"$LB_SCRIPT" disable >/dev/null 2>&1 || true

	if [ -n "$ip" ]; then
		curl -4 -sS --noproxy '*' --interface "$ip" \
			--resolve "login.csust.edu.cn:802:${PORTAL_IP}" \
			--connect-timeout 4 --max-time 6 --get \
			--data-urlencode 'callback=dr_logout' \
			--data-urlencode 'login_method=1' \
			--data-urlencode 'user_account=drcom' \
			--data-urlencode 'user_password=123' \
			--data-urlencode 'ac_logout=0' \
			--data-urlencode 'register_mode=1' \
			--data-urlencode "wlan_user_ip=${ip}" \
			--data-urlencode 'wlan_user_ipv6=' \
			--data-urlencode 'wlan_vlan_id=1' \
			--data-urlencode "wlan_user_mac=${mac}" \
			--data-urlencode 'wlan_ac_ip=192.168.130.254' \
			--data-urlencode 'wlan_ac_name=ME60-X8-1' \
			--data-urlencode 'jsVersion=4.2.1' \
			--data-urlencode 'lang=zh-cn' \
			--data-urlencode "v=$(date +%s)" \
			'https://login.csust.edu.cn:802/eportal/portal/logout' >/dev/null 2>&1 || true
	fi
	write_status "paused" "副线已暂停并下线" "$ip"
	log_msg "logout & paused after drain (mode=${mode}, if=${IFACE}, ip=${ip})"
}

ping_ok() {
	ping -I "$1" -c 1 -W 1 "$PROBE_HOST" >/dev/null 2>&1
}

daemon_loop() {
	local online=0 elapsed=0 backoff=5 ip=""
	trap ' "$LB_SCRIPT" disable >/dev/null 2>&1 || true; exit 0 ' INT TERM

	while true; do
		load_cfg
		if [ -f "$PAUSED_FILE" ]; then
			if [ "$online" -eq 1 ]; then
				if [ "$(cat "$LB_STATE_FILE" 2>/dev/null)" != "draining" ]; then
					"$LB_SCRIPT" disable >/dev/null 2>&1 || true
				fi
				online=0
			fi
			sleep 3
			continue
		fi

		ip=$(get_ip)
		if [ -z "$ip" ]; then
			"$LB_SCRIPT" disable >/dev/null 2>&1 || true
			online=0
			write_status "waiting" "等待 ${IFACE} 获取 IP" ""
			sleep 5
			continue
		fi

		"$LB_SCRIPT" sync >/dev/null 2>&1 || true

		if [ "$online" -eq 1 ]; then
			if [ "$PROBE_ENABLED" != "1" ]; then
				sleep "$PORTAL_CHECK_INTERVAL"
				if ! check_online "$ip"; then
					log_msg "routine check offline on ${IFACE} (${ip}), disabling LB"
					"$LB_SCRIPT" disable >/dev/null 2>&1 || true
					online=0
				fi
			elif ping_ok "$ip"; then
				elapsed=$((elapsed + PROBE_INTERVAL))
				if [ "$elapsed" -ge "$PORTAL_CHECK_INTERVAL" ]; then
					elapsed=0
					if ! check_online "$ip" && ! ping_ok "$ip"; then
						log_msg "routine check offline on ${IFACE} (${ip}), disabling LB"
						"$LB_SCRIPT" disable >/dev/null 2>&1 || true
						online=0
					fi
				fi
				sleep "$PROBE_INTERVAL"
			else
				sleep 1
				if ping_ok "$ip"; then
					sleep "$PROBE_INTERVAL"
				else
					log_msg "ping lost on ${IFACE} (${ip}), disabling LB and re-authenticating"
					"$LB_SCRIPT" disable >/dev/null 2>&1 || true
					online=0
					backoff=5
				fi
			fi
		else
			if check_online "$ip" && ping_ok "$ip"; then
				"$LB_SCRIPT" enable >/dev/null 2>&1 || true
				online=1
				elapsed=0
				backoff=5
				write_status "online" "副线已在线并开启叠加" "$ip"
				log_msg "${IFACE} already online, LB enabled (ip=${ip})"
			elif do_login && ping_ok "$ip"; then
				"$LB_SCRIPT" enable >/dev/null 2>&1 || true
				online=1
				elapsed=0
				backoff=5
				write_status "online" "副线已在线并开启叠加" "$ip"
				log_msg "${IFACE} authenticated, LB enabled (ip=${ip})"
			else
				"$LB_SCRIPT" disable >/dev/null 2>&1 || true
				sleep "$backoff"
				backoff=$((backoff * 2))
				[ "$backoff" -gt 120 ] && backoff=120
			fi
		fi
	done
}

case "$1" in
	daemon) daemon_loop ;;
	login)
		load_cfg
		rm -f "$PAUSED_FILE" "$MANUAL_PAUSE_FILE"
		ip=$(get_ip)
		if [ -n "$ip" ] && do_login && ping_ok "$ip"; then
			"$LB_SCRIPT" enable >/dev/null 2>&1 || true
			write_status "online" "副线已在线并开启叠加" "$ip"
			exit 0
		fi
		exit 1
		;;
	logout) do_logout "${2:-manual}" ;;
	status) cat "$STATUS_FILE" 2>/dev/null || echo '{"state":"unknown"}' ;;
	*)
		echo "Usage: $0 {daemon|login|logout [manual|auto]|status}"
		exit 1
		;;
esac
