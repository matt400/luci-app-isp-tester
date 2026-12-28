// The IPTV test tab: a sentence for every result the router can send, the
// comparison of two results, the reports without addresses.
// Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '../..');
const RES = path.join(ROOT, 'htdocs/luci-static/resources');
const LIB = path.join(ROOT, 'root/usr/share/isp-tester/lib');
const read = (f) => fs.readFileSync(path.join(RES, f), 'utf8');
String.prototype.format = function() {
	let i = 0; const a = arguments;
	return this.replace(/%(0?\d*)(\.\d+)?([dsf%])/g, (m, w, p, c) => c === '%' ? '%' : String(a[i++]));
};
const doc = { documentElement: { getAttribute: () => 'en' } }, _ = (s) => s, ext = { extend: (o) => o };
const tv = new Function('baseclass', '_', 'document', read('isp_tester/tvtext.js'))(ext, _, doc);
const fn = (name, src) => src.match(new RegExp('^function ' + name + '\\([^]*?^}', 'm'))[0];
const page = read('view/isp-tester/iptvtest.js');
const { compareRows, ispReport } = new Function('_', 'tv', page.match(/^var ACTIVE = .*$/m)[0] + page.match(/^var QUICK = .*$/m)[0] +
	fn('compareRows', page) + fn('ispReport', page) + 'return { compareRows, ispReport };')(_, tv);

/* every "why" the judging functions can give, per test */
function codes() {
	const out = [], q = fs.readFileSync(path.join(LIB, 'tvquick.uc'), 'utf8'), a = fs.readFileSync(path.join(LIB, 'tvactive.uc'), 'utf8');
	const whys = (s) => {
		const l = new Set();
		s.replace(/why: ([^\n]*)/g, (m, x) => { x.split(/[;}]/)[0].replace(/'([a-z_]+)'/g, (n, c) => { l.add(c); }); });
		return [ ...l ].filter((c) => c !== 'late' || !/x\.why/.test(s));
	};
	q.replace(/^function q_\w+\(D\) \{[^]*?^}/gm, (f) => { const id = f.match(/id: '(\w+)'/)[1]; whys(f).forEach((w) => out.push([ id, w ])); });
	a.slice(a.indexOf('let judge')).replace(/^\ta(\d+): \(r[^\n]*=> \{$[^]*?^\t}/gm, (f, n) => { whys(f).forEach((w) => out.push([ 'a' + n, w ])); });
	const k = whys(a.match(/^function keep\([^]*?^}/m)[0]);
	[ 'a3', 'a11' ].forEach((id) => k.forEach((w) => out.push([ id, w ])));
	[ 'late', 'no_ask', 'no_ask_cut' ].forEach((w) => out.push([ 'a6', w ]));
	return out;
}

test('every result has a sentence of its own', () => {
	const l = codes();
	assert.ok(l.length > 70, l.length);
	const none = l.filter(([ id, why ]) => /^(OK|problem|undetermined|not applicable)$/.test(tv.why({ id, why, res: 'unknown', part: [ 1, 2 ] })));
	/* (a6 cut / kept is always turned into one of its own) */
	assert.deepEqual(none.filter((x) => !(x[0] === 'a6' && /^(cut|kept)$/.test(x[1]))), []);
});

test('every cause and every test has a name', () => {
	const c = fs.readFileSync(path.join(LIB, 'tvcause.uc'), 'utf8');
	const ids = [ ...c.matchAll(/\tadd\('(\w+)'/g) ].map((m) => m[1]);
	assert.equal(ids.length, 9);
	ids.forEach((id) => assert.notEqual(tv.causeText(id), id));
	for (let i = 1; i <= 11; i++) { assert.notEqual(tv.title('a' + i), 'a' + i); assert.notEqual(tv.descr('a' + i), ''); }
});

const V = (o, k) => ({ o, k, p: '1' });
const row = (src, n, stop) => ({ src, watched: true, ans: 'ok', n, rep: n, stop, link: 0, by: {} });
const full = { ts: 2, ver: V('25.12.7', '6.12'), quick: { ts: 4, res: [ { id: 'general', res: 'problem', why: 'missing', miss: [ 'TV A' ] } ] },
	active: { ts: 5, res: [ { id: 'a11', res: 'problem', why: 'cut', n: 20, cut: 5, ans: 4 }, { id: 'a1', res: 'ok', why: 'came', n: 5, ok: 5, ms: 40, max: 50 } ] },
	obs: { from: 1, end: 9, watch_s: 100, nq: { rep: 1 }, rows: [ row('out', 14, 3), row('home', 5, 0) ],
		recent: [ { ts: 7, ch: null, src: 'out', watched: true, ans: 'ok', ms: 320, lim: 1, stop: 1, cut: 1.1, back: 14 } ] } };

test('test 9: two results side by side, one of them incomplete', () => {
	const old = { ts: 1, ver: V('25.12.5', '6.12'), quick: { res: [ { id: 'general', res: 'ok', why: 'answered', n: 1, ms: 900 } ] } };
	const r = compareRows(old, full);
	assert.deepEqual(r[0], [ "Do the decoders answer the ISP", 'OK · 900 ms', 'problem' ]);
	assert.deepEqual(r.find((x) => /^A11/.test(x[0])).slice(1), [ '–', 'problem · 5 of 20 cut' ]);
	assert.deepEqual(r.find((x) => /outside/.test(x[0])).slice(1), [ '–', '3 of 14 cut' ]);
	assert.ok(r.findIndex((x) => /^A1 /.test(x[0])) < r.findIndex((x) => /^A11 /.test(x[0])));
	assert.deepEqual(compareRows(undefined, undefined), []);
});

test('the last result of each active test, of one version', () => {
	const r = (ts, o, res) => ({ ts, ver: V(o, '6'), active: { ts, res } });
	const l = [ r(1, 'old', [ { id: 'a7', res: 'ok' } ]), r(2, 'new', [ { id: 'a3', res: 'ok' }, { id: 'a11', res: 'ok' } ]),
		r(3, 'new', [ { id: 'a8', res: 'ok' }, { id: 'a3', res: 'unknown', why: 'part' } ]) ];
	const a = tv.lastActive(l, V('new', '6'));
	assert.deepEqual([ a.ts, a.res.map((x) => [ x.id, x.res, x.ts ]) ], [ 3, [ [ 'a3', 'ok', 2 ], [ 'a8', 'ok', undefined ], [ 'a11', 'ok', 2 ] ] ]);
	assert.equal(tv.lastActive(l, V('x', '6')), null);
	assert.equal(tv.lastPart(l, 'obs', V('new', '6')), null);
});

test('test 8: the report for the ISP - numbers, no address', () => {
	const h = ispReport(full, 10, (t) => 'T' + t);
	assert.match(h, /answered in time: 14\. The channel stopped anyway: 3\./);
	assert.match(h, /T7.*320 ms \/ 1 s.*1\.1 s.*14 s/);
	assert.match(h, /What this cannot tell/);
	assert.match(h, /in 5 of 20 attempts/);
	assert.doesNotMatch(h.replace(/2\d\.\d+\.\d+/g, ''), /\d+\.\d+\.\d+\.\d+|([0-9a-f]{2}:){5}|VLAN \d/i);
	/* a channel's name is text, whatever is in it */
	const evil = JSON.parse(JSON.stringify(full));
	evil.obs.recent[0].ch = '<img src=x>';
	assert.doesNotMatch(ispReport(evil, 10, String), /<img/);
});

test('the section of the fault report', () => {
	const src = read('view/isp-tester/overview.js');
	const reportTest = new Function('_', 'tv', 'fmtTime', 'fmtDur', 'rnow', fn('reportTest', src) + 'return reportTest;')(_, tv, (t) => 'T' + t, (s) => s + ' s', () => 99);
	const x = (v) => String(v).replace(/</g, '&lt;');
	const h = reportTest({ iptv_test: Object.assign({ causes: { list: [ { c: 'cut_out', v: 'confirmed', ev: [ { k: 'obs', n: 14, stop: 3 } ] } ], helper: { prevent: 'unknown', shorten: 'unknown' } } }, full),
		peers: { list: [ { name: 'r2', hb: { ver: V('24.10.1', '6.6') } }, { name: 'r3', hb: {} } ] } }, x, (k, v) => '<tr><th>' + x(k) + '</th><td>' + x(v) + '</td></tr>');
	assert.match(h, /OpenWrt 25\.12\.7, kernel 6\.12, package 1/);
	assert.match(h, /Router r2<\/th><td>OpenWrt 24\.10\.1/);
	assert.doesNotMatch(h, /Router r3/);
	assert.match(h, /confirmed · observation: 3 of 14 cut/);
	assert.match(h, /answered in time<\/th><td>14×, the channel stopped 3×/);
	assert.doesNotMatch(h, /undefined|null|NaN/);
});

test('a real freeze is put beside the observation, without a new verdict', () => {
	assert.match(tv.stallNote({ who: 'isp_q' }, full), /3 of 14/);
	assert.equal(tv.stallNote({ who: 'zap_q' }, full), '', 'nothing of that kind was seen');
	assert.equal(tv.stallNote({ who: 'isp' }, full), '');
	assert.equal(tv.stallNote({ who: 'isp_q' }, null), '');
	const d = new Function('baseclass', '_', read('isp_tester/diagnose.js'))(ext, _);
	const ev = { ts: 1000, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: { who: 'isp_q', up: 'gone' } };
	const a = (obs) => d.analyze([ ev ], 0, 2000, { iptv_on: true, obs });
	const without = a(null), withObs = a({ out: { n: 14, stop: 3 }, home: { n: 0, stop: 0 } });
	assert.deepEqual([ withObs.verdict, withObs.isp, withObs.home ], [ without.verdict, without.isp, without.home ]);
	assert.match(d.findingText(withObs.findings.find((f) => f.code === 'stall_isp_q')), /3 of 14 cut/);
});

test('one answer on top: who, the number, what to do', () => {
	const all = (v) => [ 'cut_out', 'cut_home', 'no_answer', 'router_block', 'home_port', 'cable', 'loss', 'silent_cut', 'load' ].map((c) => ({ c, v, ev: [] }));
	const set = (c, v, ev) => ({ list: all('unknown').map((x) => x.c === c ? { c, v, ev } : x) });
	const s = tv.summary(set('cut_out', 'confirmed', [ { k: 'obs', n: 14, stop: 3 } ]), []);
	assert.deepEqual([ s.who, s.sure, s.num ], [ 'isp', true, '3 of 14 times the channel stopped although the answer came in time.' ]);
	assert.equal(tv.summary(set('home_port', 'likely', [ { k: 'log', n: 1, h: 24 } ]), []).who, 'home');
	assert.equal(tv.summary(set('cable', 'likely', []), []).who, 'router');
	// the surer one, then the one with more cases
	const two = set('cut_home', 'likely', [ { k: 'obs', n: 9, stop: 2 } ]);
	two.list[4] = { c: 'home_port', v: 'confirmed', ev: [ { k: 'log', n: 3, h: 24 } ] };
	assert.equal(tv.summary(two, []).cause, 'home_port');
	// nothing measured is never OK
	for (const none of [ null, { list: [] }, { list: all('unknown') } ]) assert.equal(tv.summary(none, []).who, 'unknown');
	assert.equal(tv.summary({ list: all('excluded').slice(1).concat({ c: 'cut_out', v: 'unknown', ev: [] }) }, []).who, 'unknown');
	assert.equal(tv.summary({ list: all('excluded') }, []).who, 'none');
	all('x').forEach((x) => { const r = tv.summary(set(x.c, 'likely', []), []); assert.ok(r.todo && r.text && r.head, x.c); });
});

test('a problem of the quick check is named on top, not hidden behind "not known yet"', () => {
	const none = { list: [ { c: 'cable', v: 'unknown', ev: [] } ] };
	Object.keys(tv.SIDES).forEach((s) => tv.SIDES[s].t.forEach((id) => {
		const r = tv.summary(none, [ { id, res: 'problem' } ]);
		assert.deepEqual([ r.who, r.found, r.sure ], [ s, true, undefined ], id);
		assert.ok(r.head.includes(tv.sideText(s)) && r.text && r.todo, id);
	}));
	assert.equal(tv.summary(none, [ { id: 'links', res: 'problem' }, { id: 'load', res: 'problem' }, { id: 'ports', res: 'problem' } ]).head, 'Problem found: Router and cables, Decoders');
	// a cause with evidence goes first
	assert.equal(tv.summary({ list: [ { c: 'cut_out', v: 'likely', ev: [] } ] }, [ { id: 'links', res: 'problem' } ]).found, undefined);
});

test('three rows: every cause and check is in one, OK only when all is ruled out', () => {
	const cs = Object.values(tv.SIDES).flatMap((s) => s.c), ts = Object.values(tv.SIDES).flatMap((s) => s.t);
	assert.equal(new Set(cs).size, 9); assert.equal(cs.length, 9); assert.equal(new Set(ts).size, 8); assert.equal(ts.length, 8);
	const c = (v) => ({ list: tv.SIDES.home.c.map((x) => ({ c: x, v })) }), good = tv.SIDES.home.t.map((id) => ({ id, res: 'ok' }));
	assert.equal(tv.side('home', null, null).res, 'unknown');
	assert.equal(tv.side('home', c('unknown'), good).res, 'unknown');
	assert.equal(tv.side('home', c('excluded'), good).res, 'ok');
	assert.equal(tv.side('home', c('excluded'), [ { id: 'ports', res: 'problem' } ]).res, 'problem');
	assert.equal(tv.side('home', c('likely'), good).res, 'problem');
	const some = { list: [ { c: 'router_block', v: 'excluded' }, { c: 'cable', v: 'excluded' }, { c: 'load', v: 'unknown' } ] };
	assert.equal(tv.sideChip(tv.side('router', some, null)), '2 of 3 ruled out');
	assert.equal(tv.sideChip(tv.side('home', c('unknown'), good)), 'not known yet');
	assert.equal(tv.sideChip(tv.side('home', null, null)), 'not checked yet');
	assert.equal(tv.sideChip(tv.side('home', c('excluded'), good)), 'OK');
});

test('failures: a text for every case, value, verdict and reason', () => {
	const uc = fs.readFileSync(path.join(LIB, 'tvfcase.uc'), 'utf8'), run = fs.readFileSync(path.join(LIB, '../tvfault-run.uc'), 'utf8'), col = fs.readFileSync(path.join(LIB, 'tvfault.uc'), 'utf8');
	const table = uc.match(/^const CASES = \{[^]*?^\};/m)[0];
	const ids = [ ...table.matchAll(/\b([oksh]\d): \{/g) ].map((m) => m[1]);
	assert.equal(ids.length, 21);
	assert.deepEqual(tv.FAULTS.flatMap((g) => g[1]).sort(), ids.slice().sort());
	ids.forEach((id) => { const c = tv.faultCase(id); assert.ok(c[0] !== id && c[1], id); });
	// how long, told before the start: the same as the router does
	const src = uc.match(/^function case_secs\([^]*?^\}/m)[0] + uc.match(/^function long_case.*$/m)[0] + uc.match(/^const LIMIT_S.*$/m)[0];
	const secs = new Function('int', 'min', 'index', src + 'return case_secs;')(Math.floor, Math.min, (l, x) => l.indexOf(x));
	[ ...table.matchAll(/\b([oksh]\d): \{(?: p: \[([^\]]*)\])?/g) ].forEach((m) => (m[2] ? m[2].split(',').map((p) => /'/.test(p) ? p.replace(/[' ]/g, '') : +p) : [ undefined ]).forEach((p) =>
		assert.equal(tv.faultSecs({ id: m[1], p }), secs({ id: m[1], p }), m[1] + ' ' + p)));
	ids.forEach((id) => assert.ok(tv.faultSee(id) && tv.faultNet([ { id } ]), id));
	assert.match(tv.faultNet([ { id: 's1' }, { id: 'h2' } ]), /whole home/);
	tv.GOALS.forEach((g) => { assert.ok(g.name && g.cases.length); g.cases.forEach((id) => assert.ok(ids.includes(id), id)); });
	// the one that takes the Internet away is only under Advanced
	assert.ok(!tv.GOALS.some((g) => g.cases.includes('h2')));
	assert.equal(tv.faultParam('s6', 'd10'), 'doubled, 1%');
	assert.equal(tv.faultParam('s3', 1), '0.1%');
	// all v('verdict', 'why') of judge(); missed has one sentence for all
	const judge = uc.match(/^function judge\([^]*?^\}/m)[0];
	const vs = [ ...judge.matchAll(/v\('(\w+)', '(\w+)'\)/g) ].map((m) => [ m[1], m[2] ]);
	assert.ok(vs.length > 20);
	vs.forEach(([ v, vw ]) => assert.ok(tv.faultVerdict({ ok: true, v, vw })[2], v + ':' + vw));
	assert.match(tv.faultWent({ v: 'right', vw: 'quiet' }), /went on/);
	assert.match(tv.faultWent({ v: 'hidden', vw: 'behind' }), /saw no stop/, 'not known is not "went on"');
	[ ...uc.matchAll(/return '(igmp|uplink_down|no_table|covers|port_down|queue)'/g) ].forEach((m) => assert.notEqual(tv.conflictText(m[1]), 'the same one twice'));
	const whys = new Set([ ...run.matchAll(/why(?: \?\?)?= '(\w+)'/g), ...run.matchAll(/finish\('(\w+)'\)/g), ...col.matchAll(/return (?:finish\()?'(\w+)'/g), ...col.matchAll(/why: '(\w+)'/g) ].map((m) => m[1]));
	[ 'failed', 'collector', 'restart', 'pkg', 'ap' ].forEach((w) => whys.delete(w));
	assert.ok(whys.size > 15);
	assert.deepEqual([ ...whys ].filter((w) => /^it failed/.test(tv.faultWhyNot(w))), []);
});

test('failures: what does not go together, another port for the second one', () => {
	const f = new Function('tv', '_', fn('sameCase', page) + fn('conflictOf', page) + fn('targetsOf', page) + fn('fillCase', page) + fn('fillSecond', page) + 'return { conflictOf, fillCase, fillSecond };')(tv, _);
	const info = { cases: { s1: { p: [ 1, 5 ], at: 'chan' }, h1: { p: [ 3 ], at: 'port' }, k1: { p: [ 60 ], at: 'dec' } }, same: { 's1+h1': 'port_down' }, other: {},
		to: { chan: [ 'lan1', 'lan2' ], port: [ 'lan1', 'lan2' ], dec: [ { mac: 'aa:bb:cc:00:00:01', port: 'lan1' } ] } };
	assert.equal(f.conflictOf(info, { id: 'h1', port: 'lan1' }, { id: 's1', port: 'lan1' }), 'port_down');
	assert.deepEqual(f.fillCase(info, { id: 's1', p: '5' }, []), { id: 's1', p: 5, port: 'lan1' });
	assert.equal(f.fillCase(info, { id: 'h1' }, [ 'lan1' ]).port, 'lan2', 'not the port of this page');
	assert.deepEqual(f.fillSecond(info, { id: 'h1', port: 'lan1' }, { id: 's1' }, []), { c: { id: 's1', p: 1, port: 'lan2' }, why: null });
	info.to.chan = [ 'lan1' ];
	assert.equal(f.fillSecond(info, { id: 'h1', port: 'lan1' }, { id: 's1' }, []).why, 'port_down');
});

test('failures by hand are left out like a maintenance', () => {
	const maintIn = new Function('_', fn('maintIn', read('view/isp-tester/overview.js')) + 'return maintIn;')(_);
	const e = (ts, op) => ({ ts, type: 'iptv_test', d: { op, what: 'fault' } });
	assert.deepEqual(maintIn([ e(100, 'start'), e(160, 'end') ], 0, 1e6, 1e6).map((p) => [ p.from, p.to ]), [ [ 100, 160 ] ]);
	// one without its end (a crash) does not swallow the rest
	assert.deepEqual(maintIn([ e(100, 'start'), e(90000, 'start'), e(90060, 'end') ], 0, 1e6, 1e6).map((p) => [ p.from, p.to ]), [ [ 100, 1900 ], [ 90000, 90060 ] ]);
	assert.match(tv.eventText({ op: 'end', what: 'fault', cases: [ 'o1+s1' ], right: 1, wrong: 0, missed: 1 }), /The ISP checks whether anybody watches \+ The channel does not reach a port · recognized 1, wrongly judged 0, missed 1/);
	assert.match(tv.eventText({ op: 'end', what: 'fault', cases: [ 'o1' ], right: 0, wrong: 0, missed: 0, hidden: 1, open: 2, none: 0 }), /missed 0 · visible only on the TV: 1 · undetermined: 2$/);
});

test('the texts of the timeline', () => {
	assert.equal(tv.eventText({ op: 'end', what: 'active', ok: 7, problem: 1, unknown: 1 }), 'IPTV test – active tests: finished: OK 7, problem 1, undetermined 1');
	assert.match(tv.eventText({ op: 'end', what: 'active', why: 'decoder' }), /broken off \(a decoder chose the test channel/);
});
