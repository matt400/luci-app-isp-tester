'use strict';

/* WAN side (lib/wan.uc): which DNS servers are judged */

import { eq, ok, done } from './t.uc';
import { wan_init, dns, dns_norm, dns_wanted, dns_log_line, dns_judge_servers } from '../../root/usr/share/isp-tester/lib/wan.uc';

let evs = [];
wan_init({ cfg: { interval: 10, wan: { interface: 'wan' }, dns: { warn_pct: 10 } },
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

done('test_wan');
