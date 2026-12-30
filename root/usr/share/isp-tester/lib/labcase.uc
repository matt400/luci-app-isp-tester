'use strict';

/*
 * luci-app-isp-tester: the change lab, part 1 - what may be tried, its limits,
 * what is a rollback, and the verdict. Nothing here touches the router:
 * lab-run.uc does (through labadapt.uc), lab.uc (in the collector) starts it.
 *
 * An experiment is a spec:
 *   { v: 1, baseline_sec, soak_sec, target_scope: { kind: vlan | bridge | ports, ports: [] },
 *     changes: [ { id, port, value } ], rollback_policy: { ...LIMITS } }
 * and for the long test also long: { by: clock | watch, secs }: the change is on
 * and off by turns (lablong.uc) until secs are over, or were watched.
 * The router is always put back at its end. A PASS changes no setting: whoever
 * wants to keep the change makes it in the settings.
 */

import { valid_dev } from './common.uc';
import { TRIAL_S, WATCH_S, WALL_S, TURN_S } from './labsnoop.uc';

const MIN_S = 30, MAX_S = 900;      /* s: a window is never shorter / longer */
const SETTLE_S = 10;                /* s after the change that are not compared */
const WASH_S = 270;                 /* the same after it was taken back, where it acts by entries running out (260 s) */
const RECOVER_S = 20;               /* s the TV is watched after everything is back */
const SLACK_S = 25;                 /* s after the planned end until the guard steps in */
const MAX_CHANGES = 2;
const LONG = [ 10800, 21600, 43200, 86400 ];    /* s a long test may take */
const LONG_WALL = 7 * 86400;        /* s until one that counts the time watched ends anyway */

/*
 * at:    the change is made on a port
 * via:   the adapter (labadapt.uc)
 * risk:  low, mid (the TV may stop), high (may load every port of the VLAN)
 * max:   s the change may last at most in a test that is not about it: whoever
 *        keeps the channels alive forgets a decoder after 260 s without a report,
 *        and while snooping is off this router asks for none. A decoder may have
 *        answered 125 s (the default query interval) before the start: 260 - 125
 *        = 135. (The bridge's own table is gone at once: switched off, it deletes
 *        all it has learned, __br_multicast_disable_port_ctx. How it comes back:
 *        labadapt.uc, snoop_on.) The test about it: labsnoop.uc
 * least: s it has to last with these values, or nothing can be seen yet: it
 *        acts only when what the bridge knows runs out (260 s, see max; the
 *        soak, after SETTLE_S). Not fast_leave: the kernel looks at it when a
 *        decoder leaves, and an entry it did not take away is a load at once
 *        (br_multicast_leave_group)
 */
const CHANGES = {
	snooping:    { via: 'bridge', risk: 'high', vals: [ 0, 1 ], max: 120 },
	querier:     { via: 'bridge', risk: 'mid', vals: [ 0, 1 ], least: { vals: [ 0, 1 ], s: 300 } },
	port_router: { via: 'bridge', risk: 'mid', vals: [ 0, 1, 2 ], at: 'port', least: { vals: [ 0, 1 ], s: 300 } },
	port_flood:  { via: 'sysfs', risk: 'mid', vals: [ 0, 1 ], at: 'port' },
	fast_leave:  { via: 'sysfs', risk: 'mid', vals: [ 0, 1 ], at: 'port' },
	/* the settings stay as they are: only what runs is stopped */
	offload:     { via: 'service', risk: 'low', vals: [ 0 ], max: 540 },   /* (outage-run.uc: 600 s at most) */
	sqm:         { via: 'service', risk: 'low', vals: [ 0 ] },
	/* the same test with nothing changed: a difference is the method's or the line's */
	none:        { via: 'none', risk: 'low', vals: [ 0 ] }
};
/* is anything changed at all? */
function real(changes) { return length(filter(changes ?? [], (c) => c.id != 'none')) > 0; }
const IDS = keys(CHANGES);

/* the rollback at once: [ default, least, most ]. No limit can be switched off */
const LIMITS = {
	tv_stop_s:     [ 5, 2, 15 ],        /* no channel arrives any more */
	port_short_s:  [ 5, 3, 20 ],        /* a TV port gets less than its channels need */
	cpu_pct:       [ 95, 50, 99 ],      /* the busiest core, 10 s long */
	port_load_pct: [ 85, 30, 95 ],      /* of a port's speed, 5 s long: the flood */
	drops_s:       [ 50, 1, 1000 ]      /* packets a port throws away a second, 3 s long */
};
const CPU_S = 10, LOAD_S = 5, DROPS_S = 3;

function clean_int(v, lo, hi) { return type(v) == 'int' && v >= lo && v <= hi; }

function change_clean(c) {
	let k = (type(c?.id) == 'string') ? CHANGES[c.id] : null;
	if (!k || type(c.value) != 'int' || index(k.vals, c.value) < 0) return null;
	let o = { id: c.id, value: c.value };
	if (k.at == 'port') {
		if (!valid_dev(c.port) || length(c.port) > 15) return null;
		o.port = c.port;
	}
	return o;
}

/* s a turn with these changes may last at most, null = no limit */
function spec_most(s) {
	let most = null;
	if (s.ask) return null;
	for (let c in s.changes) if (CHANGES[c.id].max && !c.value) most = min(most ?? CHANGES[c.id].max, CHANGES[c.id].max);
	return most;
}
/* s a change has to last before it can show */
function least(c) { let l = CHANGES[c.id].least; return (l && index(l.vals, c.value) >= 0) ? l.s : 0; }

/* s after everything is back in which the change may still show. What comes
 * then belongs to neither side: a querier switched off for an hour stopped the
 * TV 4 minutes into the time without the change */
function spec_wash(s) { return s.ask || length(filter(s.changes, (c) => least(c) > 0)) ? WASH_S : SETTLE_S; }

/* the question "should IGMP snooping be on?" (labsnoop.uc): nothing in it is chosen */
const ASK = { v: 1, ask: 'snooping', baseline_sec: 60, soak_sec: TRIAL_S, target_scope: { kind: 'vlan', ports: [] }, changes: [ { id: 'snooping', value: 0 } ],
	long: { by: 'watch', secs: WATCH_S } };

/* s until a long test ends whatever was watched, and its turns { on, off } */
function spec_wall(s) { return s.long.by == 'clock' ? s.long.secs : s.ask ? WALL_S : LONG_WALL; }

/* a spec as asked for -> { spec }, or { err }. Checked by the collector and by
 * the runner again: rpcd is not trusted with it */
function spec_clean(s) {
	let no = (e) => ({ err: e });
	if (type(s) != 'object' || s.v != 1) return no('bad_spec');
	if (s.ask != null) {
		if (s.ask != 'snooping') return no('bad_spec');
		let pol = {};
		for (let k, lim in LIMITS) pol[k] = lim[0];
		return { spec: { ...json(sprintf('%J', ASK)), rollback_policy: pol } };
	}
	if (!clean_int(s.baseline_sec, MIN_S, MAX_S) || !clean_int(s.soak_sec, MIN_S, MAX_S)) return no('bad_time');
	let t = s.target_scope, ports = t?.ports ?? [];
	if (type(t) != 'object' || index([ 'vlan', 'bridge', 'ports' ], t.kind) < 0 || type(ports) != 'array' || length(ports) > 16) return no('bad_scope');
	for (let p in ports) if (!valid_dev(p) || length(p) > 15) return no('bad_scope');
	if (t.kind == 'ports' && !length(ports)) return no('bad_scope');
	let l = (type(s.changes) == 'array') ? s.changes : [], out = [], seen = {};
	if (!length(l) || length(l) > MAX_CHANGES) return no('bad_change');
	for (let x in l) {
		let c = change_clean(x);
		if (!c || seen[`${c.id} ${c.port ?? ''}`]) return no('bad_change');
		seen[`${c.id} ${c.port ?? ''}`] = true;
		let most = CHANGES[c.id].max;
		if (most && !c.value && s.soak_sec > most) return no('too_long');
		if (!s.long && s.soak_sec < least(c)) return no('too_short');
		if (t.kind == 'ports' && c.port && index(ports, c.port) < 0) return no('bad_scope');
		push(out, c);
	}
	if (length(out) > 1 && length(filter(out, (c) => c.id == 'none'))) return no('bad_change');
	let long = s.long;
	if (long != null && (type(long) != 'object' || index([ 'clock', 'watch' ], long.by) < 0 || index(LONG, long.secs) < 0)) return no('bad_time');
	/* (two at once, one of which may not last as long as the other one needs) */
	if (long && length(filter(out, (c) => least(c) > (spec_most({ changes: out }) ?? MAX_S)))) return no('too_short');
	let pol = {};
	for (let k, lim in LIMITS) {
		let v = s.rollback_policy?.[k];
		if (v != null && !clean_int(v, lim[1], lim[2])) return no('bad_policy');
		pol[k] = v ?? lim[0];
	}
	return { spec: { v: 1, baseline_sec: s.baseline_sec, soak_sec: s.soak_sec, target_scope: { kind: t.kind, ports: uniq(ports) }, changes: out, rollback_policy: pol,
		...(long ? { long: { by: long.by, secs: long.secs } } : {}) } };
}

/* s of the whole run */
function spec_secs(s) { return s.long ? s.long.secs : s.baseline_sec + SETTLE_S + s.soak_sec + RECOVER_S; }


/* the most a port would have to carry with every channel on it, in % of the
 * slowest one: known before anything is changed */
function flood_pct(kbps, speeds) {
	let low = null;
	for (let p, v in speeds) if (v > 0 && (low == null || v < low)) low = v;
	return (low && kbps > 0) ? int(kbps / (low * 10.0)) : null;
}

/* ------------------------------------------------------- the limits, live */

/*
 * One look at the router, once a second while a change is on.
 * st: how long each limit has been passed, kept by the caller
 * x = { tv: channels that arrive, left: every one of them was left by a decoder,
 *   short: [ ports ], cpu, load: { port: % }, drops: { port: a second } }
 * (null = not known this second: it neither counts nor clears)
 * -> null, or { code, port, v }
 */
function trip(pol, st, x, dt) {
	let hit = null;
	let watch = (key, on, secs, r) => {
		if (on == null) return;
		st[key] = on ? (st[key] ?? 0) + dt : 0;
		if (on && st[key] >= secs) hit ??= r;
	};
	watch('tv', x.tv == null ? null : x.tv == 0, pol.tv_stop_s, { code: x.left ? 'viewer_left' : 'tv_stop' });
	let here = {};
	for (let p in (x.short ?? [])) here[p] = true;
	for (let p in (x.ports ?? [])) watch(`short ${p}`, x.short == null ? null : !!here[p], pol.port_short_s, { code: 'port_short', port: p });
	for (let p, v in (x.load ?? {})) watch(`load ${p}`, v == null ? null : v >= pol.port_load_pct, LOAD_S, { code: 'port_load', port: p, v });
	for (let p, v in (x.drops ?? {})) watch(`drops ${p}`, v == null ? null : v >= pol.drops_s, DROPS_S, { code: 'drops', port: p, v });
	watch('cpu', x.cpu == null ? null : x.cpu >= pol.cpu_pct, CPU_S, { code: 'cpu', v: x.cpu });
	return hit;
}

/* --------------------------------------------------------------- verdict */

/*
 * What is compared, each as a rate. where: "uplink" is measured before the
 * bridge - a change at home reaches it only by way of IGMP, so more errors
 * there are as likely the ISP's and never a REGRESS by themselves.
 * floor: the least difference that counts (per minute, or in its unit);
 * bad: from this one on a REGRESS
 */
const METRICS = [
	{ id: 'cc',      where: 'uplink', per: 'min', floor: 2 },
	{ id: 'gaps',    where: 'uplink', per: 'min', floor: 1 },
	{ id: 'short_s', where: 'port',   per: 'min', floor: 1, bad: 3 },
	{ id: 'drops',   where: 'port',   per: 'min', floor: 5, bad: 300 },
	{ id: 'errors',  where: 'port',   per: 'min', floor: 1 },
	{ id: 'links',   where: 'port',   per: 'min', floor: 0.1 },
	{ id: 'qdrops',  where: 'router', per: 'min', floor: 50 },
	{ id: 'softnet', where: 'router', per: 'min', floor: 5 },
	{ id: 'cpu',     where: 'router', floor: 15 },
	{ id: 'sirq',    where: 'router', floor: 15 },
	{ id: 'load',    where: 'port',   floor: 20 }
];

function rate(m, w) {
	let v = w?.[m.id];
	if (v == null) return null;
	return m.per ? (w.secs > 0 ? v * 60.0 / w.secs : null) : v * 1.0;
}
function r1(v) { return v == null ? null : int(v * 10 + (v < 0 ? -0.5 : 0.5)) / 10.0; }

/* the two windows side by side: [ { id, where, a, b, res: same | better |
 * worse | bad | nodata } ] */
function compare(A, B) {
	return map(METRICS, (m) => {
		let a = rate(m, A), b = rate(m, B), o = { id: m.id, where: m.where, per: m.per, a: r1(a), b: r1(b) };
		if (a == null || b == null) return { ...o, res: 'nodata' };
		let d = b - a;
		o.res = (d >= m.floor && b >= a * 1.5) ? (m.bad && d >= m.bad) ? 'bad' : 'worse'
			: (-d >= m.floor && a >= b * 1.5) ? 'better' : 'same';
		return o;
	});
}

/* a change of the TV network acts on the ports at home: only their counters show
 * it. (The Internet's own services act on the processor and the queues) */
function at_home(changes) { return !length(changes) || length(filter(changes, (c) => CHANGES[c.id].via != 'service')) > 0; }

/* "no difference" that says nothing: with snooping off the TV stops when the
 * memberships have run out, and that is later than the change may last here;
 * and a switch chip that is not told about it goes on by its old table */
function blind_to(changes, chip) { return length(filter(changes ?? [], (c) => c.id == 'snooping' && (!c.value || chip))) > 0; }

/* ports that had a channel in a window and none of whose data says how it
 * went, in one window or both */
function unseen(A, B) {
	let had = (w, p) => w?.ports?.[p]?.had || w?.ports?.[p]?.short_s != null;
	let ps = uniq([ ...keys(A?.ports ?? {}), ...keys(B?.ports ?? {}) ]);
	return sort(filter(ps, (p) => (had(A, p) || had(B, p)) && (A?.ports?.[p]?.short_s == null || B?.ports?.[p]?.short_s == null)));
}
/* did any port say whether its channels reached it, before and with the change?
 * No data is never "no difference" */
function ports_seen(A, B) {
	if (!length(A?.ports) && !length(B?.ports)) return A?.short_s != null && B?.short_s != null;
	return length(filter(keys(A?.ports ?? {}), (p) => A.ports[p].short_s != null && B?.ports?.[p]?.short_s != null)) > 0;
}

/* reasons that say nothing about the change: it was never judged */
const NO_RESULT = [ 'stopped', 'collector', 'viewer_left', 'no_tv', 'no_data', 'apply', 'overridden', 'killed', 'zapped', 'uplink_lost' ];

/*
 * R = { end: why it ended early (trip()'s, or one of NO_RESULT), A, B: the
 *   windows, same: put back as before, back: the TV came back after it,
 *   changes: of the spec, chip: the port to the ISP is one of a switch chip }
 * -> { v: PASS | DEGRADED | REGRESS | ABORTED | LITTLE (too little to say), why: [ codes ], cmp, rule_out,
 *   unseen: ports that had a channel and were not judged }
 * rule_out: freezes an hour that a window without any does not exclude (95 %:
 * 3 / the time). Without it "PASS" of two minutes reads like a cure for a
 * freeze that comes every three hours
 */
function verdict(R) {
	let cmp = compare(R.A, R.B), why = [], v = 'PASS';
	/* nothing was changed: "worse" cannot be its doing */
	let sham = length(R.changes) && !real(R.changes);
	let out = () => ({ v: sham && v == 'REGRESS' ? 'DEGRADED' : v, why: sham && index([ 'DEGRADED', 'REGRESS' ], v) >= 0 ? [ 'aa_diff', ...why ] : why, cmp, unseen: unseen(R.A, R.B), rule_out: (R.B?.watch_s > 0) ? r1(3 * 3600.0 / R.B.watch_s) : null });
	/* the router is not as before: said first, whatever else there is */
	if (R.same === false) push(why, 'not_same');
	if (R.back === false) push(why, 'no_return');
	if (index(NO_RESULT, R.end?.code) >= 0) { v = 'ABORTED'; push(why, R.end.code); return out(); }
	if (R.end) { v = 'REGRESS'; push(why, R.end.code); return out(); }
	/* a window of which little was seen proves nothing */
	for (let w in [ R.A, R.B ])
		if (!w || !(w.secs > 0) || w.blind_s > w.secs * 0.2) { v = 'ABORTED'; push(why, 'no_data'); return out(); }
	for (let w in [ R.A, R.B ])
		if (w.watch_s < w.secs * 0.8) { v = 'ABORTED'; push(why, 'no_tv'); return out(); }
	/* the helper itself lost packets: its gaps are its own */
	if (R.A.cap > 0 || R.B.cap > 0)
		for (let m in cmp) if (m.where == 'uplink') m.res = 'nodata';
	for (let m in cmp) {
		if (m.res == 'bad') { v = 'REGRESS'; push(why, m.id); }
		else if (m.res == 'worse') { if (v == 'PASS') v = 'DEGRADED'; push(why, m.id); }
	}
	/* a fault that was seen counts whatever else was not; "nothing happened" needs
	 * somebody who looked */
	if (v == 'PASS' && at_home(R.changes) && !ports_seen(R.A, R.B)) { v = 'ABORTED'; push(why, 'no_ports'); return out(); }
	if (v == 'PASS' && length(why)) v = 'DEGRADED';
	if (v == 'PASS') push(why, length(filter(cmp, (m) => m.res == 'better')) ? 'better' : 'same');
	if (v == 'PASS' && index(why, 'same') >= 0 && blind_to(R.changes, R.chip)) { v = 'LITTLE'; why = [ 'snoop_short' ]; }

	if (R.A.cap > 0 || R.B.cap > 0) push(why, 'cap');
	return out();
}

export { ASK, spec_wall, real, spec_wash, least, blind_to, at_home, unseen, ports_seen, MIN_S, MAX_S, LONG, LONG_WALL, spec_most, SETTLE_S, RECOVER_S, SLACK_S, CHANGES, IDS, LIMITS, METRICS, NO_RESULT, change_clean, spec_clean, spec_secs, flood_pct, trip, compare, verdict };
