// The ports table of the overview fitting its card (~360 px on a phone):
// compact "up for" times and count columns folded into a note when they
// say nothing (overview.js: fmtDurShort, foldCols). Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/view/isp-tester/overview.js'), 'utf8');
function fn(name) {
	const m = src.match(new RegExp('^function ' + name + '\\([^]*?^}', 'm'));
	assert.ok(m, name + ' not found');
	return m[0];
}
const _ = (s) => s;
String.prototype.format = function() {
	let i = 0;
	const a = arguments;
	return this.replace(/%[ds]/g, () => String(a[i++]));
};
const lib = new Function('_', fn('fmtDurShort') + fn('foldCols') + 'return { fmtDurShort, foldCols };')(_);

test('up for: compact, seconds only under a minute', () => {
	const f = lib.fmtDurShort;
	assert.equal(f(0), '0 s');
	assert.equal(f(45), '45 s');
	assert.equal(f(241), '4 min');
	assert.equal(f(59 * 60 + 59), '59 min');
	assert.equal(f(2 * 3600 + 5 * 60 + 30), '2 h 5 min');
	assert.equal(f(2 * 3600), '2 h');
	assert.equal(f(3 * 86400 + 4 * 3600 + 120), '3 d 4 h');
	assert.equal(f(86400 + 59), '1 d');
	assert.equal(f(null), '0 s');
});

test('a column that is 0 on every port is folded into a note', () => {
	const vals = [ { err: 0, drop: 0, pause: 0, flaps: 3 }, { err: 0, drop: 0, pause: 0, flaps: 1 } ];
	const r = lib.foldCols([ 'err', 'drop', 'pause', 'flaps' ], vals);
	assert.deepEqual(r.show, [ 'flaps' ]);
	assert.deepEqual(r.notes, [ { k: 'err', zero: true }, { k: 'drop', zero: true }, { k: 'pause', zero: true } ]);
});

test('no data on any port: folded as "no data", not as 0', () => {
	const r = lib.foldCols([ 'pause' ], [ { pause: null }, { pause: null } ]);
	assert.deepEqual(r, { show: [], notes: [ { k: 'pause', zero: false } ] });
});

test('one port with a count keeps the column (the others show 0 or –)', () => {
	const r = lib.foldCols([ 'err', 'pause' ], [ { err: null, pause: 0 }, { err: 2, pause: null } ]);
	assert.deepEqual(r.show, [ 'err' ]);
	assert.deepEqual(r.notes, [ { k: 'pause', zero: true } ]);
});

test('the table scrolls inside its card as a last resort; numbers do not wrap, labels may', () => {
	assert.match(src, /'\.ispt-tscroll\{[^']*overflow-x:auto/);
	assert.match(src, /'\.ispt-mini \.n\{[^']*white-space:nowrap/);
	assert.match(src, /'\.ispt-mini \.lbl\{[^']*overflow-wrap:anywhere/);
	assert.match(src, /renderPorts: function[^]*?tscroll\(E\('table', \{ 'class': 'ispt-mini' \}/);
});

test('cable test is a button, the counters say when the router started', () => {
	const body = src.match(/renderPorts: function[^]*?\n\t},\n/)[0];
	assert.doesNotMatch(body, /'href': '#'/);
	assert.match(body, /E\('button', \{ 'class': 'cbi-button'[^]*?_\('Cable test…'\)/);
	assert.match(body, /_\('Counters since the router started, %s ago\.'\)\.format\(fmtDur\(rnow\(\) - p\.boot\)\)/);
});

test('KPI labels wrap instead of being cut', () => {
	const css = src.match(/'\.ispt-kpi \.l\{[^']*'/)[0];
	assert.doesNotMatch(css, /text-overflow:ellipsis|white-space:nowrap/);
});
