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

test('every change, verdict, reason and refusal has a text', () => {
	assert.equal(CHANGES.length, 7);
	CHANGES.forEach((id) => { assert.notEqual(lab.change(id)[0], id); assert.ok(lab.change(id)[1].length > 20, id); });
	const codes = new Set([ ...run.matchAll(/code: '(\w+)'/g), ...cases.matchAll(/code: (?:x\.left \? )?'(\w+)'/g) ].map((m) => m[1]));
	codes.delete('ok');
	[ 'tv_stop', 'killed', 'restart', 'stopped', 'same', 'better', 'not_same', 'no_return', 'no_data' ].forEach((c) => codes.add(c));
	[ ...cases.matchAll(/^\t\{ id: '(\w+)'/gm) ].forEach((m) => { codes.add(m[1]); assert.notEqual(lab.metric(m[1]), m[1]); });
	assert.ok(codes.size > 25, codes.size);
	codes.forEach((c) => assert.notEqual(lab.why(c, {}), c, c));
	const no = new Set([ ...side.matchAll(/return '(\w+)'/g), ...side.matchAll(/why: '(\w+)'/g), ...cases.matchAll(/no\('(\w+)'\)/g) ].map((m) => m[1]));
	no.delete('lab'); no.delete('write'); no.delete('failed');
	assert.ok(no.size > 18, no.size);
	no.forEach((c) => assert.ok(!/it failed/.test(lab.errText(c)), c));
	[ ...side.matchAll(/push\(out, '(\w+)'\)/g) ].forEach((m) => assert.notEqual(lab.hint(m[1]), m[1]));
	[ 'baseline', 'settle', 'soak', 'rollback', 'recover' ].forEach((p) => assert.notEqual(lab.phase(p), 'Starting'));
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
});

test('the scope is said as narrow as the change is', () => {
	const s = (i, f) => specOf(i, fill(i, f)).target_scope;
	assert.deepEqual(s(info(), {}), { kind: 'vlan', ports: [] });
	assert.deepEqual(s(info({ per_vlan: false }), {}), { kind: 'bridge', ports: [] });
	assert.deepEqual(s(info(), { id: 'port_router', port: 'lan2' }), { kind: 'ports', ports: [ 'lan2' ] });
	assert.deepEqual(specOf(info(), fill(info(), {})).changes, [ { id: 'snooping', value: 0 } ]);
});

test('on the timeline', () => {
	assert.equal(lab.eventText({ op: 'start', list: [ { id: 'port_flood', port: 'lan1', value: 0 } ] }), 'Trying a change: Pass unknown multicast to a port (lan1): off');
	assert.equal(lab.eventText({ op: 'end', v: 'REGRESS', why: [ 'tv_stop' ] }), 'Trying a change, over: It made things worse · The TV stopped arriving, and no decoder had left it.');
});
