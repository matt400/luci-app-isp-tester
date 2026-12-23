'use strict';

/* fixes of review round 28: IPTV module, first half (lib/iptv.uc) */

import { eq, ok, done } from './t.uc';
import { now, mono } from '../../root/usr/share/isp-tester/lib/common.uc';
import { clock_init, clk, clk_check } from '../../root/usr/share/isp-tester/lib/clock.uc';
import { mdbw, mdb_read, MDB_TIMERS, iptv_init, iptv, igmp, tsq, chn, chn_kinds, chn_current, igmp_classify,
	vl, dec, dec_alone, dec_off_logged, mem } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let T = now(), evs = [], out = [];
const CFG = { interval: 10, iptv: { enabled: true, vlan: 20, igmp: true, igmp_query: false, decoders: true, dhcp: false, dec_labels: {}, channels: {},
	min_kbps: 500, stall_after: 2, off_after: 15, sample_interval: 1, dec_silence: 40, dec_off: 600 } };
iptv_init({ cfg: CFG, emit: (lvl, area, src, type, d, ts) => push(out, { ts: ts ?? now(), lvl, area, src, type, d: d ?? {} }),
	recent_level: () => 'ok', events: () => evs, save_events: () => null,
	querier_none: () => false, querier_query: () => null, querier_router: () => false });

const A = '239.1.1.1', B = '239.1.1.2', X = '239.1.1.3', G = '224.1.1.1', G2 = '224.1.1.2';
chn_kinds({ groups: [ { grp: A, av: 'video' }, { grp: B, av: 'video' }, { grp: X, av: 'video' }, { grp: G, av: 'none' }, { grp: G2, av: 'none' } ] });

/* ---- a freeze is no channel change because a group beside it came or went */
function classify(hist) {
	iptv.watch = A;
	igmp.hist = map(hist, (h) => ({ ts: T - 60 + h[0], before: h[1], after: h[2] }));
	igmp.groups = hist[length(hist) - 1][2];
	return igmp_classify(T - 60);
}
eq('the decoder joins a guide group with the stop: a freeze, not a channel change', classify([ [ 1, [ G, A ], [ G, G2, A ] ] ]), 'joined');
eq('another decoder switched off with the stop', classify([ [ 1, [ A, B ], [ A ] ] ]), 'joined');
eq('the channel dropped with the stop and joined again, the guide stays: an IGMP timeout',
	classify([ [ 1, [ G, A ], [ G ] ], [ 9, [ G ], [ G, A ] ] ]), 'left');
eq('the same without a guide (as before)', classify([ [ 1, [ A ], [] ], [ 9, [], [ A ] ] ]), 'left');
eq('a channel change', classify([ [ 1, [ G, A ], [ G, B ] ] ]), 'zap');
eq('a channel change, the old group still listed for 2 s', classify([ [ 0, [ A ], [ A, B ] ], [ 3, [ A, B ], [ B ] ] ]), 'zap');
eq('away and back', classify([ [ 0, [ G, A ], [ G, B ] ], [ 8, [ G, B ], [ G, A ] ] ]), 'zap');
eq('left with the stop, another channel later', classify([ [ 1, [ G, A ], [ G ] ], [ 8, [ G ], [ G, B ] ] ]), 'zap');

/* ---- during a freeze the guide that flows on is not the channel */
iptv.state = 'stalled'; iptv.watch = A; iptv.stall_zap = false;
igmp.groups = [ G, A ]; igmp.joined = { [G]: 0, [A]: 0 };
tsq.flow = { ts: now(), groups: [ { grp: G, kbps: 800, idle: 0 } ] };
eq('freeze beside the guide: the channel that stopped', chn_current(), A);
igmp.groups = [ G, B ]; igmp.joined = { [G]: 0, [B]: T - 5 };
eq('switched to another one meanwhile: that one', chn_current(), B);
iptv.state = 'idle'; igmp.groups = [ G, A ]; igmp.joined = { [G]: 0, [A]: 0 };
eq('no freeze: what flows', chn_current(), G);

/* ---- a decoder alone at the TV: the other one in standby has only its guide joined */
const M1 = 'aa:bb:cc:00:00:01', M2 = 'aa:bb:cc:00:00:02';
vl.bridge = 'brx0'; vl.upstream = 'upx0'; vl.ports = [ 'upx0', 'px1', 'px2' ];
dec.list = { [M1]: { mac: M1, port: 'px1', present: true, off: false }, [M2]: { mac: M2, port: 'px2', present: true, off: false } };
vl.mdb = [ { grp: A, port: 'px1', state: 'temp' }, { grp: B, port: 'px2', state: 'temp' } ];
ok('the other decoder watches: not alone', !dec_alone(M1, 'px1'));
vl.mdb = [ { grp: A, port: 'px1', state: 'temp' }, { grp: G, port: 'px2', state: 'temp' } ];
ok('the other one keeps only its guide joined: alone', dec_alone(M1, 'px1'));
mem.ts = now(); mem.hosts = { [M2]: { groups: { [G]: now() } } };
ok('the same by its own reports', dec_alone(M1, 'px1'));
mem.hosts[M2].groups[B] = now();
ok('it reports a channel: not alone', !dec_alone(M1, 'px1'));

/* ---- "logged as off already" is told by this router's own entries */
let own = (type, ts) => ({ ts, area: 'iptv', type, d: { mac: M1 } }), peer = (type, ts) => ({ ...own(type, ts), host: 'R2' });
evs = [ own('decoder_off', T - 90) ];
ok('off, logged by this router', dec_off_logged(M1));
evs = [ own('decoder_on', T - 900), peer('decoder_off', T - 88) ];
ok('off, logged only by the second router: not logged here', !dec_off_logged(M1));
evs = [ own('decoder_off', T - 95), peer('decoder_on', T - 93) ];
ok('the second router\'s "on" does not hide it', dec_off_logged(M1));

/* ---- a notice of the multicast table that comes just after the read */
let cb = null, n = 0, MDB = [ { grp: A, port: 'px1', vid: 20, state: 'temp' } ];
mdbw.rt = { const: { RTNLGRP_MDB: 26, RTM_NEWMDB: 84, RTM_DELMDB: 85 }, listener: (f) => { cb = f; return {}; } };
mdbw.read = () => MDB;
mdb_read('brx0', 20);
for (let i = 0; i < 4; i++) {
	MDB = [ { grp: `239.1.2.${i}`, port: 'px1', vid: 20, state: 'temp' } ];
	mdbw.m -= MDB_TIMERS;
	mdb_read('brx0', 20);
	cb({ cmd: 84 });
	mdb_read('brx0', 20);
}
ok('late notices are notices: no polling every second', mdbw.on);

/* ---- the clock set (first NTP answer more than an hour after the start): the
 * times this run counts from move with it */
let moved = [], fixed = 0;
clock_init({ events: () => evs, history: () => ({ t: [], s: {} }), history_min: () => ({ t: [], s: {} }), agg_shift: () => null,
	shift_started: () => { fixed++; }, shift_state: (by) => push(moved, by), reset_alive: () => null, emit: () => null, save_events: () => null, uptime_s: () => 9000 });
clk.on = false;
clk.off = time() - mono() - 7200;
clk_check();
eq('a trusted clock set forward: the running times moved, the log not', [ moved, fixed ], [ [ 7200 ], 0 ]);

done('test_review28_01');
