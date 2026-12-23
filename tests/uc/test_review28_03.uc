'use strict';

/* fixes of review round 28: WAN, log stream, collectd's socket */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { eq, ok, done } from './t.uc';
import { now } from '../../root/usr/share/isp-tester/lib/common.uc';
import { wan_init, wan_shift, dns, dns_log_line, dns_judge_servers, ping_judge, ping_gone, targets, wanst, bloat, bloat_tick,
	v6s, refresh_wan6 } from '../../root/usr/share/isp-tester/lib/wan.uc';
import { cd_unixsock } from '../../root/usr/share/isp-tester/lib/sysinfo.uc';

const LIB = `${getenv('PWD')}/root/usr/share/isp-tester/lib`, UC = `${getenv('UCODE') || 'ucode'} -L '${getenv('PWD')}/tests/uc/stub/*.uc'`;
let evs = [], T = now(), netifd = {};
let types = () => map(evs, (e) => e.type);
let cfg = { interval: 10, wan: { enabled: true, interface: 'wan', interface6: '', ipv6: true, gateway: '192.0.2.1', loss_warn: 5, loss_fail: 50, rtt_warn: 80,
	jitter_warn: 0, trace: false, ra_after: 60, ping_per_read: 30, ping_read_s: 30, bloat: true, bloat_ms: 30, bloat_load: 70, down_mbit: 100, up_mbit: 20 }, dns: { warn_pct: 10 } };
wan_init({ cfg, emit: (lvl, area, src, type, d, ts) => push(evs, { ts, lvl, src, type, d }),
	ubus: () => ({ call: (o) => netifd[o] }), ubus_drop: () => null, ubus_objects: () => keys(netifd) });

/* ---- dnsmasq in procd's jail writes "dnsmasq[1]", the router knows another pid */
let line = (sent, retried, lat) => dns_log_line({ pid: 1, ts: T, msg: `server 192.0.2.53#53: queries sent ${sent}, retried ${retried}, failed 0, nxdomain replies 1, avg. latency ${lat}ms` });
dns.allow = null; dns.pids = [ 2345 ];
line(100, 0, 10); dns_judge_servers();
line(200, 60, 10); dns_judge_servers();
eq('a bad server is found with dnsmasq in a jail', [ types(), evs[0]?.d.bad, evs[0]?.d.sent ], [ [ 'dns_server_bad' ], 60, 100 ]);
/* two of them are both number 1: added up, in any order */
evs = []; dns.srv_bad = {}; dns.raw_prev = {}; dns.srv = {}; dns.pids = [ 2345, 2346 ];
line(1000, 500, 30); line(100, 0, 10); dns_judge_servers();
line(120, 0, 10); line(1020, 500, 30); dns_judge_servers();
eq('two instances are not mixed up', [ types(), dns.srv['192.0.2.53']?.d?.sent, dns.srv['192.0.2.53']?.d?.bad, dns.srv['192.0.2.53']?.lat ], [ [], 40, 0, 28 ]);

/* ---- collectd writes every line on its own: a long list comes in many pieces */
let sock = `/tmp/ispt-cd-${T}-${getenv('ISP_TESTER_VARDIR') ? substr(getenv('ISP_TESTER_VARDIR'), -4) : ''}`;
fs.writefile(`${sock}.py`, `
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(1); s.settimeout(20)
c = s.accept()[0]
r = c.makefile('r')
for q in r:
	if q.startswith('LISTVAL'):
		c.sendall(b'301 Values found\\n')
		for i in range(300):
			c.sendall(b'%d.5 r/cpu-%d/cpu-idle\\n' % (${T}, i)); time.sleep(0.001)
		c.sendall(b'%d.5 r/ping/ping_droprate-192.0.2.7\\n' % ${T})
	else:
		c.sendall(b'1 Value found\\nvalue=1.0\\n')
`);
system(`python3 ${sock}.py ${sock} >/dev/null 2>&1 &`);
for (let i = 0; i < 100 && !fs.stat(sock); i++) system('sleep 0.1');
eq('a list in 300 pieces is read to its end', cd_unixsock(sock), { hosts: { '192.0.2.7': { ts: T, ping_droprate: 1 } } });
fs.unlink(sock); fs.unlink(`${sock}.py`);

/* ---- the socket failed once: the RRD files are two minutes behind */
evs = [];
let rd = (ts, loss) => ping_judge({ '192.0.2.7': { ts, ping: loss == 1 ? null : 8, ping_droprate: loss }, '192.0.2.8': { ts, ping: 7, ping_droprate: 0 } });
rd(T - 60, 0);
rd(T - 120, 1);
eq('an older reading is not judged again', [ types(), targets['192.0.2.7'].last_ts ], [ [], T - 60 ]);
rd(T - 30, 0);
/* the clock set back: collectd's times are before the last one, and new */
for (let k, t in targets) t.last_ts = T + 3600;
rd(T, 1);
eq('after the clock was set back they are', types(), [ 'target_fail' ]);

/* ---- a target in trouble while the clock is set at the boot */
evs = [];
for (let k in keys(targets)) delete targets[k];
wanst.down = null;
let bad = { '192.0.2.7': { ts: T - 7205, ping: null, ping_droprate: 1 }, '192.0.2.8': { ts: T - 7205, ping: 7, ping_droprate: 0 } };
/* (this run's time was two hours behind until now) */
ping_judge({ '192.0.2.7': { ts: T - 5, ping: null, ping_droprate: 1 }, '192.0.2.8': { ts: T - 5, ping: 7, ping_droprate: 0 } });
for (let k, t in targets) { t.last_ts -= 7200; if (t.seen != null) t.seen -= 7200; t.since -= 7200; if (t.bad_since) t.bad_since -= 7200; t.res.ts -= 7200; }
wan_shift(7200);
ping_judge(bad); ping_gone();
eq('the clock set forward does not end it', [ types(), targets['192.0.2.7'].res?.loss ], [ [ 'target_fail' ], 100 ]);
for (let h, v in bad) v.ts += 4;   /* a reading of the second before the step */
ping_judge(bad); ping_gone();
eq('nor a reading from just before the step', types(), [ 'target_fail' ]);

/* a path snapshot running at that moment (needs the real uloop) */
if (uloop.run) {
	let p = fs.popen(`ISP_TESTER_MTR=/bin/true ${UC} -e '
import * as uloop from "uloop";
import { wan_init, wan_shift, trace_request } from "${LIB}/wan.uc";
let out;
uloop.init();
wan_init({ cfg: { wan: { trace: true, trace_cooldown: 600 } }, emit: (l, a, s, t, d, ts) => { out = ts; uloop.end(); } });
trace_request("192.0.2.7", "x", "target_fail", null);
wan_shift(7200);
let guard = uloop.timer(5000, () => uloop.end());
uloop.run();
print(out);'`);
	ok('the snapshot carries the right time', +p.read('all') >= T + 7200);
	p.close();
}

/* ---- collectd was stopped for an hour, and the link is full when it is back */
evs = [];
for (let k in keys(targets)) delete targets[k];
let g = targets['192.0.2.1'] = { host: '192.0.2.1', label: 'gateway', active: true, fam: 4, state: 'ok', res: null };
let bt = T - 9000;
let feed = (rtt, bps) => { for (let j = 0; j < 3; j++) { bt += 10; if (j == 2 && rtt != null) g.res = { ts: bt, rtt, loss: 0 }; bloat_tick(bt, bps, 1e6); } };
g.res = { ts: bt, rtt: 5, loss: 0 };
for (let i = 0; i < 8; i++) feed(5, 1e6);
for (let i = 0; i < 120; i++) feed(null, 95e6);
let back = bt;
feed(80, 95e6); feed(80, 95e6); feed(80, 95e6);
let bb = filter(evs, (e) => e.type == 'bufferbloat');
ok('bufferbloat begins after the pause, not before it', length(bb) == 1 && bb[0].ts >= back);

/* ---- IPv6 over PPPoE: wan_6 comes and goes with the session, wan6 is never up */
evs = [];
netifd = { 'network.interface.wan6': { up: false }, 'network.interface.wan_6': { up: true } };
refresh_wan6();
delete netifd['network.interface.wan_6'];
refresh_wan6(); refresh_wan6();
eq('the interface that went down is named', [ map(evs, (e) => [ e.type, e.d.iface ]), v6s.iface ], [ [ [ 'v6_if_down', 'wan_6' ] ], 'wan_6' ]);
netifd['network.interface.wan_6'] = { up: true };
refresh_wan6();
eq('and the one that is back', [ evs[1]?.type, evs[1]?.d.iface ], [ 'v6_if_up', 'wan_6' ]);

/* ---- logread started again within a tick that then waited for 3 s */
if (uloop.run) {
	let lp = fs.popen(`ISP_TESTER_LOGREAD=/bin/true ${UC} -e '
import * as uloop from "uloop";
import { ls, ls_start, ls_line, ls_take } from "${LIB}/logstream.uc";
uloop.init();
ls.starts = 1;
ls_start();
system("sleep 2.3");
for (let i = 0; i < 3; i++) ls_line("<30>Nov 23 09:05:07 [1763884107.123] prog: line " + i);
let t = ls_take();
printf("%J", [ ls.on, length(t.replay), length(t.lines) ]);'`);
	eq('its replay is still a replay', json(lp.read('all')), [ true, 3, 0 ]);
	lp.close();
}

/* ---- the weakest signal of a fault may be its first reading */
let q = fs.popen(`d=$(mktemp -d); printf '#!/bin/sh\ncat %s/v\n' $d > $d/ethtool; chmod +x $d/ethtool; ISP_TESTER_ETHTOOL=$d/ethtool D=$d ${UC} -e '
import * as fs from "fs";
import { wan_init, sfp, sample_sfp } from "${LIB}/wan.uc";
let out = [];
wan_init({ cfg: { wan: { enabled: true, sfp: true, sfp_device: "eth9", sfp_interval: 30, sfp_drop_db: 3 } }, emit: (l, a, s, t, d) => push(out, [ t, d.min ]) });
for (let v in [ -10, -10, -10, -10, -10, -10, -28, -22, -10 ]) {
	fs.writefile(getenv("D") + "/v", "Receiver signal average optical power : 0.1 mW / " + v + ".00 dBm\n");
	sfp.next = 0;
	sample_sfp();
}
printf("%J", out);'; rm -r $d`);
eq('the weakest reading of the fault', json(q.read('all')), [ [ 'sfp_rx_drop', null ], [ 'sfp_rx_drop_ok', -28 ] ]);
q.close();

done('test_review28_03');
