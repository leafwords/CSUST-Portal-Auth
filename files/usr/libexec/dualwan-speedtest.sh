#!/bin/sh
# Measure main vs secondary WAN multi-stream download throughput and recommend load-balance weight.
# Usage: dualwan-speedtest.sh [--apply]

APPLY=0
[ "$1" = "--apply" ] && APPLY=1

uci_get() {
	local val
	val=$(uci -q get "campus_portal.${1}")
	[ -n "$val" ] && echo "$val" || echo "$2"
}

MAIN_IF=$(uci_get "main.interface" "wan")
AUX_IF=$(uci_get "dualwan.interface" "wan2")
TEST_URL=$(uci_get "dualwan.speedtest_url" "https://mirrors.aliyun.com/ubuntu/ls-lR.gz")
THREADS=$(uci_get "dualwan.speedtest_threads" "4")
DURATION=$(uci_get "dualwan.speedtest_duration" "5")
LB_SCRIPT="/usr/libexec/dualwan-lb.sh"

case "$THREADS" in ''|*[!0-9]*) THREADS=4 ;; esac
case "$DURATION" in ''|*[!0-9]*) DURATION=5 ;; esac
[ "$THREADS" -lt 1 ] && THREADS=1
[ "$THREADS" -gt 16 ] && THREADS=16
[ "$DURATION" -lt 2 ] && DURATION=2
[ "$DURATION" -gt 20 ] && DURATION=20

get_iface_ip() {
	ip -4 addr show dev "$1" 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n1
}

measure_mbps() {
	local ip="$1" tag="$2" i=1 tmp="/tmp/dw_spd_${tag}_$$"
	rm -f "${tmp}"_*
	while [ "$i" -le "$THREADS" ]; do
		curl -4 -sS --interface "$ip" --max-time "$DURATION" \
			-o /dev/null -w "%{speed_download}\n" "$TEST_URL" > "${tmp}_${i}" 2>/dev/null &
		i=$((i + 1))
	done
	wait
	awk '{s+=$1} END { printf "%.2f", (s+0)*8/1000000 }' "${tmp}"_* 2>/dev/null
	rm -f "${tmp}"_*
}

MAIN_IP=$(get_iface_ip "$MAIN_IF")
AUX_IP=$(get_iface_ip "$AUX_IF")

if [ -z "$MAIN_IP" ]; then
	printf '{"ok":false,"error":"主线接口 %s 未获取到 IPv4 地址"}\n' "$MAIN_IF"
	exit 1
fi
if [ -z "$AUX_IP" ]; then
	printf '{"ok":false,"error":"副线接口 %s 未获取到 IPv4 地址"}\n' "$AUX_IF"
	exit 1
fi

MAIN_MBPS=$(measure_mbps "$MAIN_IP" "main")
AUX_MBPS=$(measure_mbps "$AUX_IP" "aux")
[ -z "$MAIN_MBPS" ] && MAIN_MBPS="0.00"
[ -z "$AUX_MBPS" ] && AUX_MBPS="0.00"

# Recommend clean 1/mod share for aux line among mod in {2(1:1), 3(2:1), 4(3:1), 5(4:1), 6(5:1)}
REC_MOD=$(awk -v m="$MAIN_MBPS" -v a="$AUX_MBPS" 'BEGIN {
	if (a <= 1.0) { print 0; exit }
	if (m <= 1.0) { print 2; exit }
	share = a / (m + a)
	best = 5; best_diff = 99
	for (mod = 2; mod <= 6; mod++) {
		cand = 1.0 / mod
		diff = share - cand
		if (diff < 0) diff = -diff
		if (diff < best_diff) {
			best_diff = diff
			best = mod
		}
	}
	print best
}')

if [ "$REC_MOD" -ge 2 ] 2>/dev/null; then
	REC_LABEL="$((REC_MOD - 1)):1"
else
	REC_LABEL="仅主线"
fi

APPLIED="false"
if [ "$APPLY" -eq 1 ] && [ "$REC_MOD" -ge 2 ] 2>/dev/null; then
	if "$LB_SCRIPT" set-weight "$REC_MOD" >/dev/null 2>&1; then
		APPLIED="true"
	fi
fi

printf '{"ok":true,"main_if":"%s","aux_if":"%s","main_ip":"%s","aux_ip":"%s","main_mbps":%s,"aux_mbps":%s,"threads":%d,"duration":%d,"recommended_mod":%d,"recommended_label":"%s","applied":%s,"timestamp":%d}\n' \
	"$MAIN_IF" "$AUX_IF" "$MAIN_IP" "$AUX_IP" "$MAIN_MBPS" "$AUX_MBPS" "$THREADS" "$DURATION" "$REC_MOD" "$REC_LABEL" "$APPLIED" "$(date +%s)"
