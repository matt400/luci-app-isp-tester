'use strict';

/* fixes of review round 28, third pass: the stream state machine (lib/iptv.uc) */

import { eq, done } from './t.uc';
import * as fs from 'fs';
import { iptv_init, iptv_update, iptv, igmp, tsq, chn, mem, vl, TSQ_STATE } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let evs = [];
const CFG = { interval: 10, warn_window: 900, err_cooldown: 600, peer: {}, iptv: { enabled: true, dec_labels: {}, channels: {}, min_kbps: 500,
	stall_after: 2, idle_after: 60, off_after: 15, dip_pct: 40, svc_kbps: 3000, igmp: true, vlan: 10, sample_interval: 1, q_gap: 0, names: true } };
iptv_init({
	cfg: CFG,
	emit: (lvl, area, src, type, d, ts) => { push(evs, { ts: ts ?? time(), lvl, area, src, type, d: d ?? {} }); },
	recent_level: () => 'ok', events: () => evs, save_events: () => null, querier_none: () => false, querier_query: () => null, querier_router: () => false
});

const A = '239.9.0.1', B = '239.9.0.2', G = '224.9.9.9';
const M1 = 'aa:bb:cc:00:00:01';
function reset(groups, seen) {
	for (let k in [ 'svc_end', 'svc_t1', 'watch', 'tv', 'typ', 'low_m', 'low_w', 'lv', 'tmin', 'start_ev', 'avg_ch', 'chan_m', 'acc', 'avg' ]) iptv[k] = null;
	for (let k in [ 'zap', 'stall_zap', 'svc', 'svc_q', 'unid', 'held', 'pend', 'unw', 'dip', 'sess_named', 'sess_av' ]) iptv[k] = false;
	iptv.state = 'idle'; iptv.svc_until = 0;
	igmp.hist = []; igmp.groups = groups; igmp.joined = {}; igmp.seen = seen;
	tsq.proc = null; tsq.flow = null; tsq.first = {}; tsq.jrn = []; tsq.jrn_on = false; tsq.peek_until = 0; mem.hosts = null;
	vl.bridge = 'brt'; vl.upstream = 'wan'; vl.error = null; vl.cnt_up = true;
	chn.db = { [A]: { name: 'TVA', kind: 'tv' }, [B]: { name: 'TVB', kind: 'tv' }, [G]: { kind: 'data' } };
	evs = [];
}
/* list: [ group, kbit/s, idle ]; ago: age of the read */
function flows(list, ago) { tsq.flow = { ts: time() - (ago ?? 0), groups: map(list, (x) => ({ grp: x[0], kbps: x[1], idle: x[2] ?? 0 })) }; }
function groups(w, l) {
	push(igmp.hist, { ts: w, before: igmp.groups, after: l });
	for (let g in l) if (index(igmp.groups, g) < 0) igmp.joined[g] = w;
	igmp.groups = l;
}
function left(mac, g, w) {
	mem.ts = time();
	(mem.hosts ??= {})[mac] = { groups: {}, last: w, leave: w, leave_grp: g };
}
/* fn(i, w) sets what flows and is joined, and gives the second's bitrate; the n seconds end now */
function run(n, fn) {
	let w0 = time() - n;
	for (let i = 0; i < n; i++) {
		let w = w0 + i + 1, k = fn(i, w);
		iptv_update(k, i + 1, w, i, w - 1);
	}
	return map(evs, (e) => [ e.type, e.d.grp ?? null, e.d.dur ?? null ]);
}

/* ---- switched off, and on again (or another decoder) on another channel 8 s later */
reset([ A ], true);
eq('off, then another channel within off_after: no freeze', run(50, (i, w) => {
	if (i == 20) { left(M1, A, w - 1); groups(w, []); }
	if (i == 28) groups(w, [ B ]);
	flows((i < 20) ? [ [ A, 9000 ] ] : [ [ A, 0, i - 19 ], ...(i >= 30 ? [ [ B, 8000 ] ] : []) ]);
	return (i < 20) ? 9000 : (i < 30) ? 0 : 8000;
}), [ [ 'stream_start', A, null ], [ 'stream_off', null, null ], [ 'stream_start', B, null ] ]);

/* the same channel asked for again: still a freeze (the decoder retrying) */
reset([ A ], true);
eq('the channel itself asked for again: a freeze as before', run(50, (i, w) => {
	if (i == 20) { left(M1, A, w - 1); groups(w, []); }
	if (i == 24) { groups(w, [ A ]); mem.hosts[M1].groups[A] = w; }
	flows((i < 20 || i >= 30) ? [ [ A, 9000 ] ] : [ [ A, 0, i - 19 ] ]);
	return (i < 20 || i >= 30) ? 9000 : 0;
}), [ [ 'stream_start', A, null ], [ 'stream_stall', A, null ], [ 'stream_resume', A, 10.0 ] ]);

/* ---- two decoders switched off 5 s apart, the helper read once a tick until
 * the bitrate is below the threshold: the last known channel is the first one's */
reset([], false);
eq('two decoders switched off 5 s apart: no freeze', run(50, (i, w) => {
	/* (their leaves come with the journal, read every second after the stop) */
	tsq.jrn_on = true; tsq.jrn_t = time();
	if (i == 26) tsq.jrn = [ { ts: w - 6, k: 'L', grp: A }, { ts: w - 1, k: 'L', grp: B } ];
	if (i < 25) flows([ [ A, 9000 ], [ B, 8000 ] ], (i < 20) ? 0 : i - 16);
	/* (the clock stands still in this test: idle counted to it) */
	else flows([ [ A, 0, time() - (w - i + 19) ], [ B, 0, time() - (w - i + 24) ] ]);
	return (i < 20) ? 17000 : (i < 25) ? 8000 : 0;
}), [ [ 'stream_start', A, null ], [ 'stream_off', null, null ] ]);

/* ---- a guide begins in a long freeze, when the helper is read once a tick:
 * its file has the guide, the last read does not */
let frozen = (file) => {
	reset([ A ], true);
	tsq.proc = { pid: () => 77 };
	let r = run(60, (i, w) => {
		let on = i < 10 || i >= 50, gd = i >= 40;
		tsq.peek_m = 0;
		if (file) fs.writefile(TSQ_STATE, sprintf('%J', { pid: 77, ts: time(), groups: [ { grp: A, kbps: on ? 9000 : 0, idle: on ? 0 : i - 9, av: 'video' },
			...(gd ? [ { grp: G, kbps: 800, idle: 0, av: 'none' } ] : []) ] }));
		if (i < 40) flows([ [ A, on ? 9000 : 0, on ? 0 : i - 9 ] ], (i < 30) ? 0 : 5);
		else if (!file) flows([ [ A, on ? 9000 : 0, on ? 0 : i - 9 ], ...(i > 40 ? [ [ G, 800 ] ] : []) ]);
		return (on ? 9000 : 0) + (gd ? 800 : 0);
	});
	tsq.proc = null;
	fs.unlink(TSQ_STATE);
	return r;
};
const ONE = [ [ 'stream_start', A, null ], [ 'stream_stall', A, null ], [ 'stream_resume', A, 40.0 ] ];
eq('a guide that begins in a freeze does not end it', frozen(true), ONE);
eq('nor when the helper shows it a second later', frozen(false), ONE);

done('test_review28c_1');
