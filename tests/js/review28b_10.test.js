// Review round 28, second pass (area 10): the probable cause, faults together with freezes.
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

const lost = (dt, d) => ev(dt, 'iptv', 'ts_errors', Object.assign({ grp: '239.1.1.1', cc: 4, lost: 20, tei: 0, gap: 100, win: 10 }, d), { src: 'quality' });
const errs = (dt, src, more) => ev(dt, 'ports', 'errors', { dev: src, err: 5, crc: 5, from: T0 + dt - 30 }, Object.assign({ src }, more));

test('a pause of the stream is no lost packet', () => {
	const r = run([ lost(100, { cc: 0, lost: 0, gap: 700 }), lost(900, { cc: 0, lost: 0, gap: 600 }) ]);
	assert.deepEqual(codes(r), [ 'ts_pause' ]);
	assert.equal(r.isp, 0);
	assert.match(diagnose.findingText(r.findings[0]), /paused 2× \(for up to 700 ms\)/);
	/* entries with a loss, and of an older version without the fields: as before */
	assert.equal(find(run([ lost(100), lost(900, { cc: undefined, gap: undefined }), lost(1500, { cc: 0, tei: 2, gap: 700 }) ]), 'ts_errors').n, 3);
});

test('the step a short freeze leaves in the counters is the freeze, not a loss of its own', () => {
	const r = run([ stall(100, { who: 'q_noans' }), resume(104, { dur: 4 }), lost(108, { gap: 4000 }) ]);
	assert.deepEqual(codes(r), [ 'stall_no_report' ]);
	assert.equal(r.verdict, 'home');
	/* far more than a stop leaves, or at another time: a loss */
	assert.ok(codes(run([ stall(100, { who: 'q_noans' }), resume(104, { dur: 4 }), lost(108, { cc: 200 }) ])).includes('ts_errors'));
	assert.ok(codes(run([ stall(100, { who: 'q_noans' }), resume(104, { dur: 4 }), lost(400) ])).includes('ts_errors'));
});

test('packets lost while the port towards the ISP had errors are the cable\'s', () => {
	for (const ctx of [ { wan_ports: [ 'eth1' ] }, { wan_device: 'eth0', wan_ports: [ 'eth0' ], uplink: 'eth1' } ]) {
		const r = run([ errs(400, 'eth1'), lost(395) ], ctx);
		assert.ok(codes(r).includes('ts_line') && !codes(r).includes('ts_errors'), codes(r).join());
	}
	/* a home port's errors say nothing about what came in */
	assert.ok(codes(run([ errs(400, 'lan3'), lost(395) ], { wan_ports: [ 'eth1' ], uplink: 'eth1' })).includes('ts_errors'));
	assert.equal(diagnose.iptvPort({ iptv: { vlan: { upstream: 'eth1' }, device: 'VLAN 10', direction: 'rx' } }), 'eth1');
	assert.equal(diagnose.iptvPort({ iptv: { vlan: {}, device: 'VLAN 10', direction: 'rx' } }), null);
	assert.equal(diagnose.iptvPort({ iptv: { device: 'lan1', direction: 'tx' } }), null);
});

test('IPv6 trouble that came with a loss over IPv4 or a pulled cable is not counted apart', () => {
	const l4 = ev(100, 'wan', 'target_degraded', { loss: 20, far: { n: 1, lost: 1, lag: 0 } }, { src: 'gateway' }), l6 = ev(105, 'wan', 'target_degraded', { loss: 20, fam: 6 }, { src: '2001:db8::1' });
	assert.deepEqual(codes(run([ l4, l6 ])), [ 'gw_loss' ]);
	assert.deepEqual(codes(run([ l6 ])), [ 'v6_loss' ]);
	const v6 = [ l6, ev(110, 'wan', 'v6_down', {}, { src: 'ipv6' }), ev(120, 'wan', 'v6_pd_change', {}, { src: 'ipv6' }), ev(121, 'wan', 'v6_no_route', {}, { src: 'ipv6' }) ];
	const pull = [ ev(100, 'wan', 'link_down', { dev: 'eth1' }, { src: 'eth1' }), ev(115, 'wan', 'link_up', { dev: 'eth1' }, { src: 'eth1' }) ];
	assert.deepEqual(codes(run(pull.concat(v6))), [ 'wan_link' ]);
	assert.deepEqual(codes(run(v6)).sort(), [ 'v6_down', 'v6_no_ra', 'v6_prefix' ]);
});

test('DNS and freezes during an Internet outage belong to it', () => {
	const out = [ ev(100, 'wan', 'wan_down', {}, { lvl: 'err' }), ev(1000, 'wan', 'wan_up', { dur: 900 }) ];
	const dns = [ ev(500, 'wan', 'dns_fail', { pct: 100 }, { src: 'dns' }), ev(700, 'wan', 'dns_server_bad', {}, { src: '192.0.2.53' }) ];
	assert.deepEqual(codes(run(out.concat(dns))), [ 'wan_down' ]);
	assert.deepEqual(codes(run(dns)).sort(), [ 'dns_fail', 'dns_server' ]);
	assert.ok(codes(run(out.concat(stall(500), resume(510)))).includes('stall_with_wan'));
	assert.ok(codes(run(out.concat(stall(1500), resume(1510)))).includes('stall_upstream'));
});

test('one ping per reading: the outage is logged a reading after the freeze it came with', () => {
	const one = ev(125, 'wan', 'target_degraded', { loss: 100, one: true, read_s: 30 }, { src: 'gateway' });
	const e = [ stall(100), resume(300), one ];
	assert.ok(codes(run(e.concat(ev(155, 'wan', 'wan_down', {}, { lvl: 'err' })))).includes('stall_with_wan'));
	/* one lost ping alone is no Internet problem */
	assert.ok(codes(run(e)).includes('stall_upstream'));
});

test('the router\'s network chip hung or its card vanished: not the ISP', () => {
	const hang = ev(105, 'system', 'log', { kind: 'nic_timeout', n: 1, msg: 'transmit queue 0 timed out' }, { lvl: 'err' });
	let r = run([ hang, stall(100, { who: 'isp' }), resume(110), ev(130, 'wan', 'wan_down', {}, { lvl: 'err' }), ev(160, 'wan', 'wan_up', { dur: 30 }) ]);
	assert.deepEqual(codes(r).sort(), [ 'log_nic', 'stall_with_nic' ]);
	assert.equal(r.verdict, 'home');
	/* later: an outage and a freeze of their own */
	r = run([ hang, stall(900, { who: 'isp' }), resume(910), ev(1500, 'wan', 'wan_down', {}, { lvl: 'err' }) ]);
	assert.ok(codes(r).includes('stall_isp_proof') && codes(r).includes('wan_down'), codes(r).join());
	r = run([ stall(100), resume(110), ev(102, 'wan', 'dev_missing', {}, { src: 'eth1', lvl: 'err' }) ]);
	assert.equal(find(r, 'stall_with_port') && find(r, 'stall_with_port').args.devs, 'eth1', codes(r).join());
	assert.equal(r.isp, 0);
	/* the device of a dropped PPPoE session: the line, as before */
	assert.ok(codes(run([ stall(100), resume(110), ev(102, 'wan', 'dev_missing', {}, { src: 'pppoe-wan' }) ], { wan_device: 'pppoe-wan' })).includes('stall_with_wan'));
});

test('a channel this router stopped passing to the second router is counted once', () => {
	const e = (grp) => [ ev(100, 'iptv', 'port_stall', { port: 'lan4', grp: '239.1.1.1', others: [ 'lan2' ] }, { src: 'lan4' }),
		stall(102, { up: 'unknown', grp }, { host: 'B' }), resume(130, { igmp: 'joined' }, { host: 'B' }) ];
	assert.deepEqual(codes(run(e('239.1.1.1'))), [ 'port_stall' ]);
	/* another channel: lost on the way */
	assert.ok(codes(run(e('239.1.1.2'))).includes('stall_remote_only'));
});

test('"no IGMP query from the operator" is no cause of a freeze with its own port or proxy fault', () => {
	const ctx = { igmpq: { gen: 0, never: true, seen_for: 3600 } };
	const r = run([ stall(100), resume(104), errs(103, 'lan2') ], ctx);
	assert.ok(!codes(r).includes('isp_no_queries'), codes(r).join());
	assert.equal(r.verdict, 'home');
	assert.ok(codes(run([ stall(100), resume(104), errs(103, 'lan2'), stall(900), resume(904) ], ctx)).includes('isp_no_queries'));
});

test('dropped frames are not a bad cable, and one slower link is one fault', () => {
	const drop = ev(100, 'ports', 'drops', { dev: 'lan2', n: 50, room: 50 }, { src: 'lan2' });
	const r = run([ drop, errs(300, 'lan3') ]);
	assert.equal(find(r, 'port_errors').args.devs, 'lan3');
	assert.equal(find(r, 'port_drops').args.devs, 'lan2');
	const s = run([ ev(100, 'ports', 'speed_change', { from: 1000, to: 100 }, { src: 'lan2' }), ev(100, 'ports', 'speed_low', { speed: 100, expect: 1000 }, { src: 'lan2' }),
		ev(100, 'ports', 'speed_low', { speed: 100, expect: 1000 }, { src: 'lan3' }) ]);
	assert.equal(find(s, 'port_speed').n, 2);
});

test('an error message of the proxy does not take over a freeze proved at the ISP', () => {
	const log = ev(90, 'iptv', 'log', { kind: 'proxy_log', prog: 'igmpproxy', msg: 'error', n: 1 }, { src: 'proxy_log' });
	assert.ok(codes(run([ log, stall(100, { who: 'isp' }), resume(110) ])).includes('stall_isp_proof'));
	assert.ok(codes(run([ log, stall(100), resume(110) ])).includes('stall_with_proxy'));
	assert.ok(codes(run([ ev(90, 'iptv', 'proxy_down', { name: 'igmpproxy' }), stall(100, { who: 'isp' }), resume(110) ])).includes('stall_with_proxy'));
});
