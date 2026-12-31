'use strict';

/* fixes of review round 26 */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { VARDIR, now } from '../../root/usr/share/isp-tester/lib/common.uc';
import { notif, notify_init, notify_queue, notify_save, notify_load } from '../../root/usr/share/isp-tester/lib/notify.uc';
import { iptv_init, igq, tsq, igmpq_check, dec_is_quiet, igq_expired } from '../../root/usr/share/isp-tester/lib/iptv.uc';
import { peer_init, peer_event } from '../../root/usr/share/isp-tester/lib/peer.uc';
import { wan_init, dns, sample_dns, v6s, refresh_wan6 } from '../../root/usr/share/isp-tester/lib/wan.uc';

/* ---- "back" after settings were saved during an outage already reported */
notify_init({ cfg: { notify: { enabled: true, min_level: 'err', service: 'ntfy', url: '', lang: 'en', cooldown: 300 } }, hostname: 'r' });
let t = now();
notify_queue({ ts: t - 100, lvl: 'err', area: 'wan', src: 'netifd', type: 'wan_if_down', d: {} });
notif.pending = [];            /* sent */
notif.last = t - 90;
notify_save();
notif.open = {}; notif.last = 0;
notify_load([]);
eq('the cooldown goes on', notif.last, t - 90);
notify_queue({ ts: t, lvl: 'info', area: 'wan', src: 'netifd', type: 'wan_if_up', d: {} });
eq('its end is sent by the next run', map(notif.pending, (p) => p.e.type), [ 'wan_if_up' ]);
notif.pending = []; notif.open = {};
notify_save();
ok('nothing sent and nothing waiting: no file', fs.stat(`${VARDIR}/notify.pending`) == null);

/* ---- a hanging helper is no silence of the operator */
let evs = [], ats = [];
iptv_init({ cfg: { iptv: { igmp: true, igmp_query: true, vlan: 10, dec_silence: 40 }, querier: { mode: 'unmanaged' } },
	emit: (lvl, area, src, typ, d, ts) => { push(evs, typ); push(ats, ts); }, querier_router: () => false, querier_none: () => false, querier_query: () => null });
igq.on = true; igq.ever = true; igq.ivals = [ 20, 20, 20, 20 ]; igq.max_resp = 100;
igq.last_ts = t - 70; igq.since = t - 1000;
tsq.flow = { ts: t - 60, groups: [] };
igmpq_check(t);
eq('the helper has not reported for a minute: not judged', evs, []);
ok('nor are the memberships taken for expired', !igq_expired(t));
tsq.flow = { ts: t, groups: [] };
igmpq_check(t);
eq('it reports and there was no query: silent', evs, [ 'igmp_noquery' ]);
eq('dated in whole seconds', [ type(ats[0]), ats[0] ], [ 'int', t - 30 ]);

/* ---- a decoder that speaks only when it answers a query (every ~125 s) */
igq.ivals = [ 125, 125, 125, 125 ];
eq('quiet beyond its rhythm only', map([ null, t - 60, t - 130, t - 400 ], (q) => dec_is_quiet({ quiet_from: q }, t)), [ false, false, false, true ]);

/* ---- the second router's entries whose type has a digit */
peer_init({ cfg: { peer: { role: 'receive' } }, events: () => [] });
for (let typ in [ 'v6_down', 'v6_pd_lost', 'tr290', 'stream_stall' ])
	eq(`second router: ${typ}`, peer_event({ ts: t, lvl: 'warn', area: 'wan', src: 'x', type: typ, d: {} }, 'r2', 0)?.type, typ);
eq('not a type', peer_event({ ts: t, lvl: 'warn', area: 'wan', src: 'x', type: '<b>', d: {} }, 'r2', 0), null);

/* ---- faults that could not end any more */
let we = [], netifd = [];
let wcfg = { wan: { enabled: true, ipv6: true, interface: 'wan', interface6: '', ra_after: 0 }, logread: false, interval: 10,
	dns: { enabled: true, dump: 0, warn_pct: 10, min_queries: 5 }, iptv: {} };
wan_init({ cfg: wcfg, emit: (lvl, area, src, typ, d) => push(we, typ), ubus: () => null, ubus_drop: () => null, ubus_objects: () => netifd });
dns.srv['192.0.2.53'] = { ts: t, sent: 20 };
dns.srv_bad['192.0.2.53'] = true;
dns.allow = { src: 'wan', list: [ '192.0.2.54' ] };
dns.dump_ts = t;
sample_dns();
eq('a bad DNS server taken out of the settings: ended', [ we, length(keys(dns.srv)) ], [ [ 'dns_server_ok' ], 0 ]);

we = [];
v6s.iface = 'wan6'; v6s.found = true; v6s.up = true; v6s.was_up = true; v6s.pd_seen = true;
v6s.prefixes = [ '2001:db8::/56' ]; v6s.pd_lost = t - 100; v6s.next_m = null;
refresh_wan6();
eq('one look without the interface: nothing', we, []);
v6s.next_m = null;
refresh_wan6();
eq('netifd does not answer: nothing known', we, []);
netifd = [ 'network.interface.wan' ];
v6s.next_m = null;
refresh_wan6();
eq('the DHCPv6 interface removed: its open fault is ended', [ sort(we), v6s.pd_lost, v6s.up ], [ [ 'v6_if_down', 'v6_pd_back' ], null, false ]);

done('test_review26');
