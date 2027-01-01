'use strict';

/*
 * luci-app-isp-tester: the IGMP querier of the bridged IPTV VLAN (see
 * ../collector.uc); init(ctx) gives it cfg, emit and the IPTV module's
 * bridge / upstream port (vl).
 *
 * Who asks? The decoders keep their channels only while somebody sends IGMP
 * general queries on the VLAN: the operator, or this router's bridge. Of
 * several queriers the bridge elects one (the lowest address; its own
 * queries go out from 0.0.0.0, so the operator always wins) and stays
 * silent while the elected one keeps asking. When the operator stops, the
 * bridge waits its "other querier present" interval (255 s by default)
 * before it asks itself - and the operator may have let the memberships
 * expire meanwhile: the stream stops for up to a minute although every
 * decoder still watches. The elected querier is read from the kernel
 * (bridge vlan global show: mcast_querier_state_ipv4, iproute2 >= 6.17; from
 * the queries seen on the wire where it is not printed) every tick; every
 * change is a timeline event, so a freeze can be matched to a hand-over.
 *
 * A querier on a bridge without an address in the VLAN (a second router that
 * only bridges the IPTV VLAN) also asks from 0.0.0.0, and the bridge does not
 * elect it: the kernel then says "nobody" although general queries arrive
 * every ~125 s and the decoders keep their channels. isp-tester-tsmon -Q sees
 * them on the wire (iq, igmpq_out() of the IPTV module), so "nobody" is
 * believed only when no general query was seen either - otherwise the querier
 * is 'wire' (asks, not elected by the bridge).
 *
 * Set up by the system, not here: Settings -> IPTV -> IGMP querier writes a
 * hotplug script (querier-gen.uc, run by the init script), which stays when
 * the package is removed. This module only compares the bridge with the
 * chosen mode: the VLAN's snooping and querier on and the port towards the
 * ISP a multicast router port (backup / router), the nft filter of the ISP's
 * queries in place (router) - and how many it dropped. When the ISP is still
 * the elected querier well after the filter was seen (more than the 255 s
 * the bridge keeps a querier it heard), the rule does not catch its queries.
 * isp-tester-tsmon keeps seeing the dropped queries (its packet socket sees
 * the frame before the bridge does), so "ISP IGMP queries" stays measured.
 */

import * as fs from 'fs';
import { VARDIR, SYSNET, BRIDGE, IPCMD, NFT, now, mono, num, valid_dev, round, cmd_read } from './common.uc';
import { rd, bridge_json } from './sysinfo.uc';

let C = null;

const TABLE = 'isp_tester';
const RULE_TAG = 'isp-tester-q';
/* the router's own queries kept from the ISP (querier-gen.uc) */
const OUT_TAG = 'isp-tester-o';
/* "no querier at all" only after it lasted this long (the router's own
 * querier starts a few seconds after the bridge comes up) */
const NONE_AFTER = 20;

let q = {
	who: null, addr: null, port: null, since: null,      /* elected querier (isp / other / router / none) */
	none_from: null, none_open: false, none_since: null, /* "no querier" pending / logged */
	conf: null,                                          /* the VLAN's own settings, as the kernel has them */
	vsnoop: null, vsnoop_m: null,                        /* per-VLAN snooping of the bridge (ip link), null = unknown */
	br: null, vlan: null, up: null, key: null,           /* key = bridge|VLAN of the last reading */
	script: null, script_m: null, diff: null,            /* the hotplug script's outcome, what differs from the mode */
	nft_m: null, nft_ok: false, nft_since: null, drops: null, drop_ts: null, out_ok: false, out: null,
	iq: null,                                            /* the operator's queries as the helper saw them (igmpq_out) */
	ifn: {}                                              /* ifindex -> name */
};

function querier_init(ctx) { C = ctx; }

function json_of(cmd) {
	let out = cmd_read(`${cmd} 2>/dev/null`);
	try { return json(out || 'null'); } catch (e) { return null; }
}

function ifname(idx) {
	idx = int(idx);
	if (!(idx > 0)) return null;
	if (q.ifn[idx] && rd(q.ifn[idx], 'ifindex') == `${idx}`) return q.ifn[idx];
	for (let n in (fs.lsdir(SYSNET) ?? []))
		if (rd(n, 'ifindex') == `${idx}`) { q.ifn[idx] = n; return n; }
	return `#${idx}`;
}

/* kernel timers come as centiseconds (clock_t) */
function cs(v) { v = num(v, null); return (v == null) ? null : round(v / 100.0, 0); }

/* per-VLAN multicast snooping of the bridge: an option of the bridge itself
 * (ip link), asked once a minute. null = cannot tell (an ip without JSON) */
function read_vsnoop(br) {
	if (!IPCMD) return null;
	let j = json_of(`${IPCMD} -d -j link show dev ${br}`);
	let d = (type(j) == 'array') ? j[0]?.linkinfo?.info_data : null;
	if (type(d) != 'object') return null;
	if (d.mcast_vlan_snooping == null) return (d.mcast_snooping != null) ? false : null;
	return !!d.mcast_vlan_snooping;
}

/* the VLAN's entry of `bridge -d vlan global show` (ranges: vlan..vlanEnd) */
function vlan_global(br, vid) {
	let j = bridge_json(`-d vlan global show dev ${br}`);
	if (j == null) return null;
	let mine = null, all = [];
	for (let e in j) {
		if (e?.ifname != br) continue;
		for (let v in (e.vlans ?? [])) {
			let lo = int(v.vlan), hi = int(v.vlanEnd ?? v.vlan);
			push(all, { lo, hi, snooping: v.mcast_snooping });
			if (vid >= lo && vid <= hi) mine = v;
		}
	}
	return { mine, all };
}

/* elected querier out of a kernel querier state (mcast_querier_state_ipv4):
 * the port and the "other querier present" timer are there only while
 * another querier is elected; the address alone = this bridge's own */
function elected(st, own_on, up) {
	let s = (type(st) == 'object') ? st : {};
	let addr = s.mcast_querier_ipv4_addr ?? null;
	if (s.mcast_querier_ipv4_other_timer != null || s.mcast_querier_ipv4_port != null) {
		let port = ifname(s.mcast_querier_ipv4_port);
		return { who: (!up || !port || port == up) ? 'isp' : 'other', addr, port };
	}
	if (own_on) return { who: 'router', addr, port: null };
	return { who: 'none', addr: null, port: null };
}

/* "nobody" by the kernel, yet general queries are on the wire: iq is the
 * helper's report (igmpq_out(), null without isp-tester-tsmon -Q). A querier
 * sending from 0.0.0.0 is never elected by the bridge, but it keeps the
 * memberships alive - that is what matters. The silence limit is the one of
 * the IPTV module (twice the interval seen plus the response time). */
function wire_querier(iq) {
	if (type(iq) != 'object' || iq.silent || !(iq.gen > 0) || iq.age == null) return null;
	if (iq.age > (iq.limit ?? 0)) return null;
	return { who: 'wire', addr: iq.src || '0.0.0.0', port: null };
}

/* the elected querier is printed only by iproute2 6.17 (bridge) / 6.13 (ip);
 * OpenWrt 24.10 has 6.11. Said nothing there, it was read as "nobody asks":
 * "NO IGMP querier" was logged while the ISP asked, and with the router's
 * querier on "this router" was shown whoever asked */
let prints = {};
function prints_querier(cmd, minor) {
	if (prints[cmd] == null) {
		let out = cmd_read(`${cmd} -V 2>/dev/null`);
		/* (not read: asked again next time, not kept as the answer) */
		if (out == null) return true;
		let v = match(out, /([0-9]+)\.([0-9]+)/);
		prints[cmd] = !v || +v[1] > 6 || (+v[1] == 6 && +v[2] >= minor);
	}
	return prints[cmd];
}

/* the querier when the bridge's own state cannot be read: worked out from
 * the operator's queries on the wire (iq). null = not known (no helper, or
 * it has seen no query yet) */
function seen_querier(iq, own_on, up) {
	/* the operator's queries are dropped before the bridge hears them */
	if (own_on && q.nft_ok) return { who: 'router', addr: null, port: null };
	let w = wire_querier(iq);
	/* (0.0.0.0 is never elected) */
	if (w && w.addr != '0.0.0.0') return { who: 'isp', addr: w.addr, port: up };
	if (!w && !iq?.silent && !iq?.never) return null;
	if (own_on) return { who: 'router', addr: null, port: null };
	return w ?? { who: 'none', addr: null, port: null };
}

/* without per-VLAN snooping the bridge has one querier for all VLANs */
function bridge_wide(br) {
	if (!IPCMD) return null;
	let j = json_of(`${IPCMD} -d -j link show dev ${br}`);
	let d = (type(j) == 'array') ? j[0]?.linkinfo?.info_data : null;
	if (type(d) != 'object') return null;
	return {
		conf: { snooping: d.mcast_snooping, querier: d.mcast_querier, version: d.mcast_igmp_version,
			membership: cs(d.mcast_membership_intvl), query: cs(d.mcast_query_intvl), querier_after: cs(d.mcast_querier_intvl) },
		st: d.mcast_querier_state_ipv4
	};
}

/* ---------------------------------------------------- the chosen mode */

const SCRIPT_STATUS = `${VARDIR}/querier-script.json`;

/* the filter's state: packets dropped by its rules (the ISP's queries
 * coming in, the router's own going out), null = no table */
function nft_read() {
	if (!NFT) return null;
	let j = json_of(`${NFT} -j list table bridge ${TABLE}`);
	if (type(j?.nftables) != 'array') return null;
	let n = 0, pk = 0, out = null, nout = 0;
	for (let o in j.nftables) {
		let r = o?.rule, c = r?.comment ?? '';
		if (type(r) != 'object') continue;
		let isin = substr(c, 0, length(RULE_TAG)) == RULE_TAG, isout = substr(c, 0, length(OUT_TAG)) == OUT_TAG;
		if (!isin && !isout) continue;
		let p = 0;
		for (let x in (r.expr ?? []))
			if (x?.counter) p += int(x.counter.packets ?? 0);
		if (isin) { n++; pk += p; }
		else { nout++; out = (out ?? 0) + p; }
	}
	return { rules: n, packets: pk, out, out_rules: nout };
}

function nft_check(t) {
	let cur = nft_read();
	q.nft_ok = cur != null && cur.rules > 0;
	/* the router's own queries kept from the ISP (modes backup and router) */
	q.out_ok = cur != null && cur.out_rules > 0;
	q.out = q.out_ok ? cur.out : null;
	if (!q.nft_ok) { q.nft_since = null; q.drops = null; return; }
	q.nft_since ??= t;
	/* the counter starts again when the table is set again (the script with "apply") */
	if (q.drops != null && cur.packets > q.drops) q.drop_ts = t;
	q.drops = cur.packets;
}

/* what the bridge shows differs from the chosen mode: [ what, ... ] */
function mismatch(mode, conf) {
	let out = [];
	if (mode != 'backup' && mode != 'router') return out;
	if (!conf) return [ 'unreadable' ];
	if (conf.per_vlan === false) push(out, 'vlan_snooping');
	if (conf.snooping !== 1) push(out, 'snooping');
	if (conf.querier !== 1) push(out, 'querier');
	if (conf.version != null && conf.version != C.cfg.querier.igmp_version) push(out, 'version');
	if (q.up && conf.routers != null && index(conf.routers, q.up) < 0) push(out, 'router_port');
	if ((mode == 'router' && !q.nft_ok) || !q.out_ok) push(out, 'filter');
	return out;
}

/* of these, what a test of the tester's own has changed for now (C.testing():
 * [ { id, port } ]). Snooping off in the VLAN takes the port towards the ISP off
 * the kernel's list of router ports too, and its querier is set again when it
 * comes back (labadapt.uc, snoop_on) */
function by_test(diff) {
	let mine = [];
	for (let c in (length(diff) ? C.testing?.() ?? [] : [])) {
		if (c.id == 'snooping') push(mine, 'snooping', 'router_port', 'querier');
		else if (c.id == 'querier') push(mine, 'querier');
		else if (c.id == 'port_router' && c.port == q.up) push(mine, 'router_port');
	}
	return filter(diff, (d) => index(mine, d) >= 0);
}

/* ------------------------------------------------------------- events */

function take(t, el) { q.who = el.who; q.addr = el.addr; q.port = el.port; q.since = t; }

function note(t, el) {
	let Q = C.cfg.querier;
	/* (read again after the bridge was gone for a moment: "no querier" that
	 * is still open gets its end below) */
	if (q.who == null && !(q.none_open && el.who != 'none')) {
		/* the first reading: what it is, no event */
		take(t, el);
		q.none_from = (el.who == 'none') ? t : null;
		return;
	}

	/* no querier at all: logged only when it lasts (the previous one stays shown meanwhile) */
	if (el.who == 'none') {
		q.none_from ??= t;
		if (!q.none_open && t - q.none_from >= NONE_AFTER) {
			q.none_open = true;
			q.none_since = q.none_from;
			C.emit('warn', 'iptv', 'igmp', 'igmp_no_querier', { vlan: q.vlan, bridge: q.br, prev: q.who, prev_addr: q.addr }, q.none_from);
			take(q.none_from, el);
		}
		return;
	}
	q.none_from = null;
	if (q.none_open) {
		q.none_open = false;
		C.emit('info', 'iptv', 'igmp', 'igmp_no_querier_ok', { dur: t - q.none_since, to: el.who, addr: el.addr, port: el.port, vlan: q.vlan }, t);
		take(t, el);
		return;
	}

	if (el.who == q.who && (el.who == 'router' || el.addr == q.addr)) {
		if (el.addr) q.addr = el.addr;
		return;
	}
	/* from a state that was never logged (none at the start, snooping off): quietly */
	if (q.who == 'none' || q.who == 'off') { take(t, el); return; }

	/* the ISP elected again while its queries should be dropped: the filter does not catch them */
	let blocked = q.nft_ok;
	/* (the filter is on the port towards the ISP: another device at home that
	 * asks is not what it is there for) */
	let lvl = (blocked && el.who == 'isp' && t - (q.nft_since ?? t) > (q.conf?.querier_after ?? 255) + 30) ? 'warn' : 'info';
	C.emit(lvl, 'iptv', 'igmp', 'igmp_querier', { from: q.who, to: el.who, addr: el.addr, port: el.port,
		prev_addr: q.addr, prev_port: q.port, after: q.conf?.querier_after, held: t - (q.since ?? t), vlan: q.vlan,
		blocked: blocked ? 1 : 0 }, t);
	take(t, el);
}

/* ---------------------------------------------------------------- tick */

/* once per main tick, after the IPTV sample (vl knows the bridge and the port;
 * iq = the queries the helper saw on the wire, igmpq_out(), may be null) */
function querier_tick(vl, iq) {
	let t = now(), m = mono(), Q = C.cfg.querier;
	let br = C.cfg.iptv.bridge || vl?.bridge || null;
	let vid = C.cfg.iptv.vlan || 0;
	q.up = (vid && vl?.upstream) ? vl.upstream : null;
	q.iq = iq;
	if (!C.cfg.iptv.enabled || !br || !valid_dev(br) || !BRIDGE) { q.br = null; return; }
	if (q.br != br || q.vlan != vid) {
		/* other bridge / VLAN (first tick), or the same one back after a
		 * network restart: start over. "No querier" already logged for this one
		 * stays open: it was logged a second time, and the first never ended */
		q.who = null; q.none_from = null; q.vsnoop_m = null;
		if (q.key != `${br}|${vid}`) {
			/* (logged by the run before this one: the querier switched on in the
			 * settings and saved left "NO IGMP querier" without its end) */
			let was = C.left_open?.('igmp_no_querier', 'igmp_no_querier_ok', 'igmp');
			q.none_open = was != null && was.d?.vlan == vid;
			if (q.none_open) q.none_since = was.ts;
		}
	}
	q.br = br; q.vlan = vid; q.key = `${br}|${vid}`;

	/* (before the querier is worked out: seen_querier() asks for the filter) */
	if (q.nft_m == null || m - q.nft_m >= 60) {
		q.nft_m = m;
		nft_check(t);
	}

	if (q.vsnoop_m == null || m - q.vsnoop_m >= 60) {
		q.vsnoop = read_vsnoop(br);
		q.vsnoop_m = m;
	}

	let el = null, gl = null;
	if (vid && q.vsnoop !== false) {
		gl = vlan_global(br, vid);
		let v = gl?.mine;
		if (v) {
			q.conf = { snooping: v.mcast_snooping, querier: v.mcast_querier, version: v.mcast_igmp_version,
				membership: cs(v.mcast_membership_interval), query: cs(v.mcast_query_interval),
				querier_after: cs(v.mcast_querier_interval), routers: map(v.router_ports ?? [], (p) => p?.port),
				per_vlan: true };
			let own = v.mcast_snooping === 1 && v.mcast_querier === 1, st = v.mcast_querier_state_ipv4;
			el = (st == null && !prints_querier(BRIDGE, 17)) ? seen_querier(iq, own, q.up) : elected(st, own, q.up);
		}
		else q.conf = null;
	}
	else {
		let b = bridge_wide(br);
		if (b) {
			q.conf = { ...b.conf, per_vlan: false };
			let own = b.conf.snooping === 1 && b.conf.querier === 1;
			el = (b.st == null && !prints_querier(IPCMD, 13)) ? seen_querier(iq, own, q.up) : elected(b.st, own, q.up);
		}
		else q.conf = null;
	}
	if (el?.who == 'none') el = wire_querier(iq) ?? el;
	if (el && q.conf?.snooping === 1) note(t, el);
	else {
		/* snooping off: nobody needs a querier; unreadable: start over when it can be read */
		q.who = (q.conf?.snooping === 0) ? 'off' : null;
		/* the one elected before is not the querier any more */
		q.addr = q.port = q.since = null;
		q.none_from = null;
		if (q.none_open && q.who == 'off') {
			/* snooping switched off: with flooding no querier is needed any more */
			q.none_open = false;
			C.emit('info', 'iptv', 'igmp', 'igmp_no_querier_ok', { dur: t - q.none_since, to: 'off', vlan: q.vlan }, t);
		}
	}

	/* ---- the chosen mode: the script's outcome (querier-gen.uc) and the filter */
	if (q.script_m == null || m - q.script_m >= 60) {
		q.script_m = m;
		try { q.script = json(fs.readfile(SCRIPT_STATUS) || 'null'); } catch (e) { q.script = null; }
	}
	let diff = mismatch(Q.mode, q.conf);
	q.test = by_test(diff);
	q.diff = filter(diff, (d) => index(q.test, d) < 0);
}

/*
 * The bridge forgets a group on a port when no report for it came for its
 * membership interval (260 s by default) - a time of this router, not the
 * operator's. While the operator is the querier the decoders report only
 * when it asks: an operator asking less often than that (interval seen,
 * twice, plus the response time) lets the bridge drop the decoder's channel
 * between two queries. What happens to the stream then depends on the port
 * (flooded with mcast_flood on, cut with it off): a freeze of the router,
 * not of the ISP. null = fine or unknown.
 */
function membership_short() {
	let iq = q.iq, mi = q.conf?.membership;
	if (q.who != 'isp' || !(mi > 0) || type(iq) != 'object' || !(iq.gen >= 3) || !(iq.expected > 0)) return null;
	let need = 2 * iq.expected + ((iq.max_resp > 0) ? iq.max_resp / 10.0 : 10);
	/* 15 s of slack: the defaults on both sides give exactly 260 s, and an
	 * interval seen as 126 s instead of 125 s is no fault */
	return (mi + 15 < need) ? { membership: mi, need: round(need, 0), isp: iq.expected } : null;
}

/* the filter is in place, yet the ISP is (still) the elected querier. Right
 * after the filter was set the bridge keeps the ISP for its "other querier
 * present" interval (255 s): only after that it means the rule misses them */
function filter_failing(t) {
	return q.nft_ok && q.who == 'isp' &&
		t - (q.nft_since ?? t) > (q.conf?.querier_after ?? 255) + 30;
}

function querier_out() {
	if (!q.br) return null;
	let Q = C.cfg.querier, t = now();
	let o = { bridge: q.br, vlan: q.vlan || null, upstream: q.up, per_vlan: q.conf?.per_vlan ?? null,
		who: q.who, addr: q.addr, port: q.port, since: q.since, conf: q.conf };
	o.mode = Q.mode;
	o.version = Q.igmp_version;
	o.script = q.script;
	o.diff = q.diff;
	o.test = q.test;
	if (q.nft_ok || q.out_ok || Q.mode == 'router' || Q.mode == 'backup')
		o.nft = { ok: q.nft_ok, drops: q.drops, last: q.drop_ts, out_ok: q.out_ok, out: q.out };
	let reasons = [];
	if (q.script?.err && Q.mode != 'unmanaged') push(reasons, { c: 'querier_script_err', err: q.script.err });
	if (length(q.diff ?? [])) push(reasons, { c: 'querier_diff', what: q.diff, mode: Q.mode });
	if (length(q.test ?? [])) push(reasons, { c: 'querier_test', what: q.test });
	if (filter_failing(t)) push(reasons, { c: 'querier_block_fail', addr: q.addr, port: q.port });
	if (q.none_open) push(reasons, { c: 'querier_none', since: q.none_since, vlan: q.vlan });
	let ms = membership_short();
	if (ms) push(reasons, { c: 'querier_membership_short', ...ms });
	o.reasons = reasons;
	return o;
}

/* the clock was stepped (clock.uc): times noted by this run move with it */
function querier_shift(by) {
	for (let k in [ 'since', 'none_from', 'none_since', 'drop_ts', 'nft_since' ])
		if (q[k] != null) q[k] += by;
}

/* for the decoder heuristics (iptv.uc): nobody asks on the VLAN now (also
 * before it is logged), and the query interval the decoders answer when
 * the router itself is the querier (s, null = not the router / unknown) */
function querier_none() {
	return q.br != null && (q.none_open || q.none_from != null);
}

/* the router's own querier is the one the decoders answer now (mode router,
 * or backup after it took over): the operator's queries pausing then lets
 * no membership expire - in mode router they are dropped anyway */
function querier_router() {
	return q.br != null && q.who == 'router';
}

/* IGMP snooping is off in the IPTV VLAN (null = not known yet) */
function querier_off() {
	return (q.br != null && q.conf?.snooping != null) ? q.conf.snooping === 0 : null;
}

function querier_query() {
	return (q.br != null && q.who == 'router' && q.conf?.query > 0) ? q.conf.query : null;
}

export { q, by_test, querier_init, querier_tick, querier_out, querier_shift, querier_none, querier_query, querier_router, querier_off };
