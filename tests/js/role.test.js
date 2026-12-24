// Main router / access point on the settings page (settings.js: roleNow,
// apActive, apOff, apKeep, apView). Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/view/isp-tester/settings.js'), 'utf8');
function fn(name) {
	const m = src.match(new RegExp('^function ' + name + '\\([^]*?^}', 'm'));
	assert.ok(m, name + ' not found');
	return m[0];
}
const names = [ 'roleNow', 'apActive', 'apOff', 'apKeep', 'apView' ];
const lib = new Function(names.map(fn).join('\n') + 'return { ' + names.join(', ') + ' };')();
const PARTS = [ 'wan', 'dns', 'igmpq', 'querier', 'tvport' ];

test('only "ap" is an access point', () => {
	assert.equal(lib.roleNow('ap'), 'ap');
	for (const x of [ 'main', 'auto', '', null, undefined ]) assert.equal(lib.roleNow(x), 'main');
});

test('switched on or off, and the value that switches off', () => {
	assert.equal(lib.apActive('wan', '1'), true);
	assert.equal(lib.apActive('wan', '0'), false);
	assert.equal(lib.apActive('igmpq', null), false);
	assert.equal(lib.apActive('querier', 'backup'), true);
	assert.equal(lib.apActive('querier', 'router'), true);
	assert.equal(lib.apActive('querier', 'unmanaged'), false);
	assert.equal(lib.apActive('tvport', [ 'lan1' ]), true);
	assert.equal(lib.apActive('tvport', 'lan1 lan2'), true);
	for (const x of [ [], '', null, undefined ]) assert.equal(lib.apActive('tvport', x), false);
	for (const p of PARTS) assert.equal(lib.apActive(p, lib.apOff(p)), false, p);
});

test('ap_keep: put in once, taken out, the others stay', () => {
	const list = [ 'dns' ];
	assert.deepEqual(lib.apKeep(list, 'wan', true), [ 'dns', 'wan' ]);
	assert.deepEqual(lib.apKeep([ 'dns', 'wan', 'dns' ], 'wan', true), [ 'dns', 'wan' ]);
	assert.deepEqual(lib.apKeep(list, 'dns', false), []);
	assert.deepEqual(list, [ 'dns' ]);
});

test('main router: nothing is locked or said, whatever ap_keep holds', () => {
	for (const p of PARTS) assert.equal(lib.apView('main', [ p ], p, '1', '1', false), null);
});

test('access point: locked, with a note while it is on or waits for the save', () => {
	assert.deepEqual(lib.apView('ap', [], 'wan', '1', '1', false), { kept: false, grey: true, note: 'on' });
	assert.deepEqual(lib.apView('ap', [], 'wan', '0', '1', false), { kept: false, grey: true, note: 'pending' });
	assert.deepEqual(lib.apView('ap', [], 'wan', '0', '0', false), { kept: false, grey: true, note: null });
	assert.deepEqual(lib.apView('ap', [ 'dns' ], 'querier', 'off', 'backup', false), { kept: false, grey: true, note: 'pending' });
});

test('access point: unlocked by the user, or because a value in it is not valid', () => {
	assert.deepEqual(lib.apView('ap', [ 'wan' ], 'wan', '1', '1', false), { kept: true, grey: false, note: null });
	assert.deepEqual(lib.apView('ap', [], 'wan', '1', '1', true), { kept: false, grey: false, note: 'on' });
});

test('"Restore defaults" keeps the role and what was unlocked', () => {
	const keep = src.match(/sid: 'general'[^]*?keep: \[([^\]]*)\]/)[1];
	assert.match(keep, /'role'/);
	assert.match(keep, /'ap_keep'/);
});
