'use strict';

/*
 * luci-app-isp-tester: one outage from its beginning to its end (round 32).
 * Every tick the other modules are asked what they see (collect), wancause.uc
 * says what it means, and here it becomes an outage with phases: a line that
 * is dead, comes back for the TV and still has no Internet has two causes one
 * after the other. Kinds: down (no target answers), silent (the TV's VLAN
 * alone), lan (the router has Internet, the devices do not), partial (small
 * packets only, IPv6, names).
 * Nothing in the network is changed from here: a few pings and one
 * traceroute are sent, and only once something is wrong.
 *
 * outage_init(ctx): cfg, emit, events(), boot() (the router is starting),
 * tv() { there, bytes, wanted, bad, ch_up, ch_dec, igmp_q, querier }, sys()
 * { ct, mem, cpu, ntp }, own_addrs(), log_since(), busy(), peers(), ask_peer(o),
 * sim() (a fault brought about by hand goes on: it is shown, but kept nowhere)
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { far_pick, VARDIR, SYSNET, PROC, now, mono, num, round, valid_dev, valid_ip, write_atomic, absf, FETCH, cmd_read } from './common.uc';
import { rd, versions, dnsmasq_pids, is_switch_port } from './sysinfo.uc';
import { pq_read } from './portq.uc';
import { up, gp, uplink_init, uplink_port, uplink_sample, uplink_fine, uplink_quiet, uplink_out, uplink_stop, uplink_shift, stray_tick, stray_take, ctl_tick, lanw_tick } from './uplink.uc';
import { lease, lease_init, lease_tick, lease_netifd, lease_sig, lease_out, lease_shift } from './wanlease.uc';
import { lan, lan_init, lan_tick, is_private, lan_shift } from './lanview.uc';
import { state_look, state_reset, fingerprint, changed } from './netstate.uc';
import { journal, journal_init, journal_load, journal_save, journal_put, journal_tick, journal_exit, journal_shift, day_add, hints, same_count, offload_mode } from './journal.uc';
import { path, path_tick } from './path.uc';
import { targets, wansess, wanst, v6s, dns, bloat, target_why } from './wan.uc';
import { cause } from './wancause.uc';

const REQ = `${VARDIR}/outage.req`, SNAPS = `${VARDIR}/snaps`;
const SNAP_KEEP = 5, AGAIN_S = 300, PHASE_S = 30, AFTER_S = 60, USER_S = 900, UNKNOWN_S = 120;
const HERE = replace(sourcepath(0, true) ?? '/usr/share/isp-tester/lib', /\/lib\/?$/, '');

let C = null;
/* O = the outage that goes on, L = the last one */
let O = null, L = null, S = { sig: {}, c: null, ports: {}, crc: [], cc: [], rx: null, tx: null, good: {}, snaps: [], snap: null, probe: {}, res: {}, user: null, n: 0, link_ev: [], lan_ips: [] };
let last_out = null;

/* --------------------------------------------------------- the ports */

/* wired devices with a carrier of their own (not the CPU's port of a switch) */
function wired() {
	let m = mono();
	if (S.wired && m - S.wired_m < 60) return S.wired;
	S.wired_m = m;
	return S.wired = filter(fs.lsdir(SYSNET) ?? [], (d) => valid_dev(d) && fs.stat(`${SYSNET}/${d}/device`) && !fs.stat(`${SYSNET}/${d}/phy80211`) &&
		!fs.stat(`${SYSNET}/${d}/wireless`) && !fs.stat(`${SYSNET}/${d}/dsa`));
}

const FLAP_S = 60;          /* s before an outage in which a flap may be its reason */
const LINK_SETTLE = 15;     /* s after the link changed that say nothing about the cable */
const CRC_PPM = 100;        /* damaged frames in a million; a good cable has none for days */
const CRC_READS = 3;        /* readings in a row in which they grew */
const CRC_MIN = 10;

/*
 * l = [ [ ts, damaged frames, collisions, frames ] ] of the last minutes, since = when
 * the outage began. crc: a bad cable - many of them, again and again, and while it
 * goes on; crc_n / crc_ppm: how many; crc_few: some, which is a note and no reason
 */
function crc_sig(sig, l, since) {
	let w = since != null ? filter(l, (x) => x[0] >= since - 5) : l;
	if (length(w) < 2) { if (since == null) sig.crc = false; return; }
	let a = w[0], b = w[length(w) - 1], run = 0, best = 0;
	let n = max(0, b[1] - a[1]), f = (a[3] != null && b[3] != null) ? max(0, b[3] - a[3]) : null;
	for (let i = 1; i < length(w); i++) { run = w[i][1] > w[i - 1][1] ? run + 1 : 0; best = max(best, run); }
	let ppm = f != null ? int(n * 1000000.0 / max(1, f + n)) : null;
	/* (of how many is not known: only when there are really many) */
	sig.crc = best >= CRC_READS && (ppm == null ? n >= CRC_MIN * 10 : n >= CRC_MIN && ppm >= CRC_PPM);
	if (n > 0) { sig.crc_n = n; sig.crc_ppm = ppm; if (!sig.crc) sig.crc_few = true; }
}

/* frames that came in, by the same counters as the damaged ones. What the switch
 * chip passes on by itself is missing in sysfs: divided by that, a few damaged
 * ones were tens of thousands in a million. The chip gives bytes: at least so
 * many frames, or null */
function frames_of(port, q) {
	if (q.rx_bytes != null) return int(q.rx_bytes / 1500);
	return is_switch_port(port) ? null : num(rd(port, 'statistics/rx_packets'), null);
}

/* a flap is noticed at a reading, so up to this long after the restart it belongs to */
const SCRIPT_S = 15;
/* cron started something at from, and the WAN was restarted at to */
function outage_scripted(from, to) { S.scripted = [ ...(S.scripted ?? []), [ from, to ] ]; }

function port_sig(sig, port, t) {
	let others = null, lost = 0, lrx = 0, nrx = 0;
	for (let d in wired()) {
		let c = rd(d, 'carrier') == '1', p = S.ports[d], rx = num(rd(d, 'statistics/rx_packets'), 0);
		if (p && p.c && !c) p.lost = t;
		if (d != port) {
			if (c) others = true;
			else others ??= false;
			if (c && p?.rx != null) { nrx++; if (rx > p.rx) lrx++; }
		}
		S.ports[d] = { c, rx, lost: p?.lost };
	}
	sig.others_up = others;
	/* (a dumb look at sysfs: on a switch port only what reached the CPU) */
	sig.lan_rx = nrx ? lrx > 0 : null;
	for (let d, p in S.ports) if (p.lost != null && t - p.lost <= 120 && absf(p.lost - (S.ports[port]?.lost ?? -999)) <= 15) lost++;
	sig.links_many = port ? lost >= 2 : null;
	if (!port) return;

	let c = rd(port, 'carrier');
	/* (read from a port that is switched off: an error) */
	sig.link = c != null ? c == '1' : (rd(port, 'operstate') == 'down' ? false : null);
	let cc = num(rd(port, 'carrier_changes'), null);
	if (cc != null) {
		if (!length(S.cc) || S.cc[length(S.cc) - 1][1] != cc) push(S.cc, [ t, cc ]);
		while (length(S.cc) > 1 && t - S.cc[1][0] >= 3600) shift(S.cc);
		sig.flaps_h = int(max(0, cc - S.cc[0][1]) / 2);
		/* just before it began, or since then: only such a flap is its reason. (Not
		 * one the tester made itself, see repair.uc, nor one of a script that restarted
		 * the WAN from cron: it resets the port because the Internet is down) */
		let from = (O?.since ?? t) - FLAP_S, own = S.own_restart;
		S.scripted = filter(S.scripted ?? [], (w) => t - w[1] < 3700);
		let real = filter(slice(S.cc, 1), (x) => !length(filter(S.scripted, (w) => x[0] >= w[0] && x[0] <= w[1] + SCRIPT_S)));
		sig.flap_near = length(filter(real, (x) => x[0] >= from && !(own != null && absf(x[0] - own) <= 40))) > 0;
		if (sig.flaps_h >= 3 && !sig.flap_near && length(real)) sig.flaps_old = true;
	}
	let sp = num(rd(port, 'speed'), -1);
	if (sig.link && sp > 0) {
		sig.speed = sp;
		let u = S.good.speed;
		if (u != null && sp < u) sig.speed_from = u;
		else S.good.speed = sp;
		sig.half = rd(port, 'duplex') == 'half';
	}
	let pr = pq_read(port), q = pr?.c;
	if (q?.crc_rx != null) {
		/* (a link that comes or goes leaves some damaged frames by itself: counted
		 * anew from then on) */
		if (length(S.cc) > 1 && t - S.cc[length(S.cc) - 1][0] < LINK_SETTLE) S.crc = [];
		if (!length(S.crc) || pr.crc_m == null || pr.crc_m != S.crc_m) push(S.crc, [ t, q.crc_rx, q.coll, frames_of(port, q) ]);
		S.crc_m = pr.crc_m;
		while (length(S.crc) > 1 && t - S.crc[0][0] > 300) shift(S.crc);
		crc_sig(sig, S.crc, O?.since);
		if (q.coll != null && S.crc[0][2] != null) sig.coll = q.coll > S.crc[0][2];
	}
}

/* ------------------------------------------------------ what is seen */

function ping_sig(sig) {
	let far = 0, bad = 0, gw = null, loss = false;
	for (let k, t in targets) {
		if (!t.active || t.own || !t.res || t.fam != 4) continue;
		if (t.res.loss > 0 && target_why(t.res) == 'loss') loss = true;
		if (t.label == 'gateway') { gw = t.state != 'fail'; continue; }
		far++;
		if (t.state == 'fail') bad++;
	}
	if (gw != null) sig.gw_ok = gw;
	if (far) {
		/* (the only one there is, and somebody else answers: that server is down) */
		sig.lost = (far == 1 && bad && wanst.down == null) ? (wanst.alone != null ? 'one' : null) : !bad ? 'none' : bad == far ? 'all' : bad == 1 ? 'one' : 'some';
		sig.loss = loss;
	}
	sig.wan_if_up = wansess.up;
	if (wanst.down != null || wansess.up === false) sig.wan_down = true;
	else if (far || gw != null) sig.wan_down = false;
	sig.v4 = sig.wan_down != null ? !sig.wan_down : null;
	if (wanst.v6_down != null) sig.v6 = false;
	else for (let k, t in targets) if (t.active && t.fam == 6 && t.res) sig.v6 = true;
	let b = bloat.last;
	if (b && now() - b.ts < 120) sig.line = b.load >= C.cfg.wan.bloat_load ? 'full' : b.load < 20 ? 'idle' : 'mid';
}

function log_kind(kind, secs) {
	let evs = C.events(), t = now();
	for (let i = length(evs) - 1; i >= 0 && evs[i].ts >= t - secs; i--)
		if (!evs[i].host && evs[i].type == 'log' && evs[i].d?.kind == kind) return true;
	return false;
}

/* the answers of the browser and of the checks started for this outage */
function said(k, secs) {
	let r = S.res[k];
	return (r && mono() - r.m <= secs) ? r : null;
}

function collect(t) {
	let sig = {}, tv = C.tv(), port = up.dev, sy = C.sys();
	port_sig(sig, port, t);
	ping_sig(sig);

	/* the port of the ISP: silent, with what? */
	let q = uplink_quiet(tv.wanted === true);
	/* a quiet night is no silence: somebody answers the router's pings */
	if ((q.st == 'all' || q.st == 'wan') && sig.wan_down === false) {
		/* (a reading that began before the silence says nothing about it) */
		for (let k, x in targets)
			if (x.active && !x.own && x.res && x.res.loss < 100 && x.res.ts - (C.cfg.wan.ping_read_s ?? 30) > q.since) { uplink_fine(); break; }
		q = { st: 'none' };
	}
	sig.silent = sig.link === false ? null : q.st;
	S.quiet = q;
	let d = up.last;
	if (d) {
		sig.wan_rx = q.st == 'all' || q.st == 'wan' ? false : (d.wan != null && up.quiet.wan == null && d.wan > 0) ? true : null;
		if (tv.there) sig.tv = q.st == 'all' || q.st == 'tv' ? false : (d.tv > 0 && up.quiet.tv == null) || (d.tv > 0 && q.st == 'wan') ? true : null;
	}
	let sy_stray = up.stray;
	if ((q.st == 'all' || q.st == 'wan') && sy_stray) sig.stray = sy_stray.heard ? sy_stray.n : null;

	/* the session */
	let proto = wansess.proto;
	sig.proto = (proto == 'dhcp' || proto == 'static') ? proto : match(proto ?? '', /^ppp/) ? 'pppoe' : null;
	for (let k, v in lease_sig()) sig[k] = v;
	if (sig.proto == 'static' || sig.proto == 'pppoe') sig.lease_ok = wansess.up;
	if (sig.proto == 'pppoe') sig.ppp = log_kind('ppp_auth', 600) ? 'auth' : log_kind('ppp_discovery', 600) ? 'noresp' : null;
	let priv = wansess.ip ? is_private(wansess.ip) : null;
	if (priv != null && S.good.priv != null) sig.ip_odd = priv && !S.good.priv;
	sig.tx_timeout = log_kind('nic_timeout', 900) ? true : (C.cfg.logread ? false : null);

	/* the TV */
	for (let k in [ 'igmp_q', 'ch_up', 'ch_dec' ]) if (tv[k] != null) sig[k] = tv[k];
	if (tv.there) { sig.tv_bad = tv.bad; sig.tv_loss = tv.loss; }
	if (S.blink != null && t - S.blink < 600) sig.blink_both = true;

	/* the router's own load and services */
	sig.ct_full = sy.ct; sig.mem_low = sy.mem; sig.cpu_high = sy.cpu; sig.clock_bad = sy.clock_bad;
	if (dns.has_unans && dns.last?.fwd > 0) sig.dns_srv = !dns.bad;
	if (lan.on) { sig.lan_fail = lan.last?.who ?? 'some'; sig.new_ok = lan.last?.ok > 0; }
	else if (lan.last?.ok > 0) { sig.lan_fail = 'no'; sig.new_ok = true; }
	else if (lan.last?.who == 'no') sig.lan_fail = 'no';
	let w = S.strangers ?? [];
	if (S.strangers) sig.rogue_dhcp = length(filter(w, (x) => x.dhcp > 0)) > 0;
	sig.pool_full = S.pool != null && t - S.pool < 900 ? true : null;

	/* answers of the user and of the checks */
	let b = said('browser', USER_S), web = said('web', USER_S), mtu = said('mtu', USER_S), tcp = said('tcp', USER_S);
	if (b && sig.wan_down === false) {
		if (b.ip >= 0) sig.by_ip = !!b.ip;
		if (b.name >= 0) sig.by_name = !!b.name;
		if (!b.ip && index([ null, 'no' ], sig.lan_fail) >= 0) sig.lan_fail = (lan.last?.ok > 0 || lan.last?.who == 'no') ? 'one' : 'some';
	}
	if (web) {
		if (web.web != null) sig.web = web.web;
		sig.by_name ??= web.name;
		sig.by_ip ??= web.ip;
	}
	if (mtu?.ok) sig.mtu_bad = mtu.bad;
	if (tcp) {
		if (tcp.res == 'stall') { sig.old_stall = true; sig.new_ok ??= true; }
		else if (tcp.res == 'ok') sig.old_stall = false;
		else if (tcp.res == 'noconn' && sig.wan_down === false && (lan.last?.ok > 0 || lan.last?.who == 'no')) sig.lan_fail = 'behind';
	}
	if (S.res.ab != null) sig.offload_ab = S.res.ab;

	/* looked at only while something is wrong */
	if (O || S.user_m != null && mono() - S.user_m < USER_S) {
		let l = state_look({ port, br: up.br, vid: up.vid, dev: up.for_dev, ip: wansess.ip, gw: C.cfg.wan.gw, busy: C.busy() });
		for (let k, v in l) sig[k] ??= v;
		if (l.gw_arp === true && sig.gw_ok == null) sig.gw_ok = true;
		/* (the ping of a gateway that does not answer any, but its ARP does) */
		if (l.gw_arp === true && sig.gw_ok === false) sig.gw_ok = true;
		/* (a router may resolve names with something else) */
		if (length(dnsmasq_pids())) sig.dnsmasq = true;
		else if (fs.stat('/usr/sbin/dnsmasq')) sig.dnsmasq = false;
		sig.trace_end = path.end;
	}
	else if (up.vlan_there != null) sig.vlan_there = up.vlan_there;
	if (O) {
		sig.prev = O.prev ?? null;
		/* a lease that ran out because nobody could be asked was good when it
		 * began: its end is a result, not the reason */
		O.lease0 ??= sig.lease_ok;
		if (O.lease0) sig.lease_ok = true;
		for (let k in [ 'loop', 'loop_ref', 'pc', 'outside', 'gw_out_usual' ]) if (O[k] != null) sig[k] = O[k];
		if (journal.now?.loop_ok) sig.loop_ref ??= true;
		if (journal.now?.gw_out) sig.gw_out_usual ??= true;
		sig.rebooted = O.rebooted; sig.rebooted_own = O.rebooted_own;
		if (O.failed) sig.failed = O.failed;
	}
	for (let k in keys(sig)) if (sig[k] == null) delete sig[k];
	return sig;
}

/* ---------------------------------------------------- pictures (A5) */

function snaps_save() { write_atomic(`${SNAPS}/list.json`, sprintf('%J', S.snaps)); }

function snap(why) {
	/* (five are kept: a simulated one would push out a real one) */
	if (S.snap || O?.sim) return null;
	fs.mkdir(VARDIR);
	if (fs.stat(SNAPS)?.type != 'directory') fs.mkdir(SNAPS);
	let id = now(), out = `${SNAPS}/${id}.txt`, spec = `${SNAPS}/spec.json`;
	let hosts = [];
	for (let k, x in targets) if (x.active && !x.own && x.fam == 4 && x.label != 'gateway' && valid_ip(x.host)) push(hosts, x.host);
	write_atomic(spec, sprintf('%J', { why, port: up.dev, dev: C.cfg.wan.device || up.for_dev, br: up.br, gw: C.cfg.wan.gw, iface: C.cfg.wan.interface, hosts: slice(hosts, 0, 2) }));
	let p;
	p = uloop.process('/bin/sh', [ '-c', `exec ucode ${HERE}/outage-snap.uc ${spec} ${out}` ], getenv(), () => {
		if (S.snap != p) return;
		S.snap = null;
		let sz = fs.stat(out)?.size;
		if (!sz) return;
		push(S.snaps, { id, ts: id, why, size: sz });
		while (length(S.snaps) > SNAP_KEEP) fs.unlink(`${SNAPS}/${shift(S.snaps).id}.txt`);
		snaps_save();
	});
	if (!p) return null;
	S.snap = p;
	if (O) push(O.snaps, id);
	return id;
}

/* ------------------------------------------------------ small checks */

function far_host() {
	for (let k, x in targets) if (x.active && !x.own && x.fam == 4 && x.label != 'gateway' && valid_ip(x.host)) return x.host;
	return null;
}

/* more than one, for "does the Internet answer?": one server may be down itself */
function far_hosts() {
	let l = [];
	for (let k, x in targets) if (x.active && !x.own && x.fam == 4 && x.label != 'gateway' && valid_ip(x.host)) push(l, x.host);
	return far_pick(uniq(l), max(2, min(3, length(l))), 4);
}

function probe(kind, args) {
	if (S.probe[kind]) return false;
	let f = `${VARDIR}/probe.${kind}`, p;
	p = uloop.process('/bin/sh', [ '-c', `exec ucode ${HERE}/net-probe.uc ${kind} ${args} >${f} 2>/dev/null` ], getenv(), () => {
		if (S.probe[kind] != p) return;
		S.probe[kind] = null;
		let r;
		try { r = json(fs.readfile(f) || 'null'); } catch (e) { r = null; }
		fs.unlink(f);
		if (type(r) == 'object') S.res[kind] = { ...r, m: mono() };
	});
	if (!p) return false;
	S.probe[kind] = p;
	return true;
}

/* what is asked once the devices have no Internet although the router has */
function check_lan() {
	let h = far_host();
	if (!h) return;
	let mtu = num(rd(up.for_dev ?? '', 'mtu'), 1500);
	probe('mtu', `${h} ${int(mtu)}`);
	probe('web', `${h} 0`);
	/* a real TCP connection through this router can only come from behind it */
	C.ask_peer({ tcp: { id: int(now()), host: h } });
}

/* ----------------------------------------------- phases and the end */

function kind_of(sig) {
	if (sig.wan_down) return 'down';
	if (lan.on) return 'lan';
	if (sig.silent == 'tv') return 'silent';
	if (sig.mtu_bad || sig.v6 === false || sig.old_stall || (sig.by_name === false && sig.by_ip === true)) return 'partial';
	return null;
}

function say_cause(c, more) {
	C.emit('info', 'wan', 'cause', 'outage_cause', { ...(c.main ? { id: c.main.id, g: c.main.g, layer: c.main.layer } : { unknown: 1 }),
		kind: O.kind, phase: length(O.phases), also: map(c.also, (x) => x.id), ...(more ?? {}) });
}

function entry(fin) {
	return { id: O.id, from: O.since, to: O.to ?? null, dur: O.to != null ? O.to - O.since : null, kind: O.kind,
		phases: map(O.phases, (p) => ({ from: p.from, to: p.to, main: p.main })), main: O.main, also: O.also, notes: O.notes, fixed_by: O.fixed_by ?? null,
		tv_same: O.tv_same ? 1 : null, tv: O.tv_same ? 1 : null, renew: O.renew ? 1 : null, load: O.load ? 1 : null, change: O.change ? 1 : null,
		ver: O.ver, fix_s: O.fix_s ?? null, fix_sure: O.fix_sure ?? null, snaps: O.snaps, stray: O.stray, stray_ts: slice(O.stray_ts, -20), pro: O.pro, isp_changed: O.isp_changed ?? null, _run: 1 };
}

/* into the journal, and onto the flash */
function note(save) {
	if (O.sim) return;
	journal_put(entry());
	if (save) journal_save(true);
}

function phase_step(t, c, sig) {
	let p = O.phases[length(O.phases) - 1], key = `${O.kind}|${sig.silent ?? ''}|${sig.link ?? ''}`;
	if (!p) { push(O.phases, p = { from: O.since, to: null, main: null, key }); }
	else if (p.key != key) {
		/* (two looks: the counters and the pings do not change in one second) */
		if (O.next_key == key) {
			if (sig.silent == null || !p.main) p.key = key;
			else {
				p.to = O.next_t;
				O.prev = p.main?.id ?? O.prev;
				push(O.phases, p = { from: O.next_t, to: null, main: null, key });
				O.said = null;
			}
			O.next_key = null;
		}
		else { O.next_key = key; O.next_t = t; return; }
	}
	else O.next_key = null;

	let id = c.main ? `${c.main.id}${c.main.g}` : c.unknown ? '?' : null;
	if (id == null) return;
	if (id != O.cand) { O.cand = id; O.cand_m = mono(); }
	/* shown at once, written down when it has stayed the same for a while */
	if (!c.main && p.main) {
		/* the line is back and the pings are read half a minute later: that tail
		 * is no unknown fault after the known one */
		O.unknown_m ??= mono();
		if (mono() - O.unknown_m < UNKNOWN_S) return;
	}
	else O.unknown_m = null;
	if (c.main) O.good_sig = sig;
	O.main = c.main; O.also = c.also; O.notes = c.notes; O.unknown = c.unknown;
	O.pro = c.pro; O.con = c.con; O.miss = c.miss;
	p.main = c.main ? { id: c.main.id, g: c.main.g, layer: c.main.layer } : null;
	if (id != O.said && mono() - O.cand_m >= PHASE_S) {
		O.said = id;
		say_cause(c);
		note(O.kind != 'partial');
	}
}

function open_outage(kind, sig, t) {
	let since = t;
	if (kind == 'down') since = min(wanst.down ?? t, wansess.up === false ? wansess.since : t);
	/* the silence began before the pings were judged */
	if (kind == 'down' && S.quiet?.since != null && S.quiet.since < since && since - S.quiet.since < 900) since = S.quiet.since;
	if (kind == 'lan') since = lan.since;
	if (kind == 'silent') since = S.quiet?.since ?? t;
	let upt = C.uptime();
	O = { id: since, since, kind, phases: [], snaps: [], snap_m: mono(), fp: S.fp, ver: C.ver(), stray: null, stray_ts: [],
		rebooted: upt != null && since - (t - upt) < 600, load: sig.line == 'full',
		renew: lease.renewed != null && absf(since - lease.renewed) < 600, change: length(filter(journal.chg, (x) => x.ts > since - 86400 && x.ts <= since)) > 0 };
	/* the run before was in the middle of it: one outage, not two */
	let was = S.resume;
	S.resume = null;
	if (was && kind != 'partial' && since - was.from < 86400 && !length(filter(C.events(), (e) => e.type == 'wan_up' && !e.host && e.ts > was.from))) {
		O.id = was.id; O.since = was.from;
		O.phases = map(was.phases ?? [], (p) => ({ ...p }));
		for (let p in O.phases) p.key = '-';
		O.prev = was.main?.id;
		O.stray = was.stray; O.stray_ts = was.stray_ts ?? [];
	}
	if (C.sim?.()) O.sim = 1;
	O.rebooted_own = O.rebooted ? C.reboot_own() : null;
	/* what was found out for the outage before says nothing about this one */
	S.res = {};
	state_reset();
	snap('start');
	if (kind == 'lan' || kind == 'partial') check_lan();
	if (kind != 'partial') { if (!was && !O.sim) day_add(since, 'n'); note(true); }
	if (sig.silent == 'all' || sig.silent == 'wan') {
		let u = uplink_out();
		C.emit(sig.silent == 'all' ? 'err' : 'warn', 'wan', up.dev, 'uplink_silent', { dev: up.dev, vl: (sig.silent == 'all' && sig.tv != null) ? [ 'wan', 'tv' ] : [ 'wan' ],
			...(sig.silent == 'all' ? { all: 1 } : {}), usual: u.usual_kbps }, S.quiet.since);
		O.sil = { st: sig.silent, since: S.quiet.since, back: [] };
	}
}

/* the silence itself: what is back first, and when */
function silence_step(t, sig) {
	let tvs = C.tv().there;
	if (!O.sil && (sig.silent == 'all' || sig.silent == 'wan')) {
		C.emit(sig.silent == 'all' ? 'err' : 'warn', 'wan', up.dev, 'uplink_silent', { dev: up.dev, vl: (sig.silent == 'all' && tvs) ? [ 'wan', 'tv' ] : [ 'wan' ],
			...(sig.silent == 'all' ? { all: 1 } : {}), usual: uplink_out().usual_kbps }, S.quiet.since);
		O.sil = { st: sig.silent, since: S.quiet.since, back: [] };
		return;
	}
	if (!O.sil || O.sil.st == sig.silent || sig.silent == null) return;
	let was = O.sil, s = stray_take(), back = (was.st == 'all' && sig.silent == 'wan') ? [ 'tv' ] : (was.st == 'all' && tvs) ? [ 'wan', 'tv' ] : [ 'wan' ];
	if (s) {
		O.stray = (O.stray ?? 0) + (s.heard ? s.n : 0);
		push(O.stray_ts, ...s.ts);
	}
	O.back_first ??= back[0];
	C.emit('info', 'wan', up.dev, 'uplink_silent_ok', { dev: up.dev, dur: t - was.since, back, still: sig.silent == 'wan' ? [ 'wan' ] : [],
		stray: s?.heard ? s.n : null, stray_ts: slice(s?.ts ?? [], -20) });
	O.sil = sig.silent == 'wan' ? { st: 'wan', since: was.since, back } : null;
}

/* s before which a step can have had no effect */
const FIX_MIN = { arp: 1.5, renew: 1.5, vlan: 1.5, wan_restart: 3, port: 4 };

/* Was it the step? No when the Internet was back sooner than the step could act,
 * nor when about as many outages of this length end by themselves just then: at
 * least 3 that lasted until the step, and a fifth of them over within its time.
 * at = s from the start of the outage to the step, took = s from there to the end */
function fix_sure(step, at, took) {
	if (took == null || took < (FIX_MIN[step] ?? 0)) return false;
	let self = filter(journal.out, (x) => x.kind == 'down' && x.fixed_by == 'self' && x.dur > at);
	return length(self) < 3 || length(filter(self, (x) => x.dur <= at + took)) * 5 < length(self);
}

/* what brought it back: what the router did last before the end */
function fixed_by(t) {
	/* (also while its effect is still being measured, repair.uc) */
	let f = O.fix ?? S.fixing;
	if (f && t - f.t <= 180 && f.t >= O.since) {
		O.fix_s = f.took ?? max(0, t - f.t);
		O.fix_sure = fix_sure(f.step, (f.from ?? f.t) - O.since, O.fix_s) ? 1 : 0;
		return f.step;
	}
	/* the session is younger than the outage: WAN was started again */
	if (wansess.up && wansess.uptime != null && wansess.uptime < t - O.since && wansess.uptime <= 300 && !O.if_down) {
		O.fix_s = wansess.uptime;
		O.fix_sure = fix_sure('wan_restart', t - wansess.uptime - O.since, wansess.uptime) ? 1 : 0;
		return 'wan_restart';
	}
	if (lease.renewed != null && t - lease.renewed <= 180) return 'renew';
	return 'self';
}

function close_outage(t, sig) {
	O.to = t;
	O.dur = t - O.since;
	/* (the same tail as a phase of its own) */
	while (length(O.phases) > 1 && !O.phases[length(O.phases) - 1].main && t - O.phases[length(O.phases) - 1].from < UNKNOWN_S) pop(O.phases);
	let p = O.phases[length(O.phases) - 1];
	if (p) {
		p.to = t;
		if (!O.main && p.main) { O.main = p.main; O.unknown = false; }
	}
	if (O.sil) silence_step(t, { ...sig, silent: 'none' });
	O.fixed_by = O.kind == 'down' ? fixed_by(t) : 'self';
	O.close_m = mono();
	O.end_sig = O.sig;
	snap('end');
	note(false);
	/* (the last one on the page is the last real one) */
	if (!O.sim) S.closing = L = O;
	O = null;
	S.res = {};
	S.user_m = null;
}

/* a minute later: is the other side still the same (A3)? Then the last word */
function finish(force) {
	let o = S.closing;
	if (!o || (!force && mono() - o.close_m < AFTER_S)) return;
	S.closing = null;
	let keep = O;
	O = o;
	let ch = force ? [] : changed(o.fp, fingerprint(S.fp_in ?? {}));
	if (length(ch)) { o.isp_changed = ch; C.emit('info', 'wan', 'isp', 'isp_changed', { what: ch }); }
	let sig = { ...(o.good_sig ?? o.end_sig ?? {}), ...(o.seen ?? {}), fixed_by: o.fix_sure === 0 ? null : o.fixed_by };
	if (length(ch)) sig.isp_changed = ch;
	let c = cause(sig);
	/* the third time the same helped with the same: no longer a guess */
	if (c.main) { sig.same_n = same_count(c.main.id, o.fixed_by) + 1; c = cause(sig); }
	if (c.main) {
		o.main = c.main; o.also = c.also; o.pro = c.pro; o.con = c.con; o.miss = c.miss;
		let p = o.phases[length(o.phases) - 1];
		if (p) p.main = { id: c.main.id, g: c.main.g, layer: c.main.layer };
	}
	o.sig = sig;
	say_cause(c, { end: 1, fixed_by: o.fixed_by, ...(o.fix_sure === 0 ? { maybe: 1 } : {}) });
	journal_put(entry());
	if (o.kind != 'partial') journal_save(true);
	O = keep;
}

/* ------------------------------------------------------- the requests */

function requests() {
	let work = `${REQ}.work`;
	if (!fs.stat(REQ) || !fs.rename(REQ, work)) return;
	let data = fs.readfile(work) ?? '';
	fs.unlink(work);
	for (let line in split(trim(data), '\n')) {
		let r;
		try { r = json(line); } catch (e) { continue; }
		if (type(r) != 'object') continue;
		switch (r.op) {
		case 'problem':
			S.user_m = mono();
			S.user = { ts: now() };
			state_reset();
			if (!O) snap('user');
			check_lan();
			break;
		case 'browser':
			S.res.browser = { ip: int(r.ip ?? -1), name: int(r.name ?? -1), m: mono() };
			S.user_m = mono();
			break;
		case 'outside': if (O && index([ 'router', 'gw', 'before', 'none' ], r.what) >= 0) {
			O.outside = r.what;
			/* seen answering once: silence from outside is a sign from now on */
			if (r.what == 'gw' && journal.now) journal.now.gw_out = 1;
		} break;
		default: if (C.request) C.request(r);
		}
	}
}

/* ------------------------------------------------- the ISP's segment */

/* a script of the user's own on a machine elsewhere (docs/witness) looks at
 * this line once a minute; its answer for the time of the outage is fetched
 * when the Internet is back. Off unless its address is set */
function witness(o) {
	let url = C.cfg.outage?.witness_url;
	if (!C.cfg.outage?.witness || !FETCH || !match(url ?? '', /^https?:\/\/[A-Za-z0-9._~:\/?&=%-]+$/)) return;
	let f = `${VARDIR}/witness.json`, p;
	p = uloop.process('/bin/sh', [ '-c', `exec ${FETCH} -q -T 10 -O ${f} '${url}'` ], getenv(), () => {
		let j;
		try { j = json(fs.readfile(f) || 'null'); } catch (e) { j = null; }
		fs.unlink(f);
		if (type(j?.list) != 'array') { S.wit = { st: 'error' }; return; }
		let n = {}, usual = false;
		for (let x in j.list) {
			if (type(x?.ts) != 'int') continue;
			if (x.gw && (x.ts < o.since || x.ts > o.to)) usual = true;
			if (x.ts >= o.since + 60 && x.ts <= o.to) n[x.router ? 'router' : x.gw ? 'gw' : x.before ? 'before' : 'none'] = (n[x.router ? 'router' : x.gw ? 'gw' : x.before ? 'before' : 'none'] ?? 0) + 1;
		}
		let best = null;
		for (let k, v in n) if (best == null || v > n[best]) best = k;
		S.wit = { st: best ? 'ok' : 'no_data' };
		if (best && S.closing === o) o.seen = { outside: best, gw_out_usual: usual };
	});
}

/* what works only in part (B2), each written once until it is over */
let parts = {};
function partial_events(sig) {
	let mtu = said('mtu', USER_S);
	if (mtu?.ok && mtu.bad && !parts.mtu) { parts.mtu = true; C.emit('warn', 'wan', 'mtu', 'path_mtu', { mtu: mtu.mtu, mss: mtu.mss }); }
	else if (mtu?.ok && !mtu.bad && parts.mtu) { parts.mtu = false; C.emit('info', 'wan', 'mtu', 'path_mtu_ok', { mtu: mtu.mtu }); }
	if (sig.old_stall === true && !parts.off) { parts.off = true; C.emit('warn', 'wan', 'offload', 'offload_stall', { n: said('tcp', USER_S)?.n ?? 0 }); }
	else if (sig.old_stall === false) parts.off = false;
}

/* ----------------------------------------------------------- the tick */

/* (after the port was found: finding another one empties them) */
function outage_ring() {
	if (!S.ring) return;
	for (let k in [ 'port', 'wan', 'tv' ]) if (type(S.ring[k]) == 'array') up.r[k] = filter(S.ring[k], (v) => type(v) == 'int' || type(v) == 'double');
	S.ring = null;
}

function outage_tick() {
	let t = now(), dev = wansess.dev;
	uplink_port(dev);
	uplink_sample();
	lease_tick(wansess.proto);
	requests();
	outage_ring();
	let sig = collect(t), kind = C.boot() ? null : kind_of(sig);
	/* both paused in the same seconds */
	if (sig.tv_bad && (sig.loss || gp.at != null && t - gp.at <= 20)) S.blink = t;
	let proto_down = wansess.up === false;

	if (kind == null && O) {
		/* (one look without data is no end of it) */
		/* (without a ping of its own the session is all there is to go by) */
		if (O.kind == 'down' ? sig.wan_down === false || (sig.wan_down == null && wanst.down == null && wansess.up === true) : O.kind == 'lan' ? !lan.on : O.kind == 'silent' ? sig.silent == 'none' : true) {
			let real = !O.sim;
			close_outage(t, sig);
			if (real) witness(L);
		}
	}
	else if (kind != null && !O) {
		if (S.closing) finish(true);
		open_outage(kind, sig, t);
	}
	else if (O && kind != O.kind && index([ 'partial', 'silent', 'lan', 'down' ], kind) > index([ 'partial', 'silent', 'lan', 'down' ], O.kind)) O.kind = kind;

	let c = null;
	if (O) {
		if (proto_down) O.if_down = O.if_down ?? (O.since >= wansess.since - 5);
		if (S.quiet?.since != null && S.quiet.since < O.since && O.kind == 'down') O.since = S.quiet.since;
		silence_step(t, sig);
		stray_tick(O.sil != null);
		let id = O.main?.id;
		for (let k, v in hints(id, t)) sig[k] = v;
		c = cause(sig);
		O.sig = sig;
		phase_step(t, c, sig);
		if (sig.tv_bad || sig.tv === false) O.tv_same = true;
		if (mono() - O.snap_m >= AGAIN_S && !O.snap2) { O.snap2 = true; snap('5min'); }
		if (O.kind == 'lan' && !O.checked && mono() - O.snap_m > 45) { O.checked = true; check_lan(); }
	}
	else {
		stray_tick(false);
		/* the strip on the page: what works now */
		c = cause(sig);
		let m = mono();
		if (sig.wan_down === false) {
			if (wansess.ip) S.good.priv = is_private(wansess.ip);
			S.fp_in = { port: up.dev, dev: up.for_dev, gw: C.cfg.wan.gw, ip: wansess.ip, dhcp: lease.server, igmp: C.tv().querier, ctl: up.ctl, hops: path.hops };
			if (!S.closing && (S.fp_m == null || m - S.fp_m >= 300)) { S.fp_m = m; S.fp = { ...(S.fp ?? {}), ...fingerprint(S.fp_in) }; }
		}
	}
	finish(false);
	ctl_tick(!O && sig.wan_down === false);
	let ap = C.cfg.role == 'ap';
	S.strangers = lanw_tick(!ap && !up.k.off, S.lan_ips);
	for (let x in (S.strangers ?? [])) {
		if (!(x.dhcp > 0) || !fs.stat(`${SYSNET}/${x.dev}/brport`) || S.told?.[x.dev]) continue;
		S.told = { ...(S.told ?? {}), [x.dev]: 1 };
		C.emit('warn', 'ports', x.dev, 'rogue_dhcp', { port: x.dev });
	}
	if (S.strangers) S.strangers = filter(S.strangers, (x) => fs.stat(`${SYSNET}/${x.dev}/brport`));
	let own = C.own_addrs();
	lan_tick(sig.wan_down != null ? !sig.wan_down : null, own);
	S.lan_ips = slice(filter(keys(own), (a) => is_private(a) && a != wansess.ip && !match(a, /^127\./)), 0, 8);
	let hosts = [];
	for (let k, x in targets) if (x.active && !x.own && x.fam == 4 && x.label != 'gateway' && valid_ip(x.host)) push(hosts, x.host);
	path_tick(sort(hosts), !O && sig.wan_down === false);
	partial_events(sig);
	journal_tick();
	S.sig = sig; S.c = c;
}

/* ------------------------------------------------------ to the outside */

/* a line of the log (collector.uc read_log) */
function outage_log(l) {
	if (l.prog == 'dnsmasq-dhcp' && match(l.msg, /no address (range )?available/)) {
		if (S.pool == null || l.ts - S.pool > 3600) C.emit('warn', 'system', 'dnsmasq', 'dhcp_pool', {}, l.ts);
		S.pool = l.ts;
		return true;
	}
	return false;
}

function view(o, sig) {
	return { kind: o.kind, since: o.since, sim: o.sim ?? null, main: o.main ?? null, also: o.also ?? [], notes: o.notes ?? [], unknown: !!o.unknown, pro: o.pro ?? [], con: o.con ?? [], miss: o.miss ?? [],
		phases: map(o.phases, (p) => ({ from: p.from, to: p.to, main: p.main })), sig, snaps: length(o.snaps),
		stray: (o.stray ?? 0) + (o === O && up.stray?.heard ? up.stray.n : 0), stray_ts: slice([ ...o.stray_ts, ...(o === O ? up.stray?.ts ?? [] : []) ], -20) };
}

/* the signals go to the page: none of them is an address */
function outage_out() {
	if (!C.cfg.wan.enabled || C.cfg.role == 'ap' || !C.cfg.outage?.enabled) return null;
	let u = uplink_out();
	for (let k in [ 'wan', 'tv' ]) if (u.vlans[k]) u.vlans[k].silent = S.sig.silent == 'all' || S.sig.silent == k;
	return { layers: S.c?.layers ?? [], sig: S.sig, now: O ? view(O, S.sig) : null,
		last: (!O && L) ? { ...view(L, L.sig ?? L.end_sig ?? {}), to: L.to, dur: L.dur, fixed_by: L.fixed_by, fix_s: L.fix_s ?? null, fix_sure: L.fix_sure ?? null, back_first: L.back_first ?? null, isp_changed: L.isp_changed ?? null } : null,
		port: { ...u, silent: S.sig.silent ?? null }, lease: lease_out(), offload: S.offload ??= offload_mode(), helper: !up.k.off && up.k_there !== false,
		outside: C.cfg.outage?.witness ? { on: true, st: S.wit?.st ?? null } : null, checks: filter(keys(S.probe), (k) => S.probe[k]) };
}

function outage_init(ctx) {
	C = ctx;
	uplink_init({ cfg: C.cfg, emit: C.emit, tv_bytes: () => C.tv().bytes, tv_there: () => C.tv().there });
	lease_init({ emit: C.emit, log_since: C.log_since });
	lan_init({ emit: C.emit, peer_ports: C.peer_ports });
	journal_init({ emit: C.emit, lease_len: () => lease.len, read: C.read });
	up.k_there = C.helper();
}

/* what the run before noted of an outage that goes on: found again by its start */
function outage_load() {
	journal_load();
	let j;
	try { j = json(fs.readfile(`${SNAPS}/list.json`) || '[]'); } catch (e) { j = null; }
	if (type(j) == 'array') S.snaps = filter(j, (x) => type(x?.id) == 'int' && fs.stat(`${SNAPS}/${x.id}.txt`));
	/* one left open by a run that ended: when it was over is not known */
	let t = now(), l = journal.out[length(journal.out) - 1];
	for (let x in journal.out) { delete x._run; if (x.to == null && (x !== l || t - x.from > 86400)) x.cut = 1; }
	if (l && l.to == null && !l.cut) S.resume = l;
	let w;
	try { w = json(fs.readfile(`${VARDIR}/outage.good`) || 'null'); } catch (e) { w = null; }
	if (type(w) == 'object') { S.good = w.good ?? {}; S.fp = w.fp ?? null; for (let k in [ 'port', 'wan', 'tv' ]) if (type(w.r?.[k]) == 'array') S.ring = w.r; }
}

/* the hour before, for a run started in the middle of an outage: settings
 * saved during a silence would make the silence the usual */
function outage_exit() {
	uplink_stop();
	write_atomic(`${VARDIR}/outage.good`, sprintf('%J', { good: S.good, fp: S.fp, r: up.r, ts: now() }));
	if (S.closing) finish(true);
	if (O) note(false);
	journal_exit();
}

/* the tests of part D and the page's requests leave their findings here */
function outage_note(k, v) { if (O) O[k] = v; }
/* took = s from the step to the first answer, from = when the step began */
function outage_fix(step, took, from) { if (O) O.fix = { step, t: now(), took, from }; }
function outage_failed(id) { if (O) { O.failed ??= {}; O.failed[id] = (O.failed[id] ?? 0) + 1; } }
function outage_result(k, v) { S.res[k] = (type(v) == 'object') ? { ...v, m: mono() } : v; }
function outage_now() { return O; }
function outage_sig() { return S.sig; }
/* a simulation begins: what works only in part goes on beside it, and would
 * become its outage */
function outage_clear() { if (O?.kind == 'partial') O = null; }
/* a test takes the link down itself: neither that flap nor a CRC error of it is
 * a sign of a bad cable later on (K2, K3) */
function wire_mark() { return length(S.cc) ? S.cc[length(S.cc) - 1][1] : null; }
function wire_forget(cc) {
	let last = length(S.cc) ? S.cc[length(S.cc) - 1] : null;
	if (cc != null && last) S.cc = [ ...map(filter(S.cc, (x) => x[1] < cc), (x) => [ x[0], x[1] + last[1] - cc ]), last ];
	S.crc = [];
	S.blink = null;
}
/* it is over and the Internet stays away: a real one from now on */
function outage_real() {
	if (!O?.sim) return;
	delete O.sim;
	day_add(O.since, 'n');
	note(true);
}

function outage_shift(by) {
	uplink_shift(by); lease_shift(by); lan_shift(by); journal_shift(by);
	for (let o in [ O, L ]) if (o) {
		for (let k in [ 'since', 'to', 'next_t' ]) if (o[k] != null) o[k] += by;
		for (let p in o.phases) { p.from += by; if (p.to != null) p.to += by; }
		o.stray_ts = map(o.stray_ts, (t) => t + by);
		if (o.sil) o.sil.since += by;
		if (o === L && L === O) break;
	}
	for (let p in values(S.ports)) if (p.lost != null) p.lost += by;
	S.cc = map(S.cc, (x) => [ x[0] + by, x[1] ]);
	S.crc = map(S.crc, (x) => [ x[0] + by, x[1], x[2], x[3] ]);
	if (S.own_restart != null) S.own_restart += by;
	if (S.scripted) S.scripted = map(S.scripted, (w) => [ w[0] + by, w[1] + by ]);
	if (S.pool != null) S.pool += by;
	if (S.blink != null) S.blink += by;
}

export { crc_sig, outage_scripted, outage_init, outage_load, outage_ring, outage_tick, outage_out, outage_log, outage_exit, outage_shift, outage_note, outage_fix, outage_failed, outage_result, outage_now, outage_sig, outage_clear, outage_real, wire_mark, wire_forget, snap, probe, far_host, far_hosts, fix_sure, S as ostate };
