// "Always feed TV to these ports" on the settings page (settings.js:
// tvportMode, tvportAllowed, tvportCheck). Run: node --test tests/js/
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
const lib = new Function(fn('tvportMode') + fn('tvportAllowed') + fn('tvportCheck') +
	'return { tvportMode, tvportAllowed, tvportCheck };')();

/* the collector's state: VLAN ports, the uplink, IGMP snooping in the IPTV VLAN */
const state = (snooping, up) => ({ iptv: {
	vlan: { id: 387, bridge: 'br-iptv', upstream: up === undefined ? 'wan' : up, ports: [ 'wan', 'lan1', 'lan2' ] },
	querier: snooping === undefined ? undefined : { conf: { snooping } }
} });

test('snooping on, off, unknown', () => {
	assert.equal(lib.tvportMode(state(1)), 'on');
	assert.equal(lib.tvportMode(state(0)), 'off');
	assert.equal(lib.tvportMode(state()), 'unknown');
	assert.equal(lib.tvportMode({}), 'unknown');
	/* from the option's own status when the querier module has no view */
	assert.equal(lib.tvportMode({ iptv: { tvport: { snooping: 0 } } }), 'off');
});

test('snooping off: nothing can be added (the option is hidden), a saved port can be taken off', () => {
	const st = state(0);
	assert.deepEqual(lib.tvportCheck(st, 'off', [], [ 'lan1' ]), { c: 'snooping', dev: 'lan1' });
	assert.deepEqual(lib.tvportCheck(st, 'unknown', [], [ 'lan1' ]), { c: 'snooping', dev: 'lan1' });
	assert.equal(lib.tvportCheck(st, 'off', [ 'lan1', 'lan2' ], [ 'lan1' ]), null);
	assert.equal(lib.tvportCheck(st, 'off', [ 'lan1' ], []), null);
});

test('the uplink is never offered nor accepted', () => {
	const st = state(1);
	assert.equal(lib.tvportAllowed(st, 'wan'), false);
	assert.equal(lib.tvportAllowed(st, 'lan1'), true);
	assert.deepEqual(lib.tvportCheck(st, 'on', [], [ 'lan1', 'wan' ]), { c: 'uplink', dev: 'wan' });
	/* not even when it got into the config before */
	assert.deepEqual(lib.tvportCheck(st, 'on', [ 'wan' ], [ 'wan' ]), { c: 'uplink', dev: 'wan' });
	/* an uplink with another name */
	const st2 = state(1, 'eth1');
	st2.iptv.vlan.ports = [ 'eth1', 'lan1' ];
	assert.equal(lib.tvportAllowed(st2, 'eth1'), false);
	assert.deepEqual(lib.tvportCheck(st2, 'on', [], [ 'eth1' ]), { c: 'uplink', dev: 'eth1' });
});

test('uplink not known: no "wan" port; the bridge and ports out of the VLAN are not offered', () => {
	const st = state(1, null);
	assert.equal(lib.tvportAllowed(st, 'wan'), false);
	assert.deepEqual(lib.tvportCheck(st, 'on', [], [ 'wan' ]), { c: 'uplink', dev: 'wan' });
	assert.equal(lib.tvportAllowed(state(1), 'br-iptv'), false);
	assert.equal(lib.tvportAllowed(state(1), 'lan4'), false);
	assert.deepEqual(lib.tvportCheck(state(1), 'on', [], [ 'lan4' ]), { c: 'port', dev: 'lan4' });
	assert.equal(lib.tvportCheck(state(1), 'on', [], [ 'lan1', 'lan2' ]), null);
});
