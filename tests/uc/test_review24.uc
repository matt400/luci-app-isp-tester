'use strict';

/* review round 24: start of the router, clock steps, WAN judgements, the
 * second router, notifications, port counters */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { bool } from '../../root/usr/share/isp-tester/lib/common.uc';
import { boot_init, su, boot_mark, run_start, restated } from '../../root/usr/share/isp-tester/lib/boot.uc';
import { clock_init, clk_fields, clk_fix_events } from '../../root/usr/share/isp-tester/lib/clock.uc';
import { event_msg } from '../../root/usr/share/isp-tester/lib/messages.uc';
import { notify_init, notify_known, notify_queue, notif } from '../../root/usr/share/isp-tester/lib/notify.uc';
import { wan_init, wan_shift, wan_load_at, wan_session, wansess, wl, bloat, bloat_tick, targets, wanst, check_wan_down } from '../../root/usr/share/isp-tester/lib/wan.uc';
import { pq, pq_read } from '../../root/usr/share/isp-tester/lib/portq.uc';
import { peer, peer_init, peer_event, peer_ingest, peer_tick, peer_out, peer_save, peer_load } from '../../root/usr/share/isp-tester/lib/peer.uc';
import { iptv_init, iptv, pw, port_watch, vl, igmp, chn, chn_kinds, is_data, sample_iptv } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let T = time(), evs = [], out = [];
let emit = (lvl, area, src, type, d, ts) => push(out, { ts: ts ?? time(), lvl, area, src, type, d: d ?? {} });
let types = () => map(out, (e) => e.type);

/* ---- what is the router's start */
boot_init({ cfg: { wan: {} }, events: () => evs, uptime_s: () => 60, ntp: () => ({}), targets: () => ({}), wansess: () => ({}) });
su.on = true; su.boot = T - 60;
let mark = (type, d) => { let e = { ts: T, lvl: 'err', type, d: d ?? {} }; boot_mark(e); return e.lvl; };
for (let t in [ 'cpu_high', 'proxy_down', 'proxy_restart', 'dns_fail', 'dns_server_bad', 'v6_if_down', 'v6_no_route', 'v6_pd_lost' ])
	eq(`router start: ${t}`, mark(t), 'info');
eq('router start: no PPPoE answer yet', mark('log', { kind: 'ppp_discovery' }), 'info');
eq('router start: igmpproxy without its interfaces', mark('log', { kind: 'proxy_log' }), 'info');
eq('out of memory is a fault also then', mark('log', { kind: 'oom' }), 'err');
eq('a refused login too', mark('log', { kind: 'ppp_auth' }), 'err');
su.on = false;

/* ---- a run restarted (Save & Apply): a fault that goes on is not logged twice */
run_start({ started: T - 30, why: 'stopped' });
for (let x in [ [ 'proxy_down', 'proxy' ], [ 'dns_fail', 'dns' ], [ 'dns_server_bad', '192.0.2.53' ], [ 'v6_pd_lost', 'ipv6' ], [ 'mem_low', 'router' ], [ 'sfp_los', 'sfp' ] ]) {
	evs = [ { ts: T - 20, type: x[0], src: x[1], d: {} } ];
	ok(`restart: ${x[0]} again`, restated({ ts: T, type: x[0], src: x[1], d: {} }));
}
evs = [ { ts: T - 20, type: 'v6_pd_lost', src: 'ipv6', d: {} }, { ts: T - 10, type: 'v6_no_route', src: 'ipv6', d: {} } ];
ok('restart: two faults of one source apart', restated({ ts: T, type: 'v6_pd_lost', src: 'ipv6', d: {} }));
evs = [];

/* ... but its end is sent */
let N = { notify: { enabled: true, min_level: 'err', lang: 'en' } };
notify_init({ cfg: N });
notif.open = {}; notif.pending = [];
notify_known({ ts: T, lvl: 'err', area: 'wan', src: 'wan', type: 'wan_down', d: {} });
eq('restart: the fault is not sent again', length(notif.pending), 0);
notify_queue({ ts: T + 5, lvl: 'warn', area: 'wan', src: 'wan', type: 'wan_up', d: { dur: 60 } });
eq('restart: "Internet back" is', length(notif.pending), 1);
notify_known({ ts: T, lvl: 'warn', area: 'system', src: 'router', type: 'mem_low', d: {} });
notify_queue({ ts: T + 5, lvl: 'info', area: 'system', src: 'router', type: 'mem_low_ok', d: { dur: 60 } });
eq('restart: not the end of a warning that is not sent', length(notif.pending), 1);

/* ---- the clock is set: which times belong to this boot */
eq('gap of a stopped monitor: all of it', clk_fields('data_gap', { why: 'stopped' }), [ 'ts', 'd.from', 'd.to' ]);
eq('gap over a reboot: its end and the boot', clk_fields('data_gap', { why: 'reboot' }), [ 'd.to', 'd.boot' ]);
clock_init({ events: () => evs });
evs = [ { ts: 1000, type: 'data_gap', d: { from: 1000, to: 1100, len: 100, why: 'crash' } }, { ts: 1100, type: 'collector_restart', d: { last: 1000 } } ];
for (let e in evs) e._fix = clk_fields(e.type, e.d);
clk_fix_events(50000);
eq('a crash before the clock was set: 100 s, not 14 h', [ evs[0].ts, evs[0].d.from, evs[0].d.len ], [ 51000, 51000, 100 ]);
eq('its last sign of life', evs[1].d.last, 51000);
evs = [];

/* ---- texts */
let z = event_msg({ ts: T, area: 'iptv', src: 'stream', type: 'stream_stall', d: { zap: 1, ch: 'Old', to_ch: 'New' } }, 'en');
ok('the new channel did not start: the new one is named', index(z, '[New]') > 0 && index(z, 'Old') < 0);
ok('a freeze: its channel', index(event_msg({ ts: T, area: 'iptv', src: 'stream', type: 'stream_stall', d: { ch: 'Old' } }, 'en'), '[Old]') > 0);
ok('"enabled" as the init script reads it', bool('enabled', false));

/* ---- WAN */
let W = { interval: 10, wan: { interface: 'wan', down_mbit: 100, up_mbit: 0, bloat_load: 70, bloat: true, bloat_ms: 30, loss_fail: 50, loss_warn: 5, ipv6: true, trace: false } };
wan_init({ cfg: W, emit });
bloat.peak_rx = bloat.peak_tx = 0;
wl.ring = [ [ T, 99e6, 0.2e6 ] ];
let l = wan_load_at(T, T);
eq('upload speed not known, the download full', [ l.full, l.max, l.dir, l.idle ], [ true, 99, 'down', false ]);
wl.ring = [ [ T, 1e6, 0.2e6 ] ];
l = wan_load_at(T, T);
eq('... and an idle download proves nothing', [ l.full, l.max, l.idle ], [ false, null, false ]);

wansess.up = true; wansess.uptime = 5000; wansess.since = T - 5000; wansess.was_up = true;
wan_session({ up: true, uptime: 3 });
ok('a session restarted between two checks: up since now', wansess.since >= T);
let since = wansess.since = T - 10;
wan_session({ up: true, uptime: 13 });
eq('the same session: since stays', wansess.since, since);

W.wan.down_mbit = 0;
bloat.ring = []; bloat.peak_rx = 0; bloat.peak_saved = T;
bloat_tick(T, 900e6, 1e6);
eq('one interval is not the 30 s speed of the line', bloat.peak_rx, 0);
bloat.ring = [];
bloat_tick(T + 10, 90e6, 1e6); bloat_tick(T + 20, 90e6, 1e6); bloat_tick(T + 30, 90e6, 1e6);
ok('30 s are', bloat.peak_rx > 80e6 && bloat.peak_rx < 100e6);

bloat.seen = { '192.0.2.1': 1000 };
wan_shift(500);
eq('clock step: the reading judged last moves too', bloat.seen['192.0.2.1'], 1500);

out = [];
targets['192.0.2.1'] = { active: true, fam: 4, state: 'ok', res: {}, label: 'gateway', host: '192.0.2.1' };
targets['2001:db8::1'] = { active: true, fam: 6, state: 'fail', res: {}, label: '2001:db8::1', host: '2001:db8::1' };
check_wan_down();
for (let k, t in targets) t.active = false;
check_wan_down();
eq('no ping values (collectd restarts): IPv6 is not "back"', types(), [ 'v6_down' ]);
for (let k, t in targets) { t.active = true; t.state = 'ok'; }
check_wan_down();
eq('... it is with the first answer', types(), [ 'v6_down', 'v6_up' ]);

/* ---- port counters: ethtool silent once, while the router starts */
let quiet = true, clock_m = 0;
pq.phys = () => true; pq.dsa = () => true; pq.swdrv = () => 'mt7530-mdio'; pq.kv = [ 6, 12 ]; pq.rd = () => '0';
pq.run = (a) => quiet ? '' : match(a, /^-i/) ? 'driver: dsa\n' : 'NIC statistics:\n     RxCrcErr: 3\n     TxBytes: 5\n     RxBytes: 6\n';
let r = pq_read('lan1', true);
eq('ethtool gave nothing: no data', r.c.crc_rx, null);
quiet = false;
pq.ports.lan1.p.t -= 61;
r = pq_read('lan1', true);
eq('a minute later: asked again, the chip\'s counters', [ r.src, r.c.crc_rx ], [ 'ethtool', 3 ]);

/* ---- the second router */
let P = { interval: 10, warn_window: 900, peer: { role: 'receive', port: 1 } };
peer_init({ cfg: P, hostname: 'OpenWrt', started: () => T - 3600, emit, store_event: () => null, save_events: () => null, events: () => [], maint_on: () => false });
peer.sk = { send: () => 1 };
peer.ipad = peer.opad = '';
peer_ingest({ h: 'OpenWrt', ep: 1, now: T, ev: [] }, { address: '192.0.2.7' });
eq('a second router of the same name: said', [ peer_out().err, peer_out().same_addr ], [ 'same_name', '192.0.2.7' ]);
eq('... not taken', length(keys(peer.peers)), 0);

peer.peers = { r2: { name: 'r2', ep: 5, last: 3, seen: time() - 200, online: true, iv: 120 } };
peer_save(true);
peer.peers = {};
peer_load();
out = [];
peer_tick(null);
eq('a sender reporting every 2 min is not lost after a restart here', types(), []);
peer.peers.r2.seen = time() - 700;
peer_tick(null);
eq('... it is after four of its intervals', types(), [ 'peer_lost' ]);

let g = peer_event({ ts: T, lvl: 'info', area: 'system', src: 'c', type: 'data_gap', d: { from: T - 50, to: T, boot: T - 20, why: 'reboot' } }, 'r2', 100);
eq('the boot time in its gap is moved too', g.d.boot, T + 80);

/* ---- IPTV: a group with TS and something else beside it is a channel */
let I = { interval: 10, warn_window: 900, iptv: { enabled: true, vlan: 0, device: 'eth9', direction: 'rx', min_kbps: 500, stall_after: 2, idle_after: 60, off_after: 15, dip_pct: 40,
	svc_kbps: 3000, sample_interval: 0, igmp: false, channels: {}, dec_labels: {} } };
iptv_init({ cfg: I, emit, recent_level: () => 'ok', events: () => [], save_events: () => null, querier_none: () => false, querier_query: () => null, querier_router: () => false });
chn.db = {};
chn_kinds({ groups: [ { grp: '239.1.1.1', av: 'video' } ], nonts: [ { grp: '239.1.1.1', idle: 1 }, { grp: '239.1.1.2', idle: 1 } ] });
eq('TS and FEC in one group: a channel; only non-TS: data', [ is_data('239.1.1.1'), is_data('239.1.1.2') ], [ false, true ]);

/* sampled once per interval: the device was away for a while */
let dev = (kbps) => ({ present: true, delta: { rx_bps: kbps * 1000, tx_bps: 0, rx_pps: 1, tx_pps: 0 } });
iptv.prev_m = 1; iptv.prev_w = 1;
sample_iptv({ present: false, delta: null });
eq('no reading: the next one starts anew', [ iptv.prev_m, iptv.prev_w ], [ null, null ]);

/* one failed read of the bridge */
I.iptv.vlan = 999; I.iptv.igmp = true;
vl.upstream = 'up0'; vl.bridge = 'brt'; vl.ports = [ 'up0', 'p1', 'p2' ];
vl.error = null; vl.mdb = [ { port: 'p1', grp: '239.1.1.1' }, { port: 'p2', grp: '239.1.1.1' } ];
pw.prev = null; pw.cand = {};
port_watch(T);
pw.cand['p2|239.1.1.1'] = { port: 'p2', grp: '239.1.1.1', t0: T - 20, flagged: true, how: 'expired' };
out = [];
let mdb = vl.mdb;
vl.mdb = null; vl.error = 'bridge_failed';
port_watch(T + 1);
vl.mdb = mdb; vl.error = null;
port_watch(T + 2);
eq('one failed read of the bridge: the port\'s "works again" still comes', types(), [ 'port_resume' ]);

done('test_review24');
