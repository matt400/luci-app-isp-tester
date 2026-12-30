// The timeline cases of tests/cases/run.py: [ [ name, whose doing it was, whose
// the analysis says ] ]. isp | home | null (nobody's, or not known)
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const root = process.argv[2];
String.prototype.format = function() { let i = 0; const a = arguments; return this.replace(/%(\.\d+)?[dsf%]/g, (m) => m === '%%' ? '%' : String(a[i++])); };
global.outage = require(path.join(root, 'tests/js/outage-mod.js'));
const src = fs.readFileSync(path.join(root, 'htdocs/luci-static/resources/isp_tester/diagnose.js'), 'utf8');
const diagnose = new Function('baseclass', '_', src)({ extend: (o) => o }, (s) => s);

const A = '239.1.1.1', T0 = 1764000000, CTX = { wan_device: 'eth1', wan_ports: [ 'eth1' ], uplink: 'eth1', far_targets: 2, iptv_on: true, iptv_direction: 'rx' };
const ev = (dt, area, type, d, o) => Object.assign({ ts: T0 + dt, lvl: 'warn', area, src: '', type, d: d || {} }, o);
const AT = [ 300, 1700, 2500, 6100, 9000 ];            // (no steady distance between them)
const each = (f) => AT.map(f).flat();
const stall = (t, d) => ev(t, 'iptv', 'stream_stall', { grp: A, up: 'gone', ...d }, { lvl: 'err' });
const resume = (t, d) => ev(t, 'iptv', 'stream_resume', { grp: A, dur: 6, ...d });
const gw = (t, far) => ev(t, 'wan', 'target_degraded', { loss: 25, far }, { src: 'gateway' });
const loss = (t, d) => ev(t, 'iptv', 'ts_errors', { grp: A, cc: 20, lost: 90, tei: 0, gap: 0, win: 2, at: [ T0 + t + 0.4 ], ...d }, { src: 'quality' });

const CASES = [
	[ 'the gateway limits its answers to pings', null, each((t) => gw(t, { n: 2, lost: 0, lag: 0 })) ],
	[ 'the line loses, all of it', 'isp', each((t) => [ gw(t, { n: 2, lost: 2, lag: 0 }), ev(t + 1, 'wan', 'target_degraded', { loss: 25 }, { src: '192.0.2.8' }), ev(t + 1, 'wan', 'target_degraded', { loss: 25 }, { src: '192.0.2.9' }) ]) ],
	[ 'freezes with no trace of a reason', null, each((t) => [ stall(t), resume(t + 6) ]) ],
	[ 'the ISP stops every channel although all are asked for', 'isp', each((t) => [ stall(t, { who: 'isp_all', ev: { rep: 20, gq: 25 } }), resume(t + 6, { igmp: 'joined' }) ]) ],
	[ 'a channel change', null, each((t) => [ stall(t, { who: 'left' }), resume(t + 3, { igmp: 'zap' }) ]) ],
	[ 'the only decoder is switched off', null, each((t) => [ stall(t), ev(t + 5, 'iptv', 'decoder_off', { alone: true }, { src: 'TV', lvl: 'info' }) ]) ],
	[ 'two decoders on one channel, the router feeds one port no more', 'home', each((t) => [ ev(t, 'iptv', 'port_stall', { port: 'lan2', grp: A, others: [ 'lan1' ] }, { src: 'lan2', lvl: 'err' }) ]) ],
	[ 'the plug on the ISP\'s port is loose', 'edge', each((t) => [ ev(t, 'wan', 'link_flap', { dev: 'eth1' }, { src: 'eth1', lvl: 'err' }), stall(t, { who: 'link', link: 'eth1' }), resume(t + 6) ]) ],
	[ 'packets lost with CRC errors of the ISP\'s port', 'edge', each((t) => [ loss(t), ev(t + 6, 'wan', 'errors', { dev: 'eth1', crc: 9, from: T0 + t - 4 }, { src: 'eth1' }) ]) ],
	[ 'packets lost, the port had an error a minute before', 'isp', each((t) => [ loss(t), stall(t + 900, { who: 'isp', ev: { rep: 20, gq: 25 } }), ev(t - 12, 'ports', 'errors', { dev: 'eth1', crc: 1, from: T0 + t - 22 }, { src: 'lan9', lvl: 'info' }) ]) ],
	[ 'lost inside the router', 'home', each((t) => ev(t, 'iptv', 'out_loss', { port: 'lan1', grp: A, n: 7, times: 1 }, { src: 'lan1' })) ],
	[ 'a port at home drops its link', 'home', each((t) => ev(t, 'ports', 'link_flap', { dev: 'lan2' }, { src: 'lan2', lvl: 'err' })) ]
];
console.log(JSON.stringify(CASES.map(([ name, truth, l ]) => {
	const r = diagnose.analyze(l.sort((a, b) => a.ts - b.ts), T0, T0 + 4 * 3600, CTX);
	// (the line itself, "edge": between the two, so "mixed" or home is right, the ISP is not)
	const got = r.verdict === 'mixed' ? 'edge' : r.verdict === 'isp' || r.verdict === 'home' ? r.verdict : null;
	return [ name, truth, truth === 'edge' && got === 'home' ? 'edge' : got ];
})));
