'use strict';

/* luci-app-isp-tester: the TV test tab, part 3 - the active tests' results.
 * isp-tester-igmp only measures; here its numbers are judged. Every result:
 * { id, res: ok | problem | unknown | na, why, ...numbers }. */

import { round } from './common.uc';
import { median } from './parsers.uc';

const TESTS = [ 'a1', 'a2', 'a3', 'a4', 'a5', 'a6', 'a7', 'a8', 'a9', 'a10', 'a11' ];
const FULL = [ 'a1', 'a2', 'a3', 'a4', 'a5', 'a6', 'a7', 'a9', 'a11' ];
const SLOW_MS = 3000;       /* a channel asked for that comes later than this */
const EDGE = 0.9;

function vals(runs, k) { return filter(map(runs, (r) => r[k]), (v) => v != null); }
function mid(l) { return length(l) ? round(median(l), 0) : null; }
function cuts(runs) { return length(filter(runs, (r) => r.cut)); }

/* the runs in which the ISP asked and the answer left in time. The rest prove
 * nothing: without a question there was nothing to answer */
function fair(runs) {
	return filter(runs, (r) => length(r.q) && length(r.ans) && r.ans[0] < (r.mr ?? 1000) * EDGE);
}

/*
 * One of two viewers leaves, the other answers. They share one address, as
 * another one could break the ISP's limit per line: an ISP that keeps a list
 * of the viewers sees one, and stops the channel at the leave without asking.
 * That is right from its side, so it is "unknown", no fault.
 */
function keep(id, runs) {
	let f = fair(runs), n = length(f), c = cuts(f);
	let o = { id, n, of: length(runs), cut: c, gap: length(f) ? max(0, ...vals(f, 'gap_ms')) : null,
		ans: mid(map(f, (r) => r.ans[0])), cut_ms: mid(vals(filter(f, (r) => r.cut), 'cut_ms')) };
	if (!length(runs)) return { ...o, res: 'unknown', why: 'not_run' };
	if (!n) return { ...o, res: 'unknown', why: length(filter(runs, (r) => length(r.q))) ? 'late' : cuts(runs) ? 'no_ask_cut' : 'no_ask' };
	if (c) return { ...o, res: 'problem', why: 'cut' };
	return { ...o, res: 'ok', why: 'kept' };
}

let judge = {
	a1: (r) => {
		let ms = vals(r, 'first_ms'), o = { id: 'a1', n: length(r), ok: length(ms), ms: mid(ms), max: length(ms) ? max(...ms) : null };
		if (!length(ms)) return { ...o, res: 'unknown', why: 'no_stream' };
		if (length(ms) < length(r)) return { ...o, res: 'problem', why: 'missing' };
		return (o.max > SLOW_MS) ? { ...o, res: 'problem', why: 'slow' } : { ...o, res: 'ok', why: 'came' };
	},
	a2: (r) => {
		let nq = map(r, (x) => length(x.q)), c = filter(r, (x) => x.cut);
		let o = { id: 'a2', n: length(r), cut: length(c), q: length(nq) ? max(...nq) : 0, q_ms: mid(map(filter(r, (x) => length(x.q)), (x) => x.q[0])),
			lim: vals(r, 'mr')[0] ?? null, ms: mid(vals(c, 'last_ms')) };
		if (!length(r)) return { ...o, res: 'unknown', why: 'not_run' };
		if (!length(c)) return { ...o, res: 'unknown', why: 'never_cut' };
		return { ...o, res: 'ok', why: o.q ? 'asks' : 'no_ask' };
	},
	a3: (r) => keep('a3', r),
	a11: (r) => keep('a11', r),
	a4: (r) => {
		let lim = vals(r, 'mr')[0] ?? null, asked = filter(r, (x) => length(x.q));
		/* a late answer brings the channel back like a new request: 100 ms after
		 * the cut the pause is too short to count as one (CUT_MS in igmp.c), but
		 * longer than any in the runs answered in time */
		let base = mid(vals(filter(asked, (x) => !x.cut && x.delay < (lim ?? 1000) * EDGE), 'gap_ms'));
		let l = map(asked, (x) => ({ delay: x.delay, gap: x.gap_ms,
			cut: !!x.cut || (base != null && x.delay > (lim ?? 1000) && x.gap_ms >= max(80, 3 * base)) }));
		let bad = map(filter(l, (x) => x.cut), (x) => x.delay);
		let good = map(filter(l, (x) => !x.cut && (!length(bad) || x.delay < min(...bad))), (x) => x.delay);
		let o = { id: 'a4', list: l, lim, kept: length(good) ? max(...good) : null, cut: length(bad) ? min(...bad) : null };
		if (!length(l)) return { ...o, res: 'unknown', why: 'no_ask' };
		/* an answer well within the time was not enough */
		if (length(filter(bad, (d) => d < (lim ?? 1000) * EDGE))) return { ...o, res: 'problem', why: 'early' };
		return { ...o, res: 'ok', why: length(bad) ? 'limit' : 'lenient' };
	},
	a5: (r) => {
		let x = r[0], o = { id: 'a5', q: length(x?.q ?? []), gap: x?.gap_ms };
		if (!x) return { ...o, res: 'unknown', why: 'not_run' };
		if (!o.q) return { ...o, res: 'unknown', why: 'no_ask' };
		if (o.q < 2) return { ...o, res: 'na', why: 'one_question' };
		return x.cut ? { ...o, res: 'problem', why: 'cut' } : { ...o, res: 'ok', why: 'second' };
	},
	/* against a11 (all = the results of the others) */
	a6: (r, all) => {
		let o = { ...keep('a6', r) }, base = all.a11;
		o.base = base?.cut; o.base_n = base?.n;
		if (o.why != 'cut' && o.why != 'kept') return o;
		if (!(base?.n > 0)) return { ...o, res: 'unknown', why: 'no_base' };
		if (!base.cut) return { ...o, res: 'unknown', why: 'nothing' };
		/* (by share: a run without a question counts in neither) */
		let a = o.cut * 1.0 / o.n, b = base.cut * 1.0 / base.n;
		if (base.cut >= 3 && a <= b / 2) return { ...o, res: 'ok', why: 'helps' };
		if (a >= b * 0.8) return { ...o, res: 'problem', why: 'no_help' };
		return { ...o, res: 'unknown', why: 'unclear' };
	},
	a7: (r) => {
		let c = filter(r, (x) => x.cut_ms != null), ms = vals(c, 'first_ms');
		let o = { id: 'a7', n: length(c), ok: length(ms), ms: mid(ms), max: length(ms) ? max(...ms) : null };
		if (!length(c)) return { ...o, res: 'unknown', why: 'never_cut' };
		if (length(ms) < length(c)) return { ...o, res: 'problem', why: 'missing' };
		return (o.max > SLOW_MS) ? { ...o, res: 'problem', why: 'slow' } : { ...o, res: 'ok', why: 'back' };
	},
	a8: (r) => {
		let x = r[0], o = { id: 'a8', q: length(x?.gq ?? []), s: x?.cut_ms != null ? round(x.cut_ms / 1000.0, 0) : null, lim: x?.limit_ms ? int(x.limit_ms / 1000) : null };
		if (!x) return { ...o, res: 'unknown', why: 'not_run' };
		if (x.foreign > 0) return { ...o, res: 'unknown', why: 'foreign' };
		if (!o.q) return { ...o, res: 'unknown', why: 'no_query' };
		return { ...o, res: 'ok', why: o.s != null ? 'cut' : 'kept' };
	},
	a9: (r) => {
		let l = map(r, (x) => ({ away: x.away, back: !!x.back, ms: x.first_ms, gap: x.gap_ms })), bad = filter(l, (x) => !x.back);
		let o = { id: 'a9', n: length(l), ok: length(l) - length(bad), list: l };
		if (!length(l)) return { ...o, res: 'unknown', why: 'not_run' };
		return length(bad) ? { ...o, res: 'problem', why: 'lost' } : { ...o, res: 'ok', why: 'back' };
	},
	a10: (r) => {
		let x = r[0], o = { id: 'a10', ms: x?.first_ms, gap: x?.gap_ms };
		if (!x) return { ...o, res: 'unknown', why: 'not_run' };
		if (x.first_ms == null) return x.kept ? { ...o, res: 'unknown', why: 'no_second' } : { ...o, res: 'problem', why: 'cut' };
		return x.kept ? { ...o, res: 'ok', why: 'both' } : { ...o, res: 'problem', why: 'cut' };
	}
};

/* j = what isp-tester-igmp wrote; tests = the ones asked for */
function active_judge(j, tests) {
	let all = {}, order = [ ...filter(tests, (t) => t != 'a6'), ...filter(tests, (t) => t == 'a6') ];
	for (let t in order) {
		if (!judge[t]) continue;
		let runs = j?.tests?.[t]?.runs;
		runs = (type(runs) == 'array') ? filter(runs, (x) => type(x) == 'object') : [];
		if (j?.reason == 'no_stream') all[t] = { id: t, res: 'unknown', why: 'no_stream' };
		else if (!length(runs)) all[t] = { id: t, res: 'unknown', why: 'not_run' };
		else {
			all[t] = judge[t](runs, all);
			/* stopped in the middle: only what was measured until then */
			let want = j.tests[t].n;
			/* (a1: a channel the ISP never stopped cannot be asked for again) */
			if (want > length(runs) && !(t == 'a1' && j.state == 'done' && !j.reason)) all[t].part = [ length(runs), want ];
			if (all[t].part && all[t].res == 'ok') { all[t].res = 'unknown'; all[t].why = 'part'; }
		}
	}
	return filter(map(TESTS, (t) => all[t]), (x) => x != null);
}

export { TESTS, FULL, active_judge };
