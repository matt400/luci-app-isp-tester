'use strict';

/*
 * luci-app-isp-tester: the change lab, part 5 - the long test. The change is
 * switched on and off by turns for hours, and the freezes are counted on both
 * sides. Nothing here touches the router (lab-run.uc does).
 *
 * The freezes are counted here and not taken from the timeline: its judgement
 * needs the bridge's table, which stands still while snooping is off - every
 * switch-off would be a freeze on that side only. This looks at both sides
 * through the same eyes: the streams and the decoders' own IGMP messages.
 */

import { real, blind_to, at_home, unseen, ports_seen } from './labcase.uc';

const STOP_S = 2;           /* s without data: the picture stands still */
const SHORT_S = 3;          /* s a port gets too little */
const CALM_S = 8;           /* s after a channel started or came back: the port's counter, read every 3 s, still
                             * holds the time without it - one freeze was counted twice */
const LEAVE_S = 2;          /* s after the stop in which a leave still explains it (written once a second) */
const WAIT_S = 180;         /* s to find out whether anybody missed the picture */
const LIST_MAX = 100;       /* freezes kept with their time */
/* s without a freeze until the next one is another episode. What stops the
 * picture seldom does it once: a decoder that lost its place starts over some
 * seconds later, a line in trouble breaks again within the minute, and what
 * hangs on the IGMP queries comes back with the next one (125 s apart at most,
 * the default). One cause within that time, one episode - counted as single
 * freezes, three in a row passed for an effect of the change in 40 % of the
 * tests that had none */
const EPISODE_S = 120;
const OFF_MIN = 135;        /* s without the change between two turns with it (turns) */
const KEEP_MAX = 600;       /* freezes held apart; the oldest half is only summed up then */
const CHANCE = 0.025;       /* on each of the two sides: 5 % together */
const MIN_WATCH = 600;      /* s watched on each side, else there is no result */
const STRIKES = 3;          /* turns in a row that had to be cut short */

const NEAR_S = 10;          /* s around another cause in which a freeze is its doing */
function nil() { return { a: 0, b: 0, swap: 0, other: 0 }; }

/* flow: grp -> { last, need }, pend: grp -> a stop not decided yet, left:
 * grp -> { host: true }, port: the same as pend for ports. n: episodes, f:
 * freezes, all: the freezes by time, n0 / f0: those no longer in it */
function fz_new() { return { flow: {}, pend: {}, left: {}, port: {}, n: nil(), f: nil(), n0: nil(), f0: nil(), all: [], why: [], busy: null }; }

/* why: [ { a, b, k } ], what else stops the TV: from when to when (b = null: still
 * going on). -> its code, null = none */
function other_cause(why, x) {
	for (let c in why)
		if (x.t0 + (x.dur ?? 0) >= c.a - NEAR_S && (c.b == null || x.t0 <= c.b + NEAR_S)) return c.k;
	return null;
}

/* freezes (by time) into episodes. What had another cause is neither for nor
 * against the change, on whichever side it happened. One that goes on over a switch belongs to
 * the side it began on: the other one did not bring it about */
function episodes(all, why, n, f) {
	let ep = null, was = null;
	for (let x in all) {
		x.why = other_cause(why, x);
		if (x.why) {
			x.in = 'other';
			f.other++;
			if (was == null || x.t0 - was > EPISODE_S) n.other++;
			was = x.t0 + (x.dur ?? 0);
			continue;
		}
		if (!ep || x.t0 - ep.end > EPISODE_S) { ep = { side: x.side, end: x.t0 }; n[ep.side]++; }
		ep.end = max(ep.end, x.t0 + (x.dur ?? 0));
		f[x.in = ep.side]++;
	}
}
/* counted anew every time: one may be found minutes late, or grow longer */
function tally(D) {
	D.n = { ...D.n0 }; D.f = { ...D.f0 };
	episodes(D.all, D.why, D.n, D.f);
}
/* found out later, as a rule: the outage is logged when it has lasted a while */
function fz_why(D, why) {
	if (sprintf('%J', why) == sprintf('%J', D.why)) return;
	D.why = why;
	tally(D);
}

function count(D, p, dur) {
	let l = D.all, i = length(l);
	/* all channels at once is one freeze */
	for (let k = i - 1; k >= 0 && k > i - 20; k--)
		if (p.t0 - l[k].t0 <= 5 && p.t0 - l[k].t0 >= -5) {
			p.item = l[k];
			if (dur > (p.item.dur ?? 0)) { p.item.dur = dur; tally(D); }
			return p.item;
		}
	p.item = { t0: p.t0, side: p.side, port: p.port, dur };
	while (i > 0 && l[i - 1].t0 > p.t0) i--;
	splice(l, i, 0, p.item);
	if (length(l) > KEEP_MAX) {
		episodes(slice(l, 0, KEEP_MAX / 2), D.why, D.n0, D.f0);
		D.all = slice(l, KEEP_MAX / 2);
	}
	tally(D);
	return p.item;
}

/* the last ones for the report. s: since the start, side: that of the episode */
function fz_list(D, m0, ts) {
	return map(slice(D.all, -LIST_MAX), (x) => ({ ts: int(ts + x.t0 - m0), side: x.in, why: x.why, port: x.port, dur: x.dur }));
}

/*
 * One look. x = { t: the helper's clock, groups: { grp: idle }, jrn: [ new
 * entries ], exp: { port: [ grp ] }, short: [ port ] or null, side: (t) => a |
 * b | swap }. Returns the ports nobody missed anything on: no channel is
 * expected there any more
 */
function fz_look(D, x) {
	let t = x.t, gone = [];
	for (let e in x.jrn) {
		if (e.o || !e.grp) continue;
		let p = D.pend[e.grp];
		if (e.k == 'R') {
			delete D.left[e.grp];
			if (p && e.w > p.t0 + 0.5) p.want = true;      /* still asked for: missed */
		}
		else if (e.k == 'L') {
			(D.left[e.grp] ??= {})[e.h >= 0 ? `${e.h}` : `s${e.s}`] = true;
			if (p && e.w > p.t0 + LEAVE_S) p.want = true;  /* changed only when it stood still */
			else if (p && length(D.left[e.grp]) >= p.need) delete D.pend[e.grp];
			for (let k in keys(D.port)) {
				let q = D.port[k];
				if (index(x.exp[k] ?? [], e.grp) < 0) continue;
				if (e.w > q.t0 + LEAVE_S && e.w - q.t0 >= SHORT_S) count(D, q, int(e.w - q.t0 + 0.5));
				delete D.port[k];
			}
		}
	}
	for (let g, idle in x.groups) {
		if (idle >= STOP_S) continue;
		if (!D.flow[g]) D.busy = t;
		let p = D.pend[g], f = (D.flow[g] ??= { need: 1 });
		if (p) {
			let dur = int(t - idle - p.t0 + 0.5);
			if (p.item) { p.item.dur = max(p.item.dur ?? 0, dur); tally(D); }
			else count(D, p, dur);
			delete D.pend[g];
		}
		f.last = t - idle;
		/* (a decoder that has left is still one that had it) */
		if (!D.left[g]) f.need = max(1, length(filter(keys(x.exp), (k) => index(x.exp[k], g) >= 0)));
	}
	for (let g in keys(D.flow)) {
		if (x.groups[g] != null && x.groups[g] < STOP_S) continue;
		let f = D.flow[g];
		if (t - f.last < STOP_S) continue;
		delete D.flow[g];
		if (length(D.left[g] ?? {}) >= f.need) continue;       /* the viewers' doing */
		D.pend[g] = { t0: f.last, side: x.side(f.last), need: f.need };
	}
	for (let g in keys(D.pend)) {
		let p = D.pend[g];
		if (p.want && !p.item && t - p.t0 > LEAVE_S + 2) count(D, p, null);
		/* nobody has asked for it again: a decoder switched off without a word */
		if (t - p.t0 > WAIT_S || t < p.t0 - 5) delete D.pend[g];
	}
	if (x.short != null) {
		if (D.busy == null || t - D.busy > CALM_S || t < D.busy) for (let k in x.short) D.port[k] ??= { t0: t, side: x.side(t), port: k };
		for (let k in keys(D.port)) {
			let q = D.port[k];
			if (index(x.short, k) < 0) {
				if (t - q.t0 >= SHORT_S) count(D, q, int(t - q.t0 + 0.5));
				delete D.port[k];
			}
			else if (t - q.t0 > WAIT_S || t < q.t0 - 5) { delete D.port[k]; push(gone, k); }
		}
	}
	return gone;
}

/* s of one turn: { on, off }. most: what the change may last (labcase.uc).
 * off_min: the decoders have to answer one general query in between (125 s
 * apart at most, 10 s to answer), or the bridge's table runs out */
function turns(secs, most) {
	let on = max(300, min(3600, int(secs / 8)));
	if (most) on = min(on, most);
	return { on, off: max(on, OFF_MIN) };
}

/*
 * The order of the turns, by chance. Strictly by turns they may run in step with
 * what else comes at fixed times (the ISP's queries every 125 s, a cron job
 * every hour), and its freezes all fall on one side. So: in pairs, each of them
 * the change first or last, and of a length of their own. A pair is of one
 * length, and between two turns with the change there are always OFF_MIN s
 * without it. The seed makes the same order again: it is in the report.
 * plan_next() -> { side, secs }
 */
function plan_new(seed, turn) { return { x: (seed ^ 0x2545f491) & 0x7fffffff, turn, q: [], last: 'b' }; }
function chance(G) { G.x = (G.x * 1103515245 + 12345) & 0x7fffffff; return (G.x >> 8) / 8388608.0; }
function plan_next(G) {
	if (!length(G.q)) {
		let f = 0.8 + 0.2 * chance(G), on = max(min(300, G.turn.on), int(G.turn.on * f)), off = max(OFF_MIN, int(G.turn.off * f));
		for (let side in (chance(G) < 0.5 ? [ 'a', 'b' ] : [ 'b', 'a' ])) {
			if (side == 'b' && G.last == 'b') push(G.q, { side: 'a', secs: OFF_MIN + int(20 * chance(G)) });
			push(G.q, { side, secs: side == 'b' ? on : off });
			G.last = side;
		}
	}
	return shift(G.q);
}

/* the sum of p(i) for i = lo..hi: n freezes fall on a side that has the part q
 * of the time watched */
function binom(n, q, lo, hi) {
	let p = 1.0, sum = 0.0;
	for (let i = 0; i < n; i++) p *= 1 - q;
	for (let i = 0; i <= n; i++) {
		if (i >= lo && i <= hi) sum += p;
		p = p * (n - i) / (i + 1) * q / (1 - q);
	}
	return sum;
}

/* more or fewer episodes than chance gives? -> none | same | worse | better.
 * Two tests, one for each direction: CHANCE for each, 5 % for both */
function fz_compare(a, ta, b, tb) {
	if (!(a + b > 0)) return 'none';
	if (!(ta > 0 && tb > 0)) return 'same';
	/* (hundreds: scaled down, or the first term is 0) */
	let n = a + b, k = b;
	if (n > 400) { k = int(b * 400.0 / n); n = 400; }
	let q = tb * 1.0 / (ta + tb);
	if (binom(n, q, k, n) <= CHANCE) return 'worse';
	if (binom(n, q, 0, k) <= CHANCE) return 'better';
	return 'same';
}

/* With e episodes expected on each side, a change that ends them all is found in
 * 4 tests of 5 from e = 8 on, one that halves them from e = 50 on (fz_compare
 * worked out for every pair of Poisson counts; 4 find the end of all in 21 %) */
const NEED_ALL = 8, NEED_HALF = 50;
const CALM_WATCH = 7200;    /* s watched on each side without a freeze that say something */

/* the most (up) or the least part of n episodes that chance still puts b of on
 * a side: the ends of the 95 % interval (Clopper-Pearson) */
function part(n, b, up) {
	if (up ? b == n : b == 0) return up ? 1.0 : 0.0;
	let lo = 0.0, hi = 1.0;
	for (let i = 0; i < 40; i++) {
		let q = (lo + hi) / 2;
		if ((up ? binom(n, q, 0, b) : binom(n, q, b, n)) < CHANCE == !!up) hi = q; else lo = q;
	}
	return (lo + hi) / 2;
}

/*
 * What the result is worth. a, b: episodes, ta, tb: s watched
 * -> { lo, hi: how many times as many an hour with the change as without it (95 %,
 *   hi null = no limit), can: null | all | half - what would have been noticed,
 *   all_s, half_s: s still to be watched until it would, null = not known }
 */
function fz_worth(a, ta, b, tb) {
	let o = { lo: null, hi: null, can: null, all_s: null, half_s: null }, n = a + b;
	if (!(ta > 0 && tb > 0) || !n) return o;
	let k = b, t = ta * 1.0 / tb, times = (p) => p >= 1 ? null : int(p / (1 - p) * t * 100 + 0.5) / 100.0;
	if (n > 400) { k = int(b * 400.0 / n); n = 400; }
	o.lo = times(part(n, k, false)); o.hi = times(part(n, k, true));
	/* how often it freezes as it is; none there yet: of all */
	let per = a ? a * 1.0 / ta : (a + b) * 1.0 / (ta + tb), more = (e) => int(max(0, e / per - ta) + max(0, e / per - tb));
	o.all_s = more(NEED_ALL); o.half_s = more(NEED_HALF);
	o.can = !o.half_s ? 'half' : !o.all_s ? 'all' : null;
	return o;
}

/* are both sides the same evening, the same channels? A side watched at another
 * time of the day or on many more channels differs by that as well. hours: s
 * watched in each quarter of the day */
function mixed(A, B) {
	let out = [], a = A?.channels, b = B?.channels, sum = (l) => { let n = 0; for (let v in l) n += v; return n; };
	if (a != null && b != null && max(a, b) >= 2 * min(a, b) && max(a, b) - min(a, b) >= 3) push(out, 'channels');
	let ha = A?.hours ?? [], hb = B?.hours ?? [], na = sum(ha), nb = sum(hb), d = 0;
	if (na > 0 && nb > 0) {
		for (let i = 0; i < 4; i++) { let x = ha[i] * 1.0 / na - hb[i] * 1.0 / nb; d += x < 0 ? -x : x; }
		if (d / 2 > 0.3) push(out, 'hours');
	}
	return out;
}

/*
 * R = { end, A, B: all turns without / with the change, n: { a, b } episodes, same,
 * back }, cmp = labcase.uc compare(). Ended early, it is judged by what there
 * is: a night's result is not thrown away with a press of Stop
 */
const NEVER = [ 'apply', 'overridden', 'killed', 'no_undo' ], CUT = [ 'stopped', 'collector' ];
function verdict_long(R, cmp) {
	let why = [], v = 'PASS', tb = R.B?.watch_s ?? 0, ta = R.A?.watch_s ?? 0, code = R.end?.code;
	let worth = fz_worth(R.n.a, ta, R.n.b, tb);
	let sham = length(R.changes) && !real(R.changes);
	let out = () => ({ v: sham && v == 'REGRESS' ? 'DEGRADED' : v, why: sham && index([ 'DEGRADED', 'REGRESS' ], v) >= 0 ? [ 'aa_diff', ...why ] : why, cmp, worth, mixed: mixed(R.A, R.B), unseen: unseen(R.A, R.B), rule_out: (tb > 0 && !R.n.b) ? int(3 * 36000.0 / tb + 0.5) / 10.0 : null });
	if (R.same === false) push(why, 'not_same');
	if (R.back === false) push(why, 'no_return');
	if (index(NEVER, code) >= 0) { v = 'ABORTED'; push(why, code); return out(); }
	if (code && index(CUT, code) < 0) { v = 'REGRESS'; push(why, code); return out(); }
	if (code) push(why, code);
	if (ta < MIN_WATCH || tb < MIN_WATCH) { v = 'ABORTED'; push(why, 'little_tv'); return out(); }
	let f = fz_compare(R.n.a, ta, R.n.b, tb);
	push(why, `fz_${f}`);
	if (f == 'worse') v = 'REGRESS';
	/* the rest is looked at as in the short test, but only as "slightly worse":
	 * hours differ also by themselves */
	for (let m in cmp) {
		if (R.A.cap > 0 || R.B.cap > 0) { if (m.where == 'uplink') m.res = 'nodata'; }
		if (m.res == 'bad') m.res = 'worse';
		if (m.res == 'worse') { if (v == 'PASS') v = 'DEGRADED'; push(why, m.id); }
	}
	if (v == 'PASS' && at_home(R.changes) && !ports_seen(R.A, R.B)) { v = 'ABORTED'; why = [ ...filter(why, (c) => !match(c, /^fz_/)), 'no_ports' ]; return out(); }
	if (v == 'PASS' && index([ 'none', 'same' ], f) >= 0 && blind_to(R.changes, R.chip)) { v = 'LITTLE'; push(why, 'snoop_short'); }
	if (v == 'PASS' && (R.same === false || R.back === false)) v = 'DEGRADED';
	/* nothing was changed: a difference shows how far the method can be trusted */
	if (sham && f == 'better') v = 'DEGRADED';
	/* "may be chance" is not "no harm", unless half as many would have shown */
	if (v == 'PASS' && (f == 'same' ? worth.can != 'half' : f == 'none' && (ta < CALM_WATCH || tb < CALM_WATCH))) v = 'LITTLE';
	if (R.A.cap > 0 || R.B.cap > 0) push(why, 'cap');
	return out();
}

export { MIN_WATCH, STRIKES, EPISODE_S, OFF_MIN, plan_new, plan_next, fz_new, fz_look, fz_list, fz_why, turns, fz_compare, fz_worth, mixed, verdict_long };
