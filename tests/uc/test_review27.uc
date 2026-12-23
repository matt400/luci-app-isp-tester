'use strict';

/* fixes of review round 27 */

import { eq, ok, done } from './t.uc';
import { now, mono } from '../../root/usr/share/isp-tester/lib/common.uc';
import { event_msg } from '../../root/usr/share/isp-tester/lib/messages.uc';
import { lm, lm_note, lm_watch, lm_take, lm_down } from '../../root/usr/share/isp-tester/lib/linkmon.uc';
import { notif, notify_init, notify_queue } from '../../root/usr/share/isp-tester/lib/notify.uc';
import { peer, peer_init, peer_tick, peer_shift } from '../../root/usr/share/isp-tester/lib/peer.uc';
import { wan_init, wanst, targets, check_wan_down, ping_judge, v6s, v6_session } from '../../root/usr/share/isp-tester/lib/wan.uc';
import { iptv_init, iptv, igmp, tsq, mem, sample_iptv, leave_with_stop, lv_rejoined } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let T = now(), out = [];
let emit = (lvl, area, src, type, d, ts) => push(out, { ts: ts ?? now(), lvl, area, src, type, d: d ?? {} });
let types = () => map(out, (e) => e.type);

/* ---- a port without a link: a change of its flags is no new "went down" */
lm_watch([ 'lan1' ]);
lm_down('lan1');
lm_note('lan1', 0, T, 10);
eq('flags of a port that is down: nothing new', lm_take('lan1')?.n, 0);
lm_note('lan1', 1, T, 20);
lm_note('lan1', 0, T + 1, 21);
eq('a link that came and went: one', lm_take('lan1')?.n, 1);
lm_down('lan2');
ok('a port not watched is not kept', lm.ev.lan2 == null);

/* ---- a freeze, settings saved, the next run sees the stream start */
notify_init({ cfg: { notify: { enabled: true, min_level: 'err', service: 'ntfy', url: '', lang: 'en', cooldown: 0 } }, hostname: 'r' });
let st = (d) => ({ ts: T, lvl: 'info', area: 'iptv', src: 'stream', type: 'stream_start', d });
notify_queue(st({}));
eq('a stream start alone is not sent', length(notif.pending), 0);
notify_queue({ ts: T - 60, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: {} });
notif.pending = [];
notify_queue(st({ svc: 1 }));
eq('decoders fetching data: the channel is not back', length(notif.pending), 0);
notify_queue(st({}));
eq('the stream is back: sent', map(notif.pending, (p) => p.e.type), [ 'stream_start' ]);
for (let l in [ 'en', 'pl' ]) ok(`its text (${l})`, index(event_msg(st({}), l), 'stream_start') < 0);

/* ---- logged again: it outlasted the router's start */
let sd = (l) => event_msg({ ts: T, lvl: 'err', area: 'wan', src: 'wan', type: 'wan_down', d: { still: 1 } }, l);
ok('the message says so', index(sd('en'), 'still down') > 0 && index(sd('pl'), 'nadal nie') > 0);

/* ---- the second router's maintenance, by its own clock (an hour behind) */
peer_init({ cfg: { interval: 10, warn_window: 900, peer: { role: 'receive', port: 1 } }, hostname: 'r1', started: () => T - 7200, emit,
	store_event: () => null, save_events: () => null, events: () => [], maint_on: () => false });
peer.sk = { send: () => 1 };
let r2 = (until, off) => ({ r2: { name: 'r2', ep: 5, last: 3, seen: T - 700, online: true, iv: 10, off, hb: { lvl: 'ok', maint: until } } });
peer.peers = r2(T - 3600 + 600 - 100, 3600 - 100);
for (let k in [ 'seen' ]) peer.peers.r2[k] -= 100;
peer_shift(100);
peer_tick(null);
eq('its clock an hour behind: still in maintenance', [ out[0].type, out[0].lvl ], [ 'peer_lost', 'info' ]);
out = [];
peer.peers = r2(T + 3600 - 5000, -3600);
peer_tick(null);
eq('an hour ahead: its maintenance was over', out[0].lvl, 'warn');

/* ---- WAN */
let wcfg = { interval: 10, wan: { interface: 'wan', gateway: '192.0.2.1', loss_warn: 1, loss_fail: 50, rtt_warn: 80, jitter_warn: 0,
	trace: false, ping_per_read: 30, ping_read_s: 30, ipv6: true }, dns: { warn_pct: 10 } };
wan_init({ cfg: wcfg, emit });
out = [];
targets['192.0.2.1'] = { active: true, fam: 4, state: 'ok', res: {}, label: 'gateway', host: '192.0.2.1' };
targets['2001:db8::1'] = { active: true, fam: 6, state: 'fail', res: {}, label: 'v6', host: '2001:db8::1' };
check_wan_down();
targets['2001:db8::1'].active = false;
check_wan_down();
eq('IPv6 not measured for a moment: nothing yet', types(), [ 'v6_down' ]);
wanst.v6_gone -= 700; wanst.v6_down -= 1000;
check_wan_down();
eq('taken out of the measurements: ended, how is not known', [ types(), out[1]?.d?.no_data, wanst.v6_down ], [ [ 'v6_down', 'v6_up' ], true, null ]);
ok('its text', index(event_msg(out[1], 'en'), 'not measured') > 0);

for (let k in keys(targets)) delete targets[k];
let rt = T - 60;
let rd = (ping, loss) => ping_judge({ '192.0.2.1': { ts: ++rt, ping, ping_droprate: loss, ping_stddev: 0.3 } });
rd(5, 0);
let tg = targets[keys(targets)[0]];
ok('a reading kept', tg.res != null);
rd(null, null);
ok('one without values: the last one stands', tg.res != null);
tg.res.ts -= 400;
rd(null, null);
eq('... not for ever', tg.res, null);

/* the prefix comes a moment after the address */
let P6 = [ { address: '2001:db8:1::', mask: 56 } ], gw = [ { target: '::', mask: 0, nexthop: 'fe80::1' } ];
let six = (pd) => ({ up: true, 'ipv6-prefix': pd, 'ipv6-address': [ { address: '2001:db8::5', mask: 64 } ], route: gw });
v6s.iface = 'wan6'; v6s.up = null;
v6_session(six(P6));
v6_session({ up: false });
out = [];
v6_session(six([]));
v6_session(six(P6));
eq('after a reconnect: no "prefix lost"', filter(types(), (t) => match(t, /pd/)), []);
v6_session(six([]));
v6_session(six([]));
eq('gone at two readings: lost', filter(types(), (t) => match(t, /pd/)), [ 'v6_pd_lost' ]);
v6_session(six(P6));
eq('and back', filter(types(), (t) => match(t, /pd/)), [ 'v6_pd_lost', 'v6_pd_back' ]);

/* ---- IPTV: the decoder's report and leave within the same second */
let icfg = { interval: 10, logread: false, iptv: { enabled: true, igmp: true, igmp_query: true, vlan: 10, sample_interval: 1, min_kbps: 500, stall_after: 3, off_after: 60,
	idle_after: 600, dec_silence: 0, device: 'nodev', channels: {} }, querier: { mode: 'unmanaged' }, wan: {}, ports: [] };
iptv_init({ cfg: icfg, emit, devstate: {}, recent_level: () => 'ok', events: () => out, save_events: () => null, querier_router: () => false, querier_none: () => false, querier_query: () => null });
const G = '239.1.1.1';
iptv.watch = G;
tsq.jrn_on = true; tsq.jrn_t = now();
tsq.jrn = [ { k: 'R', grp: G, ts: T + 0.2 }, { k: 'L', grp: G, ts: T + 0.7 } ];
mem.hosts = null;
iptv.lv = leave_with_stop(T);
ok('the leave is found', iptv.lv != null);
ok('the report before it is no "asked for again"', !lv_rejoined());
push(tsq.jrn, { k: 'R', grp: G, ts: T + 0.9 });
ok('one after it is', lv_rejoined());
iptv.lv = null;

/* ---- a freeze, and then no readings at all */
out = [];
iptv.state = 'stalled'; iptv.stall_zap = false; iptv.stall_m = mono() - 500; iptv.nr_m = mono() - 400;
sample_iptv({});
eq('the freeze has an end', [ types(), out[0]?.d?.no_data, iptv.state ], [ [ 'stream_lost' ], true, 'idle' ]);
ok('... of the time it was seen', out[0]?.d?.dur >= 99 && out[0]?.d?.dur <= 101);

done('test_review27');
