'use strict';

/* WAN side (lib/wan.uc): which DNS servers are judged */

import { eq, ok, done } from './t.uc';
import { wan_init, dns, dns_norm, dns_wanted, dns_log_line, dns_judge_servers, ping_judge, targets, wanst } from '../../root/usr/share/isp-tester/lib/wan.uc';

let evs = [];
let cfg = { interval: 10, wan: { interface: 'wan', gateway: '192.0.2.1', loss_warn: 1, loss_fail: 50, rtt_warn: 80,
	jitter_warn: 0, trace: false, ping_per_read: 30, ping_read_s: 30 }, dns: { warn_pct: 10 } };
wan_init({ cfg,
	emit: (lvl, area, src, type, d) => push(evs, { lvl, src, type, d }) });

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

/* collectd stopped long ago, its RRD files stay: the last reading says nothing about now */
evs = [];
for (let k in keys(targets)) delete targets[k];
wanst.down = null;
let old = time() - 7200;
ping_judge({ '1.1.1.1': { ts: old, ping: null, ping_droprate: 1 }, '8.8.8.8': { ts: old, ping: null, ping_droprate: 1 } });
eq('a reading from two hours ago at the start: no outage', [ types(), wanst.down ], [ [], null ]);
ping_judge({ '1.1.1.1': { ts: time(), ping: null, ping_droprate: 1 }, '8.8.8.8': { ts: time(), ping: 7, ping_droprate: 0 } });
eq('the first fresh one is judged', length(evs) > 0, true);

done('test_wan');
