// Suggestions under the probable causes (overview.js suppressHint).
// Run: node --test tests/js/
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
const suppressHint = new Function(fn('suppressHint') + 'return suppressHint;')();

const T = 1765000000;
const W = { from: T - 86400, to: T + 3600 };
const CH = 'Channel HD (239.0.0.1)';
const portStall = (ts, port, host) => ({ ts, lvl: 'warn', area: 'iptv', src: port, type: 'port_stall', host,
	d: { port, ch: CH, grp: '239.0.0.1', others: [ 'lan1' ] } });
const foreign = (ts, host) => ({ ts, lvl: 'info', area: 'iptv', src: 'igmp', type: 'igmp_foreign', host,
	d: { grp: '239.0.0.1', ch: CH, port: 'wan' } });

test('regression: two decoders on one channel, one port loses it - a suggestion, not a warning', () => {
	const ev = [ portStall(T, 'lan2'), portStall(T + 600, 'lan2') ];
	const h = suppressHint(ev, W, { iptv: {} }, 0);
	assert.ok(h);
	assert.equal(h.n, 2);
	assert.deepEqual(h.ports, [ 'lan2' ]);
	assert.deepEqual(h.chs, [ CH ]);
	assert.equal(h.last, T + 600);
});

test('a foreign report on the second router uplink (received from it) is one too', () => {
	const h = suppressHint([ foreign(T, 'router-b') ], W, { iptv: {} }, 0);
	assert.ok(h && h.foreign);
	assert.deepEqual(h.ports, []);
});

test('closed: hidden until it happens again', () => {
	const ev = [ portStall(T, 'lan2') ];
	assert.equal(suppressHint(ev, W, { iptv: {} }, T + 10), null);
	ev.push(portStall(T + 900, 'lan2'));
	assert.ok(suppressHint(ev, W, { iptv: {} }, T + 10));
});

test('it names the ports of this router to choose', () => {
	const h = suppressHint([ portStall(T, 'lan2'), portStall(T + 60, 'lan1'), portStall(T + 90, 'lan3', 'router-b') ], W, { iptv: {} }, 0);
	assert.deepEqual(h.local, [ 'lan2', 'lan1' ]);
	assert.deepEqual(h.missing, [ 'lan2', 'lan1' ]);
	assert.deepEqual(h.ports, [ 'lan2', 'lan1', 'router-b:lan3' ]);
});

test('gone once the option is in effect on those ports, back while one is missing', () => {
	const ev = [ portStall(T, 'lan2'), portStall(T + 60, 'lan1') ];
	const st = (active) => ({ iptv: { tvport: { active } } });
	assert.equal(suppressHint(ev, W, st([ 'lan1', 'lan2' ]), 0), null);
	const h = suppressHint(ev, W, st([ 'lan2' ]), 0);
	assert.ok(h);
	assert.deepEqual(h.missing, [ 'lan1' ]);
	/* set but reset by the system (not mcast_router 2 now): not active */
	assert.ok(suppressHint(ev, W, st([]), 0));
});

test('only the second router\'s ports or reports: gone once any port here has it', () => {
	const ev = [ foreign(T, 'router-b'), portStall(T + 5, 'lan2', 'router-b') ];
	assert.ok(suppressHint(ev, W, { iptv: { tvport: { active: [] } } }, 0));
	assert.equal(suppressHint(ev, W, { iptv: { tvport: { active: [ 'lan2' ] } } }, 0), null);
});

test('nothing in the window, or only during maintenance: no suggestion', () => {
	assert.equal(suppressHint([ portStall(T - 90000, 'lan2') ], W, { iptv: {} }, 0), null);
	const m = portStall(T, 'lan2'); m.m = 1;
	assert.equal(suppressHint([ m ], W, { iptv: {} }, 0), null);
	assert.equal(suppressHint([], W, { iptv: {} }, 0), null);
});

test('a port of the second router is named with it', () => {
	assert.deepEqual(suppressHint([ portStall(T, 'lan2', 'router-b') ], W, null, 0).ports, [ 'router-b:lan2' ]);
});
