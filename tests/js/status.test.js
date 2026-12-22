// The overview's answer from the router, times in the router's zone and small
// texts (overview.js, isp_tester/tz.js). Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const RES = path.join(__dirname, '../../htdocs/luci-static/resources');
const src = fs.readFileSync(path.join(RES, 'view/isp-tester/overview.js'), 'utf8');
function fn(name) {
	const m = src.match(new RegExp('^function ' + name + '\\([^]*?^}', 'm'));
	assert.ok(m, name + ' not found');
	return m[0];
}

test('no answer from rpcd is not "monitoring is turned off"', async () => {
	const answers = [ { enabled: true, state: { a: 1 }, mt: 5 }, {}, {}, {}, { enabled: true, same: true } ];
	const callStatus = new Function('callStatusRpc',
		'var LAST_ST = null, LAST_MT = 0, LAST_R = null, FAILED = 0;' + 'function setZone() {}' + fn('callStatus') + 'return callStatus;')(() => Promise.resolve(answers.shift()));
	assert.equal((await callStatus()).enabled, true);
	assert.deepEqual((await callStatus()).state, { a: 1 });   /* one missed: as it was */
	assert.equal((await callStatus()).enabled, true);
	const r = await callStatus();
	assert.ok(r.failed && r.enabled === true && !r.state);
	const b = await callStatus();
	assert.ok(!b.failed);
	assert.deepEqual(b.state, { a: 1 });
});

test('duplex "unknown" is not shown as a mode', () => {
	const f = new Function('_', fn('duplexNote') + 'return duplexNote;')((s) => s);
	assert.deepEqual([ f('unknown'), f('full'), f(null), f('half') ], [ '', '', '', ' half duplex' ]);
});

test('the days of the report reach as far as the timeline', () => {
	const f = new Function(fn('oldestEvent') + 'return oldestEvent;')();
	assert.equal(f([ { ts: 900 }, { ts: 100 }, { ts: 50, host: 'r2' }, { ts: 0 } ], 500), 100);
	assert.equal(f([], 500), 500);
});

const tz = new Function('baseclass', fs.readFileSync(path.join(RES, 'isp_tester/tz.js'), 'utf8'))({ extend: (o) => o });

test('times in the router\'s zone, whatever the browser\'s is', () => {
	const ts = Date.parse('2026-12-10T19:30:05Z') / 1000;
	assert.match(tz.format(ts, { name: 'Europe/Warsaw', off: 3600 }, 'pl-PL'), /20:30:05/);
	assert.match(tz.format(ts, { name: 'America/New_York', off: -18000 }, 'pl-PL'), /14:30:05/);
	/* a name the browser does not know: the offset */
	assert.match(tz.format(ts, { name: 'Nowhere/Land', off: 7200 }, 'pl-PL'), /21:30:05/);
	assert.ok(tz.format(ts, null, 'pl-PL'));
});
