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

test('not while igmpfix is in effect; shown while it is on but not in effect', () => {
	const ev = [ portStall(T, 'lan2') ];
	assert.equal(suppressHint(ev, W, { iptv: { igmpfix: { enabled: true, active: true } } }, 0), null);
	assert.ok(suppressHint(ev, W, { iptv: { igmpfix: { enabled: true, active: false, err: 'no_nft_bridge' } } }, 0));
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
