'use strict';

/* WAN side (lib/wan.uc): which DNS servers are judged */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { far_pick, ping_any } from '../../root/usr/share/isp-tester/lib/common.uc';
import { wan_init, dns, dns_norm, dns_wanted, dns_log_line, dns_judge_servers, ping_judge, targets, wanst, bloat, bloat_tick, sfp, sfp_reset, v6s, v6_session } from '../../root/usr/share/isp-tester/lib/wan.uc';

let evs = [];
let cfg = { interval: 10, wan: { interface: 'wan', gateway: '192.0.2.1', loss_warn: 1, loss_fail: 50, rtt_warn: 80,
	jitter_warn: 0, trace: false, ping_per_read: 30, ping_read_s: 30 }, dns: { warn_pct: 10 } };
let ctx = { cfg, emit: (lvl, area, src, type, d) => push(evs, { lvl, src, type, d }) };
wan_init(ctx);

eq('IPv4 kept', dns_norm('1.1.1.1'), '1.1.1.1');
eq('IPv6 written in any form is one address', dns_norm('2001:4860:4860:0:0:0:0:8888'), dns_norm('2001:4860:4860::8888'));

/* nothing known yet: every server dnsmasq lists */
dns.allow = null;
ok('no list yet: all', dns_wanted('9.9.9.9'));

/* entered on the WAN: only those */
dns.allow = { src: 'wan', list: [ dns_norm('1.1.1.1'), dns_norm('2606:4700:4700::1111') ] };
ok('entered one: judged', dns_wanted('1.1.1.1'));
ok('IPv6 in another form: judged', dns_wanted('2606:4700:4700:0::1111'));
ok('not entered (the ISP\'s, a VPN\'s): not judged', !dns_wanted('10.0.0.53'));

/* a dump with a server that is not the WAN's: never judged nor shown */
let line = (srv, sent, retried) => dns_log_line({ pid: 1, ts: time(), msg: `server ${srv}#53: queries sent ${sent}, retried ${retried}, failed 0` });
dns.raw = {}; dns.raw_prev = {}; dns.srv = {}; dns.srv_bad = {}; dns.pids = [];
line('1.1.1.1', 100, 0); line('10.0.0.53', 100, 0);
dns_judge_servers();
line('1.1.1.1', 200, 0); line('10.0.0.53', 200, 90);
dns_judge_servers();
eq('only the WAN server has statistics', sort(keys(dns.srv)), [ '1.1.1.1' ]);
eq('the other one\'s failures are no warning', filter(evs, (e) => e.type == 'dns_server_bad'), []);

/* ---- ping judging */
let ts = time() - 280;
let rd = (a, b) => { ts += 30; ping_judge({ '1.1.1.1': { ts, ping: a == null ? null : a, ping_droprate: a == null ? 1 : 0, ping_stddev: 0.3 },
	'8.8.8.8': { ts, ping: b == null ? null : b, ping_droprate: b == null ? 1 : 0, ping_stddev: 0.3 } }); };
let types = () => map(evs, (e) => `${e.src}:${e.type}${e.d?.others_ok ? '+others' : ''}${e.d?.one ? '+one' : ''}`);

/* both lose in the same reading: no "the other targets answer" for either */
evs = [];
rd(8, 7);
rd(null, null);
eq('both lost: two failures and the outage, nobody "answers"', types(), [ '1.1.1.1:target_fail', '8.8.8.8:target_fail', 'wan:wan_down' ]);
rd(8, 7);
evs = [];

/* one ping per reading (luci-app-statistics as shipped): one lost ping is no outage */
cfg.wan.ping_per_read = 1;
rd(null, null);
eq('one lost ping each: a lost ping, no outage', types(), [ '1.1.1.1:target_degraded+one', '8.8.8.8:target_degraded+one' ]);
eq('no jitter measured with one ping', targets['1.1.1.1'].res.jitter, null);
ok('not down', wanst.down == null);
evs = [];
rd(null, null);
eq('lost again in the next reading: now an outage', types(), [ '1.1.1.1:target_fail', '8.8.8.8:target_fail', 'wan:wan_down' ]);
evs = [];
rd(8, 7);
eq('back', types(), [ '1.1.1.1:target_ok', '8.8.8.8:target_ok', 'wan:wan_up' ]);
evs = [];
rd(null, 7);
rd(8, 7);
ok('one lost ping of one host: back "at the next reading"', evs[1]?.type == 'target_ok' && evs[1]?.d?.read_s == 30);

/* the gateway loses: did the targets behind it, in the same reading? */
{
	cfg.wan.ping_per_read = 30;
	for (let k in keys(targets)) delete targets[k];
	let all = (g, a, b) => { ts += 30; ping_judge({ '192.0.2.1': { ts, ping: 5, ping_droprate: g, ping_stddev: 0.3 }, '1.1.1.1': { ts, ping: 8, ping_droprate: a, ping_stddev: 0.3 }, '8.8.8.8': { ts, ping: 8, ping_droprate: b, ping_stddev: 0.3 } }); };
	let far = () => filter(evs, (e) => e.src == 'gateway' && e.type == 'target_degraded')[0]?.d?.far;
	all(0, 0, 0); evs = [];
	all(0.2, 0, 0);
	eq('the gateway alone', far(), { n: 2, lost: 0, lag: 0 });
	all(0, 0, 0); evs = [];
	all(0.2, 0.2, 0);
	eq('and one behind it', far(), { n: 2, lost: 1, lag: 0 });
	all(0, 0, 0); evs = [];
	ts += 30; ping_judge({ '192.0.2.1': { ts, ping: 5, ping_droprate: 0.2, ping_stddev: 0.3 } });
	eq('nothing behind it is measured', far(), { n: 0, lost: 0, lag: 0 });
	for (let k in keys(targets)) delete targets[k];
	evs = [];
}

/* 30 pings per reading, four targets: a loss to one of them is that host */
cfg.wan.ping_per_read = 30; cfg.wan.loss_warn = 5;
{
	for (let k in keys(targets)) delete targets[k];
	let H = [ '1.1.1.1', '8.8.8.8', '8.8.4.4', '9.9.9.9' ];
	let four = (l) => { ts += 30; let o = {}; for (let i = 0; i < 4; i++) o[H[i]] = { ts, ping: 8, ping_droprate: l[i] / 100.0, ping_stddev: 0.3 }; ping_judge(o); };
	four([ 0, 0, 0, 0 ]);
	evs = [];
	four([ 0, 7, 0, 0 ]);
	eq('7 % to one of four, no ping lost to the others', [ types(), targets['8.8.8.8'].lone ], [ [ '8.8.8.8:target_degraded+others' ], true ]);
	four([ 0, 60, 0, 0 ]);
	eq('60 %: the same', [ types()[1], evs[1].d.multi ], [ '8.8.8.8:target_fail+others', null ]);
	four([ 0, 60, 3, 0 ]);
	ok('the loss spreads to another one: not that host alone any more', !targets['8.8.8.8'].lone);
	four([ 0, 0, 0, 0 ]);
	evs = [];
	four([ 0, 3, 7, 3 ]);
	eq('7 % to one and a ping lost to two others at once: the line may be it', [ types(), targets['8.8.4.4'].lone ], [ [ '8.8.4.4:target_degraded' ], false ]);
	four([ 0, 0, 0, 0 ]);
	evs = [];
	four([ 0, 3, 60, 0 ]);
	eq('a heavy loss, another lost a ping: marked so', [ types(), evs[0].d.multi ], [ [ '8.8.4.4:target_fail+others' ], 1 ]);
	four([ 0, 0, 0, 0 ]);
	for (let k in keys(targets)) delete targets[k];
}
cfg.wan.loss_warn = 1;

/* collectd stopped long ago, its RRD files stay: the last reading says nothing about now */
evs = [];
for (let k in keys(targets)) delete targets[k];
wanst.down = null;
let old = time() - 7200;
ping_judge({ '1.1.1.1': { ts: old, ping: null, ping_droprate: 1 }, '8.8.8.8': { ts: old, ping: null, ping_droprate: 1 } });
eq('a reading from two hours ago at the start: no outage', [ types(), wanst.down ], [ [], null ]);
ping_judge({ '1.1.1.1': { ts: time(), ping: null, ping_droprate: 1 }, '8.8.8.8': { ts: time(), ping: 7, ping_droprate: 0 } });
eq('the first fresh one is judged', length(evs) > 0, true);

/* ---- bufferbloat: the gateway's 1 ms is not the base of a far host */
cfg.wan.bloat = true; cfg.wan.bloat_ms = 30; cfg.wan.down_mbit = 100; cfg.wan.up_mbit = 100;
for (let k in keys(targets)) delete targets[k];
bloat.idle = []; bloat.ring = []; bloat.seen = {}; bloat.active = false; bloat.bad_n = 0; cfg.wan.bloat_load = 70;
let gt = { active: true, label: 'gateway', fam: 4, host: '192.0.2.1', res: null };
let far = { active: true, label: 'far', fam: 4, host: '198.51.100.7', res: null };
targets['192.0.2.1'] = gt; targets['198.51.100.7'] = far;
let bt = time() - 800;
bloat.peak_saved = bt;
for (let i = 0; i < 8; i++) {
	bt += 30;
	gt.res = { ts: bt, rtt: 1, loss: 0 }; far.res = { ts: bt, rtt: 45, loss: 0 };
	for (let j = 20; j >= 0; j -= 10) bloat_tick(bt - j, 1e6, 1e6);
}
eq('base of the gateway', length(bloat.idle) >= 5 ? bloat.idle[0] : null, 1);
gt.active = false; evs = [];
for (let i = 0; i < 4; i++) {
	bt += 30;
	far.res = { ts: bt, rtt: 45, loss: 0 };
	for (let j = 20; j >= 0; j -= 10) bloat_tick(bt - j, 95e6, 1e6);
}
eq('another target under load: no bufferbloat from the old base', map(evs, (e) => e.type), []);

/* ---- another SFP module: nothing of the one before */
sfp.dev = 'eth1'; sfp.ring = [ -10, -10, -10, -10, -10 ]; sfp.base = -10; sfp.los = true; sfp.drop = true; sfp.min_rx = -30;
sfp_reset('eth2');
eq('sfp: a new module starts clean', [ sfp.dev, sfp.ring, sfp.base, sfp.los, sfp.drop, sfp.min_rx ], [ 'eth2', [], null, false, false, null ]);

/* ---- IPv6 coming up after the router's start did not come "back" */
evs = []; v6s.iface = 'wan6'; v6s.up = null; v6s.reconnects = 0;
v6_session({ up: false }); v6_session({ up: true });
eq('first up: said so, no reconnect', [ map(filter(evs, (e) => e.type == 'v6_if_up'), (e) => e.d.first), v6s.reconnects ], [ [ true ], 0 ]);
v6_session({ up: false }); v6_session({ up: true });
eq('then a real one', [ filter(evs, (e) => e.type == 'v6_if_up')[1]?.d.first, v6s.reconnects ], [ null, 1 ]);

/* ---- F3: the only far target. Two others are asked before it is an outage */
{
	let jobs = [];
	ctx.spawn = (sh, a, env, cb) => { push(jobs, { cmd: a[1], cb }); return { pid: () => 1 }; };
	let answer = (code) => { let j = shift(filter(jobs, (x) => index(x.cmd, 'ping -c') >= 0)); jobs = []; j?.cb(code); return j?.cmd; };
	cfg.wan.ping_per_read = 30;
	for (let k in keys(targets)) delete targets[k];
	wanst.down = null;
	let at = time() - 290, one = (v) => { at += 20; ping_judge({ '203.0.113.5': { ts: at, ping: v, ping_droprate: v == null ? 1 : 0, ping_stddev: 0.3 } }); };
	let types = () => map(filter(evs, (e) => match(e.type, /^wan_/)), (e) => e.type);
	evs = []; one(8); one(8); one(null); one(null);
	eq('one server is silent: nothing is said yet', [ types(), wanst.down ], [ [], null ]);
	let cmd = answer(0);
	ok('asked: it and two of different operators', length(match(cmd, /ping -c 2 -W 1 [0-9.]+/g)) == 3 && index(cmd, '203.0.113.5') >= 0);
	one(null);
	eq('another one answers: the Internet works', [ types(), wanst.down, wanst.alone != null ], [ [], null, true ]);
	wanst.ask.m -= 100; one(null); answer(127); one(null);
	eq('it cannot be asked: undetermined', [ types(), wanst.down ], [ [], null ]);
	wanst.ask.m -= 100; one(null); answer(1);
	eq('nobody answers: an outage', types(), [ 'wan_down' ]);
	ok('from the last answer on', wanst.down != null && wanst.down <= time());
	one(8);
	eq('and its end', [ types(), wanst.down, wanst.ask ], [ [ 'wan_down', 'wan_up' ], null, null ]);
	/* two of them need nobody else */
	evs = []; jobs = [];
	let two = (v) => { at += 20; ping_judge({ '203.0.113.5': { ts: at, ping: v, ping_droprate: v == null ? 1 : 0 }, '198.51.100.5': { ts: at, ping: v, ping_droprate: v == null ? 1 : 0 } }); };
	two(8); two(null);
	eq('two servers silent: said at once', types(), [ 'wan_down' ]);
	/* the shell command itself */
	let dir = getenv('ISP_TESTER_VARDIR'), sh = (up, list) => { fs.writefile(`${dir}/ping`, `#!/bin/sh\nfor h; do :; done\n[ "$h" = "${up}" ]\n`); fs.chmod(`${dir}/ping`, 0755);
		return system([ '/bin/sh', '-c', `PATH=${dir}:$PATH; ${ping_any(list)}` ]); };
	eq('any of them: 0, none: 1', [ sh('192.0.2.2', [ '192.0.2.1', '192.0.2.2' ]), sh('192.0.2.1', [ '192.0.2.1', '192.0.2.2' ]), sh('x', [ '192.0.2.1', '192.0.2.2' ]) ], [ 0, 0, 1 ]);
	eq('no ping command: 127', system([ '/bin/sh', '-c', `PATH=/nowhere; ${ping_any([ '192.0.2.1' ])}` ]), 127);
	eq('two addresses of one operator are one', far_pick([ '1.0.0.1' ], 3, 4), [ '1.0.0.1', '9.9.9.9', '8.8.8.8' ]);
}

done('test_wan');
