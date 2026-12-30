// The change lab's page: what is chosen is complete and allowed, every code of
// the router has a sentence. Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '../..');
const RES = path.join(ROOT, 'htdocs/luci-static/resources');
const read = (f) => fs.readFileSync(path.join(ROOT, f), 'utf8');
String.prototype.format = function() {
	let i = 0; const a = arguments;
	return this.replace(/%(0?\d*)(\.\d+)?([dsf%])/g, (m, w, p, c) => c === '%' ? '%' : String(a[i++]));
};
const lab = new Function('baseclass', '_', fs.readFileSync(path.join(RES, 'isp_tester/labtext.js'), 'utf8'))({ extend: (o) => o }, (s) => s);
const page = fs.readFileSync(path.join(RES, 'view/isp-tester/lab.js'), 'utf8');
const fn = (name) => page.match(new RegExp('^function ' + name + '\\([^]*?^}', 'm'))[0];
const { fill, specOf } = new Function(page.match(/^var TIMES = .*$/m)[0] + fn('scopeOf') + fn('fill') + fn('specOf') + 'return { fill, specOf };')();

const cases = read('root/usr/share/isp-tester/lib/labcase.uc'), side = read('root/usr/share/isp-tester/lib/lab.uc'), run = read('root/usr/share/isp-tester/lab-run.uc');
const CHANGES = [ ...cases.matchAll(/^\t(\w+): +\{ via:/gm) ].map((m) => m[1]);
const info = (o) => Object.assign({ min: 30, max: 900, per_vlan: true, changes: {
	snooping: { vals: [ 0, 1 ], max: 120, now: 1 }, port_router: { vals: [ 0, 1, 2 ], ports: { lan1: { now: 1 }, lan2: { now: 2 }, lan3: { why: 'missing' } } },
	sqm: { vals: [ 0 ], why: 'missing' }, offload: { vals: [ 0 ], now: 0, why: 'is_off' } } }, o);

test('only the time with the change on is left out of the report', () => {
	const src = read('htdocs/luci-static/resources/view/isp-tester/overview.js');
	const labTests = new Function(src.match(/^function labTests\([^]*?^}/m)[0] + 'return labTests;')();
	const maintIn = new Function('_', src.match(/^function maintIn\([^]*?^}/m)[0] + 'return maintIn;')((s) => s);
	const ev = (ts, op, id) => ({ ts, type: 'change_test', d: { op, id, list: [ { id: 'querier', value: 0 } ] } });
	const len = (l) => l.reduce((n, t) => n + t.wins.reduce((m, p) => m + p.to - p.from, 0), 0);
	// a day, on for an hour, off for an hour: over, cut short, and 10 h into it
	const day = { ts: 1000, end: 87400, tv: true, what: [ { id: 'querier', value: 0 } ], wins: [ ...Array(12).keys() ].map((i) => [ 4600 + i * 7200, 8200 + i * 7200 ]) };
	assert.equal(len(labTests({ list: [ day ] }, [ ev(4600, 'start', 1000), ev(87400, 'end') ], 0, 1e6, 1e6)), 12 * 3600);
	const cut = { ...day, end: 20000, wins: day.wins.slice(0, 2) };
	assert.equal(len(labTests({ list: [ cut ] }, [ ev(4600, 'start', 1000) ], 0, 1e6, 1e6)), 7200);
	const now = 1000 + 36000, on = { ts: 1000, tv: true, what: [], wins: [ ...day.wins.slice(0, 4), [ 33400, null ] ] };
	const t = labTests({ list: [ on ] }, [ ev(4600, 'start', 1000) ], 0, now, now);
	assert.deepEqual([ len(t), t[0].on, t[0].tv ], [ 4 * 3600 + 3600, true, true ]);
	// no maintenance any more, and only what touches the period
	assert.deepEqual(maintIn([ ev(4600, 'start', 1000), ev(87400, 'end') ], 0, 1e6, 1e6), []);
	assert.equal(labTests({ list: [ day ] }, [], 9000, 11000, 1e6).length, 0);
	// from a version without the list: a short test as a whole, a long one is not known
	assert.equal(len(labTests(null, [ ev(100, 'start'), ev(400, 'end'), ev(5000, 'start'), ev(90000, 'end') ], 0, 1e6, 1e6)), 300);
});

test('every change, verdict, reason and refusal has a text', () => {
	assert.equal(CHANGES.length, 8);
	CHANGES.forEach((id) => { assert.notEqual(lab.change(id)[0], id); assert.ok(lab.change(id)[1].length > 20, id); });
	const codes = new Set([ ...run.matchAll(/code: '(\w+)'/g), ...cases.matchAll(/code: (?:x\.left \? )?'(\w+)'/g) ].map((m) => m[1]));
	[ 'ok', 'tv', 'nobody', 'full', 'zapped', 'answered' ].forEach((c) => codes.delete(c));      // (inside the runner only)
	[ 'fz_none', 'fz_same', 'fz_better', 'fz_worse', 'little_tv', 'no_ports', 'cap', 'aa_diff', 'uplink_lost', 'snoop_short' ].forEach((c) => codes.add(c));
	[ 'tv_stop', 'killed', 'restart', 'stopped', 'same', 'better', 'not_same', 'no_return', 'no_data' ].forEach((c) => codes.add(c));
	[ ...cases.matchAll(/^\t\{ id: '(\w+)'/gm) ].forEach((m) => { codes.add(m[1]); assert.notEqual(lab.metric(m[1]), m[1]); });
	assert.ok(codes.size > 25, codes.size);
	codes.forEach((c) => assert.notEqual(lab.why(c, {}), c, c));
	[ ...side.match(/const CAUSES = .*/)[0].matchAll(/'(\w+)', \d+ \]|'(\w+)' \]/g) ].forEach((m) => assert.notEqual(lab.cause(m[1] || m[2]), m[1] || m[2]));
	const no = new Set([ ...side.matchAll(/return '(\w+)'/g), ...side.matchAll(/why: '(\w+)'/g), ...cases.matchAll(/no\('(\w+)'\)/g) ].map((m) => m[1]));
	no.delete('lab'); no.delete('write'); no.delete('failed');
	assert.ok(no.size > 18, no.size);
	no.forEach((c) => assert.ok(!/it failed/.test(lab.errText(c)), c));
	[ ...side.matchAll(/push\(out, '(\w+)'\)/g) ].forEach((m) => assert.notEqual(lab.hint(m[1]), m[1]));
	[ 'off', 'on', 'wait', 'baseline', 'settle', 'soak', 'rollback', 'recover' ].forEach((p) => assert.notEqual(lab.phase(p), 'Starting'));
});

test('should IGMP snooping be on: every answer has its words', () => {
	const src = read('root/usr/share/isp-tester/lib/labsnoop.uc'), secs = (s) => s + ' s';
	const all = [ ...src.matchAll(/a: '(\w+)', why: '(\w+)'/g) ].map((m) => [ m[1], m[2] ]);
	assert.ok(all.length >= 9, all.length);
	all.concat([ [ 'unknown', 'once' ], [ 'unknown', 'early' ] ]).forEach(([ a, why ]) => { assert.ok(lab.answer({ a }).length > 5); assert.notEqual(lab.answerWhy({ a, why }, secs), why, why); });
	assert.match(lab.answerWhy({ a: 'on', why: 'stops', s: 258, who: 'home' }, secs), /after about 258 s.*nobody asked/);
	[ ...src.matchAll(/push\(why, '(\w+)'\)/g) ].map((m) => m[1]).concat('wifi', 'others').forEach((c) => assert.notEqual(lab.cast(c), c));
	src.match(/for \(let k in (\[ 'querier'.*?\])/)[1].match(/\w+/g).forEach((k) => assert.notEqual(lab.redo(k), k));
	[ 'try', 'rest' ].forEach((p) => assert.notEqual(lab.phase(p), 'Starting'));
});

test('what a result is worth, in words', () => {
	const w = (o) => lab.worth(Object.assign({ lo: 0.33, hi: 2, can: null, all_s: 36000, half_s: 360000 }, o), (v) => String(Math.round(v * 10) / 10), (s) => s / 3600 + ' h');
	assert.match(w()[0], /from “3× fewer” to “2× more” \(95% range\)/);
	assert.match(w()[1], /altogether: about 10 h more to watch\. To notice that they are halved: about 100 h more/);
	assert.match(w({ lo: 0, hi: null, can: 'all' }).join(), /“none at all” to “any number more”.*Enough was watched to notice that they stop altogether\. To notice that they are halved/);
	assert.match(w({ can: 'half' })[1], /halves the freezes/);
	assert.deepEqual(lab.worth({ lo: null, hi: null, all_s: null }), []);
});

test('what the router was like, and sides that are not alike', () => {
	assert.equal(lab.about({ ver: { o: '25.12.7', k: '6.12.1', p: '0.2.41' }, offload: 0, snooping: 1, querier: 'backup', decoders: 3 }, [ 2, 5 ]),
		'OpenWrt 25.12.7 · kernel 6.12.1 · tester 0.2.41 · Flow offloading: off · IGMP snooping: on · querier: the ISP, the router as a backup · decoders: 3 · channels: 2 without the change, 5 with it');
	[ 'channels', 'hours' ].forEach((k) => assert.notEqual(lab.mixed(k), k));
});

test('the choice: the other value, never the one it has', () => {
	const a = fill(info(), {});
	assert.deepEqual([ a.id, a.value, a.base, a.soak, a.why ], [ 'snooping', 0, 120, 120, null ]);
	assert.deepEqual(a.soaks, [ 30, 60, 120 ]);
	const p = fill(info(), { id: 'port_router' });
	assert.deepEqual([ p.port, p.vals, p.value ], [ 'lan1', [ 0, 2 ], 2 ]);
	assert.deepEqual(fill(info(), { id: 'port_router', port: 'lan2', value: '2' }).value, 1);
	assert.equal(fill(info(), { id: 'port_router', port: 'lan2', soak: '900' }).soak, 900);
	assert.equal(fill(info(), { id: 'snooping', soak: '900' }).soak, 120);
	assert.equal(fill(info(), { id: 'offload' }).why, 'is_off');
	// what shows only when an entry runs out is not offered for less than that
	const q = fill(info({ changes: { querier: { vals: [ 0, 1 ], now: 1, least: { vals: [ 0, 1 ], s: 300 } } } }), {});
	assert.deepEqual([ q.soaks, q.soak ], [ [ 300, 600, 900 ], 300 ]);
});

test('the scope is said as narrow as the change is', () => {
	const s = (i, f) => specOf(i, fill(i, f)).target_scope;
	assert.deepEqual(s(info(), {}), { kind: 'vlan', ports: [] });
	assert.deepEqual(s(info({ per_vlan: false }), {}), { kind: 'bridge', ports: [] });
	assert.deepEqual(s(info(), { id: 'port_router', port: 'lan2' }), { kind: 'ports', ports: [ 'lan2' ] });
	assert.deepEqual(specOf(info(), fill(info(), {})).changes, [ { id: 'snooping', value: 0 } ]);
});

test('the long test is asked for only when chosen', () => {
	const i = info({ long: [ 10800, 86400 ] }), s = (f) => specOf(i, fill(i, f)).long;
	assert.equal(s({}), undefined);
	assert.deepEqual(s({ mode: 'clock' }), { by: 'clock', secs: 86400 });
	assert.deepEqual(s({ mode: 'watch', long: '10800' }), { by: 'watch', secs: 10800 });
	assert.equal(specOf(info(), fill(info(), { mode: 'clock' })).long, undefined);
});

test('a result is made of elements, never of a list turned into text', () => {
	// as LuCI's dom.append(): a list inside the list of children becomes text
	class Node {}
	const E = (tag, attr, data) => {
		const n = new Node();
		n.text = (Array.isArray(data) ? data : data == null ? [] : [ data ]).map((c) => {
			assert.ok(!Array.isArray(c), 'a list among the children of ' + tag);
			return c instanceof Node ? c.text : c == null ? '' : String(c);
		}).join(' ');
		return n;
	};
	const L = { extend: (o) => o }, tv = { num: (v, d) => (+v).toFixed(d || 0), secs: (s) => s + 's' };
	const view = new Function('view', 'rpc', 'ui', 'dom', 'tz', 'tv', 'lab', 'window', 'Node', '_', page)(L, { declare: () => () => Promise.resolve({}) }, {}, {}, { format: String }, tv, lab, { E }, Node, (s) => s);
	const spec = { changes: [ { id: 'snooping', value: 0 } ] };
	const draw = (r) => { const o = Object.create(view); o.reports = { 5: false }; return o.drawResult(Object.assign({ ts: 5, spec, compare: [] }, r)).text; };
	assert.match(draw({ verdict: 'PASS', why: [ 'same' ], rule_out: 90 }), /No measured difference\..*fewer than about 90 an hour/);
	const long = draw({ verdict: 'PASS', why: [ 'fz_better' ], rule_out: 0.3, long: { a: { watch: 36000, n: 6 }, b: { watch: 36000, n: 0 }, swap: 1 } });
	assert.match(long, /Fewer freezes.*Without the change 36000s 6 .*With the change 36000s 0.*not counted: 1.*36000s of watching.*every 12000s/);
	assert.doesNotMatch(draw({ verdict: 'ABORTED', why: [ 'little_tv' ], rule_out: 40, long: { a: { watch: 9, n: 0 }, b: { watch: 9, n: 0 }, swap: 0 } }), /No freeze with/);
});

test('on the timeline', () => {
	assert.equal(lab.eventText({ op: 'start', list: [ { id: 'port_flood', port: 'lan1', value: 0 } ] }), 'Trying a change: Pass unknown multicast to a port (lan1): off');
	assert.equal(lab.eventText({ op: 'end', v: 'REGRESS', why: [ 'tv_stop' ] }), 'Trying a change, over: It made things worse · The TV stopped arriving, and no decoder had left it.');
});
