// Review round 28, the overview page (first half): texts and numbers that said
// what was not so. Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const RES = path.join(__dirname, '../../htdocs/luci-static/resources');
const src = fs.readFileSync(path.join(RES, 'view/isp-tester/overview.js'), 'utf8');

String.prototype.format = function() {
	let i = 0; const a = arguments;
	return this.replace(/%(0?\d*)(\.\d+)?([dsf%])/g, (m, w, p, c) => c === '%' ? '%' : String(a[i++]).padStart(+w || 0, '0'));
};

class N {
	constructor(tag, attr, kids) { this.tag = tag; this.attr = attr || {}; this.kids = [].concat(kids == null ? [] : kids); this.style = {}; this.nodeType = 1; }
	appendChild(k) { this.kids.push(k); }
	addEventListener() {}
	setAttribute() {}
	get firstChild() { return new N('svg'); }
}
global.Node = N;
global.window = { E: (t, a, k) => new N(t, a, k) };
global.document = { documentElement: { getAttribute: () => 'en' }, createElementNS: () => new N('line') };

const V = new Function('_', 'rpc', 'diagnose',
	src.replace(/^'require .*$/gm, '').replace(/^return view\.extend\([^]*$/m, 'return { eventText, reasonText, suppressHint, lineChart, reportTv };'))(
	(s) => s, { declare: () => () => Promise.resolve({}) }, {});

const T = 1765000000;
const ev = (type, d, more) => Object.assign({ ts: T, lvl: 'warn', area: 'wan', src: 'sfp', type, d }, more || {});

test('one lost ping of a reading with one ping is no "100% packet loss" on the card', () => {
	const r = { c: 'target_degraded', t: '192.0.2.1', loss: 100, why: 'loss' };
	assert.match(V.reasonText(Object.assign({ one: true, read_s: 30 }, r)), /1 ping lost .* 30 s/);
	assert.match(V.reasonText(Object.assign({}, r, { loss: 40 })), /40% packet loss/);
});

test('another SFP module: nobody saw the light come back', () => {
	for (const t of [ 'sfp_los_ok', 'sfp_rx_drop_ok', 'sfp_alarm_ok', 'sfp_gone_ok' ])
		assert.equal(V.eventText(ev(t, { dev: 'eth1', dur: 300, no_data: true })), 'SFP module on eth1: another module is watched now');
	assert.match(V.eventText(ev('sfp_los_ok', { dev: 'eth1', dur: 300, rx: -12.5 })), /Light is back after .*-12\.5 dBm/);
});

test('reports of other decoders are not "a port lost a channel"', () => {
	const stall = ev('port_stall', { port: 'lan2', ch: 'A', grp: '239.0.0.1' }, { area: 'iptv' });
	const foreign = (n) => ev('igmp_foreign', { port: 'wan', ch: 'B', grp: '239.0.0.2' }, { area: 'iptv', host: 'r2', ts: T + n });
	const h = V.suppressHint([ stall, foreign(1), foreign(2), foreign(3) ], { from: T - 10, to: T + 10 }, {}, 0);
	assert.deepEqual([ h.n, h.chs, h.ports, h.foreign, h.last ], [ 1, [ 'A' ], [ 'lan2' ], true, T + 3 ]);
});

const svg = (data, opts) => V.lineChart(data.map((v, i) => T + i * 60), [ { name: 'x', color: 'c', data } ], opts).kids[1].innerHTML;
const axis = (s) => [ ...s.matchAll(/text-anchor="end" opacity="0\.7">([^<]*)<\/text>/g) ].map((m) => m[1]).filter((x) => !/:/.test(x));

test('the axis of a chart names its lines right', () => {
	assert.deepEqual(axis(svg([ 0, 1, 0 ], { min_max: 1 })), [ '0', '1' ]);
	assert.deepEqual(axis(svg([ 0, 2, 0 ], { min_max: 1 })), [ '0', '1', '2' ]);
	assert.deepEqual(axis(svg([ 0, 10, 0 ], { min_max: 1 })), [ '0', '2', '4', '6', '8', '10' ]);
	assert.deepEqual(axis(svg([ 0, 0.5, 1 ], { min_max: 1, fmt: (v) => v.toFixed(1) })), [ '0.0', '0.2', '0.4', '0.6', '0.8', '1.0' ]);
	assert.deepEqual(axis(svg([ 0, 100, 0 ], { min_max: 100 })), [ '0', '25', '50', '75', '100' ]);
});

test('a ping between two lost ones is drawn', () => {
	const d = svg([ null, 12, null, null ], { min_max: 20 }).match(/<path d="([^"]*)"[^>]*>/);
	assert.match(d[1], /^M[\d. ]+h0$/);
	assert.match(d[0], /stroke-linecap="round"/);
});

test('report: a pause without a loss is not "lost packets"', () => {
	const evs = [ ev('ts_errors', { cc: 0, tei: 0, lost: 0, gap: 700 }), ev('ts_errors', { cc: 0, tei: 0, lost: 0, gap: 600 }), ev('ts_errors', { cc: 2, tei: 0, lost: 9, gap: 0 }) ];
	const rows = {};
	V.reportTv({ iptv: {} }, evs, (f) => evs.filter(f).length, String, (k, v) => { rows[k] = v; return ''; });
	assert.equal(rows['Lost packets in the stream (picture errors)'], '1× · pauses without a loss: 2×');
});
