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
	assert.deepEqual(r[0], [ "Answers to the ISP's query", 'OK · 900 ms', 'problem' ]);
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

test('the texts of the timeline', () => {
	assert.equal(tv.eventText({ op: 'end', what: 'active', ok: 7, problem: 1, unknown: 1 }), 'IPTV test – active tests: finished: OK 7, problem 1, undetermined 1');
	assert.match(tv.eventText({ op: 'end', what: 'active', why: 'decoder' }), /broken off \(a decoder chose the test channel/);
});
