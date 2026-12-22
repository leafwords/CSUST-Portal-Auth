'use strict';
// Cache-busted view path for the CSUST portal configuration, dual-WAN cards, and speedtest.
'require view';
'require form';
'require uci';
'require fs';
'require poll';
'require rpc';
'require ui';

var callServiceList = rpc.declare({
	object: 'rc',
	method: 'list',
	params: [ 'name' ],
	expect: { '': {} }
});

var callPortalLogout = rpc.declare({
	object: 'campus_portal',
	method: 'logout',
	expect: { '': {} }
});

var callPortalRelogin = rpc.declare({
	object: 'campus_portal',
	method: 'relogin',
	expect: { '': {} }
});

var callPortalLogin = rpc.declare({
	object: 'campus_portal',
	method: 'login',
	expect: { '': {} }
});

var callWan2Status = rpc.declare({
	object: 'campus_portal',
	method: 'wan2_status',
	expect: { '': {} }
});

var callWan2Login = rpc.declare({
	object: 'campus_portal',
	method: 'wan2_login',
	expect: { '': {} }
});

var callWan2Logout = rpc.declare({
	object: 'campus_portal',
	method: 'wan2_logout',
	expect: { '': {} }
});

var callDualwanSpeedtest = rpc.declare({
	object: 'campus_portal',
	method: 'speedtest',
	params: [ 'apply' ],
	expect: { '': {} }
});

var callClients = rpc.declare({
	object: 'campus_portal',
	method: 'clients',
	expect: { '': {} }
});

var callSetupAuxIface = rpc.declare({
	object: 'campus_portal',
	method: 'setup_aux_iface',
	expect: { '': {} }
});

function serviceRunning(serviceList) {
	for (var name in serviceList)
		if (serviceList[name] && serviceList[name].running)
			return true;

	return false;
}

function formatTs(ts) {
	if (!ts)
		return '';
	var d = new Date(ts * 1000);
	var pad = function(n) { return (n < 10 ? '0' : '') + n; };
	return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) +
		' ' + pad(d.getHours()) + ':' + pad(d.getMinutes()) + ':' + pad(d.getSeconds());
}

// Card semantic theme: online=green, offline/paused/waiting/draining=yellow, error=red
function cardStyle(kind) {
	var themes = {
		success: 'background:#f0fdf4;border:1px solid #86efac;',
		warning: 'background:#fffbeb;border:1px solid #fcd34d;',
		danger: 'background:#fef2f2;border:1px solid #fca5a5;'
	};
	return 'border-radius:12px;padding:16px 18px;box-shadow:0 1px 2px rgba(0,0,0,0.04);display:flex;flex-direction:column;' +
		(themes[kind] || themes.warning);
}

function badgeStyle(kind) {
	var styles = {
		success: 'background:#dcfce7;color:#166534;border:1px solid #86efac;',
		warning: 'background:#fef3c7;color:#92400e;border:1px solid #fcd34d;',
		danger: 'background:#fee2e2;color:#991b1b;border:1px solid #fca5a5;'
	};
	return 'display:inline-block;padding:2px 10px;border-radius:999px;font-size:12px;font-weight:600;' + (styles[kind] || styles.warning);
}

function parseMainStatus(raw, running) {
	if (!raw) {
		return {
			online: false,
			paused: false,
			level: running ? 'warning' : 'danger',
			badge: running ? '等待上报' : '未运行',
			summary: running ? '服务正在运行，等待首次状态上报' : '服务尚未运行',
			rows: []
		};
	}

	try {
		var status = JSON.parse(raw);
		var labels = {
			online: '在线',
			offline: '离线',
			authenticating: '认证中',
			error: '出错'
		};
		var cfgUser = status.configured_username || status.username || '';
		var rows = [];

		if (status.active_uid)
			rows.push([ '在线账号', status.active_uid ]);
		else if (cfgUser)
			rows.push([ '配置账号', cfgUser ]);
		if (status.ip)
			rows.push([ 'IPv4', status.ip ]);
		if (status.mac)
			rows.push([ 'MAC', status.mac ]);
		if (status.portal_ip)
			rows.push([ 'Portal', status.portal_ip ]);
		if (status.probe_host)
			rows.push([ '探测目标', status.probe_host ]);
		if (status.last_auth_code)
			rows.push([ '错误码', status.last_auth_code ]);
		if (status.auth_cooldown_until) {
			var remain = Math.max(0, Math.round(status.auth_cooldown_until - Date.now() / 1000));
			if (remain > 0)
				rows.push([ '鉴权冷却', remain + 's' ]);
		}
		if (status.last_recovery) {
			var recText = formatTs(status.last_recovery);
			if (status.recovery_mode)
				recText += ' [' + status.recovery_mode + ']';
			if (status.recovery_ms != null)
				recText += ' ' + status.recovery_ms + 'ms';
			rows.push([ '最近自愈', recText ]);
		}

		var level = 'warning';
		var badge = labels[status.state] || status.state || '未知';
		var summary = status.message || '';

		if (status.state === 'error') {
			level = 'danger';
		}
		else if (status.state === 'online' && status.account_mismatch) {
			level = 'warning';
			badge = '账号不一致';
			summary = '当前在线账号 ' + (status.active_uid || '未知') + ' 与配置 ' + (cfgUser || '未配置') + ' 不一致';
		}
		else if (status.paused) {
			level = 'warning';
			badge = '已下线';
			summary = status.message || '已手动下线，自动认证已暂停';
		}
		else if (status.state === 'online') {
			level = 'success';
		}
		else {
			level = 'warning';
		}

		return {
			online: status.state === 'online' && !status.paused,
			paused: !!status.paused,
			level: level,
			badge: badge,
			summary: summary,
			rows: rows
		};
	}
	catch (e) {
		return {
			online: false,
			paused: false,
			level: 'danger',
			badge: '格式异常',
			summary: '状态文件格式无效',
			rows: []
		};
	}
}

function parseWan2Status(info, running) {
	if (!running && (!info || !info.status)) {
		return {
			online: false,
			paused: true,
			level: 'warning',
			badge: '未启用',
			summary: '副线叠加尚未启用或服务未运行',
			rows: []
		};
	}

	var status = info && info.status ? info.status : null;
	var lbState = info && info.lb_state ? info.lb_state : 'unknown';
	var weightLabel = info && info.weight_label ? info.weight_label : '4:1';
	var guard = info && info.guard ? info.guard : null;

	if (!status) {
		return {
			online: false,
			paused: false,
			level: 'warning',
			badge: '等待上报',
			summary: '副线服务运行中，等待状态上报',
			rows: []
		};
	}

	var labels = {
		online: '在线',
		draining: '排空中',
		paused: '已下线',
		waiting: '等待 IP',
		error: '出错'
	};
	var rows = [];
	if (status.account)
		rows.push([ '账号', status.account + (status.sync_account === false ? ' (自定义)' : ' (同步主线)') ]);
	if (status.interface)
		rows.push([ '接口', status.interface + (status.terminal_type ? ' (type=' + status.terminal_type + ')' : '') ]);
	if (status.ip)
		rows.push([ 'IPv4', status.ip ]);
	rows.push([ '分流状态', lbState === 'enabled' ? ('已开启 (' + weightLabel + ')') : lbState === 'draining' ? '排空中（新连接走主线）' : '已关闭' ]);
	if (info && info.manual_paused)
		rows.push([ '设备守卫', '手动下线中（不自动拉起）' ]);
	else if (guard && guard.mac)
		rows.push([ '守卫设备', (guard.device_online === true ? '在线 · ' : guard.device_online === false ? '离线 · ' : '') + guard.mac ]);

	var level = 'warning';
	if (status.state === 'error')
		level = 'danger';
	else if (status.state === 'online' && lbState === 'enabled')
		level = 'success';
	else
		level = 'warning';

	return {
		online: status.state === 'online' && !(info && info.paused),
		paused: !!(info && info.paused) || status.state === 'paused',
		level: level,
		badge: labels[status.state] || status.state || '未知',
		summary: status.message || '',
		rows: rows
	};
}

function renderRows(container, rows) {
	if (!container)
		return;
	while (container.firstChild)
		container.removeChild(container.firstChild);

	rows.forEach(function(item) {
		container.appendChild(E('div', {
			'style': 'display:flex;justify-content:space-between;gap:12px;padding:4px 0;font-size:12.5px;border-bottom:1px dashed rgba(0,0,0,0.08);'
		}, [
			E('span', { 'style': 'color:#4b5563;flex-shrink:0;' }, [ item[0] ]),
			E('span', { 'style': 'color:#111827;font-family:monospace;text-align:right;word-break:break-all;' }, [ item[1] ])
		]));
	});
}

return view.extend({
	load: function() {
		return Promise.all([
			callServiceList('campus-portal'),
			uci.load('campus_portal'),
			fs.read('/tmp/campus-portal.status').catch(function() { return ''; }),
			callServiceList('campus-portal-wan2'),
			callWan2Status().catch(function() { return null; }),
			callClients().catch(function() { return { clients: [] }; })
		]);
	},

	render: function(data) {
		var actionBusy = false;
		var actionBtns = [];
		var mainState = parseMainStatus(data[2], serviceRunning(data[0]));
		var wan2State = parseWan2Status(data[4], serviceRunning(data[3]));
		var clients = (data[5] && Array.isArray(data[5].clients)) ? data[5].clients : [];

		function setActionBusy(busy) {
			actionBusy = busy;
			actionBtns.forEach(function(btn) {
				btn.disabled = busy;
			});
		}

		var mainCard = E('div', { 'style': cardStyle(mainState.level) }, []);
		var mainBadge = E('span', { 'style': badgeStyle(mainState.level) }, [ mainState.badge ]);
		var mainSummary = E('div', { 'style': 'font-size:12.5px;color:#374151;margin:6px 0 10px;' }, [ mainState.summary ]);
		var mainRows = E('div', { 'style': 'margin-bottom:12px;min-height:92px;' }, []);

		var wan2Card = E('div', { 'style': cardStyle(wan2State.level) }, []);
		var wan2Badge = E('span', { 'style': badgeStyle(wan2State.level) }, [ wan2State.badge ]);
		var wan2Summary = E('div', { 'style': 'font-size:12.5px;color:#374151;margin:6px 0 10px;' }, [ wan2State.summary ]);
		var wan2Rows = E('div', { 'style': 'margin-bottom:12px;min-height:92px;' }, []);

		var mainToggleBtn = E('button', {
			'type': 'button',
			'class': 'btn cbi-button',
			'click': function() {
				if (mainState.online) {
					runAction(
						'主线下线',
						'确认手动下线主线校园网并暂停自动认证？',
						callPortalLogout
					);
				}
				else {
					runAction('主线上线', null, callPortalLogin);
				}
			}
		}, [ '下线' ]);

		var mainReloginBtn = E('button', {
			'type': 'button',
			'class': 'btn cbi-button cbi-button-action',
			'click': function() {
				runAction(
					'主线重登',
					'确认先注销当前会话，再用已保存的账号密码重新认证？期间网络短暂中断约 1–3 秒。',
					callPortalRelogin
				);
			}
		}, [ '重新认证' ]);

		var wan2ToggleBtn = E('button', {
			'type': 'button',
			'class': 'btn cbi-button',
			'click': function() {
				if (wan2State.online) {
					runAction(
						'副线优雅下线',
						'确认优雅排空旧连接并下线副线？新连接会立即切回主线，手动下线后设备守卫不会自动拉起。',
						callWan2Logout
					);
				}
				else {
					runAction('副线上线叠加', null, callWan2Login);
				}
			}
		}, [ '上线叠加' ]);

		actionBtns.push(mainToggleBtn, mainReloginBtn, wan2ToggleBtn);

		function applyMainUI(raw, running) {
			mainState = parseMainStatus(raw, running);
			mainCard.style.cssText = cardStyle(mainState.level);
			mainBadge.style.cssText = badgeStyle(mainState.level);
			mainBadge.textContent = mainState.badge;
			mainSummary.textContent = mainState.summary;
			renderRows(mainRows, mainState.rows);
			if (mainState.online) {
				mainToggleBtn.textContent = '下线';
				mainToggleBtn.className = 'btn cbi-button cbi-button-reset';
			}
			else {
				mainToggleBtn.textContent = '上线';
				mainToggleBtn.className = 'btn cbi-button cbi-button-apply';
			}
		}

		function applyWan2UI(info, running) {
			wan2State = parseWan2Status(info, running);
			wan2Card.style.cssText = cardStyle(wan2State.level);
			wan2Badge.style.cssText = badgeStyle(wan2State.level);
			wan2Badge.textContent = wan2State.badge;
			wan2Summary.textContent = wan2State.summary;
			renderRows(wan2Rows, wan2State.rows);
			if (wan2State.online) {
				wan2ToggleBtn.textContent = '优雅下线';
				wan2ToggleBtn.className = 'btn cbi-button cbi-button-reset';
			}
			else {
				wan2ToggleBtn.textContent = '上线叠加';
				wan2ToggleBtn.className = 'btn cbi-button cbi-button-apply';
			}
		}

		function runAction(label, confirmMsg, rpcFn) {
			if (actionBusy)
				return;
			if (confirmMsg && !window.confirm(confirmMsg))
				return;

			setActionBusy(true);
			ui.showModal(label, [
				E('p', { 'class': 'spinning' }, [ '正在执行 ' + label + '，请稍候...' ])
			]);

			rpcFn().then(function(res) {
				return Promise.all([
					callServiceList('campus-portal'),
					fs.read('/tmp/campus-portal.status').catch(function() { return ''; }),
					callServiceList('campus-portal-wan2'),
					callWan2Status().catch(function() { return null; })
				]).then(function(refreshed) {
					applyMainUI(refreshed[1], serviceRunning(refreshed[0]));
					applyWan2UI(refreshed[3], serviceRunning(refreshed[2]));
					ui.hideModal();
					setActionBusy(false);

					if (res && res.ok === false) {
						var msg = res.error ||
							((res.status && res.status.message) ? res.status.message : ('退出码 ' + res.code));
						ui.addNotification(null, E('p', {}, [ label + '失败: ' + msg ]), 'warning');
					}
					else {
						ui.addNotification(null, E('p', {}, [ label + '已完成。' ]), 'info');
					}
				});
			}).catch(function(err) {
				ui.hideModal();
				setActionBusy(false);
				ui.addNotification(null, E('p', {}, [ label + '请求失败: ' + (err && err.message ? err.message : err) ]), 'danger');
			});
		}

		mainCard.appendChild(E('div', { 'style': 'display:flex;justify-content:space-between;align-items:center;' }, [
			E('strong', { 'style': 'font-size:15px;' }, [ '主线 · wan' ]),
			mainBadge
		]));
		mainCard.appendChild(mainSummary);
		mainCard.appendChild(mainRows);
		mainCard.appendChild(E('div', { 'style': 'display:flex;gap:8px;flex-wrap:wrap;margin-top:auto;' }, [
			mainToggleBtn, mainReloginBtn
		]));

		wan2Card.appendChild(E('div', { 'style': 'display:flex;justify-content:space-between;align-items:center;' }, [
			E('strong', { 'style': 'font-size:15px;' }, [ '副线 · 叠加加速' ]),
			wan2Badge
		]));
		wan2Card.appendChild(wan2Summary);
		wan2Card.appendChild(wan2Rows);
		wan2Card.appendChild(E('div', { 'style': 'display:flex;gap:8px;flex-wrap:wrap;margin-top:auto;' }, [
			wan2ToggleBtn
		]));

		var statusNode = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ '运行状态' ]),
			E('div', {
				'style': 'display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:14px;'
			}, [ mainCard, wan2Card ])
		]);

		var map = new form.Map('campus_portal', '校园网 Portal 认证');

		var section = map.section(form.NamedSection, 'main', 'service', '主线设置');
		var option;
		section.anonymous = true;
		section.addremove = false;

		option = section.option(form.Flag, 'enabled', '启用自动认证');
		option.default = option.disabled;
		option.rmempty = false;

		option = section.option(form.Value, 'interface', 'WAN 逻辑接口');
		option.default = 'wan';
		option.placeholder = 'wan';
		option.rmempty = false;

		option = section.option(form.Value, 'username', '账号');
		option.rmempty = false;

		option = section.option(form.Value, 'password', '密码');
		option.password = true;
		option.rmempty = false;

		option = section.option(form.Flag, 'probe_enabled', '启用快速公网保活');
		option.default = option.enabled;
		option.rmempty = false;

		option = section.option(form.Value, 'probe_host', '公网探测目标');
		option.default = '223.5.5.5';
		option.placeholder = '223.5.5.5';
		option.datatype = 'or(ip4addr,hostname)';
		option.depends('probe_enabled', '1');

		option = section.option(form.Value, 'probe_interval', '快速探测间隔');
		option.datatype = 'range(2,300)';
		option.default = '5';
		option.rmempty = false;
		option.depends('probe_enabled', '1');

		option = section.option(form.Value, 'interval', '例行检查间隔');
		option.datatype = 'range(10,3600)';
		option.default = '180';
		option.rmempty = false;

		option = section.option(form.Flag, 'wan_recovery', 'WAN 绑定丢失自愈');
		option.default = option.enabled;
		option.rmempty = false;

		option = section.option(form.Value, 'recovery_cooldown', '自愈基础冷却');
		option.datatype = 'range(10,3600)';
		option.default = '60';
		option.rmempty = false;
		option.depends('wan_recovery', '1');

		var dw = map.section(form.NamedSection, 'dualwan', 'dualwan', '双线叠加设置');
		dw.anonymous = true;
		dw.addremove = false;

		option = dw.option(form.Flag, 'enabled', '启用双线叠加');
		option.default = option.disabled;
		option.rmempty = false;

		option = dw.option(form.Value, 'interface', '副线逻辑接口');
		option.default = 'wan2';
		option.placeholder = 'wan2';
		option.depends('enabled', '1');

		option = dw.option(form.Button, '_sync_iface', '创建/同步副线接口');
		option.inputtitle = '一键同步主线创建副线接口';
		option.inputstyle = 'apply';
		option.depends('enabled', '1');
		option.onclick = function() {
			return runAction(
				'创建/同步副线接口',
				'确认基于主线创建/同步 macvlan 副线接口并重载网络与防火墙？',
				callSetupAuxIface
			);
		};

		option = dw.option(form.ListValue, 'sync_account', '副线账号');
		option.value('1', '同步主线');
		option.value('0', '自定义');
		option.default = '1';
		option.depends('enabled', '1');

		option = dw.option(form.Value, 'username', '副线账号');
		option.depends({ enabled: '1', sync_account: '0' });

		option = dw.option(form.Value, 'password', '副线密码');
		option.password = true;
		option.depends({ enabled: '1', sync_account: '0' });

		option = dw.option(form.ListValue, 'terminal_type', '副线终端类型');
		option.value('2', '2 - 移动端');
		option.value('1', '1 - PC/有线');
		option.default = '2';
		option.depends('enabled', '1');

		option = dw.option(form.Value, 'route_table', '策略路由表 ID');
		option.datatype = 'range(100,65535)';
		option.default = '200';
		option.depends('enabled', '1');

		option = dw.option(form.ListValue, 'weight_mod', '主副分流权重');
		option.value('2', '1:1');
		option.value('3', '2:1');
		option.value('4', '3:1');
		option.value('5', '4:1');
		option.value('6', '5:1');
		option.default = '5';
		option.depends('enabled', '1');

		option = dw.option(form.Button, '_speedtest_apply', '测速调权');
		option.inputtitle = '测速寻找最佳分流权重';
		option.inputstyle = 'action';
		option.depends('enabled', '1');
		option.onclick = function() {
			if (actionBusy)
				return;
			setActionBusy(true);
			ui.showModal('测速寻找最佳分流权重', [
				E('p', { 'class': 'spinning' }, [ '正在测速...' ])
			]);
			return callDualwanSpeedtest(true).then(function(res) {
				return Promise.all([
					callServiceList('campus-portal-wan2'),
					callWan2Status().catch(function() { return null; })
				]).then(function(ref) {
					ui.hideModal();
					setActionBusy(false);
					applyWan2UI(ref[1], serviceRunning(ref[0]));
					if (!res || !res.ok) {
						ui.addNotification(null, E('p', {}, [ '测速失败：' + (res && res.error ? res.error : '未知错误') ]), 'warning');
						return;
					}
					var msg = '主 ' + res.main_mbps + ' / 副 ' + res.aux_mbps + ' Mbps → ' + res.recommended_label +
						(res.applied ? '（已应用）' : res.recommended_mod < 2 ? '（建议仅主线）' : '');
					ui.addNotification(null, E('p', {}, [ msg ]), 'info');
				});
			}).catch(function(err) {
				ui.hideModal();
				setActionBusy(false);
				ui.addNotification(null, E('p', {}, [ '测速失败：' + (err && err.message ? err.message : err) ]), 'danger');
			});
		};

		option = dw.option(form.Value, 'drain_timeout', '优雅排空超时');
		option.datatype = 'range(0,120)';
		option.default = '15';
		option.depends('enabled', '1');

		option = dw.option(form.Flag, 'guard_enabled', '设备 MAC 自动通断副线');
		option.default = option.disabled;
		option.rmempty = false;
		option.depends('enabled', '1');
		option.description = '如 iPad 在寝（连路由器 Wi-Fi）自动开启双线；离寝（断开 Wi-Fi）自动优雅断开副线腾出名额。';

		option = dw.option(form.Value, 'guard_mac', '目标设备 MAC');
		option.placeholder = 'AA:BB:CC:DD:EE:FF';
		option.datatype = 'macaddr';
		option.depends({ enabled: '1', guard_enabled: '1' });
		clients.forEach(function(c) {
			var label = c.mac.toUpperCase() + (c.hostname ? ' · ' + c.hostname : '') + (c.ip ? ' ' + c.ip : '');
			option.value(c.mac.toUpperCase(), label);
		});

		option = dw.option(form.Value, 'guard_offline_delay', '离线断开延迟');
		option.datatype = 'range(5,600)';
		option.default = '30';
		option.depends({ enabled: '1', guard_enabled: '1' });

		option = dw.option(form.Value, 'guard_online_delay', '上线恢复延迟');
		option.datatype = 'range(0,120)';
		option.default = '5';
		option.depends({ enabled: '1', guard_enabled: '1' });

		option = dw.option(form.Value, 'speedtest_url', '测速 URL');
		option.default = 'https://mirrors.aliyun.com/ubuntu/ls-lR.gz';
		option.depends('enabled', '1');

		option = dw.option(form.Value, 'speedtest_threads', '测速线程数');
		option.datatype = 'range(1,16)';
		option.default = '4';
		option.depends('enabled', '1');

		option = dw.option(form.Value, 'speedtest_duration', '测速时长');
		option.datatype = 'range(2,20)';
		option.default = '5';
		option.depends('enabled', '1');

		applyMainUI(data[2], serviceRunning(data[0]));
		applyWan2UI(data[4], serviceRunning(data[3]));

		poll.add(function() {
			return Promise.all([
				callServiceList('campus-portal'),
				fs.read('/tmp/campus-portal.status').catch(function() { return ''; }),
				callServiceList('campus-portal-wan2'),
				callWan2Status().catch(function() { return null; })
			]).then(function(result) {
				applyMainUI(result[1], serviceRunning(result[0]));
				applyWan2UI(result[3], serviceRunning(result[2]));
			});
		}, 5);

		return map.render().then(function(mapNode) {
			return E([], [ statusNode, mapNode ]);
		});
	}
});
