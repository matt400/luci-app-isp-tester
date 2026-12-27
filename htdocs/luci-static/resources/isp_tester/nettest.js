'use strict';
'require baseclass';
'require ui';
'require dom';
'require isp_tester.tz as tz';
'require isp_tester.outage as outage';
'require isp_tester.diagnose as diagnose';
'require isp_tester.tvtext as tv';

/*
 * The Internet's half of the Tests tab: the card (outage.js), below it the
 * tests, each with what it interrupts, its button, and what came out of it.
 * The collector takes a request with its next reading and shows the result with
 * the one after it: until then the test says that it was asked for, and when no
 * answer comes, that too.
 */

var E = outage.E;
var WAIT_S = 90;            /* s without a sign of the collector: said so */

var CSS = [
	'.ispt-tests{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,21em),1fr));gap:.8em;margin:.8em 0}',
	'.ispt-test{display:flex;flex-direction:column;gap:.45em;border:1px solid rgba(128,128,128,.3);border-radius:8px;padding:.8em .9em}',
	'.ispt-test h4{margin:0;padding:0;border:0;font-size:1.05em;font-weight:700}',
	'.ispt-test .cost{font-size:.88em;font-weight:600}.ispt-test .cost.cut{color:#b3261e}.ispt-test .cost.none{color:#1e7d3c}',
	'[data-darkmode="true"] .ispt-test .cost.cut{color:#ff8a80}[data-darkmode="true"] .ispt-test .cost.none{color:#7bd394}',
	'.ispt-test .go{display:flex;gap:.5em;flex-wrap:wrap;margin-top:auto;padding-top:.3em}',
	'.ispt-test .go .cbi-button{white-space:normal;height:auto;line-height:1.5}',
	'.ispt-test .out{border-top:1px solid rgba(128,128,128,.25);padding-top:.5em}',
	'@media(max-width:600px){.ispt-test .go .cbi-button{flex:1 1 auto;padding-top:.45em;padding-bottom:.45em}}'
].join('\n');

function chip(v) { return E('span', { 'class': 'ispt-chip ' + v[0] }, v[1]); }

function dur(s) {
	s = Math.max(0, Math.round(s || 0));
	var d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
	return d ? _('%d d %d h').format(d, h) : h ? _('%d h %d min').format(h, m) : m ? _('%d min %d s').format(m, s % 60) : _('%d s').format(s);
}

function save(name, text) {
	var a = E('a', { 'href': URL.createObjectURL(new Blob([ text ], { type: 'text/plain' })), 'download': name, 'style': 'display:none' });
	document.body.appendChild(a);
	a.click();
	window.setTimeout(function() { URL.revokeObjectURL(a.href); a.remove(); }, 1000);
}

/* why a test cannot be started now, '' = it can. o = state.outage */
function blocked(what, o, peer) {
	var r = o.repair, n = o.now, s = (n ? n.sig : o.sig) || {};
	if (!r) return _('Update the package on the router: its collector does not know this test.');
	if (r.run) return _('Another test or repair is running.');
	var silent = !!n && n.kind === 'down' && s.silent === 'all', works = s.wan_down === false && (!n || n.kind === 'partial');
	switch (what) {
	case 'loop':
		if (!r.loop_tool) return r.loop && r.loop.res === 'unsup' ? _('This port cannot do it.') : _('The isp-tester-tsmon package is missing, or this port cannot do it.');
		if (r.loop_ref === 0) return _('It says nothing on this router: the frames do not come back on a good line either.');
		if (silent) return n.stray > 0 || s.stray > 0 ? _('Not needed: single frames came in, so the port receives.') : '';
		return works ? '' : _('Only while the Internet works, or while nothing at all arrives from the ISP.');
	case 'sim':     return works ? '' : _('Only while the Internet works.');
	case 'offload': return o.offload !== 'sw' && o.offload !== 'hw' ? _('Offloading is switched off already.') : !peer ? _('It needs the second router, and that one does not report.') : '';
	case 'pc':      return silent ? '' : _('Only while nothing at all arrives from the ISP.');
	}
	return '';
}

/* what was asked for and not answered yet: 'wait', 'late', null = nothing.
 * ask = { op, ts (the router's time) } */
function waiting(ask, r, now) {
	if (!ask) return null;
	var runs = { loop: 'loop', offload: 'offload', sim: 'sim' }[ask.op];
	var last = { loop: r && r.loop, offload: r && r.ab, sim: r && r.sim_last }[ask.op];
	if (r && (r.run === runs || last && last.ts >= ask.ts || r.said && r.said.op === ask.op && r.said.err && r.said.ts >= ask.ts)) return null;
	return now - ask.ts > WAIT_S ? 'late' : 'wait';
}

function loopChip(l) {
	return l.res === 'back' ? [ 'ok', _('works') ] : l.res !== 'lost' ? [ 'unknown', _('not done') ] : l.healthy ? [ 'unknown', _('no result') ] : [ 'problem', _('did not come back') ];
}
function abChip(a) {
	var full = !a.why && (a.res || []).length === 4 && a.res.every(function(r) { return r === 'ok' || r === 'stall'; });
	return !full ? [ 'unknown', _('no result') ] : a.n >= 2 ? [ 'problem', _('the cause') ] : a.n === 1 ? [ 'likely', _('not certain') ] : [ 'ok', _('not the cause') ];
}

return baseclass.extend({
	CSS: CSS, blocked: blocked, waiting: waiting, loopChip: loopChip, abChip: abChip,

	/* one of these per page: .node to show, .refresh() -> Promise(ms until the next) */
	create: function() {
		var P = { data: null, keep: {}, ask: null, kind: 'net', skew: 0, key: null, failed: null };
		P.node = E('div', {}, E('p', { 'class': 'ispt-sub' }, _('Loading…')));
		var now = function() { return Date.now() / 1000 + P.skew; };
		var time = function(ts) { return tz.format(ts, P.data && P.data.tz, tv.LOCALE, { year: undefined, second: undefined }); };
		var draw = function() { P.key = null; show(); };
		var asked = function(op) { return function() { P.ask = { op: op, ts: Math.floor(now()) - 1 }; draw(); P.soon(); }; };

		/* one test: what it tells, what it costs, the button, what came out.
		 * useless = it can tell nothing here: only that, and nothing to start */
		var card = function(t) {
			var o = P.data.state, r = o.repair || {}, w = P.ask && P.ask.op === t.op ? waiting(P.ask, r, now()) : null, on = !!t.op && r.run === t.op;
			var err = t.op && r.said && r.said.op === t.op && r.said.err && now() - r.said.ts < 600 ? outage.actErr(r.said.err) : null;
			var why = t.op && !on ? blocked(t.op, o, P.data.peer) : '';
			var out = on ? t.runs : w === 'wait' ? E('p', { 'class': 'ispt-sub', 'role': 'status' }, _('Asked for. The router starts within a few seconds…'))
				: w === 'late' ? E('p', { 'class': 'ispt-warn-text' }, _('The router has not answered for %d s. Check on the Overview whether the monitoring is running, then try again.').format(WAIT_S))
				: err ? E('p', { 'class': 'ispt-warn-text' }, _('Not started: %s').format(err)) : t.result;
			if (t.useless && !on && w !== 'wait') return E('div', { 'class': 'ispt-test' }, [ E('h4', {}, t.name), E('div', { 'class': 'ispt-sub' }, t.useless), t.result ? E('div', { 'class': 'out' }, t.result) : '' ]);
			return E('div', { 'class': 'ispt-test' }, [
				E('h4', {}, t.name),
				E('div', { 'class': 'ispt-sub' }, t.text),
				E('div', { 'class': 'cost ' + (t.cuts ? 'cut' : 'none') }, t.cost),
				on || w === 'wait' ? '' : t.more || '',
				why && !on ? E('div', { 'class': 'ispt-sub' }, _('Not possible now: %s').format(why)) : '',
				E('div', { 'class': 'go' }, on ? (t.stop ? E('button', { 'class': 'cbi-button cbi-button-negative', 'click': function() {
					return outage.act('stop').then(function() { P.soon(); }, function(e) { ui.addNotification(null, E('p', {}, e.message), 'error'); });
				} }, _('Stop')) : '') : E('button', { 'class': 'cbi-button cbi-button-action', 'disabled': why || w === 'wait' ? '' : null, 'click': t.go }, t.label || _('Start'))),
				out ? E('div', { 'class': 'out' }, out) : ''
			]);
		};
		var result = function(ts, c, text, more) {
			return [ E('div', {}, [ chip(c), ' ', E('span', { 'class': 'ispt-sub' }, time(ts)) ]), text ? E('p', { 'style': 'margin:.35em 0 0' }, text) : '' ].concat(more || []);
		};

		var tests = function() {
			var o = P.data.state, r = o.repair || {}, n = o.now, sim = r.sim || {}, l = r.loop, last = r.sim_last, v = last ? outage.simVerdict(last) : null;
			var healthy = !n || n.kind === 'partial';
			var pick = E('select', { 'class': 'cbi-input-select', 'style': 'max-width:100%', 'aria-label': _('What to interrupt'), 'change': function(ev) { P.kind = ev.target.value; draw(); } },
				[ [ 'net', _('Internet only, TV goes on') ], [ 'port', _('Internet and TV (port switched off)') ] ].map(function(k) { return E('option', { 'value': k[0], 'selected': P.kind === k[0] ? '' : null }, k[1]); }));
			return [
				card({ name: _('Check my device'), text: _('Tries from this phone or computer to reach the Internet, by address and by name, while the router checks its own side.'),
					cost: _('Interrupts nothing'), label: _('I have no Internet'), go: function() { return outage.noInternet(P.soon); } }),
				card({ op: 'sim', name: _('Simulate an outage'), text: _('Takes the Internet away for a moment, to see whether the tester notices and names the right cause.'),
					cuts: true, cost: P.kind === 'port' ? _('Interrupts Internet and TV, 3 min at most') : _('Interrupts the Internet, 3 min at most'), more: pick, stop: true,
					go: function() { outage.simDialog(P.kind, r, o.offload === 'hw', asked('sim')); },
					runs: E('p', { 'role': 'status', 'style': 'margin:0' }, (sim.on ? sim.seen != null ? _('The tester has noticed it after %d s and is looking for the cause.').format(sim.seen) : _('The Internet is off. Waiting for the tester to notice…')
						: _('The Internet is on again. Waiting until everything works…')) + (sim.on && sim.left != null ? ' ' + _('%d s left at most.').format(sim.left) : '')),
					result: last ? result(last.ts, v, v[2]) : '' }),
				card({ op: 'loop', name: _('Test the port'), text: healthy ? _('Is the router\'s own port towards the ISP working? It sends itself a few frames. Try it once while all is well: only then does its result mean something in an outage.')
						: _('Is it the router\'s own port, or what is behind it? The router sends itself a few frames.'),
					cuts: true, cost: _('Interrupts Internet and TV for about 15 s'),
					useless: r.loop_ref === 0 ? _('It says nothing on this router: the frames do not come back on a good line either. In an outage use the test with a computer, which appears here when nothing at all arrives from the ISP. After an update of OpenWrt this test can be tried again.') : '', go: function() { outage.loopDialog(healthy, asked('loop')); },
					runs: E('p', { 'role': 'status', 'style': 'margin:0' }, _('The port is being tested. Internet and TV are interrupted for about 15 seconds.')),
					result: l ? result(l.ts, loopChip(l), r.loop_ref === 0 && l.healthy && l.res === 'lost' ? '' : outage.loopText(l, r.loop_ref), l.link === -1 ? [ E('p', { 'class': 'ispt-warn-text' }, _('After the test the link did not come back. Unplug the ISP\'s cable and plug it in again; if that does not help, restart the router.')) ] : []) : '' }),
				card({ op: 'offload', name: _('Test the offloading'), text: _('Do long connections stop because of the router\'s offloading? The second router opens one with it and without it, each twice.'),
					cost: _('Interrupts nothing, up to 10 min'), stop: true, go: function() { outage.offloadDialog(asked('offload')); },
					runs: E('p', { 'role': 'status', 'style': 'margin:0' }, _('The offloading is being tested: %d of 4 connections done.').format(r.ab_n || 0)),
					result: r.ab ? result(r.ab.ts, abChip(r.ab), outage.abText(r.ab)) : '' }),
				n && n.kind === 'down' && !n.sim ? card({ name: _('Look from outside'), text: _('Does the ISP\'s gateway answer from the Internet? You need a phone on mobile data.'),
					cost: _('Interrupts nothing'), label: _('Check from your phone over LTE'), go: function() { return outage.lteDialog(); } }) : '',
				n && n.kind === 'down' && !n.sim && !blocked('pc', o) ? card({ name: _('Test with a computer'), text: _('Plug the ISP\'s cable into a computer: does it get a connection there?'),
					cuts: true, cost: _('Interrupts everything while the cable is out'), go: function() { outage.pcDialog(); } }) : ''
			];
		};

		var show = function() {
			var d = P.data;
			if (!d) return;
			var fresh = d.running && d.state;
			/* (drawn again only when something changed: an open list would close) */
			var key = JSON.stringify([ d.state, d.list, d.running, d.role, d.peer, P.keep, P.kind, P.ask, P.ask && waiting(P.ask, d.state && d.state.repair, now()), P.failed ]);
			if (key === P.key) return;
			P.key = key;
			var fmt = { time: time, dur: dur, num: tv.num, save: save, now: now, peer: d.peer, tests: true, side: function(id) { return id ? diagnose.causeSide(id, 'P') : 'info'; } };
			dom.content(P.node, [
				P.failed ? E('div', { 'class': 'alert-message warning' }, _('The status could not be read: %s').format(P.failed)) : '',
				d.role === 'ap' ? E('div', { 'class': 'alert-message notice' }, _('This router is set up as an access point. Run the tests of the Internet on the main router.'))
				: !d.running ? E('div', { 'class': 'alert-message warning' }, _('Monitoring is off. The tests need it (Overview → switch on).'))
				: !d.state ? E('div', { 'class': 'alert-message notice' }, _('Nothing measured yet, or “Find the cause of an outage” is switched off (Settings → Internet (WAN)).')) : '',
				fresh && d.role !== 'ap' ? outage.renderCard(d.state, d, P.keep, fmt, draw) : '',
				fresh && d.role !== 'ap' ? E('div', { 'class': 'ispt-tests' }, tests()) : ''
			]);
		};

		P.soon = function() {};
		P.refresh = function() {
			return outage.load().then(function(d) {
				if (!d || !d.now) return 6000;
				P.failed = null;
				P.data = d;
				P.skew = d.now - Date.now() / 1000;
				show();
				var r = d.state && d.state.repair;
				return (r && r.run) || waiting(P.ask, r, now()) === 'wait' ? 2000 : 6000;
			}, function(e) {
				/* (no answer while the port of this very page is being tested, too) */
				P.failed = e.message;
				if (!P.data) dom.content(P.node, E('div', { 'class': 'alert-message warning' }, _('The status could not be read: %s').format(e.message)));
				else show();
				return 5000;
			});
		};
		return P;
	}
});
