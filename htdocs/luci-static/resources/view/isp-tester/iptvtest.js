'use strict';
'require view';
'require rpc';
'require ui';
'require dom';
'require isp_tester.tz as tz';
'require isp_tester.tvtext as tv';
'require isp_tester.outage as outage';
'require isp_tester.nettest as nettest';
'require isp_tester.proof as proof';
'require isp_tester.selftest as selftest';

/*
 * The Tests tab, in three parts: the Internet (nettest.js), the TV, and the
 * tester itself (selftest.js).
 * The TV's: finds out which of the possible causes of TV freezes is there.
 * One button and one answer on top; the thorough test of the ISP, failures
 * brought about by hand and the single tests are folded below. The quick check
 * and the observation only listen, the active tests ask the ISP for a channel
 * nobody here watches. All of it runs in the collector (lib/tvtest.uc,
 * lib/tvfault.uc); this page starts, stops and shows it.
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
	method: 'iptv_test_status',
	expect: { '': {} }
});

var callStart = rpc.declare({
	object: 'luci.isp_tester',
	method: 'iptv_test_start',
	params: [ 'what', 'hours', 'tests', 'group', 'group2', 'own_src', 'flood_ok', 'confirm', 'mode', 'cases', 'wan_ok', 'panel_ok' ],
	expect: { '': {} }
});

var callAnswer = rpc.declare({
	object: 'luci.isp_tester',
	method: 'iptv_fault_answer',
	params: [ 'ts', 'step', 'answer' ],
	expect: { '': {} }
});

var callStop = rpc.declare({
	object: 'luci.isp_tester',
	method: 'iptv_test_stop',
	params: [ 'what' ],
	expect: { '': {} }
});

var CSS = [
	'.ispt-t{margin:.6em 0;border:1px solid rgba(128,128,128,.3);border-radius:6px}',
	'.ispt-t>div{padding:.55em .7em;border-top:1px solid rgba(128,128,128,.2)}',
	'.ispt-t>div:first-child{border-top:0}',
	'.ispt-t .hd{display:flex;gap:.6em;align-items:baseline;justify-content:space-between}',
	'.ispt-t .hd b{overflow-wrap:anywhere}',
	'.ispt-t label.hd{justify-content:flex-start;margin:0;cursor:pointer}',
	'.ispt-sub{font-size:.92em;opacity:.85;line-height:1.45;overflow-wrap:anywhere}',
	'.ispt-sub li{color:inherit}',
	'.ispt-chip{flex:none;font-size:.85em;font-weight:600;border-radius:1em;padding:.1em .7em;white-space:nowrap;background:rgba(128,128,128,.2)}',
	'.ispt-chip.ok,.ispt-chip.excluded{background:#1e7d3c;color:#fff}',
	'.ispt-chip.problem,.ispt-chip.confirmed{background:#b3261e;color:#fff}',
	'.ispt-chip.likely{background:#f0ad4e;color:#222}',
	'.ispt-actions{display:flex;gap:.5em .8em;flex-wrap:wrap;align-items:center;margin:.8em 0}',
	'.ispt-actions label{display:inline-flex;gap:.4em;align-items:center;flex-wrap:wrap}',
	'.ispt-actions select{max-width:100%}',
	'.ispt-bar{height:.6em;border-radius:.3em;background:rgba(128,128,128,.25);overflow:hidden;margin:.4em 0}',
	'.ispt-bar>div{height:100%;background:#3b82c4}',
	'.ispt-obs{width:100%;border-collapse:collapse;font-size:.92em}',
	'.ispt-obs th,.ispt-obs td{text-align:left;vertical-align:top;padding:.35em .4em;border-top:1px solid rgba(128,128,128,.25)}',
	'.ispt-obs th{border-top:0;font-weight:600}',
	'.ispt-obs .n{text-align:right;white-space:nowrap}',
	'.ispt-warn-text{color:#b3261e;font-weight:600}',
	'[data-darkmode="true"] .ispt-warn-text{color:#ff8a80}',
	'.ispt-part{display:flex;gap:.3em;margin:.6em 0 1em;padding:.25em;border-radius:10px;background:rgba(128,128,128,.15);max-width:26em}',
	'.ispt-part button{flex:1;font:inherit;font-weight:600;color:inherit;height:auto;min-height:2.6em;margin:0;border:0;border-radius:8px;background:none;cursor:pointer}',
	'.ispt-part button[aria-selected="true"]{background:#2b6ca3;color:#fff}',
	'.ispt-off{opacity:.5;pointer-events:none}',
	'.ispt-main{border:1px solid rgba(128,128,128,.35);border-left:5px solid #8a8a8a;border-radius:6px;padding:.7em .9em;margin:.7em 0}',
	'.ispt-main.isp,.ispt-main.router,.ispt-main.home{border-left-color:#b3261e}',
	'.ispt-main.found{border-left-color:#f0ad4e}',
	'.ispt-main.none{border-left-color:#1e7d3c}',
	'.ispt-main .big{font-size:1.3em;font-weight:700;line-height:1.25}',
	'.ispt-main p{margin:.35em 0}',
	'.ispt-main .ispt-actions{margin:.6em 0 0}',
	'.ispt-fold{border:1px solid rgba(128,128,128,.3);border-radius:6px;margin:.5em 0}',
	'.ispt-fold>summary{display:flex;gap:.6em;align-items:center;justify-content:space-between;cursor:pointer;padding:.6em .8em;font-weight:600;list-style:none}',
	'.ispt-fold>summary::-webkit-details-marker{display:none}',
	'.ispt-fold>summary::before{content:"▸";flex:none;opacity:.6}',
	'.ispt-fold[open]>summary::before{content:"▾"}',
	'.ispt-fold>summary>span:first-child{flex:1}',
	'.ispt-fold>div{padding:0 .8em .7em}',
	'.ispt-form{display:grid;grid-template-columns:minmax(0,1fr);gap:.5em;margin:.6em 0}',
	'.ispt-form select{width:100%;max-width:100%;box-sizing:border-box}',
	'.ispt-form .two{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:.5em}',
	'.ispt-lines{display:grid;grid-template-columns:max-content minmax(0,1fr);gap:.25em .8em;font-size:.92em;line-height:1.45;margin:.4em 0;overflow-wrap:anywhere}',
	'.ispt-goals{display:grid;gap:.45em}',
	'.ispt-goals label{display:flex;gap:.5em;align-items:baseline;margin:0;cursor:pointer}',
	'.ispt-modes{display:flex;gap:.3em 1.2em;flex-wrap:wrap}',
	'.ispt-modes label{display:inline-flex;gap:.4em;align-items:center}',
	'@media(max-width:600px){.ispt-obs{font-size:.85em}.ispt-obs th,.ispt-obs td{padding:.3em .25em}}'
].join('\n');

/* the active tests: about how many seconds each takes (measured; an ISP that
 * cuts late adds up to 10 s per leave in A1, A2 and A7) */
var ACTIVE = [ [ 'a1', 20 ], [ 'a2', 20 ], [ 'a3', 20 ], [ 'a4', 30 ], [ 'a5', 10 ], [ 'a6', 95 ], [ 'a7', 15 ], [ 'a9', 45 ], [ 'a11', 95 ], [ 'a8', 370 ], [ 'a10', 20 ] ];
var FULL = [ 'a1', 'a2', 'a3', 'a4', 'a5', 'a6', 'a7', 'a9', 'a11' ];
var QUICK = [ 'querier', 'general', 'uplink', 'suppress', 'ports', 'links', 'quality', 'load' ];

function chip(cls, text) { return E('span', { 'class': 'ispt-chip ' + cls }, text); }

/* a folded part: stays as the user left it, only its contents are drawn anew */
function fold(title, kids, open) {
	return E('details', { 'class': 'ispt-fold', 'open': open ? '' : null }, [ E('summary', {}, [ E('span', {}, title) ]), E('div', {}, kids) ]);
}

/* in a series: all that is possible, but the ISP's line only when it is ticked */
function chosen(f, id) { return f.off[id] == null ? id !== 'h2' : !f.off[id]; }

function sameCase(a, b) { return a.id + '+' + b.id; }

/* why two cases cannot be done at once, null = they can. The table comes from
 * the router (conflict_table, tvfcase.uc): the rule is written down once */
function conflictOf(info, a, b) {
	var t = (a.port && a.port === b.port ? info.same : info.other) || {};
	return t[sameCase(a, b)] || t[sameCase(b, a)] || null;
}

/* what a case can be done on: [ [ value, text ] ] */
function targetsOf(info, id) {
	var c = info.cases[id] || {}, to = info.to || {}, l = c.at ? to[c.at] || [] : [];
	if (c.at === 'dec') return l.map(function(d) { return [ d.mac, (d.name || _('Decoder')) + ' (' + d.port + ')' ]; });
	return l.map(function(p) {
		var n = (to.dec || []).filter(function(d) { return d.port === p && d.name; }).map(function(d) { return d.name; });
		return [ p, n.length ? p + ' – ' + n.join(', ') : p ];
	});
}

/* the choice of one case completed: the shortest time, the first port - one
 * this page does not come through, where that matters */
function fillCase(info, c, panel) {
	var k = info.cases[c.id];
	if (!k) return null;
	var o = { id: c.id };
	if (k.p) o.p = k.p.some(function(p) { return String(p) === String(c.p); }) ? k.p.filter(function(p) { return String(p) === String(c.p); })[0] : k.p[0];
	if (k.at) {
		var l = targetsOf(info, c.id).map(function(t) { return t[0]; });
		if (c.id === 'h1' || c.id === 'h3') l.sort(function(a, b) { return ((panel || []).indexOf(a) >= 0 ? 1 : 0) - ((panel || []).indexOf(b) >= 0 ? 1 : 0); });
		var key = k.at === 'dec' ? 'mac' : 'port';
		o[key] = l.indexOf(c[key]) >= 0 ? c[key] : l[0];
	}
	return o;
}

/* the second case beside the first one: on another port when the one chosen
 * (or the first) does not go together with it. { c, why } */
function fillSecond(info, a, c, panel) {
	var b = fillCase(info, c, panel), why = conflictOf(info, a, b);
	if (!why || !b.port) return { c: b, why: why };
	var ok = targetsOf(info, c.id).map(function(t) { return Object.assign({}, b, { port: t[0] }); }).filter(function(x) { return !conflictOf(info, a, x); })[0];
	return ok ? { c: ok, why: null } : { c: b, why: why };
}

/* label and text, line by line */
function lines(list) {
	return E('div', { 'class': 'ispt-lines' }, [].concat.apply([], list.map(function(l) { return [ E('b', {}, l[0]), E('div', {}, l[1]) ]; })));
}

/* before the start: what will be seen, for how long, and the Internet */
function ahead(cases) {
	var secs = cases.map(tv.faultSecs), see = cases.map(function(c) { return tv.faultSee(c.id); }).filter(function(t, i, l) { return l.indexOf(t) === i; });
	return lines([ [ _('On the TV'), see.join(' ') ], [ _('Takes'), _('about %s').format(tv.secs(Math.max.apply(null, secs))) ], [ _('Internet'), tv.faultNet(cases) ] ]);
}

/* results of the quick check or the active tests, one block each */
function results(list) {
	return E('div', { 'class': 'ispt-t' }, list.map(function(x) {
		var active = /^a\d/.test(x.id);
		return E('div', {}, [
			E('div', { 'class': 'hd' }, [ E('b', {}, (active ? x.id.toUpperCase() + ' · ' : '') + tv.title(x.id)), chip(x.res, tv.resText(x.res)) ]),
			E('div', { 'class': 'ispt-sub' }, tv.why(x) + (x.part && x.why !== 'part' ? ' ' + _('(%d of %d attempts)').format(x.part[0], x.part[1]) : ''))
		]);
	}));
}

function causeList(list) {
	return E('div', { 'class': 'ispt-t' }, list.map(function(x) {
		var ev = (x.ev || []).map(function(e) { return tv.evText(e, true); }).filter(function(t) { return t; });
		return E('div', {}, [
			E('div', { 'class': 'hd' }, [ E('b', {}, tv.causeText(x.c)), chip(x.v, tv.verdictText(x.v)) ]),
			ev.length ? E('div', { 'class': 'ispt-sub' }, ev.join(' · ')) : ''
		]);
	}));
}

/* the main evidence: where the question came from × the answer × what followed */
function obsTable(o) {
	var rows = (o.rows || []).filter(function(r) { return r.watched; });
	var right = (o.rows || []).filter(function(r) { return !r.watched; }).reduce(function(n, r) { return n + r.n; }, 0);
	var nq = o.nq || {}, out = [];
	out.push(E('tr', {}, [ E('th', {}, _('Question of the ISP')), E('th', {}, _('Answer from home')), E('th', { 'class': 'n' }, _('Cases')), E('th', { 'class': 'n' }, _('Stopped')) ]));
	rows.forEach(function(r) {
		var by = Object.keys(r.by || {}).map(function(b) { return tv.backText(b) + ' ' + r.by[b] + '×'; }).join(', ');
		out.push(E('tr', {}, [
			E('td', {}, tv.srcText(r.src)),
			E('td', {}, [ tv.ansText(r.ans), r.ms != null ? E('div', { 'class': 'ispt-sub' }, _('usually after %s, at most %s').format(tv.ms(r.ms), tv.ms(r.ms_max))) : '' ]),
			E('td', { 'class': 'n' }, r.n + (r.rep > r.n ? ' (' + r.rep + ')' : '')),
			E('td', { 'class': 'n' }, r.stop ? E('b', { 'class': 'ispt-warn-text' }, r.stop) : '0')
		]));
		if (r.stop || r.link)
			out.push(E('tr', {}, E('td', { 'colspan': 4, 'class': 'ispt-sub', 'style': 'border-top:0' }, [
				r.stop ? _('stopped %s after the question, back after %s (at most %s): %s').format(tv.secs(r.cut), tv.secs(r.back), tv.secs(r.back_max), by) : '',
				r.link ? ' ' + _('%d× the port towards the ISP had errors just then (not counted)').format(r.link) : '' ])));
	});
	if (!rows.length) out.push(E('tr', {}, E('td', { 'colspan': 4 }, _('No question about a channel watched here yet.'))));
	var notes = [];
	if (nq.rep) notes.push(_('Stopped without any question although reports went out: %d×.').format(nq.rep));
	if (nq.norep) notes.push(_('Stopped without a question, no report had gone out for long: %d×.').format(nq.norep));
	if (nq.all) notes.push(_('All channels stopped at once: %d×.').format(nq.all));
	if (nq.link) notes.push(_('Stopped together with errors on the port towards the ISP: %d×.').format(nq.link));
	if (right) notes.push(_('Questions after the last viewer here had left: %d (a stop is right then).').format(right));
	if (o.idle) notes.push(_('Questions about channels nobody here watched: %d.').format(o.idle));
	if (o.gaps) notes.push(_('Not observed: %s in %d gaps (restart of the monitor).').format(tv.secs(o.gap_s), o.gaps));
	return E('div', {}, [
		E('table', { 'class': 'ispt-obs' }, out),
		E('div', { 'class': 'ispt-sub', 'style': 'margin-top:.4em' }, _('In brackets: all questions, repeated ones included. A series of questions about one channel counts as one case.')),
		notes.length ? E('ul', { 'class': 'ispt-sub', 'style': 'margin:.4em 0 0 1.2em' }, notes.map(function(n) { return E('li', {}, n); })) : ''
	]);
}

/* two results side by side; a part one of them lacks reads "–" */
function compareRows(a, b) {
	var by = function(r, part) { var o = {}; ((r && r[part] && r[part].res) || []).forEach(function(x) { o[x.id] = x; }); return o; };
	var out = [], q = [ by(a, 'quick'), by(b, 'quick') ], t = [ by(a, 'active'), by(b, 'active') ];
	var key = function(x) {
		if (!x) return '–';
		var n = x.ms != null ? tv.ms(x.ms) : x.cut != null && x.n ? _('%d of %d cut').format(x.cut, x.n) : null;
		return tv.resText(x.res) + (n ? ' · ' + n : '');
	};
	QUICK.forEach(function(id) { if (q[0][id] || q[1][id]) out.push([ tv.title(id), key(q[0][id]), key(q[1][id]) ]); });
	ACTIVE.map(function(x) { return x[0]; }).sort(function(x, y) { return +x.slice(1) - +y.slice(1); })
		.forEach(function(id) { if (t[0][id] || t[1][id]) out.push([ id.toUpperCase() + ' · ' + tv.title(id), key(t[0][id]), key(t[1][id]) ]); });
	var obs = function(r, src) { if (!r || !r.obs) return '–'; var s = tv.obsSum(r.obs, src, [ 'ok' ]); return _('%d of %d cut').format(s.stop, s.n); };
	if ((a && a.obs) || (b && b.obs)) {
		out.push([ _('Observation: outside question, answered in time'), obs(a, 'out'), obs(b, 'out') ]);
		out.push([ _('Observation: leave at home, answered in time'), obs(a, 'home'), obs(b, 'home') ]);
	}
	return out;
}

/* the short report for the ISP: times, counts, delays - and what it cannot
 * tell. Channels by name; no address, MAC or VLAN is in the results at all */
function ispReport(r, now, fmt) {
	var x = function(v) { return String(v == null ? '' : v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'); };
	var o = r.obs, active = {}, h = [];
	((r.active && r.active.res) || []).forEach(function(a) { active[a.id] = a; });
	h.push('<h1>' + x(_('IPTV channel interruptions – measurement')) + '</h1><p>' + x(_('Generated %s. %s.').format(fmt(now), tv.versions(r.ver))) + '</p>');
	if (o) {
		var out = tv.obsSum(o, 'out', [ 'ok' ]), home = tv.obsSum(o, 'home', [ 'ok' ]);
		h.push('<h2>' + x(_('Observation')) + '</h2><p>' + x(_('%s – %s, a channel was watched for %s of it.').format(fmt(o.from), fmt(o.end || now), tv.secs(o.watch_s))) + '</p><ul>' +
			'<li>' + x(_('IGMP group-specific queries nobody here caused, answered in time: %d. The channel stopped anyway: %d.').format(out.n, out.stop)) + '</li>' +
			'<li>' + x(_('The same after a leave from here, with another decoder still watching: %d, stopped: %d.').format(home.n, home.stop)) + '</li>' +
			'<li>' + x(_('Stops without any query although membership reports were being sent: %d.').format((o.nq || {}).rep || 0)) + '</li></ul>');
		var cuts = (o.recent || []).filter(function(c) { return c.stop && c.watched; });
		if (cuts.length)
			h.push('<table><tr>' + [ _('Time'), _('Channel'), _('Query'), _('Answer after'), _('Stopped after'), _('Interruption') ].map(function(t) { return '<th>' + x(t) + '</th>'; }).join('') + '</tr>' +
				cuts.map(function(c) {
					return '<tr>' + [ fmt(c.ts), c.ch || '–', c.src === 'none' ? _('none') : tv.srcText(c.src), c.ms != null ? tv.ms(c.ms) + (c.lim ? ' / ' + tv.secs(c.lim) : '') : '–',
						c.cut != null ? tv.secs(c.cut) : '–', c.back != null ? tv.secs(c.back) : tv.backText(c.by) ].map(function(v) { return '<td>' + x(v) + '</td>'; }).join('') + '</tr>';
				}).join('') + '</table>');
	}
	if (r.active) {
		h.push('<h2>' + x(_('Active tests')) + '</h2><p>' + x(_('%s, IGMPv2 reports and leaves for one test channel nobody was watching; no queries were sent.').format(fmt(r.active.ts))) + '</p><ul>' +
			r.active.res.filter(function(a) { return a.res === 'ok' || a.res === 'problem'; }).map(function(a) { return '<li>' + x(tv.title(a.id) + ': ' + tv.why(a) + (a.ts ? ' (' + fmt(a.ts) + ')' : '')) + '</li>'; }).join('') + '</ul>');
	}
	h.push('<h2>' + x(_('What this cannot tell')) + '</h2><p>' + x(_('The times are those at the customer\'s router: the answers left it in time, whether they reached the ISP\'s equipment is not visible from here. That a query came from another subscriber\'s leave is concluded from nobody at home having left the channel.')) + '</p>');
	return '<!DOCTYPE html><html><head><meta charset="utf-8"><title>' + x(_('IPTV channel interruptions – measurement')) + '</title><style>body{font:14px/1.45 sans-serif;margin:2em;color:#222;max-width:60em}h1{font-size:1.4em}h2{font-size:1.1em;margin-top:1.4em}' +
		'table{border-collapse:collapse;width:100%}th,td{text-align:left;padding:.25em .5em;border-bottom:1px solid #ddd}@media print{button{display:none}}</style></head><body><button onclick="window.print()" style="float:right">' +
		x(_('Print / save as PDF')) + '</button>' + h.join('') + '</body></html>';
}

return view.extend({
	load: function() {
		return callStatus().catch(function(e) { return { failed: e.message }; });
	},

	fmt: function(ts) { return ts ? tz.format(ts, this.st && this.st.tz, tv.LOCALE) : '–'; },

	/* the Internet's part or the TV's: the other one is neither shown nor asked for */
	part: function(which) {
		var self = this;
		this.which = which;
		Object.keys(this.parts).forEach(function(k) {
			self.parts[k].style.display = k === which ? '' : 'none';
			self.tabs[k].setAttribute('aria-selected', k === which ? 'true' : 'false');
		});
		try { window.sessionStorage.setItem('ispt-tests', which); } catch (e) {}
		if (this.own_parts[which]) this.nextPart(which, 0);
		/* (not on the page yet: LuCI puts it there after render()) */
		else this.next(document.body.contains(this.root) ? 0 : null);
	},

	/* the parts that ask the router by themselves (net, self) */
	nextPart: function(k, ms) {
		var self = this;
		window.clearTimeout(this.partTimer);
		this.partTimer = window.setTimeout(function() {
			if (self.which !== k || (self.shown && !document.body.contains(self.root))) return;
			self.own_parts[k].refresh().then(function(again) { if (self.which !== k) return; self.shown = document.body.contains(self.root); self.nextPart(k, again); });
		}, ms);
	},

	/* asked again: soon while something runs */
	next: function(ms) {
		var self = this;
		window.clearTimeout(this.timer);
		if (this.own_parts[this.which]) return;
		this.timer = window.setTimeout(function() {
			if (!document.body.contains(self.root)) return;
			callStatus().then(function(r) { self.st = r; self.channels(); self.draw(); self.next(); }).catch(function() { self.next(5000); });
		}, ms != null ? ms : (this.run() ? 1500 : 6000));
	},

	run: function() { return this.st && this.st.state && this.st.state.run; },

	start: function(what, arg) {
		var self = this;
		arg = arg || {};
		return callStart(what, arg.hours || 0, arg.tests || [], arg.group || '', arg.group2 || '', !!arg.own_src, !!arg.flood_ok, !!arg.confirm, arg.mode || '', arg.cases || [], !!arg.wan_ok, !!arg.panel_ok).then(function(r) {
			if (!r || !r.result) ui.addNotification(null, E('p', {}, _('The test did not start: %s').format(tv.errText(r && r.error))), 'warning');
			self.next(1200);
		}).catch(function(e) { ui.addNotification(null, E('p', {}, _('The test did not start: %s').format(e.message)), 'error'); });
	},

	/* the one button: the quick check, and the observation beside it */
	checkTv: function() {
		var self = this, o = this.st.state && this.st.state.obs;
		return (o && o.on ? Promise.resolve() : callStart('obs', 24, [], '', '', false, false, false, '', [], false, false).catch(function() {}))
			.then(function() { return self.start('quick'); });
	},

	stop: function(what) {
		var self = this;
		return callStop(what).then(function(r) {
			if (!r || !r.result) ui.addNotification(null, E('p', {}, _('The test could not be stopped: %s').format(tv.errText(r && r.error))), 'warning');
			self.next(1200);
		}).catch(function(e) { ui.addNotification(null, E('p', {}, _('The test could not be stopped: %s').format(e.message)), 'error'); });
	},

	/* what will be sent is shown first */
	confirm: function(tests) {
		var self = this, st = this.st, two = tests.indexOf('a10') >= 0;
		var g = this.chan.value, g2 = this.chan2.value, sw = E('input', { 'type': 'checkbox' }), own = this.own.checked;
		if (!g || (two && (!g2 || g2 === g))) {
			ui.addNotification(null, E('p', {}, two ? _('Choose two different test channels.') : _('Choose a test channel first.')), 'warning');
			return;
		}
		var secs = ACTIVE.reduce(function(n, a) { return tests.indexOf(a[0]) >= 0 ? n + a[1] : n; }, 0);
		var isSwitch = !!(st.state && st.state.sw);
		/* (nothing to press until the box is ticked) */
		var go = E('button', { 'class': 'btn cbi-button-positive', 'click': function() {
			ui.hideModal();
			self.start('active', { tests: tests, group: g, group2: two ? g2 : '', own_src: own, flood_ok: sw.checked, confirm: true });
		} }, _('Start'));
		go.disabled = isSwitch;
		sw.addEventListener('change', function() { go.disabled = isSwitch && !sw.checked; });
		ui.showModal(_('Start the active tests?'), [
			E('p', {}, _('The router will ask the ISP for the channel “%s” and leave it again, in your home\'s name (IGMPv2 reports and leaves, at least 2 s between two leaves). Nothing else is sent, no queries and no address of anybody else.').format(st.channels[g])),
			E('ul', { 'style': 'margin-left:1.2em' }, [
				E('li', {}, _('Tests: %s, about %s.').format(tests.map(function(t) { return t.toUpperCase(); }).join(', '), tv.secs(secs))),
				E('li', {}, _('Your line carries 5–12 Mbit/s more meanwhile%s.').format(two ? _(', twice that for 10 s in A10') : '')),
				E('li', {}, _('The TV should go on. If the ISP limits the number of channels per line, a decoder may stop – then press Stop.')),
				own ? E('li', {}, _('The messages carry the address of one of your decoders that is on.')) : ''
			]),
			isSwitch ? E('label', { 'style': 'display:block;margin:.6em 0' }, [ sw, ' ', _('The port towards the ISP belongs to the router\'s switch chip. I accept that the test channel may also be sent to other ports of the router.') ]) : '',
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ',
				go
			])
		]);
	},

	/* ---- drawn again with every answer (the inputs are not) */
	draw: function() {
		var self = this, st = this.st || {}, s = st.state || {}, run = s.run, obs = s.obs, list = st.results || [], last = list[list.length - 1];
		var ap = st.role === 'ap', idle = !ap && st.running;
		var part = function(what) { for (var i = list.length - 1; i >= 0; i--) if (list[i][what]) return list[i][what]; return null; };
		var q = part('quick'), a = part('active');
		var is = function(what) { return !!run && run.what === what; };

		dom.content(this.top, [
			st.failed ? E('div', { 'class': 'alert-message warning' }, _('The status could not be read: %s').format(st.failed)) : '',
			ap ? E('div', { 'class': 'alert-message notice' }, _('This router is set up as an access point. The ISP\'s questions and the answers pass the main router: run the tests there.')) : '',
			!ap && !st.failed && !st.running ? E('div', { 'class': 'alert-message warning' }, _('Monitoring is off. The tests need it (Overview → switch on).')) : '',
			s.err ? E('div', { 'class': 'alert-message warning' }, _('The last test: %s (%s).').format(tv.errText(s.err.code, s.err), this.fmt(s.err.ts))) : '',
			s.blind ? E('div', { 'class': 'alert-message notice' }, _('No message of a decoder has been seen on the port towards the ISP lately. If a decoder is on, the switch chip passes them by itself, and answers will read “not known”.')) : ''
		]);
		this.body.classList.toggle('ispt-off', ap);

		/* a run */
		var prog = function(r) {
			var cur = r.what === 'quick' ? (r.wait === 'query' ? _('waiting for the ISP\'s question') : _('waiting for the answers'))
				: r.cur ? _('%s, attempt %d of %d').format(tv.title(r.cur.t), r.cur.i, r.cur.n) : _('starting');
			return [ E('div', { 'class': 'ispt-bar' }, E('div', { 'style': 'width:' + Math.max(2, Math.min(100, r.pct || 0)) + '%' })),
				E('p', { 'class': 'ispt-sub' }, r.stopping ? _('Stopping, the test channel is being left…') : cur + (r.left != null ? ' · ' + _('about %s left').format(tv.secs(r.left)) : '')) ];
		};

		/* one button, one answer */
		this.tvBtn.disabled = this.quickBtn.disabled = !idle || !!run;
		this.tvStop.style.display = is('quick') ? '' : 'none';
		var sum = tv.summary(s.causes, q && q.res);
		this.main.className = 'ispt-main ' + (sum.found ? 'found' : sum.who);
		dom.content(this.main, [
			E('div', { 'class': 'big' }, sum.head),
			sum.text ? E('p', {}, sum.text + '.') : '',
			sum.num ? E('p', {}, E('b', {}, sum.num)) : '',
			sum.who !== 'unknown' && sum.who !== 'none' && !sum.found && !sum.sure ? E('p', { 'class': 'ispt-sub' }, _('A hint so far, no proof: that takes three cases.')) : '',
			sum.todo ? E('p', {}, _('What to do: %s').format(sum.todo)) : '',
			last || obs ? E('div', { 'class': 'ispt-actions' }, E('button', { 'class': 'cbi-button', 'click': function() { self.report(); } }, _('Report for the ISP'))) : ''
		]);
		dom.content(this.tvOut, is('quick') ? prog(run) : [
			E('p', { 'class': 'ispt-sub' }, obs && obs.on ? _('Observing in the background%s. Sends nothing.').format(obs.until ? ' ' + _('until %s').format(this.fmt(obs.until)) : '')
				: q ? _('Checked: %s.').format(this.fmt(q.ts)) : _('Takes one to two minutes, sends nothing, and goes on observing for 24 hours.')) ]);

		/* three rows */
		[ 'isp', 'router', 'home' ].forEach(function(k) {
			var d = tv.side(k, s.causes, q && q.res), row = self.rows[k];
			dom.content(row.firstChild, [ E('span', {}, tv.sideText(k)), chip(d.res, tv.sideChip(d)) ]);
			dom.content(row.lastChild, !d.causes.length && !d.tests.length ? E('p', { 'class': 'ispt-sub' }, _('Nothing has been checked yet.')) : [
				d.causes.length ? causeList(d.causes) : '',
				d.tests.length ? results(d.tests) : ''
			]);
		});

		/* the thorough test, the single ones */
		var bad = st.setup || (!st.tool ? 'no_tool' : !st.nft ? 'no_nft' : null);
		this.fullBtn.disabled = this.selBtn.disabled = !idle || !!run || !!bad;
		this.fullStop.style.display = this.runStop.style.display = is('active') ? '' : 'none';
		var count = function(l, res) { return l.filter(function(x) { return x.res === res; }).length; };
		dom.content(this.fullOut, is('active') ? prog(run) : [
			bad && !ap ? E('p', { 'class': 'ispt-warn-text' }, _('Not possible now: %s.').format(tv.errText(bad))) : '',
			a ? E('p', { 'class': 'ispt-sub' }, _('Last time %s: %d fine, %d with a problem, %d undetermined.').format(this.fmt(a.ts), count(a.res, 'ok'), count(a.res, 'problem'), count(a.res, 'unknown')) +
				(a.end ? ' ' + _('Ended early: %s.').format(tv.errText(a.end)) : '')) : ''
		]);
		dom.content(this.actOut, a ? [ E('p', { 'class': 'ispt-sub' }, _('Last run: %s, %s, channel %s, %d leaves sent.').format(this.fmt(a.ts), tv.secs(a.secs), a.ch || '–', a.leaves || 0)), results(a.res) ] : '');
		dom.content(this.helpOut, !s.causes ? '' : [
			E('ul', { 'class': 'ispt-sub', 'style': 'margin-left:1.2em' }, tv.helperText(s.causes.helper).map(function(t) { return E('li', {}, t); })),
			E('p', { 'class': 'ispt-sub' }, _('One case never confirms a cause; it takes three. Good results of A3 and A11 do not rule out cuts after a question from outside – only the observation can tell.'))
		]);

		/* the observation */
		this.obsBtn.disabled = !idle || !!(obs && obs.on);
		this.obsHours.disabled = this.obsBtn.disabled;
		this.obsStop.style.display = obs && obs.on ? '' : 'none';
		dom.content(this.obsOut, !obs ? '' : [
			E('p', { 'class': 'ispt-sub' }, obs.on
				? _('Observing since %s, until %s; a channel was watched for %s.').format(this.fmt(obs.from), obs.until ? this.fmt(obs.until) : _('switched off'), tv.secs(obs.watch_s)) + (obs.open ? ' ' + _('%d question(s) being followed.').format(obs.open) : '')
				: _('Observed %s – %s; a channel was watched for %s.').format(this.fmt(obs.from), this.fmt(obs.end), tv.secs(obs.watch_s))),
			obsTable(obs)
		]);

		this.compare();
		this.drawFault(is('fault') ? run : null, idle && !run);
	},

	/* ---- failures brought about by hand */

	/* the forms - by what one wants to check, and all cases under Advanced. Drawn
	 * again only when the choice or what is possible changed (an open list would
	 * close every second) */
	drawFault: function(run, idle) {
		var self = this, st = this.st || {}, info = st.faults;
		var no = !info || !info.cases ? (st.running ? 'wait' : 'not_running') : info.no;
		[ this.fault, this.faultAll ].forEach(function(f) {
			var key = JSON.stringify([ info && info.cases, info && info.to, no, st.panel, f.set, f.off, f.mode, f.goal, f.a, f.b ]);
			if (key !== f.key) {
				dom.content(f.form, no ? E('p', { 'class': 'ispt-warn-text' }, no === 'wait' ? _('Looking for what is possible here…') : _('Not possible now: %s.').format(tv.errText(no)))
					: f.goal !== undefined ? self.goalInputs(info, f) : self.faultInputs(info, f));
				f.key = JSON.stringify([ info && info.cases, info && info.to, no, st.panel, f.set, f.off, f.mode, f.goal, f.a, f.b ]);
			}
			f.btn.disabled = !idle || !!no || !self.faultCases(f).length;
		});
		this.faultStop.style.display = run ? '' : 'none';
		dom.content(this.faultRun, !run ? '' : [
			E('div', { 'class': 'ispt-bar' }, E('div', { 'style': 'width:' + Math.max(2, Math.min(100, run.pct || 0)) + '%' })),
			E('p', { 'class': 'ispt-sub' }, (run.n > 1 ? _('%d of %d').format(run.i, run.n) + ' · ' : '') +
				(run.step || []).map(function(c) { return tv.faultCase(c.id)[0]; }).join(' + ') + ': ' +
				(run.stopping ? _('stopping, everything is being put back…') : run.phase === 'check' ? _('checking whether the channel passes here') :
				run.phase === 'on' ? _('on, about %s left').format(tv.secs(run.left)) : _('over, waiting for the TV to come back')))
		]);
		var rk = JSON.stringify([ st.fault_results, this.answered ]);
		if (rk !== this.faultResKey) {
			this.faultResKey = rk;
			dom.content(this.faultOut, this.faultResults((st.fault_results || []).slice(-1)[0]));
		}
		return self;
	},

	/* the cases chosen, complete; [] = nothing that can be done */
	faultCases: function(f) {
		var info = this.st && this.st.faults, panel = this.st && this.st.panel;
		if (!info || !info.cases || info.no) return [];
		var ok = function(id) { return info.cases[id] && !info.cases[id].why; };
		if (f.mode === 'series')
			return Object.keys(info.cases).filter(function(id) { return ok(id) && chosen(f, id); }).map(function(id) { return fillCase(info, Object.assign({ id: id }, f.set[id]), panel); });
		if (!ok(f.a)) return [];
		var a = fillCase(info, Object.assign({ id: f.a }, f.set[f.a]), panel);
		if (f.mode !== 'pair') return [ a ];
		var b = ok(f.b) ? fillSecond(info, a, Object.assign({ id: f.b }, f.set[f.b]), panel) : null;
		return b && !b.why ? [ a, b.c ] : [];
	},

	/* why a case is not possible here, '' = it is */
	faultWhy: function(info, id) {
		var c = info.cases[id] || { why: 'bad_case' };
		return !c.why ? '' : c.why === 'pkg' ? _('needs the package %s').format(c.pkg) : tv.errText(c.why);
	},

	/* how much and where; first: the other case of a pair */
	faultMore: function(info, f, id, x, first) {
		var self = this, c = info.cases[id], out = [];
		var set = function(k, v) { (f.set[id] = f.set[id] || {})[k] = v; self.draw(); };
		if (c.p) out.push(E('select', { 'class': 'cbi-input-select', 'aria-label': _('How much'), 'change': function(ev) { set('p', ev.target.value); } },
			c.p.map(function(p) { return E('option', { 'value': p, 'selected': p === x.p ? '' : null }, tv.faultParam(id, p)); })));
		if (c.at) out.push(E('select', { 'class': 'cbi-input-select', 'aria-label': _('Where'), 'change': function(ev) { set(c.at === 'dec' ? 'mac' : 'port', ev.target.value); } },
			targetsOf(info, id).map(function(t) { return E('option', { 'value': t[0], 'selected': t[0] === (x.mac || x.port) ? '' : null,
				'disabled': first && c.at !== 'dec' && conflictOf(info, first, Object.assign({}, x, { port: t[0] })) ? '' : null }, t[1]); })));
		return out.length ? E('div', { 'class': out.length > 1 ? 'two' : '' }, out) : '';
	},

	/* what one wants to check, then only the cases for that */
	goalInputs: function(info, f) {
		var self = this, can = function(id) { return !self.faultWhy(info, id); };
		var goal = function() { return tv.GOALS.filter(function(g) { return g.id === f.goal; })[0]; };
		if (!goal() || !goal().cases.some(can)) f.goal = (tv.GOALS.filter(function(g) { return g.cases.some(can); })[0] || {}).id || null;
		var g = goal();
		if (g && (g.cases.indexOf(f.a) < 0 || !can(f.a))) f.a = g.cases.filter(can)[0];
		if (!g) f.a = null;
		return E('div', { 'class': 'ispt-form' }, [
			E('b', {}, _('What do you want to check?')),
			E('div', { 'class': 'ispt-goals' }, tv.GOALS.map(function(x) {
				var on = x.cases.some(can);
				return E('label', {}, [ E('input', { 'type': 'radio', 'name': 'ispt-goal', 'checked': x.id === f.goal ? '' : null, 'disabled': on ? null : '', 'change': function() { f.goal = x.id; self.draw(); } }),
					E('span', {}, [ x.name, on ? '' : E('div', { 'class': 'ispt-sub' }, self.faultWhy(info, x.cases[0])) ]) ]);
			}))
		].concat(!g ? [] : [
			g.cases.length > 1 ? E('select', { 'class': 'cbi-input-select', 'aria-label': _('How'), 'change': function(ev) { f.a = ev.target.value; self.draw(); } }, g.cases.map(function(id) {
				var w = self.faultWhy(info, id);
				return E('option', { 'value': id, 'disabled': w ? '' : null, 'selected': f.a === id ? '' : null }, tv.faultCase(id)[0] + (w ? ' – ' + w : ''));
			})) : '',
			E('div', { 'class': 'ispt-sub' }, tv.faultCase(f.a)[1]),
			this.faultMore(info, f, f.a, fillCase(info, Object.assign({ id: f.a }, f.set[f.a]), this.st.panel)),
			ahead(this.faultCases(f))
		]));
	},

	faultInputs: function(info, f) {
		var self = this, panel = this.st.panel;
		var redraw = function() { self.draw(); };
		var why = function(id) { return self.faultWhy(info, id); };
		var full = function(id) { return fillCase(info, Object.assign({ id: id }, f.set[id]), panel); };
		var second = function(id) { return fillSecond(info, full(f.a), Object.assign({ id: id }, f.set[id]), panel); };
		/* the first one possible, when nothing was chosen or it is not possible any more */
		var first = function(not) {
			return Object.keys(info.cases).filter(function(id) { return !info.cases[id].why && (!not || !second(id).why); })[0];
		};
		if (!info.cases[f.a] || info.cases[f.a].why) f.a = first();
		if (f.mode === 'pair' && f.a && (!info.cases[f.b] || info.cases[f.b].why || second(f.b).why)) f.b = first(f.a);

		var more = function(id, beside) { return self.faultMore(info, f, id, beside ? second(id).c : full(id), beside ? full(beside) : null); };
		var chooser = function(key, other) {
			return [ E('select', { 'class': 'cbi-input-select', 'aria-label': _('Which fault'), 'change': function(ev) { f[key] = ev.target.value; redraw(); } }, tv.FAULTS.map(function(g) {
				return E('optgroup', { 'label': g[0] }, g[1].map(function(id) {
					var w = why(id), c = !w && other ? second(id).why : null;
					return E('option', { 'value': id, 'disabled': w || c ? '' : null, 'selected': f[key] === id ? '' : null },
						tv.faultCase(id)[0] + (w ? ' – ' + w : c ? ' – ' + tv.conflictText(c) : ''));
				}));
			})), f[key] ? E('div', { 'class': 'ispt-sub' }, tv.faultCase(f[key])[1]) : '', f[key] ? more(f[key], other) : '' ];
		};
		var modes = [ [ 'one', _('One') ], [ 'pair', _('Two at once') ], [ 'series', _('One after the other') ] ];
		return E('div', { 'class': 'ispt-form' }, [
			E('div', { 'class': 'ispt-modes' }, modes.map(function(m) {
				return E('label', {}, [ E('input', { 'type': 'radio', 'name': 'ispt-mode', 'checked': f.mode === m[0] ? '' : null, 'change': function() { f.mode = m[0]; redraw(); } }), m[1] ]);
			}))
		].concat(f.mode !== 'series' ? chooser('a').concat(f.mode === 'pair' && f.a ? chooser('b', f.a) : []) : tv.FAULTS.map(function(g) {
			return E('div', { 'class': 'ispt-t' }, [ E('div', {}, E('b', {}, g[0])) ].concat(g[1].map(function(id) {
				var w = why(id), on = !w && chosen(f, id);
				return E('div', {}, [
					E('label', { 'class': 'hd' }, [ E('input', { 'type': 'checkbox', 'checked': on ? '' : null, 'disabled': w ? '' : null, 'change': function(ev) { f.off[id] = !ev.target.checked; redraw(); } }),
						E('span', {}, tv.faultCase(id)[0]) ]),
					w ? E('div', { 'class': 'ispt-sub' }, w) : on ? more(id) : ''
				]);
			})));
		})));
	},

	/* what will happen is shown first */
	confirmFault: function(f) {
		var self = this, st = this.st, cases = this.faultCases(f), info = st.faults, panel = st.panel;
		if (!cases.length) return;
		var wan = cases.some(function(c) { return c.id === 'h2'; });
		var mine = cases.some(function(c) { return (c.id === 'h1' || c.id === 'h3') && (!panel || panel.indexOf(c.port) >= 0); });
		var boxes = [], go = E('button', { 'class': 'btn cbi-button-negative', 'click': function() {
			ui.hideModal();
			/* (the progress and the result are there) */
			if (f === self.faultAll) { self.faultFold.open = true; self.faultFold.scrollIntoView({ block: 'start' }); }
			self.start('fault', { mode: f.mode, cases: cases, own_src: self.own.checked, confirm: true, wan_ok: wan, panel_ok: mine });
		} }, _('Simulate'));
		var must = function(text) {
			var b = E('input', { 'type': 'checkbox', 'change': function() { go.disabled = boxes.some(function(x) { return !x.checked; }); } });
			boxes.push(b);
			return E('label', { 'style': 'display:block;margin:.6em 0' }, [ b, ' ', text ]);
		};
		var asks = [ wan ? must(_('The Internet goes too, for the whole home, and may need a minute to come back.')) : '',
			mine ? must(panel ? _('This page comes through one of these ports: it will be unreachable for a moment. The simulation ends by itself.')
				: _('It is not known through which port this page comes: it may be unreachable for a moment. The simulation ends by itself.')) : '' ];
		go.disabled = boxes.length > 0;
		ui.showModal(_('Simulate a fault?'), [
			E('p', {}, _('This happens on the channel somebody watches now.')),
			E('ul', { 'style': 'margin-left:1.2em' }, cases.map(function(c) {
				var at = targetsOf(info, c.id).filter(function(t) { return t[0] === (c.mac || c.port); })[0];
				return E('li', {}, [ tv.faultCase(c.id)[0], [ tv.faultParam(c.id, c.p), at && at[1] ].filter(function(x) { return x; }).map(function(x) { return ' · ' + x; }).join('') + (f.mode === 'series' ? ' · ' + tv.secs(tv.faultSecs(c)) : '') ]);
			})),
			f.mode === 'series' ? lines([ [ _('On the TV'), _('The picture may stop or break up several times.') ],
				[ _('Takes'), _('about %s and the breaks between them').format(tv.secs(cases.reduce(function(n, c) { return n + tv.faultSecs(c); }, 0))) ], [ _('Internet'), tv.faultNet(cases) ] ]) : ahead(cases),
			E('p', {}, _('Everything is put back at the end, also when you press Stop or the monitor ends. Nothing is saved in the settings, so restarting the router puts it back too.')),
		].concat(asks, [ E('div', { 'class': 'right' }, [ E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')), ' ', go ]) ]));
	},

	answer: function(ts, step, a) {
		var self = this;
		this.answered[ts + ':' + step] = a;
		this.draw();
		return callAnswer(ts, step, a).then(function(r) {
			if (r && r.result) return;
			delete self.answered[ts + ':' + step];
			ui.addNotification(null, E('p', {}, _('The answer was not saved: %s').format(tv.errText(r && r.error))), 'warning');
			self.draw();
		}).catch(function(e) { ui.addNotification(null, E('p', {}, e.message), 'error'); });
	},

	faultResults: function(r) {
		var self = this;
		if (!r) return '';
		var ans = { yes: _('Yes'), no: _('No'), away: _('I did not look') };
		return [ E('h4', {}, _('Result, %s').format(this.fmt(r.ts))),
			r.why ? E('p', { 'class': 'ispt-warn-text' }, _('Ended early: %s.').format(tv.errText(r.why))) : '',
			E('div', { 'class': 'ispt-t' }, (r.items || []).map(function(it, i) {
				var seen = self.answered[r.ts + ':' + i] || it.seen, any = it.cases.some(function(c) { return c.ok; });
				/* the question first: only the one who watches can answer it */
				return E('div', {}, [ !any ? '' : seen ? E('div', {}, _('Did the picture freeze? %s.').format(ans[seen])) : E('div', { 'class': 'ispt-actions', 'style': 'margin:0 0 .4em' }, [
					E('b', {}, _('Did the picture freeze?')) ].concat([ 'yes', 'no', 'away' ].map(function(a) {
						return E('button', { 'class': 'cbi-button', 'click': function() { self.answer(r.ts, i, a); } }, ans[a]);
					}))) ].concat(it.cases.map(function(c) {
					var v = tv.faultVerdict(c), what = [ tv.faultParam(c.id, c.p), c.port ].filter(function(x) { return x; }).join(', ');
					var name = tv.faultCase(c.id)[0] + (what ? ' (' + what + ')' : '');
					if (!c.ok) return lines([ [ _('Simulated'), [ name, ' ', chip(v[0], v[1]), E('div', {}, v[2]) ] ] ]);
					return lines([ [ _('Simulated'), name ],
						[ _('Channel'), c.stop == null ? tv.faultWent(c) : c.dur != null ? _('The channel stopped at %s for %s.').format(self.fmt(c.stop), tv.secs(c.dur)) : _('The channel stopped at %s.').format(self.fmt(c.stop)) ],
						[ _('Tester'), [ chip(v[0], v[1]), ' ', v[2],
							c.like ? ' ' + _('Like the last real freeze (%s) in %d of %d points – a hint, no proof.').format(self.fmt(c.like.ts), c.like.same, c.like.n) : '' ] ] ]);
				})));
			})) ];
	},

	/* the channels to choose from: filled again only when they changed (the page
	 * was opened before the first one was known). The test channel is proposed:
	 * the one that worked last, else the first one nobody watches; a choice made
	 * by hand stays */
	channels: function() {
		var st = this.st || {}, ch = st.channels || {}, busy = (st.state && st.state.busy) || [];
		var gs = Object.keys(ch).sort(function(a, b) { return ch[a].localeCompare(ch[b]); });
		var known = JSON.stringify(ch), was = [ this.chan.value, this.chan2.value ];
		if (known !== this.chKey) {
			this.chKey = known;
			var opts = function() { return [ E('option', { 'value': '' }, gs.length ? _('– choose –') : _('no channel known yet')) ].concat(gs.map(function(g) { return E('option', { 'value': g }, ch[g]); })); };
			dom.content(this.chan, opts());
			dom.content(this.chan2, opts());
			if (ch[was[0]]) this.chan.value = was[0];
			if (ch[was[1]]) this.chan2.value = was[1];
		}
		if (this.picked && this.chan.value) return;
		var good = ((st.results || []).slice().reverse().map(function(r) { return r.active; }).filter(function(a) {
			return a && a.ch && (a.res || []).some(function(x) { return x.res === 'ok'; }); })[0] || {}).ch;
		var free = gs.filter(function(g) { return busy.indexOf(g) < 0; });
		this.chan.value = free.filter(function(g) { return ch[g] === good; })[0] || free[0] || '';
	},

	compare: function() {
		var self = this, list = (this.st && this.st.results) || [], key = list.map(function(r) { return r.ts; }).join();
		if (list.length < 2) { this.cmpSec.style.display = 'none'; return; }
		this.cmpSec.style.display = '';
		if (key !== this.cmpKey) {
			this.cmpKey = key;
			[ [ this.cmpA, list.length - 2 ], [ this.cmpB, list.length - 1 ] ].forEach(function(p) {
				dom.content(p[0], list.map(function(r, i) {
					return E('option', { 'value': i, 'selected': i === p[1] ? '' : null }, self.fmt(r.ts) + ' · OpenWrt ' + ((r.ver && r.ver.o) || '?'));
				}));
			});
		}
		var a = list[+this.cmpA.value], b = list[+this.cmpB.value];
		dom.content(this.cmpOut, [
			E('p', { 'class': 'ispt-sub' }, _('Left: %s. Right: %s.').format(tv.versions(a && a.ver), tv.versions(b && b.ver))),
			E('table', { 'class': 'ispt-obs' }, compareRows(a, b).map(function(r) {
				return E('tr', {}, [ E('td', {}, r[0]), E('td', { 'style': 'width:27%' }, r[1]), E('td', { 'style': 'width:27%' + (r[1] !== r[2] && r[1] !== '–' && r[2] !== '–' ? ';font-weight:600' : '') }, r[2]) ]);
			}))
		]);
	},

	report: function() {
		var st = this.st, list = st.results || [], r = Object.assign({}, list[list.length - 1] || {}), self = this;
		/* (only what was measured with the versions named in it) */
		r.active = tv.lastActive(list, r.ver);
		r.obs = tv.lastPart(list, 'obs', r.ver);
		if (st.state && st.state.obs) r.obs = st.state.obs;
		var html = ispReport(r, st.now, function(ts) { return self.fmt(ts); });
		var win = window.open('', '_blank');
		if (!win) { ui.addNotification(null, E('p', {}, _('The browser blocked the new window.')), 'warning'); return; }
		win.document.open();
		win.document.write(html);
		win.document.close();
	},

	render: function(st) {
		var self = this;
		this.st = st || {};
		var btn = function(text, cls, fn) { return E('button', { 'class': 'cbi-button ' + cls, 'click': fn }, text); };
		var out = function() { return E('div'); };
		[ 'top', 'tvOut', 'main', 'fullOut', 'actOut', 'helpOut', 'obsOut', 'cmpOut', 'faultRun', 'faultOut' ].forEach(function(k) { self[k] = out(); });
		/* (by what one wants to check: long and strong enough to be seen) */
		this.fault = { mode: 'one', goal: null, a: null, set: { s1: { p: 5 }, s2: { p: 5 }, s3: { p: 10 }, s6: { p: 'o10' } }, off: {}, form: out() };
		this.faultAll = { mode: 'one', a: null, b: null, set: {}, off: {}, form: out() };
		this.answered = {};

		this.tvBtn = btn(_('Check the TV'), 'cbi-button-action important', function() { self.checkTv(); });
		this.tvStop = btn(_('Stop'), 'cbi-button-negative', function() { self.stop('run'); });
		this.obsHours = E('select', { 'class': 'cbi-input-select' }, [ [ 1, _('1 hour') ], [ 24, _('24 hours') ], [ 0, _('until switched off') ] ].map(function(h) {
			return E('option', { 'value': h[0], 'selected': h[0] === 24 ? '' : null }, h[1]);
		}));
		this.obsBtn = btn(_('Start'), 'cbi-button-action', function() { self.start('obs', { hours: +self.obsHours.value }); });
		this.obsStop = btn(_('Stop'), 'cbi-button-negative', function() { self.stop('obs'); });
		this.quickBtn = btn(_('Quick check only'), 'cbi-button', function() { self.start('quick'); });

		this.chan = E('select', { 'class': 'cbi-input-select', 'change': function() { self.picked = !!self.chan.value; } });
		this.chan2 = E('select', { 'class': 'cbi-input-select' });
		this.own = E('input', { 'type': 'checkbox' });
		this.boxes = {};
		this.fullBtn = btn(_('Start'), 'cbi-button-action', function() { self.confirm(FULL); });
		this.fullStop = btn(_('Stop'), 'cbi-button-negative', function() { self.stop('run'); });
		this.selBtn = btn(_('Selected tests'), 'cbi-button-action', function() {
			var t = ACTIVE.map(function(a) { return a[0]; }).filter(function(id) { return self.boxes[id].checked; });
			if (t.length) self.confirm(t);
		});
		this.runStop = btn(_('Stop'), 'cbi-button-negative', function() { self.stop('run'); });
		[ this.fault, this.faultAll ].forEach(function(f) { f.btn = btn(_('Start'), 'cbi-button-action', function() { self.confirmFault(f); }); });
		this.faultStop = btn(_('Stop'), 'cbi-button-negative', function() { self.stop('run'); });
		this.cmpA = E('select', { 'class': 'cbi-input-select', 'change': function() { self.compare(); } });
		this.cmpB = E('select', { 'class': 'cbi-input-select', 'change': function() { self.compare(); } });
		this.cmpSec = E('div', {}, [
			E('h4', {}, _('Before and after')),
			E('div', { 'class': 'ispt-sub' }, _('The last 5 results are kept, also over an update of OpenWrt. Put two side by side to see whether an update or a setting changed anything.')),
			E('div', { 'class': 'ispt-actions' }, [ this.cmpA, this.cmpB ]),
			this.cmpOut
		]);

		this.rows = {};
		[ 'isp', 'router', 'home' ].forEach(function(k) { self.rows[k] = fold('', []); });
		var sub = function(text) { return E('div', { 'class': 'ispt-sub' }, text); };
		this.body = E('div', {}, [
			E('div', { 'class': 'ispt-actions' }, [ this.tvBtn, this.tvStop ]),
			this.tvOut,
			this.main,
			this.rows.isp, this.rows.router, this.rows.home,
			fold(_('How the ISP reacts (6 min)'), [
				sub(_('Asks the ISP for a channel nobody at home watches and measures whether it comes and goes as it should. The TV should go on. At most once in 30 minutes.')),
				E('div', { 'class': 'ispt-actions' }, [ E('label', {}, [ _('Test channel'), this.chan ]), this.fullBtn, this.fullStop ]),
				this.fullOut
			]),
			this.faultFold = fold(_('Simulate a fault'), [
				sub(_('See what a fault looks like on your TV and whether the tester recognizes it. Switch a channel on first: its picture may really freeze. It does not count in the statistics or the report.')),
				this.fault.form,
				E('div', { 'class': 'ispt-actions' }, [ this.fault.btn, this.faultStop ]),
				this.faultRun, this.faultOut,
				E('p', { 'class': 'ispt-sub' }, _('What cannot be simulated: a neighbour leaving the channel, a fault in the ISP\'s network, a damaged cable, a decoder that hangs.'))
			]),
			fold(_('Where are the packets lost?'), [ proof.create().node ]),
			fold(_('Advanced'), [
				E('h4', {}, _('Observation')),
				sub(_('Sends nothing, does not disturb the TV. Follows every question of the ISP about one channel: who caused it, whether a decoder answered in time, whether the channel stopped all the same. The only proof for cuts caused from outside – let it run for a day.')),
				E('div', { 'class': 'ispt-actions' }, [ E('label', {}, [ _('Duration'), this.obsHours ]), this.obsBtn, this.obsStop, this.quickBtn ]),
				this.obsOut,
				E('p', { 'class': 'ispt-sub' }, _('To try it with real decoders: choose the same channel on two decoders and change it on one of them. The other one should go on; the table shows what the ISP did.')),
				E('h4', {}, _('Active tests')),
				sub(_('With the test channel chosen above. These tests show how the ISP reacts to your messages. A neighbour leaving a channel cannot be simulated from your line: only the observation catches that.')),
				E('div', { 'class': 'ispt-t' }, ACTIVE.map(function(a) {
					self.boxes[a[0]] = E('input', { 'type': 'checkbox', 'checked': [ 'a1', 'a2', 'a3' ].indexOf(a[0]) >= 0 ? '' : null });
					return E('div', {}, [
						E('label', { 'class': 'hd' }, [ self.boxes[a[0]], E('b', {}, a[0].toUpperCase() + ' · ' + tv.title(a[0])) ]),
						E('div', { 'class': 'ispt-sub' }, tv.descr(a[0]) + ' ' + _('About %s.').format(tv.secs(a[1])) + ' ' +
							(a[0] === 'a10' ? _('May interrupt the TV if the ISP limits the channels per line.') : _('Should not interrupt the TV.')))
					]);
				})),
				E('div', { 'class': 'ispt-actions' }, [ E('label', {}, [ _('Second one (A10)'), this.chan2 ]), this.selBtn, this.runStop ]),
				E('div', { 'class': 'ispt-actions' }, E('label', {}, [ this.own, _('Use the address of a decoder of mine (only when the ISP does not react without one)') ])),
				E('p', { 'class': 'ispt-sub' }, _('The full set is A1–A7, A9 and A11, 63 leaves, at most once in 30 min. Closing this page stops nothing.')),
				this.actOut, this.helpOut,
				E('h4', {}, _('All faults')),
				sub(_('Every single one, two at once or one after the other. Progress and the result are shown above, under “Simulate a fault”.')),
				this.faultAll.form,
				E('div', { 'class': 'ispt-actions' }, this.faultAll.btn),
				this.cmpSec
			])
		]);
		this.channels();
		this.own_parts = { net: nettest.create(), self: selftest.create() };
		Object.keys(this.own_parts).forEach(function(k) { self.own_parts[k].soon = function() { self.nextPart(k, 1000); }; });
		this.parts = { net: this.own_parts.net.node, tv: E('div', {}, [ this.top, this.body ]), self: this.own_parts.self.node };
		this.tabs = {};
		[ [ 'net', _('Internet') ], [ 'tv', _('TV') ], [ 'self', _('Tester') ] ].forEach(function(p) {
			self.tabs[p[0]] = E('button', { 'type': 'button', 'role': 'tab', 'click': function() { self.part(p[0]); } }, p[1]);
		});
		this.root = E('div', {}, [ E('style', {}, outage.CSS + '\n' + CSS + '\n' + nettest.CSS + '\n' + selftest.CSS), E('h2', {}, _('Tests')), E('div', { 'class': 'ispt-part', 'role': 'tablist' }, [ this.tabs.net, this.tabs.tv, this.tabs.self ]), this.parts.net, this.parts.tv, this.parts.self ]);
		this.draw();
		var was = null;
		try { was = window.sessionStorage.getItem('ispt-tests'); } catch (e) {}
		this.part(this.run() ? 'tv' : this.parts[was] ? was : 'net');
		return this.root;
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
