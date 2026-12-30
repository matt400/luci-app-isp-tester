'use strict';

/*
 * luci-app-isp-tester: the change lab, part 4 - the collector's side. It checks
 * what is asked for against the router as it is, starts lab-run.uc, marks what
 * is logged while a change is on (the user's own doing: in no count, conclusion,
 * notification nor report), and keeps the results.
 *
 * The page leaves requests in REQ and reads STATE; it never names a bridge, a
 * VLAN or a command: they come from the settings.
 *
 * lab_init(ctx): cfg, emit, watched(), home_ports(), wan_dev(), maint(), busy()
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { RUNDIR, VARDIR, SYSNET, BRIDGE, now, mono, num, absf, valid_dev, write_atomic, kill_pids } from './common.uc';
import { rd, is_switch_port, versions } from './sysinfo.uc';
import { tsq, vl, dec, chn_name, hwp } from './iptv.uc';
import { querier_out } from './querier.uc';
import { CHANGES, IDS, LIMITS, MIN_S, MAX_S, LONG, SETTLE_S, RECOVER_S, spec_clean, spec_secs, flood_pct } from './labcase.uc';
import { quote, lab_read } from './labadapt.uc';

const ETC = getenv('ISP_TESTER_ETC') || '/etc/isp-tester';
const REQ = `${VARDIR}/lab.req`, STATE = `${VARDIR}/lab.json`, PAGE = `${VARDIR}/lab.page`;
const SPEC = `${VARDIR}/lab.spec`, OUT = `${VARDIR}/lab.run`, UNDO = `${VARDIR}/lab.undo`;
const WATCH = `${VARDIR}/lab.watch`;    /* who watches what now, for a long test */
const RES = `${ETC}/lab.json`, DIR = `${RUNDIR}/lab`;
const KEEP = 8;             /* results kept */
const TRAIL = 15;           /* s after everything is back in which its traces are still logged */
const FLOOD_MAX = 60;       /* % of the slowest TV port all channels together may need */

let C = null, L = { run: null, wins: [], res: [], err: null, info: null, info_m: 0, page: 0, wrote: null };

/* a change was on at ts (null = none). area: of the entry. In a day an Internet
 * outage is an outage: a long test of the TV network explains the TV only */
function lab_at(ts, area) {
	for (let w in L.wins) if (ts >= w.from - 1 && (w.to == null || ts <= w.to) && (!w.tv || area == 'iptv')) return 'lab';
	return null;
}
/* a long test that touches nothing but the TV network */
function long_tv() { return !!L.run?.spec?.long && !length(filter(L.run.spec.changes, (c) => CHANGES[c.id].via == 'service')); }
/* wan: for what looks after the Internet - it is not kept waiting for a day */
function lab_busy(wan) { return (wan && long_tv()) ? false : L.run != null || fs.stat(UNDO) != null; }
/* a change is on, or its traces are still coming in */
function lab_on() { return (L.run?.win != null && L.run.win.to == null && !L.run.win.tv) || lab_at(now()) != null; }

/* --------------------------------------------------------- what is there */

function tv_speeds(ports) {
	let o = {};
	for (let p in ports) o[p] = num(rd(p, 'speed'), 0);
	return o;
}

function facts() {
	let Q = querier_out(), w = C.watched(), ports = C.home_ports(), grps = keys(w), watch = {}, kbps = 0, names = [];
	for (let p in (vl.ports ?? []))
		if (valid_dev(p) && p != vl.upstream && p != vl.bridge && rd(p, 'carrier') == '1' && !fs.stat(`${SYSNET}/${p}/phy80211`) && index(ports, p) < 0) push(ports, p);
	for (let g, l in w) {
		push(names, chn_name(g) ?? '?');
		for (let p in l) push(watch[p] ??= [], g);
	}
	for (let g in (tsq.r?.groups ?? [])) if (index(grps, g.grp) >= 0) kbps += g.kbps ?? 0;
	let recv = [];
	for (let p in sort(ports)) {
		let n = 0;
		for (let mac, d in dec.list) if (d?.port == p && d.present !== false) n++;
		push(recv, { port: p, decoders: n, channels: map(watch[p] ?? [], (g) => chn_name(g) ?? '?'), speed: num(rd(p, 'speed'), 0),
			/* what the chip forwards by itself is not seen on such a port */
			blind: is_switch_port(p) && !hwp.read(p) });
	}
	return { S: { br: vl.bridge, vid: int(C.cfg.iptv.vlan ?? 0), per_vlan: Q?.per_vlan !== false }, known: Q?.per_vlan != null, up: vl.upstream,
		ports: sort(ports), watch, grps, kbps, recv, names, flood: flood_pct(kbps, tv_speeds(ports)) };
}

/* what keeps every experiment from starting, null = nothing */
function not_now(f) {
	if (C.cfg.role == 'ap') return 'ap';
	if (!C.cfg.iptv.enabled) return 'iptv_off';
	if (!(f.S.vid >= 1 && f.S.vid <= 4094)) return 'no_vlan';
	if (!tsq.proc) return 'no_helper';
	if (!BRIDGE) return 'no_bridge';
	if (!valid_dev(f.S.br) || !valid_dev(f.up) || rd(f.up, 'carrier') != '1') return 'no_uplink';
	if (!length(f.grps)) return 'nobody';
	if (C.maint()) return 'maint';
	return null;
}

/* one change: its value now, or why it cannot be made here */
function change_info(f, id, port) {
	if (index([ 'snooping', 'querier', 'port_router' ], id) >= 0 && !f.known) return { why: 'unknown' };
	let v = lab_read(f.S, { id, port });
	if (v == null) return { why: 'missing' };
	if ((id == 'offload' || id == 'sqm') && !v) return { now: v, why: 'is_off' };
	/* the flood it may cause, worked out before it is there */
	if (id == 'snooping' && v && f.flood != null && f.flood > FLOOD_MAX) return { now: v, why: 'flood' };
	return { now: v };
}

/* where the change reaches further than its name says */
function hints(f, id) {
	let out = [];
	if (index([ 'snooping', 'querier' ], id) >= 0 && !f.S.per_vlan) push(out, 'bridge_wide');
	if (index([ 'port_flood', 'fast_leave' ], id) >= 0) push(out, 'port_wide');
	/* the bridge does not tell the chip that snooping is off: between two of its
	 * ports the entries it has go on until they run out */
	if (id == 'snooping' && is_switch_port(f.up)) push(out, 'chip_table');
	if (id == 'snooping' && length(filter(vl.ports ?? [], (p) => fs.stat(`${SYSNET}/${p}/phy80211`)))) push(out, 'wifi');
	if (id == 'fast_leave' && length(filter(f.recv, (r) => r.decoders > 1))) push(out, 'shared_port');
	return out;
}

function info_out(f) {
	let cs = {};
	for (let id, k in CHANGES) {
		let o = { vals: k.vals, risk: k.risk, via: k.via, max: k.max, at: k.at, hints: hints(f, id) };
		if (k.at == 'port') {
			o.ports = {};
			for (let p in f.ports) o.ports[p] = change_info(f, id, p);
			if (!length(filter(values(o.ports), (x) => !x.why))) o.why = values(o.ports)[0]?.why ?? 'missing';
		}
		else o = { ...o, ...change_info(f, id) };
		cs[id] = o;
	}
	return { changes: cs, receivers: f.recv, channels: uniq(f.names), kbps: f.kbps, flood: f.flood, per_vlan: f.S.per_vlan, no: not_now(f),
		limits: LIMITS, min: MIN_S, max: MAX_S, long: LONG, settle: SETTLE_S, recover: RECOVER_S };
}

/* --------------------------------------------------------------- results */

function res_save() {
	fs.mkdir(ETC);
	write_atomic(RES, sprintf('%J', { v: 1, list: L.res }));
}
function res_load() {
	let j;
	try { j = json(fs.readfile(RES) || 'null'); } catch (e) { j = null; }
	L.res = (type(j?.list) == 'array') ? slice(filter(j.list, (r) => type(r?.ts) == 'int'), -KEEP) : [];
}

/* the short form stays on flash, the whole one where the timeline is */
function record(r) {
	r.ver = versions();
	fs.mkdir(DIR);
	write_atomic(`${DIR}/${r.ts}.json`, sprintf('%J', r));
	push(L.res, { long: r.long, ts: r.ts, secs: r.secs, spec: r.spec, verdict: r.verdict, why: r.why, end: r.end, compare: r.compare, rule_out: r.rule_out, unseen: r.unseen, receivers: r.receivers,
		viewer: r.viewer, diff: r.diff, back: r.back, ver: r.ver });
	L.res = slice(L.res, -KEEP);
	for (let f in (fs.lsdir(DIR) ?? []))
		if (!length(filter(L.res, (x) => `${x.ts}.json` == f))) fs.unlink(`${DIR}/${f}`);
	res_save();
}

function read_out(f) {
	let j;
	try { j = json(fs.readfile(f) || 'null'); } catch (e) { j = null; }
	return type(j) == 'object' ? j : null;
}

function state_write() {
	let r = L.run?.st, o = { v: 1, ts: now(), err: L.err, info: L.info,
		run: L.run ? { ts: L.run.ts, spec: L.run.spec, phase: r?.phase ?? 'check', left: r?.left, total: r?.total ?? spec_secs(L.run.spec), live: r?.live, log: r?.log, long: r?.long, stopping: L.run.stopping ? 1 : null } : null,
		cleaning: (!L.run && fs.stat(UNDO)) ? 1 : null };
	write_atomic(STATE, sprintf('%J', o));
}

function what(spec) { return map(spec.changes, (c) => ({ id: c.id, port: c.port, value: c.value })); }

/* --------------------------------------------------------- start and end */

/* this collector's interpreter and folder */
function myself() {
	let a = split(rtrim(fs.readfile('/proc/self/cmdline') ?? '', '\0'), '\0'), me = [];
	for (let i = 1; i < length(a); i++) {
		let m = match(a[i], /^(.*)collector\.uc$/);
		if (m) return { me, dir: m[1] };
		push(me, a[i]);
	}
	return { me: [], dir: '/usr/share/isp-tester/' };
}
function bin() { return fs.readlink('/proc/self/exe') ?? '/usr/bin/ucode'; }

/* in the background: a run that hangs is waited for up to 8 s */
function clean_up() {
	let m = myself();
	system(`${quote([ bin(), ...m.me, `${m.dir}lab-run.uc` ])} restore </dev/null >/dev/null 2>&1 &`);
}

function ended(code) {
	let r = L.run;
	if (!r) return;
	L.run = null;
	let rep = read_out(`${OUT}.report`), st = read_out(OUT);
	fs.unlink(`${OUT}.report`);
	fs.unlink(OUT);
	/* (the ucode of OpenWrt 24.10 and 25.12 says 0 for a killed process, too) */
	if (rep?.ts == null || st?.tag != r.tag || st?.phase != 'done') {
		if (fs.stat(UNDO)) clean_up();
		/* it was on, or may have been: said so instead of leaving a gap */
		rep = { v: 1, ts: r.ts, secs: now() - r.ts, spec: r.spec, on: st?.on, end: { code: 'killed' }, verdict: 'ABORTED', why: [ 'killed' ], receivers: r.receivers, log: st?.log };
	}
	if (r.win && (!r.spec.long || r.win.to == null)) r.win.to = now() + TRAIL;
	record(rep);
	C.emit('info', 'iptv', 'lab', 'change_test', { op: 'end', list: what(r.spec), v: rep.verdict, why: rep.why });
	state_write();
}

/* the runner reads no bridge table: { port: [ groups ] } */
function watch_write() {
	let o = {};
	for (let g, l in C.watched()) for (let p in l) push(o[p] ??= [], g);
	write_atomic(WATCH, sprintf('%J', { ts: now(), watch: o }));
}

/* q.spec = as asked for. null = started, else why not */
function start(q) {
	if (L.run) return 'busy';
	if (fs.stat(UNDO)) { clean_up(); return 'cleaning'; }
	if (C.busy()) return 'busy';
	let x = spec_clean(q.spec);
	if (x.err) return x.err;
	let f = facts(), no = not_now(f), spec = x.spec, kind = spec.target_scope.kind;
	if (no) return no;
	for (let c in spec.changes) {
		if (c.port != null && index(f.ports, c.port) < 0) return 'bad_scope';
		/* wider than what was agreed to */
		if (index([ 'snooping', 'querier' ], c.id) >= 0 && (kind == 'bridge') == f.S.per_vlan) return f.S.per_vlan ? 'bad_scope' : 'bridge_wide';
		if (index([ 'port_flood', 'fast_leave' ], c.id) >= 0 && kind != 'ports') return 'port_wide';
		let i = change_info(f, c.id, c.port);
		if (i.why) return i.why;
		if (i.now === c.value) return 'already';
	}
	let n = 0;
	for (let r in f.recv) if (length(r.channels)) n++;
	if (q.min_ports > 0 && n < q.min_ports) return 'few_receivers';
	let tag = `${now()}`, m = myself(), wan = C.wan_dev();
	let queues = filter(uniq([ ...(valid_dev(wan) ? [ wan ] : []), f.up, ...f.ports ]), (d) => fs.stat(`${SYSNET}/${d}`) != null);
	fs.unlink(OUT);
	fs.unlink(`${OUT}.report`);
	L.late = null;
	if (spec.long) watch_write();
	if (!write_atomic(SPEC, sprintf('%J', { ...f.S, tag, pid: num(split(fs.readfile('/proc/self/stat') ?? '', ' ')[0], 0), spec, up: f.up, ports: f.ports, queues, grps: f.grps, watch: f.watch, receivers: f.recv }))) return 'write';
	L.run = { ts: now(), tag, spec, receivers: f.recv, st: null, win: null };
	L.run.proc = uloop.process(bin(), [ ...m.me, `${m.dir}lab-run.uc`, 'run', SPEC ], getenv(), (code) => ended(code));
	if (!L.run.proc) { L.run = null; return 'failed'; }
	L.err = null;
	return null;
}

function requests() {
	if (!fs.stat(REQ)) return;
	let work = `${REQ}.work`;
	if (!fs.rename(REQ, work)) return;
	let data = fs.readfile(work) ?? '';
	fs.unlink(work);
	for (let line in split(trim(data), '\n')) {
		let q;
		try { q = json(line); } catch (e) { continue; }
		/* (one left from long ago is not carried out now) */
		if (type(q) != 'object' || absf(now() - (q.ts ?? 0)) > 60) continue;
		if (q.op == 'stop') {
			if (L.run && !L.run.stopping) { L.run.stopping = mono(); kill_pids('TERM', [ L.run.proc.pid() ]); }
		}
		else if (q.op == 'start') {
			let e = start(q);
			if (e) L.err = { code: e, ts: now() };
		}
	}
	L.wrote = null;
}

/* every second or tick of the collector */
function lab_poll() {
	requests();
	let r = L.run;
	if (r) {
		let st = read_out(OUT);
		if (st?.tag == r.tag) r.st = st;
		/* (a long test has a window for every turn, and one entry) */
		if (r.st?.on != null && r.win?.from != r.st.on) {
			let first = !r.win;
			if (r.win && r.win.to == null) r.win.to = r.st.on;
			push(L.wins, r.win = { from: r.st.on, to: null, ...(long_tv() ? { tv: true } : {}) });
			L.wins = slice(L.wins, -20);
			if (first) C.emit('info', 'iptv', 'lab', 'change_test', { op: 'start', list: what(r.spec) }, r.st.on);
		}
	}
	if (r?.spec?.long) {
		if (r.st?.off != null && r.win && r.win.to == null && r.st.off >= r.win.from) r.win.to = r.st.off + TRAIL;
		if (r.watch_m == null || mono() - r.watch_m >= 5) { r.watch_m = mono(); watch_write(); }
	}
	/* the result of a long test the collector's restart has ended: it comes
	 * some seconds after its end */
	if (L.late && !r) {
		let rep = read_out(`${OUT}.report`);
		if (rep?.ts == L.late.ts) { fs.unlink(`${OUT}.report`); fs.unlink(OUT); L.late = null; record(rep); L.wrote = null; }
		else if (mono() - L.late.m > 60) L.late = null;
	}
	/* what is possible here: looked for only while the page is open */
	let m = fs.stat(PAGE)?.mtime ?? 0, look = !r && m != L.page && (L.info == null || mono() - L.info_m >= 6);
	if (look) { L.page = m; L.info_m = mono(); L.info = info_out(facts()); }
	/* (a day long: not every second) */
	if ((r && (!r.spec.long || absf(now() - (L.wrote ?? 0)) >= 5)) || look || L.wrote == null) { L.wrote = now(); state_write(); }
}

function lab_init(ctx) { C = ctx; res_load(); }

/* the collector starts: what a run cut short has left is taken back. A run
 * that is still there has seen its collector go and does it itself */
function lab_boot() {
	let st = read_out(OUT);
	if (!fs.stat(UNDO) && !st) return;
	if (st?.long && st.ts != null) L.late = { ts: st.ts, m: mono() };
	if (fs.stat(UNDO)) clean_up();
	if (st?.on != null && now() - st.on >= 0 && now() - st.on < 7200) push(L.wins, { from: st.on, to: now() + 45 });
	if (!L.late) { fs.unlink(OUT); fs.unlink(`${OUT}.report`); }
	L.err = { code: 'restart', ts: now() };
	C.emit('info', 'iptv', 'lab', 'change_test', { op: 'end', v: 'ABORTED', why: [ 'restart' ] });
}

/* the collector ends (stop, Save & Apply): the run too */
function lab_exit() { if (L.run) kill_pids('TERM', [ L.run.proc.pid() ]); }

/* the clock was stepped */
function lab_shift(by) {
	for (let w in L.wins) { w.from += by; if (w.to != null) w.to += by; }
	if (L.err) L.err.ts += by;
}

export { L, lab_init, lab_boot, lab_poll, lab_exit, lab_shift, lab_at, lab_on, lab_busy, facts, info_out, start as lab_start };
