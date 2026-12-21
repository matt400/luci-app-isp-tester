// The merged timeline and the charts of the overview (overview.js:
// mergeEvents, lineChart). Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/view/isp-tester/overview.js'), 'utf8');
function fn(name) {
	const m = src.match(new RegExp('^function ' + name + '\\([^]*?^}', 'm'));
	return m ? m[0] : '';
}
const { mergeEvents } = new Function(fn('evKey') + fn('evId') + fn('mergeEvents') + 'return { mergeEvents };')();
const ev = (ts, type, d, x) => Object.assign({ ts, type, src: 's', d: d || {} }, x);

test('an entry completed after the file was read is there once, as it is now', () => {
	const base = [ ev(10, 'a'), ev(20, 'stream_start', { ch: '239.1.1.1', grp: '239.1.1.1' }), ev(30, 'link_down') ];
	const recent = [ ev(40, 'b'), ev(30, 'link_down', { peer: 'B' }), ev(20, 'stream_start', { ch: 'TV (239.1.1.1)', grp: '239.1.1.1' }), ev(15, 'c') ];
	const m = mergeEvents(recent, base);
	assert.deepEqual(m.map((e) => e.ts + e.type), [ '40b', '30link_down', '20stream_start', '15c', '10a' ]);
	assert.equal(m[1].d.peer, 'B');
	assert.equal(m[2].d.ch, 'TV (239.1.1.1)');
});

test('the same when it is the first or the last of the newest events', () => {
	const m = mergeEvents([ ev(30, 'y', { n: 2 }), ev(20, 'x', { n: 2 }) ], [ ev(20, 'x', { n: 1 }), ev(30, 'y', { n: 1 }) ]);
	assert.deepEqual(m.map((e) => e.type + e.d.n), [ 'y2', 'x2' ]);
});

test('older events of the first second, and newer ones of the file, are kept', () => {
	const base = [ ev(20, 'old'), ev(20, 'x'), ev(30, 'y'), ev(30, 'z'), ev(35, 'new') ];
	const m = mergeEvents([ ev(30, 'y'), ev(20, 'x') ], base);
	assert.deepEqual(m.map((e) => e.type), [ 'new', 'z', 'y', 'x', 'old' ]);
});

test('two channels with errors in one second are two events; no newest events: the file', () => {
	const two = [ ev(20, 'ts_errors', { grp: 'A' }), ev(20, 'ts_errors', { grp: 'B' }) ];
	assert.equal(mergeEvents(two.slice().reverse(), two).length, 2);
	assert.deepEqual(mergeEvents([], two).map((e) => e.d.grp), [ 'B', 'A' ]);
});

const lineChart = new Function('_', 'E', 'num', 'hhmm', 'attachTooltip',
	fn('esc') + fn('medianStep') + fn('niceMax') + fn('lineChart') + 'return lineChart;')(
	(s) => s, (tag, attr, kids) => ({ tag, attr, kids }), String, () => '', () => {});
const svg = (t, data, opts) => lineChart(t, [ { name: 'x', color: 'c', data } ], opts).kids[1].innerHTML;

test('the scale of a chart is that of the shown window', () => {
	const t = [ 0, 60, 120, 180, 240 ];
	const labels = [ ...svg(t, [ 9000, 1, 8, 7, 9000 ], { from: 60, to: 180 }).matchAll(/text-anchor="end" opacity="0.7">(\d+)</g) ].map((m) => +m[1]);
	assert.equal(Math.max(...labels), 10);
});

test('a band that began before the window does not cover the axis labels', () => {
	const t = [ 0, 60, 120, 180, 240 ];
	const s = svg(t, [ 1, 1, 1, 1, 1 ], { from: 60, to: 180, bands: [ { from: 0, to: 120, color: 'r' }, { from: 0, to: 30, color: 'r' }, { from: 150, to: 240, color: 'r' } ] });
	const r = [ ...s.matchAll(/<rect x="([\d.-]+)" y="\d+" width="([\d.]+)"/g) ].map((m) => [ +m[1], +m[2] ]);
	assert.equal(r.length, 2, 'the one wholly outside is left out');
	for (const [ x, w ] of r) assert.ok(x >= 46 && x + w <= 792, x + ' + ' + w);
});
