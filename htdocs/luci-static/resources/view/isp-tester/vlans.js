'use strict';
'require view';
'require rpc';
'require ui';
'require dom';
'require isp_tester.tz as tz';

/*
 * VLANs from the ISP: lists every VLAN tag that arrives on the port
 * towards the ISP (isp-tester-tsmon -S) and what each one carries.
 * Its own tab: a one-off check, not part of the live overview.
 */

/* text children become text nodes (see overview.js): the scan result
 * carries the helper's output */
var E = (function(E0) {
	var txt = function(c) { return (typeof c === 'string' || typeof c === 'number') ? [ '' + c ] : c; };
	return function(type, attr, data) {
		if (arguments.length < 3 && (attr == null || typeof attr !== 'object' || Array.isArray(attr) || attr instanceof Node))
			return E0(type, txt(attr));
		return E0(type, attr, txt(data));
	};
})(window.E);

var callVlanScan = rpc.declare({
	object: 'luci.isp_tester',
	method: 'vlan_scan',
	params: [ 'device', 'seconds' ],
	expect: { '': {} }
});

var callVlanScanStatus = rpc.declare({
	object: 'luci.isp_tester',
	method: 'vlan_scan_status',
	expect: { '': {} }
});

/* numbers and dates in the LuCI language (System → Language) */
var LOCALE = (function() {
	var l = (document.documentElement.getAttribute('lang') || '').replace(/_/g, '-');
	if (!l || l === 'auto') return undefined;
	try { Intl.DateTimeFormat.supportedLocalesOf([ l ]); return l; } catch (e) { return undefined; }
})();

function num(v, dec) {
	return Number(v).toLocaleString(LOCALE, { minimumFractionDigits: dec || 0, maximumFractionDigits: dec || 0 });
}

function fmtRate(kbps) {
	if (kbps == null) return '–';
	if (kbps >= 1000) return num(kbps / 1000, 1) + ' Mbit/s';
	if (kbps > 0 && kbps < 1) return '< 1 kbit/s';
	return num(kbps) + ' kbit/s';
}

function fmtBytes(b) {
	if (b == null) return '–';
	if (b < 1024) return _('%s B').format(num(b));
	var kb = b / 1024;
	return (kb >= 1024 ? _('%s MB').format(num(kb / 1024, 1)) : _('%s kB').format(num(kb)));
}

var CSS = [
	'.ispt-vnotes{margin:.6em 0 0 1.2em;padding:0;font-size:.9em;line-height:1.5}',
	'.ispt-vnotes li{margin:.15em 0}',
	'.ispt-warn-text{color:#b3261e;font-weight:600}',
	'[data-darkmode="true"] .ispt-warn-text{color:#ff8a80}',
	'.ispt-muted{opacity:.75}',
	'.ispt-actions{display:flex;gap:.5em;flex-wrap:wrap;margin:1em 0}'
].join('\n');

/* ---- VLAN scan result */
function vlanName(v) {
	if (v.vid == null) return _('no tag');
	var n = v.vid === 0 ? _('0 (priority tag only)') : String(v.vid);
	return v.inner != null ? _('%s, inner %d (QinQ)').format(n, v.inner) : n;
}

/* protocols that keep the link itself (isp-tester-tsmon: "ctl") */
var CTL = { stp: 'STP', lldp: 'LLDP', cdp: 'CDP/UDLD', lacp: 'LACP', oam: 'OAM', cfm: 'CFM', loop: _('loop detection'),
	eapol: '802.1X', pause: _('pause frames'), ptp: 'PTP' };

/* what the VLAN carries, each frame named once: "IPv4" and "other" are
 * what is left after the kinds listed on their own */
function vlanKinds(v) {
	var k = [];
	if (v.iptv) k.push(_('multicast streams (%d)').format(v.iptv));
	if (v.igmp) k.push(_('IGMP (%d)').format(v.igmp));
	if (v.dhcp) k.push(_('DHCP (%d)').format(v.dhcp));
	if (v.pppoe) k.push(_('PPPoE (%d)').format(v.pppoe));
	var ip4 = v.ipv4 - (v.iptv || 0) - (v.igmp || 0) - (v.dhcp || 0), rest = v.other || 0;
	if (ip4 > 0) k.push((ip4 < v.ipv4 ? _('other IPv4 (%d)') : _('IPv4 (%d)')).format(ip4));
	if (v.ipv6) k.push(_('IPv6 (%d)').format(v.ipv6));
	if (v.arp) k.push(_('ARP (%d)').format(v.arp));
	Object.keys(v.ctl || {}).forEach(function(c) { rest -= v.ctl[c]; k.push((CTL[c] || c) + ' (' + v.ctl[c] + ')'); });
	Object.keys(v.types || {}).forEach(function(t) { rest -= v.types[t]; k.push(_('unknown type %s (%d)').format(t, v.types[t])); });
	if (rest > 0) k.push(_('other (%d)').format(rest));
	return k.join(', ');
}

/* only frames of the devices on the line to each other, no user traffic */
function vlanLinkOnly(v) {
	return v.other > 0 && v.other === v.frames;
}

function vlanGuess(v) {
	if (vlanLinkOnly(v)) return v.vid == null ? _('not a VLAN: devices on the line talking to each other, can be ignored') : _('link control only');
	if (v.iptv >= 50 || (v.iptv && v.igmp)) return _('IPTV');
	if (v.pppoe) return _('Internet (PPPoE)');
	if (v.ipv4 + v.ipv6 > v.bcast + v.mcast + 20) return _('Internet or other unicast traffic');
	if (v.igmp) return _('IPTV (only IGMP now)');
	if (v.dhcp || v.arp) return _('little traffic: management / VoIP / unused?');
	return '–';
}

function vlanTable(r) {
	var sc = r.scan, secs = sc.seconds || r.seconds || 1, rows = [];
	rows.push(E('tr', { 'class': 'tr table-titles' }, [
		E('th', { 'class': 'th' }, _('VLAN')),
		E('th', { 'class': 'th' }, _('Frames')),
		E('th', { 'class': 'th' }, _('Data')),
		E('th', { 'class': 'th' }, _('Average')),
		E('th', { 'class': 'th' }, _('Carries (frames)')),
		E('th', { 'class': 'th' }, _('Probably'))
	]));
	/* the VLANs first, frames without a tag last */
	var list = (sc.vlans || []).filter(function(v) { return v.vid != null; })
		.concat((sc.vlans || []).filter(function(v) { return v.vid == null; }));
	list.forEach(function(v) {
		rows.push(E('tr', { 'class': vlanLinkOnly(v) ? 'tr ispt-muted' : 'tr' }, [
			E('td', { 'class': 'td', 'style': 'font-weight:bold' }, vlanName(v)),
			E('td', { 'class': 'td' }, num(v.frames)),
			E('td', { 'class': 'td' }, fmtBytes(v.bytes)),
			E('td', { 'class': 'td' }, fmtRate(v.bytes * 8 / 1000 / secs)),
			E('td', { 'class': 'td' }, vlanKinds(v)),
			E('td', { 'class': 'td' }, vlanGuess(v))
		]));
	});
	var notes = [ _('Port %s, %s, listened for %s s.').format(sc.dev || r.dev, tz.format(r.ts, r.tz, LOCALE), num(secs, 1)) ];
	if (!(sc.vlans || []).length) notes.push(_('Nothing arrived – is the cable plugged in and the link up?'));
	if (!sc.promisc) notes.push(_('The port could not be put in promiscuous mode: VLANs not set up on the router may be missing.'));
	if (sc.over) notes.push(_('%d frames of further VLANs were not listed.').format(sc.over));
	if (sc.drops) notes.push(_('%d frames were missed (router busy): the counts are a little low.').format(sc.drops));
	if (r.hw_offload) notes.push(_('Hardware flow offloading is on: the router\'s chip passes most Internet traffic without the CPU, so the Internet VLAN shows far less here than really flows.'));
	notes.push(_('Some switch chips drop VLANs that are not set up on the router before they can be seen; a VLAN missing here may still be sent by the ISP.'));
	return E('div', {}, [
		E('div', { 'style': 'max-width:100%;overflow-x:auto' }, E('table', { 'class': 'table' }, rows)),
		E('ul', { 'class': 'ispt-vnotes' }, notes.map(function(n) { return E('li', {}, n); }))
	]);
}

return view.extend({
	renderVlans: function() {
		var self = this;
		this.vsNode = E('div', { 'class': 'cbi-section' });
		this.vsPort = E('select', { 'class': 'cbi-input-select' });
		this.vsSecs = E('select', { 'class': 'cbi-input-select' }, [ 5, 10, 20 ].map(function(n) {
			return E('option', { 'value': n, 'selected': n === 10 ? '' : null }, _('%d s').format(n));
		}));
		this.vsBtn = E('button', { 'class': 'cbi-button cbi-button-action', 'click': function() { self.vlanScan(); } }, _('Scan'));
		this.vsBody = E('div');
		dom.content(this.vsNode, [
			E('div', { 'class': 'cbi-section-descr' },
				_('Listens on the port towards the ISP for a few seconds and lists every VLAN tag that arrives on it – also the ones not set up on the router – and what each one carries. Only reads: nothing is changed.')),
			E('div', { 'class': 'ispt-actions', 'style': 'align-items:center' }, [
				E('label', {}, [ _('Port') + ' ', this.vsPort ]),
				E('label', {}, [ _('Duration') + ' ', this.vsSecs ]),
				this.vsBtn
			]),
			this.vsBody
		]);
		callVlanScanStatus().then(function(r) { self.vlanDraw(r, true); self.vlanNext(r); }).catch(function() {});
		return this.vsNode;
	},

	vlanScan: function() {
		var self = this;
		this.vsBtn.disabled = true;
		return callVlanScan(this.vsPort.value, +this.vsSecs.value).then(function(r) {
			if (!r || !r.result) {
				/* one runs already (another tab, the page opened again): its
				 * result is waited for */
				if (r && r.error === 'busy') { self.vlanPoll(); return; }
				self.vsBtn.disabled = false;
				self.vlanDraw({ state: 'failed', error: r && r.error || 'helper' });
				return;
			}
			self.vlanPoll();
		}).catch(function(e) {
			self.vsBtn.disabled = false;
			ui.addNotification(null, E('p', _('Unable to start the scan: %s').format(e.message)), 'error');
		});
	},

	/* asked again while a scan runs - also one found running when the page was
	 * opened: "Listening…" stayed there for good, with the button off */
	vlanNext: function(r) {
		var self = this;
		if (r && r.state === 'running') window.setTimeout(function() { self.vlanPoll(); }, 1500);
	},

	vlanPoll: function() {
		var self = this;
		return callVlanScanStatus().then(function(r) {
			self.vlanDraw(r);
			self.vlanNext(r);
		}).catch(function() {
			window.setTimeout(function() { self.vlanPoll(); }, 3000);
		});
	},

	vlanDraw: function(r, first) {
		r = r || {};
		if (first || !this.vsPort.options.length) {
			var ports = r.ports || [], cur = r.dev || r['default'];
			if (cur && ports.indexOf(cur) < 0) ports = [ cur ].concat(ports);
			dom.content(this.vsPort, ports.map(function(d) {
				return E('option', { 'value': d, 'selected': d === cur ? '' : null }, d === r['default'] ? _('%s (towards the ISP)').format(d) : d);
			}));
		}
		var running = r.state === 'running';
		this.vsBtn.disabled = running || r.helper === false;
		var err = {
			no_helper: _('Needs the isp-tester-tsmon package.'),
			old_helper: _('The installed isp-tester-tsmon is too old for this – update it.'),
			no_device: _('The port was not found.'),
			busy: _('A scan is already running.'),
			timeout: _('The scan did not finish.'),
			helper: _('The scan failed%s').format(r.out ? ': ' + r.out : '.')
		};
		if (r.helper === false && !r.state) {
			dom.content(this.vsBody, E('div', { 'class': 'ispt-warn-text' }, err.no_helper));
			return;
		}
		if (running) {
			dom.content(this.vsBody, E('div', { 'class': 'ispt-muted' }, [ E('span', { 'class': 'spinning' }, ' '),
				_('Listening on %s for %d s…').format(r.dev, r.seconds) ]));
			return;
		}
		if (r.state === 'failed') {
			dom.content(this.vsBody, E('div', { 'class': 'ispt-warn-text' }, err[r.error] || err.helper));
			return;
		}
		if (r.state !== 'done' || !r.scan) {
			dom.content(this.vsBody, '');
			return;
		}
		dom.content(this.vsBody, vlanTable(r));
	},

	render: function() {
		return E([], [
			E('style', {}, CSS),
			E('h2', {}, _('VLANs from the ISP')),
			this.renderVlans()
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
