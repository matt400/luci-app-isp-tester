'use strict';

/* review round 25: durations over a restart, ends that never came, messages
 * waiting over a restart, the second router's outbox, the system log's rules */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { VARDIR, csv_text } from '../../root/usr/share/isp-tester/lib/common.uc';
import { boot_init, su, run, run_start, full_dur, boot_mark } from '../../root/usr/share/isp-tester/lib/boot.uc';
import { clock_init, clk_fix_events, clk_fields } from '../../root/usr/share/isp-tester/lib/clock.uc';
import { event_msg } from '../../root/usr/share/isp-tester/lib/messages.uc';
import { log_rule, log_again } from '../../root/usr/share/isp-tester/lib/logrules.uc';
import { trace_judge } from '../../root/usr/share/isp-tester/lib/parsers.uc';
import { ip_norm, wan_init, wanst, targets, sample_pings, ping_gone, bloat, bloat_out, check_wan_down } from '../../root/usr/share/isp-tester/lib/wan.uc';
import { notify_init, notify_queue, notify_line, notify_save, notify_load, notify_need, notif } from '../../root/usr/share/isp-tester/lib/notify.uc';
import { peer, peer_init, peer_tick, peer_out_save, peer_out_load } from '../../root/usr/share/isp-tester/lib/peer.uc';

fs.mkdir(VARDIR);
let T = time(), evs = [], out = [];
let emit = (lvl, area, src, type, d, ts) => push(out, { ts: ts ?? time(), lvl, area, src, type, d: d ?? {} });
let types = () => map(out, (e) => e.type);
let msg = (type, d, lang) => event_msg({ ts: T, area: 'wan', src: 'x', type, d }, lang ?? 'en');

/* ---- the length of a fault that went on over a restart of the collector */
boot_init({ cfg: { wan: {} }, events: () => evs, uptime_s: () => 50000, ntp: () => ({}), targets: () => ({}), wansess: () => ({}) });
let back = { ts: T, src: 'wan', type: 'wan_up', d: { dur: 40 } };
evs = [ { ts: T - 3600, src: 'wan', type: 'wan_down', d: {} } ];
eq('no run before: as counted', full_dur(back), null);
run_start({ started: T - 9000, why: 'stopped' });
eq('since its entry, not since the restart', full_dur(back), 3600);
evs = [ { ts: T - 3600, src: '192.0.2.1', type: 'target_degraded', d: {} }, { ts: T - 3000, src: '192.0.2.1', type: 'target_fail', d: {} } ];
eq('several levels of one trouble: from the first', full_dur({ ts: T, src: '192.0.2.1', type: 'target_ok', d: { dur: 5 } }), 3600);
evs = [ { ts: T - 3600, src: 'wan', type: 'wan_down', d: {} }, { ts: T - 3000, src: 'wan', type: 'wan_up', d: {} } ];
eq('ended before: nothing to add', full_dur(back), null);
evs = [];

/* ---- the first channel while the router starts */
su.on = true; su.boot = T - 60;
for (let t in [ 'join_slow', 'ts_errors', 'stream_jitter', 'tr290' ]) {
	let e = { ts: T, lvl: 'warn', type: t, d: {} };
	boot_mark(e);
	eq(`router start: ${t}`, e.lvl, 'info');
}
su.on = false;

/* ---- the clock set back over a gap */
clock_init({ events: () => evs });
evs = [ { ts: T, type: 'data_gap', d: { from: T, to: T + 60, len: 60, why: 'reboot' } } ];
evs[0]._fix = clk_fields('data_gap', evs[0].d);
clk_fix_events(-7200);
ok('a gap has no negative length', evs[0].d.len >= 0);
evs = [];

/* ---- the system log */
let ifs = { v4: 'wan', v6: [ 'wan6', 'wan_6' ] };
let l6 = (iface) => log_rule({ prog: 'odhcp6c', msg: 'Failed to send SOLICIT', iface }, ifs);
eq('DHCPv6 of the WAN', l6('wan6')?.[2], 'dhcp6_fail');
eq('... of another interface', l6('lte6'), null);
let st = {}, line = (t, m) => log_again(st, 'oom', { ts: t, msg: m });
eq('one OOM kill in three lines: one', [ line(T, 'collectd invoked oom-killer: gfp_mask=0x1'), line(T, 'oom-kill:constraint=NONE'),
	line(T + 1, 'Out of memory: Killed process 77 (collectd)') ], [ false, true, true ]);
eq('the next one is another', line(T + 2, 'uhttpd invoked oom-killer: gfp_mask=0x1'), false);

/* ---- small things */
eq('three channels in one CSV cell', csv_text('A, B, C'), 'A | B | C');
eq('one IPv6 address written in two ways', ip_norm('2001:DB8:0:0::1'), ip_norm('2001:db8::1'));
let j = trace_judge([ { n: 1, ip: '192.0.2.1', loss: 0 }, { n: 2, ip: '192.0.2.9', loss: 0 }, { n: 3, ip: null, loss: 100 }, { n: 4, ip: null, loss: 100 } ]);
eq('nothing answers after hop 2: from hop 3', j.first_bad, 3);

/* ---- texts */
ok('errors without a CRC counter: nothing about CRC', index(msg('errors', { dev: 'lan1', err: 4, crc: null }), 'CRC') < 0);
ok('with one: said', index(msg('errors', { dev: 'lan1', err: 4, crc: 0 }), 'CRC') > 0);
ok('snooping switched off is no querier again', index(msg('igmp_no_querier_ok', { vlan: 20, dur: 60, to: 'off' }), 'again') < 0);
ok('a querier again', index(msg('igmp_no_querier_ok', { vlan: 20, dur: 60, to: 'router' }), 'again') > 0);
ok('a port still down that came up for a moment', index(msg('link_flap', { dev: 'lan1', n: 1, down: 1 }), 'still no link') > 0);
ok('cable codes in Polish', index(msg('cable_test', { dev: 'lan1', pairs: [ { pair: 'A', code: 'Open Circuit', len: 3 } ] }, 'pl'), 'przerwa') > 0);
ok('IPv6 outage that became the Internet\'s', index(msg('v6_up', { dur: 60, all_down: true }), 'nothing answers') > 0);

/* ---- a target that is measured no more */
let W = { interval: 10, wan: { enabled: true, interface: 'wan', loss_fail: 50, loss_warn: 5, rtt_warn: 80, jitter_warn: 0, ipv6: true, trace: false,
	collectd_socket: '', rrd_dir: '/nonexistent', down_mbit: 100, up_mbit: 0, bloat: true, bloat_ms: 30, bloat_load: 70 } };
wan_init({ cfg: W, emit });
targets['192.0.2.7'] = { host: '192.0.2.7', label: '192.0.2.7', fam: 4, state: 'fail', active: false, res: null, since: T - 5000, bad_since: T - 5000, last_ts: T - 300 };
ping_gone();
eq('five minutes: may come back', types(), []);
targets['192.0.2.7'].last_ts = T - 2000;
sample_pings();
eq('taken out of collectd: its trouble is ended', types(), [ 'target_ok' ]);
eq('... when it was measured last, not as "OK again"', [ out[0].ts, out[0].d.no_data, out[0].d.dur ], [ T - 1999, true, 3000 ]);
ok('... and said so', index(event_msg(out[0], 'en'), 'not measured any more') > 0);
ping_gone();
eq('once', length(out), 1);
out = [];
targets['192.0.2.7'].state = 'fail'; wanst.down = T - 5000;
ping_gone();
eq('an Internet outage is ended by the first values', types(), []);
wanst.down = null;
delete targets['192.0.2.7'];

/* IPv6 alone was down, then everything */
out = [];
targets.a = { active: true, fam: 4, state: 'ok', res: {}, label: 'a', host: '192.0.2.1' };
targets.b = { active: true, fam: 6, state: 'fail', res: {}, label: 'b', host: '2001:db8::1' };
check_wan_down();
targets.a.state = 'fail';
check_wan_down();
let v6up = filter(out, (e) => e.type == 'v6_up')[0];
ok('the IPv6 outage has an end when IPv4 goes too', v6up?.d?.all_down);
wanst.down = wanst.v6_down = null;

/* the line's speed: one set, the other learned */
let b = bloat_out();
eq('speed: where each value is from', [ b.learned_rx, b.learned_tx ], [ false, true ]);

/* ---- notifications */
let N = { notify: { enabled: true, service: 'ntfy', url: 'https://ntfy.example/x', min_level: 'err', lang: 'en', token: '', chat_id: '' } };
notify_init({ cfg: N });
notif.open = {}; notif.pending = []; notif.skipped = 0;
let e1 = { ts: T, lvl: 'err', area: 'wan', src: 'wan', type: 'wan_down', d: {} };
notify_queue(e1);
let before = notify_line(notif.pending[0]);
e1.ts += 3600;
ok('a time put right before it is sent is right in the message', notify_line(notif.pending[0]) != before);
notify_save();
notif.pending = []; notif.open = {};
notify_load([ e1 ]);
eq('waiting over a restart: sent by the next run', length(notif.pending), 1);
ok('... its "back" too', length(keys(notif.open)) > 0);
notify_load([]);
eq('... once', length(notif.pending), 1);
for (let i = 0; i < 40; i++) notify_queue({ ts: T + i, lvl: 'err', area: 'wan', src: `s${i}`, type: 'wan_down', d: {} });
ok('left out: counted', notif.skipped > 0 && notif.skipped + length(notif.pending) == 41);
eq('what the settings lack', [ notify_need({ service: 'telegram', token: '', chat_id: '1' }), notify_need({ service: 'telegram', token: 'x', chat_id: '' }),
	notify_need({ service: 'ntfy', url: 'ntfy.example/x' }), notify_need(N.notify) ], [ 'no_token', 'no_chat', 'no_url', null ]);

/* ---- the second router */
let started = T - 3600;
let P = { interval: 10, warn_window: 900, peer: { role: 'send', port: 1, host: '192.0.2.1' } };
peer_init({ cfg: P, hostname: 'r2', started: () => started, emit, store_event: () => null, save_events: () => null, events: () => [], maint_on: () => false });
peer.out = [ { q: 1, e: { ts: T, lvl: 'err', area: 'ports', src: 'lan1', type: 'link_down', d: {} } } ];
peer_out_save();
peer.out = [];
peer_out_load();
eq('the outbox over a restart', map(peer.out, (x) => x.e.type), [ 'link_down' ]);

P.peer.role = 'receive';
peer.sk = { send: () => 1 };
out = [];
let r2 = (more) => ({ r2: { name: 'r2', ep: 5, last: 3, seen: T - 700, online: true, iv: 10, ...(more ?? {}) } });
peer.peers = r2();
started = T - 5;
peer_tick(null);
eq('this collector was stopped: the other one is not lost', types(), []);
started = T - 3600;
peer.peers = r2({ hb: { lvl: 'ok', maint: T + 600 } });
let res = peer_tick(null);
eq('silent during its own maintenance: information', [ out[0].type, out[0].lvl, out[0].d.maint, res.level ], [ 'peer_lost', 'info', 1, 'ok' ]);
out = [];
peer.peers = r2({ hb: { lvl: 'ok' } });
res = peer_tick(null);
eq('otherwise a warning', [ out[0].lvl, res.level ], [ 'warn', 'warn' ]);

/* ---- kept over a firmware upgrade: the key the other device knows, the closed
 * suggestions, the user's own querier script */
let keep = split(fs.readfile(`${replace(sourcepath(0, true) ?? '.', /\/$/, '')}/../../root/lib/upgrade/keep.d/luci-app-isp-tester`) ?? '', '\n');
ok('sysupgrade keeps the push key', index(keep, '/etc/dropbear/isp_tester_push_key') >= 0);
ok('... and /etc/isp-tester', index(keep, '/etc/isp-tester/') >= 0);

done('test_review25');
