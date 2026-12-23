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

done('test_review28_03');
