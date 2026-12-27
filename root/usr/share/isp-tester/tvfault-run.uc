#!/usr/bin/ucode
'use strict';

/*
 * luci-app-isp-tester: brings about a failure by hand and takes it back.
 * A process of its own, started by the collector (lib/tvfault.uc):
 *   tvfault-run.uc run SPEC.json    one step: one case, or two at once
 *   tvfault-run.uc restore [TAG]    take back what a run that was killed left
 *   tvfault-run.uc guard TAG SECS   the same, SECS later, if TAG is still there
 *
 * Whatever is changed is noted in UNDO first, with its value before. It is
 * taken back at the end, at SIGTERM and when the collector is gone; when
 * this process is killed, by the guard it has started, and by the collector's
 * next start. The nft rules time out by themselves on top of that. Nothing is
 * written to UCI or flash: a restart of the router takes everything back too.
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { VARDIR, SYSNET, PROC, NFT, IPCMD, BRIDGE, ETHTOOL, find_bin, now, mono, num, valid_dev, valid_group, valid_ip, write_atomic, kill_pids, is_collector } from './lib/common.uc';
import { TAB, case_clean, case_secs, conflict, fault_nft, nft_counts, netem_args, ethtool_parse } from './lib/tvfcase.uc';

const IGMPT = find_bin('ISP_TESTER_IGMP', [ '/usr/sbin/isp-tester-igmp' ]);
const TC = find_bin('ISP_TESTER_TC', [ '/sbin/tc', '/usr/sbin/tc', '/usr/bin/tc' ]);
const UNDO = `${VARDIR}/tvfault.undo`, OUT = `${VARDIR}/tvfault.run`, IGMP_OUT = `${VARDIR}/tvfault.igmp`, STAMP = `${VARDIR}/tvtest.stamp`;
const CHECK_S = 2.5;        /* s the counters are watched before anything is blocked */
const SLACK = 20;           /* s after the planned end until the guard steps in */

/* this process's number (/proc/self is the one that reads it) */
function getpid() { return int(split(fs.readfile('/proc/self/stat') ?? '0', ' ')[0]); }

/* every word is checked or made here; quoted all the same */
function sh(args, more) {
	return system(join(' ', map(args, (a) => `'${replace(`${a}`, /'/g, '')}'`)) + ` ${more ?? ''} >/dev/null 2>&1`);
}
/* the output of a command, by way of a file: a child that ends while a pipe is
 * read interrupts the read (uloop's SIGCHLD handler has no SA_RESTART), and
 * ucode takes that for the end - a counter "stood still" that did not */
function cmd_text(args) {
	let f = `${VARDIR}/tvfault.tmp.${getpid()}`;
	system(join(' ', map(args, (a) => `'${replace(`${a}`, /'/g, '')}'`)) + ` >${f} 2>/dev/null`);
	let t = fs.readfile(f);
	fs.unlink(f);
	return t;
}
function cmd_json(args) {
	try { return json(cmd_text(args) || 'null'); } catch (e) { return null; }
}
function nft(text) {
	let p = NFT ? fs.popen(`${NFT} -f - >/dev/null 2>&1`, 'w') : null;
	if (!p) return false;
	p.write(text);
	return p.close() == 0;
}
function rd(dev, f) { let t = fs.readfile(`${SYSNET}/${dev}/${f}`); return t != null ? trim(t) : null; }
function wall() { let c = clock(); return c[0] + c[1] / 1e9; }

/* ------------------------------------------------- the state of the router */

/* per-VLAN options: of the bridge (dev = null) or of a port */
function vlan_opts(br, vid, dev) {
	for (let e in (cmd_json(dev ? [ BRIDGE, '-j', '-d', 'vlan', 'show', 'dev', dev ] : [ BRIDGE, '-j', '-d', 'vlan', 'global', 'show', 'dev', br ]) ?? []))
		for (let v in (e?.vlans ?? [])) {
			let lo = int(v.vlan ?? v.vid), hi = int(v.vlanEnd ?? lo);
			if (vid >= lo && vid <= hi) return v;
		}
	return null;
}
function snoop_read(u) {
	return u.per_vlan ? vlan_opts(u.br, u.vid)?.mcast_snooping : num(fs.readfile(`${SYSNET}/${u.br}/bridge/multicast_snooping`), null);
}
function snoop_set(u, v) {
	if (u.per_vlan) return sh([ BRIDGE, 'vlan', 'global', 'set', 'vid', u.vid, 'dev', u.br, 'mcast_snooping', v ]) == 0;
	return fs.writefile(`${SYSNET}/${u.br}/bridge/multicast_snooping`, `${v}`) != null;
}
function mdb_has(u, grp) {
	let other = [], has = false;
	for (let b in (cmd_json([ BRIDGE, '-j', 'mdb', 'show', 'dev', u.br ]) ?? []))
		for (let e in (b?.mdb ?? [])) {
			if (e.port != u.dev || !valid_group(e.grp) || (e.vid ?? 0) != u.vid) continue;
			if (e.grp == grp) has = true;
			else push(other, e.grp);
		}
	return { has, other };
}
/* the root queue; one the kernel has put there by itself has the handle 0: */
function qdisc_root(dev) {
	let m = match(cmd_text([ TC, 'qdisc', 'show', 'dev', dev ]) ?? '', /(^|\n)qdisc ([a-z_0-9]+) ([0-9a-f]+): root[^\n]*/);
	return m ? { kind: m[2], own: m[3] != '0' } : null;
}

/* what must be the same afterwards as before, as text */
function snapshot(S, cases) {
	let o = {}, ports = [ S.up ];
	for (let c in cases) if (c.port && index(ports, c.port) < 0) push(ports, c.port);
	if (BRIDGE && S.br) {
		o.snoop = snoop_read(S);
		for (let p in ports) o[`router ${p}`] = vlan_opts(S.br, S.vid, p)?.mcast_router;
	}
	if (TC) for (let p in ports) o[`queue ${p}`] = qdisc_root(p);
	/* (the "up" switch, not the carrier: a link needs seconds to come back) */
	for (let p in ports) o[`flags ${p}`] = (hex(replace(rd(p, 'flags') ?? '0', /^0x/, '')) & 1);
	if (ETHTOOL) for (let c in cases) if (c.id == 'h3') o[`link ${c.port}`] = ethtool_parse(cmd_text([ ETHTOOL, c.port ]))?.text;
	o.nft = NFT ? sh([ NFT, 'list', 'table', 'bridge', TAB ]) == 0 : false;
	return o;
}

/* --------------------------------------------------------------- taking back */

let undo = { tag: null, pid: null, steps: [] };
function undo_add(u) {
	push(undo.steps, u);
	return write_atomic(UNDO, sprintf('%J', undo));
}

/* one step back. Done twice, it does no harm */
function undo_one(u) {
	switch (u.k) {
	case 'nft': if (NFT) sh([ NFT, 'delete', 'table', 'bridge', TAB ]); break;
	case 'kill': {
		/* (a number may be another process by now) */
		let l = filter(u.pids, (p) => index(fs.readfile(`/proc/${p}/cmdline`) ?? '', u.word) >= 0);
		kill_pids(u.sig ?? 'KILL', l);
		break;
	}
	case 'snoop': if (snoop_read(u) !== u.was) snoop_set(u, u.was); break;
	case 'router': if (u.was != null && vlan_opts(u.br, u.vid, u.dev)?.mcast_router !== u.was) sh([ BRIDGE, 'vlan', 'set', 'vid', u.vid, 'dev', u.dev, 'mcast_router', u.was ]); break;
	case 'mdb': {
		/* back by itself with the decoder's next report; another channel on the
		 * port that was not there before: the viewer has switched */
		let x = mdb_has(u, u.grp);
		if (!x.has && !length(filter(x.other, (g) => index(u.had, g) < 0)))
			sh([ BRIDGE, 'mdb', 'add', 'dev', u.br, 'port', u.dev, 'grp', u.grp, 'temp', ...(u.vid ? [ 'vid', u.vid ] : []) ]);
		break;
	}
	case 'queue': if (qdisc_root(u.dev)?.own) sh([ TC, 'qdisc', 'del', 'dev', u.dev, 'root' ]); break;
	case 'link': sh([ IPCMD, 'link', 'set', 'dev', u.dev, 'up' ]); break;
	case 'speed':
		if (u.auto) sh([ ETHTOOL, '-s', u.dev, 'autoneg', 'on', 'advertise', sprintf('0x%x', u.adv) ]);
		else sh([ ETHTOOL, '-s', u.dev, 'autoneg', 'off', 'speed', u.speed, 'duplex', u.duplex ]);
		break;
	/* the watched channel asked for again if it does not flow */
	case 'chan': if (IGMPT) sh([ IGMPT, ...u.args, '-R', '-S', STAMP ]); break;
	}
}

/* (the nft table first of all: with the decoders' answers still kept back the
 * channel would be lost again) */
function undo_all(list) {
	for (let u in list) if (u.k == 'nft') undo_one(u);
	for (let i = length(list) - 1; i >= 0; i--) if (list[i].k != 'nft') undo_one(list[i]);
}

function undo_read() {
	let j;
	try { j = json(fs.readfile(UNDO) || 'null'); } catch (e) { j = null; }
	return (type(j?.steps) == 'array') ? j : null;
}

function restore(tag) {
	let j = undo_read();
	if (!j) { fs.unlink(UNDO); return; }
	if (tag != null && j.tag != tag) return;
	/* the run is still there (hung): it must not go on beside this */
	if (j.pid > 1 && index(fs.readfile(`/proc/${j.pid}/cmdline`) ?? '', 'tvfault-run') >= 0) {
		kill_pids('TERM', [ j.pid ]);
		for (let i = 0; i < 60 && fs.stat(`/proc/${j.pid}`); i++) sleep(100);
		if (!fs.stat(UNDO)) return;
		kill_pids('KILL', [ j.pid ]);
		sleep(100);
		j = undo_read() ?? j;
	}
	undo_all(j.steps);
	fs.unlink(UNDO);
	fs.unlink(OUT);
}

/* ------------------------------------------------------------------- a run */

let S = null, cases = [], R = { v: 1, tag: null, pid: null, phase: 'check', cases: {}, on: null, off: null, err: null, same: null };
let ended = false, counts = {};

/* (without what only this process can use) */
const INNER = [ 'h', 'stop', 'poll', 'kid', 'kids', 'gone' ];
function put() {
	let cs = {};
	for (let id, x in R.cases) { cs[id] = { ...x }; for (let k in INNER) delete cs[id][k]; }
	write_atomic(OUT, sprintf('%J', { ...R, cases: cs, upd: wall() }));
}

function nft_read() {
	if (S.table) counts = nft_counts(cmd_json([ NFT, '-j', 'list', 'table', 'bridge', TAB ]));
	return counts;
}
/* on for so many seconds, whatever happens to this process */
function arm(c, val, ms) {
	return nft(`add element bridge ${TAB} ${c.id} { ${val} timeout ${int(ms)}ms }\n`);
}
function disarm(c) { if (S.table) nft(`flush set bridge ${TAB} ${c.id}\n`); }

let finish = null;

function case_end(c, x, why) {
	if (x.off != null) return;
	x.off = wall();
	if (why) x.why = why;
	if (x.stop) x.stop();
	let n = nft_read();
	x.seen = n[`seen_${c.id}`]; x.hit = n[`hit_${c.id}`];
	/* did it happen at all? The rule must have had something to act on */
	if (x.ok == null) {
		if (index([ 's1', 's2', 's3', 's4', 's7' ], c.id) >= 0) x.ok = x.hit > 0;
		else if (index([ 'k1', 'k2', 'k3' ], c.id) >= 0) { x.ok = x.hit > 0; if (!x.ok) x.why ??= 'no_msg'; }
		else if (c.id == 's5' || c.id == 's6') x.ok = x.seen > 0;
		else x.ok = true;
	}
	if (!x.ok) x.why ??= 'bypass';
	put();
	if (!length(filter(cases, (y) => R.cases[y.id].off == null))) finish(null);
}

/* isp-tester-igmp does the ISP's cases; what it measured goes along */
function igmp_run(c, x) {
	let what = c.id + (c.p != null ? `:${c.p}` : ''), args = [ ...S.igmp, ...(c.id == 'o5' ? [ '-G', S.grp2 ] : []) ];
	fs.unlink(IGMP_OUT);
	/* (o5 killed: the second channel is left, the leave does it by itself) */
	undo_add({ k: 'chan', args: S.igmp });
	x.h = uloop.process(IGMPT, [ ...args, '-F', what, '-o', IGMP_OUT, '-S', STAMP ], getenv(), (code) => {
		let j;
		try { j = json(fs.readfile(IGMP_OUT) || 'null'); } catch (e) { j = null; }
		/* (the ucode of OpenWrt 24.10 and 25.12 says 0 for a killed process, too) */
		if (code == 0 && index([ 'done', 'aborted' ], j?.state) < 0) code = -1;
		x.code = code;
		x.igmp = j?.fault;
		x.leaves = j?.leaves;
		x.kid = null;
		if (code < 0 || code > 8) {
			sh([ IGMPT, ...S.igmp, '-R', '-S', STAMP ]);
			if (c.id == 'o5') sh([ IGMPT, '-i', S.up, '-v', S.vid, '-g', S.grp2, '-L', '-S', STAMP ]);
		}
		/* the ISP did not ask: nothing of what was wanted happened */
		x.ok = (code == 0) && (c.id == 'o5' || length(j?.fault?.q) > 0 || !!j?.fault?.cut);
		if (!x.ok) x.why = (code == 0) ? 'no_ask' : j?.reason ?? 'failed';
		case_end(c, x);
	});
	x.kid = x.h?.pid();
	if (!x.h) case_end(c, x, 'no_tool');
}

let start = {
	o: igmp_run,
	k1: (c) => arm(c, c.mac, (c.p + 5) * 1000),
	k2: (c) => arm(c, `"${S.up}"`, (c.p + 5) * 1000),
	k3: (c) => arm(c, `"${S.up}"`, (c.p + 5) * 1000),
	k4: (c, x) => {
		let gone = 0;
		for (let g in S.grps) {
			let was = mdb_has({ br: S.br, vid: S.vid, dev: c.port }, g);
			if (!was.has) continue;
			undo_add({ k: 'mdb', br: S.br, vid: S.vid, dev: c.port, grp: g, had: [ g, ...was.other ] });
			/* (a report of the decoder may bring it back the same moment) */
			if (sh([ BRIDGE, 'mdb', 'del', 'dev', S.br, 'port', c.port, 'grp', g, ...(S.vid ? [ 'vid', S.vid ] : []) ]) == 0) { gone++; push(x.gone ??= [], g); }
		}
		if (!gone) return false;
		x.poll = () => {
			if (length(filter(x.gone, (g) => !mdb_has({ br: S.br, vid: S.vid, dev: c.port }, g).has))) return;
			x.back = wall();
			delete x.gone;
			case_end(c, x);
		};
		x.stop = () => { delete x.gone; };
		return true;
	},
	k5: (c, x) => {
		let was = snoop_read(S);
		if (was !== 1) { x.why = 'snoop_off'; return false; }
		undo_add({ k: 'snoop', br: S.br, vid: S.vid, per_vlan: S.per_vlan, was });
		x.stop = () => snoop_set(S, was);
		return snoop_set(S, 0) && snoop_read(S) === 0;
	},
	s1: (c) => arm(c, `"${c.port}"`, c.p * 1000),
	s3: (c) => arm(c, `"${c.port}"`, 30000),
	/* a gap every 10 s, the first one after 2 s */
	s4: (c, x) => {
		let gap = null;
		gap = () => {
			if (x.off != null) return;
			arm(c, `"${c.port}"`, c.p);
			x.n = (x.n ?? 0) + 1;
			uloop.timer(10000, gap);
		};
		uloop.timer(2000, gap);
		return true;
	},
	s5: (c, x) => {
		let q = qdisc_root(c.port);
		/* (SQM or a queue set by hand could not be put back as it was) */
		if (!q || q.own) { x.why = 'queue_used'; return false; }
		undo_add({ k: 'queue', dev: c.port });
		x.stop = () => sh([ TC, 'qdisc', 'del', 'dev', c.port, 'root' ]);
		if (sh([ TC, 'qdisc', 'replace', 'dev', c.port, 'root', 'netem' ], netem_args(c)) != 0) { x.why = 'no_netem'; return false; }
		return true;
	},
	h1: (c, x) => {
		let dev = c.port ?? S.up, was = vlan_opts(S.br, S.vid, dev)?.mcast_router;
		if (was != null) undo_add({ k: 'router', br: S.br, vid: S.vid, dev, was });
		undo_add({ k: 'link', dev });
		x.stop = () => sh([ IPCMD, 'link', 'set', 'dev', dev, 'up' ]);
		return sh([ IPCMD, 'link', 'set', 'dev', dev, 'down' ]) == 0 && !(hex(replace(rd(dev, 'flags') ?? '0', /^0x/, '')) & 1);
	},
	h3: (c, x) => {
		let was = ethtool_parse(cmd_text([ ETHTOOL, c.port ]));
		if (!was) { x.why = 'driver'; return false; }
		let u = { k: 'speed', dev: c.port, auto: was.auto, adv: was.adv, speed: was.speed, duplex: was.duplex };
		undo_add(u);
		x.stop = () => undo_one(u);
		if (sh([ ETHTOOL, '-s', c.port, 'autoneg', 'on', 'advertise', '0x008' ]) != 0) { x.why = 'driver'; return false; }
		x.ok = false; x.why = 'driver';
		x.poll = () => { if (num(rd(c.port, 'speed'), 0) == 100) { x.ok = true; delete x.why; } };
		return true;
	},
	h4: (c, x) => {
		let n = 0, pids = [];
		for (let l in split(fs.readfile('/proc/stat') ?? '', '\n')) if (match(l, /^cpu[0-9]/)) n++;
		x.kids = [];
		for (let i = 0; i < max(1, n); i++) {
			/* (each one ends by itself as well) */
			let h = uloop.process('/usr/bin/awk', [ `BEGIN { e = systime() + ${int(c.p) + 1}; while (systime() < e) x++ }` ], getenv(), () => null);
			if (h) { push(x.kids, h); push(pids, h.pid()); }
		}
		undo_add({ k: 'kill', pids, word: 'systime' });
		x.stop = () => { kill_pids('KILL', pids); delete x.kids; };
		return length(pids) > 0;
	}
};
start.s2 = start.s1;
start.s7 = start.s3;
start.s6 = start.s5;
start.h2 = start.h1;

function go() {
	if (ended) return;
	/* the channel must pass the rules: what the switch chip forwards by itself
	 * no rule can disturb. Said so, not called "OK" */
	let n = nft_read();
	for (let c in cases)
		if (substr(c.id, 0, 1) == 's' && !(n[`seen_${c.id}`] > 0)) { R.cases[c.id].why = 'bypass'; R.err = 'bypass'; }
	if (R.err) return finish(R.err);
	R.phase = 'on';
	R.on = wall();
	for (let c in cases) {
		let x = R.cases[c.id], g = substr(c.id, 0, 1);
		x.on = wall();
		if (g == 'o') {
			/* the decoders' answers are kept back until the helper has ended */
			if (c.id == 'o3' || c.id == 'o4') { arm(c, `"${S.up}"`, (case_secs(c) + 5) * 1000); x.stop = () => disarm(c); }
			if (c.id == 'o5') arm(c, S.grp2, (case_secs(c) + 20) * 1000);
			start.o(c, x);
			continue;
		}
		if (!start[c.id](c, x)) { x.ok = false; case_end(c, x, x.why ?? 'failed'); continue; }
		if (index([ 'k1', 'k2', 'k3', 's1', 's2', 's3', 's7' ], c.id) >= 0) x.stop ??= () => disarm(c);
		uloop.timer(int(case_secs(c) * 1000), () => case_end(c, x));
	}
	put();
}

function each_second() {
	if (ended) return;
	/* the collector is gone: whoever wanted this does not measure any more */
	if (!is_collector(fs.readfile(`/proc/${S.pid}/cmdline`))) return finish('collector');
	nft_read();
	for (let c in cases) {
		let x = R.cases[c.id];
		if (x.on == null || x.off != null) continue;
		if (x.poll) x.poll();
		x.seen = counts[`seen_${c.id}`]; x.hit = counts[`hit_${c.id}`];
	}
	if (!ended) put();
	uloop.timer(1000, each_second);
}

/* everything back, compared with before, the result written */
finish = function(err) {
	if (ended) return;
	ended = true;
	if (err) R.err = err;
	let kids = [];
	for (let c in cases) {
		let x = R.cases[c.id];
		if (x.kid) push(kids, x.kid);
		if (x.on != null && x.off == null) { x.off = wall(); x.cutoff = 1; let n = nft_read(); x.seen = n[`seen_${c.id}`]; x.hit = n[`hit_${c.id}`]; x.ok ??= x.hit > 0; }
	}
	/* (isp-tester-igmp asks for the channel itself when it is told to end) */
	if (length(kids)) {
		if (S.table) nft(`flush table bridge ${TAB}\n`);
		kill_pids('TERM', kids);
		for (let i = 0; i < 80 && length(filter(kids, (p) => fs.stat(`/proc/${p}`) && !match(fs.readfile(`/proc/${p}/stat`) ?? '', /\) Z /))); i++) sleep(100);
	}
	R.off = wall();
	undo_all(undo.steps);
	let after = snapshot(S, cases);
	R.diff = filter(keys(S.before), (k) => sprintf('%J', after[k]) != sprintf('%J', S.before[k]));
	R.same = !length(R.diff);
	fs.unlink(UNDO);
	R.phase = 'done';
	put();
	uloop.end();
};

function run(file) {
	try { S = json(fs.readfile(file) || 'null'); } catch (e) { S = null; }
	fs.unlink(file);
	/* checked again: this process is the one that acts */
	cases = map(type(S?.cases) == 'array' ? S.cases : [], case_clean);
	if (!length(cases) || length(cases) > 2 || index(cases, null) >= 0 || (cases[1] && conflict(cases[0], cases[1])) ||
	    !valid_dev(S.up) || !valid_dev(S.br) || !(S.vid >= 1 && S.vid <= 4094) || !length(S.grps ?? []) || length(filter(S.grps, (g) => !valid_group(g))) ||
	    (S.grp2 != null && !valid_group(S.grp2)) || (S.src != null && !valid_ip(S.src)) || length(filter(cases, (c) => c.port == S.up)) || !match(`${S.tag}`, /^[0-9]+$/))
		exit(2);
	if (fs.stat(UNDO)) exit(4);
	S.igmp = [ '-i', S.up, '-v', `${int(S.vid)}`, '-g', S.grps[0], ...(S.src ? [ '-s', S.src ] : []) ];
	for (let c in cases) R.cases[c.id] = {};
	R.tag = undo.tag = S.tag;
	R.pid = undo.pid = getpid();
	S.before = snapshot(S, cases);
	uloop.init();
	/* the guard is there before anything is changed */
	let secs = CHECK_S + SLACK;
	secs += max(...map(cases, case_secs));
	if (!undo_add({ k: 'nft' })) exit(3);
	let me = '/usr/share/isp-tester/tvfault-run.uc', ucode = split(fs.readfile('/proc/self/cmdline') ?? '', '\0');
	for (let i = 0; i < length(ucode); i++) if (match(ucode[i], /tvfault-run\.uc$/)) { me = map(slice(ucode, 0, i + 1), (a) => `'${replace(a, /'/g, '')}'`); break; }
	system(`${type(me) == 'array' ? join(' ', me) : `ucode ${me}`} guard ${S.tag} ${int(secs)} </dev/null >/dev/null 2>&1 &`);
	let text = fault_nft(S, cases);
	S.table = text != null;
	put();
	if (text) {
		nft(`delete table bridge ${TAB}\n`);
		if (!nft(text)) finish('no_nft');
	}
	if (!ended) {
		uloop.timer(text && length(filter(cases, (c) => substr(c.id, 0, 1) == 's')) ? int(CHECK_S * 1000) : 1, go);
		uloop.timer(1000, each_second);
		uloop.run();
		/* SIGTERM / SIGINT end uloop: stopped by the user or the collector */
		if (!ended) finish('stopped');
	}
	uloop.done();
}

switch (ARGV[0]) {
case 'run': run(ARGV[1]); break;
case 'restore': restore(ARGV[1]); break;
case 'guard':
	if (match(ARGV[1] ?? '', /^[0-9]+$/) && +ARGV[2] > 0) {
		/* (in short pieces: over at once when the run has ended in order) */
		for (let end = mono() + +ARGV[2]; mono() < end;) {
			if (undo_read()?.tag != ARGV[1]) exit(0);
			sleep(1000);
		}
		restore(ARGV[1]);
	}
	break;
default:
	warn('usage: tvfault-run.uc run SPEC.json | restore [TAG] | guard TAG SECS\n');
	exit(2);
}
