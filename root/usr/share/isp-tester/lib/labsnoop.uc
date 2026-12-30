'use strict';

/*
 * luci-app-isp-tester: the change lab, part 6 - "should IGMP snooping be on?"
 * One question, answered in two stages. Nothing here touches the router
 * (lab-run.uc does).
 *
 *   1  snooping off for TRIAL_S, up to three times with REST_S with it in between.
 *      Whoever keeps the channels alive (the operator, a router on the way) forgets
 *      a decoder that has not reported for 260 s, so what stops then stops within
 *      this time. Once may be chance: it takes two stops after about the same time,
 *      and none in the rests
 *   2  only when nothing stopped: hours with and without it by turns (lablong.uc),
 *      and the freezes on both sides compared
 *
 * Before it starts, forecast() says what is to be expected. That is no result.
 */

const TRIAL_S = 900;        /* s without snooping: three times 260 s and more */
const TRIES = 3;
const REST_S = 600;         /* s with it between two trials that are looked at ... */
const BACK_S = 60;          /* ... after those in which the TV may still come back */
const NEAR_S = 30;          /* s two stops may differ and still have one cause */
const AGAIN = 20;           /* trials begun anew (another channel, a script) until it is given up */
const TURN_S = 10800;       /* s of one phase in stage 2, less up to a fifth (lablong.uc) */
const WATCH_S = 7 * 86400;  /* s watched at most in stage 2 */
const WALL_S = 14 * 86400;  /* s until it ends anyway */
const FRESH_S = 150;        /* s since the last report that is still an answer to the last query (125 s apart, 10 s to answer) */
const QUIET_S = 2 * 86400;  /* s watched on each side without one freeze: nothing to tell apart */

/* who has to do something when a channel has stopped? kind: input (it comes no
 * more) or port (it comes, and does not reach a port). rep, ask: s from the last
 * report that left for the operator, and from its last query, null = none seen */
function stop_who(kind, rep, ask) {
	if (kind == 'port') return 'router';
	if (rep == null && ask == null) return null;
	return (rep != null && rep <= FRESH_S) ? 'isp' : 'home';
}

/*
 * tries: [ { s: until it stopped, null = it did not; k: input | port | full } ],
 * rests: stops while snooping was on in between
 * -> { next: 'try' | 'long' | 'over', stop: s, full: true, once: true }
 */
function tries_judge(tries, rests) {
	let n = length(tries), stops = filter(tries, (t) => t.s != null && t.k != 'full'), full = length(filter(tries, (t) => t.k == 'full'));
	if (!n) return { next: 'try' };
	/* a port that fills up does so because of the load: twice is no chance */
	if (full >= 2) return { next: 'over', full: true };
	for (let i = 0; i < length(stops); i++) for (let k = i + 1; k < length(stops); k++) {
		let d = stops[i].s - stops[k].s;
		/* (a port that gets too little and a channel that no longer comes are two things) */
		if (stops[i].k != stops[k].k || d > NEAR_S || d < -NEAR_S) continue;
		return rests ? { next: 'over', once: true } : { next: 'over', stop: int((stops[i].s + stops[k].s) / 2), who: stops[k].who ?? stops[i].who };
	}
	if (!length(stops) && !full) return { next: 'long' };
	return n < TRIES ? { next: 'try' } : { next: 'over', once: true };
}

/*
 * The answer. r = { judge: tries_judge(), end: why it was ended early, long: null or
 * { n: { a, b } episodes, ta, tb: s watched, f: fz_compare(), worth: fz_worth(),
 * harm: a port was full or lost packets without it, stop: the end of the turns } }
 * -> { a: on | off | same | unknown, why, s, who, more: s still to watch }
 *   on    leave it on   (why: stops, full, worse)
 *   off   better off    (why: fewer)
 *   same  no matter     (why: same, quiet)
 */
function snoop_answer(r) {
	let j = r.judge ?? {}, l = r.long;
	if (j.stop != null) return { a: 'on', why: 'stops', s: j.stop, who: j.who };
	if (j.full) return { a: 'on', why: 'full' };
	if (l) {
		if (l.harm) return { a: 'on', why: 'full' };
		if (l.stop == 'tv_stop' || l.stop == 'port_short') return { a: 'on', why: 'stops', who: l.who };
		if (l.f == 'worse') return { a: 'on', why: 'worse' };
		if (l.f == 'better') return { a: 'off', why: 'fewer' };
		if (l.f == 'same' && l.worth?.can == 'half') return { a: 'same', why: 'same' };
		if (l.f == 'none' && l.ta >= QUIET_S && l.tb >= QUIET_S) return { a: 'same', why: 'quiet' };
		return { a: 'unknown', why: 'little', more: l.worth?.half_s ?? (l.f == 'none' ? int(max(0, QUIET_S - l.ta) + max(0, QUIET_S - l.tb)) : null) };
	}
	return { a: 'unknown', why: j.once ? 'once' : 'early' };
}

/*
 * What is to be expected, from what is known before anything is changed.
 * f = { flood: % of the slowest port, flood_max, who: isp | router | other | none | null (asks),
 *   reports: some left for the operator, shared: [ wifi, others ], per_vlan }
 * -> { a: on | null, why: [ codes ] }
 */
function forecast(f) {
	let why = [], a = null;
	if (f.flood == null) push(why, 'flood_unknown');
	else if (f.flood > f.flood_max) { a = 'on'; push(why, 'flood'); }
	else push(why, 'fits');
	for (let s in f.shared ?? []) push(why, s);
	/* (the bridge asks only while its snooping is on: br_multicast_send_query) */
	if (f.who == 'router') { a = 'on'; push(why, 'router_asks'); }
	else if (f.who == 'none') push(why, 'nobody_asks');
	else if (f.who) push(why, 'isp_asks');
	else push(why, 'who_unknown');
	if (f.reports === false) push(why, 'no_reports');
	else if (f.reports) push(why, 'reports');
	return { a, why };
}

/* a result holds for the setup it was made in. -> what is different now */
function redo(was, is) {
	let out = [];
	for (let k in [ 'querier', 'router', 'decoders', 'ports', 'openwrt' ])
		if (was?.[k] != null && is?.[k] != null && sprintf('%J', was[k]) != sprintf('%J', is[k])) push(out, k);
	return out;
}

export { TRIAL_S, TRIES, REST_S, BACK_S, AGAIN, TURN_S, WATCH_S, WALL_S, stop_who, tries_judge, snoop_answer, forecast, redo };
