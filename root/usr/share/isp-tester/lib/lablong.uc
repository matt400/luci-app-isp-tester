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

import { at_home, unseen, ports_seen } from './labcase.uc';

const STOP_S = 2;           /* s without data: the picture stands still */
const SHORT_S = 3;          /* s a port gets too little */
const CALM_S = 8;           /* s after a channel started or came back: the port's counter, read every 3 s, still
                             * holds the time without it - one freeze was counted twice */
const LEAVE_S = 2;          /* s after the stop in which a leave still explains it (written once a second) */
const WAIT_S = 180;         /* s to find out whether anybody missed the picture */
const LIST_MAX = 100;       /* freezes kept with their time */
const MIN_WATCH = 600;      /* s watched on each side, else there is no result */
const STRIKES = 3;          /* turns in a row that had to be cut short */

/* flow: grp -> { last, need }, pend: grp -> a stop not decided yet, left:
 * grp -> { host: true }, port: the same as pend for ports */
function fz_new() { return { flow: {}, pend: {}, left: {}, port: {}, n: { a: 0, b: 0, swap: 0 }, list: [], last: null, busy: null }; }

function count(D, p, dur) {
	/* all channels at once is one freeze */
	if (D.last && p.t0 - D.last.ts <= 5 && p.t0 - D.last.ts >= -5) {
		if (dur > (D.last.dur ?? 0)) D.last.dur = dur;
		return p.item = D.last;
	}
	p.item = D.last = { ts: int(p.t0), side: p.side, port: p.port, dur };
	D.n[p.side]++;
	push(D.list, p.item);
	if (length(D.list) > LIST_MAX) shift(D.list);
	return p.item;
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
			if (p.item) p.item.dur = max(p.item.dur ?? 0, dur);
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
	return { on, off: max(on, 135) };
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

/* more or fewer freezes than chance gives (5 %)? -> none | same | worse | better */
function fz_compare(a, ta, b, tb) {
	if (!(a + b > 0)) return 'none';
	if (!(ta > 0 && tb > 0)) return 'same';
	/* (hundreds: scaled down, or the first term is 0) */
	let n = a + b, k = b;
	if (n > 400) { k = int(b * 400.0 / n); n = 400; }
	let q = tb * 1.0 / (ta + tb);
	if (binom(n, q, k, n) <= 0.05) return 'worse';
	if (binom(n, q, 0, k) <= 0.05) return 'better';
	return 'same';
}

/*
 * R = { end, A, B: all turns without / with the change, n: { a, b }, same,
 * back }, cmp = labcase.uc compare(). Ended early, it is judged by what there
 * is: a night's result is not thrown away with a press of Stop
 */
const NEVER = [ 'apply', 'overridden', 'killed' ], CUT = [ 'stopped', 'collector' ];
function verdict_long(R, cmp) {
	let why = [], v = 'PASS', tb = R.B?.watch_s ?? 0, ta = R.A?.watch_s ?? 0, code = R.end?.code;
	let out = () => ({ v, why, cmp, unseen: unseen(R.A, R.B), rule_out: (tb > 0 && !R.n.b) ? int(3 * 36000.0 / tb + 0.5) / 10.0 : null });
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
	if (v == 'PASS' && (R.same === false || R.back === false)) v = 'DEGRADED';
	if (R.A.cap > 0 || R.B.cap > 0) push(why, 'cap');
	return out();
}

export { MIN_WATCH, STRIKES, fz_new, fz_look, turns, fz_compare, verdict_long };
