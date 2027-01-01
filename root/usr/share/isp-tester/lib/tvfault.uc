'use strict';

/* luci-app-isp-tester: the TV test tab, part 6 - failures brought about by hand,
 * the collector's side. It checks what is asked for, starts tvfault-run.uc
 * for each step (one case, or two at once), measures meanwhile, and judges
 * what the tester itself made of it. The run is a process of its own: it takes
 * everything back also when this one is gone.
 *
 * All that is logged between the start of a step and its end is the user's own
 * doing: marked (m, d.fault), so it is in no count, conclusion, notification
 * nor report, like what happens during a maintenance.
 *
 * fault_init(ctx): cfg, emit, events(), watched(), in_use(grp), own_ip(),
 * hold(on) (the observation), log(op, more), window(grp) (a test channel),
 * mac(m) */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { VARDIR, SYSNET, PROC, NFT, BRIDGE, ETHTOOL, find_bin, now, mono, num, round, valid_dev, write_atomic, kill_pids } from './common.uc';
import { rd, read_cpus, is_switch_port, bridge_json, versions } from './sysinfo.uc';
import { iptv, tsq, vl, igmp, dec, hwp, port_tx, chn_name } from './iptv.uc';
import { querier_out } from './querier.uc';
import { tvport_out } from './tvport.uc';
import { CASES, IDS, LEAVES_MAX, case_secs, case_leaves, case_clean, conflict, conflict_table, needs, judge, alike } from './tvfcase.uc';

let C = null;

const IGMPT = find_bin('ISP_TESTER_IGMP', [ '/usr/sbin/isp-tester-igmp' ]);
const TC = find_bin('ISP_TESTER_TC', [ '/sbin/tc', '/usr/sbin/tc', '/usr/bin/tc' ]);
const ETC = getenv('ISP_TESTER_ETC') || '/etc/isp-tester';
const SPEC = `${VARDIR}/tvfault.spec`, OUT = `${VARDIR}/tvfault.run`, UNDO = `${VARDIR}/tvfault.undo`, WIN = `${VARDIR}/tvfault.win`;
const INFO = `${VARDIR}/tvfault.json`, PAGE = `${VARDIR}/tvtest.page`, RES = `${ETC}/tvfault.json`;
const KEEP = 5;             /* starts kept on flash */
const BACK_MAX = 300;       /* s the TV may take to come back; a series ends then */
const SETTLE = 13;          /* s after a case until all of it is in the log (port_stall: 10 s) */
const SETTLE_WAN = 45;      /* ... after the ISP's line was down: the Internet comes back too */

let F = null, wins = [], res = [], info = { t: 0, page: 0, nft: null, nft_m: null };

/* ---------------------------------------------------------- the time of it */

/* the cases that were on at ts ("o1+s1"), null = none */
function fault_at(ts) {
	for (let w in wins) if (ts >= w.from - 1 && (w.to == null || ts <= w.to)) return w.id;
	return null;
}
function fault_on() { return F != null; }
/* the simulated failure that switches IGMP snooping off is being shown */
function fault_snoop() { return length(filter(F?.step ?? [], (c) => c.id == 'k5')) > 0; }

/* ------------------------------------------------------------ what is there */

function mod_there(name) {
	if (index(fs.readfile(`${PROC}/modules`) ?? '', `${name} `) >= 0) return true;
	let k = trim(fs.readfile(`${PROC}/sys/kernel/osrelease`) ?? '');
	return k != '' && fs.stat(`/lib/modules/${k}/${name}.ko`) != null;
}

/* a rule at the bridge's forward hook is possible (kmod-nft-bridge) */
function nft_there() {
	if (!NFT) return false;
	if (info.nft && mono() - info.nft_m < 300) return true;
	info.nft_m = mono();
	let p = fs.popen(`${NFT} -c -f - >/dev/null 2>&1`, 'w');
	if (!p) return false;
	p.write('table bridge isp_tester_x {\n\tchain x {\n\t\ttype filter hook forward priority 0; policy accept;\n\t\toifname "x" ip protocol udp drop\n\t}\n}\n');
	return info.nft = p.close() == 0;
}

/* the ports the second router is behind (its address -> MAC -> port) */
function peer_ports() {
	let ips = {}, macs = {}, out = [];
	for (let n, p in (C.peers?.() ?? {})) if (p?.addr) ips[p.addr] = true;
	if (!length(ips) || !BRIDGE || !valid_dev(vl.bridge)) return out;
	for (let l in split(fs.readfile(`${PROC}/net/arp`) ?? '', '\n')) {
		let f = split(trim(l), /[ \t]+/);
		if (ips[f[0]] && f[3]) macs[lc(f[3])] = true;
	}
	if (length(macs))
		for (let e in (bridge_json(`fdb show br ${vl.bridge}`) ?? []))
			if (macs[lc(e.mac ?? '')] && valid_dev(e.ifname) && e.ifname != vl.upstream && index(vl.ports, e.ifname) >= 0 && index(out, e.ifname) < 0) push(out, e.ifname);
	return out;
}

/* what each case can be done on: { chan, port, peer: [ ports ], dec: [ { mac, name, port } ] } */
function targets() {
	let w = C.watched(), chan = [], port = [], decs = [];
	for (let g, l in w) for (let p in l) if (index(chan, p) < 0) push(chan, p);
	for (let p in vl.ports)
		if (valid_dev(p) && p != vl.upstream && p != vl.bridge && rd(p, 'carrier') == '1' && !fs.stat(`${SYSNET}/${p}/phy80211`)) push(port, p);
	for (let mac, d in dec.list)
		if (d?.present !== false && index(vl.ports, d.port) >= 0) push(decs, { mac, name: C.cfg.iptv.dec_labels?.[mac] || null, port: d.port });
	return { chan: sort(chan), port: sort(port), peer: peer_ports(), dec: decs };
}

/* the channel nobody here watches, for o5 */
function spare() {
	let known = { ...(C.cfg.iptv.channels ?? {}) }, j;
	try { j = json(fs.readfile(`${getenv('ISP_TESTER_RUNDIR') || '/tmp/isp-tester'}/channels.json`) || '{}'); } catch (e) { j = {}; }
	for (let g, e in (type(j) == 'object' ? j : {})) if (type(e?.name) == 'string' && e.kind != 'data') known[g] = e.name;
	for (let g in sort(keys(known))) if (match(g, /^2[23][0-9]\./) && chn_name(g) != null && !C.in_use(g)) return g;
	return null;
}

/* why a case cannot be done here: { why, pkg }, null = it can */
function lacks(id, tg) {
	let conf = querier_out()?.conf;
	for (let n in needs(id)) {
		if (n == 'igmp' && !IGMPT) return { why: 'pkg', pkg: 'isp-tester-tsmon' };
		if (n == 'nft' && !nft_there()) return { why: 'pkg', pkg: 'kmod-nft-bridge' };
		if (n == 'tc' && !TC) return { why: 'pkg', pkg: 'tc-tiny' };
		if (n == 'netem' && !mod_there('sch_netem')) return { why: 'pkg', pkg: 'kmod-netem' };
		if (n == 'ethtool' && !ETHTOOL) return { why: 'pkg', pkg: 'ethtool' };
		if (n == 'bridge' && !BRIDGE) return { why: 'pkg', pkg: 'ip-bridge' };
	}
	/* without the table of who watches what there is nothing to forget */
	if ((id == 'k4' || id == 'k5') && conf?.snooping !== 1) return { why: 'snoop_off' };
	if (id == 'o5' && is_switch_port(vl.upstream)) return { why: 'switch' };
	if (id == 'o5' && !spare()) return { why: 'no_channel' };
	let at = CASES[id].at;
	if (at && !length(tg[at])) return { why: `no_${at}` };
	return null;
}

/* what keeps any failure from being brought about, null = nothing */
function not_now() {
	let vid = C.cfg.iptv.vlan;
	if (C.cfg.role == 'ap') return 'ap';
	if (!C.cfg.iptv.enabled) return 'iptv_off';
	if (!(vid >= 1 && vid <= 4094)) return 'no_vlan';
	if (!tsq.proc) return 'no_helper';
	if (!valid_dev(vl.bridge) || !valid_dev(vl.upstream) || rd(vl.upstream, 'carrier') != '1') return 'no_uplink';
	if (!length(C.watched())) return 'nobody';
	return null;
}

/* for the page, only while it is open (rpcd touches PAGE) */
function fault_info() {
	let m = fs.stat(PAGE)?.mtime ?? 0;
	if (m == info.page || (mono() - info.t < 8 && info.t)) return;
	info.page = m;
	info.t = mono();
	let tg = targets(), cs = {};
	for (let id, k in CASES) cs[id] = { p: k.p, at: k.at, secs: k.p ? null : case_secs({ id }), ...(lacks(id, tg) ?? {}) };
	let ct = conflict_table();
	write_atomic(INFO, sprintf('%J', { v: 1, ts: now(), cases: cs, same: ct.same, other: ct.other, to: tg, no: not_now(), up: vl.upstream }));
}

/* --------------------------------------------------------------- measuring */

/* the watched channels as they come from the ISP */
function flowing(grps) {
	return length(filter(tsq.r?.groups ?? [], (g) => (grps == null ? C.watched()[g.grp] != null : index(grps, g.grp) >= 0) && (g.idle ?? 99) < 2)) > 0;
}

function sample() {
	let s = F.smp, r = tsq.r, t = r?.tsw ?? now();
	/* at the ISP's port: when did the channel stop, when was it back? */
	for (let g in (r?.groups ?? [])) {
		if (g.grp != F.grps[0]) continue;
		let idle = +(g.idle ?? 0);
		if (idle >= 1 && s.stop == null) s.stop = t - idle;
		else if (idle < 1 && s.stop != null && s.back == null) s.back = t - idle;
	}
	/* on the chosen ports: as much as comes in? Every 3 s anew */
	if (F.r?.on != null && F.r?.off == null) {
		for (let c in F.step) {
			if (!c.port) continue;
			if (hwp.sw(c.port) && !hwp.read(c.port)) s.blind[c.port] = true;
			let x = port_tx(c.port), x0 = s.tx[c.port];
			if (x0 == null) { s.tx[c.port] = x; continue; }
			if (x && x.m - x0.m >= 3) {
				if (F.kbps > 0 && x.b >= x0.b && (x.b - x0.b) * 8 / (x.m - x0.m) / 1000 < F.kbps * 0.8) s.short[c.port] = true;
				s.tx[c.port] = x;
			}
		}
		if (mono() - (s.cpu_m ?? 0) >= 5) {
			let cur = read_cpus();
			for (let k, v in (s.cpus ? cur : {})) {
				let p = s.cpus[k], dt = p ? v.total - p.total : 0;
				if (dt > 0 && 100 - (v.idle - p.idle) * 100.0 / dt >= (C.cfg.system?.cpu_warn > 0 ? C.cfg.system.cpu_warn : 90)) s.load = true;
			}
			s.cpus = cur;
			s.cpu_m = mono();
		}
	}
}

/* --------------------------------------------------------------- a step */

function step_id(l) { return join('+', map(l, (c) => c.id)); }

let step_exit = null;

/* the channel to disturb: the one watched on the port chosen, else the one the
 * tester follows */
function pick(step) {
	let w = C.watched(), ks = keys(w), port = filter(step, (c) => c.port)[0]?.port;
	let on = filter(ks, (g) => port != null && index(w[g], port) >= 0);
	let first = on[0] ?? ((w[iptv.watch] != null) ? iptv.watch : ks[0]);
	return [ first, ...filter(ks, (g) => g != first) ];
}

function step_begin() {
	let step = F.steps[F.i], t = now(), Q = querier_out();
	F.step = step;
	F.grps = pick(step);
	F.phase = 'run';
	F.r = null;
	F.exited = F.exit_m = null;
	F.tag = `${t}${F.i}`;
	F.smp = { stop: null, back: null, tx: {}, short: {}, blind: {}, cpus: null };
	F.kbps = filter(tsq.r?.groups ?? [], (g) => g.grp == F.grps[0])[0]?.kbps ?? 0;
	F.w0 = C.watched();
	F.m0 = mono();
	F.t0 = t;
	let grp2 = length(filter(step, (c) => c.id == 'o5')) ? spare() : null;
	push(wins, { id: step_id(step), from: t, to: null });
	if (length(wins) > 30) shift(wins);
	write_atomic(WIN, sprintf('%J', { id: step_id(step), from: t }));
	if (grp2) F.release = C.window(grp2);
	let spec = { tag: F.tag, pid: num(split(fs.readfile('/proc/self/stat') ?? '', ' ')[0], 0), br: vl.bridge, vid: int(C.cfg.iptv.vlan), per_vlan: Q?.per_vlan !== false,
		up: vl.upstream, untagged: !!vl.untagged, grps: F.grps, grp2, kbps: F.kbps, src: F.own ? C.own_ip() : null, cases: step };
	fs.unlink(OUT);
	write_atomic(SPEC, sprintf('%J', spec));
	/* the same interpreter and folder as this collector */
	let cmd = split(rtrim(fs.readfile('/proc/self/cmdline') ?? '', '\0'), '\0'), args = [], me = null;
	for (let i = 1; i < length(cmd) && !me; i++) {
		let m = match(cmd[i], /^(.*)collector\.uc$/);
		if (m) me = `${m[1]}tvfault-run.uc`;
		else push(args, cmd[i]);
	}
	let h = uloop.process(fs.readlink('/proc/self/exe') ?? '/usr/bin/ucode', [ ...args, me ?? '/usr/share/isp-tester/tvfault-run.uc', 'run', SPEC ], getenv(), (code) => step_exit(code));
	F.proc = h;
	if (!h) step_exit(-1);
}

function run_read() {
	let j;
	try { j = json(fs.readfile(OUT) || 'null'); } catch (e) { j = null; }
	if (j?.tag == F?.tag) F.r = j;
}

step_exit = function(code) {
	if (!F) return;
	run_read();
	/* (the ucode of OpenWrt 24.10 and 25.12 says 0 for a killed process, too) */
	if (code == 0 && F.r?.phase != 'done') code = -1;
	F.exited = code;
	F.exit_m = mono();
	F.exit_t = now();
	F.phase = 'back';
	/* killed: what it left is taken back at once, not when its guard wakes up */
	if (fs.stat(UNDO)) F.cleaning = C.restore();
	if (F.release) { F.release(); F.release = null; }
};

/* the freeze the tester logged, with what it says about it */
function logged(from, to) {
	let o = { stalls: [], links: [], speed: [], noans: false, loss: false, load: false, stall_ports: [], by: null, q: null };
	for (let e in C.events()) {
		if (e.ts < from - 1 || e.ts > to || e.host || !e.d?.fault) continue;
		switch (e.type) {
		case 'stream_stall': if (!e.d.zap) { push(o.stalls, { who: e.d.who, up: e.d.up }); if (e.d.ev?.q != null && e.d.ev.q <= 0) o.q ??= -e.d.ev.q; } break;
		case 'stream_dip': push(o.stalls, { who: 'dip', up: 'gone' }); break;
		case 'stream_resume': o.by ??= e.d.by; o.dur ??= e.d.dur; break;
		case 'port_stall': push(o.stall_ports, e.d.port); break;
		case 'igmp_noanswer': case 'igmp_noquery': o.noans = true; break;
		case 'link_down': case 'link_flap': push(o.links, e.d.dev ?? e.src); break;
		case 'speed_change': push(o.speed, e.d.dev ?? e.src); break;
		case 'ts_errors': if (e.lvl != 'info') o.loss = true; break;
		case 'cpu_high': o.load = true; break;
		}
	}
	return o;
}

/* the last freeze nobody brought about, for the comparison */
function last_real() {
	let evs = C.events(), dur = null, by = null;
	for (let i = length(evs) - 1; i >= 0; i--) {
		let e = evs[i];
		if (e.host || e.m || e.area != 'iptv') continue;
		if (e.type == 'stream_resume') { dur = e.d?.dur; by = e.d?.by; }
		else if (e.type == 'stream_stall' && !e.d?.zap && e.d?.who != 'left')
			return { ts: e.ts, q: (e.d?.ev?.q != null && e.d.ev.q <= 0) ? -e.d.ev.q : null, dur, by };
		else if (e.type == 'stream_start' || e.type == 'stream_lost') dur = by = null;
	}
	return null;
}

/* the result of a step */
function step_result() {
	let r = F.r ?? {}, t = now(), L = logged(F.t0, t), s = F.smp, w = C.watched();
	let it = { on: r.on != null ? round(r.on, 1) : null, off: r.off != null ? round(r.off, 1) : null, err: r.err ?? ((F.exited != 0) ? 'failed' : null),
		same: r.same, diff: length(r.diff ?? []) ? r.diff : null, cases: [], ch: chn_name(F.grps[0]) };
	/* nobody watches it any more, but something else: the viewer has switched */
	let zap = !length(filter(F.grps, (g) => w[g] != null)) && length(w) > 0;
	for (let c in F.step) {
		let x = r.cases?.[c.id] ?? {}, g = substr(c.id, 0, 1), o = { id: c.id, p: c.p, port: c.port, ok: !!x.ok, why: x.why };
		let ig = x.igmp, stop = null, back = null, cut = s.stop != null;
		if (g == 'o') {
			cut = !!ig?.cut;
			if (cut) { stop = ig.t0 + ig.cut_ms / 1000.0; back = ig.back_ms != null ? ig.t0 + ig.back_ms / 1000.0 : null; }
			let qs = filter(ig?.q ?? [], (q) => !cut || q <= ig.cut_ms);
			if (cut && length(qs)) o.q = round((ig.cut_ms - qs[length(qs) - 1]) / 1000.0, 1);
			o.asked = length(ig?.q ?? []);
			if (ig?.viewer_left) zap = true;
		}
		else if (c.id == 's1' || c.id == 's2') { if (o.ok) { stop = x.on; back = x.off; } }
		else if (c.id == 'k4') { stop = o.ok ? x.on : null; back = x.back; }
		else if (c.id == 'h1') { if (o.ok) { stop = x.on; back = x.off; } }
		else if (g == 'k' || c.id == 'h2') { stop = s.stop; back = s.back; }
		if (stop != null) { o.stop = round(stop, 1); if (back != null) { o.back = round(back, 1); o.dur = round(max(0, back - stop), 1); } }
		o.gaps = x.n;
		if (o.ok) {
			let other = length(filter(F.step, (y) => y.id != c.id && (match(y.id, /^o/) || index([ 'k1', 'k2', 'k3', 'h2' ], y.id) >= 0))) > 0;
			let v = judge(c, { cut, late: ig != null && ig.own > ig.mr, stalls: L.stalls, ports: [ ...keys(s.short), ...L.stall_ports ], blind: !!s.blind[c.port], noans: L.noans,
				links: L.links, speed: L.speed, loss: L.loss, load: L.load || !!s.load, fed: index(tvport_out()?.active ?? [], c.port) >= 0, up: vl.upstream, zap, other });
			o.v = v.v; o.vw = v.why;
			/* (a hint how much it is like the real thing) */
			if (cut && o.dur != null && (g == 'o' || g == 'k')) {
				let real = last_real(), a = alike({ q: o.q, dur: o.dur, by: L.by }, real);
				if (a) o.like = { ...a, ts: real.ts, dur: real.dur };
			}
		}
		push(it.cases, o);
	}
	push(F.items, it);
}

/* ------------------------------------------------------------- start to end */

function res_load() {
	let j;
	try { j = json(fs.readfile(RES) || 'null'); } catch (e) { j = null; }
	res = (type(j?.list) == 'array') ? slice(filter(j.list, (r) => type(r?.ts) == 'int'), -KEEP) : [];
}
function res_save() {
	fs.mkdir(ETC);
	write_atomic(RES, sprintf('%J', { v: 1, list: res }));
}

/* q = { mode: one | pair | series, cases: [ ... ], own, wan_ok }: null = started,
 * else why not. Every limit is checked here, whatever rpcd let through */
function fault_start(q) {
	let l = map(type(q.cases) == 'array' ? q.cases : [], case_clean), n = length(l);
	if (!n || index(l, null) >= 0 || n > length(IDS)) return 'bad_case';
	if (index([ 'one', 'pair', 'series' ], q.mode) < 0 || (q.mode == 'one' && n != 1) || (q.mode == 'pair' && n != 2)) return 'bad_case';
	for (let i, a in l) for (let b in slice(l, i + 1)) if (a.id == b.id || (q.mode == 'pair' && conflict(a, b))) return 'conflict';
	let sum = 0;
	for (let c in l) sum += case_leaves(c);
	if (sum > LEAVES_MAX) return 'leave_limit';
	let no = not_now();
	if (no) return no;
	/* something of an earlier one is still there: first of all it goes */
	if (fs.stat(UNDO)) { C.restore(); return 'cleaning'; }
	let tg = targets();
	for (let c in l) {
		let x = lacks(c.id, tg), at = CASES[c.id].at;
		if (x) return x.why == 'pkg' ? 'no_pkg' : x.why;
		if (at == 'dec' ? !length(filter(tg.dec, (d) => d.mac == c.mac)) : (at && index(tg[at], c.port) < 0)) return 'bad_port';
		if (c.id == 'h2' && q.wan_ok !== true) return 'wan_ok';
	}
	F = { ts: now(), mode: q.mode, steps: (q.mode == 'pair') ? [ l ] : map(l, (c) => [ c ]), i: 0, items: [], own: q.own === true, grps: [] };
	C.hold(true);
	C.mac(lc(rd(vl.upstream, 'address') ?? '') || null);
	C.log('start', { cases: map(l, (c) => c.id), mode: q.mode });
	step_begin();
	return null;
}

/* the end of it all */
function finish(why) {
	let f = F, n = { right: 0, wrong: 0, missed: 0, hidden: 0, open: 0 };
	F = null;
	for (let w in wins) if (w.to == null) w.to = now();
	fs.unlink(WIN);
	fs.unlink(OUT);
	C.hold(false);
	for (let it in f.items) for (let c in it.cases) if (c.v) n[c.v]++;
	push(res, { ts: f.ts, end: now(), mode: f.mode, ver: versions(), why, items: f.items, left: length(f.steps) - length(f.items) });
	if (length(res) > KEEP) res = slice(res, -KEEP);
	res_save();
	C.log('end', { cases: map(f.items, (it) => join('+', map(it.cases, (c) => c.id))), ...n, none: length(filter(f.items, (it) => !length(filter(it.cases, (c) => c.ok)))), why });
}

function fault_stop() {
	if (!F || F.stopping) return;
	F.stopping = mono();
	if (F.phase == 'run' && F.proc) kill_pids('TERM', [ F.proc.pid() ]);
}

/* once a second */
function fault_tick() {
	if (!F) return;
	run_read();
	sample();
	if (F.phase == 'run') {
		/* it does not end (hung): killed, and what it did is taken back */
		let most = 60 + max(...map(F.step, case_secs));
		if ((F.stopping && mono() - F.stopping > 20) || mono() - F.m0 > most) kill_pids('KILL', [ F.proc.pid() ]);
		return;
	}
	let r = F.r ?? {}, did = length(filter(F.step, (c) => r.cases?.[c.id]?.ok)) > 0, dt = mono() - F.exit_m;
	let need = !did ? 2 : length(filter(F.step, (c) => c.id == 'h2')) ? SETTLE_WAN : SETTLE;
	if (dt < need) return;
	/* the TV is back (what was watched, or what the viewer chose meanwhile) */
	let up = flowing(null) || flowing(F.grps);
	if (!up && dt < BACK_MAX) return;
	step_result();
	for (let w in wins) if (w.to == null) w.to = now();
	if (F.stopping) return finish('stopped');
	if (!up) return finish('no_return');
	/* not the same as before: nothing more is changed on top of it */
	if (r.same === false) return finish('not_same');
	if (F.i + 1 >= length(F.steps)) return finish(null);
	/* nobody watches any more: the rest would be measured on nothing */
	let no = not_now();
	if (no) return finish(no);
	F.i++;
	step_begin();
}

/* did the picture freeze? The user's answer: yes / no / away */
function fault_answer(ts, i, a) {
	for (let r in res)
		if (r.ts == ts && r.items[i] && index([ 'yes', 'no', 'away' ], a) >= 0) {
			r.items[i].seen = a;
			res_save();
			return true;
		}
	return false;
}

/* for the page: what goes on now */
function fault_out() {
	if (!F) return null;
	let r = F.r, on = r?.on, most = max(...map(F.step ?? [ { id: 'o1' } ], case_secs));
	return { what: 'fault', ts: F.ts, mode: F.mode, n: length(F.steps), i: F.i + 1, step: map(F.step, (c) => ({ id: c.id, p: c.p, port: c.port })),
		phase: F.phase == 'back' ? 'back' : r?.phase == 'on' ? 'on' : 'check', stopping: F.stopping ? 1 : null,
		left: (F.phase == 'run' && on) ? max(0, int(on + most - now())) : null,
		pct: (F.phase == 'run') ? (on ? int(min(95, max(0, (now() - on) * 95 / most))) : 1) : 97 };
}

/* the clock was stepped */
function fault_shift(by) {
	for (let w in wins) { w.from += by; if (w.to != null) w.to += by; }
	if (F) for (let k in [ 'ts', 't0', 'exit_t' ]) if (F[k] != null) F[k] += by;
}

/* the collector ends: the run too, it takes everything back by itself */
function fault_exit() {
	if (!F) return;
	if (F.proc) kill_pids('TERM', [ F.proc.pid() ]);
	C.log('end', { cases: map(F.steps, step_id), why: 'restart' });
}

/* the collector starts: what a run cut short has left is taken back; what was
 * logged meanwhile, and its last seconds from now on, are still that */
function fault_boot() {
	let j, left = fs.stat(UNDO) != null;
	try { j = json(fs.readfile(WIN) || 'null'); } catch (e) { j = null; }
	fs.unlink(WIN);
	if (left) C.restore();
	if (type(j?.from) == 'int' && now() - j.from >= 0 && now() - j.from < 1800) push(wins, { id: `${j.id}`, from: j.from, to: now() + 45 });
	return left || j != null;
}

function fault_init(ctx) { C = ctx; res_load(); }

export { peer_ports, fault_init, fault_boot, fault_exit, fault_shift, fault_start, fault_stop, fault_tick, fault_out, fault_info, fault_answer, fault_at, fault_on, fault_snoop };
