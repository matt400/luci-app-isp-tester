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

test('errors on a home port all day do not take over the freezes proved on the ISP\'s port', () => {
	const e = [];
	for (let i = 0; i < 3; i++) {
		e.push(ev(i * 600 + 10, 'ports', 'errors', { dev: 'lan3', err: 4, crc: 4 }, { src: 'lan3' }));
		e.push(ev(i * 600 + 12, 'iptv', 'errors', { dev: 'lan2', err: 4, crc: 4 }, { src: 'lan2' }));
		e.push(stall(i * 600 + 20, { who: 'isp' }));
	}
	const r = run(e);
	assert.equal(find(r, 'stall_isp_proof') && find(r, 'stall_isp_proof').n, 3, codes(r).join());
	assert.ok(!codes(r).includes('stall_with_port') && !codes(r).includes('stall_with_dev'), codes(r).join());
	/* not proved: the port, as before; and the port towards the ISP always */
	assert.ok(codes(run([ e[0], stall(20) ])).includes('stall_with_port'));
	const w = run([ ev(0, 'ports', 'errors', { dev: 'eth1', err: 4, crc: 4 }, { src: 'eth1' }), e[0], stall(20, { who: 'isp' }) ]);
	assert.equal(find(w, 'stall_with_port').args.devs, 'eth1');
});

const loss = (dt, src, d) => ev(dt, 'wan', 'target_degraded', Object.assign({ loss: 10 }, d), { src });
const trace = (dt, src, first_bad, bad_ip, more) => ev(dt, 'wan', 'trace', Object.assign({ trig: 'target_degraded', after: 4, first_bad, bad_ip,
	hops: [ { n: 1, ip: '192.0.2.1', loss: 0 }, { n: 2, ip: '198.51.100.1', loss: 0 }, { n: 3, ip: '203.0.113.9', loss: 50 } ] }, more), { src });

test('a path snapshot of a loss from the own traffic is not evidence against the ISP', () => {
	const full = { load: { max: 98, full: true, idle: false } };
	const r = run([ loss(100, 'gateway', full), loss(100, '203.0.113.9', full), trace(104, '203.0.113.9', 1, '192.0.2.1') ]);
	assert.ok(codes(r).includes('loss_full'));
	assert.ok(!codes(r).includes('trace_first_hop'), codes(r).join());
	assert.equal(r.verdict, 'home');
	/* a loss on a line that was not full: counted */
	assert.ok(codes(run([ loss(100, 'gateway'), loss(100, '203.0.113.9'), trace(104, '203.0.113.9', 1, '192.0.2.1') ])).includes('trace_first_hop'));
});

test('a path snapshot of the one server that lost pings blames that server only', () => {
	const one = (hop, ip) => run([ loss(100, '203.0.113.9'), trace(104, '203.0.113.9', hop, ip), loss(1000, '203.0.113.9'), trace(1004, '203.0.113.9', hop, ip) ]);
	for (const r of [ one(3, '203.0.113.9'), one(3, null) ]) {
		assert.ok(codes(r).includes('one_target'));
		assert.ok(!codes(r).includes('trace_hop'), codes(r).join());
		assert.equal(r.verdict, 'minor');
	}
	/* lost from a router on the way on: evidence */
	assert.ok(codes(one(2, '198.51.100.1')).includes('trace_hop'));
	/* a real outage later traced to the same host: evidence too */
	const r = run([ loss(100, '203.0.113.9'), ev(2000, 'wan', 'target_fail', { loss: 100 }, { src: 'gateway' }), ev(2000, 'wan', 'target_fail', { loss: 100 }, { src: '203.0.113.9' }),
		trace(2004, '203.0.113.9', 2, null, { trig: 'target_fail' }) ]);
	assert.ok(codes(r).includes('trace_hop'), codes(r).join());
});

test('a channel that did not start after a change is no freeze of undetermined cause', () => {
	const lost = ev(160, 'iptv', 'stream_lost', { dur: 60, zap: 1 });
	const r = run([ stall(100, { zap: 1, up: undefined }), lost ]);
	assert.deepEqual(codes(r), [ 'zap_no_start' ]);
	assert.equal(r.stalls, 0);
	/* nor "lost between the routers" when the second router says so */
	const b = run([ stall(100, { zap: 1, up: 'unknown' }, { host: 'B' }), resume(130, { dur: 30, igmp: 'joined' }, { host: 'B' }) ]);
	assert.ok(!codes(b).includes('stall_remote_only'), codes(b).join());
});

test('the TV switched on again within 2 minutes: its freeze counts', () => {
	const e = [ ev(0, 'iptv', 'stream_off', { avg: 8000 }, { lvl: 'info' }), ev(40, 'iptv', 'stream_start', { kbps: 8000 }, { lvl: 'info' }), stall(100, { who: 'isp' }) ];
	const r = run(e);
	assert.ok(codes(r).includes('stall_isp_proof'), codes(r).join());
	assert.ok(!codes(r).includes('stall_decoder_off'), codes(r).join());
});

test('errors on a decoder\'s port or between the routers are found without a freeze', () => {
	const r = run([ ev(100, 'iptv', 'errors', { dev: 'lan2', err: 9, crc: 9 }, { src: 'lan2' }), ev(200, 'wan', 'errors', { dev: 'eth1', err: 9, crc: 9 }, { src: 'eth1', host: 'B' }) ]);
	assert.equal(find(r, 'port_errors') && find(r, 'port_errors').args.devs, 'lan2, B:eth1');
	assert.equal(r.verdict, 'home');
	/* the port towards the ISP: the WAN's finding only */
	const w = run([ ev(100, 'iptv', 'errors', { dev: 'eth1', err: 9, crc: 9 }, { src: 'eth1' }) ]);
	assert.deepEqual(codes(w), [ 'wan_errors' ]);
});

test('IPv6 outages: the time is that of the ones counted', () => {
	const r = run([ ev(0, 'wan', 'wan_down'), ev(20, 'wan', 'wan_up', { dur: 20 }), ev(30, 'wan', 'v6_down'), ev(1230, 'wan', 'v6_up', { dur: 1200 }),
		ev(2000, 'wan', 'v6_down'), ev(2060, 'wan', 'v6_up', { dur: 60 }) ]);
	const f = find(r, 'v6_down');
	assert.deepEqual([ f.n, f.args.total, f.args.longest ], [ 1, 60, 60 ]);
});

test('one link drop while the router was busy is one problem', () => {
	const r = run([ ev(0, 'system', 'cpu_high'), ev(10, 'ports', 'link_down', { dev: 'eth1' }, { src: 'eth1', lvl: 'err' }),
		ev(20, 'ports', 'link_up', { dev: 'eth1', dur: 10 }, { src: 'eth1' }), ev(60, 'system', 'cpu_high_ok', { dur: 60 }, { lvl: 'info' }) ]);
	assert.equal(find(r, 'router_busy').n, 1);
});

test('a decoder restart seen by both routers is one', () => {
	const mac = 'aa:bb:cc:00:00:01', rs = (dt, d, more) => ev(dt, 'iptv', 'decoder_restart', Object.assign({ mac }, d), Object.assign({ lvl: 'info', src: mac }, more));
	const e = [ rs(100, { dur: 90, via: 'quiet' }), rs(130, { dur: 50, via: 'link' }, { host: 'B' }), rs(2000, { dur: 50, via: 'link' }, { host: 'B' }) ];
	assert.equal(find(run(e), 'decoder_restarts').n, 2);
	assert.equal(diagnose.oneRestart(e).length, 2);
});

test('settings: the data folder is saved without the spaces pasted around it', () => {
	const src = read('view/isp-tester/settings.js').replace(/^'require .*$/gm, '');
	const opts = {}, saved = {};
	const mk = () => ({ section: () => mk(), option(t, n) {
		const o = { value() {}, depends() {}, render() {} };
		opts[n] = opts[n] || o;
		return o;
	}, render: () => null });
	class Value {}
	Value.prototype.write = (id, v) => { saved[id] = v; };
	const doc = { documentElement: { getAttribute: () => 'en' } }, rpc = { declare: () => () => Promise.resolve({}) };
	const S = new Function('view', 'form', 'widgets', 'rpc', 'ui', 'uci', 'wizard', 'tz', 'document', '_', 'E', 'L', src)({ extend: (o) => o },
		{ Map: { extend: () => function() { return mk(); } }, Value }, {}, rpc, {}, { get: () => null }, {}, {}, doc, (s) => s, () => ({}), { toArray: (x) => [].concat(x || []) });
	S.render([ {}, {}, null, null ]);
	opts.data_dir.write('general', '/mnt/sda1 ');
	assert.equal(saved.general, '/mnt/sda1');
});
