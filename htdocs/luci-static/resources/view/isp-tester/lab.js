'use strict';
'require view';
'require rpc';
'require ui';
'require dom';
'require isp_tester.tz as tz';
'require isp_tester.tvtext as tv';
'require isp_tester.labtext as lab';

/*
 * "Try a change": one setting is changed for some minutes while the TV plays,
 * compared with the time before and put back - or for a day on and off by
 * turns. The page only asks for it and
 * shows it; lib/lab.uc checks, lab-run.uc acts. Closing the page stops nothing.
 */

/* text children become text nodes (see overview.js) */
var E = (function(E0) {
	var txt = function(c) { return (typeof c === 'string' || typeof c === 'number') ? [ '' + c ] : c; };
	return function(type, attr, data) {
		if (arguments.length < 3 && (attr == null || typeof attr !== 'object' || Array.isArray(attr) || attr instanceof Node))
			return E0(type, txt(attr));
		return E0(type, attr, txt(data));
	};
})(window.E);

var callStatus = rpc.declare({
	object: 'luci.isp_tester',
	method: 'change_test_status',
	expect: { '': {} }
});

var callStart = rpc.declare({
	object: 'luci.isp_tester',
	method: 'change_test_start',
	params: [ 'spec', 'min_ports', 'confirm' ],
	expect: { '': {} }
});

var callStop = rpc.declare({
	object: 'luci.isp_tester',
	method: 'change_test_stop',
	expect: { '': {} }
});

var callReport = rpc.declare({
	object: 'luci.isp_tester',
	method: 'change_test_report',
	params: [ 'id' ],
	expect: { '': {} }
});

/* one number sets all paddings: the compact mode changes only that */
var CSS = [
	'.ispt-lab{--p:.8em;--row:.45em}',
	'.ispt-lab.compact{--p:.4em;--row:.15em;font-size:.93em;line-height:1.3}',
	'.ispt-lab .bar{display:flex;gap:.5em 1em;flex-wrap:wrap;align-items:center;justify-content:space-between}',
	'.ispt-lab .bar label{display:inline-flex;gap:.4em;align-items:center;margin:0}',
	'.ispt-card{border:1px solid rgba(128,128,128,.35);border-radius:6px;padding:var(--p);margin:var(--p) 0}',
	'.ispt-card>h3{margin:0 0 .4em;font-size:1.1em}',
	'.ispt-card.PASS,.ispt-card.DEGRADED,.ispt-card.REGRESS,.ispt-card.ABORTED,.ispt-card.LITTLE{border-left-width:5px}',
	'.ispt-card.PASS{border-left-color:#1e7d3c}.ispt-card.DEGRADED{border-left-color:#f0ad4e}.ispt-card.REGRESS{border-left-color:#b3261e}.ispt-card.LITTLE{border-left-color:#3b82c4}',
	'.ispt-sub{font-size:.92em;opacity:.85;line-height:1.45;overflow-wrap:anywhere}',
	'.ispt-big{font-size:1.3em;font-weight:700;line-height:1.25}',
	'.ispt-lab p{margin:.35em 0}',
	'.ispt-chip{display:inline-block;font-size:.85em;font-weight:600;border-radius:1em;padding:.1em .7em;white-space:nowrap;background:rgba(128,128,128,.2)}',
	'.ispt-chip.PASS,.ispt-chip.better{background:#1e7d3c;color:#fff}.ispt-chip.DEGRADED,.ispt-chip.worse,.ispt-chip.mid{background:#f0ad4e;color:#222}.ispt-chip.REGRESS,.ispt-chip.bad,.ispt-chip.high{background:#b3261e;color:#fff}',
	'.ispt-lab table{width:100%;border-collapse:collapse;font-size:.93em}',
	'.ispt-lab th,.ispt-lab td{text-align:left;vertical-align:top;padding:var(--row) .5em var(--row) 0;border-top:1px solid rgba(128,128,128,.2);overflow-wrap:anywhere}',
	'.ispt-lab th{border-top:0;font-weight:600}.ispt-lab .n{text-align:right;font-variant-numeric:tabular-nums}',
	'.ispt-form{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,13em),1fr));gap:.5em .8em;margin:.5em 0}',
	'.ispt-form label{display:grid;gap:.2em;margin:0;align-content:start}',
	'.ispt-form select,.ispt-form input{width:100%;max-width:100%;box-sizing:border-box}',
	'.ispt-steps{display:flex;gap:.25em;margin:.5em 0}',
	'.ispt-steps span{flex:1;border-top:4px solid rgba(128,128,128,.3);padding-top:.25em;font-size:.85em;opacity:.7;overflow-wrap:anywhere}',
	'.ispt-steps .done{border-color:#7aa9d1}.ispt-steps .on{border-color:#2b6ca3;opacity:1;font-weight:600}',
	'.ispt-warn-text{color:#b3261e;font-weight:600}[data-darkmode="true"] .ispt-warn-text{color:#ff8a80}',
	'.ispt-axis{position:relative;max-width:900px}.ispt-axis svg{display:block;width:100%;height:auto;touch-action:pan-y}',
	'.ispt-axis .tip{position:absolute;top:0;display:none;pointer-events:none;background:#222;color:#fff;border-radius:4px;padding:.3em .5em;font-size:.82em;line-height:1.4;white-space:nowrap;z-index:2}',
	'.ispt-lab button{white-space:nowrap}',
	'.ispt-lab details>summary{cursor:pointer;font-weight:600;padding:.3em 0}'
].join('\n');

var TIMES = [ 30, 60, 120, 300, 600, 900 ];
function steps() { return [ _('Before'), _('With the change'), _('Put back'), _('Check') ]; }
/* column of the report's rows, name, unit */
function laneList() { return [ [ 2, _('TV from the ISP'), 'kbit' ], [ 3, _('Picture errors'), 'n' ], [ 5, _('TV ports, sent'), 'kbit' ], [ 7, _('Processor'), '%' ] ]; }

function chip(cls, text) { return E('span', { 'class': 'ispt-chip ' + cls }, text); }

/* the scope a change needs: said to the router, which refuses a wider one */
function scopeOf(info, c) {
	if (c.id === 'port_router' || c.id === 'port_flood' || c.id === 'fast_leave') return { kind: 'ports', ports: [ c.port ] };
	return { kind: (c.id === 'snooping' || c.id === 'querier') && !info.per_vlan ? 'bridge' : 'vlan', ports: [] };
}

/* what is chosen, complete and possible: port, value and times follow the change */
function fill(info, f) {
	var ids = Object.keys(info.changes), id = ids.indexOf(f.id) >= 0 ? f.id : ids.filter(function(i) { return !info.changes[i].why; })[0] || ids[0];
	var k = info.changes[id], o = { id: id, why: k.why || null }, now = k.now;
	if (k.ports) {
		var ps = Object.keys(k.ports);
		o.port = ps.indexOf(f.port) >= 0 ? f.port : ps.filter(function(p) { return !k.ports[p].why; })[0] || ps[0];
		now = (k.ports[o.port] || {}).now;
		o.why = (k.ports[o.port] || {}).why || o.why;
	}
	o.now = now;
	var vals = k.vals.filter(function(v) { return v !== now; });
	o.vals = vals;
	o.value = vals.indexOf(+f.value) >= 0 ? +f.value : vals.length ? vals[id === 'port_router' ? vals.length - 1 : 0] : null;
	if (o.value == null && !o.why) o.why = 'already';
	var most = k.max && !o.value ? k.max : info.max, least = k.least && k.least.vals.indexOf(o.value) >= 0 ? k.least.s : info.min;
	o.soaks = TIMES.filter(function(t) { return t >= least && t <= most; });
	o.soak = o.soaks.indexOf(+f.soak) >= 0 ? +f.soak : o.soaks[least > info.min ? 0 : Math.min(2, o.soaks.length - 1)];
	o.base = TIMES.indexOf(+f.base) >= 0 ? +f.base : 120;
	o.mode = info.long && (f.mode === 'clock' || f.mode === 'watch') ? f.mode : 'quick';
	if (o.mode !== 'quick') o.long = info.long.indexOf(+f.long) >= 0 ? +f.long : info.long[info.long.length - 1];
	return o;
}

function specOf(info, c, limits) {
	var ch = { id: c.id, value: c.value };
	if (c.port) ch.port = c.port;
	var s = { v: 1, baseline_sec: c.base, soak_sec: c.soak, target_scope: scopeOf(info, c), changes: [ ch ], rollback_policy: limits || {} };
	if (c.long) s.long = { by: c.mode, secs: c.long };
	return s;
}

function kbit(v) { return v == null ? '–' : v >= 10000 ? _('%s Mbit/s').format(tv.num(v / 1000, 0)) : _('%s Mbit/s').format(tv.num(v / 1000, 1)); }

/* small charts over one time axis: what happened at the same moment stands in
 * one line. The band = the change was on */
function lanes(rep) {
	var rows = rep.rows || [];
	if (rows.length < 3) return '';
	var LANES = laneList(), W = window.innerWidth < 700 ? 400 : 760, L = 6, H = 46, G = 18, B = 18, end = rows[rows.length - 1][0] || 1, x = function(t) { return L + (W - 2 * L) * t / end; };
	var at = function(w) { return (rep.log || []).filter(function(l) { return l.what === w; }).map(function(l) { return l.t; })[0]; };
	var on = at('changed'), off = at('rollback'), h = LANES.length * (H + G) + B, s = '';
	if (rep.long) {
		/* (hundreds of turns of two minutes would be one grey area) */
		if ((rep.bands || []).length <= 60) (rep.bands || []).forEach(function(b) { s += '<rect x="' + x(b[0]).toFixed(1) + '" y="0" width="' + Math.max(1, x(b[1]) - x(b[0])).toFixed(1) + '" height="' + (h - B) + '" fill="#f0ad4e" opacity=".18"/>'; });
		(rep.freezes || []).forEach(function(f) { var fx = x(Math.max(0, Math.min(end, f.ts - rep.ts))).toFixed(1); s += '<line x1="' + fx + '" x2="' + fx + '" y1="0" y2="' + (h - B) + '" stroke="' + (f.why ? '#888' : '#b3261e') + '" stroke-width="1.5"/>'; });
	}
	else if (on != null) s += '<rect x="' + x(on).toFixed(1) + '" y="0" width="' + Math.max(2, x(off != null ? off : end) - x(on)).toFixed(1) + '" height="' + (h - B) + '" fill="#f0ad4e" opacity=".18"/>';
	LANES.forEach(function(l, i) {
		var y0 = i * (H + G) + G, top = l[2] === '%' ? 100 : Math.max.apply(null, rows.map(function(r) { return r[l[0]] || 0; }).concat(1)), d = '', open = false;
		s += '<line x1="' + L + '" x2="' + (W - L) + '" y1="' + (y0 + H) + '" y2="' + (y0 + H) + '" stroke="currentColor" opacity=".2"/>';
		rows.forEach(function(r) {
			var v = r[l[0]];
			if (v == null) { open = false; return; }
			var y = y0 + H - (H - 2) * Math.min(1, v / top);
			if (l[2] === 'n') { if (v > 0) s += '<line x1="' + x(r[0]).toFixed(1) + '" x2="' + x(r[0]).toFixed(1) + '" y1="' + (y0 + H) + '" y2="' + y.toFixed(1) + '" stroke="#3b82c4" stroke-width="2"/>'; return; }
			d += (open ? 'L' : 'M') + x(r[0]).toFixed(1) + ' ' + y.toFixed(1);
			open = true;
		});
		if (d) s += '<path d="' + d + '" fill="none" stroke="#3b82c4" stroke-width="2" stroke-linejoin="round"/>';
		s += '<text x="' + L + '" y="' + (y0 - 5) + '"></text>';
	});
	var div = E('div', { 'class': 'ispt-axis' });
	div.innerHTML = '<svg viewBox="0 0 ' + W + ' ' + h + '" xmlns="http://www.w3.org/2000/svg" font-size="12" fill="currentColor" role="img">' + s +
		'<text class="e" x="' + (W - L) + '" y="' + (h - 4) + '" text-anchor="end" opacity=".7"></text><text class="b" x="' + L + '" y="' + (h - 4) + '" opacity=".7"></text><line class="c" y1="0" y2="' + (h - B) + '" stroke="currentColor" opacity=".5" visibility="hidden"/></svg>';
	var svg = div.firstChild, texts = svg.querySelectorAll('text:not(.e):not(.b)'), cross = svg.querySelector('.c'), tip = E('div', { 'class': 'tip' });
	var show = function(l, v) { return v == null ? '–' : l[2] === 'kbit' ? kbit(v) : l[2] === '%' ? v + ' %' : String(v); };
	LANES.forEach(function(l, i) {
		var vs = rows.map(function(r) { return r[l[0]]; }).filter(function(v) { return v != null; });
		texts[i].textContent = l[1] + ' · ' + _('at most %s').format(show(l, vs.length ? Math.max.apply(null, vs) : null));
	});
	svg.setAttribute('aria-label', _('What happened when: the change was on in the coloured part'));
	svg.querySelector('.b').textContent = '0 s';
	svg.querySelector('.e').textContent = tv.secs(end);
	div.appendChild(tip);
	svg.addEventListener('pointermove', function(ev) {
		var b = svg.getBoundingClientRect(), t = ((ev.clientX - b.left) / b.width * W - L) / (W - 2 * L) * end;
		var r = rows.reduce(function(a, c) { return Math.abs(c[0] - t) < Math.abs(a[0] - t) ? c : a; });
		cross.setAttribute('x1', x(r[0])); cross.setAttribute('x2', x(r[0])); cross.setAttribute('visibility', 'visible');
		dom.content(tip, [ E('div', {}, E('b', {}, tv.secs(r[0]))) ].concat(LANES.map(function(l) { return E('div', {}, l[1] + ': ' + show(l, r[l[0]])); })));
		tip.style.display = 'block';
		var left = (ev.clientX - b.left) > b.width / 2;
		tip.style.left = left ? '0' : 'auto'; tip.style.right = left ? 'auto' : '0';
	});
	svg.addEventListener('pointerleave', function() { tip.style.display = 'none'; cross.setAttribute('visibility', 'hidden'); });
	return div;
}

/* the two windows side by side; what changed first, nothing measured last */
function compareTable(list) {
	var rank = { bad: 0, worse: 1, better: 2, same: 3, nodata: 4 };
	return E('table', {}, [ E('tr', {}, [ E('th', {}, _('Measured')), E('th', { 'class': 'n' }, _('Before')), E('th', { 'class': 'n' }, _('With')), E('th', {}, '') ]) ].concat(
		(list || []).slice().sort(function(a, b) { return rank[a.res] - rank[b.res]; }).map(function(m) {
			var v = function(x) { return x == null ? '–' : tv.num(x, 1) + (m.per ? ' ' + _('/min') : ''); };
			return E('tr', {}, [ E('td', {}, lab.metric(m.id)), E('td', { 'class': 'n' }, v(m.a)), E('td', { 'class': 'n' }, v(m.b)), E('td', {}, chip(m.res, lab.res(m.res))) ]);
		})));
}

/* the long test: what was watched and how often the picture stopped */
function worthList(l) {
	return lab.worth(l.worth, tv.num, function(s) { return tv.secs(s >= 3600 ? Math.round(s / 3600) * 3600 : Math.max(60, Math.round(s / 60) * 60)); }).map(function(t) { return E('p', { 'class': 'ispt-sub' }, t); });
}
function sideTable(l, ask) {
	var row = function(name, s) { return E('tr', {}, [ E('td', {}, name), E('td', { 'class': 'n' }, tv.secs(s.watch)), E('td', { 'class': 'n' }, String(s.n)), E('td', { 'class': 'n' }, s.f == null ? '–' : String(s.f)) ]); };
	return E('div', {}, [ E('table', {}, [ E('tr', {}, [ E('th', {}, ''), E('th', { 'class': 'n' }, _('Watched')), E('th', { 'class': 'n' }, _('Episodes')), E('th', { 'class': 'n' }, _('Freezes')) ]), row(ask ? _('With snooping') : _('Without the change'), l.a), row(ask ? _('Without') : _('With the change'), l.b) ]),
		E('p', { 'class': 'ispt-sub' }, _('Freezes less than 2 minutes apart are one episode: they most likely have one cause. Episodes are compared.')) ].concat(worthList(l)));
}

/* rounded: minutes from an hour on would read like a measurement */
function dur(s) { return tv.secs(s >= 3600 ? Math.round(s / 3600) * 3600 : s >= 300 ? Math.round(s / 60) * 60 : s); }
/* the trials of the first stage in a few words */
function triesText(a) {
	return a.tries.map(function(t, i) {
		return _('trial %d: %s').format(i + 1, t.s == null ? _('went on') : t.k === 'full' ? _('port %s full after %s').format(t.port || '?', tv.secs(t.s)) : _('stopped after %s').format(tv.secs(t.s)));
	}).join(', ');
}
function askTable(a) {
	var k = a.kinds, out = [];
	if (a.tries.length) out.push(E('p', {}, triesText(a) + (a.rests ? ' · ' + _('stopped with snooping on in between: %d×').format(a.rests) : '')));
	if (k) out.push(E('table', {}, [ E('tr', {}, [ E('th', {}, ''), E('th', { 'class': 'n' }, _('With snooping')), E('th', { 'class': 'n' }, _('Without')) ]) ].concat([
		[ _('The channel stopped coming in'), k.a.input, k.b.input ], [ _('Stopped only at a port at home'), k.a.port, k.b.port ], [ _('Picture errors from the ISP'), k.a.cc, k.b.cc ], [ _('A port was full'), 0, k.b.full ]
	].map(function(r) { return E('tr', {}, [ E('td', {}, r[0]), E('td', { 'class': 'n' }, String(r[1])), E('td', { 'class': 'n' }, String(r[2])) ]); }))));
	return E('div', {}, out);
}

/* every TV port in one line, the ones in trouble on top: with ten decoders the
 * one that stands still must not be looked for */
function portTable(rep) {
	var a = (rep.baseline || {}).ports || {}, b = (rep.candidate || {}).ports || {}, by = {};
	(rep.receivers || []).forEach(function(r) { by[r.port] = r; });
	var bad = function(p) { return ((b[p] || {}).short_s || 0) + ((b[p] || {}).drops || 0) + ((b[p] || {}).errors || 0); };
	var ps = Object.keys(by).sort(function(x, y) { return bad(y) - bad(x) || (x < y ? -1 : 1); });
	return E('table', {}, [ E('tr', {}, [ E('th', {}, _('Port')), E('th', { 'class': 'n' }, _('Before')), E('th', { 'class': 'n' }, _('With')), E('th', { 'class': 'n' }, _('Too little')) ]) ].concat(ps.map(function(p) {
		return E('tr', {}, [ E('td', {}, [ E('b', {}, p), by[p].channels.length ? ' – ' + by[p].channels.join(', ') : '', by[p].blind ? E('div', { 'class': 'ispt-sub' }, _('no counters of the chip: not judged')) : '' ]),
			E('td', { 'class': 'n' }, kbit((a[p] || {}).kbps)), E('td', { 'class': 'n' }, kbit((b[p] || {}).kbps)), E('td', { 'class': 'n' }, by[p].blind || !b[p] ? '–' : tv.secs(Math.round(b[p].short_s || 0))) ]);
	})));
}

return view.extend({
	load: function() { return callStatus().catch(function(e) { return { failed: e.message }; }); },

	fmt: function(ts) { return ts ? tz.format(ts, this.st && this.st.tz, tv.LOCALE) : '–'; },
	run: function() { return this.st && this.st.state && this.st.state.run; },

	next: function(ms) {
		var self = this;
		window.clearTimeout(this.timer);
		this.timer = window.setTimeout(function() {
			if (!document.body.contains(self.root)) return;
			callStatus().then(function(r) { self.st = r; self.draw(); self.next(); }).catch(function() { self.next(5000); });
		}, ms != null ? ms : this.run() ? 1500 : 5000);
	},

	say: function(text, err) { ui.addNotification(null, E('p', {}, text.format(err)), 'warning'); },

	/* what will happen is shown first */
	confirm: function(c) {
		var self = this, info = this.st.state.info, k = info.changes[c.id], ok = E('input', { 'type': 'checkbox' }), high = k.risk === 'high' || (k.hints || []).length > 0;
		var go = E('button', { 'class': 'btn cbi-button-negative', 'click': function() {
			ui.hideModal();
			callStart(specOf(info, c, self.limits), +self.f.min || 0, true).then(function(r) {
				if (!r || !r.result) self.say(_('The test did not start: %s'), lab.errText(r && r.error));
				self.next(1200);
			}).catch(function(e) { self.say(_('The test did not start: %s'), e.message); });
		} }, _('Start'));
		go.disabled = high;
		ok.addEventListener('change', function() { go.disabled = !ok.checked; });
		ui.showModal(_('Try this change?'), [
			E('p', {}, E('b', {}, lab.changeText(c))),
			E('p', {}, lab.change(c.id)[1]),
			E('ul', { 'style': 'margin-left:1.2em' }, (c.long ? [
				E('li', {}, c.mode === 'clock' ? _('Takes %s. The change is on and off by turns, and the freezes on both sides are counted.').format(tv.secs(c.long))
					: _('Takes until %s were watched, 7 days at most. The change is on and off by turns, and the freezes on both sides are counted.').format(tv.secs(c.long))),
				E('li', {}, _('Watch TV as usual, change channels, switch off: while nobody watches it waits.')),
				E('li', {}, _('When the TV stops or a port fills up, the setting is put back at once and tried again later. After 3 such turns in a row the test ends.')),
				E('li', {}, _('Stop puts everything back and shows the result so far. Restarting the router puts it back too and ends the test; the result so far is kept.'))
			] : [				E('li', {}, _('Takes about %s; the change is on for %s of it.').format(tv.secs(c.base + info.settle + c.soak + info.recover), tv.secs(info.settle + c.soak))),
				E('li', {}, _('Leave the decoders on, on the channels they show now.')),
				E('li', {}, _('It is put back by itself: at the end, when the TV stops or a port fills up, when you press Stop, and when the monitor ends. Nothing is saved, so restarting the router puts it back too.'))
			]).concat((k.hints || []).map(function(h) { return E('li', { 'class': 'ispt-warn-text' }, lab.hint(h)); }))),
			high ? E('label', { 'style': 'display:block;margin:.6em 0' }, [ ok, ' ', _('The TV may stop for all decoders for a moment. I accept that.') ]) : '',
			E('div', { 'class': 'right' }, [ E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ', go ])
		]);
	},

	drawForm: function(info, busy) {
		var self = this, f = this.f, c = fill(info, f), k = info.changes[c.id];
		var set = function(key) { return function(ev) { f[key] = ev.target.value; self.key = null; self.draw(); }; };
		var pick = function(label, key, list, cur) {
			return E('label', {}, [ E('span', {}, label), E('select', { 'class': 'cbi-input-select', 'change': set(key) }, list.map(function(o) {
				return E('option', { 'value': o[0], 'selected': o[0] === cur ? '' : null, 'disabled': o[2] ? '' : null }, o[1]);
			})) ]);
		};
		var n = info.receivers.filter(function(r) { return r.channels.length; }).length, mins = [];
		for (var i = 1; i <= Math.max(1, n); i++) mins.push([ i, String(i) ]);
		f.min = Math.min(+f.min || n || 1, Math.max(1, n));
		var btn = E('button', { 'class': 'cbi-button cbi-button-action important', 'click': function() { self.confirm(c); } }, _('Try it'));
		btn.disabled = busy || !!info.no || !!c.why;
		return [
			E('div', { 'class': 'ispt-form' }, [
				pick(_('Change'), 'id', Object.keys(info.changes).filter(function(id) { return id !== 'none' || c.id === 'none'; }).map(function(id) {
					var w = info.changes[id].why;
					return [ id, lab.change(id)[0] + (w ? ' – ' + lab.errText(w) : ''), !!w ];
				}), c.id),
				k.ports ? pick(_('Port'), 'port', Object.keys(k.ports).map(function(p) { return [ p, p, !!k.ports[p].why ]; }), c.port) : '',
				c.vals.length > 1 ? pick(_('New value'), 'value', c.vals.map(function(v) { return [ v, lab.value(c.id, v) ]; }), c.value) : '',
				info.long ? pick(_('Kind of test'), 'mode', [ [ 'quick', _('Quick check') ], [ 'clock', _('Long, by the clock') ], [ 'watch', _('Long, by the time watched') ] ], c.mode) : '',
				c.long ? pick(c.mode === 'clock' ? _('Takes') : _('Time watched'), 'long', info.long.map(function(t) { return [ t, tv.secs(t) ]; }), c.long) : '',
				c.long ? '' : pick(_('Measure before'), 'base', TIMES.map(function(t) { return [ t, tv.secs(t) ]; }), c.base),
				c.long ? '' : pick(_('Measure with it'), 'soak', c.soaks.map(function(t) { return [ t, tv.secs(t) ]; }), c.soak),
				pick(_('TV ports that must be watching'), 'min', mins, f.min)
			]),
			E('p', {}, [ c.id !== 'none' && c.now != null && c.value != null ? _('Now %s, for the test %s').format(lab.value(c.id, c.now), lab.value(c.id, c.value)) + ' ' : '', chip(k.risk, lab.risk(k.risk)) ]),
			E('p', { 'class': 'ispt-sub' }, lab.change(c.id)[1]),
			c.long ? E('p', { 'class': 'ispt-sub' }, _('Each side gets about half of the time. Rare freezes need many hours of watching.')) : '',
			c.id === 'snooping' && info.flood != null ? E('p', { 'class': 'ispt-sub' }, _('All channels watched now need %s, that is %d%% of the slowest TV port.').format(kbit(info.kbps), info.flood)) : '',
			c.why ? E('p', { 'class': 'ispt-warn-text' }, _('Not possible now: %s.').format(lab.errText(c.why))) : '',
			info.changes.none ? E('details', { 'open': c.id === 'none' ? '' : null }, [ E('summary', {}, _('Advanced')), E('label', {}, [
				E('input', { 'type': 'checkbox', 'checked': c.id === 'none' ? '' : null, 'change': function(ev) { f.id = ev.target.checked ? 'none' : null; self.key = null; self.draw(); } }),
				' ', _('Check the method: the same test without changing anything. If a difference comes out, the settings are not to blame.') ]) ]) : '',
			btn
		];
	},

	/* the question the short test cannot answer: a card of its own, one button */
	drawAsk: function(info, busy) {
		var self = this, a = info.ask;
		if (!a) return '';
		var last = (this.st.results || []).filter(function(r) { return r.ts === a.last; })[0];
		var btn = E('button', { 'class': 'cbi-button cbi-button-action important', 'click': function() { self.confirmAsk(a); } }, last ? _('Check again') : _('Check it'));
		btn.disabled = busy || !!a.no;
		return E('div', { 'class': 'ispt-card' }, [ E('h3', {}, _('Should IGMP snooping be on?')),
			last ? E('p', {}, [ E('b', {}, lab.answer(last.ask.answer) + '. '), lab.answerWhy(last.ask.answer, dur), E('span', { 'class': 'ispt-sub' }, ' · ' + this.fmt(last.ts)) ]) : '',
			(a.redo || []).length ? E('p', { 'class': 'ispt-warn-text' }, _('To be repeated, this has changed since: %s.').format(a.redo.map(lab.redo).join(', '))) : '',
			E('p', { 'class': 'ispt-sub' }, _('To be expected (not measured): %s').format(a.cast.why.map(lab.cast).join(' '))),
			a.no ? E('p', { 'class': 'ispt-warn-text' }, _('Not possible now: %s.').format(lab.errText(a.no))) : '',
			btn ]);
	},

	confirmAsk: function(a) {
		var self = this, ok = E('input', { 'type': 'checkbox' }), go = E('button', { 'class': 'btn cbi-button-negative', 'click': function() {
			ui.hideModal();
			callStart({ v: 1, ask: 'snooping' }, 0, true).then(function(r) {
				if (!r || !r.result) self.say(_('The test did not start: %s'), lab.errText(r && r.error));
				self.next(1200);
			}).catch(function(e) { self.say(_('The test did not start: %s'), e.message); });
		} }, _('Start'));
		go.disabled = true;
		ok.addEventListener('change', function() { go.disabled = !ok.checked; });
		ui.showModal(_('Should IGMP snooping be on?'), [
			E('ul', { 'style': 'margin-left:1.2em' }, [
				E('li', {}, _('First snooping is switched off for %s, up to %d times. Keep one channel on: another channel starts that part again.').format(tv.secs(a.trial), a.tries)),
				E('li', {}, _('If nothing stops, it goes on for days, a few hours with snooping and a few without. Watch as usual; while nobody watches it waits, and you can stop it at any time.')),
				E('li', {}, _('When the TV stops, snooping comes back at once. Nothing is saved: Stop, or a restart of the router, puts everything back.')),
				E('li', {}, _('The setting itself is never changed. The answer says what to do.'))
			]),
			E('label', { 'style': 'display:block;margin:.6em 0' }, [ ok, ' ', _('The TV may stop a few times. I accept that.') ]),
			E('div', { 'class': 'right' }, [ E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ', go ])
		]);
	},

	drawRun: function(r) {
		var self = this, live = r.live || {}, idx = { check: -1, baseline: 0, settle: 1, soak: 1, rollback: 2, recover: 3 }[r.phase], l = r.spec.long;
		return E('div', { 'class': 'ispt-card' }, [
			E('h3', {}, r.spec.ask ? _('Should IGMP snooping be on?') : r.spec.changes.map(lab.changeText).join(', ')),
			r.ask ? E('p', {}, _('Stage %d of 2').format(r.ask.stage) + (r.ask.tries.length ? ' · ' + triesText(r.ask) : '')) : '',
			l ? '' : E('div', { 'class': 'ispt-steps' }, steps().map(function(s, i) { return E('span', { 'class': i < idx ? 'done' : i === idx ? 'on' : '' }, s); })),
			E('p', {}, lab.phase(r.phase) + (r.left != null && r.phase !== 'recover' ? ' · ' + _('about %s left').format(tv.secs(r.left)) : '')
				+ (l && l.by === 'watch' && r.long && !(r.ask && r.ask.stage === 1) ? ' · ' + _('%s of %s watched').format(tv.secs(r.long.a.watch + r.long.b.watch), tv.secs(l.secs)) : '')),
			l && r.long && !(r.ask && r.ask.stage === 1) ? sideTable(r.long, r.ask) : '',
			r.live ? E('p', { 'class': 'ispt-sub' }, (live.tv == null ? _('The TV is not seen now') : _('Channels arriving: %d').format(live.tv) + ' · ' + kbit(live.kbps)) +
				(live.cpu != null ? ' · ' + _('processor %d%%').format(live.cpu) : '')) : '',
			(live.short || []).length ? E('p', { 'class': 'ispt-warn-text' }, _('Too little arrives at: %s').format(live.short.join(', '))) : '',
			E('button', { 'class': 'cbi-button cbi-button-negative important', 'disabled': r.stopping ? '' : null, 'click': function() {
				callStop().then(function(x) { if (!x || !x.result) self.say(_('The test could not be stopped: %s'), lab.errText(x && x.error)); self.next(500); })
					.catch(function(e) { self.say(_('The test could not be stopped: %s'), e.message); });
			} }, r.stopping ? _('Putting everything back') : _('Stop and put back'))
		]);
	},

	/* one result; the whole report is read once, when it is looked at */
	drawResult: function(r) {
		var self = this, rep = this.reports[r.ts];
		if (rep === undefined) {
			this.reports[r.ts] = null;
			callReport(r.ts).then(function(x) { self.reports[r.ts] = (x && x.report) || false; self.key = null; self.draw(); }).catch(function() { self.reports[r.ts] = false; });
		}
		/* (a list within the list of children would become text) */
		return E('div', { 'class': 'ispt-card ' + r.verdict }, [
			E('div', { 'class': 'ispt-big' }, r.ask ? lab.answer(r.ask.answer) : lab.verdict(r.verdict)),
			r.ask ? E('p', {}, lab.answerWhy(r.ask.answer, dur)) : '',
			r.ask ? askTable(r.ask) : '',
			r.ask && r.ask.answer.a !== 'unknown' ? E('p', { 'class': 'ispt-sub' }, _('This holds for the setup as it was then. The setting was put back; it is in Network → Interfaces → Devices (the bridge) or in Settings → IPTV → IGMP querier.')) : '',
			E('p', {}, [ r.ask ? '' : chip(r.verdict, r.verdict), ' ', r.ask ? _('Should IGMP snooping be on?') : r.spec.changes.map(lab.changeText).join(', '), E('span', { 'class': 'ispt-sub' }, ' · ' + this.fmt(r.ts) + (r.upto ? ' · ' + _('interrupted, result until %s').format(this.fmt(r.upto)) : '')) ])
		].concat((r.why || []).map(function(w) { return E('p', { 'class': w === 'not_same' || w === 'no_return' ? 'ispt-warn-text' : '' }, lab.why(w, r.end)); }), (r.long && r.long.mixed || []).map(function(k) { return E('p', { 'class': 'ispt-warn-text' }, lab.mixed(k)); }), [
			(r.unseen || []).length && r.verdict !== 'ABORTED' ? E('p', { 'class': 'ispt-sub' }, _('Not judged, no data from these ports: %s.').format(r.unseen.join(', '))) : '',
			r.long && !(r.ask && r.ask.stage === 1) ? sideTable(r.long, r.ask) : '',
			r.long && r.long.other ? E('p', { 'class': 'ispt-sub' }, _('Freezes with another cause, not compared: %d.').format(r.long.other) + (rep && rep.freezes ? ' ' + rep.freezes.map(function(f) { return f.why; })
				.filter(function(k, i, a) { return k && a.indexOf(k) === i; }).map(lab.cause).join(', ') : '')) : '',
			(r.clock || []).length ? E('p', { 'class': 'ispt-sub' }, _('The router\'s clock was set during the test (%s): both sides were kept apart by another clock.').format(r.clock.map(function(c) { return (c.by > 0 ? '+' : '−') + tv.secs(Math.abs(c.by)); }).join(', '))) : '',
			r.long && r.long.swap ? E('p', { 'class': 'ispt-sub' }, _('Freezes while it was being switched, not counted: %d.').format(r.long.swap)) : '',
			r.long && !r.ask && r.rule_out && r.verdict !== 'ABORTED' ? E('p', { 'class': 'ispt-sub' }, _('No freeze with the change in %s of watching: only freezes rarer than about one every %s could have been missed, if they come independently of each other. The setting was put back – change it in the settings if you want to keep it.').format(tv.secs(r.long.b.watch), tv.secs(r.long.b.watch / 3))) : '',
			!r.long && r.verdict === 'PASS' && r.rule_out ? E('p', { 'class': 'ispt-sub' }, _('Too short to rule out rare freezes: fewer than about %s an hour would not have shown, if they come independently of each other. The setting was put back – change it in the settings if you want to keep it.').format(tv.num(r.rule_out, r.rule_out < 10 ? 1 : 0))) : '',
			rep ? lanes(rep) : '',
			E('details', {}, [ E('summary', {}, _('Before and with the change')), compareTable(r.compare) ]),
			r.about ? E('p', { 'class': 'ispt-sub' }, lab.about(r.about, r.long && r.long.channels)) : '',
			rep ? E('details', {}, [ E('summary', {}, _('TV ports')), portTable(rep) ]) : '',
			rep ? E('button', { 'class': 'cbi-button', 'click': function() {
				var a = E('a', { 'download': 'change-test-' + r.ts + '.json', 'href': URL.createObjectURL(new Blob([ JSON.stringify(rep, null, 1) ], { type: 'application/json' })) });
				document.body.appendChild(a); a.click(); a.remove();
				window.setTimeout(function() { URL.revokeObjectURL(a.href); }, 1000);
			} }, _('Download the report')) : rep === false ? E('p', { 'class': 'ispt-sub' }, _('The full report is gone (the router was restarted).')) : ''
		]));
	},

	draw: function() {
		var self = this, st = this.st || {}, s = st.state || {}, info = s.info, run = s.run, list = (st.results || []).slice().reverse();
		var no = st.failed ? _('The status could not be read: %s').format(st.failed) : st.role === 'ap' ? _('This router is set up as an access point: try changes on the main router.')
			: !st.running ? _('Monitoring is off. The tests need it (Overview → switch on).') : null;
		dom.content(this.top, [ no ? E('div', { 'class': 'alert-message warning' }, no) : '',
			s.err ? E('div', { 'class': 'alert-message warning' }, _('The last test: %s (%s).').format(lab.errText(s.err.code), this.fmt(s.err.ts))) : '',
			s.cleaning ? E('div', { 'class': 'alert-message warning' }, _('Something of the last test is still being put back.')) : '' ]);
		dom.content(this.live, run ? this.drawRun(run) : '');
		/* (drawn again only when it changed: an open list would close) */
		var key = JSON.stringify([ info, !!run, no, this.f, list.map(function(r) { return r.ts; }), this.shown ]);
		if (key === this.key) return;
		this.key = key;
		dom.content(this.ask, no || run || !info ? '' : this.drawAsk(info, !!run));
		dom.content(this.form, no || run ? '' : !info ? E('p', {}, _('Looking for what is possible here…')) : E('div', { 'class': 'ispt-card' }, [
			E('p', {}, info.receivers.filter(function(r) { return r.channels.length; }).map(function(r) { return r.port + ': ' + r.channels.join(', ') + (r.decoders > 1 ? ' (' + _('%d decoders').format(r.decoders) + ')' : ''); }).join(' · ') || _('No decoder is watching now.')),
			info.no ? E('p', { 'class': 'ispt-warn-text' }, _('Not possible now: %s.').format(lab.errText(info.no))) : '' ].concat(this.drawForm(info, !!run))));
		var cur = list.filter(function(r) { return r.ts === self.shown; })[0] || list[0];
		dom.content(this.out, cur ? [ E('h3', {}, _('Result')), this.drawResult(cur) ] : '');
		dom.content(this.hist, list.length < 2 ? '' : E('details', { 'open': this.shown ? '' : null }, [ E('summary', {}, _('Earlier results')), E('table', {}, list.map(function(r) {
			return E('tr', {}, [ E('td', {}, self.fmt(r.ts)), E('td', {}, r.spec.ask ? _('Should IGMP snooping be on?') : r.spec.changes.map(lab.changeText).join(', ')), E('td', {}, r.ask ? lab.answer(r.ask.answer) : chip(r.verdict, r.verdict)),
				E('td', {}, r === cur ? '' : E('button', { 'class': 'cbi-button', 'click': function() { self.shown = r.ts; self.draw(); } }, _('Show'))) ]);
		})) ]));
	},

	render: function(st) {
		var self = this, small = false;
		this.st = st || {};
		this.f = {};
		this.limits = {};
		this.reports = {};
		[ 'top', 'live', 'ask', 'form', 'out', 'hist' ].forEach(function(k) { self[k] = E('div'); });
		try { small = window.localStorage.getItem('ispt-compact') === '1'; } catch (e) {}
		var box = E('input', { 'type': 'checkbox', 'checked': small ? '' : null, 'change': function(ev) {
			self.root.classList.toggle('compact', ev.target.checked);
			try { window.localStorage.setItem('ispt-compact', ev.target.checked ? '1' : '0'); } catch (e) {}
		} });
		this.root = E('div', { 'class': 'ispt-lab' + (small ? ' compact' : '') }, [ E('style', {}, CSS),
			E('div', { 'class': 'bar' }, [ E('h2', {}, _('Try a change')), E('label', {}, [ box, _('Compact') ]) ]),
			E('p', { 'class': 'ispt-sub' }, _('Changes one setting while the TV plays, for a few minutes or a whole day, compares it with the time without it and puts it back.')),
			this.top, this.live, this.ask, this.form, this.out, this.hist ]);
		this.draw();
		this.next();
		return this.root;
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
