'use strict';
// Cache-busted view path for the CSUST portal configuration and session controls.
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

function describeStatus(raw, running) {
	if (!raw)
		return {
			level: running ? 'notice' : 'warning',
			text: running ? '服务正在运行，等待首次状态上报' : '服务尚未运行'
		};

	try {
		var status = JSON.parse(raw);
		var labels = {
			online: '在线',
			offline: '离线',
			authenticating: '正在认证',
			error: '错误'
		};
		var cfgUser = status.configured_username || status.username || '';
		var details = [];

		if (status.active_uid)
			details.push('在线账号 ' + status.active_uid);
		if (cfgUser && (!status.active_uid || status.account_mismatch))
			details.push('配置账号 ' + cfgUser);
		if (status.ip)
			details.push('IP ' + status.ip);
		if (status.mac)
			details.push('MAC ' + status.mac);
		if (status.portal_ip)
			details.push('Portal ' + status.portal_ip);
		if (status.probe_host)
			details.push('探测 ' + status.probe_host);
		if (status.last_auth_code)
			details.push('错误码 ' + status.last_auth_code);
		if (status.auth_cooldown_until) {
			var remain = Math.max(0, Math.round(status.auth_cooldown_until - Date.now() / 1000));
			if (remain > 0)
				details.push('鉴权冷却剩余 ' + remain + 's');
		}
		if (status.last_recovery) {
			var recText = '最近自愈 ' + formatTs(status.last_recovery);
			if (status.recovery_mode)
				recText += ' [' + status.recovery_mode + ']';
			if (status.recovery_ms != null)
				recText += ' ' + status.recovery_ms + 'ms';
			details.push(recText);
		}

		var headline;
		var level;

		if (status.state === 'online' && status.account_mismatch) {
			level = 'warning';
			headline = '在线（账号不一致） - 当前在线账号为 ' + (status.active_uid || '未知') +
				'，与配置账号 ' + (cfgUser || '未配置') + ' 不一致（因原会话在线，尚未用新账号重登）';
		}
		else if (status.paused) {
			level = 'warning';
			headline = '已暂停 - ' + (status.message || '已手动下线，自动认证已暂停');
		}
		else {
			level = status.state === 'online' ? 'success' :
				status.state === 'authenticating' ? 'notice' : 'warning';
			headline = (labels[status.state] || status.state || '未知') +
				' - ' + (status.message || '');
		}

		return {
			level: level,
			text: headline + (details.length ? '（' + details.join('，') + '）' : '')
		};
	}
	catch (error) {
		return { level: 'warning', text: '状态文件格式无效' };
	}
}

function updateStatus(raw, running) {
	var node = document.getElementById('campus-portal-status');
	if (!node)
		return;

	var status = describeStatus(raw, running);
	node.className = 'alert-message ' + status.level;
	node.textContent = status.text;
}

return view.extend({
	load: function() {
		return Promise.all([
			callServiceList('campus-portal'),
			uci.load('campus_portal'),
			fs.read('/tmp/campus-portal.status').catch(function() { return ''; })
		]);
	},

	render: function(data) {
		var running = serviceRunning(data[0]);
		var actionBusy = false;
		var actionBtns = [];

		function setActionBusy(busy) {
			actionBusy = busy;
			actionBtns.forEach(function(btn) {
				btn.disabled = busy;
			});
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
					fs.read('/tmp/campus-portal.status').catch(function() { return ''; })
				]).then(function(refreshed) {
					updateStatus(refreshed[1], serviceRunning(refreshed[0]));
					ui.hideModal();
					setActionBusy(false);

					if (res && res.ok === false) {
						var msg = (res.status && res.status.message) ? res.status.message : ('退出码 ' + res.code);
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

		var reloginBtn = E('button', {
			'type': 'button',
			'class': 'btn cbi-button cbi-button-action',
			'click': function() {
				runAction(
					'下线并重新认证',
					'确认先注销当前校园网会话，再使用当前已保存的账号密码重新认证？期间网络将短暂中断约 1–3 秒。',
					callPortalRelogin
				);
			}
		}, [ '下线并重新认证' ]);

		var logoutBtn = E('button', {
			'type': 'button',
			'class': 'btn cbi-button cbi-button-reset',
			'click': function() {
				runAction(
					'手动下线',
					'确认手动下线校园网并暂停自动认证？暂停后外网将保持断开，直到点击“立即认证 / 恢复自动认证”或“下线并重新认证”。',
					callPortalLogout
				);
			}
		}, [ '手动下线' ]);

		var loginBtn = E('button', {
			'type': 'button',
			'class': 'btn cbi-button cbi-button-apply',
			'click': function() {
				runAction(
					'立即认证 / 恢复自动认证',
					null,
					callPortalLogin
				);
			}
		}, [ '立即认证 / 恢复自动认证' ]);

		actionBtns.push(reloginBtn, logoutBtn, loginBtn);

		var statusNode = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ '运行状态' ]),
			E('div', {
				'id': 'campus-portal-status',
				'class': 'alert-message'
			}, [ '正在读取...' ]),
			E('div', {
				'class': 'cbi-page-actions',
				'style': 'margin-top: 8px; display: flex; gap: 8px; flex-wrap: wrap;'
			}, actionBtns)
		]);

		var map = new form.Map('campus_portal', '校园网 Portal 认证',
			'支持秒级公网 ICMP 保活与 <3s 原地广播 DHCP 绑定自愈；认证前自动读取 WAN IPv4、WAN MAC 与 Portal IP。');
		var section = map.section(form.NamedSection, 'main', 'service', '认证与保活设置');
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
		option.description = '通常保持为 wan。认证时会自动解析实际设备、IPv4 和 MAC。';

		option = section.option(form.Value, 'username', '账号');
		option.rmempty = false;
		option.description = '只填写校园网账号。程序会自动添加 ,0,，并自动移除误填的运营商后缀。修改账号后若当前已有旧会话在线，可点击上方“下线并重新认证”切换。';

		option = section.option(form.Value, 'password', '密码');
		option.password = true;
		option.rmempty = false;

		option = section.option(form.Flag, 'probe_enabled', '启用快速公网保活');
		option.default = option.enabled;
		option.rmempty = false;
		option.description = '绑定 WAN 口低开销发送轻量 ICMP 探针，不给认证服务器造成压力即可秒级发现掉线或链路假死。';

		option = section.option(form.Value, 'probe_host', '公网探测目标');
		option.default = '223.5.5.5';
		option.placeholder = '223.5.5.5';
		option.datatype = 'or(ip4addr,hostname)';
		option.depends('probe_enabled', '1');
		option.description = '默认 223.5.5.5，可自定义其他公网 IPv4 或域名。';

		option = section.option(form.Value, 'probe_interval', '快速探测间隔（秒）');
		option.datatype = 'range(2,300)';
		option.default = '5';
		option.rmempty = false;
		option.depends('probe_enabled', '1');
		option.description = '推荐 5 秒。连续 2 次探测失败时立即转入认证/链路自愈判定。';

		option = section.option(form.Value, 'interval', 'Portal 例行检查间隔（秒）');
		option.datatype = 'range(10,3600)';
		option.default = '180';
		option.rmempty = false;
		option.description = '定期校验校园网认证在线状态；开启快速公网保活时推荐 180 秒。';

		option = section.option(form.Flag, 'wan_recovery', 'WAN 绑定丢失快速自愈');
		option.default = option.enabled;
		option.rmempty = false;
		option.description = '当公网目标与认证服务器同时不可达时（如交换机 DHCP 绑定丢失），优先原地刷新 ARP 并广播 DHCP（不中断 SQM/防火墙，<3s 恢复）并立即重新认证；若 IP 变更或仍失败则兜底重载 WAN。';

		option = section.option(form.Value, 'recovery_cooldown', '自愈失败基础冷却（秒）');
		option.datatype = 'range(10,3600)';
		option.default = '60';
		option.rmempty = false;
		option.depends('wan_recovery', '1');
		option.description = '自愈首次触发立即执行；若仍断网则按 1x/2x/5x/10x 指数退避（封顶 600 秒），恢复上线后自动清零。';

		updateStatus(data[2], running);
		poll.add(function() {
			return Promise.all([
				callServiceList('campus-portal'),
				fs.read('/tmp/campus-portal.status').catch(function() { return ''; })
			]).then(function(result) {
				updateStatus(result[1], serviceRunning(result[0]));
			});
		}, 5);

		return map.render().then(function(mapNode) {
			return E([], [ statusNode, mapNode ]);
		});
	}
});
