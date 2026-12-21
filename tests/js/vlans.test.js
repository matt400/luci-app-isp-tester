// The VLAN scan table (vlans.js): every frame named once, frames without a
// tag that only keep the link are no VLAN. Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/view/isp-tester/vlans.js'), 'utf8');
String.prototype.format = function() {
	let i = 0;
	const a = arguments;
	return this.replace(/%[ds]/g, () => String(a[i++]));
};
const body = src.slice(src.indexOf('/* numbers and dates'), src.indexOf('return view.extend('));
const E = (tag, attr, kids) => Array.isArray(attr) || typeof attr === 'string' ? { tag, attr: {}, kids: attr } : { tag, attr, kids };
const tz = new Function('baseclass', fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/isp_tester/tz.js'), 'utf8'))({ extend: (o) => o });
const lib = new Function('_', 'E', 'tz', 'document', body + 'return { vlanKinds, vlanGuess, vlanTable, fmtBytes, fmtRate };')(
	(s) => s, E, tz, { documentElement: { getAttribute: () => 'en' } });
const V = (o) => Object.assign({ vid: null, frames: 0, bytes: 0, bcast: 0, mcast: 0, ipv4: 0, ipv6: 0, arp: 0, pppoe: 0, dhcp: 0, igmp: 0, iptv: 0, other: 0 }, o);

test('the kinds add up to the frames', () => {
	assert.equal(lib.vlanKinds(V({ vid: 20, frames: 21305, iptv: 21240, igmp: 4, ipv4: 21303, arp: 2 })),
		'multicast streams (21240), IGMP (4), other IPv4 (59), ARP (2)');
	assert.equal(lib.vlanKinds(V({ vid: 10, frames: 160, ipv4: 157, arp: 3 })), 'IPv4 (157), ARP (3)');
});

test('no tag: link control is named, not guessed as a VLAN', () => {
	const v = V({ frames: 5, other: 5, ctl: { lldp: 1, loop: 2 }, types: { '0x1234': 1 } });
	assert.equal(lib.vlanKinds(v), 'LLDP (1), loop detection (2), unknown type 0x1234 (1), other (1)');
	assert.match(lib.vlanGuess(v), /^not a VLAN/);
	/* an older helper: no names */
	assert.match(lib.vlanGuess(V({ frames: 2, other: 2 })), /^not a VLAN/);
	/* Internet without a tag is still found */
	assert.match(lib.vlanGuess(V({ frames: 101, ipv4: 100, other: 1 })), /^Internet/);
});

test('frames without a tag come last; small amounts are not 0', () => {
	const t = lib.vlanTable({ ts: 0, scan: { dev: 'eth1', seconds: 20, promisc: true, vlans: [ V({ frames: 2, bytes: 120, other: 2 }), V({ vid: 20, frames: 1, ipv4: 1 }) ] } });
	const rows = t.kids[0].kids.kids;
	assert.deepEqual(rows.slice(1).map((r) => r.kids[0].kids), [ '20', 'no tag' ]);
	assert.equal(lib.fmtBytes(120), '120 B');
	assert.equal(lib.fmtRate(0.048), '< 1 kbit/s');
	assert.equal(lib.fmtRate(0), '0 kbit/s');
});
