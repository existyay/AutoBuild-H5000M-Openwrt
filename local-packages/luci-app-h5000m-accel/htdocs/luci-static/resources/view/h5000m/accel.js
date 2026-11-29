'use strict';
'require view';
'require form';
'require fs';
'require ui';
'require uci';
'require poll';

// A plain LuCI form over /etc/config/h5000m_accel, plus a status panel driven by
// /usr/sbin/h5000m-accel-status.
//
// The status panel is the point of the page.  It reports what the kernel is
// doing — not what the config asks for — so a switch that silently failed to
// take effect is visible, and the PPE line says which signal it matched rather
// than just asserting a state.
return view.extend({
	load: function() {
		return Promise.all([
			uci.load('h5000m_accel'),
			uci.load('firewall')
		]);
	},

	status: function() {
		return fs.exec('/usr/sbin/h5000m-accel-status').then(function(res) {
			return (res.stdout || '').trim();
		}).catch(function() {
			return '';
		});
	},

	parse: function(text) {
		var out = {};
		(text || '').split(/\n/).forEach(function(line) {
			var i = line.indexOf('=');
			if (i > 0)
				out[line.substring(0, i)] = line.substring(i + 1);
		});
		return out;
	},

	render: function() {
		var m, s, o, self = this;
		var statusBox = E('div', { 'class': 'cbi-section' });

		var onoff = function(v) { return v === '1' ? '已启用' : '未启用'; };

		var refresh = function() {
			return self.status().then(function(text) {
				var d = self.parse(text);

				var ppeText;
				if (d.ppe_state === 'present')
					ppeText = '已就绪（' + (d.ppe_signal || '已检测到') + '）';
				else if (d.ppe_state === 'unknown')
					ppeText = '无法判定 —— 没有匹配到 mtk_ppe / mtk_soc_eth / mtk_wed 中的任何一个';
				else
					ppeText = '未检测到';

				var ebpfKernelText;
				if (d.ebpf_kernel === '1')
					ebpfKernelText = '就绪（BPF 与 TC 模块可用）';
				else
					ebpfKernelText = '不可用 —— 内核缺少 BPF/TC eBPF 支持，Nikki-RS 的 eBPF 模式无法挂载';

				var ebpfCgroupText;
				if (d.ebpf_cgroup === '1')
					ebpfCgroupText = '已编译（本机/进程分流可用）';
				else if (d.ebpf_cgroup === '0')
					ebpfCgroupText = '未编译（只有 TC 快路径可用）';
				else
					ebpfCgroupText = '无法判定';

				var ebpfProxyText;
				if (d.ebpf_nikki_rs !== '1')
					ebpfProxyText = '未安装 Nikki-RS';
				else if (d.ebpf_enabled === '1') {
					if (d.ebpf_attached === '1')
						ebpfProxyText = '已启用，内核已挂载';
					else if (d.ebpf_datapath === '1')
						ebpfProxyText = '已启用，数据面已建立（日志级别为 error，未见挂载成功行）';
					else if (d.ebpf_running === '1')
						ebpfProxyText = '已启用，等待挂载';
					else
						ebpfProxyText = '已启用，但代理未运行';
				} else
					ebpfProxyText = '未启用';

				// The core's IPv6 switches.  They are the only ones that decide
				// anything once eBPF is on: the "IPv6 DNS Hijack" / "IPv6 Proxy"
				// switches live on the TCP/UDP page and belong to the nftables
				// path, which nikki-rs.init skips entirely in eBPF mode.
				// Unset is not the same as off, and clash-rs treats it as its own
				// default — IPv6 disabled — so the generated config.yaml has no
				// `ipv6` key at all and AAAA answers come back empty.
				var ebpfCoreIpv6Text;
				if (d.ebpf_nikki_rs !== '1')
					ebpfCoreIpv6Text = '未安装 Nikki-RS';
				else if (d.ebpf_core_ipv6 === 'unset' || d.ebpf_core_dns_ipv6 === 'unset')
					ebpfCoreIpv6Text = '未设置（mixin.ipv6/dns_ipv6 缺失）—— clash-rs 退回自己的默认值，' +
						'IPv6 关闭，AAAA 解析会返回空。改用 eBPF 后 TCP/UDP 页的 IPv6 开关不再生效，管用的是这两个键';
				else if (d.ebpf_core_ipv6 === '1' && d.ebpf_core_dns_ipv6 === '1')
					ebpfCoreIpv6Text = '已启用（clash-rs 的 ipv6 与 dns_ipv6 均为 1）';
				else
					ebpfCoreIpv6Text = '已关闭（ipv6=' + (d.ebpf_core_ipv6 || '?') +
						'，dns_ipv6=' + (d.ebpf_core_dns_ipv6 || '?') + '）—— IPv6 不会被代理解析';

				// Whether traffic addressed to the router ITSELF over IPv6 is
				// exempt from the datapath, the way 192.168.0.0/16 exempts it
				// over IPv4.
				var ebpfBypassIpv6Text;
				if (d.ebpf_bypass_ipv6 === 'na')
					ebpfBypassIpv6Text = '未启用 eBPF，无需检查';
				else if (d.ebpf_bypass_ipv6 === '1')
					ebpfBypassIpv6Text = '路由器自身的 IPv6 已在绕过清单里';
				else
					ebpfBypassIpv6Text = '缺少 ' + (d.ebpf_bypass_ipv6_missing || '（无法判定）') +
						' —— 到路由器自身的 IPv6 流量会被内核钩子抓走，而同样的 IPv4 流量有 192.168.0.0/16 兜底；' +
						'保存并应用本页会自动补上';

				var rows = [
					[ '软件流量卸载', onoff(d.fw_flow_offloading) ],
					[ '硬件流量卸载', onoff(d.fw_flow_offloading_hw) ],
					[ 'PPE 卸载驱动', ppeText ],
					[ '拥塞控制',
						(d.tcp_congestion_control || '未知') +
						(d.bbr_active === '1' ? '（BBR 生效中）'
							: d.bbr_available === '1' ? '（BBR 可用但未启用）'
							: '（内核未提供 BBR）') ],
					[ '已卸载连接', d.flow_entries || '0' ],
					[ '流表模块', (d.fw4_offload_kmod === '2' || d.fw4_offload_kmod === '1')
						? '已加载' : '未加载' ],
					[ 'Full-cone NAT', d.fullcone === '1'
						? (d.fw_fullcone === '1'
							? '模块已加载，防火墙已按 fullcone 生成规则'
							: '模块已加载，但开关未开启 —— 当前仍是 masquerade')
						: '模块未加载 —— 开关打开也不会生效' ],
					[ 'eBPF 内核支持', ebpfKernelText ],
					[ 'eBPF cgroup 支持', ebpfCgroupText ],
					[ 'eBPF 代理（Nikki-RS）', ebpfProxyText ],
					[ 'eBPF 核心 IPv6', ebpfCoreIpv6Text ],
					[ 'eBPF 绕过清单（IPv6）', ebpfBypassIpv6Text ]
				];

				var notes = [
					'以上是内核与防火墙的实际状态，不是配置里的期望值。',
					'硬件卸载依赖 PPE，并且必须与软件卸载同时开启；两者缺一，硬件卸载不会生效。',
					'eBPF 代理是 Nikki-RS（clash-rs）的透明代理快路径：TC 程序把转发决策放进内核。' +
					'开启它之后，Nikki-RS 原来的 TProxy / Redirect 分流配置不再生效，这是上游的设计，' +
					'不是本页的判断。',
					'IPv6 与 eBPF 的关系容易看错：Nikki-RS 的 TCP/UDP 页上有「IPv6 DNS 劫持」和「IPv6 代理」，' +
					'但那两个开关属于 nftables 路径 —— eBPF 开启后 nikki-rs.init 在读它们之前就返回了。' +
					'此时决定 IPv6 的只有核心自己的 mixin.ipv6 / dns_ipv6，以及绕过清单里有没有路由器自身的 IPv6 网段：' +
					'IPv4 有 192.168.0.0/16 兜底，IPv6 上游默认只给了回环、链路本地和组播，' +
					'本固件必然生成的 ULA 不在其中。'
				];

				if (d.fullcone === '1' && d.fw_fullcone === '1')
					notes.push('Full-cone NAT：模块已加载，防火墙已按 fullcone 生成规则。');
				else if (d.fullcone === '1')
					notes.push('Full-cone NAT：模块已加载，但开关未开启，当前仍是 masquerade。');
				else
					notes.push('Full-cone NAT：nft_fullcone 模块未加载，此时上面的开关不会产生任何效果。' +
						'本固件默认包含完整四层（内核模块、libnftnl、nftables、firewall4），' +
						'出现此状态说明镜像被裁剪过，重新刷入本项目的完整固件即可。');

				statusBox.replaceChildren(
					E('h3', {}, '当前状态'),
					E('table', { 'class': 'table' }, rows.map(function(r) {
						return E('tr', { 'class': 'tr' }, [
							E('td', { 'class': 'td', 'width': '30%' }, r[0]),
							E('td', { 'class': 'td' }, r[1])
						]);
					})),
					E('div', { 'class': 'cbi-section-descr' },
						notes.map(function(n) { return E('p', {}, n); }))
				);
			});
		};

		m = new form.Map('h5000m_accel', '网络加速',
			'本页控制主线 OpenWrt 在这台设备上真正可用的加速手段。' +
			'主线没有 MTK HNAT，也没有 TurboACC —— 硬件加速走的是 PPE 经 netfilter 流表卸载。');

		s = m.section(form.NamedSection, 'settings', 'accel', '加速模式');
		s.anonymous = true;

		o = s.option(form.ListValue, 'profile', '模式',
			'高性能：软件卸载 + 硬件卸载 + BBR，转发吞吐最好。<br />' +
			'兼容：只开软件卸载，硬件路径关闭 —— 个别应用在连接被卸载后行为异常时退回这里。<br />' +
			'自定义：以下三个开关按所写的值生效。');
		o.value('performance', '高性能');
		o.value('compat', '兼容');
		o.value('custom', '自定义');
		o.default = 'performance';
		o.rmempty = false;

		o = s.option(form.Flag, 'flow_offload', '软件流量卸载',
			'用 netfilter 流表绕过部分协议栈。硬件卸载的前提，也是唯一在所有场景下都安全的一项。');
		o.rmempty = false;
		o.default = '1';
		o.depends('profile', 'custom');

		o = s.option(form.Flag, 'flow_offload_hw', '硬件流量卸载',
			'把已建立的连接交给 PPE 处理。需要软件卸载同时开启，并且 PPE 驱动已就绪。');
		o.rmempty = false;
		o.default = '1';
		o.depends('profile', 'custom');

		o = s.option(form.Flag, 'fullcone', 'Full-cone NAT',
			'用 fullcone 取代 masquerade，并在 dstnat 链加入站恢复规则。' +
			'<br />UDP 的 NAT 类型变为 Full Cone，对 P2P、部分游戏和语音联机有帮助。' +
			'<br /><strong>这需要三样东西同时存在</strong>：内核模块 nft_fullcone、' +
			'打过 fullcone 补丁的 nftables 与 libnftnl、以及打过补丁的 firewall4。' +
			'本固件三者都已包含；若状态栏显示模块未加载，则开关不会产生任何效果。' +
			'<br />其它协议不受影响，行为与 masquerade 相同。');
		o.rmempty = false;
		o.default = '1';

		o = s.option(form.ListValue, 'ebpf_proxy', 'eBPF 代理（Nikki-RS）',
			'把透明代理的快路径交给内核：Nikki-RS（clash-rs）在 LAN/WAN 网卡上挂 TC eBPF ' +
			'程序，并可用 cgroup BPF 做本机/进程分流。' +
			'<br />这需要固件内置 eBPF 内核支持（本固件默认包含，' +
			'<strong>不需要额外装 dae 去补依赖</strong>），并且只在装了 Nikki-RS 时才有效果。' +
			'<br /><strong>开启后 Nikki-RS 原来的 TProxy / Redirect 分流配置会失效</strong>，' +
			'这是 clash-rs eBPF 模式的设计；eBPF 是独立开关，不在 TCP/UDP 模式里选。' +
			'<br /><strong>首次调试请勿打开 Nikki-RS 的开机自启</strong>，' +
			'并确认 eBPF 页的 Bypass Destination IPs 含你的内网网段（默认含 192.168.0.0/16），' +
			'否则拦截策略一旦出错会无法访问路由器。' +
			'<br />默认「不管理」：Nikki-RS 有自己的 eBPF 页面，本页不去覆盖它的选择；' +
			'只有在这里明确选启用或禁用，本页才会写入并重启 Nikki-RS。');
		o.value('keep', '不管理（由 Nikki-RS 页面决定）');
		o.value('on', '启用');
		o.value('off', '禁用');
		o.default = 'keep';
		o.rmempty = false;

		o = s.option(form.Flag, 'bbr', 'BBR 拥塞控制',
			'改善高丢包、长肥管道下的 TCP 吞吐。内核未提供 BBR 时会自动跳过并记录日志。');
		o.rmempty = false;
		o.default = '1';
		o.depends('profile', 'custom');

		return m.render().then(function(node) {
			var wrapper = E('div', {}, [ statusBox, node ]);
			return refresh().then(function() {
				poll.add(refresh, 5);
				return wrapper;
			});
		});
	},

	handleSaveApply: function(ev, mode) {
		return this.handleSave(ev).then(function() {
			// The applier now exits non-zero when a switch did not land (a
			// rejected commit, a missing firewall section).  Relay that instead
			// of reloading into a page that would show the old values as if the
			// save had worked.
			return fs.exec('/usr/sbin/h5000m-accel', [ 'apply' ]).then(function(res) {
				if (res.code)
					throw new Error('h5000m-accel apply exited ' + res.code + "\n" +
						((res.stderr || res.stdout || '').trim()));
			});
		}).then(function() {
			return ui.changes.apply(mode === '0');
		}).then(function() {
			window.setTimeout(function() { location.reload(); }, 1500);
		}).catch(function(err) {
			// Either the save or the apply failed; the message says both, because
			// the chain above cannot tell them apart reliably and guessing wrong
			// would send the reader to the wrong config file.
			ui.addNotification(null, E('p', {}, [
				'保存或应用失败，内核状态没有改变。',
				E('br'),
				E('code', {}, [ String(err && err.message || err) ]),
				E('br'),
				'下面状态栏显示的是内核当前的真实状态。'
			]), 'danger');
		});
	}
});
