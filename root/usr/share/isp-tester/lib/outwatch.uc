'use strict';

/*
 * luci-app-isp-tester: the picture on its way out (round 33, D9). The helper
 * counts the stream where it comes in from the ISP; of the ports at home only
 * the bytes were known, and a loss of a few packets inside the router showed
 * nowhere. After a freeze or a loss, and while a change is tried, a second
 * isp-tester-tsmon listens to what goes out of the decoder's port, and the
 * two lists of losses are laid side by side.
 *
 * What goes out is seen before the driver and the switch: the same loss missing
 * there proves that the router handed the packet over, not that it left on the
 * cable (the port's own drop counter is given beside it). What the chip forwards
 * by itself is not seen at all: "no data", never "lost".
 *
 * ow_init(ctx): cfg, emit, watched(), chn_name(grp), in_state() (the helper's
 * last output), helper (the program), left(grp, m0, m1) (did a decoder leave grp then?), port_drops(dev)
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { VARDIR, now, mono, kill_pids, valid_dev } from './common.uc';

const HOLD_S = 600;         /* s it listens after a freeze */
const MAX_PORTS = 3;
const WARM_S = 8;           /* s until a port that shows nothing is "no data" */
const SAME_S = 0.5;         /* s between the same loss on both sides */
const EVERY_S = 60;         /* s between two entries of a port */
const WAKE = { stream_stall: 1, stream_dip: 1, port_stall: 1, ts_errors: 1, user_mark: 1 };

let C = null, W = {}, until = null;

function ow_init(ctx) { C = ctx; }
function state_file(p) { return `${VARDIR}/tsmon.out.${p}.json`; }
function read(f) {
	let j;
	try { j = json(fs.readfile(f) || 'null'); } catch (e) { j = null; }
	return type(j?.groups) == 'array' ? j : null;
}

/*
 * The losses of the port's list (O) that the incoming one (I) does not have.
 * s = { seen: { number: true }, m0: listening since }. An entry counts only when it
 * is over, the incoming side was watched then, and nobody left the channel: a
 * decoder that zaps away and back stops it on its port alone
 */
function ow_compare(I, O, s, left) {
	let out = [];
	/* (the helper lists a loss for 180 s; held open for days by a long test) */
	for (let k in keys(s.seen)) if (s.seen[k] < (O?.mono ?? 0) - 300) delete s.seen[k];
	for (let x in (O?.loss ?? [])) {
		if (x.k != 'L' || x.o || s.seen[x.s]) continue;
		let a = x.m, b = x.m + x.ms / 1000.0;
		s.seen[x.s] = b;
		if (a < s.m0 + 2 || b > (I?.mono ?? 0) - 0.5 || a < (I?.mono ?? 0) - 170) continue;
		if (length(filter(I.loss ?? [], (y) => y.grp == x.grp && y.m <= b + SAME_S && y.m + y.ms / 1000.0 >= a - SAME_S))) continue;
		if (left(x.grp, a - 10, b + 1)) continue;
		push(out, x);
	}
	return out;
}

function stop(p) {
	if (W[p]?.h) kill_pids('TERM', [ W[p].h.pid() ]);
	fs.unlink(state_file(p));
	delete W[p];
}
function start(p) {
	fs.unlink(state_file(p));
	let vid = C.cfg.iptv.vlan, run = C.spawn ?? uloop.process, h;
	let args = [ '-i', p, ...(vid ? [ '-v', `${int(vid)}`, '-u' ] : []), '-d', 'out', '-g', '0', '-o', state_file(p) ];
	h = run(C.helper, args, getenv(), () => { if (W[p]?.h == h) W[p].gone = true; });
	if (h) W[p] = { h, m0: mono(), ts: now(), seen: {}, lost: 0, same: 0, drops0: C.port_drops(p), pend: null, last: null };
}

/* every entry of the timeline */
function ow_event(e) {
	if (e.host || e.m || !WAKE[e.type] || (e.type == 'ts_errors' && e.lvl == 'info')) return;
	until = mono() + HOLD_S;
}

/* hold: a change is being tried */
function ow_tick(hold) {
	let t = mono(), want = [], on = {};
	if (C.cfg.iptv.out_check && C.helper && C.cfg.iptv.quality && (hold || (until != null && t < until)))
		for (let g, l in C.watched()) for (let p in l) { on[p] ??= []; push(on[p], g); if (valid_dev(p) && index(want, p) < 0 && length(want) < MAX_PORTS) push(want, p); }
	for (let p in keys(W)) if (index(want, p) < 0 || W[p].gone) stop(p);
	for (let p in want) if (!W[p]) start(p);
	let I = C.in_state();
	for (let p, w in W) {
		let O = read(state_file(p));
		if (!O || !I) continue;
		let come = filter(on[p] ?? [], (g) => length(filter(I.groups, (x) => x.grp == g && (x.idle ?? 9) < 2)));
		let go = filter(come, (g) => length(filter(O.groups, (x) => x.grp == g && (x.idle ?? 9) < 2)));
		w.res = !length(come) ? null : length(go) ? 'seen' : t - w.m0 > WARM_S ? 'nodata' : null;
		/* (one of them that lost packets itself proves nothing) */
		let dr = [ I.drops ?? 0, O.drops ?? 0 ], calm = w.dr != null && dr[0] == w.dr[0] && dr[1] == w.dr[1];
		w.dr = dr;
		let l = ow_compare(I, O, w, C.left);
		if (calm) for (let x in l) {
			w.lost++;
			let q = w.pend ??= { grp: x.grp, n: 0, rtp: 0, k: 0, ts: int(now() - (t - x.m)) };
			q.n += x.n; q.rtp += x.rtp; q.k++;
		}
		if (w.pend && (w.last == null || t - w.last >= EVERY_S)) {
			let q = w.pend, d = C.port_drops(p);
			C.emit('warn', 'iptv', p, 'out_loss', { port: p, grp: q.grp, ch: C.chn_name(q.grp), n: q.n, times: q.k, ...(q.rtp ? { rtp: q.rtp } : {}),
				...(d != null && w.drops0 != null ? { drops: max(0, d - w.drops0) } : {}) }, q.ts);
			w.pend = null; w.last = t;
		}
	}
}

/* for the status page: [ { port, since, res: seen | nodata | null, lost } ] */
function ow_out() {
	let l = [];
	for (let p, w in W) push(l, { port: p, since: w.ts, res: w.res, lost: w.lost });
	return length(l) ? l : null;
}
function ow_shift(by) { for (let p, w in W) w.ts += by; }
function ow_exit() { for (let p in keys(W)) stop(p); }

export { ow_init, ow_event, ow_tick, ow_out, ow_shift, ow_exit, ow_compare };
