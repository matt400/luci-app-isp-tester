'use strict';

/* fixes of review round 28, second pass: the stream state machine (lib/iptv.uc) */

import { eq, ok, done } from './t.uc';
import { mono, VARDIR } from '../../root/usr/share/isp-tester/lib/common.uc';
import * as fs from 'fs';
import { boot_init, run_start, left_open } from '../../root/usr/share/isp-tester/lib/boot.uc';
import { iptv_init, iptv_update, iptv, igmp, tsq, chn, mem, vl, zap_seen, sample_proxy } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let evs = [];
boot_init({ events: () => evs, uptime_s: () => 5000 });
run_start({ ts: time() });
const CFG = { interval: 10, warn_window: 900, err_cooldown: 600, peer: {}, iptv: { enabled: true, dhcp: true, dec_labels: {}, channels: {}, min_kbps: 500,
	stall_after: 2, idle_after: 60, off_after: 15, dip_pct: 40, svc_kbps: 3000, igmp: true, vlan: 10, sample_interval: 1, df_warn: 100, q_warn: 1, q_fail: 50, q_gap: 0 } };
iptv_init({
	cfg: CFG,
	emit: (lvl, area, src, type, d, ts) => { push(evs, { ts: ts ?? time(), lvl, area, src, type, d: d ?? {} }); },
	recent_level: () => 'ok', events: () => evs, save_events: () => null, querier_none: () => false, querier_query: () => null, querier_router: () => false,
	left_open
});

const A = '239.9.0.1', B = '239.9.0.2', D = '239.9.0.3', G = '224.9.9.9';
function reset(groups, seen) {
	for (let k in [ 'svc_end', 'svc_t1', 'watch', 'typ', 'low_m', 'low_w', 'lv', 'tmin', 'start_ev', 'avg_ch', 'chan_m', 'acc' ]) iptv[k] = null;
	for (let k in [ 'zap', 'stall_zap', 'svc', 'svc_q', 'unid', 'held', 'pend', 'unw', 'dip', 'sess_named', 'sess_av' ]) iptv[k] = false;
	iptv.state = 'idle'; iptv.svc_until = 0;
	igmp.hist = []; igmp.groups = groups; igmp.joined = {}; igmp.seen = seen;
	tsq.flow = null; tsq.first = {}; tsq.jrn = []; tsq.jrn_on = false; tsq.peek_until = 0; mem.hosts = null;
	vl.bridge = 'brt'; vl.upstream = 'wan'; vl.error = null; vl.cnt_up = true;
	chn.db = { [A]: { name: 'TVA', kind: 'tv' }, [B]: { name: 'TVB', kind: 'tv' }, [D]: { name: 'TVD', kind: 'tv' }, [G]: { kind: 'data' } };
	evs = [];
}
/* list: [ group, kbit/s, idle ] */
function flows(list, ago) { tsq.flow = { ts: time() - (ago ?? 0), groups: map(list, (x) => ({ grp: x[0], kbps: x[1], idle: x[2] ?? 0 })) }; }
function groups(w, l) {
	push(igmp.hist, { ts: w, before: igmp.groups, after: l });
	for (let g in l) if (index(igmp.groups, g) < 0) igmp.joined[g] = w;
	igmp.groups = l;
}
let w0;
/* fn(i, w) sets what flows and is joined, and gives the second's bitrate; the
 * n seconds end now */
function run(n, fn) {
	w0 = time() - n;
	for (let i = 0; i < n; i++) {
		let w = w0 + i + 1, k = fn(i, w);
		iptv_update(k, i + 1, w, i, w - 1);
	}
}

/* ---- a stop of 4 s, judged when the data is back */
reset([ A ], true);
run(30, (i, w) => {
	flows([ [ A, (i >= 25 && i < 29) ? 0 : 9000, (i >= 25 && i < 29) ? i - 24 : 0 ] ]);
	return (i >= 25 && i < 29) ? 0 : 9000;
});
eq('a short stop: the channel was gone on the uplink, whatever flows now', map(filter(evs, (e) => e.type == 'stream_stall'), (e) => e.d.up), [ 'gone' ]);

/* ---- every channel stops, a second decoder zaps in the same seconds */
let outage = (left) => {
	reset([ A, B ], true);
	run(40, (i, w) => {
		let up = i < 20 || i >= 30;
		flows(up ? [ [ A, 9000 ], [ i < 20 ? B : D, 8000 ] ] : [ [ A, 0, i - 19 ], [ B, 0, i - 19 ] ]);
		if (i == 21) groups(w, left ? [ D ] : [ A, D ]);
		return up ? 17000 : 0;
	});
	return map(evs, (e) => [ e.type, e.lvl, e.d.igmp ]);
};
eq('an outage while a second decoder zaps: logged', outage(false), [ [ 'stream_start', 'info', null ], [ 'stream_stall', 'err', null ], [ 'stream_resume', 'warn', 'joined' ] ]);
eq('the channel itself left with it: a channel change as before', outage(true), [ [ 'stream_start', 'info', null ] ]);

/* ---- a second router without snooping: no group is ever listed, the helper
 * is read every 10 s and every second only when asked to */
let secs = (n, what, rate) => {
	reset([], false);
	let bare = 0;
	run(n, (i, w) => {
		/* (the clock stands still in this test: the age of the read is set) */
		if (i % 10 == 0 || tsq.peek_until > mono()) { flows(what(i)); bare = 0; tsq.peek_until = 0; }
		else tsq.flow.ts = time() - ++bare;
		return rate(i);
	});
};
secs(60, (i) => (i < 23) ? [ [ A, 9000 ] ] : [ [ A, 0, i - 22 ], [ G, 800 ] ], (i) => (i < 23) ? 9000 : 800);
ok('a guide joined as the channel stops: the stop is dated within 3 s', (evs[1]?.ts ?? 0) - w0 <= 26);
secs(1100, (i) => (i < 1003) ? [ [ G, 800 ] ] : [ [ G, 800 ], [ A, 9000 ] ], (i) => (i < 1003) ? 800 : 9800);
eq('the TV switched on: its start is not dated to the guide before it', map(filter(evs, (e) => e.d.grp == A), (e) => [ e.type, e.ts - w0 >= 1000 ]), [ [ 'stream_start', true ] ]);

/* ---- standby with a guide not known as one yet (its content is read 2 s later) */
reset([ A ], true);
delete chn.db[G];
run(60, (i, w) => {
	if (i == 20) groups(w, [ G ]);
	if (i == 22) chn.db[G] = { kind: 'data' };
	flows((i < 20) ? [ [ A, 9000 ] ] : [ [ A, 0, i - 19 ], [ G, 800 ] ]);
	return (i < 20) ? 9000 : 800;
});
eq('a guide seen for the first time: switched off, not "playing" on', map(evs, (e) => e.type), [ 'stream_start', 'stream_off' ]);

/* ---- a freeze on a bridge that lists no groups, the first second back is thin */
reset([], false);
run(40, (i, w) => {
	flows((i < 20 || i > 30) ? [ [ A, 9000 ] ] : [ [ A, (i == 30) ? 490 : 0, (i == 30) ? 0 : i - 19 ] ]);
	return (i < 20 || i > 30) ? 9000 : (i == 30) ? 510 : 0;
});
eq('the resume names the channel', map(filter(evs, (e) => e.type == 'stream_resume'), (e) => e.d.grp), [ A ]);

/* ---- the multicast proxy stopped, the settings are saved, it comes back */
const PX = `${VARDIR}/igmpproxy`;
fs.writefile(PX, '#!/bin/sh\nsleep 5\n:\n');
system(`chmod +x ${PX}; ${PX} >/dev/null 2>&1 & sleep 0.3`);
let proxy = (list) => {
	evs = list;
	igmp.proxy = null; igmp.proxy_seen = false; igmp.scan_ts = null; igmp.proxy_since = time();
	sample_proxy();
	return map(evs, (e) => [ e.type, e.d.dur ]);
};
{
	let T = time(), down = (ago, host) => ({ ts: T - ago, area: 'iptv', src: 'proxy', type: 'proxy_down', lvl: 'err', host, d: { name: 'igmpproxy' } });
	eq('stopped before this run: its return is logged, with the whole time', proxy([ down(600) ]), [ [ 'proxy_down', null ], [ 'proxy_up', 600 ] ]);
	eq('it ran before, or stopped before the router was restarted: nothing', [ proxy([]), proxy([ down(9000) ]) ], [ [], [ [ 'proxy_down', null ] ] ]);
	eq('nor for the second router', proxy([ down(600, 'r2') ]), [ [ 'proxy_down', null ] ]);
}

done('test_review28b_02');
