'use strict';

/* fixes of review round 28: what the overview's card is told, the time zone */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { event_msg } from '../../root/usr/share/isp-tester/lib/messages.uc';
import { wan_init, bloat, bloat_tick, targets, dns, sample_dns } from '../../root/usr/share/isp-tester/lib/wan.uc';

let evs = [];
wan_init({ emit: (lvl, area, src, type, d, ts) => push(evs, { type, d }), ubus_drop: () => null,
	cfg: { interval: 10, logread: false, dns: { enabled: true, warn_pct: 20, min_queries: 5, dump: 0 },
		wan: { interface: 'wan', bloat: true, bloat_ms: 30, bloat_load: 80, down_mbit: 100, up_mbit: 100 } } });

/* ---- bufferbloat: the load it was seen at, not that of the last reading */
let far = targets['192.0.2.1'] = { host: '192.0.2.1', label: '192.0.2.1', fam: 4, active: true, state: 'ok' };
let bt = time() - 800;
bloat.peak_saved = bt;
let reading = (rtt, bps) => {
	bt += 30;
	far.res = { ts: bt, rtt, loss: 0 };
	for (let j = 20; j >= 0; j -= 10) bloat_tick(bt - j, bps, 1e6);
};
for (let i = 0; i < 7; i++) reading(10, 1e6);
for (let i = 0; i < 3; i++) reading(110, 95e6);
reading(12, 1e6);
eq('bufferbloat just ending: still named with the full link', [ bloat.active, bloat.bad?.load, bloat.bad?.dir, bloat.last.load ], [ true, 95, 'down', 1 ]);

/* ---- DNS failing, then a minute without a query: no "0% get no answer" */
let f = `/tmp/ispt-dns-${time()}.json`;
let stats = (fwd, unans) => fs.writefile(f, sprintf('%J', { dns_queries_forwarded: fwd, dns_unanswered: unans }));
dns.allow = { src: 'wan', list: [] };
if (getenv('ISP_TESTER_DNSMASQ') == null) {
	/* (the file's name comes from the environment: this test once more) */
	system(`ISP_TESTER_DNSMASQ=${f} ${getenv('UCODE') || fs.readlink('/proc/self/exe')} -L "$PWD/tests/uc/stub/*.uc" tests/uc/test_review28_08.uc`) == 0 || ok('DNS part', false);
}
else {
	f = getenv('ISP_TESTER_DNSMASQ');
	stats(100, 0); sample_dns();
	stats(120, 12);
	/* (a ping answered since then: the line works, it is the DNS) */
	for (let h, x in targets) if (x.res) { x.active = true; x.res.ts = time() + 1; x.res.loss = 0; }
	let r = sample_dns();
	eq('DNS failing', [ r.bad, r.bad_pct ], [ true, 60 ]);
	/* the minute is over, the household asleep */
	for (let x in dns.win) x.ts -= 70;
	r = sample_dns();
	eq('no queries: the share that was seen', [ r.bad, r.last.pct, r.bad_pct ], [ true, 0, 60 ]);
	fs.unlink(f);
}

/* ---- another SFP module: nobody saw the light come back */
for (let l in [ 'en', 'pl' ])
	for (let t in [ 'sfp_los_ok', 'sfp_rx_drop_ok', 'sfp_alarm_ok' ])
		eq(`${t} (${l})`, event_msg({ type: t, area: 'wan', src: 'sfp', d: { dev: 'eth1', dur: 300, no_data: true } }, l),
			event_msg({ type: 'sfp_gone_ok', area: 'wan', src: 'sfp', d: { dev: 'eth1', dur: 300, no_data: true } }, l));

/* ---- the router's time zone set by hand, its name left at UTC */
global.ISPT_TEST = { rundir: '/tmp', vardir: '/tmp', pidfile: '/dev/null' };
loadfile('root/usr/share/rpcd/ucode/luci.isp_tester')();
let z = global.ISPT_TEST.zone_name;
eq('UTC beside another zone: not the name, the offset', z('UTC', 'CET-1CEST,M3.5.0,M10.5.0/3'), null);
eq('really UTC', [ z('UTC', 'UTC'), z('UTC', 'GMT0'), z('UTC', 'UTC0'), z('Etc/UTC', '<+00>0'), z('UTC', null) ], [ 'UTC', 'UTC', 'UTC', 'Etc/UTC', 'UTC' ]);
eq('a name set in LuCI stays', [ z('America/New York', 'EST5EDT,M3.2.0,M11.1.0'), z('Europe/Warsaw', 'CET-1CEST,M3.5.0,M10.5.0/3') ], [ 'America/New_York', 'Europe/Warsaw' ]);
eq('no name', [ z(null, 'CET-1'), z('a b;c', 'CET-1') ], [ null, null ]);

done('test_review28_08');
