'use strict';

/*
 * luci-app-isp-tester: what the viewer says (round 33, D10). Only a person knows
 * whether the picture really stood still. Two things come from the page: "it
 * froze now" (user_mark), and an answer to a freeze that was measured: did it?
 * From both follows how many freezes the tester found, missed and made up.
 *
 * A report gets, a minute later, what was measured around it. With nothing there it
 * was "not visible on the router": the decoder, HDMI, the cable behind the port.
 *
 * um_init(ctx): emit, events(), save_events(), measured(from, to) -> { kbps, min,
 * loss, df, jrn }
 */

import { now, mono, cut_text } from './common.uc';

const AROUND_S = 60;        /* s before and after a report that are kept with it */
const TV = { tv_freeze: 1, tv_pixel: 1 };
/* what a viewer would see as such */
const SEEN = { stream_stall: 1, stream_dip: 1, stream_lost: 1, port_stall: 1, ts_errors: 1, out_loss: 1, stream_jitter: 1, decoder_restart: 1 };
const ANSWERS = [ 'yes', 'no', 'away' ];

let C = null, wait = [];

function um_init(ctx) { C = ctx; }

/* m = a line of the page: a report, or { ref: ts of a freeze, seen: answer } */
function um_take(m, t) {
	if (type(m) != 'object') return;
	if (m.ref != null) {
		if (type(m.ref) != 'int' || index(ANSWERS, m.seen) < 0) return;
		let n = 0;
		for (let e in C.events()) if (!e.host && e.ts == m.ref && e.type == 'stream_stall') { e.d = { ...e.d, seen: m.seen }; n++; }
		if (n) C.save_events();
		return;
	}
	/* a time that is no number (a hand-made or damaged line) made int()
	 * NaN: an event without a valid time, which every reader that stops
	 * at the first old event treated as older than everything */
	let ts = (type(m.ts) == 'int') ? m.ts : t;
	if (ts > t || ts < t - 3600) ts = t;
	let what = match(`${m.what ?? ''}`, /^[a-z_]{1,20}$/) ? m.what : 'other';
	C.emit('warn', 'user', 'user', 'user_mark', { what, /* (as the maintenance's: a line break split the row of the CSV) */
		note: cut_text(trim(replace(`${m.note ?? ''}`, /[[:cntrl:]]+/g, ' ')), 200) }, ts);
	if (TV[what]) push(wait, { ts, what, m: mono() + max(5, AROUND_S - (t - ts)) });
}

/* a minute later; all: at the end of the run */
function um_tick(all) {
	let keep = [], n = 0;
	for (let w in wait) {
		if (!all && mono() < w.m) { push(keep, w); continue; }
		let evs = C.events(), own = null, hit = 0;
		for (let e in evs) {
			if (e.host || e.ts < w.ts - 120) continue;
			if (e.ts > w.ts + AROUND_S) break;
			if (e.type == 'user_mark' && e.ts == w.ts && e.d?.what == w.what) own = e;
			else if (SEEN[e.type] && e.lvl != 'info' && !e.m && e.ts <= w.ts + 30) hit++;
		}
		if (!own) continue;
		own.d = { ...own.d, found: hit, cut: C.measured(w.ts - AROUND_S, min(now(), w.ts + AROUND_S)) };
		n++;
	}
	wait = keep;
	if (n) C.save_events();
}
function um_shift(by) { for (let w in wait) w.ts += by; }

export { um_init, um_take, um_tick, um_shift, AROUND_S };
