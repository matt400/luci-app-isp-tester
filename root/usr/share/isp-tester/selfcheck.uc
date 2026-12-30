#!/usr/bin/ucode
'use strict';

/*
 * luci-app-isp-tester: does the tester itself do what it should on this router?
 * (round 34). Started by rpcd when the user asks, never by the collector: it has
 * to give an answer also when that one hangs or did not start.
 *
 *   selfcheck.uc run          all checks; the result grows in VARDIR/selfcheck.json
 *   selfcheck.uc job NAME OUT one of them (a process of its own)
 *
 * Every job is a process with a time limit: one that hangs or fails leaves
 * "unknown" for its own checks, the others go on. It only reads. What it writes
 * are its own files in RAM and, for the check of the data folder, a file without a
 * name (scrun.uc). No event, no setting, no second collector.
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { VARDIR, mono, round, write_atomic } from './lib/common.uc';
import { load_config } from './lib/config.uc';
import { versions, pkg_version } from './lib/sysinfo.uc';
import { mask_new, mask_line } from './lib/mask.uc';
import { read_json, res } from './lib/scbase.uc';
import { sc_service, sc_watchdog, sc_tsmon, sc_collectd, sc_files, sc_folder, sc_clock, sc_log } from './lib/scrun.uc';
import { sc_watch, sc_ping, sc_wan, sc_vlan, sc_tv, sc_set } from './lib/scmeas.uc';
import { sc_loss, sc_cause } from './lib/scjudge.uc';

const OUT = `${VARDIR}/selfcheck.json`, REQ = `${VARDIR}/selfcheck.req`;
const ALL_S = 58;           /* s for all of it */

/* g: which of the three questions; ids: the checks it answers; col: needs the
 * collector (nothing to look at while the user has it switched off); s: its limit;
 * lane: the lanes run side by side, the jobs of one lane after each other */
const JOBS = [
	{ id: 'service', g: 'run', ids: [ 'service' ], s: 12, lane: 1, fn: sc_service },
	{ id: 'watchdog', g: 'run', ids: [ 'watchdog' ], col: true, s: 5, lane: 1, fn: sc_watchdog },
	{ id: 'tsmon', g: 'run', ids: [ 'tsmon', 'versions' ], s: 18, lane: 1, fn: sc_tsmon },
	{ id: 'collectd', g: 'run', ids: [ 'collectd' ], s: 12, lane: 1, fn: sc_collectd },
	{ id: 'files', g: 'run', ids: [ 'files' ], s: 15, lane: 2, fn: sc_files },
	{ id: 'folder', g: 'run', ids: [ 'folder' ], s: 8, lane: 2, fn: sc_folder },
	{ id: 'clock', g: 'run', ids: [ 'clock' ], s: 5, lane: 2, fn: sc_clock },
	{ id: 'log', g: 'run', ids: [ 'log' ], s: 10, lane: 2, fn: sc_log },
	/* (fresh: is the state written again and again? it waits for the same thing) */
	{ id: 'watch', g: 'measure', ids: [ 'fresh', 'ports', 'rate' ], col: true, s: 50, lane: 3, fn: sc_watch },
	{ id: 'ping', g: 'measure', ids: [ 'ping' ], col: true, s: 56, lane: 4, fn: sc_ping },
	{ id: 'wan', g: 'measure', ids: [ 'wan' ], col: true, s: 24, lane: 1, fn: sc_wan },
	{ id: 'vlan', g: 'measure', ids: [ 'vlan' ], col: true, s: 24, lane: 1, fn: sc_vlan },
	{ id: 'tv', g: 'measure', ids: [ 'tvch', 'tvflow' ], col: true, s: 35, lane: 2, fn: sc_tv },
	{ id: 'set', g: 'measure', ids: [ 'querier', 'tvport' ], col: true, s: 5, lane: 1, fn: sc_set },
	{ id: 'loss', g: 'judge', ids: [ 'loss' ], s: 40, lane: 2, fn: sc_loss },
	{ id: 'cause', g: 'judge', ids: [ 'cause' ], s: 8, lane: 1, fn: sc_cause }
];

/* this program as it was started: the interpreter's own options too */
function myself() {
	let me = [];
	for (let a in slice(split(rtrim(fs.readfile('/proc/self/cmdline') ?? '', '\0'), '\0'), 1)) {
		push(me, a);
		if (match(a, /(^|\/)selfcheck\.uc$/)) break;
	}
	return me;
}

/* a test that interrupts something and would be measured instead: its name */
function busy() {
	if (fs.stat(`${VARDIR}/lab.undo`) || read_json(`${VARDIR}/lab.json`)?.run) return 'change';
	if (fs.stat(`${VARDIR}/tvfault.undo`)) return 'fault';
	if (read_json(`${VARDIR}/tvtest.json`)?.run) return 'tv';
	return fs.stat(`${VARDIR}/outage.undo`) ? 'outage' : null;
}

if (ARGV[0] == 'job') {
	let j = filter(JOBS, (x) => x.id == ARGV[1])[0];
	if (!j || !ARGV[2]) exit(2);
	let req = read_json(REQ) ?? {};
	let out = j.fn({ cfg: load_config(), deps: req.deps, off: req.enabled === false, secs: j.s, dir: fs.dirname(slice(myself(), -1)[0]) });
	/* a test started meanwhile: what was compared then says nothing */
	let b = j.col ? busy() : null;
	if (b) out = map(out, (r) => r.st == 'problem' ? res(r.id, 'unknown', 'busy', { what: b }) : r);
	exit(write_atomic(ARGV[2], sprintf('%J', out)) ? 0 : 1);
}
if (ARGV[0] != 'run') {
	warn('usage: selfcheck.uc run | job NAME OUT\n');
	exit(2);
}

/* ---------------------------------------------------------------- all of them */

const PID = int(split(fs.readfile('/proc/self/stat') ?? '0', ' ')[0]), T0 = time(), M0 = mono();
const OFF = read_json(REQ)?.enabled === false;
let R = { v: 1, ts: T0, pid: PID, state: 'running', off: OFF, ver: { ...versions(), t: pkg_version('isp-tester-tsmon') }, list: [] };
for (let j in JOBS) for (let id in j.ids) push(R.list, { id, g: id == 'fresh' ? 'run' : j.g, st: null });

/* what one that was killed has left */
for (let f in (fs.lsdir(VARDIR) ?? []))
	if (match(f, /^selfcheck\.[0-9]+\./) && !fs.stat(`/proc/${split(f, '.')[1]}`)) fs.unlink(`${VARDIR}/${f}`);

/* the same numbers without addresses and VLANs, for the text to pass on */
function masked(list) {
	let m = mask_new(), of;
	of = (v) => {
		if (type(v) == 'string') return mask_line(m, v);
		if (type(v) == 'array') return map(v, of);
		if (type(v) != 'object') return v;
		let o = {};
		for (let k, x in v) o[k] = of(x);
		return o;
	};
	return map(list, (r) => ({ ...r, ...(r.d ? { d: of(r.d) } : {}) }));
}
function save() { write_atomic(OUT, sprintf('%J', { ...R, safe: masked(R.list) })); }

function put(j, got) {
	for (let r in R.list) {
		if (r.st != null || index(j.ids, r.id) < 0) continue;
		let g = filter(type(got) == 'array' ? got : [], (x) => x?.id == r.id && index([ 'ok', 'problem', 'unknown', 'na' ], x.st) >= 0)[0];
		r.st = g?.st ?? 'unknown';
		r.c = g?.c ?? (type(got) == 'string' ? got : 'failed');
		if (g?.d) r.d = g.d;
	}
	save();
}

/* a process and everything it has started (a command that hangs is not the
 * job itself) */
function kill_tree(pid) {
	let kids = {}, all = [ pid ];
	for (let d in (fs.lsdir('/proc') ?? [])) {
		let st = match(d, /^[0-9]+$/) ? fs.readfile(`/proc/${d}/stat`) : null;
		if (st) push(kids[split(trim(substr(st, rindex(st, ')') + 2)), ' ')[1]] ??= [], d);
	}
	for (let i = 0; i < length(all); i++) push(all, ...(kids[`${all[i]}`] ?? []));
	system(`kill -9 ${join(' ', all)} 2>/dev/null`);
}

const ME = myself(), BIN = fs.readlink('/proc/self/exe') ?? '/usr/bin/ucode';
let lanes = {}, open = 0;
function finish() {
	/* (its children's time is in it) */
	let f = split(trim(substr(fs.readfile('/proc/self/stat') ?? '', rindex(fs.readfile('/proc/self/stat') ?? '', ')') + 2)), ' ');
	R.cpu = round((int(f[11]) + int(f[12]) + int(f[13]) + int(f[14])) / 100.0, 1);
	R.took = round(mono() - M0, 1);
	R.state = 'done';
	fs.unlink(REQ);
	save();
	uloop.end();
}
function next(lane) {
	let j = shift(lanes[lane]);
	if (!j) { if (!--open) finish(); return; }
	if (OFF && j.col) { put(j, map(j.ids, (id) => res(id, 'na', 'off'))); return next(lane); }
	let left = ALL_S - (mono() - M0), out = `${VARDIR}/selfcheck.${PID}.${j.id}`;
	if (left < 2) { put(j, 'time'); return next(lane); }
	let over = false, p, t;
	let end = (got) => {
		if (over) return;
		over = true;
		t?.cancel();
		fs.unlink(out);
		put(j, got);
		next(lane);
	};
	try { p = uloop.process(BIN, [ ...ME, 'job', j.id, out ], getenv(), (code) => end(code == 0 ? read_json(out) : 'failed')); } catch (e) {}
	if (!p) return end('failed');
	t = uloop.timer(int(min(j.s, left) * 1000), () => { kill_tree(p.pid()); end('time'); });
}

save();
uloop.init();
for (let j in JOBS) push(lanes[j.lane] ??= [], j);
open = length(lanes);
if (!open) finish();
else {
	for (let l in keys(lanes)) next(l);
	if (open) uloop.run();
}
