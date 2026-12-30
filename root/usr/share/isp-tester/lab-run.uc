#!/usr/bin/ucode
'use strict';

/*
 * luci-app-isp-tester: the change lab, part 3 - one experiment, as a process of
 * its own started by the collector (lib/lab.uc):
 *   lab-run.uc run SPEC.json    baseline, change, soak, everything back
 *   lab-run.uc restore [TAG]    take back what a run that was killed left
 *   lab-run.uc guard TAG SECS   the same, when TAG's process is gone or after SECS
 *
 * What is changed is noted in UNDO first, with its value before. It is taken
 * back at the end, when a limit is passed, at SIGTERM and when the collector is
 * gone; when this process is killed or hangs, by the guard; else by the
 * collector's next start. Nothing is written to UCI or flash, so a restart of the
 * router takes everything back too.
 */

import * as fs from 'fs';
import { VARDIR, SYSNET, PROC, now, mono, num, absf, valid_dev, valid_group, write_atomic, kill_pids, is_collector } from './lib/common.uc';
import { rd, read_cpus, is_switch_port } from './lib/sysinfo.uc';
import { pq_read } from './lib/portq.uc';
import { qdisc_tick } from './lib/qdisc.uc';
import { CHANGES, real, spec_wash, SETTLE_S, RECOVER_S, SLACK_S, spec_wall, spec_clean, spec_secs, spec_most, trip, compare, verdict } from './lib/labcase.uc';
import { STRIKES, fz_new, fz_look, fz_list, fz_why, fz_worth, OFF_MIN, turns, plan_new, plan_next, verdict_long } from './lib/lablong.uc';
import { TRIAL_S, TRIES, REST_S, BACK_S, AGAIN, TURN_S, stop_who, tries_judge, snoop_answer } from './lib/labsnoop.uc';
import { quote, tool, lab_read, lab_set, lab_snapshot, snoop_on } from './lib/labadapt.uc';

const UNDO = `${VARDIR}/lab.undo`, OUT = `${VARDIR}/lab.run`, TSMON = `${VARDIR}/tsmon.json`, WATCH = `${VARDIR}/lab.watch`;
const RETURN_S = 130;       /* s the TV may take to come back: one query interval (125 s) */
const ROWS = 300;           /* points of the time axis in the report */
const ROW_S = 300;          /* s of one point in a long test */
const NOBODY_S = 10;        /* s without any channel until a long test waits for a viewer */

let S = null, P = null, R = null, stop = null, undo = null;
/* the long test: the freezes, which side was on since when */
let D = null, sides = [];
/* the question about snooping (labsnoop.uc): its stage, and the trials so far */
let Q = null;
function side_at(t) {
	for (let i = length(sides) - 1; i >= 0; i--) if (sides[i].t <= t) return sides[i].side;
	return 'a';
}

function getpid() { return int(split(fs.readfile('/proc/self/stat') ?? '0', ' ')[0]); }

/* the interpreter and this folder, for the processes started from here */
function myself() {
	let a = split(rtrim(fs.readfile('/proc/self/cmdline') ?? '', '\0'), '\0'), me = [];
	for (let x in a) {
		let m = match(x, /^(.*)lab-run\.uc$/);
		if (m) return { me, dir: m[1] };
		push(me, x);
	}
	return { me: [ '/usr/bin/ucode' ], dir: '/usr/share/isp-tester/' };
}

/* --------------------------------------------------------------- taking back */

function undo_read() {
	let j;
	try { j = json(fs.readfile(UNDO) || 'null'); } catch (e) { j = null; }
	return (type(j?.steps) == 'array') ? j : null;
}

/* the last one first. A value somebody else has set meanwhile is theirs.
 * Snooping comes back in three moves (snoop_on): noted before, or a kill between
 * them would leave the router's querier off for good */
function undo_step(j, u) {
	let v = lab_read(j.S, u);
	if (v == null) return false;                       /* could not be asked: not known, which is no "done" */
	if (u.id == 'snooping' && u.was === 1) {
		if (!u.back && v !== u.value) return true;
		if (!u.back) { u.back = 1; write_atomic(UNDO, sprintf('%J', j)); }
		snoop_on(j.S, u.querier);
		return lab_read(j.S, u) === 1 && (u.querier == null || lab_read(j.S, { id: 'querier' }) === u.querier);
	}
	if (v !== u.value) return true;
	lab_set(j.S, u, u.was);
	return lab_read(j.S, u) === u.was;
}
/* what it was made on is there no more: its setting went with it */
function undo_gone(j, u) {
	return CHANGES[u.id]?.via == 'service' ? lab_read(j.S, u) == null : !fs.stat(`${SYSNET}/${j.S.br}`) || (u.port != null && !fs.stat(`${SYSNET}/${u.port}`));
}
/* false = something is still not as it was: the note stays then, for the guard
 * and the collector to try again. One call that failed (no memory for a moment)
 * left snooping off for good */
function undo_all(j) {
	let ok = true;
	for (let i = length(j.steps) - 1; i >= 0; i--) {
		let done = false;
		for (let n = 0; n < 5 && !(done = undo_step(j, j.steps[i])); n++) sleep(300);
		if (!done && !undo_gone(j, j.steps[i])) ok = false;
	}
	if (ok) fs.unlink(UNDO);
	return ok;
}

function alive(pid) { return pid > 1 && index(fs.readfile(`/proc/${pid}/cmdline`) ?? '', 'lab-run') >= 0; }

function restore(tag) {
	let j = undo_read();
	if (!j) { fs.unlink(UNDO); return; }
	if (tag != null && j.tag != tag) return;
	if (alive(j.pid)) {
		kill_pids('TERM', [ j.pid ]);
		for (let i = 0; i < 80 && alive(j.pid) && fs.stat(UNDO); i++) sleep(100);
		if (!fs.stat(UNDO)) return;
		kill_pids('KILL', [ j.pid ]);
		sleep(100);
		j = undo_read() ?? j;
	}
	undo_all(j);
}

/* ---------------------------------------------------------------- measuring */

/* M: what the last look saw. W: the window that is filled now */
let M = { rep: {}, left_at: {}, link: [], grp: {}, exp: {}, left: {}, seen: {}, port: {}, js: null, jw: null }, W = null, rows = [];

function window_new() { return { secs: 0, blind_s: 0, watch_s: 0, cc: null, gaps: null, cap: 0, short_s: null, drops: null, errors: null, links: null, qdrops: null, softnet: null, cpu: null, sirq: null, load: null, n: {}, ports: {}, chn: {}, hours: [ 0, 0, 0, 0 ] }; }
function add(k, v) { if (W && v != null) W[k] = (W[k] ?? 0) + v; }
/* a mean: summed up here, divided by window_end() */
function mean(k, v) { if (W && v != null) { W[k] = (W[k] ?? 0) + v; W.n[k] = (W.n[k] ?? 0) + 1; } }
function window_end(w) {
	for (let k, n in w.n) w[k] = w[k] / n;
	delete w.n;
	/* (their number only: no address goes into the report) */
	w.channels = length(w.chn); delete w.chn;
	w.hours = map(w.hours, (v) => int(v + 0.5));
	for (let p, x in w.ports) { if (x.n) x.kbps = int(x.kbps / x.n); delete x.n; }
	w.secs = int(w.secs + 0.5); w.blind_s = int(w.blind_s + 0.5); w.watch_s = int(w.watch_s + 0.5);
	return w;
}
function inc(a, b) { return (a == null || b == null) ? null : max(0, b - a); }

function softnet() {
	let n = null;
	for (let l in split(fs.readfile(`${PROC}/net/softnet_stat`) ?? '', '\n')) {
		let f = split(trim(l), /[ \t]+/);
		if (length(f) > 2) n = (n ?? 0) + hex(f[1]);
	}
	return n;
}

/* channels joined since: from the collector, which reads the bridge's table.
 * Only added - an entry that ran out is what is looked for; a leave takes it
 * away. While snooping is off the table stands still and says nothing */
function exp_more() {
	if (mono() - (M.exp_m ?? 0) < 3) return;
	M.exp_m = mono();
	let j;
	try { j = json(fs.readfile(WATCH) || 'null'); } catch (e) { j = null; }
	M.why = type(j?.why) == 'array' ? j.why : M.why;
	fz_why(D, [ ...M.link, ...(M.why ?? []) ]);
	if (type(j?.watch) != 'object' || now() - (j.ts ?? 0) > 15 || (R.changed && length(filter(P.changes, (c) => c.id == 'snooping' && !c.value)))) return;
	for (let p, l in j.watch)
		if (index(S.ports, p) >= 0 && type(l) == 'array')
			for (let g in l) if (!D.left[g] && index(M.exp[p] ??= [], g) < 0) push(M.exp[p], g);
}

function note(what, more) { push(R.log, { t: int((mono() - R.m0) * 10) / 10.0, what, ...(more ?? {}) }); }

/* the clock of the wall, with its fraction */
function wallf() { let c = clock(); return c[0] + c[1] / 1e9; }

/*
 * The helper writes the time of the wall. Here everything is by the monotonic
 * clock: set back by an hour in the middle of a day, the freezes after it fell
 * to the side that was on an hour before. -> { t: its last look, at(w): any
 * time of its journal }. An entry of the second before the step has the old
 * time: it is new, so it lies within the last looks by one of the two
 */
function times(j) {
	let tsw = j.tsw ?? j.ts, ofs = j.mono != null ? tsw - j.mono : wallf() - mono(), was = M.ofs ?? ofs, t = tsw - ofs;
	M.ofs = ofs;
	if (absf(ofs - was) >= 2) M.old = { ofs: was, m: t };
	let near = (v) => v <= t + 2 && v >= t - 30;
	return { t, at: (w) => (M.old && t - M.old.m < 30 && !near(w - ofs) && near(w - M.old.ofs)) ? w - M.old.ofs : w - ofs };
}

/* the clock was set during the test: said in the result */
function clock_look(t) {
	let o = wallf() - t, by = o - (M.wall ?? o);
	M.wall = o;
	if (absf(by) < 2) return;
	push(R.clock ??= [], { s: int(t - R.m0), by: int(by + (by < 0 ? -0.5 : 0.5)) });
	if (length(R.clock) <= 20) note('clock', { by: R.clock[length(R.clock) - 1].by });
}

/* the cable to the ISP: a link that drops stops the TV whatever is tried here */
function look_link(t) {
	let ch = num(rd(S.up, 'carrier_changes'), null), down = rd(S.up, 'carrier') === '0', l = M.link, c = l[length(l) - 1];
	if (ch != null && M.ch != null && ch != M.ch && !(c && c.b == null)) push(l, c = { a: t - 1, b: null, k: 'link' });
	M.ch = ch ?? M.ch;
	if (down && !(c && c.b == null)) push(l, c = { a: t - 1, b: null, k: 'link' });
	if (!down && c && c.b == null) c.b = t;
	if (length(l) > 50) shift(l);
}
/* did it drop in the last seconds? */
function link_lost() { let c = M.link[length(M.link) - 1]; return !!c && (c.b == null || mono() - c.b <= 15); }

/* the picture as it comes from the ISP. x.tv = null: the helper says nothing now */
function look_tv(x, dt) {
	let j;
	try { j = json(fs.readfile(TSMON) || 'null'); } catch (e) { j = null; }
	if (type(j?.groups) != 'array' || (j.mono != null ? mono() - j.mono : now() - (j.ts ?? 0)) > 5) { add('blind_s', dt); return; }
	let live = {}, cc = 0, gaps = 0, kbps = 0, fresh = [], idle = {};
	x.tv = 0;
	for (let e in (j.jrn ?? [])) if (M.js != null && (j.pid != M.pid || e.s > M.js)) push(fresh, e);
	for (let g in j.groups) if (index(S.grps, g.grp) >= 0 || index([ 'video', 'audio' ], g.av) >= 0) idle[g.grp] = min(idle[g.grp] ?? 999, g.idle ?? 99);
	/* (before a leave takes the channel off its ports) */
	let T = D ? times(j) : null;
	if (D) for (let p in fz_look(D, { t: T.t, groups: idle, jrn: map(fresh, (e) => ({ ...e, w: T.at(e.w) })), exp: M.exp, short: M.short, side: side_at })) M.exp[p] = [];
	for (let e in (j.jrn ?? [])) {
		if (M.js != null && j.pid == M.pid && e.s <= M.js) continue;
		/* the operator asks, a decoder's answer goes out to him: the helper listens
		 * on his port, so it sees both whatever the bridge or the filter does */
		if (T && e.k == 'G') M.ask = T.at(e.w);
		else if (T && e.k == 'R' && e.grp) M.rep[e.grp] = T.at(e.w);
		/* a decoder leaves: nobody says any more on which ports it is needed */
		if (M.js != null && e.k == 'L') {
			(M.left[e.grp] ??= {})[e.h] = true;
			if (T) M.left_at[e.grp] = T.at(e.w);
			for (let p, l in M.exp) M.exp[p] = filter(l, (g) => g != e.grp);
			R.viewer++;
		}
		else if (e.k == 'R' || e.k == 'r') delete M.left[e.grp];
	}
	M.js = max(0, ...map(j.jrn ?? [], (e) => e.s));
	for (let g in j.groups) {
		if (index(S.grps, g.grp) < 0 && index([ 'video', 'audio' ], g.av) < 0) continue;
		if (T) (x.last ??= {})[g.grp] = T.t - (g.idle ?? 99);
		let key = `${j.pid} ${g.id} ${g.grp}`, was = M.grp[key];
		M.grp[key] = { cc: (g.cc ?? 0) + (g.tei ?? 0), gaps: g.gaps ?? 0 };
		if (was) { cc += max(0, M.grp[key].cc - was.cc); gaps += max(0, M.grp[key].gaps - was.gaps); }
		if ((g.idle ?? 99) >= 2) continue;
		x.tv++;
		live[g.grp] = g.kbps ?? 0;
		kbps += g.kbps ?? 0;
	}
	/* left by as many decoders as there were ports that had it */
	x.left = length(filter(S.grps, (g) => length(M.left[g] ?? {}) < max(1, length(filter(keys(S.watch), (p) => index(S.watch[p], g) >= 0))))) == 0;
	if (D) { x.left = !length(D.pend); exp_more(); }
	if (x.tv) {
		add('watch_s', dt);
		if (W) { for (let g in live) W.chn[g] = 1; W.hours[int(localtime().hour / 6)] += dt; }
	}
	add('cc', cc); add('gaps', gaps);
	add('cap', j.pid == M.pid ? max(0, (j.drops ?? 0) - (M.cap ?? 0)) : 0);
	M.cap = j.drops ?? 0; M.pid = j.pid;
	x.live = live; x.kbps = kbps; x.cc = cc; x.gaps = gaps;
}

function look_port(p, x, dt) {
	let sw = is_switch_port(p), q = pq_read(p, D ? 3 : 1.5), c = q?.c ?? {}, was = M.port[p];
	/* (a switch port without the chip's counters does not show what the chip
	 * forwards by itself) */
	let cur = { m: q?.m ?? mono(), tx: c.tx_bytes ?? (sw ? null : num(rd(p, 'statistics/tx_bytes'), null)),
		drops: (c.dropb_tx != null || c.dropb_rx != null) ? (c.dropb_tx ?? 0) + (c.dropb_rx ?? 0) : null,
		err: (c.crc_rx != null || c.err_rx != null) ? (c.crc_rx ?? 0) + (c.err_rx ?? 0) : null,
		mc: c.mc_tx, bc: c.bc_tx, ch: num(rd(p, 'carrier_changes'), null) };
	if (was && cur.m - was.m < 0.9) {          /* the same reading as before: what it said still holds */
		x.drops[p] = was.ds; x.load[p] = was.load; x.out += was.kbps ?? 0;
		if (was.short != null) { x.short ??= []; if (was.short) push(x.short, p); }
		return;
	}
	M.port[p] = cur;
	if (!was) return;
	let s = cur.m - was.m, w = W ? (W.ports[p] ??= { kbps: 0, n: 0, short_s: null, had: false, drops: null, errors: null, load_max: null, mc: null, bc: null }) : {};
	let put = (k, v) => { if (v != null) w[k] = (w[k] ?? 0) + v; };
	let dr = inc(was.drops, cur.drops), er = inc(was.err, cur.err);
	add('drops', dr); add('errors', er); add('links', inc(was.ch, cur.ch));
	put('drops', dr); put('errors', er); put('mc', inc(was.mc, cur.mc)); put('bc', inc(was.bc, cur.bc));
	x.drops[p] = cur.ds = dr != null ? dr / s : null;
	/* (a port that should get a channel, whether it can be judged or not) */
	if (length(filter(M.exp[p] ?? [], (g) => x.live?.[g] != null))) w.had = true;
	let tx = inc(was.tx, cur.tx);
	if (tx == null) return;
	let kbps = tx * 8 / s / 1000, speed = num(rd(p, 'speed'), 0), need = 0;
	x.out += cur.kbps = kbps;
	w.kbps += kbps; w.n = (w.n ?? 0) + 1;
	if (speed > 0) { x.load[p] = cur.load = kbps / (speed * 10.0); w.load_max = max(w.load_max ?? 0, int(x.load[p])); }
	/* what its channels need, as they come in now */
	for (let g in (M.exp[p] ?? [])) need += x.live?.[g] ?? 0;
	if (x.live == null) return;
	cur.short = need > 0 && kbps < need * 0.6;
	x.short ??= [];
	if (cur.short) push(x.short, p);
	/* (nothing to get: nothing was looked at) */
	if (!(need > 0)) return;
	put('short_s', cur.short ? s : 0);
	add('short_s', cur.short ? s : 0);
}

/* b into a, the worst of both kept (no freeze is averaged away) */
function row_merge(r, x) {
	if (x[1] != null) r[1] = min(r[1] ?? x[1], x[1]);
	if (x[2] != null) r[2] = min(r[2] ?? x[2], x[2]);
	for (let k in [ 3, 4 ]) if (x[k] != null) r[k] = (r[k] ?? 0) + x[k];
	for (let k in [ 5, 6, 7 ]) if (x[k] != null) r[k] = max(r[k] ?? x[k], x[k]);
}
function row_add(r) {
	let l = length(rows);
	if (D && l && r[0] - rows[l - 1][0] < ROW_S) row_merge(rows[l - 1], r);
	else push(rows, r);
}

/* one look at everything */
function look() {
	let t = mono(), dt = M.m != null ? min(t - M.m, 5) : 0;
	let x = { tv: null, short: null, ports: S.ports, load: {}, drops: {}, cpu: null, out: 0 };
	M.m = t;
	clock_look(t);
	look_link(t);
	add('secs', dt);
	look_tv(x, dt);
	for (let p in S.ports) look_port(p, x, dt);
	let sn = softnet();
	add('softnet', inc(M.soft, sn));
	M.soft = sn;
	if (M.cpu_m == null || t - M.cpu_m >= 3) {
		let c = read_cpus(), top = null, si = null;
		for (let k, v in (M.cpus ? c ?? {} : {})) {
			let p = M.cpus[k], d = p ? v.total - p.total : 0;
			if (d <= 0) continue;
			let busy = 100 - (v.idle - p.idle) * 100.0 / d;
			if (top == null || busy > top) { top = busy; si = (v.sirq - p.sirq) * 100.0 / d; }
		}
		mean('cpu', top); mean('sirq', si);
		M.cpus = c; M.cpu_m = t; M.top = top;
		for (let q in qdisc_tick(S.queues)) add('qdrops', q.dropped);
	}
	x.cpu = M.top;
	let ld = null;
	for (let p, v in x.load) if (v != null) ld = max(ld ?? 0, v);
	mean('load', ld);
	M.short = x.short;
	row_add([ int((t - R.m0) * 10) / 10.0, x.tv, x.kbps != null ? int(x.kbps) : null, x.cc, x.gaps, int(x.out), length(x.short ?? []), x.cpu != null ? int(x.cpu) : null ]);
	return x;
}

/* ------------------------------------------------------------------- a run */

/* both sides of a long test so far */
function sums() {
	let w = (x) => int((x?.watch_s ?? 0) + 0.5);
	return { a: { watch: w(R.A), n: D.n.a, f: D.f.a }, b: { watch: w(R.B), n: D.n.b, f: D.f.b }, swap: D.f.swap, other: D.f.other, turns: R.turns };
}
function put() {
	M.put_m = mono();
	write_atomic(OUT, sprintf('%J', { v: 1, tag: R.tag, pid: R.pid, phase: R.phase, ts: R.ts, on: R.on, off: R.off, end: R.end, log: R.log, upd: now(),
		left: Q?.stage == 1 ? (Q.until != null ? max(0, int(Q.until - mono() + 0.5)) : null) : R.until != null ? max(0, int(R.until - mono() + 0.5)) : null, live: R.live, total: spec_secs(P),
		/* the collector's windows are made of these: monotonic, so a step of the
		 * clock does not make two of one */
		id: int(S.tag), on_m: real(P.changes) ? R.on_m : null, off_m: R.off_m, turn: R.wn, tv: R.tv, what: map(P.changes, (c) => ({ id: c.id, port: c.port, value: c.value })),
		ask: Q ? { stage: Q.stage, tries: Q.tries, rests: Q.rests, again: Q.again } : null,
		long: D ? { ...sums(), worth: fz_worth(D.n.a, R.A?.watch_s ?? 0, D.n.b, R.B?.watch_s ?? 0) } : null }));
}
function phase(name, secs) { R.phase = name; R.until = D ? R.over : secs != null ? mono() + secs : null; if (!D) note(name); put(); }

/* the freezes apart: did the channel stop coming in, or only at a port at home? */
function kinds() {
	let o = { a: { input: 0, port: 0, cc: int(R.A?.cc ?? 0) }, b: { input: 0, port: 0, cc: int(R.B?.cc ?? 0), full: Q.harm } };
	for (let x in D.all) if (o[x.in]) o[x.in][x.port ? 'port' : 'input']++;
	return o;
}

/* the answer to the question about snooping takes the place of the verdict: what
 * is on trial there is the setting, and "worse without it" is an answer */
const ANSWERS = { on: 'PASS', off: 'PASS', same: 'PASS', unknown: 'LITTLE' };
function asked(res, end) {
	let w = (x) => int((x?.watch_s ?? 0) + 0.5), f = null, code = end?.code;
	for (let c in res.why) if (match(c, /^fz_/)) f = substr(c, 3);
	/* (stopped too early to compare: what there is, all the same) */
	f ??= D.n.a + D.n.b ? 'same' : 'none';
	let long = Q.stage == 2 ? { n: D.n, ta: w(R.A), tb: w(R.B), f, worth: res.worth, harm: Q.harm >= 2, stop: code, who: Q.who } : null;
	res.ask = { stage: Q.stage, tries: Q.tries, rests: Q.rests, again: Q.again, answer: snoop_answer({ judge: tries_judge(Q.tries, Q.rests), long }), kinds: Q.stage == 2 ? kinds() : null };
	res.v = ANSWERS[res.ask.answer.a];
	res.why = filter([ code, ...res.why ], (c) => index([ 'stopped', 'collector', 'overridden', 'apply', 'killed', 'no_undo', 'not_same', 'cap', 'uplink_lost' ], c) >= 0);
	res.why = uniq(res.why);
	if (index([ 'overridden', 'apply', 'killed', 'no_undo' ], code) >= 0 && res.ask.answer.a == 'unknown') res.v = 'ABORTED';
}
/* what there is by now, as the end would say it */
function long_so_far() {
	/* (window_end works on the window itself) */
	let own = (w) => window_end(json(sprintf('%J', w))), A = own(R.A), B = own(R.B);
	let res = verdict_long({ end: null, A, B, n: D.n, same: true, changes: P.changes, chip: is_switch_port(S.up) }, compare(A, B));
	if (Q) asked(res);
	return { v: 1, ts: R.ts, upto: now(), secs: int(mono() - R.m0), spec: P, ask: res.ask, verdict: res.v, why: res.why, compare: res.cmp, rule_out: res.rule_out, unseen: res.unseen,
		about: S.about, receivers: S.receivers, viewer: R.viewer, clock: R.clock, long: { ...sums(), secs: int(mono() - R.m0), by: P.long.by, seed: R.seed, worth: res.worth, mixed: res.mixed, channels: [ A.channels, B.channels ] } };
}
/*
 * The result so far, for a router that is restarted in the middle: every
 * S.part.every s and after every episode. On flash S.part.max times at most:
 * an episode is written only while enough are left for the hours to come
 */
function part_look() {
	if (!S.part || !R.turns) return;
	let t = mono(), n = D.n.a + D.n.b, K = R.part ??= { m: R.m0, n: 0, done: 0 };
	let left = S.part.max != null ? S.part.max - K.done : null, news = n != K.n && t - K.m >= 60;
	let hours = int(max(0, R.m0 + S.part.wall - t) / S.part.every);
	if (left != null && left <= 0) return;
	if (t - K.m < S.part.every && !(news && (left == null || left > hours + 1))) return;
	K.m = t; K.n = n; K.done++;
	write_atomic(S.part.file, sprintf('%J', long_so_far()));
}

/* secs long, a look a second. each(x, dt): something = over, with that reason */
function during(secs, each) {
	let end = mono() + secs, last = mono();
	while (mono() < end) {
		if (stop) return { code: stop };
		if (!is_collector(fs.readfile(`/proc/${S.pid}/cmdline`))) return { code: 'collector' };
		let t = mono(), x = look(), r = each ? each(x, t - last) : null;
		last = t;
		R.live = { tv: x.tv, kbps: x.kbps, short: x.short, cpu: M.top != null ? int(M.top) : null, viewer: R.viewer };
		/* (a day long: not every second) */
		if (!D || mono() - M.put_m >= 5) put();
		if (D) part_look();
		if (r) return r;
		let rest = min(1 - (mono() - t), end - mono());
		if (rest > 0) sleep(int(rest * 1000));
	}
	return null;
}

function apply() {
	for (let c in P.changes) {
		let was = lab_read(S, c);
		if (was == null || was === c.value) return { code: 'apply', at: c.id, why: was == null ? 'unknown' : 'already' };
		/* noted first: from here on it is taken back whatever happens */
		push(undo.steps, { ...c, was, ...(c.id == 'snooping' ? { querier: lab_read(S, { id: 'querier' }) } : {}) });
		if (!write_atomic(UNDO, sprintf('%J', undo))) { pop(undo.steps); return { code: 'apply', at: c.id, why: 'note' }; }
		if (!lab_set(S, c, c.value)) return { code: 'apply', at: c.id, why: 'refused' };
		R.changed = true;
		if (!D || !R.turns) note('changed', { id: c.id, port: c.port, from: was, to: c.value });
	}
	return null;
}

/* a hotplug script or a hand has set it to something else: this window is not
 * what it says it is */
let held_m = 0;
function held() {
	if (mono() - held_m < 3) return null;
	held_m = mono();
	for (let c in P.changes) if (lab_read(S, c) !== c.value) return { code: 'overridden', at: c.id };
	return null;
}

/* takes everything back when this process is killed or hangs */
function guard(tag, secs) {
	system(`${quote([ ...tool(S, 'lab-run.uc'), 'guard', tag, secs ])} </dev/null >/dev/null 2>&1 &`);
}

/* one time with the change: noted, made, settled, measured, taken back. swap, on:
 * called when it is made and when it counts. Returns why it was over early */
function turned(name, settle, secs, swap, on, each) {
	undo = { ...undo, tag: `${S.tag}${R.wn ?? 0}`, steps: [] };
	if (!write_atomic(UNDO, sprintf('%J', undo))) return { code: 'apply', why: 'note' };
	guard(undo.tag, settle + secs + SLACK_S);
	R.on = now(); R.on_m = mono(); R.off = R.off_m = null;
	R.wn = (R.wn ?? 0) + 1;
	phase(name);
	swap();
	let e = apply();
	if (!e) {
		R.turns++;
		held_m = mono();
		if (settle) e = during(settle, each);
		if (!e) {
			on();
			e = during(secs, each);
			W = null;
		}
	}
	let back = undo_all(undo);
	R.changed = false;
	R.off = now(); R.off_m = mono();
	return back ? e : { code: 'no_undo' };
}

/*
 * Stage 1 of the question about snooping (labsnoop.uc): off for a quarter of an
 * hour, and what stops stops. A trial in which a viewer changes the channel, the
 * line fails or a script puts the setting back is begun anew: it says nothing
 */
function trials() {
	let judge, rest = 0, side = (name) => push(sides, { t: mono(), side: name });
	R.A = window_new(); R.B = window_new(); R.turns = 0; R.bands = [];
	look();
	while ((judge = tries_judge(Q.tries, Q.rests)).next == 'try') {
		/* with snooping on: is all well by itself? What stops here has another cause */
		let calm = Q.tries && length(Q.tries) ? REST_S : P.baseline_sec, tv = 0, n0;
		phase(rest ? 'rest' : 'baseline');
		if (rest) { side('swap'); let e = during(BACK_S, null); if (e) return e; }
		side('a');
		W = R.A;
		n0 = D.f.a;
		let good = 0, e = during(spec_wall(P), (x, dt) => {
			/* (counted only while somebody watches) */
			good = x.tv == null ? good : x.tv > 0 ? good + dt : 0;
			tv = x.tv ? 0 : tv + dt;
			if (tv >= NOBODY_S && R.phase != 'wait') phase('wait');
			else if (!tv && R.phase == 'wait') phase(rest ? 'rest' : 'baseline');
			Q.until = mono() + calm - good;
			return good >= calm ? { code: 'ok' } : null;
		});
		W = null;
		if (e?.code != 'ok') return e ?? { code: 'full' };
		if (length(Q.tries)) Q.rests += D.f.a - n0;
		if (tries_judge(Q.tries, Q.rests).next != 'try') continue;
		if (Q.again >= AGAIN) return { code: 'overridden' };
		let x0 = look(), had = keys(x0.live ?? {}), left = R.viewer, st = {}, hit = null, last = {};
		if (!length(had)) continue;
		Q.until = mono() + TRIAL_S;
		e = turned('try', 0, TRIAL_S, () => side('swap'), () => { side('b'); W = R.B; }, (x, dt) => {
			/* everything is seen from the last packet on, some seconds later */
			let t = mono();
			if (x.last) for (let g in had) {
				let gone = last[g] = x.last[g] ?? last[g] ?? t, off = M.left_at[g];
				if (off != null && off < R.on_m) off = null;
				/* left while it was there, or within the moment such a message takes: the
				 * viewer's doing. Left when it had stood still: he gave up */
				if (off != null && off <= gone + 2) return { code: 'zapped' };
				if (t - gone < (off != null ? 2 : P.rollback_policy.tv_stop_s)) continue;
				hit = { k: 'input', s: int(gone - R.on_m + 0.5), who: stop_who('input', M.rep[g] != null ? gone - M.rep[g] : null, M.ask != null ? gone - M.ask : null) };
				return { code: 'tv_stop' };
			}
			if (R.viewer > left) return { code: 'zapped' };
			if (x.live) for (let g in x.live) if (index(had, g) < 0) return { code: 'zapped' };
			/* (a port that is as full with snooping on is not its doing) */
			for (let p, b in R.A.ports) {
				if (b.load_max >= P.rollback_policy.port_load_pct) x.load[p] = null;
				if (R.A.secs > 0 && b.drops / R.A.secs >= P.rollback_policy.drops_s / 2) x.drops[p] = null;
			}
			return trip(P.rollback_policy, st, x, dt) ?? held();
		});
		rest = 1;
		Q.until = null;
		if (length(R.bands) < 400) push(R.bands, [ int((R.on_m ?? 0) - R.m0), int(R.off_m - R.m0) ]);
		let c = e?.code;
		if (stop || c == 'collector' || c == 'no_undo' || (c == 'apply' && !R.turns)) return e;
		if (c == 'tv_stop' && !hit) hit = { k: 'input', s: int(mono() - R.on_m) };
		else if (c == 'port_short') hit = { k: 'port', s: int(max(0, R.off_m - R.on_m - P.rollback_policy.port_short_s) + 0.5), who: 'router', port: e.port };
		else if (c == 'port_load' || c == 'drops') hit = { k: 'full', s: int(R.off_m - R.on_m), port: e.port };
		if (hit && link_lost()) { hit = null; c = 'uplink_lost'; }
		/* a decoder that lost its power says nothing, and looks like this too: only
		 * what comes back once snooping is on again had been missed */
		if (hit?.k == 'input') {
			side('swap');
			phase('recover');
			let good = 0, b = during(RETURN_S, (x, dt) => { good = length(filter(had, (g) => x.live?.[g] != null)) == length(had) ? good + dt : 0; return good >= 3 ? { code: 'ok' } : null; });
			if (b && b.code != 'ok') return b;
			if (b) hit.back = int(mono() - R.off_m - good + 0.5);
			else { hit = null; c = 'viewer_left'; }
		}
		if (hit) { push(Q.tries, hit); note('stopped_after', { secs: hit.s, port: hit.port }); }
		else if (!e) { push(Q.tries, { s: null }); note('went_on', { secs: TRIAL_S }); }
		else { Q.again++; note('again', { at: c }); }
		put();
	}
	if (judge.next == 'over') return { code: 'answered' };
	/* nothing stopped: stage 2, with counters of its own */
	Q.stage = 2;
	note('stage2');
	let n = fz_new();
	n.flow = D.flow; n.left = D.left; n.why = D.why;
	D = n;
	return null;
}

/*
 * The long test: the change is on and off by turns, so both are measured at
 * the same times of the day. The viewers do as they like: another channel is
 * looked at as well, and with none it waits, everything as it was. A turn that
 * passes a limit is over at once; when that happens STRIKES times in a row,
 * and not without the change, the test is.
 */
function long_run() {
	let turn = Q ? { on: TURN_S, off: TURN_S } : turns(P.long.secs, spec_most(P)), wash = spec_wash(P), wall = spec_wall(P), pol = P.rollback_policy;
	/* s after the change was made that belong to neither side */
	let settle = Q ? wash : SETTLE_S;
	let back_m = null, hit = null, strikes = 0, over = 0, base = {}, waited = false, tv = 0, G, step = null;
	R.A = window_new(); R.B = window_new();
	R.turns = 0; R.bands = Q ? R.bands : [];
	/* (what the last trial has left behind) */
	if (Q) { waited = true; back_m = R.off_m; }
	R.seed = P.long.seed ?? (now() * 7919 + R.pid) & 0x7fffffff;
	G = plan_new(R.seed, turn);
	R.over = P.long.by == 'clock' ? R.m0 + wall : null;
	let side = (name) => { push(sides, { t: mono(), side: name }); if (length(sides) > 200) shift(sides); };
	let full = () => mono() - R.m0 >= wall || (P.long.by == 'watch' && R.A.watch_s + R.B.watch_s >= P.long.secs) ||
		/* (enough to notice half as many: that rests on how often it freezes as it is, not on
		 * which side is ahead - to stop as soon as one is would make chance an effect) */
		(Q && D.n.a + D.n.b > 0 && fz_worth(D.n.a, R.A.watch_s, D.n.b, R.B.watch_s).can == 'half');
	/* nobody watches: no channel, and no stop that is not explained yet */
	let none = (x, dt) => {
		if (x.tv != null) tv = x.tv ? 0 : tv + dt;
		return tv >= NOBODY_S ? { code: 'nobody' } : full() ? { code: 'full' } : null;
	};
	look();
	while (!full()) {
		if (tv >= NOBODY_S) {
			phase('wait');
			let good = 0, e = during(max(1, R.m0 + wall - mono()), (x, dt) => { good = x.tv > 0 ? good + dt : 0; return good >= 3 ? { code: 'tv' } : null; });
			if (e && e.code != 'tv') return e;
			tv = 0; waited = true;
			continue;
		}
		step ??= plan_next(G);
		/* (a turn cut short, a viewer that came back: still not sooner than that) */
		let early = step.side == 'b' ? (back_m ?? R.m0) + OFF_MIN - mono() : 0;
		if (step.side == 'a' || early > 0) {
			phase('off');
			let rest = back_m != null ? back_m + wash - mono() : 0;
			if (rest > 0 || waited) {
				side('swap');
				let e = during(max(SETTLE_S, rest), none);
				if (e && index([ 'nobody', 'full' ], e.code) < 0) return e;
			}
			waited = false;
			side('a');
			W = R.A;
			let st = {}, e = during(step.side == 'a' ? step.secs : max(1, early), (x, dt) => {
				let t = trip(pol, st, x, dt);
				if (t) base[t.code] = true;
				return none(x, dt);
			});
			W = null;
			if (e && index([ 'nobody', 'full' ], e.code) < 0) return e;
			if (step.side == 'a') step = null;
			continue;
		}
		let secs = step.secs, mine = step;
		step = null;
		/* was the turn before cut short, and did anybody miss the picture? */
		if (hit) strikes = (hit.hard || D.f.b > hit.b) ? strikes + 1 : 0;
		if (hit && strikes >= STRIKES && (hit.hard || D.n.b > 3 * D.n.a)) return hit.e;
		hit = null;
		let st = {}, n0 = D.f.b, e = turned('on', settle, secs, () => side('swap'), () => { side('b'); W = R.B; },
			(x, dt) => trip(pol, st, x, dt) ?? held() ?? none(x, dt)), m0 = R.on_m;
		if (e?.why == 'note') return e;
		back_m = R.off_m;
		if (length(R.bands) < 400) push(R.bands, [ int(m0 - R.m0), int(back_m - R.m0) ]);
		put();
		if (e?.code == 'no_undo') return e;
		if (!e || e.code == 'nobody' || e.code == 'full' || e.code == 'viewer_left') { strikes = over = 0; continue; }
		if (stop || e.code == 'collector') return e;
		/* a script or a hand: once in a day is no reason to throw the day away */
		if (e.code == 'overridden' || (e.code == 'apply' && R.turns)) { if (++over >= STRIKES) return e; if (Q) step = mine; continue; }
		if (e.code == 'apply') return e;
		if (length(R.log) < 100) note('limit', e);
		let hard = index([ 'tv_stop', 'port_short' ], e.code) < 0;
		if (Q && index([ 'port_load', 'drops' ], e.code) >= 0 && !base[e.code]) { Q.harm++; if (Q.harm >= 2) return e; }
		if (!hard || !base[e.code]) hit = { e, hard, b: n0 };
	}
	return null;
}

/* at most ROWS points, the worst of each piece kept (no freeze is averaged away) */
function thin(l) {
	let n = int((length(l) + ROWS - 1) / ROWS), out = [];
	if (n <= 1) return l;
	for (let i = 0; i < length(l); i += n) {
		let a = slice(l, i, i + n), r = [ ...a[0] ];
		for (let x in slice(a, 1)) {
			row_merge(r, x);
		}
		push(out, r);
	}
	return out;
}

/* the end of a long test: everything is back already */
function finish_long(before, end) {
	if (end?.code == 'answered' || end?.code == 'full') end = null;
	phase('rollback');
	/* (what the collector has found out since) */
	M.exp_m = null;
	exp_more();
	/* only what was changed here: in a day somebody may have changed the rest */
	let after = lab_snapshot(S, S.ports), diff = [];
	for (let c in P.changes) if (R.turns && lab_read(S, c) === c.value) push(diff, c.port ? `${c.id} ${c.port}` : c.id);
	let secs = int(mono() - R.m0), A = window_end(R.A), B = window_end(R.B);
	let res = verdict_long({ end, A, B, n: D.n, same: !length(diff), changes: P.changes, chip: is_switch_port(S.up) }, compare(A, B));
	if (Q) asked(res, end);
	let long = { ...sums(), secs, by: P.long.by, seed: R.seed, worth: res.worth, mixed: res.mixed, channels: [ A.channels, B.channels ] };
	R.phase = 'done'; R.until = null; R.live = null;
	write_atomic(`${OUT}.report`, sprintf('%J', { v: 1, ts: R.ts, secs, spec: P, ask: res.ask, on: R.on, off: R.off, end,
		verdict: res.v, why: res.why, compare: res.cmp, rule_out: res.rule_out, unseen: res.unseen, about: S.about, receivers: S.receivers, viewer: R.viewer,
		long, clock: R.clock, freezes: fz_list(D, R.m0, R.ts), bands: R.bands, baseline: A, candidate: B, before, after, diff, back: null, log: R.log,
		axis: [ 's', 'channels', 'kbps', 'cc', 'gaps', 'ports_kbps', 'ports_short', 'cpu' ], rows: thin(rows) }));
	put();
}

function run(file) {
	let j, me = myself();
	try { j = json(fs.readfile(file) || 'null'); } catch (e) { j = null; }
	fs.unlink(file);
	/* checked again: this process is the one that acts */
	P = spec_clean(j?.spec).spec;
	let bad = (l, ok) => type(l) != 'array' || length(filter(l, (v) => !ok(v)));
	if (!P || !valid_dev(j.br) || !(j.vid >= 1 && j.vid <= 4094) || !(j.pid > 1) || !match(`${j.tag}`, /^[0-9]+$/) ||
	    bad(j.ports, valid_dev) || bad(j.queues, valid_dev) || bad(j.grps, valid_group) || type(j.watch) != 'object' ||
	    length(filter(P.changes, (c) => c.port != null && index(j.ports, c.port) < 0))) exit(2);
	if (j.part != null && (!match(j.part.file, /\/lab\.part\.json$/) || !(j.part.every > 0))) exit(2);
	if (fs.stat(UNDO)) exit(4);
	S = { ...j, ...me, secs: SETTLE_S + (P.long ? (P.ask ? TURN_S : turns(P.long.secs, spec_most(P)).on) : P.soak_sec) + SLACK_S };
	for (let p, l in S.watch) M.exp[p] = [ ...l ];
	R = { tag: S.tag, pid: getpid(), ts: now(), m0: mono(), log: [], viewer: 0, end: null, on: null, off: null };
	signal('SIGTERM', () => { stop ??= 'stopped'; });
	signal('SIGINT', () => { stop ??= 'stopped'; });

	/* a long test that touches nothing but the TV network explains the TV only */
	R.tv = (!!P.long || !real(P.changes)) && !length(filter(P.changes, (c) => CHANGES[c.id].via == 'service'));
	if (P.long) D = fz_new();
	let before = lab_snapshot(S, S.ports), A = null, B = null, st = {}, pol = P.rollback_policy;
	undo = { tag: S.tag, pid: R.pid, S: { br: S.br, vid: S.vid, per_vlan: S.per_vlan, me: S.me, dir: S.dir, pid: S.pid, secs: S.secs }, steps: [] };
	if (P.ask) Q = { stage: 1, tries: [], rests: 0, again: 0, harm: 0 };
	if (P.long) { finish_long(before, (Q ? trials() : null) ?? long_run()); return; }
	if (!write_atomic(UNDO, sprintf('%J', undo))) exit(3);
	guard(S.tag, int(spec_secs(P) + SLACK_S));

	/* nothing is changed on top of a TV that does not work already */
	phase('baseline', P.baseline_sec);
	look();
	W = window_new();
	R.end = during(P.baseline_sec, (x, dt) => trip(pol, st, { tv: x.tv, left: x.left }, dt));
	A = window_end(W);
	W = null;
	if (R.end?.code == 'tv_stop') R.end = { code: 'no_tv' };
	/* a port that was short before the change says nothing about the change */
	let lame = filter(S.ports, (p) => (A.ports[p]?.short_s ?? 0) > A.secs * 0.2);
	for (let p in lame) { M.exp[p] = []; note('short_before', { port: p }); }
	/* nor does a processor or a port that was as busy before */
	let cpu_was = A.cpu >= pol.cpu_pct - 5, was = {};
	if (cpu_was) note('busy_before', { at: 'cpu' });
	for (let p, x in A.ports) {
		was[p] = { load: x.load_max >= pol.port_load_pct, drops: A.secs > 0 && x.drops / A.secs >= pol.drops_s / 2 };
		if (was[p].load || was[p].drops) note('busy_before', { port: p });
	}

	if (!R.end) {
		R.on = now(); R.on_m = mono(); R.wn = 1;
		phase('settle', SETTLE_S);
		R.end = apply();
		st = {};
		held_m = mono();
		let watch = (x, dt) => {
			if (cpu_was) x.cpu = null;
			for (let p in S.ports) { if (was[p]?.load) x.load[p] = null; if (was[p]?.drops) x.drops[p] = null; }
			return trip(pol, st, x, dt) ?? held();
		};
		R.end ??= during(SETTLE_S, watch);
		if (!R.end) {
			phase('soak', P.soak_sec);
			W = window_new();
			R.end = during(P.soak_sec, watch);
			B = window_end(W);
			W = null;
		}
		if (R.end) note('limit', R.end);
		if (index([ 'tv_stop', 'port_short' ], R.end?.code) >= 0 && link_lost()) R.end = { code: 'uplink_lost' };
	}

	phase('rollback');
	let undone = undo_all(undo);
	let after = lab_snapshot(S, S.ports), diff = filter(keys(before), (k) => sprintf('%J', after[k]) != sprintf('%J', before[k]));
	if (R.on != null) { R.off = now(); R.off_m = mono(); }
	for (let k in diff) note('not_same', { at: k });

	/* is the TV there again, on every port? */
	let back = null;
	if (R.on != null && index([ 'collector', 'viewer_left' ], R.end?.code) < 0) {
		stop = null;
		phase('recover', RECOVER_S);
		let m = mono(), good = 0, secs = null, known = false;
		let e = during(RETURN_S, (x, dt) => {
			known ||= x.tv != null;
			good = (x.tv > 0 && !length(x.short ?? [])) ? good + dt : 0;
			if (good >= 3) secs ??= int(mono() - m - good);
			return secs != null && mono() - m >= RECOVER_S ? { code: 'ok' } : (secs == null && x.left && x.tv == 0) ? { code: 'viewer_left' } : null;
		});
		/* (stopped, switched off or not seen: not known, which is no "no") */
		if (secs != null) { back = true; note('tv_back', { secs }); }
		else if (!e && known) { back = false; note('no_return'); }
	}
	let res = verdict({ end: R.end, A, B, same: undone && !length(diff), back, changes: P.changes, chip: is_switch_port(S.up) });
	R.phase = 'done'; R.until = null; R.live = null;
	write_atomic(`${OUT}.report`, sprintf('%J', { v: 1, ts: R.ts, secs: int(mono() - R.m0), spec: P, on: R.on, off: R.off, end: R.end,
		verdict: res.v, why: res.why, compare: res.cmp, rule_out: res.rule_out, unseen: res.unseen, about: S.about, receivers: S.receivers, viewer: R.viewer,
		clock: R.clock, baseline: A, candidate: B, before, after, diff, back, log: R.log,
		axis: [ 's', 'channels', 'kbps', 'cc', 'gaps', 'ports_kbps', 'ports_short', 'cpu' ], rows: thin(rows) }));
	put();
}

switch (ARGV[0]) {
case 'run': run(ARGV[1]); break;
case 'restore': restore(ARGV[1]); break;
case 'guard':
	if (match(ARGV[1] ?? '', /^[0-9]+$/) && +ARGV[2] > 0) {
		for (let end = mono() + +ARGV[2]; mono() < end;) {
			let u = undo_read();
			if (u?.tag != ARGV[1]) exit(0);
			if (!alive(u.pid)) break;          /* killed: at once */
			sleep(500);
		}
		restore(ARGV[1]);
	}
	break;
default:
	warn('usage: lab-run.uc run SPEC.json | restore [TAG] | guard TAG SECS\n');
	exit(2);
}
