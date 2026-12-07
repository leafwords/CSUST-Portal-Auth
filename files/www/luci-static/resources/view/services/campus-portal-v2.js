'use strict';
// Cache-busted view path for the simplified CSUT portal configuration.
'require view';
'require form';
'require uci';
'require fs';
'require poll';
'require rpc';

var callServiceList = rpc.declare({
	object: 'rc',
	method: 'list',
	params: [ 'name' ],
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
		var details = [];

		if (status.username)
			details.push('账号 ' + status.username);
		if (status.ip)
			details.push('IP ' + status.ip);
		if (status.mac)
			details.push('MAC ' + status.mac);
		if (status.portal_ip)
			details.push('Portal ' + status.portal_ip);
		if (status.probe_host)
			details.push('探测 ' + status.probe_host);
		if (status.last_recovery) {
			var recText = '最近自愈 ' + formatTs(status.last_recovery);
			if (status.recovery_mode)
				recText += ' [' + status.recovery_mode + ']';
			if (status.recovery_ms != null)
				recText += ' ' + status.recovery_ms + 'ms';
			details.push(recText);
		}

		return {
			level: status.state === 'online' ? 'success' :
				status.state === 'authenticating' ? 'notice' : 'warning',
			text: (labels[status.state] || status.state || '未知') +
				' - ' + (status.message || '') +
				(details.length ? '（' + details.join('，') + '）' : '')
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
		var statusNode = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ '运行状态' ]),
			E('div', {
				'id': 'campus-portal-status',
				'class': 'alert-message'
			}, [ '正在读取...' ])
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
		option.description = '只填写校园网账号。程序会自动添加 ,0,，并自动移除误填的运营商后缀。';

		option = section.option(form.Value, 'password', '密码');
		option.password = true;
		option.rmempty = false;

		option = section.option(form.Flag, 'probe_enabled', '启用快速公网保活');
		option.default = option.enabled;
		option.rmempty = false;
		option.description = '绑定 WAN 口低频高频率发送轻量 ICMP 探针，不给认证服务器造成压力即可秒级发现掉线或链路假死。';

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
