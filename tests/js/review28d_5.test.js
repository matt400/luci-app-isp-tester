// Review round 28, fourth pass (area 5): a decoder switched off, the stream stopped later.
// Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const RES = path.join(__dirname, '../../htdocs/luci-static/resources');
const read = (f) => fs.readFileSync(path.join(RES, f), 'utf8');

String.prototype.format = function() {
	let i = 0; const a = arguments;
	return this.replace(/%(0?\d*)(\.\d+)?([dsf%])/g, (m, w, p, c) => c === '%' ? '%' : String(a[i++]).padStart(+w || 0, '0'));
};
global.Node = class {};
global.window = { E: () => ({}), setTimeout: () => 0, addEventListener() {} };
global.document = { documentElement: { getAttribute: () => 'en' } };

const _ = (s) => s, ext = { extend: (o) => o };
const diagnose = new Function('baseclass', '_', read('isp_tester/diagnose.js'))(ext, _);

const T0 = 1764000000, H = 3600;
const off = (dt) => ({ ts: T0 + dt, lvl: 'info', area: 'iptv', src: 'Living room', type: 'decoder_off',
	d: { mac: 'aa:bb:cc:dd:ee:01', alone: true, igmp: 1, via: 'leave' } });
const stall = { ts: T0 + 120, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall',
	d: { up: 'gone', grp: '239.1.1.1', who: 'isp', ev: { rep: 30, gq: 32, on: 0, off: 0 } } };
/* the page's list is newest first */
const run = (e) => diagnose.analyze(e.slice().sort((a, b) => b.ts - a.ts), T0, T0 + H, { iptv_on: true, membership_interval: 260 });
const codes = (r) => r.findings.map((f) => f.code).join();

test('the decoder left its channel, the ISP stopped it 20 s later: the switch-off, no freeze by the ISP', () => {
	const r = run([ off(100), stall ]);
	assert.equal(r.stalls, 0, codes(r));
	assert.equal(codes(r), 'stall_decoder_off');
});

test('the ISP stopped the channel first, the decoder was switched off then: still the ISP', () => {
	assert.equal(codes(run([ stall, off(130) ])), 'stall_isp_proof');
});
