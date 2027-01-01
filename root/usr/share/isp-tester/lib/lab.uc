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
import { RUNDIR, VARDIR, SYSNET, BRIDGE, PROC, now, mono, num, absf, valid_dev, write_atomic, kill_pids } from './common.uc';
import { rd, is_switch_port, versions } from './sysinfo.uc';
import { tsq, vl, dec, chn_name, hwp } from './iptv.uc';
import { querier_out } from './querier.uc';
import { clk } from './clock.uc';
import { CHANGES, IDS, LIMITS, MIN_S, MAX_S, LONG, SETTLE_S, RECOVER_S, real, spec_wall, spec_wash, spec_clean, spec_secs, flood_pct } from './labcase.uc';
import { quote, lab_read } from './labadapt.uc';
import { TRIAL_S, TRIES, REST_S, forecast, redo } from './labsnoop.uc';

const ETC = getenv('ISP_TESTER_ETC') || '/etc/isp-tester';
const REQ = `${VARDIR}/lab.req`, STATE = `${VARDIR}/lab.json`, PAGE = `${VARDIR}/lab.page`;
const SPEC = `${VARDIR}/lab.spec`, OUT = `${VARDIR}/lab.run`, UNDO = `${VARDIR}/lab.undo`;
const WATCH = `${VARDIR}/lab.watch`;    /* who watches what now, for a long test */
const RES = `${ETC}/lab.json`, DIR = `${RUNDIR}/lab`;
const WINS = `${RUNDIR}/lab.wins.json`; /* when a change was on: for this module, the timeline and the report */
/* the result of a long test so far (lab-run.uc writes it): where the timeline is
 * when that is a disk, else on flash, and then not often */
const PARTS = [ `${RUNDIR}/lab.part.json`, `${ETC}/lab.part.json` ];
const PART_S = 1800, PART_MAX = 24;
const KEEP = 8;             /* results kept */
const TESTS = 20;           /* tests whose windows are kept */
const TRAIL = 15;           /* s after everything is back in which its traces are still logged */
const CLEAN_S = 30;         /* s until what a run cut short has left is taken back */
const FLOOD_MAX = 60;       /* % of the slowest TV port all channels together may need */

/* tests: [ { ts, end, tv (it explains the TV only), what, wins: [ [ from, to ] ] } ],
 * to = null: on now */
let C = null, L = { run: null, tests: [], res: [], err: null, info: null, info_m: 0, page: 0, wrote: null };

/* a change was on at ts (null = none). area: of the entry. In a day an Internet
 * outage is an outage: a long test of the TV network explains the TV only */
function lab_at(ts, area) {
	for (let t in L.tests) {
		if (t.tv && area != 'iptv') continue;
		for (let i = length(t.wins) - 1; i >= 0; i--) {
			let w = t.wins[i];
			if (ts >= w[0] - 1 && (w[1] == null || ts <= w[1] + (t.trail ?? TRAIL))) return 'lab';
		}
	}
	return null;
}
function wins_write() { write_atomic(WINS, sprintf('%J', { v: 1, list: L.tests })); }
/* the runner's times are monotonic: the clock may have been set since */
function wall(m) { return int(now() - (mono() - m) + 0.5); }
/* the window of a run that is on now, null = none */
function win_open(t) { let w = t?.wins?.[length(t.wins) - 1]; return (w && w[1] == null) ? w : null; }
/* a long test that touches nothing but the TV network, or nothing at all */
function long_tv() { return !!L.run?.spec && (!!L.run.spec.long || !real(L.run.spec.changes)) && !length(filter(L.run.spec.changes, (c) => CHANGES[c.id].via == 'service')); }
/* wan: for what looks after the Internet - it is not kept waiting for a day */
function lab_busy(wan) { return (wan && long_tv()) ? false : L.run != null || fs.stat(UNDO) != null; }
/* a change is on, or its traces are still coming in */
function lab_on() { return lab_at(now()) != null; }

/* what the test that runs changes: [ { id, port, value } ]. Also right after it,
 * until what it has left is taken back; what is still different then is a fault */
function lab_changes() {
	if (L.run) return L.run.spec.changes;
	let t = L.tests[length(L.tests) - 1];
	return (t?.end != null && absf(now() - t.end) <= CLEAN_S) ? t.what ?? [] : [];
}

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

/* what the router was like: a result is one of these versions and settings */
function about(f) {
	let Q = querier_out(), n = 0;
	for (let r in f.recv) n += r.decoders;
	/* (what an answer about snooping rests on: labsnoop.uc, redo) */
	let ports = {}, router = { up: lab_read(f.S, { id: 'port_router', port: f.up }) };
	for (let r in f.recv) { ports[r.port] = r.speed; router[r.port] = lab_read(f.S, { id: 'port_router', port: r.port }); }
	return { ports, router, ver: versions(), offload: lab_read(f.S, { id: 'offload' }), snooping: lab_read(f.S, { id: 'snooping' }), querier: Q?.mode ?? null, who: Q?.who ?? null, decoders: n };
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

/* (as redo compares it) */
function ask_setup(a) { return a ? { querier: a.querier, router: a.router, decoders: a.decoders, ports: a.ports, openwrt: a.ver?.o } : null; }

/* the question "should IGMP snooping be on?": what is to be expected, why it cannot
 * be tried, and whether the last answer still holds */
function ask_info(f) {
	let i = change_info(f, 'snooping'), Q = querier_out(), jrn = tsq.r?.jrn ?? [], rep = null, ask = null, no = not_now(f);
	for (let e in jrn) { if (e.k == 'R') rep = e.w; else if (e.k == 'G') ask = e.w; }
	let shared = [];
	if (length(filter(vl.ports ?? [], (p) => fs.stat(`${SYSNET}/${p}/phy80211`)))) push(shared, 'wifi');
	if (length(filter(f.recv, (r) => !r.decoders && !length(r.channels)))) push(shared, 'others');
	/* set for the whole bridge, it would be off for the home network as well */
	if (!no && f.known && !f.S.per_vlan) no = 'bridge_wide';
	if (!no) no = i.why ?? (i.now === 0 ? 'snoop_off' : null);
	/* its own queries must not get out to the operator */
	if (!no && lab_read(f.S, { id: 'querier' }) === 1 && !Q?.nft?.out_ok) no = 'no_filter';
	let last = null;
	for (let r in L.res) if (r.ask) last = r;
	let now_about = last ? about(f) : null;
	return { no, trial: TRIAL_S, tries: TRIES, rest: REST_S,
		cast: forecast({ flood: f.flood, flood_max: FLOOD_MAX, who: Q?.who == 'off' ? null : Q?.who, reports: rep != null ? true : (ask != null && now() - ask > 20) ? false : null, shared }),
		last: last?.ts, redo: last ? redo(ask_setup(last.about), ask_setup(now_about)) : null };
}
function info_out(f) {
	let cs = {};
	for (let id, k in CHANGES) {
		let o = { vals: k.vals, risk: k.risk, via: k.via, max: k.max, least: k.least, at: k.at, hints: hints(f, id) };
		if (k.at == 'port') {
			o.ports = {};
			for (let p in f.ports) o.ports[p] = change_info(f, id, p);
			if (!length(filter(values(o.ports), (x) => !x.why))) o.why = values(o.ports)[0]?.why ?? 'missing';
		}
		else o = { ...o, ...change_info(f, id) };
		cs[id] = o;
	}
	return { ask: ask_info(f), changes: cs, receivers: f.recv, channels: uniq(f.names), kbps: f.kbps, flood: f.flood, per_vlan: f.S.per_vlan, no: not_now(f),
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
	r.ver ??= r.about?.ver ?? versions();
	fs.mkdir(DIR);
	write_atomic(`${DIR}/${r.ts}.json`, sprintf('%J', r));
	for (let f in PARTS) fs.unlink(f);
	push(L.res, { ask: r.ask, long: r.long, upto: r.upto, ts: r.ts, secs: r.secs, spec: r.spec, verdict: r.verdict, why: r.why, end: r.end, compare: r.compare, rule_out: r.rule_out, unseen: r.unseen, clock: r.clock, about: r.about, receivers: r.receivers,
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

function part_for(spec) {
	if (!spec.long) return null;
	let wall = spec_wall(spec);
	if (fs.lstat(RUNDIR)?.type == 'link') return { file: PARTS[0], every: PART_S, wall };
	fs.mkdir(ETC);
	return { file: PARTS[1], every: max(PART_S, int(wall / (PART_MAX - 4))), max: PART_MAX, wall };
}
/* the run is gone and left only this */
function part_take(code) {
	let p = null;
	for (let f in PARTS) {
		let j = read_out(f);
		if (type(j?.ts) == 'int' && type(j.spec?.changes) == 'array' && type(j.why) == 'array' && type(j.long) == 'object' && type(j.compare) == 'array' && (!p || j.ts > p.ts)) p = j;
		fs.unlink(f);
	}
	if (!p || length(filter(L.res, (r) => r.ts == p.ts))) return;
	record({ ...p, end: { code }, why: [ code, ...p.why ] });
	L.wrote = null;
	return true;
}

function state_write() {
	let r = L.run?.st, o = { v: 1, ts: now(), err: L.err, info: L.info,
		run: L.run ? { ts: L.run.ts, spec: L.run.spec, phase: r?.phase ?? 'check', left: r?.left, total: r?.total ?? spec_secs(L.run.spec), live: r?.live, log: r?.log, ask: r?.ask, long: r?.long, stopping: L.run.stopping ? 1 : null } : null,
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
	/* (a short one: until the TV was back, too) */
	if (r.test) {
		if (!r.spec.long || win_open(r.test)) r.test.wins[length(r.test.wins) - 1][1] = now();
		r.test.end = now();
		wins_write();
	}
	record(rep);
	C.emit('info', 'iptv', 'lab', 'change_test', { op: 'end', list: what(r.spec), v: rep.verdict, why: rep.why, ...(r.spec?.long ? { long: 1 } : {}) });
	state_write();
	/* the settings of Statistics were changed meanwhile: read now (init script) */
	if (fs.stat(`${VARDIR}/stats.wait`)) {
		fs.unlink(`${VARDIR}/stats.wait`);
		system('/etc/init.d/isp_tester restart </dev/null >/dev/null 2>&1 &');
	}
}

/* the runner reads no bridge table: { port: [ groups ] }, and no log: why */
function watch_write() {
	let o = {};
	for (let g, l in C.watched()) for (let p in l) push(o[p] ??= [], g);
	write_atomic(WATCH, sprintf('%J', { ts: now(), watch: o, why: L.run?.why ?? [] }));
}

/*
 * What stops the TV on its own while a long test runs: an outage, a restart of
 * the WAN, the automatic repair (it is not kept waiting for a day). Each with
 * its monotonic times, as the runner counts. [ opens, closes, code, s it began
 * before its entry at most: an outage is one after the pings of a while ]
 */
const CAUSES = [ [ 'wan_down', 'wan_up', 'net', 60 ], [ 'wan_if_down', 'wan_if_up', 'wan' ], [ 'wan_reconnect', null, 'wan' ], [ 'wan_restarted', null, 'wan' ], [ 'wan_fix', null, 'repair' ], [ 'sfp_los', 'sfp_los_ok', 'link' ] ];
function why_add(ts, k, on, off, early) {
	let r = L.run, l = r?.why, m = mono() - (now() - ts);
	if (!r?.spec?.long) return;
	l ??= r.why = [];
	for (let c in l) if (c.k == k && c.b == null) { if (off) c.b = m; if (on) return; }
	if (on) push(l, { a: m - (early ?? 0), b: on == 'open' ? null : m, k });
	if (length(l) > 50) shift(l);
	r.watch_m = null;
}
/* every entry of the timeline (collector.uc) */
function lab_event(e) {
	if (!L.run || e.host) return;
	for (let c in CAUSES) {
		if (e.type == c[0]) why_add(e.ts, c[2], c[1] ? 'open' : 'point', false, c[3]);
		else if (e.type == c[1]) why_add(e.ts, c[2], null, true);
	}
}
/* and every line of the log: scripts of the user that look after the WAN
 * leave a line there, as a rule under their own name (cron's line says only
 * that it had a look, every few minutes) */
function lab_log(l) {
	if (L.run && l.prog != 'crond' && match(`${l.prog} ${l.msg}`, /wan[-_]?(watchdog|check|restart|reset)/i)) why_add(l.ts, 'script', 'point', false);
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
	if (spec.ask && (no = ask_info(f).no)) return no;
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
	let ts = now(), tag = `${ts}`, m = myself(), wan = C.wan_dev();
	let queues = filter(uniq([ ...(valid_dev(wan) ? [ wan ] : []), f.up, ...f.ports ]), (d) => fs.stat(`${SYSNET}/${d}`) != null);
	fs.unlink(OUT);
	fs.unlink(`${OUT}.report`);
	L.late = null;
	if (spec.long) watch_write();
	let sham = !real(spec.changes);
	if (!write_atomic(SPEC, sprintf('%J', { ...f.S, tag, pid: num(split(fs.readfile('/proc/self/stat') ?? '', ' ')[0], 0), spec, up: f.up, ports: f.ports, queues, grps: f.grps, watch: f.watch, receivers: f.recv, part: part_for(spec), about: about(f) }))) return 'write';
	L.run = { ts, tag, spec, receivers: f.recv, st: null, win: null };
	L.run.proc = uloop.process(bin(), [ ...m.me, `${m.dir}lab-run.uc`, 'run', SPEC ], getenv(), (code) => ended(code));
	if (!L.run.proc) { L.run = null; return 'failed'; }
	L.err = null;
	/* (nothing is ever on: no window begins, and nothing is left out) */
	if (sham) C.emit('info', 'iptv', 'lab', 'change_test', { op: 'start', id: ts, list: what(spec) });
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
	/* something could not be put back: again until it is */
	if (!r && mono() - (L.clean_m ?? 0) >= 30 && fs.stat(UNDO)) { L.clean_m = mono(); clean_up(); L.wrote = null; }
	if (r) {
		let st = read_out(OUT);
		if (st?.tag == r.tag) r.st = st;
		/* (a long test has a window for every turn, and one entry) */
		if (r.st?.on_m != null && r.on_m != r.st.on_m) {
			let from = wall(r.st.on_m), w = win_open(r.test);
			if (w) w[1] = from;
			if (!r.test) {
				push(L.tests, r.test = { ts: r.ts, tv: long_tv(), trail: max(TRAIL, spec_wash(r.spec)), what: what(r.spec), wins: [] });
				L.tests = slice(L.tests, -TESTS);
				C.emit('info', 'iptv', 'lab', 'change_test', { op: 'start', id: r.ts, list: what(r.spec) }, from);
			}
			push(r.test.wins, [ from, null ]);
			r.on_m = r.st.on_m;
			wins_write();
		}
	}
	if (r?.spec?.long) {
		let w = win_open(r.test);
		if (w && r.st.off_m != null && r.st.off_m >= r.on_m) { w[1] = max(w[0], wall(r.st.off_m)); wins_write(); }
		if (r.watch_m == null || mono() - r.watch_m >= 5) { r.watch_m = mono(); watch_write(); }
	}
	/* the result of a long test the collector's restart has ended: it comes
	 * some seconds after its end */
	if (L.late && !r) {
		let rep = read_out(`${OUT}.report`);
		if (rep?.ts == L.late.ts) { fs.unlink(`${OUT}.report`); fs.unlink(OUT); L.late = null; record(rep); L.wrote = null; }
		else if (mono() - L.late.m > 60) { L.late = null; part_take('restart'); }
	}
	/* what is possible here: looked for only while the page is open */
	let m = fs.stat(PAGE)?.mtime ?? 0, look = !r && m != L.page && (L.info == null || mono() - L.info_m >= 6);
	if (look) { L.page = m; L.info_m = mono(); L.info = info_out(facts()); }
	/* (a day long: not every second) */
	if ((r && (!r.spec.long || absf(now() - (L.wrote ?? 0)) >= 5)) || look || L.wrote == null) { L.wrote = now(); state_write(); }
}

function lab_init(ctx) {
	C = ctx;
	res_load();
	let ok = (w) => type(w) == 'array' && type(w[0]) == 'int' && (w[1] == null || type(w[1]) == 'int');
	L.tests = slice(filter(read_out(WINS)?.list ?? [], (t) => type(t?.wins) == 'array' && !length(filter(t.wins, (w) => !ok(w)))), -TESTS);
}

/* what the run before this one has left open. A window goes on only when the
 * change was really on: it was given one from its last start to now + 45 s
 * whatever it was doing, and an outage right after the start was "the test" */
function wins_boot(st) {
	let t = L.tests[length(L.tests) - 1], w = win_open(t);
	let on = st?.on_m != null && (st.off_m == null || st.off_m < st.on_m);
	if (st?.on_m != null && !(t && t.ts == st.id && length(t.wins) >= (st.turn ?? 1))) {
		/* it began after the last look of the collector that is gone */
		if (t?.ts != st.id) push(L.tests, t = { ts: st.id, tv: !!st.tv, what: st.what ?? [], wins: [] });
		push(t.wins, w = [ wall(st.on_m), null ]);
	}
	if (w) {
		let up = num(split(fs.readfile(`${PROC}/uptime`) ?? '', ' ')[0], null);
		/* (no word from the run: the router was restarted, and that was its end) */
		w[1] = max(w[0], on ? now() + CLEAN_S : st?.off_m != null ? wall(st.off_m) : min(now(), up != null ? int(now() - up) : now()));
	}
	if (t && t.end == null) { t.end = now(); wins_write(); }
}

/* the collector starts: what a run cut short has left is taken back. A run
 * that is still there has seen its collector go and does it itself */
function lab_boot() {
	let st = read_out(OUT);
	wins_boot(st);
	/* nothing in RAM: the router was restarted */
	if (!st && part_take('reboot')) C.emit('info', 'iptv', 'lab', 'change_test', { op: 'end', v: L.res[length(L.res) - 1].verdict, why: [ 'reboot' ], long: 1 });
	if (!fs.stat(UNDO) && !st) return;
	if (st?.long && st.ts != null) L.late = { ts: st.ts, m: mono() };
	if (fs.stat(UNDO)) clean_up();

	if (!L.late) { fs.unlink(OUT); fs.unlink(`${OUT}.report`); }
	L.err = { code: 'restart', ts: now() };
	C.emit('info', 'iptv', 'lab', 'change_test', { op: 'end', v: 'ABORTED', why: [ 'restart' ] });
}

/* the collector ends (stop, Save & Apply): the run too */
function lab_exit() { if (L.run) kill_pids('TERM', [ L.run.proc.pid() ]); }

/* the clock was stepped. Not trusted yet, what this boot has logged moves (clock.uc),
 * and the windows with it; else the log stays, and so do they. The one that is
 * on now goes on by the new clock */
function lab_shift(by) {
	let up = num(split(fs.readfile(`${PROC}/uptime`) ?? '', ' ')[0], 0), t0 = now() - by - up, n = 0;
	for (let t in L.tests) for (let w in t.wins) {
		if (w[1] != null && !(clk.on && w[0] >= t0)) continue;
		w[0] += by;
		if (w[1] != null) w[1] += by;
		n++;
	}
	if (n) wins_write();
	if (L.err) L.err.ts += by;
}

export { L, lab_event, lab_log, lab_init, lab_boot, lab_poll, lab_exit, lab_shift, lab_at, lab_on, lab_busy, lab_changes, facts, info_out, start as lab_start };
