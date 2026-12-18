// Tests of the CSV export helpers of overview.js.
// Run: node --test tests/js/
'use strict';

process.env.TZ = 'Europe/Warsaw';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/view/isp-tester/overview.js'), 'utf8');
/* a top-level function of the view, cut out of its source */
function fn(name) {
	const m = src.match(new RegExp('^function ' + name + '\\([^]*?^}', 'm'));
	assert.ok(m, name + ' not found');
	return m[0];
}
const { samplesCsv, isoTime } = new Function('_', fn('isoTime') + fn('samplesCsv') + 'return { samplesCsv, isoTime };')((s) => s === 'no data' ? 'brak danych' : s);

const ts = Date.parse('2026-12-10T19:30:05Z') / 1000;

test('samples and timeline exports show the same time, whatever zone the router wrote', () => {
	for (const row of [ '2026-12-10 19:30:05+00:00', '2026-12-10 20:30:05+01:00', '2026-12-10 14:30:05-05:00' ])
		assert.equal(samplesCsv('time,overall\n' + row + ',ok\n'), 'time,overall\n' + isoTime(ts) + ',ok\n');
	assert.equal(isoTime(ts), '2026-12-10 20:30:05');
});

test('summer time is applied per row', () => {
	assert.equal(samplesCsv('2026-07-10 19:30:05+00:00,ok'), '2026-07-10 21:30:05,ok');
});

test('a rate that could not be measured reads "no data" in the user\'s language, not 0', () => {
	assert.equal(samplesCsv('2026-07-10 19:30:05+00:00,up,no data,no data\n'), '2026-07-10 21:30:05,up,brak danych,brak danych\n');
});

test('rows from an older version stay as they are', () => {
	assert.equal(samplesCsv('2026-12-10 19:30:05,ok\n'), '2026-12-10 19:30:05,ok\n');
});
