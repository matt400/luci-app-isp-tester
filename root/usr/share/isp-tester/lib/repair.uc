'use strict';

/*
 * luci-app-isp-tester: the deciding tests and the repair (round 32, part D).
 * All of it is off, or behind a button, until the user says otherwise; nothing
 * is written into the settings of the router.
 *   loop      D1  isp-tester-loop: the router's port or what is behind it?
 *   pc        D2  the ISP's cable in a computer: what the user saw
 *   offload   D3  one connection from behind this router with and without the
 *                 flow offload, twice
 *   sim           the Internet taken away for a moment, to see whether the
 *                 monitor notices and what it says
 *   repair    D4  from the mildest step on, each measured for STEP_S s: the
 *                 gateway's ARP entry, a DHCP renewal, a wrong state of the
 *                 router, a new WAN session, the ISP's port
 * What helped names the layer - except the port: its reset also resets the
 * ISP's side of the cable, so it says nothing about whose fault it was.
 * The limits (CYCLE_S, PORT_DAY) are kept in a file of this boot: neither a
 * restart of the monitor nor the page gets around them.
 *
 * repair_init(ctx): cfg, emit, busy(), maint(), wan_ok_targets()
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { VARDIR, SYSNET, IPCMD, BRIDGE, find_bin, ping_any, now, mono, num, round, valid_dev, valid_ip, write_atomic, kill_pids } from './common.uc';
import { up } from './uplink.uc';
import { lease } from './wanlease.uc';
import { wansess } from './wan.uc';
import { ns } from './netstate.uc';
import { journal, journal_save } from './journal.uc';
import { outage_now, outage_note, outage_fix, fix_sure, outage_failed, outage_result, outage_sig, outage_clear, outage_real, wire_mark, wire_forget, far_host, far_hosts, ostate } from './outage.uc';

const LOOP = find_bin('ISP_TESTER_LOOP', [ '/usr/sbin/isp-tester-loop' ]);
const HERE = replace(sourcepath(0, true) ?? '/usr/share/isp-tester/lib', /\/lib\/?$/, '');
const STAMP = `${VARDIR}/repair.stamp`, CRON = getenv('ISP_TESTER_CRONTAB') || '/etc/crontabs/root';
const START_S = 120, CYCLE_S = 600, STEP_S = 60, PORT_DAY = 6, WAIT_S = 90;
/* a simulation: s at most, s until all of its end is in the log (the pings are
 * read every half minute), s after which an Internet that stays away is a fault */
const SIM_S = 180, SIM_AFTER = 45, SIM_LOST = 300;
/* the loop test on a dead line: s until its own flap of the link is in the log */
const LOOP_AFTER = 20;
/* what the loop test itself does to the port */
const WIRE = { link_down: 1, link_up: 1, link_flap: 1, speed_change: 1, errors: 1 };
const STEPS = [ 'arp', 'renew', 'state', 'restart', 'port' ];
/* as the cause names it (wancause.uc fixed_by) */
const AS = { arp: 'arp', renew: 'renew', state: 'vlan', restart: 'wan_restart', port: 'port' };

let C = null;
let R = { proc: null, what: null, cyc: null, last: [], ab: null, loop: null, sup: null, now: null, sim: null, lw: null, wins: [] };

function repair_init(ctx) {
	C = ctx;
	/* a run before this one may have been killed with its change in place */
	if (fs.stat(`${VARDIR}/outage.undo`)) system(`ucode ${HERE}/outage-run.uc restore`);
}

function stamp() {
	let j;
	try { j = json(fs.readfile(STAMP) || 'null'); } catch (e) { j = null; }
	return { cycle: num(j?.cycle, null), port: (type(j?.port) == 'array') ? filter(j.port, (x) => type(x) == 'double' || type(x) == 'int') : [] };
}

/* somebody else repairs already: two that restart the WAN fight each other */
function other_watchdog() {
	for (let l in split(fs.readfile(CRON) ?? '', '\n')) if (!match(l, /^\s*#/) && index(l, 'wan-watchdog') >= 0) return true;
	return false;
}

/* one command beside the collector; cb(exit code, what it printed) */
function run(what, cmd, cb) {
	if (R.proc) return false;
	let f = `${VARDIR}/repair.out`, p;
	p = uloop.process('/bin/sh', [ '-c', `${cmd} >${f} 2>/dev/null` ], getenv(), (code) => {
		if (R.proc != p) return;
		R.proc = null; R.what = null;
		let t = fs.readfile(f) ?? '', j;
		fs.unlink(f);
		try { j = json(t || 'null'); } catch (e) { j = null; }
		cb(code, j);
	});
	if (!p) return false;
	R.proc = p; R.what = what;
	return true;
}

/* why nothing may be touched now, null = go on */
function blocked() {
	if (C.cfg.role == 'ap') return 'ap';
	if (C.busy()) return 'tv_test';
	if (R.proc || R.sim) return 'busy';
	return null;
}

/* --------------------------------------------------------------- D1, D2 */

/* the time of a test: what is logged in it was brought about by hand */
function win_open(kind, only) {
	let w = { kind, from: now(), to: null, ...(only ? { only } : {}) };
	push(R.wins, w);
	while (length(R.wins) > 5) shift(R.wins);
	return w;
}

/* everything is as before: no packets lost, the TV flows */
function settled(sig) { return sig.wan_down === false && sig.loss !== true && sig.tv_bad !== true; }

function loop_end() {
	R.lw.w.to = now();
	wire_forget(R.lw.wire);
	R.lw = null;
}

function loop_start(auto) {
	let b = blocked();
	if (b) return b;
	if (!LOOP) return 'no_tool';
	if (!valid_dev(up.dev)) return 'no_port';
	let sig = outage_sig(), healthy = sig.wan_down === false;
	/* (single frames came: the port receives, there is nothing left to ask) */
	if (!healthy && sig.silent != 'all') return 'not_silent';
	let ran = run('loop', `exec ${LOOP} -i ${up.dev}`, (code, j) => {
		if (R.lw) R.lw.off_m = mono();
		let res = index([ 'back', 'lost', 'unsup', 'failed' ], j?.res) >= 0 ? j.res : 'failed';
		R.loop = { ts: now(), res, healthy, link: j?.link, why: j?.why || null };
		if (res == 'unsup') R.sup = false;
		if (healthy && (res == 'back' || res == 'lost')) {
			/* what this port does when all is well: only now a "lost" is a sign */
			journal.now ??= {};
			journal.now.loop_ok = res == 'back' ? 1 : 0;
			journal_save(false);
		}
		else if (!healthy && (res == 'back' || res == 'lost')) {
			outage_note('loop', res);
			outage_note('loop_ref', !!journal.now?.loop_ok);
		}
		/* (the port was not touched: a link that drops now is a real one) */
		if (R.lw && (res == 'unsup' || j?.why == 'refused' || j?.why == 'no_link')) loop_end();
		C.emit('info', 'wan', up.dev, 'loop_test', { res, ...(healthy ? { healthy: 1 } : {}), sent: j?.sent, got: j?.got });
	});
	if (!ran) return 'failed';
	/* the link goes down for some seconds, the TV stays away until the ISP asks
	 * again: on a healthy line all of that is the test. On a dead one only what
	 * the port itself does */
	if (R.lw) loop_end();
	R.lw = { m: mono(), off_m: null, healthy, wire: wire_mark(), w: win_open('loop', healthy ? null : up.dev) };
	return null;
}

function loop_tick() {
	let l = R.lw;
	if (!l || l.off_m == null) return;
	let dt = mono() - l.off_m;
	if (!l.healthy) { if (dt >= LOOP_AFTER) loop_end(); return; }
	if (dt >= SIM_AFTER && !outage_now()?.sim && settled(outage_sig())) loop_end();
	/* it stays away: a real fault from now on */
	else if (dt >= SIM_LOST) { loop_end(); if (!R.sim) outage_real(); }
}

/* ------------------------------------------------------------------- D3 */

/* one connection from behind this router (peer.uc): A with the offload, B
 * without, and both once more. "The offload" only when A stops and B goes on
 * in both rounds */
function ab_next() {
	let a = R.ab;
	if (!a) return;
	if (length(a.res) >= 4) {
		let hit = 0;
		for (let i = 0; i < 4; i += 2) if (a.res[i] == 'stall' && a.res[i + 1] == 'ok') hit++;
		outage_result('ab', hit);
		C.emit('info', 'wan', 'offload', 'offload_test', { res: index(a.res, null) >= 0 || index(a.res, 'noconn') >= 0 || index(a.res, 'closed') >= 0 ? 'failed' : hit == 2 ? 'offload' : 'same', n: hit });
		R.last_ab = { ts: now(), res: a.res, n: hit };
		fs.writefile(`${VARDIR}/outage.stop`, '1');
		R.ab = null;
		return;
	}
	let off = length(a.res) % 2 == 1;
	if (off && !R.proc) {
		/* (off for ten minutes at most, whatever happens here) */
		if (!run('offload', `exec ucode ${HERE}/outage-run.uc offload 600 ${split(fs.readfile('/proc/self/stat') ?? '0', ' ')[0]}`, (code, j) => { if (R.ab && !j?.ok) { R.ab.fail = j?.why ?? 'failed'; } })) { a.fail = 'failed'; return; }
	}
	a.want = off;
	a.asked = null;
	a.m = mono();
}
function ab_tick() {
	let a = R.ab;
	if (!a) return;
	if (a.fail) {
		C.emit('info', 'wan', 'offload', 'offload_test', { res: 'failed', n: 0 });
		R.last_ab = { ts: now(), why: a.fail };
		R.ab = null;
		return;
	}
	let is_off = fs.stat(`${VARDIR}/outage.undo.on`) != null;
	if (a.asked == null) {
		if (is_off == a.want && (a.want || !R.proc)) {
			/* (a connection of before stays offloaded: every question is a new one) */
			delete ostate.res.tcp;
			C.ask_peer({ tcp: { id: int(now()), host: a.host } });
			a.asked = mono();
		}
		else if (mono() - a.m > 60) a.fail = 'failed';
		return;
	}
	let r = ostate.res.tcp;
	if (r || mono() - a.asked > 150) {
		push(a.res, r?.res ?? null);
		if (!r) { a.fail = 'no_peer'; }
		if (a.want) fs.writefile(`${VARDIR}/outage.stop`, '1');
		if (!a.fail) ab_next();
	}
}
function ab_start() {
	let b = blocked(), h = far_host();
	if (b) return b;
	if (R.ab) return 'busy';
	if (!h) return 'no_target';
	if (ostate.offload == 'off') return 'off';
	if (!length(filter(values(C.peers()), (p) => p.online))) return 'no_peer';
	fs.unlink(`${VARDIR}/outage.stop`);
	R.ab = { res: [], host: h };
	ab_next();
	return null;
}

/* --------------------------------------------------------- the simulation */

/* was something brought about by hand at ts? null = no (collector.uc marks the
 * events of that time: they are counted nowhere and sent to nobody) */
function sim_at(ts, e) {
	for (let w in R.wins) {
		if (ts < w.from - 1 || (w.to != null && ts > w.to)) continue;
		if (w.only && (!e || e.host || !WIRE[e.type] || (e.d?.dev ?? e.src) != w.only)) continue;
		return w.kind;
	}
	return null;
}
function sim_on() { return R.sim != null || !!R.lw?.healthy; }

/* net: nothing gets in from the Internet; port: the ISP's port is down */
function sim_start(kind) {
	let b = blocked(), O = outage_now(), dev = kind == 'port' ? up.dev : C.cfg.wan.device || up.for_dev;
	if (b) return b;
	if (R.sim || R.ab || R.cyc) return 'busy';
	if (index([ 'net', 'port' ], kind) < 0) return 'bad_test';
	if (!valid_dev(dev)) return 'no_port';
	if ((O && O.kind != 'partial') || outage_sig().wan_down !== false) return 'no_net';
	outage_clear();
	fs.unlink(`${VARDIR}/outage.stop`);
	let s = { kind, ts: now(), m: mono(), seen: null, main: null, layer: null, off_m: null, wire: wire_mark() };
	if (!run('sim', `exec ucode ${HERE}/outage-run.uc sim ${kind} ${dev} ${SIM_S} ${split(fs.readfile('/proc/self/stat') ?? '0', ' ')[0]}`, (code, j) => {
		s.off_m = mono();
		if (!j?.ok) s.why = j?.why ?? 'failed';
	})) return 'failed';
	R.sim = s;
	s.w = win_open(kind);
	C.emit('info', 'wan', 'test', 'net_sim', { op: 'start', kind });
	return null;
}

function sim_end(back) {
	let s = R.sim;
	s.w.to = now();
	wire_forget(s.wire);
	R.last_sim = { ts: s.ts, kind: s.kind, seen: s.seen, main: s.main, layer: s.layer, back, why: s.why ?? (s.stopped && s.seen == null ? 'stopped' : null) };
	R.sim = null;
	let l = R.last_sim;
	C.emit('info', 'wan', 'test', 'net_sim', { op: 'end', kind: l.kind, seen: l.seen, main: l.main, layer: l.layer, back, why: l.why });
}

function sim_tick() {
	let s = R.sim, O = outage_now(), m = mono();
	if (!s) return;
	if (O?.sim && O.kind == 'down') {
		s.seen ??= max(0, int((s.off_m ?? m) - s.m));
		/* (what it says once the line is on again is about the end of it) */
		if (s.off_m == null) {
			s.main = O.main ? { id: O.main.id, g: O.main.g, layer: O.main.layer } : null;
			s.layer = filter(ostate.c?.layers ?? [], (l) => l.st == 'bad')[0]?.id ?? null;
			let key = s.main?.id ?? '?';
			if (key != s.key) { s.key = key; s.key_m = m; }
			/* it has said the same for a while: no need to go on */
			else if (m - s.key_m >= (s.main ? 20 : 60)) fs.writefile(`${VARDIR}/outage.stop`, '1');
		}
	}
	if (s.off_m == null) return;
	if (!O && outage_sig().wan_down === false) {
		s.back ??= max(0, int(m - s.off_m));
		/* (its last entries - a ping that is good again - belong to it) */
		if (m - s.off_m >= SIM_LOST || (m - s.off_m >= SIM_AFTER && settled(outage_sig()))) sim_end(s.back);
	}
	else if (m - s.off_m >= SIM_LOST) { sim_end(null); outage_real(); }
}

/* ------------------------------------------------------------------- D4 */

/* is a step of any use now? Only what fits what is seen */
function fits(step, sig) {
	let dev = C.cfg.wan.device || up.for_dev;
	switch (step) {
	case 'arp': return !!IPCMD && valid_ip(C.cfg.wan.gw) && valid_dev(dev) && sig.gw_arp !== true;
	case 'renew': return wansess.proto == 'dhcp' && wansess.up === true;
	case 'state': return sig.vlan_there === false || sig.stale_route === true || sig.nat === false || sig.fw === false;
	/* (it is asking for an address already: a restart would only begin that anew) */
	case 'restart': return !(wansess.up === false && lease.disc != null && now() - lease.disc < 300);
	case 'port': return sig.silent == 'all' && valid_dev(up.dev) && length(filter(stamp().port, (t) => mono() - t < 86400)) < PORT_DAY;
	}
	return false;
}

function pid_of(dev) {
	let p = trim(fs.readfile(`${getenv('ISP_TESTER_RUN') || '/var/run'}/udhcpc-${dev}.pid`) ?? '');
	return match(p, /^[0-9]+$/) && index(fs.readfile(`/proc/${p}/cmdline`) ?? '', 'udhcpc') >= 0 ? int(p) : null;
}

/* the shell command of a step, null = nothing to do */
function command(step, sig) {
	let dev = C.cfg.wan.device || up.for_dev, ifn = C.cfg.wan.interface;
	switch (step) {
	case 'arp': return `${IPCMD} neigh del ${C.cfg.wan.gw} dev ${dev}`;
	case 'renew': { let p = valid_dev(dev) ? pid_of(dev) : null; return p ? `kill -USR1 ${p}` : null; }
	case 'state':
		if (sig.vlan_there === false) return BRIDGE && valid_dev(up.dev) && up.vid ? `${BRIDGE} vlan add dev ${up.dev} vid ${int(up.vid)}` : '/etc/init.d/network reload';
		if (sig.nat === false || sig.fw === false) return '/etc/init.d/firewall restart';
		return `ifup ${ifn}`;
	case 'restart': return `ifup ${ifn}`;
	case 'port': return `exec ucode ${HERE}/outage-run.uc port ${up.dev}`;
	}
	return null;
}

/* does the Internet answer? A ping to two servers, not collectd's reading of
 * half a minute ago */
function check(cb) { return run('ping', ping_any(far_hosts()), (code) => cb(code == 0)); }

/* the same again and again from the step on, beside it: when does the first
 * answer come? Its uptime then is printed */
let step_done = null;
function watch(c) {
	let f = `${VARDIR}/repair.back`, p;
	fs.unlink(f);
	let ask = join(' ', map(far_hosts(), (h) => `{ ping -c 1 -W 1 ${h} && cut -d' ' -f1 /proc/uptime >${f}; } >/dev/null 2>&1 &`));
	p = uloop.process('/bin/sh', [ '-c', `up() { cut -d. -f1 /proc/uptime; }; end=$(($(up) + ${WAIT_S + STEP_S})); while [ $(up) -lt $end ]; do ${ask} wait; [ -s ${f} ] && exit 0; sleep 1; done; exit 1` ], getenv(), (code) => {
		let up = (code == 0 && c.watch === p) ? num(trim(fs.readfile(f) ?? ''), null) : null;
		if (c.watch === p) { c.watch = null; fs.unlink(f); }
		if (up == null || R.cyc !== c || !c.step) return;
		c.back = max(0, up - c.t0);
		step_done(true);
	});
	c.watch = p;
}
function watch_stop(c) { if (c?.watch) kill_pids('TERM', [ c.watch.pid() ]); if (c) c.watch = null; }

step_done = function(ok) {
	let c = R.cyc, s = c.step, took = ok ? round(c.back ?? mono() - c.t0) : null;
	let sure = ok ? fix_sure(AS[s], c.from - (outage_now()?.since ?? c.from), c.back ?? took) : null;
	watch_stop(c);
	push(c.done, { step: s, ok: ok ? 1 : 0, ...(ok ? { s: took } : {}), ...(sure === false ? { maybe: 1 } : {}) });
	C.emit('info', 'wan', 'fix', 'wan_fix', { step: s, ok: ok ? 1 : 0, n: length(c.done), ...(ok ? { s: took } : {}), ...(sure === false ? { maybe: 1 } : {}) });
	ostate.fixing = null;
	if (ok) {
		outage_fix(AS[s], c.back ?? took, c.from);
		R.last = c.done; R.last_ts = now();
		R.cyc = null;
	}
	else c.step = null;
};

function cycle_next(sig) {
	let c = R.cyc;
	while (length(c.todo)) {
		let s = shift(c.todo);
		if (!fits(s, sig)) continue;
		let cmd = command(s, sig);
		if (!cmd) continue;
		c.step = s;
		c.m = c.t0 = mono();
		c.from = now();
		c.back = null;
		c.ran = false;
		ostate.fixing = { step: AS[s], t: now() };
		if (s == 'restart' || (s == 'state' && index(cmd, 'ifup') == 0)) ostate.own_restart = now();
		if (s == 'port') { let st = stamp(); push(st.port, mono()); write_atomic(STAMP, sprintf('%J', { ...st, port: filter(st.port, (t) => mono() - t < 86400) })); ostate.own_restart = now(); }
		if (!run('step', cmd, () => { if (R.cyc === c) { c.ran = true; c.m = mono(); } })) { c.step = null; continue; }
		watch(c);
		return;
	}
	/* nothing helped: said to the cause, which advises the next thing */
	R.last = c.done; R.last_ts = now();
	let id = outage_now()?.main?.id;
	if (id && length(c.done)) outage_failed(id);
	R.cyc = null;
}

function repair_state() {
	if (!C.cfg.outage?.repair) return { on: false, watchdog: other_watchdog() };
	return { on: true, watchdog: R.wd ?? false };
}

function repair_tick() {
	ab_tick();
	sim_tick();
	loop_tick();
	/* (what was taken away by hand is not repaired) */
	if (sim_on()) return;
	if (!C.cfg.outage?.repair) return;
	let O = outage_now(), sig = outage_sig(), m = mono();
	if (R.wd_m == null || m - R.wd_m > 60) { R.wd_m = m; R.wd = other_watchdog(); }
	if (R.cyc) {
		let c = R.cyc;
		if (!O || O.kind != 'down') {
			/* it came back while a step was measured: that one */
			if (c.step) step_done(true); else R.cyc = null;
			return;
		}
		if (R.wd || C.maint()) { watch_stop(c); R.cyc = null; return; }
		if (!c.step) {
			/* it may have come back by itself since the last look: then nothing is
			 * touched, and no step gets the credit */
			if (!R.proc) check((ok) => { if (R.cyc !== c || c.step) return; if (ok) { R.last = c.done; R.last_ts = now(); R.cyc = null; } else cycle_next(outage_sig()); });
			return;
		}
		if (R.proc || !c.ran) { if (m - c.m > WAIT_S && !R.proc) step_done(false); return; }
		if (m - c.m >= STEP_S) step_done(false);
		return;
	}
	if (!O || O.kind != 'down' || R.wd || C.maint() || blocked()) return;
	/* no cable: nothing the router could do */
	if (sig.link === false || now() - O.since < START_S) return;
	let st = stamp();
	if (st.cycle != null && m - st.cycle < CYCLE_S) return;
	write_atomic(STAMP, sprintf('%J', { ...st, cycle: m }));
	/* in a complete silence the loop test first: once an outage, only where it is
	 * known to work */
	if (sig.silent == 'all' && !O.looped && journal.now?.loop_ok && !(sig.stray > 0)) { O.looped = true; if (loop_start(true) == null) return; }
	R.cyc = { todo: [ ...STEPS ], done: [], step: null, m };
}

/* what the page asked for (rpcd leaves it, outage.uc hands it on) */
function repair_request(r) {
	let e = null;
	switch (r.op) {
	case 'loop': e = loop_start(false); break;
	case 'offload': e = ab_start(); break;
	case 'sim': e = sim_start(r.kind); break;
	case 'pc': if (r.res === true || r.res === false) outage_note('pc', r.res); break;
	case 'stop': fs.writefile(`${VARDIR}/outage.stop`, '1'); R.ab = null; watch_stop(R.cyc); R.cyc = null; if (R.sim) R.sim.stopped = true; break;
	default: return;
	}
	R.said = { op: r.op, err: e, ts: now() };
}

function repair_out() {
	let s = stamp();
	return { ...repair_state(), run: R.sim ? 'sim' : R.ab ? 'offload' : R.cyc ? 'repair' : R.what == 'loop' ? 'loop' : null, step: R.cyc?.step ?? null,
		done: R.cyc ? R.cyc.done : R.last, done_ts: R.last_ts ?? null, port_left: max(0, PORT_DAY - length(filter(s.port, (t) => mono() - t < 86400))),
		loop: R.loop, loop_ref: journal.now?.loop_ok ?? null, loop_tool: !!LOOP && R.sup !== false, ab: R.last_ab ?? null, ab_n: R.ab ? length(R.ab.res) : null, said: R.said ?? null,
		sim: R.sim ? { kind: R.sim.kind, on: R.sim.off_m == null, seen: R.sim.seen, left: R.sim.off_m == null ? max(0, int(SIM_S - (mono() - R.sim.m))) : null } : null,
		sim_last: R.last_sim ?? null };
}

/* the monitor ends: a test that has changed something is ended with it (its
 * own process takes it back) */
function repair_exit() { watch_stop(R.cyc); if (R.what == 'offload' || R.what == 'sim') fs.writefile(`${VARDIR}/outage.stop`, '1'); }

export { repair_init, repair_tick, repair_request, repair_out, repair_exit, sim_on, sim_at, other_watchdog, R as repair, STAMP, CYCLE_S, PORT_DAY };
