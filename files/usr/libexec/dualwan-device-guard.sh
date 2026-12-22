#!/bin/sh
# Configurable device-presence guard for dual-WAN secondary line (e.g. wan2).
# When the target device MAC is online on any local AP interface: resume wan2.
# When offline for guard_offline_delay seconds: gracefully drain & logout wan2.
# Respects manual pause (/tmp/campus-portal-wan2.manual) and never interrupts draining.

APP="dualwan-device-guard"
PAUSED_FILE="/tmp/campus-portal-wan2.paused"
MANUAL_PAUSE_FILE="/tmp/campus-portal-wan2.manual"
LB_STATE_FILE="/tmp/dualwan-lb.state"
GUARD_STATE="/tmp/dualwan-device-guard.state"
WAN2_SCRIPT="/usr/libexec/campus-portal-wan2.sh"

uci_get() {
	local val
	val=$(uci -q get "campus_portal.${1}")
	[ -n "$val" ] && echo "$val" || echo "$2"
}

load_cfg() {
	GUARD_ENABLED=$(uci_get "dualwan.guard_enabled" "0")
	TARGET_MAC=$(uci_get "dualwan.guard_mac" "" | tr 'A-F' 'a-f' | tr -d ' ')
	OFFLINE_DELAY=$(uci_get "dualwan.guard_offline_delay" "30")
	ONLINE_DELAY=$(uci_get "dualwan.guard_online_delay" "5")
	CHECK_INTERVAL=$(uci_get "dualwan.guard_check_interval" "5")

	case "$OFFLINE_DELAY" in ''|*[!0-9]*) OFFLINE_DELAY=30 ;; esac
	case "$ONLINE_DELAY" in ''|*[!0-9]*) ONLINE_DELAY=5 ;; esac
	case "$CHECK_INTERVAL" in ''|*[!0-9]*) CHECK_INTERVAL=5 ;; esac
	[ "$CHECK_INTERVAL" -lt 2 ] && CHECK_INTERVAL=2
}

is_device_online() {
	local mac="$1" ifname
	[ -z "$mac" ] && return 1
	for ifname in $(iwinfo 2>/dev/null | awk '/ESSID/{print $1}'); do
		if iw dev "$ifname" station dump 2>/dev/null | grep -qi "$mac"; then
			return 0
		fi
	done
	return 1
}

write_guard_state() {
	local online="$1" action="$2"
	printf '{"device_online":%s,"mac":"%s","last_action":"%s","timestamp":%d}\n' \
		"$online" "$TARGET_MAC" "$action" "$(date +%s)" > "$GUARD_STATE"
}

online_secs=0
offline_secs=0
logger -t "$APP" "Started"

while true; do
	load_cfg

	if [ "$GUARD_ENABLED" != "1" ] || [ -z "$TARGET_MAC" ]; then
		write_guard_state "null" "disabled"
		sleep "$CHECK_INTERVAL"
		continue
	fi

	# Never interfere while graceful drain is actively running
	if [ "$(cat "$LB_STATE_FILE" 2>/dev/null)" = "draining" ]; then
		sleep "$CHECK_INTERVAL"
		continue
	fi

	if is_device_online "$TARGET_MAC"; then
		offline_secs=0
		online_secs=$((online_secs + CHECK_INTERVAL))
		if [ "$online_secs" -ge "$ONLINE_DELAY" ]; then
			if [ -f "$PAUSED_FILE" ] && [ ! -f "$MANUAL_PAUSE_FILE" ]; then
				logger -t "$APP" "Device ${TARGET_MAC} connected (${online_secs}s), resuming secondary line"
				"$WAN2_SCRIPT" login >/dev/null 2>&1 || true
				write_guard_state "true" "resumed-aux"
			elif [ -f "$MANUAL_PAUSE_FILE" ]; then
				write_guard_state "true" "manual-paused-keep"
			else
				write_guard_state "true" "idle-online"
			fi
		fi
	else
		online_secs=0
		offline_secs=$((offline_secs + CHECK_INTERVAL))
		if [ "$offline_secs" -ge "$OFFLINE_DELAY" ]; then
			if [ ! -f "$PAUSED_FILE" ]; then
				logger -t "$APP" "Device ${TARGET_MAC} offline (${offline_secs}s), draining and logging out secondary line"
				"$WAN2_SCRIPT" logout auto >/dev/null 2>&1 || true
				write_guard_state "false" "drained-logout-aux"
			else
				write_guard_state "false" "idle-offline"
			fi
		fi
	fi

	sleep "$CHECK_INTERVAL"
done
