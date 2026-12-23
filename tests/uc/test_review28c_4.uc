'use strict';

/* fixes of review round 28, third pass: a fault logged by the run before this
 * one (settings saved during it) gets its end */

import { eq, ok, done } from './t.uc';
import { boot_init, run_start, left_open } from '../../root/usr/share/isp-tester/lib/boot.uc';
import { wan_init, bloat, bloat_tick, targets, ping_judge } from '../../root/usr/share/isp-tester/lib/wan.uc';
import * as fs from 'fs';

const T = time(), LIB = replace(sourcepath(0, true), /\/tests\/uc$/, '') + '/root/usr/share/isp-tester/lib';
let evs = [], out = [];
let emit = (lvl, area, src, type, d, ts) => { let e = { ts: ts ?? time(), lvl, area, src, type, d }; push(out, e); push(evs, e); };
let types = () => map(out, (e) => e.type);
boot_init({ cfg: { wan: { enabled: true } }, events: () => evs, uptime_s: () => 9000, ntp: () => ({}), targets: () => ({}), wansess: () => ({}) });
run_start({ ts: T - 20, started: T - 4000 });
let cfg = { interval: 10, logread: false, iptv: {}, dns: { enabled: true, warn_pct: 10, min_queries: 5, dump: 0 },
	wan: { enabled: true, ipv6: true, interface: 'wan', bloat: true, bloat_load: 80, bloat_ms: 30, down_mbit: 100, up_mbit: 100,
		loss_warn: 5, loss_fail: 50, rtt_warn: 80, jitter_warn: 0, ping_per_read: 1, ping_read_s: 30 } };
wan_init({ cfg, emit, left_open });

/* ---- the outage was over by the first reading of this run. The gateway is
 * known by its address only: there is no default route yet */
evs = [ { ts: T - 600, type: 'target_fail', src: '192.0.2.8', d: { host: '192.0.2.8' } },
	{ ts: T - 600, type: 'target_fail', src: 'gateway', d: { host: '192.0.2.1' } },
	{ ts: T - 600, type: 'wan_down', src: 'wan', d: {} } ];
let read = (ts, loss) => ping_judge({ '192.0.2.1': { ts, ping: loss ? null : 5, ping_droprate: loss, ping_stddev: 0 },
	'192.0.2.8': { ts, ping: loss ? null : 9, ping_droprate: loss, ping_stddev: 0 } });
read(T - 40, 1);
eq('still down: nothing new', types(), []);
read(T - 5, 0);
eq('over: every fault has its end', sort(types()), [ 'target_ok', 'target_ok', 'wan_up' ]);
eq('... under the name it was logged with', sort(map(out, (e) => e.src)), [ '192.0.2.8', 'gateway', 'wan' ]);
ok('... with the whole time', length(filter(out, (e) => e.d.dur >= 590)) == 3);

/* ---- bufferbloat that goes on: not over because its base is not known */
out = [];
for (let k in keys(targets)) delete targets[k];
let g = targets['192.0.2.1'] = { host: '192.0.2.1', label: 'gateway', active: true, fam: 4, state: 'ok', res: null };
evs = [ { ts: T - 700, type: 'bufferbloat', src: 'gateway', d: { host: '192.0.2.1', base: 5, add: 60, load: 95, dir: 'down' } } ];
let bt = T - 600;
let feed = (rtt, bps) => { for (let j = 0; j < 3; j++) { bt += 10; if (j == 2) g.res = { ts: bt, rtt, loss: 0 }; bloat_tick(bt, bps, 1e6); } };
for (let i = 0; i < 4; i++) feed(70, 95e6);
eq('the download goes on', [ types(), bloat.active ], [ [], true ]);
for (let i = 0; i < 3; i++) feed(5, 1e6);
eq('... and is over', map(out, (e) => [ e.type, e.src, e.d.max_add ]), [ [ 'bufferbloat_ok', 'gateway', 65 ] ]);

/* ---- DNS failing, good again when there were enough queries to tell */
let f = getenv('ISP_TESTER_VARDIR') + '/dnsm.json';
fs.writefile(f, '{"dns_queries_forwarded":100,"dns_unanswered":3}');
let ch = fs.popen(`ISP_TESTER_DNSMASQ=${f} ${getenv('UCODE') ?? 'ucode'} -e '
import * as fs from "fs";
import { wan_init, sample_dns } from "${LIB}/wan.uc";
let out = [], was = { ts: time() - 700, d: { pct: 60 } };
wan_init({ cfg: { interval: 10, logread: false, wan: { interface: "wan" }, dns: { enabled: true, warn_pct: 10, min_queries: 5, dump: 0 } },
	ubus: () => null, ubus_drop: () => null, ubus_objects: () => [],
	emit: (l, a, s, t, d) => { push(out, [ t, d.dur >= 700, d.max_pct ]); was = null; }, left_open: (t) => t == "dns_fail" ? was : null });
for (let n in [ 100, 102, 120, 140 ]) {
	fs.writefile("${f}", sprintf("%J", { dns_queries_forwarded: n, dns_unanswered: 3 }));
	sample_dns();
}
printf("%J", out);'`);
eq('DNS works again, once', json(ch.read('all')), [ [ 'dns_ok', true, 60 ] ]);
ch.close();

/* ---- the SFP module: weak light, and a module that did not answer */
for (let c in [ [ 'sfp_rx_drop', '{"dev":"eth9","base":-10,"rx":-20}', '-20,-20,-20,-20,-20,-20,-10', 'sfp_rx_drop_ok', -20 ],
	[ 'sfp_gone', '{"dev":"eth9"}', 'null,null,-10', 'sfp_gone_ok', null ],
	[ 'sfp_los', '{"dev":"eth9"}', '-10,-10', 'sfp_los_ok', null ] ]) {
	let p = fs.popen(`d=$(mktemp -d); printf '#!/bin/sh\ncat %s/v\n' $d > $d/ethtool; chmod +x $d/ethtool; ISP_TESTER_ETHTOOL=$d/ethtool D=$d ${getenv('UCODE') ?? 'ucode'} -e '
import * as fs from "fs";
import { wan_init, sfp, sample_sfp } from "${LIB}/wan.uc";
let out = [], n = 0, was = { ts: time() - 700, d: ${c[1]} };
wan_init({ cfg: { wan: { enabled: true, sfp: true, sfp_device: "eth9", sfp_interval: 30, sfp_drop_db: 3 } },
	emit: (l, a, s, t, d) => push(out, [ n, t, d.dur >= 700, d.min ]), left_open: (t) => t == "${c[0]}" ? was : null });
for (let v in [ ${c[2]} ]) {
	n++;
	fs.writefile(getenv("D") + "/v", v == null ? "Cannot get module EEPROM information" : "Receiver signal average optical power : 0.1 mW / " + v + ".00 dBm\n");
	sfp.next = 0;
	sample_sfp();
}
printf("%J", out);'; rm -r $d`);
	eq(c[0], json(p.read('all')), [ [ (c[0] == 'sfp_los') ? 1 : length(split(c[2], ',')), c[3], true, c[4] ] ]);
	p.close();
}

/* ---- no IGMP querier, and then one switched on in the settings (or snooping
 * switched off): the entry has its end. Still none: not logged again */
for (let c in [ [ 'on', 1, [ [ 'igmp_no_querier_ok', 'router', true ] ] ], [ 'off', 0, [ [ 'igmp_no_querier_ok', 'off', true ] ] ], [ 'none', 1, [] ] ]) {
	let p = fs.popen(`d=$(mktemp -d); printf '#!/bin/sh\ncase "$*" in *global*) cat %s/v;; *) echo iproute2-6.15;; esac\n' $d > $d/bridge; chmod +x $d/bridge
printf '[{"ifname":"br0","vlans":[{"vlan":10,"mcast_snooping":${c[1]},"mcast_querier":${c[0] == 'on' ? 1 : 0},"mcast_querier_state_ipv4":{}}]}]' > $d/v
printf '#!/bin/sh\necho "[{\\"linkinfo\\":{\\"info_data\\":{\\"mcast_snooping\\":1,\\"mcast_vlan_snooping\\":1}}}]"\n' > $d/ip; chmod +x $d/ip
ISP_TESTER_BRIDGE=$d/bridge ISP_TESTER_IP=$d/ip ISP_TESTER_NFT=/bin/false ${getenv('UCODE') ?? 'ucode'} -e '
import { querier_init, querier_tick, querier_none } from "${LIB}/querier.uc";
let out = [];
querier_init({ cfg: { iptv: { enabled: true, bridge: "br0", vlan: 10 }, querier: { mode: "unmanaged" } },
	emit: (l, a, s, t, d) => push(out, [ t, d.to, d.dur >= 700 ]), left_open: () => ({ ts: time() - 700, d: { vlan: 10 } }) });
querier_tick({ bridge: "br0" }, null);
querier_tick({ bridge: "br0" }, null);
printf("%J", [ out, querier_none() ]);'; rm -r $d`);
	eq(`querier ${c[0]}`, json(p.read('all')), [ c[2], c[0] == 'none' ]);
	p.close();
}

done('test_review28c_4');
