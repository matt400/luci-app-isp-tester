'use strict';

/* The helper's list of losses in the collector (round 33, D): when and how much,
 * whose zap hides what, how much of the time the picture was judged */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { VARDIR, now, mono } from '../../root/usr/share/isp-tester/lib/common.uc';
import { iptv_init, iptv, tsq, igmp, chn, tsm_read, loss_ingest, loss_of, loss_fields, zap_mutes, late_run } from '../../root/usr/share/isp-tester/lib/iptv.uc';
import { event_msg } from '../../root/usr/share/isp-tester/lib/messages.uc';

const A = '239.1.1.1', B = '239.1.1.2', C2 = '239.1.1.3';
let evs = [], cfg = { interval: 10, err_cooldown: 60, warn_window: 900, iptv: { enabled: true, channels: {}, vlan: 10, quality: true, names: false, q_warn: 1, q_fail: 50, q_gap: 0, q_repeat: 3, df_warn: 100, sample_interval: 1, igmpq: false, dhcp: false } };
iptv_init({ cfg, emit: (lvl, area, src, type, d, ts) => push(evs, { lvl, area, src, type, d, ts: ts ?? now() }), events: () => evs, save_events: () => null });
chn.db = { [A]: { name: 'TV A' }, [B]: { name: 'TV B' } };
iptv.state = 'playing';

let pid = 77, g = (grp, id, o) => ({ grp, id, age: 500, idle: 0, kbps: 8000, pps: 700, cc: 0, lost: 0, tei: 0, gaps: 0, rtp: false, rtp_lost: 0, reord: 0, dup: 0, df: [], mlr: [], psi: {}, av: 'video', rep_age: -1, ...(o ?? {}) });
tsq.proc = { pid: () => pid };
tsq.started = now() - 600;
let read = (groups, o) => {
	fs.writefile(`${VARDIR}/tsmon.json`, sprintf('%J', { v: 1, pid, ts: now(), up: 600, drops: 0, groups, loss: [], jrn: [], ...(o ?? {}) }));
	tsm_read();
};
let L = (s, dt, o) => ({ s, k: 'L', grp: A, w: now() + dt + 0.25, ms: 20, n: 5, rtp: 0, sn: -1, lo: 0, hi: 0, delay: 0, pids: [ 256 ], ...(o ?? {}) });
let of = (t) => filter(evs, (e) => e.type == t);

/* ---- the time of the loss, not of the reading */
read([ g(A, 1), g(B, 2) ]);
tsq.read_t = now() - 10;
read([ g(A, 1, { cc: 3, lost: 15 }), g(B, 2) ], { loss: [ L(1, -7, { lo: 40, hi: 60, pids: [ 256, 257, 0 ] }), L(2, -5) ] });
let e = of('ts_errors')[0], t = now();
ok('dated by the first loss', e && t - e.ts >= 6 && t - e.ts <= 8);
eq('each with its time, the packets by the stream\'s clock, one larger loss', [ length(e.d.at), e.d.lo, e.d.hi, e.d.pids, e.d.win ], [ 2, 40, 60, 3, 3 ]);
ok('"at least"', index(event_msg(e, 'en'), 'at least 40 IPTV packets lost') > 0);

/* ---- RTP: exact, by the numbers */
evs = []; tsq.last_ev = {}; tsq.last_lvl = {}; tsq.pend = {}; tsq.win = [];
read([ g(A, 1, { cc: 6, lost: 30, rtp: true, rtp_lost: 16 }), g(B, 2) ], { loss: [ L(3, -1, { rtp: 16, sn: 100, lo: 90, hi: 130 }) ] });
e = of('ts_errors')[0];
eq('numbers instead of a guess', [ e.d.rtp, e.d.sn, e.d.lo ], [ 16, 100, null ]);
ok('... and said so', index(event_msg(e, 'pl'), 'zgubione datagramy IPTV: 16 w') > 0);

/* ---- wrong order, twice: no loss; a loss the counters do not show: possible */
evs = [];
read([ g(A, 1, { cc: 6, lost: 30, rtp: true, rtp_lost: 16, reord: 4, dup: 1 }), g(B, 2) ], { loss: [ L(4, -4, { k: 'S', n: 0, lo: 98, hi: 120 }) ] });
eq('entries of their own, no warning', map(evs, (x) => [ x.type, x.lvl, x.d.n ]), [ [ 'ts_order', 'info', 4 ], [ 'ts_maybe', 'info', 1 ] ]);
read([ g(A, 1, { cc: 6, lost: 30, rtp: true, rtp_lost: 16, reord: 9, dup: 1 }), g(B, 2) ], { loss: [ L(4, -4, { k: 'S', n: 0, lo: 98, hi: 120 }) ] });
eq('not again at every reading', length(evs), 2);

/* ---- again and again, and the counters never saw one: an uneven channel */
let S = (s, dt) => L(s, dt, { k: 'S', n: 0, lo: 98, hi: 120 });
let many = (loss) => {
	evs = []; tsq.may = tsq.may_at = tsq.may_vis = null; tsq.loss = []; tsq.loss_s = 0; pid++;
	read([ g(A, 1), g(B, 2) ], { loss });
	return map(of('ts_maybe'), (x) => x.d.n);
};
eq('one or two are told', [ many([ S(1, -9) ]), many([ S(1, -9), S(2, -6) ]) ], [ [ 1 ], [ 2 ] ]);
eq('three and no other loss are not', many([ S(1, -9), S(2, -6), S(3, -4) ]), []);
eq('... with a loss the counters saw they are', many([ S(1, -9), S(2, -6), S(3, -4), L(4, -5) ]), [ 3 ]);

/* ---- the helper lost packets itself: not judged, and that is counted */
evs = []; tsq.known = null; tsq.last_ev = {}; tsq.pend = {};
tsq.read_t = now() - 10;
read([ g(A, 1, { cc: 90, lost: 300, reord: 9, dup: 1, rtp_lost: 16 }), g(B, 2) ], { drops: 40 });
eq('no loss of the ISP\'s, ten seconds unknown', [ of('ts_errors'), tsq.known.un >= 9, tsq.known.un == tsq.known.all ], [ [], true, true ]);
tsq.read_t = now() - 10;
read([ g(A, 1, { cc: 90, lost: 300, reord: 9, dup: 1, rtp_lost: 16 }), g(B, 2) ], { drops: 40 });
ok('... then half of the time is known', tsq.known.un * 2 <= tsq.known.all + 2);

/* ---- one decoder zaps from B to C: what A loses is a loss */
let zap = (jrn) => {
	evs = []; tsq.last_ev = {}; tsq.last_lvl = {}; tsq.pend = {}; tsq.win = []; tsq.seen = {}; tsq.jrn = []; tsq.jrn_s = 0; tsq.jrn_pid = null; tsq.jrn_gaps = []; pid++;
	igmp.hist = [];
	read([ g(A, 1), g(B, 2) ], { drops: 0 });
	tsq.jrn_gaps = [];
	igmp.hist = [ { ts: now(), before: [ A, B ], after: [ A, C2 ] } ];
	read([ g(A, 1, { cc: 9, lost: 40 }), g(B, 2, { cc: 5, lost: 20 }), g(C2, 3, { age: 1 }) ], { jrn, loss: [ L(1, -1), L(2, -1, { grp: B }) ] });
	return map(of('ts_errors'), (x) => x.d.grp);
};
let J = (s, k, grp, h, dt) => ({ s, k, grp, h, w: now() + (dt ?? -1) });
eq('told by who sent the messages', zap([ J(1, 'R', A, 1, -60), J(2, 'R', B, 2, -60), J(3, 'L', B, 2), J(4, 'R', C2, 2) ]), [ A ]);
eq('the same decoder had both: as before', zap([ J(1, 'R', A, 2, -60), J(2, 'R', B, 2, -60), J(3, 'L', B, 2), J(4, 'R', C2, 2) ]), []);
eq('not known who: as before', zap([ J(1, 'R', A, -1, -60), J(2, 'R', C2, -1) ]), []);
eq('no messages seen at all: as before', zap([]), []);

/* ---- read late: jitter is not judged */
evs = [];
tsq.seen = { [`${pid}:1`]: {} }; igmp.hist = [];
read([ g(A, 1, { df: [ 300, 300, 300 ], mlr: [ 0, 0, 0 ] }) ], { delay_ms: 400 });
eq('the router was behind: not the ISP\'s jitter', of('stream_jitter'), []);
read([ g(A, 1, { df: [ 300, 300, 300 ], mlr: [ 0, 0, 0 ] }) ], { delay_ms: 3 });
eq('... else it is', length(of('stream_jitter')), 1);

done('test_losses');
