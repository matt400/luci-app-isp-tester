'use strict';

/* fixes of review round 28, fourth pass: the stream state machine (lib/iptv.uc) */

import { eq, done } from './t.uc';
import * as fs from 'fs';
import { iptv_init, iptv_update, tsm_peek, iptv, igmp, tsq, chn, mem, vl, TSQ_STATE } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let evs = [];
const CFG = { interval: 10, warn_window: 900, err_cooldown: 600, peer: {}, iptv: { enabled: true, dec_labels: {}, channels: {}, min_kbps: 500,
	stall_after: 2, idle_after: 60, off_after: 15, dip_pct: 40, svc_kbps: 3000, igmp: true, vlan: 10, sample_interval: 1, q_gap: 0,
	names: false, quality: false, dhcp: false } };
iptv_init({
	cfg: CFG,
	emit: (lvl, area, src, type, d, ts) => { push(evs, { ts: ts ?? time(), lvl, area, src, type, d: d ?? {} }); },
	recent_level: () => 'ok', events: () => evs, save_events: () => null, querier_none: () => false, querier_query: () => null, querier_router: () => false
});

const A = '239.9.0.1', B = '239.9.0.2';
function reset(groups, seen) {
	for (let k in [ 'svc_end', 'svc_t1', 'watch', 'tv', 'typ', 'low_m', 'low_w', 'lv', 'tmin', 'start_ev', 'avg_ch', 'chan_m', 'acc', 'avg' ]) iptv[k] = null;
	for (let k in [ 'zap', 'stall_zap', 'svc', 'svc_q', 'unid', 'held', 'pend', 'unw', 'dip', 'sess_named', 'sess_av' ]) iptv[k] = false;
	iptv.state = 'idle'; iptv.svc_until = 0;
	igmp.hist = []; igmp.groups = groups; igmp.joined = {}; igmp.seen = seen;
	tsq.proc = null; tsq.flow = null; tsq.first = {}; tsq.jrn = []; tsq.jrn_on = false; tsq.peek_until = 0; mem.hosts = null;
	vl.bridge = 'brt'; vl.upstream = 'wan'; vl.error = null; vl.cnt_up = true;
	chn.db = { [A]: { name: 'TVA', kind: 'tv' }, [B]: { name: 'TVB', kind: 'tv' } };
	evs = [];
}
function groups(w, l) {
	push(igmp.hist, { ts: w, before: igmp.groups, after: l });
	for (let g in l) if (index(igmp.groups, g) < 0) igmp.joined[g] = w;
	igmp.groups = l;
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

/* channel names, picture quality and the decoders' DHCP switched off: the helper
 * runs for the IGMP only (-I) and its list of streams is always empty. No bridge
 * groups listed (no snooping). at: seconds without data; jrn: the IGMP seen */
function igmp_only(at, jrn, joins) {
	reset(joins ? [ A ] : [], !!joins); tsq.jrn_pid = null;
	tsq.proc = { pid: () => 77 };
	let r = run(50, (i, w) => {
		tsq.peek_m = 0; tsq.peek_until = 1e12;
		let s = 0;
		if (joins?.[i]) groups(w, joins[i]);
		fs.writefile(TSQ_STATE, sprintf('%J', { pid: 77, ts: time(), groups: [], joins: [],
			jrn: map(filter(jrn, (e) => i >= e[0]), (e) => ({ s: ++s, w: w - i + e[0] - 0.5, k: e[1], grp: e[2] })) }));
		tsm_peek();
		return (i >= at[0] && i < at[1]) ? 0 : 9000;
	});
	tsq.proc = null;
	fs.unlink(TSQ_STATE);
	return r;
}
eq('a freeze is logged, and its end at once', igmp_only([ 20, 30 ], []),
	[ [ 'stream_start', null, null ], [ 'stream_stall', null, null ], [ 'stream_resume', null, 10.0 ] ]);
eq('switched off: no freeze', igmp_only([ 20, 50 ], [ [ 20, 'L', A ] ]),
	[ [ 'stream_start', null, null ], [ 'stream_off', null, null ] ]);
eq('left and joined again (the decoder retrying): a freeze', igmp_only([ 20, 30 ], [ [ 20, 'L', A ], [ 23, 'R', A ] ]),
	[ [ 'stream_start', null, null ], [ 'stream_stall', A, null ], [ 'stream_resume', A, 10.0 ] ]);
eq('a slow channel change: nothing', igmp_only([ 20, 25 ], [ [ 20, 'L', A ], [ 20, 'R', B ] ]),
	[ [ 'stream_start', null, null ] ]);
/* the bridge lists both for a while: the one just joined is not the one that stopped */
eq('the same with the channels listed', igmp_only([ 20, 25 ], [ [ 19.4, 'L', A ], [ 19.4, 'R', B ] ], { [19]: [ A, B ] }),
	[ [ 'stream_start', A, null ] ]);

done('test_review28d_1');
