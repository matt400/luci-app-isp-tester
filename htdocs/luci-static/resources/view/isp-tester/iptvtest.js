'use strict';
'require view';
'require rpc';
'require ui';
'require dom';
'require isp_tester.tz as tz';
'require isp_tester.tvtext as tv';

/*
 * IPTV test: finds out which of the possible causes of TV freezes is there.
 * Three parts - the observation and the quick check only listen, the active
 * tests ask the ISP for a channel nobody here watches. All of it runs in the
 * collector (lib/tvtest.uc); this page starts, stops and shows it.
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
	params: [ 'what', 'hours', 'tests', 'group', 'group2', 'own_src', 'flood_ok', 'confirm' ],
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
	'.ispt-off{opacity:.5;pointer-events:none}',
	'@media(max-width:600px){.ispt-obs{font-size:.85em}.ispt-obs th,.ispt-obs td{padding:.3em .25em}}'
].join('\n');

/* the active tests: about how many seconds each takes (measured; an ISP that
 * cuts late adds up to 10 s per leave in A1, A2 and A7) */
var ACTIVE = [ [ 'a1', 20 ], [ 'a2', 20 ], [ 'a3', 20 ], [ 'a4', 30 ], [ 'a5', 10 ], [ 'a6', 95 ], [ 'a7', 15 ], [ 'a9', 45 ], [ 'a11', 95 ], [ 'a8', 370 ], [ 'a10', 20 ] ];
var FULL = [ 'a1', 'a2', 'a3', 'a4', 'a5', 'a6', 'a7', 'a9', 'a11' ];
var QUICK = [ 'querier', 'general', 'uplink', 'suppress', 'ports', 'links', 'quality', 'load' ];

function chip(cls, text) { return E('span', { 'class': 'ispt-chip ' + cls }, text); }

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

function causeList(c) {
	return E('div', { 'class': 'ispt-t' }, c.list.map(function(x) {
		var ev = (x.ev || []).map(tv.evText).filter(function(t) { return t; });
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

	/* asked again: soon while something runs */
	next: function(ms) {
		var self = this;
		window.clearTimeout(this.timer);
		this.timer = window.setTimeout(function() {
			if (!document.body.contains(self.root)) return;
			callStatus().then(function(r) { self.st = r; self.channels(); self.draw(); self.next(); }).catch(function() { self.next(5000); });
		}, ms || (this.run() ? 1500 : 6000));
	},

	run: function() { return this.st && this.st.state && this.st.state.run; },

	start: function(what, arg) {
		var self = this;
		arg = arg || {};
		return callStart(what, arg.hours || 0, arg.tests || [], arg.group || '', arg.group2 || '', !!arg.own_src, !!arg.flood_ok, !!arg.confirm).then(function(r) {
			if (!r || !r.result) ui.addNotification(null, E('p', {}, _('The test did not start: %s').format(tv.errText(r && r.error))), 'warning');
			self.next(1200);
		}).catch(function(e) { ui.addNotification(null, E('p', {}, _('The test did not start: %s').format(e.message)), 'error'); });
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

		dom.content(this.top, [
			st.failed ? E('div', { 'class': 'alert-message warning' }, _('The status could not be read: %s').format(st.failed)) : '',
			ap ? E('div', { 'class': 'alert-message notice' }, _('This router is set up as an access point. The ISP\'s questions and the answers pass the main router: run the tests there.')) : '',
			!ap && !st.failed && !st.running ? E('div', { 'class': 'alert-message warning' }, _('Monitoring is off. The tests need it (Overview → switch on).')) : '',
			s.err ? E('div', { 'class': 'alert-message warning' }, _('The last test: %s (%s).').format(tv.errText(s.err.code, s.err), this.fmt(s.err.ts))) : '',
			s.blind ? E('div', { 'class': 'alert-message notice' }, _('No message of a decoder has been seen on the port towards the ISP lately. If a decoder is on, the switch chip passes them by itself, and answers will read “not known”.')) : ''
		]);
		this.body.classList.toggle('ispt-off', ap);

		dom.content(this.concl, !s.causes ? E('p', { 'class': 'ispt-sub' }, _('Nothing has been tested yet. Suggested order: quick check, observation for a day, tests A1–A3, then the full set.')) : [
			causeList(s.causes),
			E('ul', { 'class': 'ispt-sub', 'style': 'margin-left:1.2em' }, tv.helperText(s.causes.helper).map(function(t) { return E('li', {}, t); })),
			E('p', { 'class': 'ispt-sub' }, _('One case never confirms a cause; it takes three. Good results of A3 and A11 do not rule out cuts after a question from outside – only the observation can tell.')),
			last || obs ? E('div', { 'class': 'ispt-actions' }, E('button', { 'class': 'cbi-button', 'click': function() { self.report(); } }, _('Report for the ISP'))) : ''
		]);

		/* observation */
		this.obsBtn.disabled = !idle || !!(obs && obs.on);
		this.obsHours.disabled = this.obsBtn.disabled;
		this.obsStop.style.display = obs && obs.on ? '' : 'none';
		dom.content(this.obsOut, !obs ? '' : [
			E('p', { 'class': 'ispt-sub' }, obs.on
				? _('Observing since %s, until %s; a channel was watched for %s.').format(this.fmt(obs.from), obs.until ? this.fmt(obs.until) : _('switched off'), tv.secs(obs.watch_s)) + (obs.open ? ' ' + _('%d question(s) being followed.').format(obs.open) : '')
				: _('Observed %s – %s; a channel was watched for %s.').format(this.fmt(obs.from), this.fmt(obs.end), tv.secs(obs.watch_s))),
			obsTable(obs)
		]);

		/* a run */
		var part = function(what) { for (var i = list.length - 1; i >= 0; i--) if (list[i][what]) return list[i][what]; return null; };
		var prog = function(r) {
			var cur = r.what === 'quick' ? (r.wait === 'query' ? _('waiting for the ISP\'s general query') : _('waiting for the answers'))
				: r.cur ? _('%s, attempt %d of %d').format(r.cur.t.toUpperCase() + ' · ' + tv.title(r.cur.t), r.cur.i, r.cur.n) : _('starting');
			return [ E('div', { 'class': 'ispt-bar' }, E('div', { 'style': 'width:' + Math.max(2, Math.min(100, r.pct || 0)) + '%' })),
				E('p', { 'class': 'ispt-sub' }, r.stopping ? _('Stopping, the test channel is being left…') : cur + (r.left != null ? ' · ' + _('about %s left').format(tv.secs(r.left)) : '')) ];
		};
		var q = part('quick'), a = part('active');
		this.quickBtn.disabled = this.fullBtn.disabled = this.selBtn.disabled = !idle || !!run;
		this.quickStop.style.display = run && run.what === 'quick' ? '' : 'none';
		this.runStop.style.display = run && run.what === 'active' ? '' : 'none';
		dom.content(this.quickOut, run && run.what === 'quick' ? prog(run) : q ? [ E('p', { 'class': 'ispt-sub' }, _('Last run: %s, %s.').format(this.fmt(q.ts), tv.secs(q.secs))), results(q.res) ] : '');
		var bad = st.setup || (!st.tool ? 'no_tool' : !st.nft ? 'no_nft' : null);
		if (bad && !ap) this.fullBtn.disabled = this.selBtn.disabled = true;
		dom.content(this.actOut, run && run.what === 'active' ? prog(run) : [
			bad && !ap ? E('p', { 'class': 'ispt-warn-text' }, _('Not possible now: %s.').format(tv.errText(bad))) : '',
			a ? [ E('p', { 'class': 'ispt-sub' }, _('Last run: %s, %s, channel %s, %d leaves sent.').format(this.fmt(a.ts), tv.secs(a.secs), a.ch || '–', a.leaves || 0) +
				(a.end ? ' ' + _('Ended early: %s.').format(tv.errText(a.end)) : '')), results(a.res) ] : ''
		].reduce(function(l, x) { return l.concat(x); }, []));

		this.compare();
	},

	/* the channels to choose from: filled again only when they changed (the page
	 * was opened before the first one was known), the choice stays */
	channels: function() {
		var known = JSON.stringify((this.st && this.st.channels) || {}), was = [ this.chan.value, this.chan2.value ];
		if (known === this.chKey) return;
		this.chKey = known;
		var ch = (this.st && this.st.channels) || {}, gs = Object.keys(ch).sort(function(a, b) { return ch[a].localeCompare(ch[b]); });
		var opts = function() { return [ E('option', { 'value': '' }, gs.length ? _('– choose –') : _('no channel known yet')) ].concat(gs.map(function(g) { return E('option', { 'value': g }, ch[g]); })); };
		dom.content(this.chan, opts());
		dom.content(this.chan2, opts());
		if (ch[was[0]]) this.chan.value = was[0];
		if (ch[was[1]]) this.chan2.value = was[1];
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
		this.top = out(); this.concl = out(); this.obsOut = out(); this.quickOut = out(); this.actOut = out(); this.cmpOut = out();

		this.obsHours = E('select', { 'class': 'cbi-input-select' }, [ [ 1, _('1 hour') ], [ 24, _('24 hours') ], [ 0, _('until switched off') ] ].map(function(h) {
			return E('option', { 'value': h[0], 'selected': h[0] === 24 ? '' : null }, h[1]);
		}));
		this.obsBtn = btn(_('Start'), 'cbi-button-action', function() { self.start('obs', { hours: +self.obsHours.value }); });
		this.obsStop = btn(_('Stop'), 'cbi-button-negative', function() { self.stop('obs'); });
		this.quickBtn = btn(_('Start'), 'cbi-button-action', function() { self.start('quick'); });
		this.quickStop = btn(_('Stop'), 'cbi-button-negative', function() { self.stop('run'); });

		this.chan = E('select', { 'class': 'cbi-input-select' });
		this.chan2 = E('select', { 'class': 'cbi-input-select' });
		this.own = E('input', { 'type': 'checkbox' });
		this.boxes = {};
		this.fullBtn = btn(_('Full set'), 'cbi-button-action', function() { self.confirm(FULL); });
		this.selBtn = btn(_('Selected tests'), 'cbi-button-action', function() {
			var t = ACTIVE.map(function(a) { return a[0]; }).filter(function(id) { return self.boxes[id].checked; });
			if (t.length) self.confirm(t);
		});
		this.runStop = btn(_('Stop'), 'cbi-button-negative', function() { self.stop('run'); });
		this.cmpA = E('select', { 'class': 'cbi-input-select', 'change': function() { self.compare(); } });
		this.cmpB = E('select', { 'class': 'cbi-input-select', 'change': function() { self.compare(); } });
		this.cmpSec = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('Before and after')),
			E('div', { 'class': 'cbi-section-descr' }, _('The last 5 results are kept, also over an update of OpenWrt. Put two side by side to see whether an update or a setting changed anything.')),
			E('div', { 'class': 'ispt-actions' }, [ this.cmpA, this.cmpB ]),
			this.cmpOut
		]);

		var sec = function(title, text, kids) {
			return E('div', { 'class': 'cbi-section' }, [ E('h3', {}, title), E('div', { 'class': 'cbi-section-descr' }, text) ].concat(kids));
		};
		this.body = E('div', {}, [
			E('div', { 'class': 'cbi-section' }, [ E('h3', {}, _('Conclusion')), this.concl ]),
			sec(_('Observation'), _('Sends nothing, does not disturb the TV. Follows every question of the ISP about one channel: who caused it, whether a decoder answered in time, whether the channel stopped all the same. The only proof for cuts caused from outside – let it run for a day.'), [
				E('div', { 'class': 'ispt-actions' }, [ E('label', {}, [ _('Duration'), this.obsHours ]), this.obsBtn, this.obsStop ]),
				this.obsOut,
				E('p', { 'class': 'ispt-sub' }, _('To try it with real decoders: choose the same channel on two decoders and change it on one of them. The other one should go on; the table shows what the ISP did.'))
			]),
			sec(_('Quick check'), _('Sends nothing, does not disturb the TV. Takes about 70 s (one general query of the ISP and the time for the answers), at most 150 s. Switch on a channel on at least one decoder, better the same one on two.'), [
				E('div', { 'class': 'ispt-actions' }, [ this.quickBtn, this.quickStop ]),
				this.quickOut
			]),
			sec(_('Active tests'), _('Asks the ISP for a test channel nobody at home watches, leaves it again and measures what the ISP does. A leave by a neighbour cannot be brought about from your line: these tests show how the ISP reacts to your messages, the real case from outside is caught only by the observation.'), [
				E('div', { 'class': 'ispt-actions' }, [ E('label', {}, [ _('Test channel'), this.chan ]), E('label', {}, [ _('Second one (A10)'), this.chan2 ]) ]),
				E('div', { 'class': 'ispt-t' }, ACTIVE.map(function(a) {
					self.boxes[a[0]] = E('input', { 'type': 'checkbox', 'checked': [ 'a1', 'a2', 'a3' ].indexOf(a[0]) >= 0 ? '' : null });
					return E('div', {}, [
						E('label', { 'class': 'hd' }, [ self.boxes[a[0]], E('b', {}, a[0].toUpperCase() + ' · ' + tv.title(a[0])) ]),
						E('div', { 'class': 'ispt-sub' }, tv.descr(a[0]) + ' ' + _('About %s.').format(tv.secs(a[1])) + ' ' +
							(a[0] === 'a10' ? _('May interrupt the TV if the ISP limits the channels per line.') : _('Should not interrupt the TV.')))
					]);
				})),
				E('div', { 'class': 'ispt-actions' }, E('label', {}, [ this.own, _('Use the address of a decoder of mine (only when the ISP does not send the channel without one)') ])),
				E('div', { 'class': 'ispt-actions' }, [ this.selBtn, this.fullBtn, this.runStop ]),
				E('p', { 'class': 'ispt-sub' }, _('The full set is A1–A7, A9 and A11, 63 leaves, at most once in 30 min. Closing this page stops nothing.')),
				this.actOut
			]),
			this.cmpSec
		]);
		this.channels();
		this.root = E('div', {}, [ E('style', {}, CSS), E('h2', {}, _('IPTV test')),
			E('div', { 'class': 'cbi-map-descr' }, _('Finds out why the TV freezes: whether the ISP cuts channels, the answers from home come too late, or something at home is to blame.')),
			this.top, this.body ]);
		this.draw();
		this.next();
		return this.root;
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
