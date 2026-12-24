// The router's role on the overview (overview.js: apSkips, ansBlindText). Run: node --test tests/js/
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
const lib = new Function('_', fn('apSkips') + fn('ansBlindText') +
	'return { apSkips, ansBlindText };')((s) => s);

test('a part is not needed only on an access point, and only when not kept on', () => {
	assert.equal(lib.apSkips({ role: { role: 'ap', keep: [] } }, 'wan'), true);
	assert.equal(lib.apSkips({ role: { role: 'ap', keep: [ 'wan' ] } }, 'wan'), false);
	assert.equal(lib.apSkips({ role: { role: 'main', keep: [] } }, 'wan'), false);
	/* the state of an older collector */
	assert.equal(lib.apSkips({}, 'wan'), false);
	assert.equal(lib.apSkips(null, 'wan'), false);
});

test('why the answers are not counted', () => {
	assert.match(lib.ansBlindText('ap'), /access point/);
	assert.match(lib.ansBlindText('snooping'), /snooping is off/);
	assert.equal(lib.ansBlindText(null), null);
	assert.equal(lib.ansBlindText('router'), null);
});
