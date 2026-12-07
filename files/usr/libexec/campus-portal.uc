#!/usr/bin/ucode

import * as fs from "fs";

const APP = "campus-portal";
const STATUS_FILE = "/tmp/campus-portal.status";
const RECOVERY_FILE = "/tmp/campus-portal.recovery";
const DHCP_HOOK_FILE = "/tmp/campus-portal-dhcp-hook.sh";
const DHCP_IP_FILE = "/tmp/campus-portal-dhcp.ip";

const PORTAL_BASE_URL = "https://login.csust.edu.cn:802";
const PORTAL_HOST = "login.csust.edu.cn";
const PORTAL_FALLBACK_IP = "192.168.7.221";
const LOGIN_PATH = "/eportal/portal/login";
const STATUS_URL = "https://login.csust.edu.cn/drcom/chkstatus";

const ACCOUNT_PREFIX = ",0,";
const GATEWAY_IP = "192.168.130.254";
const GATEWAY_NAME = "ME60-X8-1";
const JS_VERSION = "4.2.1";
const TERMINAL_TYPE = "1";
const LOGIN_METHOD = "1";
const LOGIN_CALLBACK = "dr_login";

const CONNECT_TIMEOUT = 5;
const REQUEST_TIMEOUT = 12;
const FAST_CONNECT_TIMEOUT = 2;
const FAST_REQUEST_TIMEOUT = 4;

const DEFAULT_INTERVAL = 180;
const DEFAULT_PROBE_HOST = "223.5.5.5";
const DEFAULT_PROBE_INTERVAL = 5;
const DEFAULT_RECOVERY_COOLDOWN = 60;
const MAX_RECOVERY_COOLDOWN = 600;

let last_log_state = null;
let cached_portal_ip = PORTAL_FALLBACK_IP;

function byte_at(value, index) {
	return index < length(value) ? ord(substr(value, index, 1)) : 0;
}

function read_file_all(path) {
	let file = fs.open(path, "r");
	if (!file)
		return null;

	let content = file.read("all");
	file.close();
	return content;
}

function write_file_atomic(path, content, mode) {
	let temporary = `${path}.new`;
	let file = fs.open(temporary, "w", mode || 0600);
	if (!file)
		return false;

	file.write(content);
	file.close();
	fs.rename(temporary, path);
	return true;
}

function read_uptime_ms() {
	let raw = read_file_all("/proc/uptime");
	if (!raw)
		return time() * 1000;

	let matched = match(trim(raw), /^([0-9]+)\.([0-9]+)/);
	if (!matched) {
		let sec_only = match(trim(raw), /^([0-9]+)/);
		return sec_only ? (+sec_only[1]) * 1000 : time() * 1000;
	}

	let sec = +matched[1];
	let frac = matched[2];
	if (length(frac) == 1)
		frac += "00";
	else if (length(frac) == 2)
		frac += "0";
	else if (length(frac) > 3)
		frac = substr(frac, 0, 3);

	return sec * 1000 + (+frac);
}

function run_capture(argv) {
	let command = [];

	for (let index = 0; index < length(argv); index++) {
		let value = replace(`${argv[index]}`, /'/g, "'\\''");
		push(command, `'${value}'`);
	}

	let proc = fs.popen(join(" ", command), "r");
	if (!proc)
		return { code: 127, output: "" };

	let output = proc.read("all") || "";
	let code = proc.close();

	return { code: code, output: output };
}

function uci_get(option, fallback) {
	let result = run_capture([
		"/sbin/uci", "-q", "get", `campus_portal.main.${option}`
	]);
	let value = trim(result.output);

	return result.code == 0 && length(value) ? value : fallback;
}

function validate_probe_host(host) {
	let cleaned = trim(`${host || ""}`);
	if (length(cleaned) > 0 && length(cleaned) <= 253 &&
	    match(cleaned, /^[A-Za-z0-9][A-Za-z0-9._-]*$/))
		return cleaned;

	return DEFAULT_PROBE_HOST;
}

function load_config() {
	return {
		enabled: uci_get("enabled", "0") == "1",
		interface: uci_get("interface", "wan"),
		username: uci_get("username", ""),
		password: uci_get("password", ""),
		interval: +uci_get("interval", `${DEFAULT_INTERVAL}`),
		probe_enabled: uci_get("probe_enabled", "1") == "1",
		probe_host: validate_probe_host(uci_get("probe_host", DEFAULT_PROBE_HOST)),
		probe_interval: +uci_get("probe_interval", `${DEFAULT_PROBE_INTERVAL}`),
		wan_recovery: uci_get("wan_recovery", "1") == "1",
		recovery_cooldown: +uci_get("recovery_cooldown", `${DEFAULT_RECOVERY_COOLDOWN}`)
	};
}

function log_message(level, message) {
	run_capture([
		"/usr/bin/logger", "-t", APP, "-p", `daemon.${level}`, "--", message
	]);
}

function ascii_lower(value) {
	let output = "";

	for (let index = 0; index < length(value); index++) {
		let byte = byte_at(value, index);
		output += chr(byte >= 65 && byte <= 90 ? byte + 32 : byte);
	}

	return output;
}

function read_recovery_state() {
	let raw = read_file_all(RECOVERY_FILE);
	if (!raw)
		return { last_ts: 0, count: 0, last_mode: null, last_ms: null };

	try {
		let data = json(raw);
		return {
			last_ts: +(data.last_ts || 0),
			count: +(data.count || 0),
			last_mode: data.last_mode || null,
			last_ms: data.last_ms != null ? +data.last_ms : null
		};
	}
	catch (error) {
		return { last_ts: 0, count: 0, last_mode: null, last_ms: null };
	}
}

function write_recovery_state(state) {
	write_file_atomic(RECOVERY_FILE, sprintf("%J\n", state), 0600);
}

function reset_recovery_count() {
	let state = read_recovery_state();
	if (state.count != 0) {
		state.count = 0;
		write_recovery_state(state);
	}
}

function compute_recovery_cooldown(base_cooldown, fail_count) {
	if (fail_count <= 0)
		return 0;

	let base = base_cooldown >= 10 ? base_cooldown : DEFAULT_RECOVERY_COOLDOWN;
	let multipliers = [ 1, 2, 5, 10 ];
	let idx = fail_count - 1;
	if (idx >= length(multipliers))
		idx = length(multipliers) - 1;

	let delay = base * multipliers[idx];
	return delay > MAX_RECOVERY_COOLDOWN ? MAX_RECOVERY_COOLDOWN : delay;
}

function write_status(state, message, extra) {
	let rec = read_recovery_state();
	let data = {
		state: state,
		message: message,
		timestamp: time()
	};

	if (extra)
		for (let key in extra)
			data[key] = extra[key];

	if (rec.last_ts > 0) {
		data.last_recovery = rec.last_ts;
		if (rec.last_mode)
			data.recovery_mode = rec.last_mode;
		if (rec.last_ms != null)
			data.recovery_ms = rec.last_ms;
		data.recovery_count = rec.count;
	}

	write_file_atomic(STATUS_FILE, sprintf("%J\n", data), 0600);

	if (state != last_log_state) {
		log_message(state == "error" ? "err" : "notice",
			`${state}: ${message}`);
		last_log_state = state;
	}
}

function normalize_account(value) {
	let account = trim(value);

	if (substr(account, 0, length(ACCOUNT_PREFIX)) == ACCOUNT_PREFIX)
		account = substr(account, length(ACCOUNT_PREFIX));

	let suffix = index(account, "@");
	if (suffix >= 0)
		account = substr(account, 0, suffix);

	return `${ACCOUNT_PREFIX}${account}`;
}

function normalize_mac(raw) {
	let cleaned = "";

	for (let index = 0; index < length(raw); index++) {
		let character = substr(raw, index, 1);
		let byte = ord(character);

		if ((byte >= 48 && byte <= 57) ||
		    (byte >= 65 && byte <= 70) ||
		    (byte >= 97 && byte <= 102))
			cleaned += character;
	}

	if (length(cleaned) != 12)
		return null;

	let output = "";

	for (let index = 0; index < length(cleaned); index++) {
		let byte = ord(substr(cleaned, index, 1));
		output += chr(byte >= 97 && byte <= 102 ? byte - 32 : byte);
	}

	return output;
}

function status_extra(cfg, wan) {
	return {
		username: normalize_account(cfg.username),
		ip: wan.ip,
		mac: normalize_mac(wan.mac),
		device: wan.device,
		portal_ip: wan.portal_ip,
		probe_host: cfg.probe_enabled ? cfg.probe_host : null
	};
}

function read_mac(device) {
	if (!device)
		return null;

	let raw = read_file_all(`/sys/class/net/${device}/address`);
	if (!raw)
		return null;

	return normalize_mac(trim(raw));
}

function read_carrier(device) {
	if (!device)
		return true;

	let raw = read_file_all(`/sys/class/net/${device}/carrier`);
	if (!raw)
		return true;

	return trim(raw) == "1";
}

function nslookup_ipv4(output) {
	let saw_name = false;

	for (let line in split(output, "\n")) {
		line = trim(line);

		if (match(line, /^Name:/))
			saw_name = true;

		let matched = match(line, /^Address:\s*([0-9.]+)/);
		if (saw_name && matched)
			return matched[1];
	}

	return null;
}

function resolve_host(host, servers) {
	if (match(host, /^[0-9.]+$/))
		return host;

	for (let server in servers) {
		let result = run_capture(["nslookup", host, server]);

		if (result.code == 0) {
			let address = nslookup_ipv4(result.output);
			if (address)
				return address;
		}
	}

	return null;
}

function get_wan_info(cfg, skip_dns) {
	let info = {
		interface: cfg.interface,
		device: cfg.interface,
		proto: "",
		ip: null,
		mac: null,
		gateway: null,
		carrier: true,
		dns_servers: [],
		portal_ip: cached_portal_ip || PORTAL_FALLBACK_IP
	};

	let result = run_capture([
		"ubus", "call", `network.interface.${cfg.interface}`, "status"
	]);

	if (result.code == 0 && length(trim(result.output))) {
		try {
			let status = json(result.output);

			if (status.proto)
				info.proto = `${status.proto}`;

			if (status.l3_device)
				info.device = status.l3_device;
			else if (status.device)
				info.device = status.device;

			if (status["ipv4-address"] && length(status["ipv4-address"]))
				info.ip = status["ipv4-address"][0].address;

			if (status["dns-server"])
				info.dns_servers = status["dns-server"];

			if (status.route) {
				for (let route in status.route) {
					if (route.target == "0.0.0.0" && route.mask == 0 && route.nexthop) {
						info.gateway = route.nexthop;
						break;
					}
				}
			}

			info.mac = read_mac(status.device) ||
				read_mac(status.l3_device) ||
				read_mac(info.device);
		}
		catch (error) {
			info.error = `无法解析 WAN 状态: ${error}`;
		}
	}

	info.carrier = read_carrier(info.device);

	if (!info.mac)
		info.mac = read_mac(info.device) || read_mac(cfg.interface);

	if (!info.ip) {
		let address = run_capture([
			"ip", "-4", "-o", "addr", "show", "dev", info.device
		]);

		if (address.code == 0) {
			let matched = match(address.output, /inet ([0-9.]+)\//);
			if (matched)
				info.ip = matched[1];
		}
	}

	if (!skip_dns) {
		let resolved = resolve_host(PORTAL_HOST, info.dns_servers);
		if (resolved) {
			cached_portal_ip = resolved;
			info.portal_ip = resolved;
		}
	}

	if (!info.ip)
		info.error = `未从接口 ${cfg.interface} 获取到 IPv4 地址`;
	else if (!info.mac)
		info.error = `未从接口 ${cfg.interface} 获取到 MAC 地址`;

	return info;
}

function urlencode(value) {
	let output = "";

	for (let index = 0; index < length(value); index++) {
		let byte = byte_at(value, index);

		if ((byte >= 48 && byte <= 57) ||
		    (byte >= 65 && byte <= 90) ||
		    (byte >= 97 && byte <= 122) ||
		    byte == 45 || byte == 46 || byte == 95 || byte == 126)
			output += chr(byte);
		else
			output += sprintf("%%%02X", byte);
	}

	return output;
}

function curl_base(cfg, wan, fast_mode) {
	let connect_t = fast_mode ? FAST_CONNECT_TIMEOUT : CONNECT_TIMEOUT;
	let request_t = fast_mode ? FAST_REQUEST_TIMEOUT : REQUEST_TIMEOUT;

	let argv = [
		"/usr/bin/curl",
		"-4",
		"--noproxy", "*",
		"--silent",
		"--show-error",
		"--connect-timeout", `${connect_t}`,
		"--max-time", `${request_t}`
	];

	let device = wan && wan.device ? wan.device : cfg.interface;
	if (device) {
		push(argv, "--interface");
		push(argv, device);
	}

	return argv;
}

function curl_add_resolve(argv, wan, url) {
	let matched = match(url, /^(https?):\/\/([A-Za-z0-9._-]+):([0-9]+)/);
	let host;
	let port;

	if (matched) {
		host = matched[2];
		port = matched[3];
	}
	else {
		matched = match(url, /^(https?):\/\/([A-Za-z0-9._-]+)/);
		if (!matched)
			return;

		host = matched[2];
		port = matched[1] == "https" ? "443" : "80";
	}

	if (host != PORTAL_HOST || !wan.portal_ip)
		return;

	push(argv, "--resolve");
	push(argv, `${host}:${port}:${wan.portal_ip}`);
}

function build_curl_get_argv(cfg, wan, url, pairs, insecure, fast_mode) {
	let argv = curl_base(cfg, wan, fast_mode);
	curl_add_resolve(argv, wan, url);
	if (insecure)
		push(argv, "--insecure");
	push(argv, "--get");

	for (let index = 0; index < length(pairs); index++) {
		push(argv, "--data-urlencode");
		push(argv, `${pairs[index].key}=${pairs[index].value}`);
	}

	push(argv, url);
	return argv;
}

function curl_get(cfg, wan, url, pairs, fast_mode) {
	let result = run_capture(build_curl_get_argv(cfg, wan, url, pairs, false, fast_mode));
	if (result.code == 60) {
		log_message("warn", "TLS 证书校验失败 (curl 60，可能因设备尚未同步时间)，自动使用 --insecure 重试");
		return run_capture(build_curl_get_argv(cfg, wan, url, pairs, true, fast_mode));
	}

	return result;
}

function ping_host(device, host, timeout_sec) {
	if (!host)
		return false;

	let argv = [ "/bin/ping" ];
	if (device) {
		push(argv, "-I");
		push(argv, device);
	}
	push(argv, "-c");
	push(argv, "1");
	push(argv, "-W");
	push(argv, `${timeout_sec || 1}`);
	push(argv, host);

	return run_capture(argv).code == 0;
}

function parse_jsonp(text) {
	let value = trim(text);

	if (!length(value))
		return null;

	try {
		return json(value);
	}
	catch (error) {
		let matched = match(value, /^\s*[^\(]*\((.*)\)\s*;?\s*$/);

		if (!matched)
			return null;

		try {
			return json(matched[1]);
		}
		catch (inner_error) {
			return null;
		}
	}
}

function first_value(object, keys) {
	for (let key in keys) {
		if (object && object[key] != null && `${object[key]}` != "")
			return object[key];
	}

	return null;
}

function response_success(object) {
	if (!object)
		return false;

	let result = first_value(object, [ "result", "code", "status" ]);
	let success = first_value(object, [ "success", "ok" ]);

	if (success === true || `${success}` == "true" || `${success}` == "1")
		return true;

	return result == 1 || `${result}` == "1" ||
		ascii_lower(`${result}`) == "ok" ||
		ascii_lower(`${result}`) == "success";
}

function response_message(object, text) {
	let message = first_value(object, [
		"msg", "message", "error_msg", "errorMsg", "res", "error"
	]);

	if (message != null)
		return `${message}`;

	let shortened = trim(text);
	return length(shortened) > 160 ? substr(shortened, 0, 160) : shortened;
}

function build_login_pairs(cfg, wan) {
	let mac = normalize_mac(wan.mac);

	return [
		{ key: "callback", value: LOGIN_CALLBACK },
		{ key: "login_method", value: LOGIN_METHOD },
		{ key: "user_account", value: normalize_account(cfg.username) },
		{ key: "user_password", value: cfg.password },
		{ key: "wlan_user_ip", value: wan.ip },
		{ key: "wlan_user_ipv6", value: "" },
		{ key: "wlan_user_mac", value: mac },
		{ key: "wlan_ac_ip", value: GATEWAY_IP },
		{ key: "wlan_ac_name", value: GATEWAY_NAME },
		{ key: "jsVersion", value: JS_VERSION },
		{ key: "terminal_type", value: TERMINAL_TYPE },
		{ key: "lang", value: "zh-cn" },
		{ key: "v", value: `${time()}` }
	];
}

function check_online(cfg, wan, fast_mode) {
	let result = curl_get(cfg, wan, STATUS_URL, [
		{ key: "callback", value: "dr_status" },
		{ key: "jsVersion", value: JS_VERSION },
		{ key: "v", value: `${time()}` }
	], fast_mode);

	if (result.code != 0)
		return {
			state: "unknown",
			curl_code: result.code,
			message: `在线状态接口请求失败 (curl ${result.code})`
		};

	let data = parse_jsonp(result.output);
	if (!data)
		return { state: "unknown", curl_code: 0, message: "在线状态接口返回无法解析" };

	if (response_success(data))
		return { state: "online", data: data };

	return { state: "offline", data: data };
}

function login(cfg, wan, fast_mode) {
	let result = curl_get(
		cfg,
		wan,
		`${PORTAL_BASE_URL}${LOGIN_PATH}`,
		build_login_pairs(cfg, wan),
		fast_mode
	);

	if (result.code != 0)
		return {
			ok: false,
			message: `登录请求失败 (curl ${result.code})`
		};

	let data = parse_jsonp(result.output);

	if (response_success(data))
		return { ok: true, message: "认证接口返回成功" };

	return {
		ok: false,
		message: `认证接口拒绝: ${response_message(data, result.output)}`
	};
}

function login_and_verify(cfg, wan, fast_mode) {
	write_status("authenticating", "检测到离线，正在认证", status_extra(cfg, wan));

	let auth = login(cfg, wan, fast_mode);
	if (!auth.ok) {
		write_status("error", auth.message, status_extra(cfg, wan));
		return false;
	}

	let max_attempts = fast_mode ? 4 : 5;
	let retry_sleep = fast_mode ? 350 : 1000;

	for (let attempt = 0; attempt < max_attempts; attempt++) {
		if (attempt > 0)
			sleep(retry_sleep);

		let verified = check_online(cfg, wan, fast_mode);
		if (verified.state == "online") {
			write_status("online", "认证成功并已确认在线", status_extra(cfg, wan));
			return true;
		}

		if (attempt == 0)
			sleep(150);
	}

	write_status("error", "认证接口返回成功，但在线检查仍未通过", status_extra(cfg, wan));
	return false;
}

function split_nul_tokens(raw) {
	let tokens = [];
	if (!raw)
		return tokens;

	let current = "";
	for (let index = 0; index < length(raw); index++) {
		let byte = byte_at(raw, index);
		if (byte == 0) {
			if (length(current) > 0) {
				push(tokens, current);
				current = "";
			}
		}
		else {
			current += chr(byte);
		}
	}
	if (length(current) > 0)
		push(tokens, current);

	return tokens;
}

function extract_udhcpc_extra_args(tokens) {
	let extra = [];
	let i = 0;

	while (i < length(tokens)) {
		let tok = tokens[i];
		if ((tok == "-x" || tok == "-V" || tok == "-F") && i + 1 < length(tokens)) {
			push(extra, tok);
			push(extra, tokens[i + 1]);
			i += 2;
			continue;
		}
		if (length(tok) > 2 && (substr(tok, 0, 2) == "-x" || substr(tok, 0, 2) == "-V" || substr(tok, 0, 2) == "-F")) {
			push(extra, tok);
			i++;
			continue;
		}
		if (tok == "-C") {
			push(extra, tok);
			i++;
			continue;
		}
		i++;
	}

	return extra;
}

function find_udhcpc_instance(device, iface) {
	let candidates = [];
	if (device)
		push(candidates, `/var/run/udhcpc-${device}.pid`);
	if (iface && iface != device)
		push(candidates, `/var/run/udhcpc-${iface}.pid`);

	for (let pidfile in candidates) {
		let pid_raw = read_file_all(pidfile);
		if (!pid_raw)
			continue;

		let pid = trim(pid_raw);
		if (!match(pid, /^[0-9]+$/))
			continue;

		let cmd_raw = read_file_all(`/proc/${pid}/cmdline`);
		if (!cmd_raw)
			continue;

		let tokens = split_nul_tokens(cmd_raw);
		if (length(tokens) && index(tokens[0], "udhcpc") >= 0) {
			return {
				pid: +pid,
				extra_args: extract_udhcpc_extra_args(tokens)
			};
		}
	}

	return { pid: null, extra_args: [] };
}

function ensure_dhcp_hook() {
	let script =
		"#!/bin/sh\n" +
		"if [ \"$1\" = \"bound\" ] || [ \"$1\" = \"renew\" ]; then\n" +
		`    printf '%s\\n' \"$ip\" > ${DHCP_IP_FILE}\n` +
		"fi\n" +
		"exit 0\n";
	write_file_atomic(DHCP_HOOK_FILE, script, 0700);
	let clear = fs.open(DHCP_IP_FILE, "w", 0600);
	if (clear)
		clear.close();
}

function recover_wan_dhcp(cfg, wan, test_only) {
	if (!test_only) {
		if (!cfg.wan_recovery)
			return { ok: false, skipped: true, reason: "disabled" };
		if (wan.proto && wan.proto != "dhcp")
			return { ok: false, skipped: true, reason: "not-dhcp" };
		if (!wan.carrier)
			return { ok: false, skipped: true, reason: "no-carrier" };

		let rec = read_recovery_state();
		let wait_sec = compute_recovery_cooldown(cfg.recovery_cooldown, rec.count);
		let elapsed = time() - rec.last_ts;
		if (rec.count > 0 && elapsed < wait_sec) {
			let remain = wait_sec - elapsed;
			return { ok: false, skipped: true, reason: `cooldown(${remain}s)` };
		}

		rec.last_ts = time();
		rec.count = rec.count + 1;
		write_recovery_state(rec);
	}

	let start_ms = read_uptime_ms();
	let gw_ok = wan.gateway ? ping_host(wan.device, wan.gateway, 1) : false;

	log_message("warn", sprintf(
		"检测到 WAN 链路假死 (目标 %s 与 Portal 均不可达, gateway=%s可达=%s)，开始原地广播 DHCP 重建绑定",
		cfg.probe_host, wan.gateway || "unknown", gw_ok ? "yes" : "no"
	));

	// Level 1: flush stale neighbor entry + in-place broadcast DHCP DORA without tearing down wan
	run_capture([ "ip", "neigh", "flush", "dev", wan.device ]);
	ensure_dhcp_hook();

	let inst = find_udhcpc_instance(wan.device, cfg.interface);
	let extra_summary = join(" ", inst.extra_args);
	let argv = [
		"/sbin/udhcpc",
		"-i", wan.device,
		"-f", "-n", "-q",
		"-t", "2",
		"-T", "1"
	];
	if (wan.ip) {
		push(argv, "-r");
		push(argv, wan.ip);
	}
	for (let arg in inst.extra_args)
		push(argv, arg);
	push(argv, "-s");
	push(argv, DHCP_HOOK_FILE);

	let dhcp_res = run_capture(argv);
	let dhcp_ms = read_uptime_ms() - start_ms;
	let obtained_ip = trim(read_file_all(DHCP_IP_FILE) || "");

	if (dhcp_res.code == 0 && length(obtained_ip) > 0 && obtained_ip == wan.ip) {
		let verified_online = false;
		let check = check_online(cfg, wan, true);
		if (check.state == "online")
			verified_online = true;
		else if (check.state == "offline")
			verified_online = login_and_verify(cfg, wan, true);

		if (verified_online) {
			let total_ms = read_uptime_ms() - start_ms;
			let ping_ok = !cfg.probe_enabled || ping_host(wan.device, cfg.probe_host, 1);

			let rec_done = read_recovery_state();
			rec_done.last_ts = time();
			rec_done.last_mode = "dhcp-inplace";
			rec_done.last_ms = total_ms;
			if (ping_ok)
				rec_done.count = 0;
			write_recovery_state(rec_done);

			write_status("online", `WAN 绑定已原地自愈 (${total_ms}ms)`, status_extra(cfg, wan));
			log_message("notice", sprintf(
				"WAN 原地快速自愈成功: obtained_ip=%s, dhcp=%dms, total=%dms, probe_ok=%s",
				obtained_ip, dhcp_ms, total_ms, ping_ok ? "yes" : "no"
			));

			if (inst.pid)
				run_capture([ "/bin/kill", "-USR1", `${inst.pid}` ]);

			return {
				ok: true,
				mode: "dhcp-inplace",
				obtained_ip: obtained_ip,
				extra_args: extra_summary,
				dhcp_ms: dhcp_ms,
				total_ms: total_ms,
				ping_ok: ping_ok
			};
		}
	}

	if (test_only && (length(obtained_ip) == 0 || obtained_ip == wan.ip)) {
		return {
			ok: false,
			mode: "dhcp-inplace-failed",
			obtained_ip: obtained_ip,
			extra_args: extra_summary,
			dhcp_code: dhcp_res.code,
			dhcp_ms: dhcp_ms,
			total_ms: read_uptime_ms() - start_ms
		};
	}

	// Level 2 fallback: IP changed or in-place auth did not succeed -> full ifup wan
	let reason = (length(obtained_ip) > 0 && obtained_ip != wan.ip) ?
		`DHCP IP 变更 (${wan.ip} -> ${obtained_ip})` :
		`原地自愈未通 (dhcp_code=${dhcp_res.code}, obtained=${obtained_ip || "none"})`;

	log_message("warn", `${reason}，降级执行 ifup ${cfg.interface}`);
	let rec_fb = read_recovery_state();
	rec_fb.last_ts = time();
	rec_fb.last_mode = "ifup-fallback";
	rec_fb.last_ms = read_uptime_ms() - start_ms;
	write_recovery_state(rec_fb);

	run_capture([ "/sbin/ifup", cfg.interface ]);
	return { ok: false, mode: "ifup-fallback", obtained_ip: obtained_ip, extra_args: extra_summary, reason: reason };
}

function validate_config(cfg) {
	if (!cfg.username)
		die("账号不能为空\n");
	if (!cfg.password)
		die("密码不能为空\n");
	if (!match(cfg.interface, /^[A-Za-z0-9_.:-]+$/))
		die("WAN 接口名称无效\n");

	if (cfg.interval < 10)
		cfg.interval = 10;
	if (cfg.interval > 3600)
		cfg.interval = 3600;

	if (cfg.probe_interval < 2)
		cfg.probe_interval = 2;
	if (cfg.probe_interval > 300)
		cfg.probe_interval = 300;

	if (cfg.recovery_cooldown < 10)
		cfg.recovery_cooldown = 10;
	if (cfg.recovery_cooldown > 3600)
		cfg.recovery_cooldown = 3600;
}

function ensure_online(cfg, probe_only, fast_mode) {
	let wan = get_wan_info(cfg, fast_mode);

	if (!wan.ip || !wan.mac) {
		write_status("error", wan.error || "无法读取 WAN IP/MAC");
		return false;
	}

	let current = check_online(cfg, wan, fast_mode);

	if (current.state == "online") {
		write_status("online", "校园网已在线", status_extra(cfg, wan));
		return true;
	}

	if (current.state == "unknown") {
		write_status("error", current.message || "无法判断校园网在线状态", status_extra(cfg, wan));
		return false;
	}

	if (probe_only) {
		write_status("offline", "校园网离线（探针模式未认证）", status_extra(cfg, wan));
		return false;
	}

	return login_and_verify(cfg, wan, fast_mode);
}

function run_recover_test(cfg) {
	let wan = get_wan_info(cfg, false);
	if (!wan.ip || !wan.mac) {
		printf("recover_test=failed error=%s\n", wan.error || "no-wan");
		return 1;
	}

	let res = recover_wan_dhcp(cfg, wan, true);
	printf("recover_test=%s mode=%s expected_ip=%s obtained_ip=%s extra_args=\"%s\" dhcp_ms=%s total_ms=%s ping_ok=%s\n",
		res.ok ? "ok" : "failed",
		res.mode || "unknown",
		wan.ip,
		res.obtained_ip || "none",
		res.extra_args || "",
		res.dhcp_ms != null ? `${res.dhcp_ms}` : "-1",
		res.total_ms != null ? `${res.total_ms}` : "-1",
		res.ping_ok ? "true" : "false"
	);
	return res.ok ? 0 : 1;
}

function selftest() {
	let cfg = {
		username: "student001",
		password: "dummy"
	};
	let wan = {
		ip: "10.1.2.3",
		mac: "AA:BB:CC:DD:EE:FF",
		device: "wan",
		portal_ip: PORTAL_FALLBACK_IP
	};
	let pairs = build_login_pairs(cfg, wan);
	let account_ok = false;
	let ip_ok = false;
	let mac_ok = false;
	let gateway_ip_ok = false;
	let gateway_name_ok = false;
	let method_ok = false;

	for (let index = 0; index < length(pairs); index++) {
		if (pairs[index].key == "user_account" &&
		    pairs[index].value == ",0,student001")
			account_ok = true;
		if (pairs[index].key == "wlan_user_ip" &&
		    pairs[index].value == "10.1.2.3")
			ip_ok = true;
		if (pairs[index].key == "wlan_user_mac" &&
		    pairs[index].value == "AABBCCDDEEFF")
			mac_ok = true;
		if (pairs[index].key == "wlan_ac_ip" &&
		    pairs[index].value == "192.168.130.254")
			gateway_ip_ok = true;
		if (pairs[index].key == "wlan_ac_name" &&
		    pairs[index].value == "ME60-X8-1")
			gateway_name_ok = true;
		if (pairs[index].key == "login_method" &&
		    pairs[index].value == "1")
			method_ok = true;
	}

	let normalize_ok =
		normalize_account("student001@isp") == ",0,student001" &&
		normalize_account(",0,student001") == ",0,student001";
	let url_ok = urlencode("a b+c&d") == "a%20b%2Bc%26d";
	let jsonp_ok = response_success(parse_jsonp('dr_login({"result":1});'));

	let fake_cmd = join(chr(0), [
		"udhcpc", "-p", "/var/run/udhcpc-wan.pid", "-s", "/lib/netifd/dhcp.script",
		"-f", "-t", "0", "-i", "wan", "-x", "hostname:1sTest", "-x", "0x3d:ff010203", "-C", ""
	]);
	let extra = extract_udhcpc_extra_args(split_nul_tokens(fake_cmd));
	let udhcpc_args_ok =
		length(extra) == 5 &&
		extra[0] == "-x" && extra[1] == "hostname:1sTest" &&
		extra[2] == "-x" && extra[3] == "0x3d:ff010203" &&
		extra[4] == "-C";

	let cooldown_ok =
		compute_recovery_cooldown(60, 0) == 0 &&
		compute_recovery_cooldown(60, 1) == 60 &&
		compute_recovery_cooldown(60, 2) == 120 &&
		compute_recovery_cooldown(60, 3) == 300 &&
		compute_recovery_cooldown(60, 4) == 600 &&
		compute_recovery_cooldown(60, 9) == 600;

	let probe_host_ok =
		validate_probe_host("223.5.5.5") == "223.5.5.5" &&
		validate_probe_host("119.29.29.29") == "119.29.29.29" &&
		validate_probe_host("bad host;rm -rf") == DEFAULT_PROBE_HOST;

	let extra_obj = status_extra(cfg, wan);
	let status_extra_ok =
		extra_obj.username == ",0,student001" &&
		extra_obj.mac == "AABBCCDDEEFF";
	let uptime_ok = read_uptime_ms() > 0;

	let ok = account_ok && ip_ok && mac_ok &&
		gateway_ip_ok && gateway_name_ok &&
		method_ok && normalize_ok && url_ok && jsonp_ok &&
		udhcpc_args_ok && cooldown_ok && probe_host_ok && status_extra_ok && uptime_ok;

	printf("selftest=%s account=%s ip=%s mac=%s gateway_ip=%s gateway_name=%s method=%s normalize=%s url=%s jsonp=%s udhcpc_args=%s cooldown=%s probe_host=%s status_extra=%s uptime=%s\n",
		ok ? "ok" : "failed",
		account_ok ? "ok" : "failed",
		ip_ok ? "ok" : "failed",
		mac_ok ? "ok" : "failed",
		gateway_ip_ok ? "ok" : "failed",
		gateway_name_ok ? "ok" : "failed",
		method_ok ? "ok" : "failed",
		normalize_ok ? "ok" : "failed",
		url_ok ? "ok" : "failed",
		jsonp_ok ? "ok" : "failed",
		udhcpc_args_ok ? "ok" : "failed",
		cooldown_ok ? "ok" : "failed",
		probe_host_ok ? "ok" : "failed",
		status_extra_ok ? "ok" : "failed",
		uptime_ok ? "ok" : "failed");

	return ok ? 0 : 1;
}

function handle_probe_outage(cfg) {
	let wan = get_wan_info(cfg, true);
	if (!wan.ip || !wan.mac) {
		write_status("error", wan.error || "无法读取 WAN IP/MAC");
		return false;
	}

	let current = check_online(cfg, wan, true);

	if (current.state == "offline")
		return login_and_verify(cfg, wan, true);

	if (current.state == "online") {
		log_message("warn", `探测目标 ${cfg.probe_host} 暂不可达，但校园网处于在线状态，保持连接`);
		return true;
	}

	// Both probe_host AND portal unreachable -> try fast <3s in-place DHCP recovery
	let rec_res = recover_wan_dhcp(cfg, wan, false);
	if (rec_res.ok)
		return true;

	if (rec_res.skipped && rec_res.reason != "disabled") {
		write_status("error", `${current.message || "外网与认证均不可达"} (自愈冷却中: ${rec_res.reason})`,
			status_extra(cfg, wan));
	}
	else {
		write_status("error", current.message || "外网与认证接口均不可达", status_extra(cfg, wan));
	}
	return false;
}

function main() {
	let mode = ARGV[0] || "once";

	if (mode == "selftest")
		return selftest();

	let cfg = load_config();
	validate_config(cfg);

	if (mode == "probe")
		return ensure_online(cfg, true, false) ? 0 : 1;

	if (mode == "once")
		return ensure_online(cfg, false, false) ? 0 : 1;

	if (mode == "recover-test")
		return run_recover_test(cfg);

	if (mode != "daemon")
		die("用法: campus-portal.uc [selftest|probe|once|recover-test|daemon]\n");

	let backoff = [ 15, 30, 60, 120, 300 ];
	let failures = 0;
	let unknown_streak = 0;
	let portal_elapsed = 0;
	let online = false;

	try {
		online = ensure_online(cfg, false, false);
		if (online)
			reset_recovery_count();
	}
	catch (error) {
		write_status("error", `未处理异常: ${error}`);
	}

	while (true) {
		if (!cfg.probe_enabled) {
			if (online) {
				failures = 0;
				unknown_streak = 0;
				sleep(cfg.interval * 1000);
			}
			else {
				let index = failures < length(backoff) ? failures : length(backoff) - 1;
				sleep(backoff[index] * 1000);
				failures++;
			}

			try {
				online = ensure_online(cfg, false, false);
				if (online) {
					reset_recovery_count();
					unknown_streak = 0;
				}
				else {
					unknown_streak++;
					if (cfg.wan_recovery && unknown_streak >= 3) {
						let wan = get_wan_info(cfg, true);
						if (!ping_host(wan.device, cfg.probe_host, 1)) {
							let rec_res = recover_wan_dhcp(cfg, wan, false);
							if (rec_res.ok) {
								online = true;
								failures = 0;
								unknown_streak = 0;
							}
						}
					}
				}
			}
			catch (error) {
				write_status("error", `未处理异常: ${error}`);
				online = false;
			}
			continue;
		}

		// Fast ICMP keepalive mode
		if (online) {
			sleep(cfg.probe_interval * 1000);
			portal_elapsed += cfg.probe_interval;

			try {
				let wan = get_wan_info(cfg, true);
				if (!wan.ip || !wan.mac) {
					online = false;
					failures = 0;
					continue;
				}

				if (ping_host(wan.device, cfg.probe_host, 1)) {
					failures = 0;
					reset_recovery_count();

					if (portal_elapsed >= cfg.interval) {
						portal_elapsed = 0;
						let routine_ok = ensure_online(cfg, false, false);
						if (!routine_ok) {
							if (ping_host(wan.device, cfg.probe_host, 1)) {
								log_message("warn", `例行检查异常，但公网 ${cfg.probe_host} 正常，保持在线`);
								online = true;
							}
							else {
								online = false;
							}
						}
					}
					continue;
				}

				// Transient packet drop guard: quick second ping after 300ms
				sleep(300);
				if (ping_host(wan.device, cfg.probe_host, 1)) {
					failures = 0;
					continue;
				}

				// Confirmed outage -> classify immediately (offline -> login, dead link -> <3s in-place DHCP)
				online = handle_probe_outage(cfg);
				portal_elapsed = 0;
				if (online)
					failures = 0;
			}
			catch (error) {
				write_status("error", `未处理异常: ${error}`);
				online = false;
			}
		}
		else {
			let index = failures < length(backoff) ? failures : length(backoff) - 1;
			let wait_s = failures == 0 ? cfg.probe_interval : backoff[index];
			sleep(wait_s * 1000);
			failures++;

			try {
				online = handle_probe_outage(cfg);
				portal_elapsed = 0;
				if (online)
					failures = 0;
			}
			catch (error) {
				write_status("error", `未处理异常: ${error}`);
				online = false;
			}
		}
	}
}

exit(main());
