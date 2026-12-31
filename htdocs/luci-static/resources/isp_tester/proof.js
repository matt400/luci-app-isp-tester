'use strict';
'require baseclass';
'require rpc';
'require fs';
'require ui';
'require dom';
'require isp_tester.tz as tz';
'require isp_tester.outage as outage';
'require isp_tester.tvtext as tv';
'require isp_tester.sha256 as sha256';

/*
 * "Where are the packets lost?" in the Tests tab: the captures around freezes, and
 * the measurement before the router through a switch that copies the ISP's line
 * (lib/proof.uc). Nothing here changes a setting of the router or of the switch:
 * the steps are written out, the tester only looks whether they were made.
 */

var E = outage.E;

var callStatus = rpc.declare({ object: 'luci.isp_tester', method: 'proof_status', expect: { '': {} } });
var callAct = rpc.declare({ object: 'luci.isp_tester', method: 'proof_act', params: [ 'op', 'port', 'on' ], expect: { '': {} } });
var callMake = rpc.declare({ object: 'luci.isp_tester', method: 'capture_make', params: [ 'id', 'groups', 'raw', 'confirm' ], expect: { '': {} } });

var CSS = [
	'.ispt-proof pre{white-space:pre-wrap;overflow-wrap:anywhere;font-size:.85em;padding:.5em;margin:.3em 0}',
	'.ispt-proof table{width:100%;border-collapse:collapse;font-size:.93em}',
	'.ispt-proof th,.ispt-proof td{text-align:left;vertical-align:top;padding:.35em .6em .35em 0;border-top:1px solid rgba(128,128,128,.2);overflow-wrap:anywhere}',
	'.ispt-proof ol{margin:.4em 0 .4em 1.3em}.ispt-proof li{margin:.35em 0}',
	'.ispt-proof .bad{color:#b3261e;font-weight:600}[data-darkmode="true"] .ispt-proof .bad{color:#ff8a80}',
	'.ispt-proof .sum{font-size:1.15em;font-weight:700}',
	'@media(max-width:600px){.ispt-proof .caps th{display:none}.ispt-proof .caps tr{display:block;border-top:1px solid rgba(128,128,128,.3);padding:.4em 0}.ispt-proof .caps td{display:block;border:0;padding:.1em 0}}',
	'.ispt-proof .hash{font-family:monospace;font-size:.85em;overflow-wrap:anywhere}'
].join('\n');

/* why a capture was written */
function capWhy(k) {
	return k === 'L' ? _('packets lost') : k === 'S' ? _('packets probably lost') : k === 'G' ? _('a pause in the stream') : k === 'E' ? _('the channel stopped') : _('asked for');
}

/* why it is not on, or what keeps the port from being used: [ what, how to put it right ] */
function problem(c, p) {
	switch (c) {
	case 'no_port':     return [ _('There is no such port.'), '' ];
	case 'is_uplink':   return [ _('This is the port towards the ISP.'), _('Choose a free port.') ];
	case 'same_mac':    return [ _('The port has the same MAC address as the port towards the ISP: the router would take what is meant for it a second time, from the copy.'), _('Network → Interfaces → Devices → %s: enter another MAC address, save.').format(p) ];
	case 'in_bridge':   return [ _('The port is in the bridge of your home network. With the copy on it, the ISP\'s network and your home would be one.'), _('Network → Interfaces → Devices → the bridge → take %s off its ports, save.').format(p) ];
	case 'has_vlan':    return [ _('The port belongs to a VLAN.'), _('Network → Interfaces → Devices: remove %s from the bridge\'s VLANs and delete the VLAN devices on it.').format(p) ];
	case 'has_address': return [ _('The port has an address.'), _('Delete the interface that uses %s, then: ip addr flush dev %s').format(p, p) ];
	case 'ipv6_on':     return [ _('IPv6 is on at this port: the router would introduce itself to the ISP.'), 'echo 1 > /proc/sys/net/ipv6/conf/' + p + '/disable_ipv6' ];
	case 'may_send':    return [ _('Nothing keeps the router from sending on this port.'), 'nft add table netdev isp_mirror\nnft add chain netdev isp_mirror out \'{ type filter hook egress device "' + p + '" priority 0; policy drop; }\'\n# ' + _('needs kmod-nft-netdev') + '\n# ' + _('or, without it (tc-full):') + '\ntc qdisc add dev ' + p + ' clsact\ntc filter add dev ' + p + ' egress matchall action drop' ];
	case 'is_down':     return [ _('The port is switched off.'), 'ip link set dev ' + p + ' up' ];
	case 'unknown':     return [ _('The router could not be asked about this port (ip-full and ip-bridge are needed).'), '' ];
	case 'no_helper':   return [ _('The package isp-tester-tsmon is missing.'), '' ];
	case 'no_quality':  return [ _('It needs the picture quality and the IPTV VLAN (Settings → IPTV).'), '' ];
	case 'has_sent':    return [ _('The router sent something on this port. The measurement was ended at once: take the cable with the copy out.'), '' ];
	case 'helper_failed': return [ _('The helper ended by itself.'), '' ];
	case 'busy':        return [ _('It is running already.'), '' ];
	case 'restart':     return [ _('The monitor was restarted: start the measurement again.'), '' ];
	case 'low_ram':     return [ _('Too little free memory on this router.'), '' ];
	case 'not_running': return [ _('Monitoring is off.'), '' ];
	default:            return [ _('it failed (%s)').format(c), '' ];
	}
}

/* what one finding means: [ short, what follows from it ] */
function side(k) {
	switch (k) {
	case 'before':  return [ _('missing before the router'), _('Missing on the copy as well: it was lost before the switch, at the ISP or on the cable to the switch.') ];
	case 'between': return [ _('lost between the switch and the router'), _('Whole on the copy, missing at the router\'s input: the cable to the router, its port or the driver.') ];
	case 'router':  return [ _('lost in the router'), _('Whole at the input, missing where it goes out to a decoder: the router itself (bridge, IGMP, queue).') ];
	case 'home':    return [ _('nobody at home answered'), _('The channel stopped at the ISP too, and no report of a decoder had gone out: the decoder or the router did not answer.') ];
	case 'isp':     return [ _('stopped by the ISP'), _('The channel stopped although a decoder\'s report had gone out to the ISP.') ];
	case 'mixed':   return [ _('different places'), _('The findings do not point to one place.') ];
	default:        return [ _('undetermined'), _('The copy says nothing about that moment, or it lost packets itself.') ];
	}
}

/* what all findings of a measurement come to */
function sumText(s) {
	if (!s) return _('Nothing found yet.');
	return side(s.best)[1] + ' ' + (s.few ? _('Only %d findings so far: too few to rest on.').format(s.known) : _('%d findings.').format(s.known));
}

/* freezes a day before the switch was put in and since. days = { before, after } */
function switchText(d) {
	var per = function(x) { return x.days > 0 ? tv.num(x.freezes / x.days, 1) : '?'; };
	if (!d || d.after.days < 0.5) return _('Keep the TV on as usual. A comparison needs at least a day.');
	return _('Freezes a day: %s before (%s days), %s since then (%s days).').format(per(d.before), tv.num(d.before.days, 0), per(d.after), tv.num(d.after.days, 1)) +
		(d.before.freezes >= 5 && d.after.days >= 3 && !d.after.freezes ? ' ' + _('None since the switch is in the line. That is a trace of its own (how the two ports agree on speed and pauses) and no fault of the ISP: do not go on to the copy, find out what the switch does differently.') : '');
}

function save(name, blob) {
	var a = E('a', { 'href': URL.createObjectURL(blob), 'download': name, 'style': 'display:none' });
	document.body.appendChild(a);
	a.click();
	window.setTimeout(function() { URL.revokeObjectURL(a.href); a.remove(); }, 1000);
}

/* the sum as a file, for sha256sum -c: a click of its own */
function sumButton(name, sum) {
	return E('button', { 'type': 'button', 'class': 'cbi-button', 'click': function() {
		save(name + '.sha256', new Blob([ sum + '  ' + name + '\n' ], { type: 'text/plain' }));
	} }, _('Download the checksum'));
}

function create() {
	var st = {}, port = '', node = E('div', { 'class': 'ispt-proof' }), caps = E('div'), copy = E('div'), key = {}, timer = null, sums = {}, groups = false;
	var fmt = function(ts) { return ts ? tz.format(ts, st.tz, tv.LOCALE) : '–'; };
	var say = function(text) { ui.addNotification(null, E('p', {}, text), 'warning'); };
	var sub = function(text) { return E('p', { 'class': 'ispt-sub' }, text); };
	var draw;

	var next = function(ms) {
		window.clearTimeout(timer);
		timer = window.setTimeout(function() {
			if (!document.body.contains(node)) return;
			/* (looked for only while somebody can see it) */
			if (!node.offsetParent) { next(); return; }
			callStatus().then(function(r) { st = r || {}; draw(); next(); }).catch(function() { next(15000); });
		}, ms != null ? ms : 5000);
	};
	var act = function(op, p, on) {
		return callAct(op, p || '', !!on).then(function(r) {
			if (!r || !r.result) say(problem(r && r.error, p)[0]);
			next(1500);
		}).catch(function(e) { say(e.message); });
	};
	var button = function(text, fn, off, cls) { return E('button', { 'class': 'cbi-button ' + (cls || ''), 'disabled': off ? '' : null, 'click': ui.createHandlerFn(null, fn) }, text); };

	/* made on the router, read from it, and its sum compared with the one there */
	var fetchCap = function(c, raw) {
		return callMake(c.id, groups, !!raw, !!raw).then(function(r) {
			if (!r || !r.result) { say(_('The capture could not be made: %s').format(r && r.error === 'gone' ? _('it is gone, newer ones took its place') : (r && r.error) || '?')); return null; }
			return fs.read_direct(r.path, 'blob').then(function(b) {
				return b.arrayBuffer().then(function(a) {
					var sum = sha256.hex(a), name = 'isp-tester-capture-' + c.id + (raw ? '-original' : '') + '.pcap';
					if (r.sha256 && r.sha256 !== sum) { say(_('The download is damaged, try again.')); return; }
					save(name, new Blob([ a ], { type: 'application/vnd.tcpdump.pcap' }));
					sums[c.id] = { name: name, sum: sum };
					/* (named in the report, overview.js) */
					try {
						var l = JSON.parse(window.sessionStorage.getItem('ispt-sums') || '[]').filter(function(s) { return s.name !== name; });
						window.sessionStorage.setItem('ispt-sums', JSON.stringify(l.concat({ name: name, sum: sum }).slice(-20)));
					} catch (e) {}
					key.caps = null;
					draw();
				});
			});
		}).catch(function(e) { say(_('The capture could not be made: %s').format(e.message)); });
	};
	var askRaw = function(c) {
		ui.showModal(_('The original capture'), [
			E('p', {}, _('It holds the real addresses of your devices and of the ISP, and the VLAN number. Give it only to somebody who needs them.')),
			E('div', { 'class': 'right' }, [ E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'btn cbi-button-negative', 'click': function() { ui.hideModal(); fetchCap(c, true); } }, _('Download the original')) ])
		]);
	};

	var drawCaps = function(c) {
		if (!c) return [ sub(st.running === false ? _('Monitoring is off.') : _('Waiting for the monitor…')) ];
		var out = [ sub(_('Keeps the headers of the last 10 seconds of TV in memory and saves them, with the 10 seconds after, when something is lost. No picture and no sound. At most 5 files, 8 MB; a restart of the router clears them.')) ];
		if (!c.on) out.push(E('p', {}, _('Off. Switch it on under Settings → IPTV → “Keep the packets around a freeze”. It takes about 3 MB of memory more.')));
		else if (c.no) out.push(E('p', { 'class': 'bad' }, problem(c.no)[0]));
		else if (!c.run) out.push(E('p', {}, _('Not running now: nobody watches, or the helper is older than this page.')));
		if (c.list.length) out.push(E('table', { 'class': 'caps' }, [ E('tr', {}, [ _('When'), _('Channel'), _('Why'), _('Seconds'), '' ].map(function(h) { return E('th', {}, h); })) ].concat(c.list.slice().reverse().map(function(x) {
			return E('tr', {}, [ E('td', {}, [ E('div', {}, fmt(x.ts)), E('div', { 'class': 'ispt-sub' }, _('no. %s').format(x.id)) ]), E('td', {}, x.ch || '–'),
				E('td', {}, [ E('div', {}, capWhy(x.why)), x.drops ? E('div', { 'class': 'bad' }, _('the router itself did not keep up with %d packets: no proof of a loss on the line').format(x.drops)) : '', x.cut ? E('div', { 'class': 'ispt-sub' }, _('cut short, too much data')) : '' ]),
				E('td', {}, _('%s before, %s after').format(tv.num(x.before, 0), tv.num(x.after, 0))),
				E('td', {}, [ button(_('Download, addresses hidden'), function() { return fetchCap(x); }), ' ', button(_('Original…'), function() { askRaw(x); }), sums[x.id] ? E('div', { 'class': 'hash' }, [ 'SHA-256 ' + sums[x.id].sum, ' ', sumButton(sums[x.id].name, sums[x.id].sum) ]) : '' ]) ]);
		}))));
		else if (c.on && !c.no) out.push(E('p', {}, _('Nothing saved yet.')));
		if (c.list.length) out.push(E('label', {}, [ E('input', { 'type': 'checkbox', 'checked': groups ? '' : null, 'change': function(ev) { groups = ev.target.checked; } }), ' ', _('Hide the channels\' group addresses too') ]), sub(sumNote()));
		return out;
	};

	var steps = function(c, p) {
		return E('details', { 'open': c.switch && !c.run ? '' : null }, [ E('summary', {}, _('The steps')), E('ol', {}, [
			E('li', {}, _('Save the settings of the switch (backup). Switch IGMP snooping off on it, and let the ISP\'s VLANs through with their tags unchanged.')),
			E('li', {}, [ _('Put the switch in between: ISP → switch → router. Not yet a cable for the copy.'), ' ',
				c.switch ? E('span', {}, [ _('In the line since %s.').format(fmt(c.switch)), ' ', button(_('It is out again'), function() { return act('switch', '', false); }) ]) : button(_('The switch is in the line now'), function() { return act('switch', '', true); }) ]),
			E('li', {}, _('Wait for several times as long as usually passes between two freezes. So it shows whether the switch alone changes anything.') + (c.switch ? ' ' + switchText(c.days) : '')),
			E('li', {}, [ _('Prepare the free port of the router. The tester only looks: it does not begin before all of this is right.'), E('pre', {}, [ 'in_bridge', 'has_vlan', 'ipv6_on', 'is_down', 'may_send' ].map(function(k) { return '# ' + problem(k, p || 'lanX')[0] + '\n' + problem(k, p || 'lanX')[1]; }).join('\n')) ]),
			E('li', {}, _('On the switch: port mirroring, source = the port towards the ISP, both directions, target = a free port. The two directions together must not be faster than that port.')),
			E('li', {}, _('Press “Check the port”. Only when nothing is found: plug the cable with the copy in, and start.')),
			E('li', { 'class': 'bad' }, _('The commands last until the router is restarted: take the cable with the copy out before any restart.')),
			E('li', {}, _('Afterwards take that cable out first, then put the port back.'))
		]) ]);
	};

	var results = function(r, live) {
		var n = r.n || {}, out = [ E('p', { 'class': 'sum' }, r.sum ? side(r.sum.best)[0] : _('Nothing found yet.')), E('p', {}, sumText(r.sum)) ];
		var ks = [ 'before', 'between', 'router', 'home', 'isp', 'unknown' ].filter(function(k) { return n[k]; });
		if (ks.length) out.push(E('table', {}, ks.map(function(k) { return E('tr', {}, [ E('td', {}, side(k)[0]), E('td', {}, _('%d×').format(n[k])) ]); })));
		if (r.lost_copy) out.push(E('p', {}, _('%d losses were on the copy only: made by the copying, not counted.').format(r.lost_copy)));
		if (!r.both) out.push(E('p', { 'class': 'bad' }, _('No report of a decoder was seen on the copy: it may carry one direction only. Then it is not known who let a channel stop.')));
		if (live && r.on === 'nodata') out.push(E('p', { 'class': 'bad' }, _('The TV does not arrive on the copy. Check the mirroring, and whether the VLAN gets through.')));
		if (live && r.slow) out.push(E('p', { 'class': 'bad' }, _('The port with the copy is slower than the line: the copy may lose packets.')));
		if ((r.list || []).length) out.push(E('details', {}, [ E('summary', {}, _('Every finding')), E('table', {}, r.list.slice().reverse().map(function(x) {
			return E('tr', {}, [ E('td', {}, fmt(x.ts)), E('td', {}, x.ch || '–'), E('td', {}, x.k === 'stop' ? _('stopped') : x.n ? (x.rtp ? _('%d packets lost').format(x.n) : _('at least %d packets lost').format(x.n)) : _('packets lost')), E('td', {}, side(x.res)[0]) ]);
		})) ]));
		return out;
	};

	var drawCopy = function(c, all) {
		if (!c) return [];
		var ports = all.ports || [], out = [ sub(_('The router alone cannot tell whether a packet reached it at all. With a managed switch in front of it that copies the ISP\'s line to a free port, it can.')) ];
		if (ports.indexOf(port) < 0) port = (c.run && c.run.port) || (c.check && ports.indexOf(c.check.port) >= 0 && c.check.port) || ports[ports.length - 1] || '';
		if (all.err) out.push(E('p', { 'class': 'bad' }, problem(all.err.code, port)[0]));
		if (c.run) {
			out.push(E('p', {}, _('Measuring on %s since %s.').format(c.run.port, fmt(c.run.ts))));
			return out.concat(results(c.run, true), [ button(_('Stop'), function() { return act('stop'); }, false, 'cbi-button-negative') ]);
		}
		out.push(steps(c, port));
		var chk = c.check && c.check.port === port ? c.check : null;
		out.push(E('div', { 'class': 'ispt-actions' }, [ E('label', {}, [ _('Port for the copy'), ' ', E('select', { 'class': 'cbi-input-select', 'change': function(ev) { port = ev.target.value; key.copy = null; draw(); } }, ports.map(function(p) { return E('option', { 'value': p, 'selected': p === port ? '' : null }, p); })) ]),
			button(_('Check the port'), function() { return act('check', port); }, !port), button(_('Start'), function() { return act('start', port); }, !port || !chk || chk.no.length > 0, 'cbi-button-action') ]));
		if (chk) out.push(chk.no.length ? E('div', {}, chk.no.map(function(k) { return E('div', {}, [ E('p', { 'class': 'bad' }, problem(k, port)[0]), problem(k, port)[1] ? E('pre', {}, problem(k, port)[1]) : '' ]); }))
			: E('p', {}, _('Port %s can be used: out of the bridge, no address, and nothing is sent on it.').format(port)));
		if (c.last) out.push(E('details', { 'open': '' }, [ E('summary', {}, _('Last measurement, %s – %s').format(fmt(c.last.ts), fmt(c.last.to))) ].concat(results(c.last))));
		out.push(sub(_('A switch in the line changes the setup too. If the freezes stop with it, that is a trace of its own and no fault of the ISP.')));
		return out;
	};

	draw = function() {
		var s = st.state || {}, put = function(k, box, what, fn) {
			var now = JSON.stringify(what);
			/* (drawn again only when it changed: an open list would close) */
			if (now === key[k]) return;
			key[k] = now;
			dom.content(box, fn());
		};
		put('caps', caps, [ s.capture, st.running, st.failed ], function() { return drawCaps(s.capture); });
		put('copy', copy, [ s.copy, s.ports, s.err ], function() { return drawCopy(s.copy, s); });
	};

	node.appendChild(E('style', {}, CSS));
	node.appendChild(E('h4', {}, _('Packets around a freeze')));
	node.appendChild(caps);
	node.appendChild(E('h4', {}, _('Measuring before the router')));
	node.appendChild(copy);
	draw();
	next(0);
	return { node: node };
}

/* what a checksum is worth, said wherever one is shown */
function sumNote() {
	return _('The SHA-256 sum shows whether the file was changed after the download. It proves neither that the data is true nor when it was made. For the time: e-mail the sum to yourself or to the ISP.');
}

return baseclass.extend({ create: create, problem: problem, side: side, sumText: sumText, switchText: switchText, capWhy: capWhy, sumNote: sumNote, sumButton: sumButton });
