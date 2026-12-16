#!/usr/bin/ucode

import * as fs from "fs";

const APP = "campus-portal";
const STATUS_FILE = "/tmp/campus-portal.status";
const RECOVERY_FILE = "/tmp/campus-portal.recovery";
const PAUSED_FILE = "/tmp/campus-portal.paused";
const LOCK_DIR = "/tmp/campus-portal.lock";
const AUTH_BACKOFF_FILE = "/tmp/campus-portal.auth";
const DHCP_HOOK_FILE = "/tmp/campus-portal-dhcp-hook.sh";
const DHCP_IP_FILE = "/tmp/campus-portal-dhcp.ip";

const PORTAL_BASE_URL = "https://login.csust.edu.cn:802";
const PORTAL_HOST = "login.csust.edu.cn";
const PORTAL_FALLBACK_IP = "192.168.7.221";
const LOGIN_PATH = "/eportal/portal/login";
const LOGOUT_PATH = "/eportal/portal/logout";
const STATUS_URL = "https://login.csust.edu.cn/drcom/chkstatus";

const ACCOUNT_PREFIX = ",0,";
const GATEWAY_IP = "192.168.130.254";
const GATEWAY_NAME = "ME60-X8-1";
const JS_VERSION = "4.2.1";
const TERMINAL_TYPE = "1";
const LOGIN_METHOD = "1";
const LOGIN_CALLBACK = "dr_login";
const LOGOUT_CALLBACK = "dr_logout";
const DEFAULT_AC_LOGOUT = "0";
const DEFAULT_REGISTER_MODE = "1";
const DEFAULT_VLAN_ID = "1";

const CONNECT_TIMEOUT = 5;
const REQUEST_TIMEOUT = 12;
const FAST_CONNECT_TIMEOUT = 2;
const FAST_REQUEST_TIMEOUT = 4;

const DEFAULT_INTERVAL = 180;
const DEFAULT_PROBE_HOST = "223.5.5.5";
const DEFAULT_PROBE_INTERVAL = 5;
const DEFAULT_RECOVERY_COOLDOWN = 60;
const MAX_RECOVERY_COOLDOWN = 600;
const AUTH_REJECT_BACKOFF = [ 60, 120, 300, 600 ];

let last_log_state = null;
let last_log_message = null;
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

function current_pid() {
	let raw = read_file_all("/proc/self/stat");
	if (raw) {
		let matched = match(trim(raw), /^([0-9]+)/);
		if (matched)
			return matched[1];
	}

	return null;
}

function stderr_summary(raw) {
	let text = replace(`${raw || ""}`, /[\r\n\t]+/g, " ");
	text = replace(text, /\s+/g, " ");
	text = trim(text);
	text = replace(text, /^curl:\s*\([0-9]+\)\s*/, "");
	text = trim(text);
	return length(text) > 120 ? substr(text, 0, 120) : text;
}

function run_capture_stderr(argv) {
	let command = [];

	for (let index = 0; index < length(argv); index++) {
		let value = replace(`${argv[index]}`, /'/g, "'\\''");
		push(command, `'${value}'`);
	}

	let pid = current_pid() || `${time()}`;
	let err_file = `/tmp/campus-portal-err.${pid}`;
	let err_quoted = replace(err_file, /'/g, "'\\''");
	let proc = fs.popen(`${join(" ", command)} 2>'${err_quoted}'`, "r");
	if (!proc) {
		fs.unlink(err_file);
		return { code: 127, output: "", stderr: "" };
	}

	let output = proc.read("all") || "";
	let code = proc.close();
	let stderr = read_file_all(err_file) || "";
	fs.unlink(err_file);

	return { code: code, output: output, stderr: stderr };
}

function format_curl_error(prefix, result) {
	let summary = stderr_summary(result ? result.stderr : "");
	if (length(summary) > 0)
		return `${prefix} (curl ${result.code}: ${summary})`;

	return `${prefix} (curl ${result.code})`;
}

function is_paused() {
	return fs.stat(PAUSED_FILE) != null;
}

function set_paused(reason) {
	let payload = {
		paused: true,
		timestamp: time(),
		reason: reason || "manual-logout"
	};
	return write_file_atomic(PAUSED_FILE, sprintf("%J\n", payload), 0600);
}

function clear_paused() {
	fs.unlink(PAUSED_FILE);
}

function lock_pid_alive() {
	let raw = read_file_all(`${LOCK_DIR}/pid`);
	if (!raw)
		return false;

	let pid = trim(raw);
	if (!match(pid, /^[0-9]+$/))
		return false;

	return fs.stat(`/proc/${pid}/stat`) != null;
}

function cleanup_stale_lock() {
	let info = fs.stat(LOCK_DIR);
	if (!info)
		return;

	if (lock_pid_alive())
		return;

	let age = time() - (info.mtime || 0);
	let has_pid_file = fs.stat(`${LOCK_DIR}/pid`) != null;
	if (has_pid_file || age > 60) {
		fs.unlink(`${LOCK_DIR}/pid`);
		fs.rmdir(LOCK_DIR);
	}
}

function acquire_lock(wait_ms) {
	let deadline = read_uptime_ms() + (wait_ms || 0);

	while (true) {
		if (fs.mkdir(LOCK_DIR, 0700)) {
			let pid = current_pid() || "0";
			let file = fs.open(`${LOCK_DIR}/pid`, "w", 0600);
			if (file) {
				file.write(`${pid}\n`);
				file.close();
			}
			return true;
		}

		cleanup_stale_lock();
		if (fs.mkdir(LOCK_DIR, 0700)) {
			let pid = current_pid() || "0";
			let file = fs.open(`${LOCK_DIR}/pid`, "w", 0600);
			if (file) {
				file.write(`${pid}\n`);
				file.close();
			}
			return true;
		}

		if (read_uptime_ms() >= deadline)
			return false;

		sleep(100);
	}
}

function release_lock() {
	fs.unlink(`${LOCK_DIR}/pid`);
	fs.rmdir(LOCK_DIR);
}

function first_value(object, keys) {
	for (let key in keys) {
		if (object && object[key] != null && `${object[key]}` != "")
			return object[key];
	}

	return null;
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

	if (state != last_log_state || message != last_log_message) {
		log_message(state == "error" ? "err" : "notice",
			`${state}: ${message}`);
		last_log_state = state;
		last_log_message = message;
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

function cred_fingerprint(username, password) {
	let input = `${normalize_account(username || "")}\n${password || ""}`;
	let h1 = 2166136261;
	let h2 = 5381;

	for (let index = 0; index < length(input); index++) {
		let b = byte_at(input, index);
		h1 = ((h1 ^ b) * 16777619) & 0xffffffff;
		h2 = (((h2 << 5) + h2) + b) & 0xffffffff;
	}

	return sprintf("%08x%08x", h1, h2);
}

function sanitize_response(raw, password) {
	let text = replace(`${raw || ""}`, /[\r\n\t]+/g, " ");
	text = replace(text, /\s+/g, " ");
	text = trim(text);

	if (password && length(password) > 0) {
		let pos = index(text, password);
		while (pos >= 0) {
			text = substr(text, 0, pos) + "***" + substr(text, pos + length(password));
			pos = index(text, password);
		}
	}

	return length(text) > 200 ? substr(text, 0, 200) : text;
}

function read_auth_backoff() {
	let raw = read_file_all(AUTH_BACKOFF_FILE);
	if (!raw)
		return { cred_fp: null, count: 0, next_ts: 0, last_code: null, last_msg: null };

	try {
		let data = json(raw);
		return {
			cred_fp: data.cred_fp || null,
			count: +(data.count || 0),
			next_ts: +(data.next_ts || 0),
			last_code: data.last_code != null ? `${data.last_code}` : null,
			last_msg: data.last_msg != null ? `${data.last_msg}` : null
		};
	}
	catch (error) {
		return { cred_fp: null, count: 0, next_ts: 0, last_code: null, last_msg: null };
	}
}

function write_auth_backoff(state) {
	write_file_atomic(AUTH_BACKOFF_FILE, sprintf("%J\n", state), 0600);
}

function clear_auth_backoff() {
	fs.unlink(AUTH_BACKOFF_FILE);
}

function compute_auth_reject_cooldown(fail_count) {
	if (fail_count <= 0)
		return 0;

	let idx = fail_count - 1;
	if (idx >= length(AUTH_REJECT_BACKOFF))
		idx = length(AUTH_REJECT_BACKOFF) - 1;

	return AUTH_REJECT_BACKOFF[idx];
}

function extract_account_id(value) {
	let account = trim(`${value || ""}`);

	if (substr(account, 0, length(ACCOUNT_PREFIX)) == ACCOUNT_PREFIX)
		account = substr(account, length(ACCOUNT_PREFIX));

	let suffix = index(account, "@");
	if (suffix >= 0)
		account = substr(account, 0, suffix);

	return trim(account);
}

function extract_active_info(data) {
	let raw_uid = first_value(data, [ "uid", "AC" ]);
	let raw_ip = first_value(data, [ "v4ip", "v46ip" ]);
	let raw_mac = first_value(data, [ "olmac" ]);

	let active_uid = raw_uid != null ? trim(`${raw_uid}`) : null;
	if (active_uid == "")
		active_uid = null;

	let active_ip = raw_ip != null ? trim(`${raw_ip}`) : null;
	if (active_ip == "")
		active_ip = null;

	let active_mac = null;
	if (raw_mac != null) {
		let trimmed_mac = trim(`${raw_mac}`);
		if (length(trimmed_mac) > 0)
			active_mac = normalize_mac(trimmed_mac) || trimmed_mac;
	}

	return {
		active_uid: active_uid,
		active_ip: active_ip,
		active_mac: active_mac
	};
}

function is_account_mismatch(configured_username, active_uid) {
	let cfg_id = extract_account_id(configured_username);
	let online_id = extract_account_id(active_uid);

	return length(cfg_id) > 0 && length(online_id) > 0 && cfg_id != online_id;
}

function status_extra(cfg, wan, opts) {
	let configured = (cfg && cfg.username && length(trim(`${cfg.username}`)) > 0)
		? normalize_account(cfg.username)
		: "";
	let extra = {
		username: configured,
		configured_username: configured,
		ip: wan ? wan.ip : null,
		mac: wan && wan.mac ? normalize_mac(wan.mac) : null,
		device: wan ? wan.device : null,
		portal_ip: wan ? wan.portal_ip : null,
		probe_host: (cfg && cfg.probe_enabled) ? cfg.probe_host : null,
		paused: is_paused()
	};

	if (opts && opts.chk_data) {
		let active = extract_active_info(opts.chk_data);
		extra.active_uid = active.active_uid;
		extra.active_ip = active.active_ip;
		extra.active_mac = active.active_mac;
		extra.account_mismatch = is_account_mismatch(cfg ? cfg.username : "", active.active_uid);
	}

	if (opts && opts.auth_diag) {
		extra.auth_rejected = true;
		if (opts.auth_diag.ret_code != null)
			extra.last_auth_code = `${opts.auth_diag.ret_code}`;
		if (opts.auth_diag.msg != null)
			extra.last_auth_msg = `${opts.auth_diag.msg}`;
		if (opts.auth_diag.cooldown_until != null)
			extra.auth_cooldown_until = +opts.auth_diag.cooldown_until;
	}

	return extra;
}

function online_status_message(base_msg, extra) {
	if (extra && extra.account_mismatch)
		return `${base_msg}（当前在线账号 ${extra.active_uid} 与配置账号 ${extra.configured_username} 不一致）`;

	return base_msg;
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
	let result = run_capture_stderr(build_curl_get_argv(cfg, wan, url, pairs, false, fast_mode));
	if (result.code == 60) {
		log_message("warn", "TLS 证书校验失败 (curl 60，可能因设备尚未同步时间)，自动使用 --insecure 重试");
		return run_capture_stderr(build_curl_get_argv(cfg, wan, url, pairs, true, fast_mode));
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

function build_logout_pairs(cfg, wan) {
	let mac = (wan && wan.mac ? normalize_mac(wan.mac) : null) || "000000000000";

	return [
		{ key: "callback", value: LOGOUT_CALLBACK },
		{ key: "login_method", value: LOGIN_METHOD },
		{ key: "user_account", value: "drcom" },
		{ key: "user_password", value: "123" },
		{ key: "ac_logout", value: DEFAULT_AC_LOGOUT },
		{ key: "register_mode", value: DEFAULT_REGISTER_MODE },
		{ key: "wlan_user_ip", value: wan.ip },
		{ key: "wlan_user_ipv6", value: "" },
		{ key: "wlan_vlan_id", value: DEFAULT_VLAN_ID },
		{ key: "wlan_user_mac", value: mac },
		{ key: "wlan_ac_ip", value: GATEWAY_IP },
		{ key: "wlan_ac_name", value: GATEWAY_NAME },
		{ key: "jsVersion", value: JS_VERSION },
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
			message: format_curl_error("在线状态接口请求失败", result)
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
			auth_rejected: false,
			message: format_curl_error("登录请求失败", result)
		};

	let data = parse_jsonp(result.output);

	if (response_success(data))
		return { ok: true, data: data, message: "认证接口返回成功" };

	let res_val = first_value(data, [ "result", "code", "status" ]);
	let ret_code = first_value(data, [ "ret_code", "retCode", "errcode" ]);
	let ss5 = first_value(data, [ "ss5" ]);
	let msg = response_message(data, result.output);
	let code_tag = ret_code != null ? `${ret_code}` : (res_val != null ? `${res_val}` : null);

	log_message("err", sprintf(
		"认证被拒: account=%s ip=%s result=%s ret_code=%s ss5=%s msg=%s raw=%s",
		normalize_account(cfg.username),
		wan.ip || "-",
		res_val != null ? `${res_val}` : "-",
		ret_code != null ? `${ret_code}` : "-",
		ss5 != null ? `${ss5}` : "-",
		msg || "-",
		sanitize_response(result.output, cfg.password)
	));

	return {
		ok: false,
		auth_rejected: true,
		ret_code: code_tag,
		msg: msg,
		message: ret_code != null ? `认证接口拒绝 (${ret_code}): ${msg}` : `认证接口拒绝: ${msg}`
	};
}

function logout_portal(cfg, wan, fast_mode) {
	let result = curl_get(
		cfg,
		wan,
		`${PORTAL_BASE_URL}${LOGOUT_PATH}`,
		build_logout_pairs(cfg, wan),
		fast_mode
	);

	if (result.code != 0)
		return {
			ok: false,
			message: format_curl_error("下线请求失败", result)
		};

	let data = parse_jsonp(result.output);
	if (response_success(data))
		return { ok: true, data: data, message: response_message(data, result.output) || "下线接口返回成功" };

	return {
		ok: false,
		message: `下线接口拒绝: ${response_message(data, result.output)}`
	};
}

function logout_and_verify(cfg, wan, fast_mode) {
	let res = logout_portal(cfg, wan, fast_mode);
	let retry_sleep = fast_mode ? 400 : 500;

	for (let attempt = 0; attempt < 5; attempt++) {
		sleep(attempt == 0 ? 350 : retry_sleep);

		let verified = check_online(cfg, wan, fast_mode);
		if (verified.state == "offline")
			return { ok: true, data: verified.data };
	}

	let final_chk = check_online(cfg, wan, fast_mode);
	if (final_chk.state == "offline")
		return { ok: true, data: final_chk.data };

	log_message("warn", sprintf(
		"下线校验未确认离线: state=%s detail=%s",
		final_chk.state || "unknown",
		sanitize_response(res.message, "")
	));

	return {
		ok: false,
		chk_state: final_chk.state,
		chk_data: final_chk.data,
		message: res.ok ? "下线接口返回成功，但校园网仍处于在线状态（刚登录的会话在校园网侧可能需 2–3 分钟后才允许注销）" : res.message
	};
}

function login_and_verify(cfg, wan, fast_mode, respect_backoff) {
	let fp = cred_fingerprint(cfg.username, cfg.password);
	let ab = read_auth_backoff();

	if (ab.cred_fp && ab.cred_fp != fp) {
		clear_auth_backoff();
		ab = { cred_fp: fp, count: 0, next_ts: 0, last_code: null, last_msg: null };
	}

	if (respect_backoff && ab.count > 0 && ab.next_ts > time()) {
		let remain = ab.next_ts - time();
		write_status(
			"error",
			`认证被拒冷却中 (${remain}s 后重试): ${ab.last_msg || "请检查账号或运营商状态"}`,
			status_extra(cfg, wan, {
				auth_diag: {
					ret_code: ab.last_code,
					msg: ab.last_msg,
					cooldown_until: ab.next_ts
				}
			})
		);
		return {
			ok: false,
			auth_rejected: true,
			in_cooldown: true,
			ret_code: ab.last_code,
			msg: ab.last_msg,
			cooldown_until: ab.next_ts
		};
	}

	write_status("authenticating", "检测到离线，正在认证", status_extra(cfg, wan));

	let auth = login(cfg, wan, fast_mode);
	if (!auth.ok) {
		if (auth.auth_rejected) {
			let next_count = (ab.cred_fp == fp ? ab.count : 0) + 1;
			let delay = compute_auth_reject_cooldown(next_count);
			let next_ts = time() + delay;

			write_auth_backoff({
				cred_fp: fp,
				count: next_count,
				next_ts: next_ts,
				last_code: auth.ret_code,
				last_msg: auth.msg
			});

			write_status("error", auth.message, status_extra(cfg, wan, {
				auth_diag: {
					ret_code: auth.ret_code,
					msg: auth.msg,
					cooldown_until: next_ts
				}
			}));

			return {
				ok: false,
				auth_rejected: true,
				ret_code: auth.ret_code,
				msg: auth.msg,
				cooldown_until: next_ts
			};
		}

		write_status("error", auth.message, status_extra(cfg, wan));
		return { ok: false, auth_rejected: false };
	}

	let max_attempts = fast_mode ? 4 : 5;
	let retry_sleep = fast_mode ? 350 : 1000;

	for (let attempt = 0; attempt < max_attempts; attempt++) {
		if (attempt > 0)
			sleep(retry_sleep);

		let verified = check_online(cfg, wan, fast_mode);
		if (verified.state == "online") {
			clear_auth_backoff();
			let extra = status_extra(cfg, wan, { chk_data: verified.data });
			write_status("online", online_status_message("认证成功并已确认在线", extra), extra);
			return { ok: true, data: verified.data };
		}

		if (attempt == 0)
			sleep(150);
	}

	write_status("error", "认证接口返回成功，但在线检查仍未通过", status_extra(cfg, wan));
	return { ok: false, auth_rejected: false };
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
		let verified_data = null;
		let check = check_online(cfg, wan, true);
		if (check.state == "online") {
			verified_online = true;
			verified_data = check.data;
		}
		else if (check.state == "offline") {
			let lv = login_and_verify(cfg, wan, true, false);
			verified_online = lv.ok;
			verified_data = lv.data;
		}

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

			let extra = status_extra(cfg, wan, verified_data ? { chk_data: verified_data } : null);
			write_status("online", online_status_message(`WAN 绑定已原地自愈 (${total_ms}ms)`, extra), extra);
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

function validate_interface_only(cfg) {
	if (!match(cfg.interface, /^[A-Za-z0-9_.:-]+$/))
		die("WAN 接口名称无效\n");
}

function validate_config(cfg) {
	if (!cfg.username)
		die("账号不能为空\n");
	if (!cfg.password)
		die("密码不能为空\n");
	validate_interface_only(cfg);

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

function ensure_online(cfg, probe_only, fast_mode, respect_backoff) {
	let wan = get_wan_info(cfg, fast_mode);

	if (!wan.ip || !wan.mac) {
		write_status("error", wan.error || "无法读取 WAN IP/MAC", status_extra(cfg, wan));
		return false;
	}

	let current = check_online(cfg, wan, fast_mode);

	if (current.state == "online") {
		let extra = status_extra(cfg, wan, { chk_data: current.data });
		write_status("online", online_status_message("校园网已在线", extra), extra);
		return true;
	}

	if (current.state == "unknown") {
		write_status("error", current.message || "无法判断校园网在线状态", status_extra(cfg, wan));
		return false;
	}

	if (probe_only) {
		let extra = status_extra(cfg, wan);
		write_status("offline", "校园网离线（探针模式未认证）", extra);
		return false;
	}

	return login_and_verify(cfg, wan, fast_mode, respect_backoff).ok;
}

function write_paused_status(cfg) {
	let wan = get_wan_info(cfg, true);
	write_status("offline", "已手动下线，自动认证已暂停", status_extra(cfg, wan));
}

function run_logout(cfg) {
	if (!acquire_lock(15000)) {
		log_message("warn", "获取操作锁超时，无法执行手动下线");
		return 1;
	}

	let exit_code = 1;
	try {
		set_paused("manual-logout");
		let wan = get_wan_info(cfg, true);
		if (!wan.ip || !wan.mac) {
			write_status("error", wan.error || "无法读取 WAN IP/MAC", status_extra(cfg, wan));
			exit_code = 1;
		}
		else {
			let current = check_online(cfg, wan, true);
			if (current.state == "offline") {
				write_status("offline", "已手动下线，自动认证已暂停", status_extra(cfg, wan));
				exit_code = 0;
			}
			else {
				let res = logout_and_verify(cfg, wan, true);
				if (res.ok) {
					write_status("offline", "已手动下线，自动认证已暂停", status_extra(cfg, wan));
					exit_code = 0;
				}
				else if (res.chk_state == "online") {
					clear_paused();
					write_status("error", res.message || "下线失败，校园网仍在线", status_extra(cfg, wan, { chk_data: res.chk_data }));
					exit_code = 1;
				}
				else {
					write_status("error", res.message || "下线状态未确认，已暂停自动认证", status_extra(cfg, wan));
					exit_code = 1;
				}
			}
		}
	}
	catch (error) {
		write_status("error", `下线操作异常: ${error}`);
		exit_code = 1;
	}

	release_lock();
	return exit_code;
}

function run_relogin(cfg) {
	if (!acquire_lock(15000)) {
		log_message("warn", "获取操作锁超时，无法执行重新认证");
		return 1;
	}

	let exit_code = 1;
	try {
		clear_paused();
		clear_auth_backoff();
		let wan = get_wan_info(cfg, false);
		if (!wan.ip || !wan.mac) {
			write_status("error", wan.error || "无法读取 WAN IP/MAC", status_extra(cfg, wan));
			exit_code = 1;
		}
		else {
			write_status("authenticating", "正在下线旧会话并重新认证", status_extra(cfg, wan));
			let current = check_online(cfg, wan, true);

			if (current.state == "online") {
				let res = logout_and_verify(cfg, wan, true);
				if (!res.ok) {
					log_message("warn", sprintf(
						"下线未确认离线 (%s)，尝试直接以配置账号重新认证覆盖旧会话",
						res.message || "unknown"
					));
				}
			}

			let lv = login_and_verify(cfg, wan, true, false);
			if (lv.ok) {
				let extra = status_extra(cfg, wan, { chk_data: lv.data });
				if (extra.account_mismatch) {
					write_status(
						"error",
						`重新认证后当前在线账号仍为 ${extra.active_uid || "未知"}，与配置账号 ${extra.configured_username} 不一致`,
						extra
					);
					exit_code = 1;
				}
				else {
					reset_recovery_count();
					exit_code = 0;
				}
			}
		}
	}
	catch (error) {
		write_status("error", `重新认证异常: ${error}`);
		exit_code = 1;
	}

	release_lock();
	return exit_code;
}

function run_login(cfg) {
	if (!acquire_lock(15000)) {
		log_message("warn", "获取操作锁超时，无法执行认证");
		return 1;
	}

	let ok = false;
	try {
		clear_paused();
		clear_auth_backoff();
		ok = ensure_online(cfg, false, false, false);
		if (ok)
			reset_recovery_count();
	}
	catch (error) {
		write_status("error", `认证异常: ${error}`);
		ok = false;
	}

	release_lock();
	return ok ? 0 : 1;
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

	let extra_obj = status_extra(cfg, wan, { chk_data: { uid: "student001@telecom", v4ip: "10.1.2.3", olmac: "aa:bb:cc:dd:ee:ff" } });
	let status_extra_ok =
		extra_obj.username == ",0,student001" &&
		extra_obj.configured_username == ",0,student001" &&
		extra_obj.mac == "AABBCCDDEEFF" &&
		extra_obj.active_uid == "student001@telecom" &&
		extra_obj.active_mac == "AABBCCDDEEFF" &&
		extra_obj.account_mismatch == false;

	let logout_pairs = build_logout_pairs(cfg, wan);
	let logout_acct_ok = false;
	let logout_pw_ok = false;
	let logout_ac_ok = false;
	let logout_reg_ok = false;
	let logout_vlan_ok = false;
	let logout_mac_ok = false;
	let logout_gw_ip_ok = false;
	let logout_gw_name_ok = false;
	for (let index = 0; index < length(logout_pairs); index++) {
		if (logout_pairs[index].key == "user_account" && logout_pairs[index].value == "drcom")
			logout_acct_ok = true;
		if (logout_pairs[index].key == "user_password" && logout_pairs[index].value == "123")
			logout_pw_ok = true;
		if (logout_pairs[index].key == "ac_logout" && logout_pairs[index].value == "0")
			logout_ac_ok = true;
		if (logout_pairs[index].key == "register_mode" && logout_pairs[index].value == "1")
			logout_reg_ok = true;
		if (logout_pairs[index].key == "wlan_vlan_id" && logout_pairs[index].value == DEFAULT_VLAN_ID)
			logout_vlan_ok = true;
		if (logout_pairs[index].key == "wlan_user_mac" && logout_pairs[index].value == "AABBCCDDEEFF")
			logout_mac_ok = true;
		if (logout_pairs[index].key == "wlan_ac_ip" && logout_pairs[index].value == GATEWAY_IP)
			logout_gw_ip_ok = true;
		if (logout_pairs[index].key == "wlan_ac_name" && logout_pairs[index].value == GATEWAY_NAME)
			logout_gw_name_ok = true;
	}
	let logout_pairs_ok = logout_acct_ok && logout_pw_ok && logout_ac_ok &&
		logout_reg_ok && logout_vlan_ok && logout_mac_ok && logout_gw_ip_ok && logout_gw_name_ok;

	let mismatch_ok =
		extract_account_id(",0,student002") == "student002" &&
		extract_account_id("student001@telecom") == "student001" &&
		is_account_mismatch(",0,student002", "student001@telecom") == true &&
		is_account_mismatch(",0,student001", "student001@telecom") == false;

	let auth_cooldown_ok =
		compute_auth_reject_cooldown(0) == 0 &&
		compute_auth_reject_cooldown(1) == 60 &&
		compute_auth_reject_cooldown(2) == 120 &&
		compute_auth_reject_cooldown(3) == 300 &&
		compute_auth_reject_cooldown(4) == 600 &&
		compute_auth_reject_cooldown(9) == 600;

	let fp1 = cred_fingerprint("student001", "SecretPass1");
	let fp2 = cred_fingerprint(",0,student001", "SecretPass1");
	let fp3 = cred_fingerprint("student001", "SecretPass2");
	let fp_ok = length(fp1) == 16 && fp1 == fp2 && fp1 != fp3 && index(fp1, "SecretPass1") < 0;

	let sanitize_ok = index(sanitize_response("err password=SecretPass1\n", "SecretPass1"), "SecretPass1") < 0 &&
		index(sanitize_response("err password=SecretPass1\n", "SecretPass1"), "***") >= 0;

	let stderr_ok = stderr_summary("curl: (7) Failed to connect to 192.168.7.221 port 802: Network is unreachable\n") ==
		"Failed to connect to 192.168.7.221 port 802: Network is unreachable";

	let uptime_ok = read_uptime_ms() > 0;

	let ok = account_ok && ip_ok && mac_ok &&
		gateway_ip_ok && gateway_name_ok &&
		method_ok && normalize_ok && url_ok && jsonp_ok &&
		udhcpc_args_ok && cooldown_ok && probe_host_ok && status_extra_ok &&
		logout_pairs_ok && mismatch_ok && auth_cooldown_ok && fp_ok && sanitize_ok && stderr_ok && uptime_ok;

	printf("selftest=%s account=%s ip=%s mac=%s gateway_ip=%s gateway_name=%s method=%s normalize=%s url=%s jsonp=%s udhcpc_args=%s cooldown=%s probe_host=%s status_extra=%s logout_pairs=%s mismatch=%s auth_cooldown=%s fp=%s sanitize=%s stderr=%s uptime=%s\n",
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
		logout_pairs_ok ? "ok" : "failed",
		mismatch_ok ? "ok" : "failed",
		auth_cooldown_ok ? "ok" : "failed",
		fp_ok ? "ok" : "failed",
		sanitize_ok ? "ok" : "failed",
		stderr_ok ? "ok" : "failed",
		uptime_ok ? "ok" : "failed");

	return ok ? 0 : 1;
}

function handle_probe_outage(cfg) {
	let wan = get_wan_info(cfg, true);
	if (!wan.ip || !wan.mac) {
		write_status("error", wan.error || "无法读取 WAN IP/MAC", status_extra(cfg, wan));
		return false;
	}

	let current = check_online(cfg, wan, true);

	if (current.state == "offline")
		return login_and_verify(cfg, wan, true, true).ok;

	if (current.state == "online") {
		let extra = status_extra(cfg, wan, { chk_data: current.data });
		if (extra.account_mismatch)
			write_status("online", online_status_message("校园网已在线", extra), extra);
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

function sleep_interruptible(total_ms) {
	let remaining = total_ms;
	while (remaining > 0) {
		if (is_paused())
			return false;
		let chunk = remaining > 1000 ? 1000 : remaining;
		sleep(chunk);
		remaining -= chunk;
	}
	return !is_paused();
}

function auth_backoff_wait_sec(cfg) {
	let ab = read_auth_backoff();
	let fp = cred_fingerprint(cfg.username, cfg.password);
	if (ab.cred_fp != fp || ab.count <= 0)
		return 0;

	let remain = ab.next_ts - time();
	return remain > 0 ? remain : 0;
}

function main() {
	let mode = ARGV[0] || "once";

	if (mode == "selftest")
		return selftest();

	let cfg = load_config();

	if (mode == "logout") {
		validate_interface_only(cfg);
		return run_logout(cfg);
	}

	validate_config(cfg);

	if (mode == "probe")
		return ensure_online(cfg, true, false, false) ? 0 : 1;

	if (mode == "once" || mode == "login")
		return run_login(cfg);

	if (mode == "relogin")
		return run_relogin(cfg);

	if (mode == "recover-test")
		return run_recover_test(cfg);

	if (mode != "daemon")
		die("用法: campus-portal.uc [selftest|probe|once|login|logout|relogin|recover-test|daemon]\n");

	let backoff = [ 15, 30, 60, 120, 300 ];
	let failures = 0;
	let unknown_streak = 0;
	let portal_elapsed = 0;
	let online = false;
	let was_paused = is_paused();

	if (was_paused) {
		write_paused_status(cfg);
	}
	else if (acquire_lock(5000)) {
		try {
			online = ensure_online(cfg, false, false, true);
			if (online)
				reset_recovery_count();
		}
		catch (error) {
			write_status("error", `未处理异常: ${error}`);
		}
		release_lock();
	}

	while (true) {
		if (is_paused()) {
			if (!was_paused && acquire_lock(0)) {
				try {
					if (is_paused()) {
						write_paused_status(cfg);
						was_paused = true;
						online = false;
					}
				}
				catch (error) {
					write_status("error", `未处理异常: ${error}`);
				}
				release_lock();
			}
			sleep(cfg.probe_interval * 1000);
			continue;
		}

		if (was_paused) {
			was_paused = false;
			failures = 0;
			unknown_streak = 0;
			portal_elapsed = 0;
			if (acquire_lock(0)) {
				try {
					online = ensure_online(cfg, false, false, true);
					if (online)
						reset_recovery_count();
				}
				catch (error) {
					write_status("error", `未处理异常: ${error}`);
					online = false;
				}
				release_lock();
			}
			continue;
		}

		if (!cfg.probe_enabled) {
			if (online) {
				failures = 0;
				unknown_streak = 0;
				if (!sleep_interruptible(cfg.interval * 1000))
					continue;
			}
			else {
				let index = failures < length(backoff) ? failures : length(backoff) - 1;
				let auth_wait = auth_backoff_wait_sec(cfg);
				let wait_s = backoff[index];
				if (auth_wait > wait_s)
					wait_s = auth_wait;
				if (!sleep_interruptible(wait_s * 1000))
					continue;
				failures++;
			}

			if (is_paused() || !acquire_lock(0))
				continue;

			try {
				online = ensure_online(cfg, false, false, true);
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
			release_lock();
			continue;
		}

		// Fast ICMP keepalive mode
		if (online) {
			if (!sleep_interruptible(cfg.probe_interval * 1000))
				continue;
			portal_elapsed += cfg.probe_interval;

			if (is_paused() || !acquire_lock(0))
				continue;

			try {
				let wan = get_wan_info(cfg, true);
				if (!wan.ip || !wan.mac) {
					online = false;
					failures = 0;
				}
				else if (ping_host(wan.device, cfg.probe_host, 1)) {
					failures = 0;
					reset_recovery_count();

					if (portal_elapsed >= cfg.interval) {
						portal_elapsed = 0;
						let routine_ok = ensure_online(cfg, false, false, true);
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
				}
				else {
					// Transient packet drop guard: quick second ping after 300ms
					sleep(300);
					if (is_paused()) {
						online = false;
					}
					else if (ping_host(wan.device, cfg.probe_host, 1)) {
						failures = 0;
					}
					else {
						// Confirmed outage -> classify immediately (offline -> login, dead link -> <3s in-place DHCP)
						online = handle_probe_outage(cfg);
						portal_elapsed = 0;
						if (online)
							failures = 0;
					}
				}
			}
			catch (error) {
				write_status("error", `未处理异常: ${error}`);
				online = false;
			}
			release_lock();
		}
		else {
			let index = failures < length(backoff) ? failures : length(backoff) - 1;
			let wait_s = failures == 0 ? cfg.probe_interval : backoff[index];
			let auth_wait = auth_backoff_wait_sec(cfg);
			if (auth_wait > wait_s)
				wait_s = auth_wait;
			if (!sleep_interruptible(wait_s * 1000))
				continue;
			failures++;

			if (is_paused() || !acquire_lock(0))
				continue;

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
			release_lock();
		}
	}
}

exit(main());
