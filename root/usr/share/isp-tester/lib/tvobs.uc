'use strict';

/* luci-app-isp-tester: the TV test tab, part 1 - the observation. It sends
 * nothing. Every question of the ISP about one channel (IGMP group-specific
 * query, from the journal of isp-tester-tsmon) is followed up: did somebody
 * here leave the channel just before it, did a decoder answer and how fast,
 * and did the channel stop within CUT_WIN s all the same? A neighbour leaving
 * a channel cannot be brought about from one's own line, only waited for:
 * this table is the only evidence for that case.
 *
 * obs_init(ctx): emit-free; needs is_data(grp), label(grp), link(ts) (trouble
 * of the port towards the ISP at that moment), whole(a, b) (the journal has no
 * gap), seen() (the decoders' messages are visible on that port), held(grp)
 * (a home port has the channel in the bridge's table), by(grp, a, b) (what
 * brought it back), limit() (s the ISP keeps a channel without reports) */

import * as fs from 'fs';
import { VARDIR, now, round, write_atomic, valid_group } from './common.uc';

let C = null;
function obs_init(ctx) { C = ctx; }

const REP_GAP = 2.2;     /* s: a question repeated within it is the same one */
const LEAVE_WIN = 3;     /* s before the question: a leave from here that caused it */
const LATE_S = 3;        /* s after the time allowed: a report until then is a late answer */
const CUT_WIN = 10;      /* s after the question: a stop that belongs to it */
const STOP_S = 1.5;      /* s without data: the channel stopped */
const FOLLOW = 300;      /* s a stopped channel is followed */
const EDGE = 0.9;        /* an answer later than this part of the time is "on the edge" */
const KEEP_CUT = 40, KEEP_OTHER = 20, KEEP_VAL = 200;
const FILE = `${VARDIR}/tvobs.json`;

function fresh() {
	return { on: false, from: null, until: null, end: null, why: null, gaps: [], rows: {}, idle: 0,
		/* stops without a question before them */
		nq: { rep: 0, norep: 0, all: 0, link: 0 },
		watch_s: 0, recent: [], dec: {}, dec_n: 0 };
}
let O = fresh();
/* since when it looks away (failures brought about by hand), null = it does not */
let held = null;
/* what is being followed now: not kept over a restart (a gap is noted) */
let L = null;
function live() { return { eps: [], stops: [], flows: {}, hosts: {}, lv: {}, t: null, saved: 0 }; }
L = live();

/* D1, D2: numbered as they are seen in this observation, never a MAC */
function dec_num(h) {
	if (h == null) return null;
	return O.dec[h] ??= ++O.dec_n;
}

function add_val(list, v) {
	if (v == null) return;
	push(list, v);
	if (length(list) > KEEP_VAL) shift(list);
}

/* one new message of the journal (iptv.uc jrn_ingest) */
function obs_entry(e) {
	if (!O.on || held != null || e == null || e.ts < O.from) return;
	let g = e.grp;
	if (e.k == 'R') {
		let hk = e.h ?? '?';
		let x = (L.hosts[g] ??= {})[hk] ??= {};
		/* r0: since when it watches (the first report after its last leave) */
		if (x.r == null || (x.l ?? 0) >= x.r) x.r0 = e.ts;
		x.r = e.ts;
		for (let p in L.eps) {
			if (p.grp != g || p.ans || e.ts < p.ts) continue;
			/* much later it answers the next general query, or asks for a channel
			 * that has stopped: the question itself went unanswered */
			if (e.ts > p.qs[length(p.qs) - 1] + (p.lim ?? 1) + LATE_S) continue;
			/* the one that left and asks again is no answer of another viewer */
			if (p.lv && p.lv.h != null && e.h == p.lv.h) continue;
			let q = p.qs[0];
			for (let x in p.qs) if (x <= e.ts) q = x;
			p.ans = { d: e.ts - q, h: dec_num(e.h) };
		}
	}
	else if (e.k == 'L') {
		((L.hosts[g] ??= {})[e.h ?? '?'] ??= {}).l = e.ts;
		L.lv[g] = { ts: e.ts, h: e.h };
	}
	else if (e.k == 'Q') {
		let p = filter(L.eps, (x) => x.grp == g && e.ts - x.qs[length(x.qs) - 1] <= REP_GAP)[0];
		if (p) { push(p.qs, e.ts); p.lim ??= e.mr; return; }
		let lv = L.lv[g];
		push(L.eps, { grp: g, ts: e.ts, qs: [ e.ts ], lim: e.mr, ans: null, stop: null,
			lv: (lv && e.ts - lv.ts <= LEAVE_WIN && e.ts >= lv.ts - 0.05) ? lv : null });
	}
}

/* somebody here (not h) watched grp at t: asked for it before that, had not left
 * it by then, and its last report is young enough for the ISP to count on it.
 * (A question is judged up to minutes later: who came or left since then is not
 * mixed in) */
function others(grp, h, t) {
	let lim = 2 * (C.limit() ?? 260);
	for (let k, x in (L.hosts[grp] ?? {}))
		if (k != h && x.r != null && x.r0 <= t && (x.l == null || x.l < x.r0 || x.l > t) && t - x.r <= lim) return true;
	return false;
}

function answer_class(p) {
	if (p.ans) {
		if (!(p.lim > 0)) return 'unk';
		return (p.ans.d > p.lim) ? 'late' : (p.ans.d >= p.lim * EDGE) ? 'edge' : 'ok';
	}
	return (C.seen() && C.whole(p.ts - 5, p.ts + (p.lim ?? 1) + 1)) ? 'none' : 'unk';
}

function note(r) {
	push(O.recent, r);
	/* the questions followed by a stop are the evidence: they stay longer */
	let cut = length(filter(O.recent, (x) => x.stop)), oth = length(O.recent) - cut;
	if (cut > KEEP_CUT || oth > KEEP_OTHER) {
		let drop = cut > KEEP_CUT;
		for (let i = 0; i < length(O.recent); i++)
			if (!!O.recent[i].stop == drop) { splice(O.recent, i, 1); break; }
	}
}

/* a question whose outcome is known: into the table */
function settle(p, t) {
	/* nobody here watched it and it did not flow: not about us */
	if (!p.flow && !p.stop) { O.idle++; return; }
	let cls = answer_class(p), src = p.lv ? 'home' : 'out';
	let watched = p.ans != null || others(p.grp, p.lv ? (p.lv.h ?? '?') : null, p.ts) || (!p.lv && !!p.held);
	let k = `${src}|${watched ? 1 : 0}|${cls}`;
	let r = O.rows[k] ??= { src, watched, ans: cls, n: 0, rep: 0, stop: 0, link: 0, ms: [], cut: [], back: [], by: {} };
	r.n++;
	r.rep += length(p.qs);
	let ms = p.ans ? round(p.ans.d * 1000, 0) : null, s = p.stop;
	add_val(r.ms, ms);
	let rec = { ts: int(p.ts), ch: C.label(p.grp), src, watched, ans: cls, ms, lim: p.lim ? round(p.lim, 1) : null, dec: p.ans?.h, q: length(p.qs) };
	if (s && s.link) { r.link++; rec.link = 1; }
	else if (s) {
		r.stop++;
		rec.stop = 1;
		rec.cut = round(max(0, s.ts - p.ts), 1);
		add_val(r.cut, rec.cut);
		rec.by = s.by;
		r.by[s.by ?? 'unk'] = (r.by[s.by ?? 'unk'] ?? 0) + 1;
		if (s.back != null) { rec.back = round(s.back - s.ts, 1); add_val(r.back, rec.back); }
	}
	note(rec);
}

function stop_new(grp, ts, back) {
	push(L.stops, { grp, ts, back, by: null, seen: false, done: false });
}

/* what a stop belongs to, a few seconds later (the journal may be behind) */
function stop_judge(s) {
	s.seen = true;
	s.link = !!C.link(s.ts);
	let p = null;
	for (let x in L.eps) if (x.grp == s.grp && !x.stop && s.ts >= x.ts - 0.5 && s.ts <= x.ts + CUT_WIN) p = x;
	if (p) { p.stop = s; return; }
	s.done = true;
	/* the last viewer here left it (no question seen): as it should be */
	let lv = L.lv[s.grp];
	if (lv && s.ts >= lv.ts - 1 && s.ts - lv.ts <= CUT_WIN && !others(s.grp, lv.h ?? '?', s.ts)) return;
	if (s.link) { O.nq.link++; return; }
	/* every channel at once: the line or the ISP's device, not one channel */
	let off = 0, on = 0;
	for (let g, f in L.flows) {
		if (g == s.grp) continue;
		if (f.up) on++;
		else if (f.stop_t != null && f.stop_t >= s.ts - 3 && f.stop_t <= s.ts + 3) off++;
	}
	if (off && !on) { O.nq.all++; return; }
	let k = others(s.grp, null, s.ts) ? 'rep' : 'norep';
	O.nq[k]++;
	note({ ts: int(s.ts), ch: C.label(s.grp), src: 'none', watched: true, ans: k, stop: 1 });
}

/* one reading of the helper (r = its state, without the test channel) */
function obs_step(r) {
	if (!O.on || held != null || type(r?.groups) != 'array') return;
	let t = r.tsw ?? r.ts;
	if (!(t > 0) || t == L.t) return;
	let dt = (L.t != null && t > L.t) ? t - L.t : 0;
	/* the helper was silent (restarted, hung): a time nothing is known of */
	if (dt > 15 || (L.pid != null && r.pid != L.pid)) {
		push(O.gaps, [ int(L.t), int(t) ]);
		let sv = L.saved;
		L = live();
		L.saved = sv;
	}
	L.t = t;
	L.pid = r.pid;
	let any = false;
	for (let g in r.groups) {
		if (!valid_group(g?.grp) || C.is_data(g.grp)) continue;
		let idle = +(g.idle ?? 0), last = t - idle, up = idle < STOP_S;
		let f = L.flows[g.grp];
		if (!f) {
			L.flows[g.grp] = { up, last, prev: t, gaps: g.gaps ?? 0 };
			any ||= up;
			continue;
		}
		if (up) {
			any = true;
			let gap = ((g.gaps ?? 0) > f.gaps) ? (g.gap_last_ms ?? 0) / 1000.0 : null;
			if (f.stop) {
				/* back: exact when the helper measured the pause, else to the second */
				let b = (gap != null) ? f.stop.ts + gap : (f.prev + last) / 2.0;
				f.stop.back = max(f.stop.ts, min(b, t));
				f.stop.by = C.by(g.grp, f.stop.ts, f.stop.back) ?? 'unk';
				f.stop = null;
			}
			/* stopped and back between two readings */
			else if (f.up && gap != null && gap >= 1) {
				stop_new(g.grp, f.last, f.last + gap);
				L.stops[length(L.stops) - 1].by = C.by(g.grp, f.last, f.last + gap) ?? 'unk';
			}
			f.stop_t = null;
		}
		else if (f.up) {
			stop_new(g.grp, last);
			f.stop = L.stops[length(L.stops) - 1];
			f.stop_t = last;
		}
		f.up = up; f.last = last; f.prev = t; f.gaps = g.gaps ?? 0;
	}
	if (any) O.watch_s += min(dt, 15);

	for (let p in L.eps) {
		if (p.flow != null || t < p.ts) continue;
		let f = L.flows[p.grp];
		p.flow = !!f && f.last >= p.ts - STOP_S - 1;
		p.held = !!C.held(p.grp);
	}
	for (let s in L.stops) {
		if (!s.seen && t - s.ts >= 3) stop_judge(s);
		/* it did not come back: given up when another channel was chosen, or after FOLLOW s */
		if (s.seen && s.back == null && !s.done) {
			let lv = L.lv[s.grp];
			if (lv && lv.ts > s.ts + 1 && t - lv.ts > 5 && !others(s.grp, lv.h ?? '?', t)) { s.by = 'zap'; s.done = true; }
			else if (t - s.ts > FOLLOW) { s.by = 'never'; s.done = true; }
		}
		if (s.back != null && s.seen) s.done = true;
	}
	let keep = [];
	for (let p in L.eps) {
		let q = p.qs[length(p.qs) - 1];
		/* (nobody left here to watch it: its stop is right, not waited for) */
		let gone = p.stop && p.lv && !p.ans && t > p.ts + CUT_WIN + 4 && !others(p.grp, p.lv.h ?? '?', p.ts);
		if (gone) p.stop.done = true;
		let ready = p.stop ? p.stop.done : (t > p.ts + CUT_WIN + 4 && (p.ans || t > q + (p.lim ?? 1) + LATE_S));
		if (ready) settle(p, t);
		else push(keep, p);
	}
	L.eps = keep;
	L.stops = filter(L.stops, (s) => !s.done);
	/* what was heard long ago says nothing any more */
	for (let g, hs in L.hosts) {
		for (let h, x in hs) if (t - max(x.r ?? 0, x.l ?? 0) > 3600) delete hs[h];
		if (!length(hs)) delete L.hosts[g];
	}
	for (let g, f in L.flows) if (t - f.prev > 60 && (!f.stop || f.stop.done)) delete L.flows[g];
}

/* failures brought about by hand: the time is a gap, nothing of it is noted */
function obs_hold(on) {
	if (on) { held ??= now(); return; }
	if (held != null && O.on) {
		push(O.gaps, [ held, max(held, now()) ]);
		let sv = L.saved;
		L = live();
		L.saved = sv;
	}
	held = null;
}

function obs_save(force) {
	let t = now();
	if (!force && t - L.saved < 15 && t >= L.saved) return;
	L.saved = t;
	write_atomic(FILE, sprintf('%J', { ...O, saved: t }));
}

/* the table as it stands: { on, from, until, hours, gaps, gap_s, idle, nq,
 * watch_s, rows: [ ... ], recent, open } */
function obs_out() {
	if (O.from == null) return null;
	let rows = [], gs = 0;
	let med = (l) => { if (!length(l)) return null; let s = sort([ ...l ], (a, b) => a - b); return s[int(length(s) / 2)]; };
	for (let k in sort(keys(O.rows))) {
		let r = O.rows[k];
		push(rows, { src: r.src, watched: r.watched, ans: r.ans, n: r.n, rep: r.rep, stop: r.stop, link: r.link, by: r.by,
			ms: med(r.ms), ms_max: length(r.ms) ? max(...r.ms) : null, cut: med(r.cut),
			back: med(r.back), back_max: length(r.back) ? max(...r.back) : null, back_n: length(r.back) });
	}
	for (let g in O.gaps) gs += max(0, g[1] - g[0]);
	return { on: O.on, from: O.from, until: O.until, end: O.end, why: O.why, gaps: length(O.gaps), gap_s: gs, idle: O.idle,
		nq: { ...O.nq }, watch_s: int(O.watch_s), rows, recent: O.recent, open: length(L.eps) };
}

function obs_start(until) {
	O = fresh();
	L = live();
	O.on = true;
	O.from = now();
	O.until = until;
	if (held != null) held = O.from;
	obs_save(true);
}

/* questions not followed to their end are left out of the table */
function obs_stop(why) {
	if (!O.on) return false;
	O.on = false;
	O.end = now();
	O.why = why;
	L = live();
	obs_save(true);
	return true;
}

/* the collector was restarted: goes on, with the time in between as a gap */
function obs_load() {
	let j;
	try { j = json(fs.readfile(FILE) || 'null'); } catch (e) { j = null; }
	if (type(j) != 'object' || type(j.from) != 'int' || type(j.rows) != 'object') return;
	O = { ...fresh(), ...j };
	let sv = O.saved;
	delete O.saved;
	/* the helper numbers the decoders anew */
	O.dec = {};
	if (O.on) push(O.gaps, [ min(sv ?? now(), now()), now() ]);
}

function obs_on() { return O.on; }
function obs_due(t) { return O.on && O.until != null && t >= O.until; }

/* the clock was stepped (clock.uc) */
function obs_shift(by) {
	for (let k in [ 'from', 'until', 'end' ]) if (O[k] != null) O[k] += by;
	O.gaps = map(O.gaps, (g) => [ g[0] + by, g[1] + by ]);
	for (let r in O.recent) r.ts += by;
	if (held != null) held += by;
	L = live();
}

export { obs_init, obs_entry, obs_step, obs_out, obs_start, obs_stop, obs_load, obs_save, obs_on, obs_due, obs_shift, obs_hold };
