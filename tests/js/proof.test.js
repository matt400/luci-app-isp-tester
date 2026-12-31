// "Where are the packets lost?": every code of the router has its words, and the
// report keeps what was measured apart from what follows. Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '../..');
const read = (f) => fs.readFileSync(path.join(ROOT, f), 'utf8');
String.prototype.format = function() { let i = 0; const a = arguments; return this.replace(/%(0?\d*)(\.\d+)?([dsf%])/g, (m, w, p, c) => c === '%' ? '%' : String(a[i++])); };
const _ = (s) => s, stub = { declare: () => () => Promise.resolve({}) };
const proof = new Function('baseclass', 'rpc', 'fs', 'ui', 'dom', 'tz', 'outage', 'tv', 'sha256', '_', read('htdocs/luci-static/resources/isp_tester/proof.js'))(
	{ extend: (o) => o }, stub, {}, {}, {}, {}, { E: () => null }, { num: (v, d) => (+v).toFixed(d) }, {}, _);
const lib = read('root/usr/share/isp-tester/lib/proof.uc');

test('every refusal and every finding has its words', () => {
	const codes = new Set([ ...lib.matchAll(/push\(out, '(\w+)'\)/g), ...lib.matchAll(/return \[ '(\w+)' \]/g), ...lib.matchAll(/copy_end\('(\w+)'\)/g), ...lib.matchAll(/return '(\w+)';/g) ].map((m) => m[1]));
	[ 'before', 'between', 'unknown', 'off', 'stopped', 'isp' ].forEach((c) => codes.delete(c));
	assert.ok(codes.size >= 13, [ ...codes ].join());
	codes.forEach((c) => assert.ok(!/it failed/.test(proof.problem(c, 'lan4')[0]) || c === 'failed', c));
	// what can be put right says how, for the port chosen
	[ 'in_bridge', 'has_vlan', 'has_address', 'ipv6_on', 'may_send', 'is_down' ].forEach((c) => assert.match(proof.problem(c, 'lan4')[1], /lan4/, c));
	[ 'before', 'between', 'router', 'home', 'isp', 'mixed' ].forEach((k) => assert.notEqual(proof.side(k)[0], 'undetermined'));
	[ 'L', 'S', 'G', 'E', 'U' ].forEach((k) => assert.ok(proof.capWhy(k).length > 5));
});

test('the block the page gives is one the router accepts', () => {
	const cmd = proof.problem('may_send', 'lan4')[1];
	assert.match(cmd, /type filter hook egress device "lan4" priority 0; policy drop;/);
});

test('few findings are no conclusion, and a switch that cures it is no proof against the ISP', () => {
	assert.match(proof.sumText({ best: 'before', known: 2, few: 1 }), /too few/);
	assert.doesNotMatch(proof.sumText({ best: 'before', known: 12 }), /too few/);
	const d = (a, b, c, e) => ({ before: { days: a, freezes: b }, after: { days: c, freezes: e } });
	assert.match(proof.switchText(d(14, 28, 5, 0)), /no fault of the ISP/);
	assert.doesNotMatch(proof.switchText(d(14, 28, 5, 9)), /no fault/);
	assert.match(proof.switchText(d(14, 28, 0.2, 0)), /at least a day/);
});

const page = read('htdocs/luci-static/resources/view/isp-tester/overview.js');
const fn = (n) => page.match(new RegExp('^function ' + n + '\\([^]*?^}', 'm'))[0];
const rep = new Function('_', 'diagnose', 'fmtTime', 'fmtDur', 'num', 'proof', fn('reportFreezes') + fn('reportLimits') + fn('reportFiles') + 'return { reportFreezes, reportLimits, reportFiles };')(
	_, { wanPorts: () => [ 'eth1' ] }, (t) => 'T' + t, (s) => s + ' s', (v) => String(v), proof);
const x = (v) => String(v);

test('the report: one line for a freeze, "not measured" is never "fine"', () => {
	const st = { ports: { list: [ { dev: 'eth1', counters: { missing: [ 'crc_rx' ] } } ] } };
	const e = [ { ts: 100, d: { ch: 'One', up: 'gone', ev: { rep: 20, gq: 30 } }, nt: 1 }, { ts: 500, d: {}, nt: 0 }, { ts: 900, d: { up: 'flowing', ev: {} } } ];
	const h = rep.reportFreezes(st, e, [ { ts: 505, type: 'link_flap', src: 'eth1' } ], [ { id: 77, ts: 103, drops: 4 } ], (v) => v.ts === 100 ? 12 : null, x);
	const rows = h.split('<tr>').slice(2);
	assert.equal(rows.length, 3);
	assert.match(rows[0], /T100.*One.*12 s.*nothing arrived.*sent 20 s before.*not counted by this port.*77 \(incomplete\).*NTP/);
	assert.match(rows[1], /not known.*not known.*not measured.*the link dropped.*–.*not synchronized/);
	assert.match(rows[2], /went on arriving.*none seen.*not recorded/);
	assert.match(rep.reportFreezes({}, [ e[1] ], [], [], () => null, x), /not measured<\/td><td>not measured/);
	const cable = (own) => rep.reportFreezes(st, [ { ts: 1000, d: {} } ], own, [], () => null, x);
	assert.match(cable([ { ts: 1050, type: 'errors', src: 'eth1', d: { from: 990, crc: 900 } } ]), /damaged frames: 900/);
	assert.match(cable([ { ts: 950, type: 'link_down', src: 'eth1', d: {} } ]), /no link since T950/);
	assert.equal(rep.reportFreezes(st, [], [], [], null, x), '');
});

test('the report names its files with their sums, and what it cannot know', () => {
	const f = rep.reportFiles([ { name: 'a.csv', sum: 'ab12' } ], [ { id: 77, ts: 103 }, { id: 9, ts: 5 } ], { from: 50, to: 200 }, x);
	assert.ok(/a\.csv/.test(f) && /ab12/.test(f) && /77/.test(f) && !/no\. 9/.test(f) && /proves neither/.test(f));
	assert.equal(rep.reportFiles([], [], { from: 0, to: 1 }, x), '');
	assert.ok(rep.reportLimits(null, x).length > rep.reportLimits({}, x).length);
	assert.ok(page.indexOf("x(_('Conclusions'))") > page.indexOf('reportFreezes(st, r.counted'));
});

test('one click, one file: the checksum is a download of its own', () => {
	const js = read('htdocs/luci-static/resources/isp_tester/proof.js');
	assert.doesNotMatch(fn('downloadSum'), /\.sha256'/);
	assert.match(fn('downloadSum'), /proof\.sumButton\(name, sum\)/);
	const got = [];
	const make = new Function('E', '_', 'save', 'Blob', js.match(/^function sumButton\([^]*?^}/m)[0] + 'return sumButton;')(
		(tag, attr) => attr, _, (name, blob) => got.push(name, blob.parts[0]), function(parts) { this.parts = parts; });
	const b = make('a.csv', 'ab12');
	assert.deepEqual(got, []);
	b.click();
	assert.deepEqual(got, [ 'a.csv.sha256', 'ab12  a.csv\n' ]);
});
