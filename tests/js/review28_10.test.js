// Review round 28 (area 10): the probable cause and the settings page.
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
	return this.replace(/%(\.\d+)?[dsf%]/g, (m) => m === '%%' ? '%' : String(a[i++]));
};

const diagnose = new Function('baseclass', '_', read('isp_tester/diagnose.js'))({ extend: (o) => o }, (s) => s);

const T0 = 1764000000, H = 3600;
const ev = (dt, area, type, d, more) => Object.assign({ ts: T0 + dt, lvl: 'warn', area, src: '', type, d: d || {} }, more || {});
const run = (e, ctx) => diagnose.analyze(e, T0, T0 + H, Object.assign({ iptv_on: true, wan_device: 'eth1' }, ctx));
const codes = (r) => r.findings.map((f) => f.code);
const find = (r, c) => r.findings.find((f) => f.code === c);
const stall = (dt, d, more) => ev(dt, 'iptv', 'stream_stall', Object.assign({ up: 'gone', grp: '239.1.1.1' }, d), Object.assign({ lvl: 'err', src: 'stream' }, more));
const resume = (dt, d, more) => ev(dt, 'iptv', 'stream_resume', d, Object.assign({ src: 'stream' }, more));

test('a freeze in the second the one before ended has its own end', () => {
	/* 1: a channel change that took long; 2: the picture was there for a second and froze */
	const r = run([ stall(100), resume(120, { dur: 20, igmp: 'zap' }), stall(120), resume(150, { dur: 30, igmp: 'joined' }) ]);
	assert.equal(find(r, 'stall_zap').n, 1);
	assert.equal(r.stalls, 1);
	assert.ok(codes(r).includes('stall_upstream_joined'), codes(r).join());
});
