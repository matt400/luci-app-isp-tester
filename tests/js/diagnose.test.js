// Tests of the probable-cause analysis (htdocs/.../isp_tester/diagnose.js).
// Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const SRC = path.join(__dirname, '../../htdocs/luci-static/resources/isp_tester/diagnose.js');
const src = fs.readFileSync(SRC, 'utf8');

/* LuCI's sprintf-like String.format, enough for %d / %s / %.Nf */
if (!String.prototype.format)
	String.prototype.format = function() {
		let i = 0; const a = arguments;
		return this.replace(/%(\.\d+)?[dsf%]/g, (m) => m === '%%' ? '%' : String(a[i++]));
	};

/* the file is a LuCI module: 'require' lines and a top-level return */
/* (its own 'require': the words for the cause of an outage) */
global.outage = require('./outage-mod.js');
const diagnose = new Function('baseclass', '_', src)({ extend: (o) => o }, (s) => s);

const T0 = 1764000000;   /* any fixed time */
const H = 3600;

function ev(dt, area, type, extra) {
	return Object.assign({ ts: T0 + dt, lvl: 'warn', area, src: '', type, d: {} }, extra || {});
}

function codes(r) { return r.findings.map((f) => f.code); }

test('no events: nothing to blame', () => {
	const r = diagnose.analyze([], T0, T0 + H, {});
	assert.equal(r.verdict, 'none');
	assert.equal(r.problems, 0);
	assert.deepEqual(r.findings, []);
});

test('repeated loss at the ISP gateway points at the ISP', () => {
	const e = [];
	for (let i = 0; i < 6; i++)
		e.push(ev(i * 300, 'wan', 'target_degraded', { src: 'gateway', d: { loss: 20, far: { n: 2, lost: 1, lag: 0 } } }));
	const r = diagnose.analyze(e, T0, T0 + H, { wan_device: 'wan' });
	assert.equal(r.verdict, 'isp');
	assert.ok(codes(r).includes('gw_loss'), codes(r).join());
});

test('the gateway limits its answers to pings: nobody\'s fault', () => {
	const gw = (far, i, d) => ev(i * 300, 'wan', 'target_degraded', { src: 'gateway', d: { loss: 25, ...d, ...(far ? { far } : {}) } });
	const run = (l, ctx) => { const r = diagnose.analyze(l, T0, T0 + H, { wan_device: 'wan', ...ctx }); return [ r.verdict, r.isp, codes(r) ]; };
	const four = (far, d) => [ 0, 1, 2, 3 ].map((i) => gw(far, i, d));
	assert.deepEqual(run(four({ n: 2, lost: 0, lag: 0 })), [ 'minor', 0, [ 'gw_alone' ] ]);
	assert.deepEqual(run(four({ n: 2, lost: 2, lag: 0 })).slice(0, 2), [ 'isp', 8 ]);
	assert.deepEqual(run(four({ n: 0, lost: 0, lag: 0 })), [ 'minor', 0, [ 'gw_open' ] ]);
	/* late answers alike; a far target that lags proves no loss */
	assert.deepEqual(run(four({ n: 2, lost: 0, lag: 0 }, { loss: 0, rtt: 300 }))[2], [ 'gw_alone' ]);
	assert.deepEqual(run(four({ n: 2, lost: 0, lag: 1 }, { loss: 0, rtt: 300 }))[2], [ 'gw_latency' ]);
	assert.deepEqual(run(four({ n: 2, lost: 0, lag: 1 }))[2], [ 'gw_alone' ]);
	/* entries from before: by the ones next to them, and what is measured now */
	assert.deepEqual(run(four(null), { far_targets: 2 })[2], [ 'gw_alone' ]);
	assert.deepEqual(run(four(null))[2], [ 'gw_open' ]);
	assert.ok(run([ gw(null, 0), ev(2, 'wan', 'target_degraded', { src: '192.0.2.8', d: { loss: 20 } }) ], { far_targets: 1 })[2].includes('gw_loss'));
});

test('how sure: the kind of evidence counts, not how often one clue came', () => {
	const st = (i, d) => ev([ 0, 500, 1900, 2350, 5000 ][i], 'iptv', 'stream_stall', { lvl: 'err', d: { grp: '239.1.1.1', up: 'gone', ...d } });
	const gw = (i) => ev(i * 300 + 20, 'wan', 'target_degraded', { src: 'gateway', d: { loss: 25, far: { n: 2, lost: 1, lag: 0 } } });
	const ts = (i) => ev(i * 300 + 150, 'iptv', 'ts_errors', { src: 'quality', d: { grp: '239.1.1.1', cc: 9, lost: 40, win: 10 } });
	const run = (l) => diagnose.analyze(l, T0, T0 + 4 * H, { wan_device: 'wan', iptv_on: true, iptv_direction: 'rx' });
	const ten = [ ...Array(10).keys() ];
	assert.equal(run(ten.map(gw)).confidence, 'medium', 'one clue ten times');
	assert.equal(run(ten.map(gw).concat(ten.map(ts))).confidence, 'high', 'two kinds');
	assert.equal(run(ten.slice(0, 5).map((i) => st(i, { who: 'isp_all' }))).confidence, 'high', 'shown on the port');
	/* five freezes and no IGMP message: held against nobody */
	const r = run(ten.slice(0, 5).map((i) => st(i, {})));
	assert.deepEqual([ r.verdict, r.isp, r.proof ], [ 'minor', 0, { direct: 0, clue: 0, open: 5 } ]);
	const m = run([ st(0, { who: 'isp' }), st(1, { who: 'q_unsure' }), st(2, {}), st(3, { who: 'link', link: 'eth1' }) ]);
	assert.deepEqual(m.proof, { direct: 2, clue: 0, open: 2 });
	/* on both sides: never sure whose */
	const mix = run(ten.map((i) => ev(i * 500 + 40, 'ports', 'link_flap', { src: 'lan2' })).concat(ten.map((i) => ev(i * 500 + 45, 'ports', 'speed_low', { src: 'lan2' })), ten.map(gw), ten.map(ts)));
	assert.equal(mix.verdict, 'mixed');
	assert.notEqual(mix.confidence, 'high');
});

test('LAN port flapping points at the home side', () => {
	const e = [];
	for (let i = 0; i < 5; i++)
		e.push(ev(i * 400, 'ports', 'link_flap', { src: 'lan2' }));
	const r = diagnose.analyze(e, T0, T0 + H, { wan_device: 'wan' });
	assert.equal(r.verdict, 'home');
	assert.ok(codes(r).includes('port_link'));
});

test('a port that may be unplugged (info level) is not a fault', () => {
	const e = [ ev(10, 'ports', 'link_down', { src: 'lan2', lvl: 'info' }) ];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.ok(!codes(r).includes('port_link'));
});

test('events logged during maintenance are left out', () => {
	const e = [];
	for (let i = 0; i < 6; i++)
		e.push(ev(i * 300, 'wan', 'target_degraded', { src: 'gateway', d: { loss: 50 }, m: 1 }));
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.equal(r.verdict, 'none');
});

test('events outside the window are left out', () => {
	const e = [ ev(-2 * H, 'wan', 'wan_down'), ev(3 * H, 'wan', 'wan_down') ];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.equal(r.problems, 0);
});

test('the end of a problem is not a problem of its own', () => {
	const e = [ ev(0, 'wan', 'wan_down'), ev(60, 'wan', 'wan_up') ];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.equal(r.problems, 1);
});

test('the second router\'s events are not counted twice for the stream', () => {
	const mine = ev(100, 'iptv', 'stream_stall', { d: { grp: '239.1.1.1', len: 5 } });
	const theirs = Object.assign({}, mine, { host: 'second' });
	const one = diagnose.analyze([ mine ], T0, T0 + H, {});
	const both = diagnose.analyze([ mine, theirs ], T0, T0 + H, {});
	assert.equal(both.stalls, one.stalls);
});

test('the verdict is the same whatever order the events come in', () => {
	const e = [
		ev(0, 'wan', 'target_degraded', { src: 'gateway', d: { loss: 30 } }),
		ev(500, 'ports', 'link_flap', { src: 'lan1' }),
		ev(900, 'wan', 'wan_down'),
		ev(960, 'wan', 'wan_up'),
		ev(1200, 'iptv', 'ts_errors', { d: { cc: 4 } })
	];
	const a = diagnose.analyze(e, T0, T0 + H, {});
	const b = diagnose.analyze(e.slice().reverse(), T0, T0 + H, {});
	assert.equal(a.verdict, b.verdict);
	assert.deepEqual(codes(a).sort(), codes(b).sort());
});

test('every finding the analysis can produce has its own text', () => {
	/* the codes given to add(side, weight, CODE, ...) */
	const found = new Set();
	for (const call of src.matchAll(/\badd\(([^,]+),\s*[0-9.]+,\s*([^,]+),/g))
		for (const m of call[2].matchAll(/'([a-z][a-z0-9_]+)'/g)) found.add(m[1]);
	assert.ok(found.size > 20, 'found only ' + found.size + ' codes');
	const missing = [ ...found ].filter((c) => diagnose.findingText({ code: c, n: 1, args: {} }) === c);
	assert.deepEqual(missing, []);
});

test('a short burst right after the stream ended with nobody subscribed is not an ISP freeze', () => {
	const e = [
		ev(0, 'iptv', 'stream_start', { lvl: 'info', d: { kbps: 2600 } }),
		ev(43, 'iptv', 'stream_off', { lvl: 'info', d: { avg: 1500 } }),
		ev(90, 'iptv', 'stream_start', { lvl: 'info', d: { kbps: 788 } }),
		ev(103, 'iptv', 'stream_stall', { lvl: 'err', d: { kbps: 9, avg: 1500, groups: 3 } }),
		ev(163, 'iptv', 'stream_lost', { d: { dur: 60, groups: 3 } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.ok(!codes(r).some((c) => /^stall_upstream/.test(c)), codes(r).join());
});

test('a freeze after the decoder came back is still counted', () => {
	const e = [
		ev(43, 'iptv', 'stream_off', { lvl: 'info', d: { avg: 1500 } }),
		ev(60, 'iptv', 'decoder_on', { lvl: 'info', src: 'aa:bb:cc:dd:ee:ff', d: { dur: 17 } }),
		ev(103, 'iptv', 'stream_stall', { lvl: 'err', d: { kbps: 9, avg: 11400, groups: 3, up: 'gone' } }),
		ev(163, 'iptv', 'stream_lost', { d: { dur: 60, groups: 3 } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.ok(codes(r).some((c) => /^stall_upstream/.test(c)), codes(r).join());
});

test('a freeze the ISP had heard no report about for too long is the home side', () => {
	const e = [
		ev(0, 'iptv', 'stream_start', { lvl: 'info', d: { kbps: 11400, grp: '239.1.1.1' } }),
		ev(600, 'iptv', 'stream_stall', { lvl: 'err', d: { kbps: 9, avg: 11400, grp: '239.1.1.1', rep_ago: 300, limit: 260 } }),
		ev(630, 'iptv', 'stream_resume', { d: { dur: 30, grp: '239.1.1.1' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.ok(codes(r).includes('stall_no_report'), codes(r).join());
});

test('a freeze after an unanswered query about its channel is the home side', () => {
	const e = [
		ev(0, 'iptv', 'stream_start', { lvl: 'info', d: { kbps: 11400, grp: '239.1.1.1' } }),
		ev(400, 'iptv', 'igmp_noanswer', { d: { grp: '239.1.1.1', limit: 260, n: 1 } }),
		ev(600, 'iptv', 'stream_stall', { lvl: 'err', d: { kbps: 9, avg: 11400, grp: '239.1.1.1' } }),
		ev(630, 'iptv', 'stream_resume', { d: { dur: 30, grp: '239.1.1.1' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.ok(codes(r).includes('stall_no_report'), codes(r).join());
});

test('a report sent in time keeps the freeze where it was', () => {
	const e = [
		ev(600, 'iptv', 'stream_stall', { lvl: 'err', d: { kbps: 9, avg: 11400, grp: '239.1.1.1', rep_ago: 80, limit: 260 } }),
		ev(630, 'iptv', 'stream_resume', { d: { dur: 30, grp: '239.1.1.1' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.ok(!codes(r).includes('stall_no_report'), codes(r).join());
});

for (const [ up, code ] of [ [ 'unknown', 'stall_undetermined' ], [ undefined, 'stall_undetermined' ], [ 'flowing', 'stall_router' ], [ 'gone', 'stall_upstream' ] ])
	test(`a freeze with the uplink ${up || 'not recorded'}: ${code}`, () => {
		const e = [
			ev(600, 'iptv', 'stream_stall', { lvl: 'err', d: { kbps: 9, avg: 11400, grp: '239.1.1.1', up } }),
			ev(630, 'iptv', 'stream_resume', { d: { dur: 30, grp: '239.1.1.1' } })
		];
		const c = codes(diagnose.analyze(e, T0, T0 + H, { iptv_on: true }));
		assert.ok(c.includes(code), c.join());
		assert.equal(c.some((x) => /^stall_upstream/.test(x)), up === 'gone', c.join());
	});

/* "the ISP stopped sending" only when a report had gone out: real case, both
 * decoders' entries expired here and the ISP stopped 52 s later */
test('channel gone on the uplink after no home port had it: the router, not the ISP', () => {
	const e = [
		ev(600, 'iptv', 'stream_stall', { lvl: 'err', d: { kbps: 9, avg: 11400, grp: '239.1.1.1', up: 'gone', nohome: 52 } }),
		ev(660, 'iptv', 'stream_resume', { d: { dur: 60, grp: '239.1.1.1' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.ok(codes(r).includes('stall_no_report'), codes(r).join());
	assert.ok(!codes(r).some((c) => /^stall_upstream/.test(c)), codes(r).join());
	assert.notEqual(r.verdict, 'isp');
});

test('channel gone on the uplink while a home port still had it: the ISP', () => {
	const e = [
		ev(600, 'iptv', 'stream_stall', { lvl: 'err', d: { kbps: 9, avg: 11400, grp: '239.1.1.1', up: 'gone' } }),
		ev(660, 'iptv', 'stream_resume', { d: { dur: 60, grp: '239.1.1.1' } })
	];
	const c = codes(diagnose.analyze(e, T0, T0 + H, { iptv_on: true }));
	assert.ok(c.some((x) => /^stall_upstream/.test(x)), c.join());
	assert.ok(!c.includes('stall_no_report'), c.join());
});

/* ---- restarts are not outages (real log: router B restarted, then A) */
test('what was logged while the router started counts for nothing', () => {
	const e = [ ev(0, 'system', 'router_reboot', { d: { boot: T0 - 30, last: T0 - 300 } }) ];
	for (let i = 0; i < 4; i++) {
		e.push(ev(10 + i * 30, 'wan', 'wan_down', { lvl: 'info', d: { boot: 1 } }));
		e.push(ev(20 + i * 30, 'wan', 'wan_up', { lvl: 'info', d: { boot: 1, dur: 10 } }));
		e.push(ev(12 + i * 30, 'wan', 'target_fail', { src: 'gateway', lvl: 'info', d: { boot: 1, loss: 100 } }));
	}
	e.push(ev(5, 'ports', 'link_down', { src: 'lan1', lvl: 'info', d: { dev: 'lan1', boot: 1 } }));
	const r = diagnose.analyze(e, T0 - 60, T0 + H, {});
	assert.ok(codes(r).indexOf('wan_down') < 0, 'no "Internet down N× while the WAN link stayed up"');
	assert.ok(codes(r).indexOf('gw_loss') < 0);
	assert.ok(codes(r).indexOf('router_reboot') >= 0, 'the restart itself is counted once');
	assert.equal(r.findings.filter((f) => f.code === 'router_reboot')[0].n, 1);
});

test('the same outage after the start is one', () => {
	const e = [ ev(0, 'wan', 'wan_down'), ev(60, 'wan', 'wan_up', { d: { dur: 60 } }) ];
	assert.ok(codes(diagnose.analyze(e, T0 - 60, T0 + H, {})).indexOf('wan_down') >= 0);
});

test('a second router that restarted is no lost peer', () => {
	const e = [ ev(0, 'system', 'peer_lost', { src: 'router-b', lvl: 'info', d: { peer: 'router-b' } }) ];
	assert.ok(codes(diagnose.analyze(e, T0 - 60, T0 + H, {})).indexOf('peer_lost') < 0);
});

/* ---- "no IGMP report went to the ISP in X days": not evidence */
test('a freeze whose "no report" lasted far longer than the ISP keeps a channel is no report problem', () => {
	const mk = (ago) => [ ev(0, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone', limit: 260, rep_ago: ago, no_rep: 1 } }) ];
	assert.ok(codes(diagnose.analyze(mk(400), T0 - 60, T0 + H, {})).indexOf('stall_no_report') >= 0);
	assert.ok(codes(diagnose.analyze(mk(5 * 86400), T0 - 60, T0 + H, {})).indexOf('stall_no_report') < 0);
});

/* the IGMP journal's verdict on a freeze (collector: stall_ev) */
test('freezes proven on the ISP port count against the ISP', () => {
	const e = [];
	for (let i = 0; i < 3; i++)
		e.push(ev(i * 900, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone', who: i ? 'isp' : 'isp_all', ch: 'X', grp: '239.9.0.1' } }));
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	const f = r.findings.find((x) => x.code === 'stall_isp_proof');
	assert.ok(f, codes(r).join());
	assert.equal(f.n, 3);
	assert.equal(f.args.all, 1);
	assert.equal(r.verdict, 'isp');
});

test('a freeze where a decoder left the channel is a channel change', () => {
	const e = [ ev(10, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone', who: 'left', grp: '239.9.0.1' } }) ];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.ok(codes(r).includes('stall_zap'), codes(r).join());
	assert.ok(!codes(r).some((c) => /^stall_(upstream|isp)/.test(c)), codes(r).join());
});

test('the ISP asked about the channel and nothing answered: home side', () => {
	const e = [ ev(10, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone', who: 'q_noans', grp: '239.9.0.1' } }) ];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.ok(codes(r).includes('stall_no_report'), codes(r).join());
});

test('the second router\'s freeze judged by the main one is counted once', () => {
	const d = { up: 'gone', who: 'isp', grp: '239.9.0.1' };
	const e = [ ev(10, 'iptv', 'stream_stall', { lvl: 'err', d }),
		ev(11, 'iptv', 'stream_stall', { lvl: 'err', host: 'R2', d: { up: 'unknown', mw: 'isp', grp: '239.9.0.1' } }) ];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.equal(r.findings.find((x) => x.code === 'stall_isp_proof').args.total, 1);
});

test('a freeze with pause frames on the decoder port is the home side', () => {
	const e = [
		ev(100, 'iptv', 'port_pause', { lvl: 'info', src: 'lan2', d: { dev: 'lan2', rx: 40, tx: 0 } }),
		ev(110, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.ok(codes(r).includes('stall_with_pause'), codes(r).join());
	assert.ok(!codes(r).some((c) => /^stall_upstream/.test(c)), codes(r).join());
	assert.equal(r.findings.find((f) => f.code === 'stall_with_pause').side, 'home');
});

test('a freeze proved to be the ISP stays so with pause frames or a full port at home', () => {
	const e = [
		ev(100, 'iptv', 'port_pause', { lvl: 'info', src: 'lan2', d: { dev: 'lan2', rx: 40, tx: 0 } }),
		ev(105, 'iptv', 'port_full', { lvl: 'info', src: 'lan2', d: { dev: 'lan2', pct: 98, speed: 100 } }),
		ev(110, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone', who: 'isp', grp: '239.9.0.1' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true });
	assert.ok(codes(r).includes('stall_isp_proof'), codes(r).join());
	assert.ok(!codes(r).includes('stall_with_pause') && !codes(r).includes('stall_port_full'), codes(r).join());
});

test('pause frames on the port towards the ISP are not the home network', () => {
	const e = [
		ev(100, 'iptv', 'port_pause', { lvl: 'info', src: 'wan', d: { dev: 'wan', rx: 40, tx: 0, up: 1 } }),
		ev(110, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.ok(!codes(r).includes('stall_with_pause'), codes(r).join());
});

test('the ISP asked and was answered: probably the ISP, one left and another watched: the ISP, unsure: nobody', () => {
	const e = [ 'isp_q', 'zap_q', 'q_unsure' ].map((who, i) => ev(i * 900, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone', who, grp: '239.9.0.1' } }));
	const r = diagnose.analyze(e, T0, T0 + H, { iptv_on: true }), side = (c) => (r.findings.find((x) => x.code === c) || {}).side;
	assert.deepEqual([ side('stall_isp_q'), side('stall_zap_q'), side('stall_q_unsure') ], [ 'isp', 'isp', 'info' ], codes(r).join());
	assert.ok(!codes(r).includes('stall_isp_proof'));
});

test('a single lost packet (info) is nobody\'s fault', () => {
	const e = (lvl) => [ ev(10, 'iptv', 'ts_errors', { lvl, src: 'quality', d: { grp: '239.9.0.1', cc: 1, lost: 1, tei: 0, gap: 0, win: 10 } }) ];
	assert.ok(!codes(diagnose.analyze(e('info'), T0, T0 + H, { iptv_on: true })).includes('ts_errors'));
	assert.ok(codes(diagnose.analyze(e('warn'), T0, T0 + H, { iptv_on: true })).includes('ts_errors'));
});

test('pause frames alone (no freeze) are context, no weight', () => {
	const e = [ ev(100, 'ports', 'port_pause', { lvl: 'info', src: 'lan3', d: { dev: 'lan3', rx: 5, tx: 0 } }) ];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	const f = r.findings.find((x) => x.code === 'port_pause');
	assert.ok(f && f.side === 'info', codes(r).join());
});

test('a freeze while the decoder port was full is the home side', () => {
	const e = [
		ev(100, 'iptv', 'port_full', { lvl: 'info', src: 'lan2', d: { dev: 'lan2', pct: 98, speed: 100, peak: 1 } }),
		ev(105, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	const f = r.findings.find((x) => x.code === 'stall_port_full');
	assert.ok(f && f.side === 'home', codes(r).join());
});

test('a full port at night without a freeze is no fault', () => {
	const e = [ ev(100, 'iptv', 'port_full', { lvl: 'info', src: 'lan2', d: { dev: 'lan2', pct: 99, speed: 100 } }) ];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.equal(r.verdict, 'none');
});

test('a duplex mismatch on a home port at a freeze is the home side', () => {
	const e = [
		ev(100, 'ports', 'duplex_mismatch', { src: 'lan3', d: { dev: 'lan3', n: 25, speed: 100 } }),
		ev(110, 'iptv', 'stream_stall', { lvl: 'err', d: { up: 'gone' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.ok(codes(r).includes('port_duplex') && codes(r).includes('stall_with_port'), codes(r).join());
	assert.ok(!codes(r).some((c) => /^stall_upstream/.test(c)), codes(r).join());
});

test('loss while the line was full is the own traffic, not the ISP', () => {
	const e = [];
	for (let i = 0; i < 4; i++)
		e.push(ev(i * 600, 'wan', 'target_degraded', { src: 'gateway', d: { loss: 10, load: { max: 97, full: true, idle: false, rx_mbit: 96, tx_mbit: 2 } } }));
	const r = diagnose.analyze(e, T0, T0 + H, { wan_device: 'wan' });
	assert.ok(codes(r).includes('loss_full'), codes(r).join());
	assert.ok(!codes(r).includes('gw_loss'), codes(r).join());
	assert.notEqual(r.verdict, 'isp');
});

test('loss on an idle line stays the ISP', () => {
	const e = [];
	for (let i = 0; i < 4; i++)
		e.push(ev(i * 600, 'wan', 'target_degraded', { src: 'gateway', d: { loss: 10, far: { n: 1, lost: 1, lag: 0 }, load: { max: 4, full: false, idle: true, rx_mbit: 3, tx_mbit: 1 } } }));
	const r = diagnose.analyze(e, T0, T0 + H, { wan_device: 'wan' });
	assert.ok(codes(r).includes('gw_loss') && codes(r).includes('loss_idle'), codes(r).join());
	assert.equal(r.verdict, 'isp');
});

test('delivery jitter and TR 101 290 errors point at the operator', () => {
	const e = [
		ev(100, 'iptv', 'stream_jitter', { src: 'quality', d: { grp: '239.1.1.1', df: 300, secs: 3, of: 10 } }),
		ev(900, 'iptv', 'tr290', { src: 'quality', d: { grp: '239.1.1.1', pat: 1, pmt: 0, pcr_gap: 0, prio: 1 } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.ok(codes(r).includes('stream_jitter') && codes(r).includes('tr290'), codes(r).join());
	assert.equal(r.verdict, 'isp');
});

test('a freeze with errors on the ISP port is the cable, also when the pings were lost then', () => {
	const e = [
		ev(100, 'iptv', 'stream_stall', { lvl: 'err', src: 'stream', d: { up: 'gone', who: 'link', link: 'eth1' } }),
		ev(105, 'wan', 'target_degraded', { src: 'gateway', d: { loss: 17 } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, { wan_device: 'br-all.10' });
	assert.ok(!codes(r).includes('stall_with_wan'), codes(r).join());
	assert.equal(r.findings.find((f) => f.code === 'stall_with_port').args.devs, 'eth1');
});

test('the WAN port listed under Ports is not counted at home too', () => {
	const e = [
		ev(100, 'ports', 'link_down', { lvl: 'err', src: 'wan', d: { dev: 'wan' } }),
		ev(900, 'ports', 'errors', { src: 'wan', d: { dev: 'wan', err: 5, crc: 5 } }),
		ev(1900, 'ports', 'errors', { src: 'lan3', d: { dev: 'lan3', err: 5, crc: 5 } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, { wan_device: 'wan' });
	assert.ok(codes(r).includes('wan_link') && codes(r).includes('wan_errors'), codes(r).join());
	assert.ok(!codes(r).includes('port_link'), codes(r).join());
	assert.equal(r.findings.find((f) => f.code === 'port_errors').args.devs, 'lan3');
});

test('the freezes counted are given to the report', () => {
	const e = [
		ev(100, 'iptv', 'stream_stall', { lvl: 'err', src: 'stream', d: { up: 'gone', who: 'isp' } }),
		ev(900, 'iptv', 'stream_stall', { lvl: 'err', src: 'stream', d: { up: 'gone', who: 'left' } })
	];
	const r = diagnose.analyze(e, T0, T0 + H, {});
	assert.deepEqual(r.counted, [ e[0] ]);
});

test('a freeze of the second router explained by this one is not "lost between the routers"', () => {
	const run = (d) => codes(diagnose.analyze([
		ev(600, 'iptv', 'stream_stall', { host: 'B', lvl: 'err', src: 'stream', d }),
		ev(700, 'iptv', 'stream_resume', { host: 'B', src: 'stream', d: { dur: 100 } })
	], T0, T0 + H, { iptv_on: true }));
	assert.ok(run({}).includes('stall_remote_only'), 'not explained: counted');
	assert.ok(!run({ main: 'reboot' }).includes('stall_remote_only'), 'this router was restarting');
});

test('pauses with no freeze name only their own ports', () => {
	const e = [];
	for (let i = 0; i < 3; i++) {
		e.push(ev(i * 600, 'ports', 'port_pause', { src: 'lan2', d: { dev: 'lan2', rx: 500 } }));
		e.push(ev(i * 600 + 5, 'iptv', 'stream_stall', { lvl: 'err', src: 'iptv' }));
		e.push(ev(i * 600 + 15, 'iptv', 'stream_resume', { lvl: 'info', src: 'iptv', d: { dur: 10 } }));
	}
	e.push(ev(5000, 'ports', 'port_pause', { src: 'lan3', d: { dev: 'lan3', rx: 500 } }));
	const r = diagnose.analyze(e, T0, T0 + H * 2, { wan_device: 'wan' });
	const f = r.findings.find((x) => x.code === 'port_pause');
	assert.ok(f, codes(r).join());
	assert.equal(f.args.devs, 'lan3');
});
