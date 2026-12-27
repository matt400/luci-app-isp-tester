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
const { samplesCsv, isoTime, setZone, fmtShort, inHours, dayTs } = new Function('_', 'LOCALE',
	'var RTZ = null, ROFF = null, RFMT = null;' + fn('setZone') + fn('rparts') + fn('rtime') + fn('rfmt') + fn('isoTime') + fn('samplesCsv') +
	fn('fmtShort') + fn('inHours') + fn('dayTs') + 'return { samplesCsv, isoTime, setZone, fmtShort, inHours, dayTs };')((s) => s === 'no data' ? 'brak danych' : s, 'pl-PL');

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

/* ---- the router's own time (B: its samples and its timeline an hour apart).
 * The browser here is in Warsaw; the router may be set to another zone */
test('router in UTC: samples and timeline in the router\'s time, the same', () => {
	setZone({ name: 'UTC', off: 0 });
	const row = samplesCsv('2026-12-10 19:30:05+00:00,ok\n');
	assert.equal(row, '2026-12-10 19:30:05,ok\n');
	assert.equal(isoTime(ts), '2026-12-10 19:30:05');
	/* a row written by a collector still in the old zone: the same moment */
	assert.equal(samplesCsv('2026-12-10 20:30:05+01:00,ok\n'), row);
	setZone(null);
});

test('router in Warsaw, summer time per row', () => {
	setZone({ name: 'Europe/Warsaw', off: 3600 });
	assert.equal(samplesCsv('2026-07-10 19:30:05+00:00,ok'), '2026-07-10 21:30:05,ok');
	assert.equal(isoTime(Date.parse('2026-07-10T19:30:05Z') / 1000), '2026-07-10 21:30:05');
	setZone(null);
});

test('a zone the browser does not know: the router\'s offset', () => {
	setZone({ name: 'Nowhere/Unknown', off: -5 * 3600 });
	assert.equal(isoTime(ts), '2026-12-10 14:30:05');
	setZone(null);
});

test('hours and days of the report in the router\'s time', () => {
	setZone({ name: 'UTC', off: 0 });
	assert.ok(inHours(ts, { from: 19, to: 20 }), '19:30 UTC is in 19-20 on the router');
	assert.equal(dayTs('2026-12-10'), Date.parse('2026-12-10T00:00:00Z') / 1000);
	setZone({ name: 'Europe/Warsaw' });
	assert.equal(dayTs('2026-07-10'), Date.parse('2026-07-09T22:00:00Z') / 1000);
	setZone(null);
	assert.equal(dayTs('2026-12-10'), Date.parse('2026-12-09T23:00:00Z') / 1000, 'no zone: the browser\'s');
});

const { joinSamples } = new Function(fn('joinSamples') + 'return { joinSamples };')();

test('the CSV and the file before it are one table, cut to the hours kept', () => {
	const H = 'time,overall,lan2_link';
	const now = Date.parse('2026-12-20T12:00:00Z') / 1000;
	const prev = H + '\n2026-12-19 10:00:00+00:00,ok,up\n2026-12-19 13:00:00+00:00,ok,up\n';
	const cur = H + '\n2026-12-20 11:59:50+00:00,warn,down\n';
	const j = joinSamples(prev, cur, 86400, now);
	assert.equal(j.csv, H + '\n2026-12-19 13:00:00+00:00,ok,up\n2026-12-20 11:59:50+00:00,warn,down\n');
	assert.equal(j.other, null);
});

test('a file before with other columns is given apart', () => {
	const j = joinSamples('time,overall\n2026-12-19 13:00:00+00:00,ok\n', 'time,overall,x\n2026-12-20 11:59:50+00:00,ok,1\n', 86400, 0);
	assert.ok(j.other && j.csv.startsWith('time,overall,x'));
});

test('only the new file, or the new file still empty', () => {
	assert.equal(joinSamples('', 'time\n', 86400, 0).csv, 'time\n');
	assert.equal(joinSamples('time\nx\n', '', 86400, 0).csv, 'time\nx\n');
});

test('the timeline export says what was only a test', () => {
	const row = new Function('_', 'isoTime', 'eventText', 'journalText', fn('csvCell') + fn('uncounted') + fn('eventRow') + 'return eventRow;')((s) => s, () => 'T', () => 'a, b', () => '');
	const e = (x) => Object.assign({ ts: 1, lvl: 'err', area: 'wan', src: 'eth1', type: 'link_down', d: {} }, x);
	assert.equal(row(e({}), 'R'), 'T,err,R,wan,eth1,link_down,"a, b",');
	assert.equal(row(e({ m: 1, d: { fault: 'port' } }), 'R'), 'T,err,R,wan,eth1,link_down,"a, b",simulated');
	assert.equal(row(e({ m: 1, d: { fault: 'loop' } }), 'R'), 'T,err,R,wan,eth1,link_down,"a, b",port test');
	assert.equal(row(e({ m: 1, host: 'R2' }), 'R'), 'T,err,R2,wan,eth1,link_down,"a, b",maintenance');
});
