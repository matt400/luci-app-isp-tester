'use strict';

/* fixes of review round 28: the stream state machine (lib/iptv.uc) */

import { eq, ok, done } from './t.uc';
import { mono } from '../../root/usr/share/isp-tester/lib/common.uc';
import { iptv_init, iptv_update, iptv, igmp, tsq, chn, mem, vl, jrn_zap, stall_ev, sample_iptv, tsm_read, TSQ_STATE } from '../../root/usr/share/isp-tester/lib/iptv.uc';
import * as fs from 'fs';

let evs = [];
const CFG = { interval: 10, warn_window: 900, err_cooldown: 600, peer: {}, iptv: { enabled: true, dhcp: true, dec_labels: {}, channels: {}, min_kbps: 500,
	stall_after: 2, idle_after: 60, off_after: 15, dip_pct: 40, svc_kbps: 3000, igmp: true, vlan: 10, sample_interval: 1, df_warn: 100, q_warn: 1, q_fail: 50, q_gap: 0 } };
iptv_init({
	cfg: CFG,
	emit: (lvl, area, src, type, d, ts) => { push(evs, { ts: ts ?? time(), lvl, area, src, type, d: d ?? {} }); },
	recent_level: () => 'ok', events: () => evs, save_events: () => null, querier_none: () => false, querier_query: () => null, querier_router: () => false
});

const A = '239.9.0.1', B = '239.9.0.2', G = '224.9.9.9';
function reset(groups, seen) {
	for (let k in [ 'svc_end', 'svc_t1', 'watch', 'typ', 'low_m', 'low_w', 'lv', 'tmin', 'start_ev', 'avg_ch', 'chan_m', 'acc' ]) iptv[k] = null;
	for (let k in [ 'zap', 'stall_zap', 'svc', 'svc_q', 'unid', 'held', 'pend', 'unw', 'dip', 'sess_named', 'sess_av' ]) iptv[k] = false;
	iptv.state = 'idle'; iptv.svc_until = 0;
	igmp.hist = []; igmp.groups = groups; igmp.joined = {}; igmp.seen = seen;
	tsq.flow = null; tsq.first = {}; tsq.jrn = []; tsq.jrn_on = false; mem.hosts = null;
	vl.bridge = 'brt'; vl.upstream = null;
	chn.db = { [A]: { name: 'TVA', kind: 'tv' }, [B]: { name: 'TVB', kind: 'tv' }, [G]: { kind: 'data' } };
	evs = [];
}
/* list: [ group, kbit/s, idle ] */
function flows(list) { tsq.flow = { ts: time(), groups: map(list, (x) => ({ grp: x[0], kbps: x[1], idle: x[2] ?? 0 })) }; }
function groups(w, l) {
	push(igmp.hist, { ts: w, before: igmp.groups, after: l });
	for (let g in l) if (index(igmp.groups, g) < 0) igmp.joined[g] = w;
	igmp.groups = l;
}
let w0;
/* fn(i, w) sets what flows and is joined, and gives the second's bitrate */
function run(n, fn) {
	w0 = time() - 4000;
	for (let i = 0; i < n; i++) {
		let w = w0 + i + 1, k = fn(i, w);
		iptv_update(k, i + 1, w, i, w - 1);
	}
}
let types = () => map(evs, (e) => e.type);

/* ---- a channel change with a moment between the leave and the join */
let slow = (gone, data) => {
	reset([ A ], true);
	run(40, (i, w) => {
		if (i == 0) flows([ [ A, 9000 ] ]);
		if (i == 20) { flows([]); if (gone) groups(w, []); }
		if (i == 22) groups(w, [ B ]);
		if (i == data) flows([ [ B, 8000 ] ]);
		return (i >= 20 && i < data) ? 0 : 9000;
	});
	return types();
};
eq('the new channel joined 2 s after the old one was left: no freeze', slow(true, 22), [ 'stream_start' ]);
eq('... and its data 2 s later', slow(true, 24), [ 'stream_start' ]);
eq('... the old one still listed by the bridge until then', slow(false, 22), [ 'stream_start' ]);

/* ---- the change seen on the wire only: the bridge does not snoop, its list
 * of groups is always empty */
let wire = (grps, seen, data) => {
	reset(grps, seen);
	run(50, (i, w) => {
		if (i == 0) flows([ [ A, 9000 ] ]);
		if (i == 19) flows([ [ A, 9000 ] ]);
		if (i == 20) {
			flows([]);
			tsq.jrn_on = true; tsq.jrn_t = time();
			tsq.jrn = [ { ts: w - 0.9, k: 'L', grp: A }, { ts: w - 0.8, k: 'R', grp: B } ];
			if (seen) groups(w, []);
		}
		if (i == data) flows([ [ B, 8000 ] ]);
		return (i >= 20 && i < data) ? 0 : 9000;
	});
	return map(evs, (e) => [ e.type, e.lvl ]);
};
eq('snooping off, a channel change of 6 s: no freeze', wire([], false, 26), [ [ 'stream_start', 'info' ] ]);
eq('... the new channel never comes: yellow, as with snooping', wire([], false, 99), [ [ 'stream_start', 'info' ], [ 'stream_stall', 'warn' ] ]);
eq('with snooping and nothing joined any more: switched off on the way', wire([ A ], true, 99), [ [ 'stream_start', 'info' ], [ 'stream_off', 'info' ] ]);

/* ---- standby: the decoder leaves the channel and joins its guide (data) */
reset([ A ], true);
run(60, (i, w) => {
	if (i == 0) flows([ [ A, 9000 ] ]);
	if (i == 20) { groups(w, [ G ]); flows([]); }
	return (i >= 20) ? 50 : 9000;
});
eq('the guide joined on the way to standby is no new channel', types(), [ 'stream_start', 'stream_off' ]);

/* ---- the guide flowed for hours in standby, then the TV is switched on */
reset([ G ], true);
run(1100, (i, w) => {
	if (i == 0) flows([ [ G, 800 ] ]);
	if (i == 1000) { groups(w, [ A, G ]); flows([ [ G, 800 ], [ A, 9000 ] ]); }
	return (i >= 1000) ? 9800 : 800;
});
eq('the start is of the channel, not of the guide before it', map(evs, (e) => [ e.type, e.ts - w0, e.d.grp, e.d.kbps ]), [ [ 'stream_start', 1001, A, 9800 ] ]);
eq('and the card counts from it', iptv.since - w0, 1001);
/* the membership not known: from when it was seen */
reset([], false);
run(1100, (i, w) => {
	if (i == 0) flows([ [ G, 800 ] ]);
	if (i == 1000) flows([ [ G, 800 ], [ A, 9000 ] ]);
	return (i >= 1000) ? 9800 : 800;
});
eq('the same without membership data', map(evs, (e) => [ e.type, e.ts - w0 ]), [ [ 'stream_start', 1001 ] ]);

/* ---- no groups listed (snooping off), the helper read every 10 s */
reset([], false);
run(30, (i, w) => {
	if (i == 0) flows([ [ A, 9000 ] ]);
	if (i == 5) tsq.flow.ts = time() - 6;
	return (i >= 20) ? 0 : 9000;
});
eq('a freeze names its channel', map(evs, (e) => [ e.type, e.d.grp ]), [ [ 'stream_start', A ], [ 'stream_stall', A ] ]);

/* ---- the ISP stops the channel, the decoder leaves and joins it again */
let JT = time(), jrn = (l) => {
	tsq.jrn_on = true; tsq.jrn_t = time(); tsq.jrn_out = JT;
	tsq.jrn = map(l, (x) => ({ ts: JT + x[0], k: x[1], grp: x[2] }));
	tsq.flow = { ts: time(), groups: [] };
	return stall_ev(A, JT, 'gone', {}, null).who;
};
eq('a retry after the stop is not why it stopped', jrn([ [ -40, 'R', A ], [ 2, 'L', A ], [ 2.1, 'R', A ] ]), 'isp');
eq('nor is the query of the ISP that follows the leave', jrn([ [ -40, 'R', A ], [ 2, 'L', A ], [ 2.05, 'Q', A ], [ 2.3, 'R', A ] ]), 'isp');
eq('a leave with the stop still is', jrn([ [ -40, 'R', A ], [ -0.5, 'L', A ], [ 2.1, 'R', A ] ]), 'left');
eq('a leave after it, not taken back, too', jrn([ [ -40, 'R', A ], [ 2, 'L', A ] ]), 'left');
eq('a query before the stop, not answered', jrn([ [ -40, 'R', A ], [ -1.5, 'Q', A ] ]), 'q_noans');

/* ---- zapped away and back, seen on the wire only */
reset([], false);
JT = time() - 3;
tsq.first = { [A]: { from: JT - 600, last: JT }, [B]: { from: JT - 20, last: JT } };
tsq.jrn_on = true; tsq.jrn_t = time();
tsq.jrn = [ { ts: JT - 0.5, k: 'L', grp: B }, { ts: JT - 0.4, k: 'R', grp: A } ];
flows([ [ A, 0, 20 ], [ B, 0, 3 ] ]);
ok('back to a channel left 20 s ago: a channel change', jrn_zap(B, JT, 1));
flows([ [ A, 9000, 0 ], [ B, 0, 3 ] ]);
ok('a report for a channel that flows: a refresh, none', !jrn_zap(B, JT, 1));
flows([ [ A, 0, 3 ], [ B, 0, 3 ] ]);
ok('nor when both stopped together', !jrn_zap(B, JT, 1));

/* ---- interval 300 s, the helper read every 10 s: the errors are of 10 s */
reset([ A ], true);
CFG.interval = 300; CFG.iptv.quality = true;
{
	let t = time(), rd = (cc) => {
		fs.writefile(TSQ_STATE, sprintf('%J', { pid: 77, ts: t, up: 900, drops: 0, groups: [ { grp: A, id: 1, age: 900, idle: 0, kbps: 9000, cc, lost: cc, av: 'video' } ] }));
		tsm_read();
	};
	tsq.proc = { pid: () => 77 }; tsq.started = t - 900;
	rd(0);
	tsq.read_t = t - 10;
	rd(5);
	eq('lost packets: in the time since the last read', map(filter(evs, (e) => e.type == 'ts_errors'), (e) => e.d.win), [ 10 ]);
	tsq.proc = null;
}
CFG.interval = 10; CFG.iptv.quality = false;

/* ---- interval 2 s, no waiting for a switch-off: a channel change still has its 15 s */
reset([ B ], true);
CFG.interval = 2; CFG.iptv.off_after = 0; CFG.iptv.vlan = null; CFG.iptv.device = 'test0';
iptv.state = 'playing'; iptv.zap = true; iptv.watch = A; iptv.avg = 9000; iptv.since = time() - 900;
iptv.low_m = mono() - 12; iptv.low_w = time() - 12; iptv.wd_m = mono() - 12; iptv.wd_w = time() - 12;
iptv.acc = { bytes: 100, pkts: 1, dt: 2, min: null, stall_s: 0, stalls: 0, n: 2 };
sample_iptv(null);
eq('12 s into a channel change: not decided yet', types(), []);

done('test_review28_02');
