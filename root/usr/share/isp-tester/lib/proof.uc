'use strict';

/*
 * luci-app-isp-tester: evidence of where packets are lost (round 33, part C).
 *
 *   captures   isp-tester-tsmon -P keeps the headers of the last 10 s in RAM and
 *              writes them, with the next 10 s, to PCAP when something is lost.
 *              Off unless switched on; here they are only listed and cleared
 *   the copy   a managed switch between the ISP's cable and the router sends a
 *              copy of that line to a free port of this router. A second helper
 *              listens there and the two lists of losses are laid side by side:
 *              only so can be told what was missing before the router
 *
 * That port sees the ISP's network. In the bridge it would join it with the
 * home, so nothing begins until copy_check() finds it out of every bridge and
 * VLAN, without an address and IPv6, and with everything it might send
 * dropped. It is looked at again all the time. Nothing of that is set up here:
 * the page says how, and the tester leaves the port as it is.
 *
 * proof_init(ctx): cfg, emit, in_state(), helper, up(), chn_name(), crc(dev), days()
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { VARDIR, RUNDIR, SYSNET, PROC, IPCMD, BRIDGE, NFT, now, mono, num, absf, valid_dev, write_atomic, cmd_read, kill_pids } from './common.uc';
import { rd, meminfo } from './sysinfo.uc';

const ETC = getenv('ISP_TESTER_ETC') || '/etc/isp-tester';
const PCAP = `${VARDIR}/pcap`, REQ = `${VARDIR}/proof.req`, STATE = `${VARDIR}/proof.json`, COPY = `${VARDIR}/tsmon.copy.json`, KEEP = `${ETC}/proof.json`;
const OUT = getenv('ISP_TESTER_CAPOUT') || '/tmp/isp-tester-capture.pcap';
const RAM_MB = 48;          /* MB free at least: 3 for the helper's ring, 8 for the files, and some to spare */
const CHECK_S = 5;          /* s between two looks at the port */
const SAME_S = 0.3;         /* s between the same loss at two points, by the one clock of this router */
const FRESH_S = 150;        /* s since the last report that still answers the last query */
const AGE_S = 3;            /* s until a loss is over and in both lists */
const WARM_S = 15;
const LIST = 50;

/* M: the measurement that runs. S: kept over a restart */
let C = null, M = null, S = { v: 1, switch: null, last: null }, err = null, wrote = 0, caps = { key: null, list: [] };

function read(f) {
	let j;
	try { j = json(fs.readfile(f) || 'null'); } catch (e) { j = null; }
	return type(j) == 'object' ? j : null;
}
function keep() { fs.mkdir(ETC); write_atomic(KEEP, sprintf('%J', S)); }

/* ----------------------------------------------------------- captures */

/* may the helper keep them? null = yes, else why not */
function cap_no() {
	if (!C.cfg.iptv.capture) return 'off';
	if (!C.cfg.iptv.quality) return 'no_quality';
	let free = meminfo()?.avail;
	return (free != null && free < RAM_MB * 1024) ? 'low_ram' : null;
}
/* the helper's argument (iptv.uc). Decided once: it is not started anew when the
 * memory goes up and down */
let cap_was = null;
function cap_arg() {
	let no = cap_no();
	if (no == 'low_ram' && cap_was) no = null;
	cap_was = !no;
	return no ? null : PCAP;
}
function cap_list() {
	let names = sort(filter(fs.lsdir(PCAP) ?? [], (f) => match(f, /^[0-9]+\.json$/))), key = join(' ', names);
	if (key == caps.key) return caps.list;
	caps.key = key;
	return caps.list = filter(map(names, (f) => {
		let j = read(`${PCAP}/${f}`);
		return j && { id: j.id, ts: int(j.ts), why: j.why, ch: j.grp ? C.chn_name(j.grp) : null, before: j.before, after: j.after, n: j.n, bytes: j.bytes, drops: j.drops, cut: j.cut };
	}), (x) => x);
}

/* ----------------------------------------------------- the copy: safe? */

/* the text of `nft list ruleset netdev` or `tc filter show dev P egress`:
 * is all that this port would send thrown away? Only the plainest form counts: a
 * chain with nothing but its policy, or one filter for every protocol. What
 * else may stand there could let something out */
function blocks(nft, tc, p) {
	for (let t in split(nft ?? '', /(^|\n)table /)) {
		if (match(t, /flags [^\n]*dormant/)) continue;
		for (let c in slice(split(t, /\n[ \t]*chain /), 1)) {
			let m = match(c, /^[^\n]*\{[ \t]*\n[ \t]*type filter hook egress ([^;\n]*);[ \t]*policy drop;[ \t\n]*\}/);
			if (m && length(filter(split(m[1], /[^A-Za-z0-9_.-]+/), (w) => w == p))) return true;
		}
	}
	let f = filter(split(tc ?? '', '\n'), (l) => match(l, /^filter /)), act = filter(split(tc ?? '', '\n'), (l) => match(l, /action order/));
	return length(f) > 0 && length(act) == 1 && match(act[0], /gact action (drop|shot)/) != null &&
		!length(filter(f, (l) => !match(l, /protocol all /) || !match(l, /matchall/) || !match(l, /chain 0( |$)/) || match(l, /pref [0-9]+/)?.[0] != match(f[0], /pref [0-9]+/)?.[0]));
}

/* what speaks against listening on this port, [] = nothing. What cannot be
 * found out does */
function copy_check(p, run) {
	run ??= cmd_read;
	if (!valid_dev(p) || !fs.stat(`${SYSNET}/${p}`)) return [ 'no_port' ];
	let out = [], up = C.up();
	if (p == up || p == C.cfg.wan?.device || index(C.cfg.wan?.device ?? '', `${p}.`) == 0) push(out, 'is_uplink');
	/* with the address of the port to the ISP, all that comes for this router would
	 * be taken in a second time, from the copy */
	let mac = trim(rd(p, 'address') ?? '');
	for (let d in [ up, C.cfg.wan?.device ]) if (mac != '' && valid_dev(d) && trim(rd(d, 'address') ?? '') == mac && index(out, 'same_mac') < 0) push(out, 'same_mac');
	if (fs.lstat(`${SYSNET}/${p}/master`)) push(out, 'in_bridge');
	else if (length(filter(fs.lsdir(`${SYSNET}/${p}`) ?? [], (f) => match(f, /^upper_/)))) push(out, 'has_vlan');
	else if (BRIDGE) {
		let j;
		try { j = json(run(`${BRIDGE} -j vlan show dev ${p} 2>/dev/null`) || '[]'); } catch (e) { j = null; }
		if (type(j) != 'array') push(out, 'unknown');
		else if (length(filter(j, (x) => x?.ifname == p && length(x.vlans)))) push(out, 'has_vlan');
	}
	let v6 = fs.readfile(`${PROC}/sys/net/ipv6/conf/${p}/disable_ipv6`);
	if (v6 != null && trim(v6) != '1') push(out, 'ipv6_on');
	/* (busybox's ip has no -j: its text says the same) */
	let a = IPCMD ? run(`${IPCMD} addr show dev ${p} 2>/dev/null`) : null;
	if (!a) push(out, 'unknown');
	else if (match(a, /\n[ \t]+inet6? /)) push(out, 'has_address');
	if (!blocks(NFT ? run(`${NFT} list ruleset netdev 2>/dev/null`) : null, run(`tc filter show dev ${p} egress 2>/dev/null`), p)) push(out, 'may_send');
	/* (switched off: nothing arrives. Without a cable it is only waiting) */
	if (rd(p, 'carrier') == null) push(out, 'is_down');
	return uniq(out);
}

/* ------------------------------------------------- the copy: comparing */

/* has the stream on the copy begun anew since t? (After a longer pause its counters
 * start over, and no entry tells of the pause.) s.hist: { grp: [ [ mono, mark ] ] },
 * a mark a reading; without one from before t it is not known: yes */
function mark(g) { return `${g.id} ${g.restarts ?? 0}`; }
function began_anew(g, t, s) {
	if (!s.hist) return false;
	let was = null;
	for (let h in s.hist[g.grp] ?? []) if (h[0] <= t) was = h[1];
	return was != mark(g);
}

/*
 * What a loss at the router's own input (e) was on the copy. X = the copy's
 * state, s = { m0, bad: [ [ from, to ] ] times in which the copy cannot be trusted }
 *   before   missing there too: before the switch, so the operator or his cable
 *   between  there it was whole: the cable to the router, its port or driver
 *   unknown  the copy says nothing about that time
 */
function side_of(e, X, s) {
	let a = e.m, b = e.m + e.ms / 1000.0, pause = false;
	if (!X || a < s.m0 + 2 || b > (X.mono ?? 0) - 0.5) return 'unknown';
	for (let x in X.loss ?? []) {
		if (x.grp != e.grp) continue;
		let near = x.m <= b + SAME_S && x.m + x.ms / 1000.0 >= a - SAME_S;
		if (x.k == 'G') { pause ||= near; continue; }
		/* the same number missing: the same packet. Without RTP the time says so */
		if (x.sn >= 0 && e.sn >= 0 ? x.sn == e.sn : near) return 'before';
	}
	/* (a copy that loses packets itself, or was silent then: it proves nothing) */
	for (let w in s.bad) if (a <= w[1] && b >= w[0]) return 'unknown';
	let g = filter(X.groups ?? [], (x) => x.grp == e.grp)[0];
	return (g && !pause && !began_anew(g, a, s) && X.mono - (g.idle ?? 99) > b) ? 'between' : 'unknown';
}

/*
 * A channel that has stopped at the router's input at m0 (monotonic).
 *   between  it goes on on the copy
 *   isp      it stopped there as well, though a decoder's report had gone out
 *   home     ... and none had: at home nobody answered
 */
function stop_of(grp, m0, X, s) {
	if (!X || m0 < s.m0 + 2) return 'unknown';
	for (let w in s.bad) if (m0 <= w[1] && m0 + 5 >= w[0]) return 'unknown';
	let g = filter(X.groups ?? [], (x) => x.grp == grp)[0], rep = null;
	/* it has data now: did it stop as well, and come back? */
	if (g && (X.mono - (g.idle ?? 99)) > m0 + 3 && !began_anew(g, m0 - 1, s) &&
	    !length(filter(X.loss ?? [], (x) => x.grp == grp && x.m <= m0 + 2 && x.m + x.ms / 1000.0 >= m0 - 1))) return 'between';
	/* only the way to the router is copied: nothing is known of the reports */
	if (!s.both) return 'unknown';
	let ofs = (X.tsw ?? X.ts) - X.mono;
	for (let e in X.jrn ?? []) if (e.k == 'R' && e.grp == grp && e.w - ofs <= m0 + 1) rep = e.w - ofs;
	if (rep != null && m0 - rep <= FRESH_S) return 'isp';
	/* "none" takes somebody who has listened for long enough */
	return m0 - s.m0 >= FRESH_S ? 'home' : 'unknown';
}

/* one sentence for all of it: the most frequent side, when it is clearly that */
function copy_sum(n) {
	let known = 0, best = null;
	for (let k in [ 'before', 'between', 'router', 'home', 'isp' ]) { let v = n[k] ?? 0; known += v; if (v > (best ? n[best] : 0)) best = k; }
	if (!known) return null;
	return { best: n[best] * 10 >= known * 8 ? best : 'mixed', known, few: known < 5 ? 1 : null };
}

/* ------------------------------------------------ the copy: measuring */

function copy_end(why) {
	if (!M) return;
	if (M.h) kill_pids('TERM', [ M.h.pid() ]);
	fs.unlink(COPY);
	S.last = { ts: M.ts, to: now(), port: M.port, n: M.n, sum: copy_sum(M.n), list: slice(M.list, -20), both: M.both ? 1 : 0, lost_copy: M.lost_copy, end: why };
	M = null;
	keep();
	if (why != 'stopped') err = { code: why, ts: now() };
	C.emit('info', 'iptv', 'copy', 'copy_test', { op: 'end', why, sum: S.last.sum?.best });
}

function copy_start(p) {
	if (M) return 'busy';
	if (!C.helper) return 'no_helper';
	if (!C.cfg.iptv.quality || !C.cfg.iptv.vlan) return 'no_quality';
	let no = copy_check(p);
	if (length(no)) return no[0];
	let vid = int(C.cfg.iptv.vlan), run = C.spawn ?? uloop.process, h, me = { port: p };
	fs.unlink(COPY);
	/* (-u: some switches take the tag off the copy) */
	h = run(C.helper, [ '-i', p, '-v', `${vid}`, '-u', '-m', '-M', '-Q', '-g', '500', '-o', COPY ], getenv(), (code) => { if (M === me) me.gone = code; });
	if (!h) return 'failed';
	M = me;
	for (let k, v in { h, ts: now(), m0: mono(), n: {}, list: [], hist: {}, ch: rd(p, 'carrier_changes'), bad: [], seen: {}, seen_x: {}, both: false, up_n: 0, lost_copy: 0, tx: num(rd(p, 'statistics/tx_packets'), 0), stops: [], ck: mono(), cnt: C.crc(p) }) M[k] = v;
	err = null;
	C.emit('info', 'iptv', 'copy', 'copy_test', { op: 'start' });
	return null;
}

function found(res, k, e) {
	M.n[res] = (M.n[res] ?? 0) + 1;
	push(M.list, { ts: int(e.w ?? now()), k, res, ch: C.chn_name(e.grp), n: e.rtp || e.n || null, rtp: e.rtp ? 1 : null });
	M.list = slice(M.list, -LIST);
}

function copy_tick() {
	let t = mono(), X = read(COPY), I = C.in_state();
	if (M.gone != null) { copy_end('helper_failed'); return; }
	if (t - M.ck >= CHECK_S) {
		M.ck = t;
		let no = copy_check(M.port);
		/* (out of the cable for a moment is no danger) */
		if (length(filter(no, (c) => c != 'is_down'))) { copy_end(no[0]); return; }
		if (num(rd(M.port, 'statistics/tx_packets'), 0) > M.tx) { copy_end('has_sent'); return; }
	}
	if (!X || type(X.groups) != 'array') return;
	M.X = X;
	/* frames lost on the way to this port or in the helper: the copy proves nothing then */
	let c = C.crc(M.port), dr = X.drops ?? 0;
	if ((M.dr != null && dr > M.dr) || (c != null && M.cnt != null && c > M.cnt)) { push(M.bad, [ (M.last ?? t) - 1, X.mono ?? t ]); if (length(M.bad) > 50) shift(M.bad); }
	/* without a cable, too */
	let ch = rd(M.port, 'carrier_changes');
	if (trim(rd(M.port, 'carrier') ?? '') != '1' || ch != M.ch) { push(M.bad, [ (M.last ?? t) - 2, (X.mono ?? t) + 2 ]); if (length(M.bad) > 50) shift(M.bad); }
	M.ch = ch;
	M.dr = dr; M.cnt = c ?? M.cnt; M.last = X.mono ?? t;
	/* both ways? A report that goes out by the router's port has to be on the copy */
	if (length(filter(X.jrn ?? [], (e) => e.k == 'R'))) M.both = true;
	M.on = length(filter(X.groups, (g) => (g.idle ?? 9) < 2)) ? 'seen' : t - M.m0 > WARM_S && length(filter(I?.groups ?? [], (g) => (g.idle ?? 9) < 2)) ? 'nodata' : null;
	for (let l in [ M.seen, M.seen_x ]) for (let k in keys(l)) if (l[k] < t - 300) delete l[k];
	/* losses of the copy alone: made by the copying */
	for (let x in X.loss ?? []) {
		if (x.k != 'L' || M.seen_x[x.s] || x.o || (X.mono ?? 0) - (x.m + x.ms / 1000.0) < AGE_S) continue;
		M.seen_x[x.s] = t;
		if (x.m < M.m0 + 2 || !I || side_of(x, I, { m0: M.m0, bad: [] }) != 'between') continue;
		M.lost_copy++;
		push(M.bad, [ x.m - 1, x.m + x.ms / 1000.0 + 1 ]);
	}
	for (let e in I?.loss ?? []) {
		if (e.k != 'L' || M.seen[`${I.pid} ${e.s}`] || e.o || (I.mono ?? 0) - (e.m + e.ms / 1000.0) < AGE_S) continue;
		M.seen[`${I.pid} ${e.s}`] = t;
		if (e.m < M.m0 + 2) continue;
		found(side_of(e, X, M), 'loss', e);
	}
	/* (looked at too early, a channel that goes on there would not show it) */
	M.stops = filter(M.stops, (st) => {
		if ((X.mono ?? 0) < st.m + 6 && t - st.m < 60) return true;
		found(stop_of(st.grp, st.m, X, M), 'stop', st);
		return false;
	});
	for (let g in X.groups) {
		let l = M.hist[g.grp] ??= [], m = mark(g);
		if (!length(l) || l[length(l) - 1][1] != m) push(l, [ X.mono - (g.idle ?? 0), m ]);
		if (length(l) > 20) shift(l);
	}
}

/* every entry of the timeline (collector.uc) */
function proof_event(e) {
	if (e.host || e.m) return;
	if (e.type == 'user_mark' && C.ask) C.ask();
	if (!M) return;
	if (e.type == 'stream_stall' && e.d?.who != 'left') {
		let I = C.in_state(), g = e.d?.grp ?? filter(I?.groups ?? [], (x) => (x.idle ?? 0) >= 2)[0]?.grp;
		if (g) push(M.stops, { grp: g, m: mono() - (now() - e.ts), w: e.ts });
	}
	/* whole at the input, missing where it goes out to a decoder (outwatch.uc) */
	else if (e.type == 'out_loss') found('router', 'loss', { grp: e.d?.grp, n: e.d?.n, rtp: e.d?.rtp, w: e.ts });
}

/* ------------------------------------------------------------ the rest */

function requests() {
	let work = `${REQ}.work`;
	if (!fs.stat(REQ) || !fs.rename(REQ, work)) return;
	let data = fs.readfile(work) ?? '';
	fs.unlink(work);
	for (let line in split(trim(data), '\n')) {
		let r;
		try { r = json(line); } catch (e) { continue; }
		if (type(r) != 'object' || absf(now() - (r.ts ?? 0)) > 60) continue;
		if (r.op == 'start') { let e = copy_start(r.port); if (e) err = { code: e, ts: now() }; }
		else if (r.op == 'stop') copy_end('stopped');
		/* the switch is in the line now, without a copy yet: what does it change by itself? */
		else if (r.op == 'switch') { S.switch = r.on ? now() : null; keep(); }
		else if (r.op == 'check') M == null && (S.check = { port: r.port, ts: now(), no: copy_check(r.port) });
	}
	wrote = 0;
}

/* ports a cable can be put into, but the one towards the ISP */
function ports() {
	return sort(filter(fs.lsdir(SYSNET) ?? [], (d) => valid_dev(d) && d != C.up() && fs.stat(`${SYSNET}/${d}/device`) && !fs.stat(`${SYSNET}/${d}/phy80211`) && !fs.stat(`${SYSNET}/${d}/wireless`) && !fs.stat(`${SYSNET}/${d}/dsa`)));
}

function proof_out() {
	return { v: 1, ts: now(), err, ports: ports(),
		capture: { on: C.cfg.iptv.capture ? 1 : 0, no: cap_no(), run: C.in_state()?.cap ?? null, list: cap_list() },
		copy: { switch: S.switch, days: S.switch ? C.days(S.switch) : null, last: S.last, check: S.check ?? null,
			run: M ? { ts: M.ts, port: M.port, on: M.on ?? null, both: M.both ? 1 : 0, n: M.n, sum: copy_sum(M.n), lost_copy: M.lost_copy, list: M.list,
				slow: num(rd(M.port, 'speed'), 0) > 0 && num(rd(M.port, 'speed'), 0) < num(rd(C.up() ?? '', 'speed'), 0) ? 1 : 0 } : null } };
}

function proof_tick() {
	requests();
	if (M) copy_tick();
	/* the file made for a download (rpcd) */
	let st = fs.stat(OUT);
	if (st && now() - st.mtime > 600) fs.unlink(OUT);
	let t = mono();
	if (t - wrote >= 10 || (M && t - wrote >= 5)) { wrote = t; write_atomic(STATE, sprintf('%J', proof_out())); }
}

function proof_init(ctx) {
	C = ctx;
	let j = read(KEEP);
	if (j?.v == 1) S = { v: 1, switch: type(j.switch) == 'int' ? j.switch : null, last: type(j.last) == 'object' ? j.last : null };
}
function proof_shift(by) { if (M) M.ts += by; }
function proof_exit() { copy_end('restart'); }

export { proof_init, proof_tick, proof_event, proof_out, proof_shift, proof_exit, cap_arg, cap_no, copy_check, blocks, side_of, stop_of, copy_sum, PCAP };
