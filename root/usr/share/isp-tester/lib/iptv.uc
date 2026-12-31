'use strict';

/* luci-app-isp-tester: IPTV (bitrate, stream state machine, bridged VLAN, IGMP, decoders,
 * decoder DHCP, channel names, picture quality via tsmon) - see ../collector.uc.
 * init(ctx) gives it cfg, emit, recent_level, events() */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { RUNDIR, VARDIR, PROC, SYSNET, BRIDGE, PROXIES, TSMON, LEVEL, now, mono, num, round, valid_dev, valid_group, mc_ignored, write_atomic, kill_pids, worst, absf, cut_text } from './common.uc';
import { median } from './parsers.uc';
import { rd, base, is_uplink, bridge_json, bridge_mdb, is_switch_port } from './sysinfo.uc';
import { pq_read } from './portq.uc';
import { have_of, tv } from './tvport.uc';

let C = null;

function iptv_init(ctx) { C = ctx; }

let iptv = {
	state: 'idle', since: now(), kbps: 0, pps: 0, avg: null, dip: false,
	stall_since: null, stall_m: null,       /* wall / monotonic start of the current stall */
	watch: null,                            /* group being watched while it played */
	tv: null,                               /* the last one of them known to be a channel, not a guide */
	low_w: null, low_m: null,               /* start of a below-threshold run not yet long enough */
	low_f: null,                            /* the helper's read in the last second of it (see iptv_flag_stall) */
	held: false, hold_def: 0,               /* stop while nobody is subscribed: decoder off or freeze? */
	pend: false,                            /* stop with a channel still listed, waiting out leave_wait() */
	wd_m: null, wd_w: null,                 /* first whole tick below the threshold while playing (watchdog) */
	prev: null, prev_m: null, prev_w: null, /* last counter reading (fast sampler) */
	acc: null,                              /* per-tick aggregate of the fast samples */
	fw_up: 0, fw_dn: 0, fw_n: 0,            /* bytes in from the ISP / out to the home ports, last seconds of data (unwatched) */
	fw_seen: false,                         /* this stream did reach the home ports at some point */
	unw: false,                             /* the stop being decided is of a stream nobody at home got */
	unseen: 0,                              /* seconds of data after a stop that the helper does not show as a channel */
	lv: null,                               /* the stop came with a decoder's own leave of the channel (its time, see leave_with_stop) */
	/* decoders fetching data in standby (see svc_stream): typ = the usual TV
	 * bitrate (learned), sess_avg = highest average of this stream, svc = this
	 * stream is one, svc_q = a quiet one (not logged), svc_until = until when
	 * a new low stream continues the data fetch just ended */
	chan_t: null, chan_m: null,             /* when the channel was last changed (dip detection) */
	typ: null, sess_avg: null, svc: false, svc_q: false, unid: false, svc_until: 0,
	svc_t1: null,                           /* start of the data fetch whose entry is not written yet */
	sess_named: false,                      /* a named channel played in this stream: no data fetch */
	sess_av: false,                         /* a group with video or audio played in this stream: no data fetch */
	zap: false,                             /* the stop is a channel change, waiting for the new channel (ZAP_MAX) */
	stall_zap: false,                       /* the stall is a new channel that did not start (yellow) */
	stall_to: null,                         /* that channel (zap_target) */
	tmin: null                              /* lowest bitrate of a stop not decided yet (min_note) */
};
/* bridged IPTV VLAN (see vlan_sample) */
let vl = { bridge: null, upstream: null, ports: [], stats: null, mdb: null, error: null, cnt: null, cnt_up: null,
	sw: is_switch_port, up_rx: [],   /* bytes the ISP's port received in the last seconds (from_isp) */
	key: null, topo_m: null,         /* port list the topology was worked out for, and when */
	held: {}, held_since: null };    /* group -> last time a home port had an entry (port_watch), since when watched */
/* joined = group -> when it was joined (0 = already there at start) */
let igmp = { groups: null, joined: {}, hist: [], proxy: null, proxy_seen: false, proxy_since: now() };
/* picture quality (see tsm_poll): proc/args = the running helper and its
 * arguments, fails/next = restart backoff, seen = last counters per group
 * ("<pid>:<id>"), drops = the helper's socket drop counter, flow = groups
 * carrying TS in the last read, win = errors of the last TSQ_WIN s,
 * pend/last_ev/last_lvl = per group, errors whose event is held back by the
 * cooldown, cc_acc = errors since the last tick (history chart),
 * dropped/drop_ts = packets the router could not count */
const IGQ_RING = 8;
let igq = { on: false, pid: null, gen: 0, total: 0, last_ts: null, ivals: [], src: null, ver: null, qqic: null,
	max_resp: null, since: null, silent: false, silent_ref: 0, silent_router: false, ever: false,
	/* the answers to its queries (helper's "ans", cumulative per helper run): ans = the last read */
	ans: null,
	/* misses waiting to be judged (ans_settle), and how many of them the
	 * channel outlived: the report reached the ISP unseen; ans_miss = the ones
	 * confirmed (the channel did stop), the only ones shown as "none" */
	ans_wait: [], ans_unseen: 0, ans_miss: 0,
	/* a report was seen going out with IGMP snooping off (ans_blind) */
	ans_seen: false };

/* declared here, before their first use: ucode does not hoist functions */
function igmpq_expected() {
	let e = (length(igq.ivals) >= 3) ? median(igq.ivals) : (igq.qqic > 0 ? igq.qqic : 125);
	return max(10, round(e, 0));
}
function igmpq_limit() {
	/* max_resp is in 1/10 s: / 10.0, two ints are divided as integers (2.5 s -> 2) */
	return 2 * igmpq_expected() + ((igq.max_resp > 0) ? igq.max_resp / 10.0 : 10);
}

let tsq = { proc: null, args: null, started: 0, fails: 0, next: 0, err: null, seen: {}, drops: null, flow: null,
	win: [], last: null, pend: {}, last_ev: {}, last_lvl: {}, cc_acc: null, dropped: 0, drop_ts: 0, read_t: null, zap_skip: 0,
	no_u: false,     /* the helper has no -u (older isp-tester-tsmon) */
	reps: {},        /* group -> times of its last reports sent towards the ISP (see tsm_read) */
	jrn: [], jrn_s: 0, jrn_pid: null, jrn_on: false, jrn_t: null, jrn_out: null,   /* IGMP journal (jrn_ingest) */
	jrn_gaps: [], jrn_drops: 0,   /* times it may lack messages of (jrn_whole) */
	join_s: 0, join_q: [],
	peek_until: 0, peek_m: 0 };   /* read every second until then (channel change, see tsm_peek) */
/* s the helper's output is read every second after a channel change or a
 * start/stop of the stream: the new channel and its name (SDT, sent every
 * <= 2 s) are known 1-3 s after the switch, not at the next tick (10 s) */
const PEEK_S = 15;

/* the quality events of the last warn_window, by type: the reason shown */
function tsq_seen(type, t) {
	(tsq.q_recent ??= {})[type] = t;
}
function tsq_recent_reason() {
	let r = tsq.q_recent ?? {}, from = now() - C.cfg.warn_window;
	if ((r.ts_errors ?? 0) >= from) return 'ts_errors';
	if ((r.stream_jitter ?? 0) >= from) return 'ts_jitter';
	if ((r.tr290 ?? 0) >= from) return 'ts_tr290';
	/* from before the collector started (read back from the log) */
	return 'ts_quality';
}
/* channel names: db = group -> { name, provider, sid, ts } learned from the
 * streams (or { name: null, why, ts } when a stream carries none) */
let chn = { db: {}, err: null };

/*
 * What a group carries, from the stream itself (the helper reads its PMT,
 * sent in the clear also on scrambled channels): 'tv' (video), 'radio'
 * (audio only) or 'data' (neither: a data carousel with the programme guide
 * or a software update, or no MPEG-TS at all - service announcements).
 * null = not known yet (no helper, the PMT not read yet). Decides "data
 * fetch of a decoder in standby or a channel" by content, on any operator:
 * its groups, bitrates and names differ (one sends the guide on 224.x at
 * 0.8 Mbit/s, the nightly update on 239.x at 2-3 Mbit/s, without a name).
 * A channel named by hand is one.
 */
function grp_kind(grp) {
	if (grp == null) return null;
	return chn.db[grp]?.kind ?? (C.cfg.iptv.channels[grp] ? 'tv' : null);
}

function is_data(grp) { return grp_kind(grp) == 'data'; }
function is_av(grp) { let k = grp_kind(grp); return k == 'tv' || k == 'radio'; }

/* ------------------------------------------------------------------ IGMP */

/* multicast groups joined on dev, from /proc/net/igmp (the proxy joins the
 * groups the decoders asked for on its upstream interface) */
function igmp_groups(dev) {
	let data = fs.readfile(`${PROC}/net/igmp`);
	if (data == null) return null;

	/* the address is printed in host byte order. Every IGMP device has joined
	 * 224.0.0.1 (all hosts), which tells little-endian (010000E0) from
	 * big-endian (E0000001, e.g. ath79) */
	let le = null;
	if (match(data, /[ \t]010000E0[ \t]/)) le = true;
	else if (match(data, /[ \t]E0000001[ \t]/)) le = false;

	let cur = null, out = { found: false, ver: null, groups: [] };
	for (let line in split(data, '\n')) {
		let f = split(trim(line), /\s+/);
		if (!length(f) || f[0] == '' || f[0] == 'Idx') continue;
		if (match(f[0], /^[0-9]+$/) && length(f) >= 2) {
			/* "%-10s:" - a name of 10+ characters (br-lan.387) has the colon attached */
			cur = replace(f[1], /:$/, '');
			if (cur == dev) {
				out.found = true;
				let v = f[length(f) - 1];
				out.ver = match(v, /^V[123]$/) ? v : null;
			}
			continue;
		}
		if (cur != dev || !match(f[0], /^[0-9A-Fa-f]{8}$/)) continue;

		let g = hex(f[0]), lo = g & 255;
		let rev = (le != null) ? le : (lo >= 224 && lo <= 239);
		let ip = rev
			? sprintf('%d.%d.%d.%d', lo, (g >> 8) & 255, (g >> 16) & 255, (g >> 24) & 255)
			: sprintf('%d.%d.%d.%d', (g >> 24) & 255, (g >> 16) & 255, (g >> 8) & 255, g & 255);
		if (mc_ignored(ip)) continue;   /* link-local, SSDP, SLP */
		push(out.groups, ip);
	}
	return out;
}

/* an MDB entry that stands for a home device watching a channel: learned
 * (not static) on a port toward the home. Entries on the ISP-side port
 * (reports seen from the operator's side, its router port), the bridge's
 * own joins (port = the bridge) and static ones say nothing about the
 * decoders - counted, a switched-off decoder was "still subscribed" */
function mdb_downstream(e) {
	return valid_dev(e?.port) && e.port != vl.upstream && e.port != vl.bridge &&
		e.state != 'permanent' && e.state != 'static' && index(vl.ports, e.port) >= 0;
}

/* channels subscribed on one port (decoders behind it) */
function port_groups(port) {
	let out = [];
	for (let e in (vl.mdb ?? []))
		if (e.port == port && mdb_downstream(e) && index(out, e.grp) < 0) push(out, e.grp);
	return out;
}

function igmp_poll() {
	if (!C.cfg.iptv.enabled || !C.cfg.iptv.igmp) return;
	let g;
	if (C.cfg.iptv.vlan) {
		/* bridged VLAN: the channels are the groups the bridge forwards on it */
		if (vl.mdb == null) return;
		let seen = {};
		g = { found: true, ver: null, groups: [] };
		for (let e in vl.mdb)
			if (mdb_downstream(e) && !seen[e.grp]) { seen[e.grp] = true; push(g.groups, e.grp); }
	}
	else {
		if (!C.cfg.iptv.igmp_dev) return;
		g = igmp_groups(C.cfg.iptv.igmp_dev);
	}
	if (!g) return;

	igmp.found = g.found;
	igmp.version = g.ver;
	let cur = sort(g.groups);
	if (igmp.groups != null && join(',', cur) != join(',', igmp.groups)) {
		igmp.last_change = now();
		tsq.peek_until = mono() + PEEK_S;
		push(igmp.hist, { ts: now(), before: igmp.groups, after: cur });
		if (length(igmp.hist) > 20) igmp.hist = slice(igmp.hist, -20);
	}
	if (length(cur)) igmp.seen = true;
	let j = {};
	for (let x in cur) j[x] = igmp.joined[x] ?? (igmp.groups == null ? 0 : now());
	igmp.joined = j;
	igmp.groups = cur;
}

/*
 * What IGMP did around a freeze that started at `from` (called when the
 * stream comes back):
 *   zap    - other groups after than before: a channel change, not a fault
 *   left   - the membership was dropped when the data stopped (and joined
 *            again): IGMP timeout
 *   joined - subscribed when the data stopped (also when the decoder left
 *            and joined the same channel later, retrying): the data just
 *            stopped coming
 */
function igmp_classify(from) {
	if (!C.cfg.iptv.igmp || !(C.cfg.iptv.igmp_dev || C.cfg.iptv.vlan) || igmp.groups == null) return null;
	/* the group change that causes a freeze comes within a sample or two of it */
	let rel = filter(igmp.hist, (h) => h.ts >= from - 3);
	if (!length(rel))
		return length(igmp.groups) ? 'joined' : null;

	let before = rel[0].before, after = igmp.groups;
	/* dropped when the data stopped (a timeout comes with the stop), not
	 * seconds later: many decoders leave and join the same channel again
	 * when no data comes - an operator-side stop was "IGMP timeout at home"
	 * (stall_igmp_left, weight 3 for the home side) */
	/* h.ts is when the change was read, up to one sample after it happened
	 * (sample_interval with the fast sampler, else the main interval) */
	/* (iptv_fast() is declared further down: ucode does not hoist it) */
	let step = (C.cfg.iptv.sample_interval > 0) ? C.cfg.iptv.sample_interval : C.cfg.interval;
	let lim = from + C.cfg.iptv.stall_after + step + 2;
	let emptied = length(filter(rel, (h) => !length(h.after) && h.ts <= lim)) > 0;
	/* a channel change that stops the stream comes with the stop (the
	 * decoder leaves the old group as it joins the new one). A change
	 * seconds later is the viewer reacting to a freeze (a frozen picture,
	 * channel up and back): it was taken for the cause, the freeze was
	 * "a channel change - ignored" and left out of the analysis */
	let zap = filter(rel, (h) => h.ts <= from + step + 2);
	let last = length(zap) ? zap[length(zap) - 1].after : [];
	/* the channel that stopped is joined now and no other channel was joined
	 * with the stop: no channel change. A guide group coming or going, another
	 * decoder switched off, or the channel itself dropped (an IGMP timeout)
	 * while a guide stays joined read as one, and the freeze was left out */
	let w = iptv.watch;
	/* (or it was still joined then: switched away from the frozen picture later) */
	let here = w != null && index(after, w) >= 0;
	let same = (here || (w != null && index(last, w) >= 0)) && !length(filter(last, (g) => index(before, g) < 0 && !is_data(g)));
	if (!same && length(zap) && length(before) && length(last) && join(',', before) != join(',', last))
		return 'zap';
	if (same && here && length(filter(rel, (h) => h.ts <= lim && index(h.before, w) >= 0 && index(h.after, w) < 0))) return 'left';
	if (emptied || !length(before)) return 'left';
	/* left and joined again later: subscribed when the data stopped */
	return length(after) ? 'joined' : null;
}

function proxy_process() {
	/* the proxy found last time is still running: no scan of all of /proc */
	if (igmp.proxy != null && igmp.pid != null &&
	    trim(fs.readfile(`${PROC}/${igmp.pid}/comm`) ?? '') == igmp.proxy)
		return { name: igmp.proxy, pid: igmp.pid };
	/* no proxy seen since the start (bridged IPTV needs none): look once a
	 * minute only; nothing is reported until one has been seen */
	/* monotonic: after the clock was set back it would not look for an hour */
	let t = mono();
	if (!igmp.proxy_seen && igmp.scan_ts != null && t - igmp.scan_ts < 60) return null;
	igmp.scan_ts = t;
	for (let pid in (fs.lsdir(PROC) ?? [])) {
		if (!match(pid, /^[0-9]+$/)) continue;
		let c = trim(fs.readfile(`${PROC}/${pid}/comm`) ?? '');
		if (index(PROXIES, c) >= 0) return { name: c, pid };
	}
	return null;
}

function sample_proxy() {
	if (!C.cfg.iptv.enabled || !C.cfg.iptv.igmp) return;
	let p = proxy_process();
	let t = now();

	/* (stopped before this run began, see boot.uc left_open) */
	let was = (p && !igmp.proxy_seen) ? C.left_open?.('proxy_down', 'proxy_up', 'proxy') : null;
	if (was)
		C.emit('warn', 'iptv', 'proxy', 'proxy_up', { name: p.name, dur: t - was.ts });
	else if (p && igmp.proxy == null && igmp.proxy_seen)
		C.emit('warn', 'iptv', 'proxy', 'proxy_up', { name: p.name, dur: t - igmp.proxy_since });
	else if (p && igmp.proxy != null && p.pid != igmp.pid)
		C.emit('warn', 'iptv', 'proxy', 'proxy_restart', { name: p.name });
	else if (!p && igmp.proxy != null) {
		C.emit('err', 'iptv', 'proxy', 'proxy_down', { name: igmp.proxy });
		igmp.proxy_since = t;
	}

	if (p) {
		igmp.proxy_seen = true;
		igmp.last_name = p.name;
		igmp.pid = p.pid;
	}
	igmp.proxy = p?.name;
}


/* ------------------------------------------------------- decoder DHCP */

/*
 * The decoders get their address from the operator: in the IPTV VLAN the
 * router only bridges, so their lease is nowhere in the router (no dnsmasq
 * lease, nothing in the system log). tsmon, which listens on that VLAN
 * anyway, notes the operator's DHCP replies (-D: OFFER, ACK, NAK; ACK with
 * the address, lease time, server). When the router itself gives the
 * decoders their address (routed IPTV), dnsmasq-dhcp's DHCPACK / DHCPNAK
 * lines in the system log are used for the decoders named in the settings.
 *   dhcp_lease      first lease seen (info)
 *   (renewal)       counted, not logged
 *   dhcp_new        an OFFER before the ACK: the decoder asked for an address
 *                   from scratch (restarted, or lost its lease)
 *   dhcp_ip_change  another address than before (warn)
 *   dhcp_nak        the server refused (warn)
 *   dhcp_late       renewed after the lease had run out (warn)
 *   dhcp_expired    lease ran out, no renewal seen, decoder still there (warn)
 */
let dhl = { pid: null, seq: 0, mac: {},
	from: null, read_t: null };   /* since when this helper listens, its last report read */

/* was the decoder's lease watched without a break since its last ACK? The
 * helper sees the renewals only while it runs: one that came while it was
 * restarting made the lease "run out" (dhcp_expired, dhcp_late - warnings that
 * count against the operator). dnsmasq's log has no such gap */
function dhcp_watched(s, t) {
	if (s.via != 'vlan') return true;
	return !(dhl.from != null && s.last_ack != null && dhl.from > s.last_ack) &&
		!(dhl.read_t != null && t - dhl.read_t > 30);
}
/* decoders seen in the IPTV VLAN (see dec_poll) */
let dec = { list: {}, err: null, t: 0, shared: {}, t0: null };
/* the decoders' own IGMP messages, seen by tsmon -M on the port towards the
 * ISP (reports and leaves go there): hosts = mac -> { groups: { grp: time
 * of its last report }, last, leave: time of its last leave, leave_grp }.
 * The bridge's multicast table knows only "group -> port": two decoders
 * behind one port (a switch) could not be told apart - one in standby
 * looked on while the other one watched. off = the helper does not know -M
 * (an older isp-tester-tsmon). rep = mac -> its last report seen: the
 * helper forgets a group not reported for 10 min, the time of the report
 * stays here */
let mem = { hosts: null, ts: null, off: false, rep: {} };

/* tsmon's members, with its ages turned into times */
function mem_ingest(r, t) {
	if (type(r?.members) != 'array') { mem.hosts = null; return; }
	let out = {};
	for (let x in r.members) {
		let mac = lc(`${x?.mac ?? ''}`);
		if (!match(mac, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/)) continue;
		let gs = {};
		for (let g in (type(x.groups) == 'array' ? x.groups : []))
			if (valid_group(g?.grp) && !mc_ignored(g.grp)) gs[g.grp] = int(t - (+g.age || 0) + 0.5);
		/* a leave of no channel (SSDP, SLP: a UPnP stack that leaves and joins
		 * again while the decoder watches) is no switch-off, and it hid the
		 * time of the real leave of its channel (an older helper keeps only
		 * the last one) */
		let lv = (type(x.leave) == 'object' && valid_group(x.leave.grp) && !mc_ignored(x.leave.grp)) ? x.leave : null;
		out[mac] = { groups: gs, last: int(t - (+x.age || 0) + 0.5), ver: x.ver,
			leave: lv ? int(t - (+lv.age || 0) + 0.5) : null, leave_grp: lv?.grp };
		for (let g, ts in gs) if (ts > (mem.rep[mac] ?? 0) && ts <= t) mem.rep[mac] = ts;
	}
	for (let mac, ts in mem.rep) if (out[mac] == null && t - ts > 86400) delete mem.rep[mac];
	mem.hosts = out;
	mem.ts = t;
}

/* the decoder as its IGMP shows it: null when the helper does not report
 * the members, or this decoder sent nothing since it started (a decoder that
 * watches answers the next query; until then the port is judged as before) */
function mem_host(mac) {
	if (mem.hosts == null || mem.ts == null || now() - mem.ts > 30) return null;
	return mem.hosts[mac];
}

/* the groups it reported recently: a decoder that watches answers every
 * query (the router's own when it asks, else the operator's) */
function mem_active(h, t) {
	let lim = 2 * (C.querier_query() ?? igmpq_expected()) + ((igq.max_resp > 0) ? igq.max_resp / 10.0 : 10) + 20;
	let out = [];
	for (let g, ts in (h?.groups ?? {})) if (t - ts <= lim) push(out, g);
	return sort(out);
}

/* it left its groups: a leave newer than every report of it seen, not
 * only than the groups the helper still lists. With IGMPv2 a decoder keeps
 * quiet when another one behind the same switch already answered the query
 * for the same channel (report suppression), so it may send no report for
 * more than the helper's 10 min: its channel was forgotten, the leave of its
 * last zap was the newest thing left, and it was logged as switched off while
 * it watched. Strictly newer: a zap sends the leave and the new report in the
 * same second */
function mem_left(mac, h) {
	if (h?.leave == null) return false;
	for (let g, ts in h.groups) if (ts >= h.leave) return false;
	return h.leave > (mem.rep[mac] ?? 0);
}

function dhcp_src(mac) {
	return C.cfg.iptv.dec_labels[mac] || mac;
}

/* a DISCOVER at the end of the lease (± 1 min, or 5 % of a long one) or at
 * T2 (7/8 of it): the decoder's own schedule, not a boot */
function dhcp_on_schedule(s, t) {
	if (s.last_ack == null || !(s.lease > 0)) return false;
	let gap = t - s.last_ack, tol = max(60, s.lease * 0.05);
	return absf(gap - s.lease) <= tol || absf(gap - s.lease * 0.875) <= tol;
}

function dhcp_seen(x, via) {
	let mac = lc(`${x.mac ?? ''}`);
	if (!match(mac, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/)) return;
	let t = (type(x.t) == 'int' && x.t > 0) ? x.t : now();
	let s = dhl.mac[mac] ??= { mac, ip: null, acks: 0, renew: 0, changes: 0, naks: 0, offer_t: null, last_ack: null,
		lease: null, server: null, expired: false, via };
	let src = dhcp_src(mac);
	s.via = via;
	/* an OFFER answers a DISCOVER: the decoder asks from scratch (booted) -
	 * unless it comes when its lease runs out (or at T2): some decoders (the
	 * JAMBOX ones with the operator's 1 h lease) never renew, they let the lease
	 * end and ask anew, on the hour, also in standby. Each of those was a
	 * "decoder asked for an address anew (restart or lost lease)" every hour
	 * and a proof of a restart for any silence around it */
	if (x.type == 2) {
		s.offer_t = t;
		s.cyc = dhcp_on_schedule(s, t);
		if (!s.cyc) s.boot_t = t;
		return;
	}
	if (x.type == 6) {
		s.naks++;
		C.emit('warn', 'iptv', src, 'dhcp_nak', { mac, ip: s.ip, server: x.server, via });
		return;
	}
	if (x.type != 5 || !match(`${x.ip ?? ''}`, /^[0-9.]+$/) || x.ip == '0.0.0.0') return;
	/* an ACK off the renewal schedule (before T1: the server's option 58,
	 * else half the lease) is a
	 * decoder that booted and asked for its old address (INIT-REBOOT, no
	 * OFFER). A renewal is not: it was taken for a restart proof, and every
	 * renewal at the end of the normal silence between two IGMP reports
	 * with a stall in it was logged as a restart */
	/* (with a T1 shorter than half the lease every renewal was a "boot") */
	let ren = (s.t1 > 0 && s.t1 < (s.lease ?? 0)) ? s.t1 : (s.lease ?? 0) * 0.5;
	/* tsmon tells it from the ACK itself (ciaddr): a renewal has it set, a
	 * start not. Trusted only once a renewal of this decoder came with it
	 * set - a server that never copies it would make every ACK a start.
	 * Without it (dnsmasq log, an older helper) by the schedule above */
	if (x.renew === true) s.ci_ok = true;
	let start = (s.ci_ok && x.renew === false) ? true : (s.ci_ok && x.renew === true) ? false : null;
	let fresh = s.offer_t != null && t - s.offer_t <= 15;
	s.offer_t = null;
	/* (an address asked for anew on the lease schedule has no ciaddr either:
	 * no boot) */
	if (!(fresh && s.cyc) && (start === true ||
	    (start == null && s.last_ack != null && s.lease && t - s.last_ack > 30 && t - s.last_ack < ren * 0.9)))
		s.boot_t = t;
	if (s.ip == null)
		C.emit('info', 'iptv', src, 'dhcp_lease', { mac, ip: x.ip, lease: x.lease, server: x.server, router: x.router, via });
	else if (x.ip != s.ip) {
		s.changes++;
		C.emit('warn', 'iptv', src, 'dhcp_ip_change', { mac, from: s.ip, to: x.ip, lease: x.lease, server: x.server, via });
	}
	/* an OFFER before it, on the lease schedule (see above): its normal way
	 * of keeping the address - counted as a renewal, not logged */
	else if (fresh && s.cyc) { s.renew++; s.rebind = (s.rebind ?? 0) + 1; }
	/* an OFFER before it: the decoder started from scratch - after a night
	 * switched off its lease ran out, and every such morning start was a
	 * "renewed too late" (warning, counted against the operator) */
	else if (fresh)
		C.emit('info', 'iptv', src, 'dhcp_new', { mac, ip: x.ip, lease: x.lease, via });
	/* nor a start with INIT-REBOOT (asks for its old address, no OFFER):
	 * seen by ciaddr, else by it being switched off meanwhile or on again
	 * only shortly ago (without membership data "on" comes with its first
	 * frame, before the ACK) */
	else if (s.lease && s.last_ack != null && t - s.last_ack > s.lease + 5 && start !== true && dhcp_watched(s, t) &&
	         !dec.list[mac]?.off && !(dec.list[mac]?.on_t != null && t - dec.list[mac].on_t <= 120)) {
		s.renew++;
		/* not known to have been on the whole time (no decoder data: routed
		 * IPTV, decoder detection off) and no ciaddr proof of a renewal: it
		 * may just have been switched off overnight - noted only (unk), not
		 * counted against the operator (every morning start was a warning) */
		let unk = start !== false && dec.list[mac] == null;
		C.emit(unk ? 'info' : 'warn', 'iptv', src, 'dhcp_late', { mac, ip: x.ip, late: t - s.last_ack - s.lease, lease: s.lease, via,
			unk: unk ? 1 : null });
	}
	else s.renew++;
	s.acks++;
	s.ip = x.ip;
	s.last_ack = t;
	s.lease = (x.lease > 0) ? x.lease : null;
	s.t1 = (x.t1 > 0) ? x.t1 : null;
	s.server = x.server ?? s.server;
	s.expired = false;
}

/* new entries of tsmon's DHCP ring (numbered per helper process) */
function dhcp_ingest(r) {
	if (!C.cfg.iptv.dhcp || type(r?.dhcp) != 'array') return;
	if (r.pid != dhl.pid) { dhl.pid = r.pid; dhl.seq = 0; dhl.from = tsq.started || now(); }
	dhl.read_t = now();
	for (let x in r.dhcp) {
		if (type(x?.seq) != 'int' || x.seq <= dhl.seq) continue;
		dhl.seq = x.seq;
		dhcp_seen(x, 'vlan');
	}
}

/* routed IPTV: "DHCPACK(br-iptv) 10.1.2.3 aa:bb:cc:dd:ee:ff name"; with
 * dnsmasq's extra DHCP logging (logdhcp) the transaction number comes first */
function dhcp_log_line(l) {
	let m = match(l.msg, /^([0-9]+ )?DHCP(ACK|NAK)\([^)]*\) ([0-9.]+) ([0-9a-fA-F:]{17})/);
	if (!m) return false;
	let mac = lc(m[4]);
	if (C.cfg.iptv.dec_labels[mac] == null) return true;
	dhcp_seen({ t: l.ts, type: m[2] == 'ACK' ? 5 : 6, mac, ip: m[3] }, 'dnsmasq');
	return true;
}

function dhcp_tick() {
	if (!C.cfg.iptv.dhcp) return null;
	let t = now(), out = [];
	/* a decoder gone for good (another box now): listed with its old lease
	 * until the collector restarted */
	for (let mac in keys(dhl.mac)) {
		let s = dhl.mac[mac];
		if (s.last_ack != null && t - s.last_ack > 7 * 86400 + (s.lease ?? 0) && dec.list[mac] == null && C.cfg.iptv.dec_labels[mac] == null) delete dhl.mac[mac];
	}
	for (let mac, s in dhl.mac) {
		let d = dec.list[mac];
		/* not for a decoder switched off: in standby (still in the MAC table
		 * by its stray frames) it may well not renew - that is no fault of the
		 * operator's DHCP (it was a dhcp_bad against the operator) */
		if (s.lease && s.last_ack != null && !s.expired && t - s.last_ack > s.lease + 30 && dhcp_watched(s, t) &&
		    d?.present !== false && !d?.off) {
			s.expired = true;
			/* without decoder data it cannot be told from a decoder switched
			 * off for the night: noted only (unk), not counted against the operator */
			s.unk = d == null;
			C.emit(d == null ? 'info' : 'warn', 'iptv', dhcp_src(mac), 'dhcp_expired', { mac, ip: s.ip, lease: s.lease, last: s.last_ack,
				unk: d == null ? 1 : null });
		}
		push(out, { mac, label: C.cfg.iptv.dec_labels[mac] ?? '', ip: s.ip, lease: s.lease, server: s.server, last_ack: s.last_ack,
			acks: s.acks, renew: s.renew, changes: s.changes, naks: s.naks,
			/* (probably just switched off: no problem, it was shown in red) */
			expired: s.expired && !s.unk, via: s.via });
	}
	return out;
}


/* ------------------------------------------------------------ IPTV VLAN */

/*
 * The bridge's multicast table without a `bridge mdb show` every second
 * (A1b). With ucode-mod-rtnl a listener on RTNLGRP_MDB is told of every
 * entry added or removed (RTM_NEWMDB / RTM_DELMDB; ucode does not parse
 * their contents, the notice is enough): the table is read again at the
 * next sample after a change, and for the entries' timers (port_timers:
 * left or ran out) every MDB_TIMERS s while a channel is listed, every
 * MDB_RESYNC s otherwise. A change found by a read without a notice before
 * it means the notices do not come (an older ucode): then every second, as
 * before. `bridge monitor mdb` was not used: its output comes through a
 * pipe that ucode can only read with stdio, which may keep lines back.
 */
const MDB_TIMERS = 5, MDB_RESYNC = 60;
let mdbw = { on: false, tried: false, dirty: true, m: null, list: null, sig: null, miss: 0, n: 0, l: null, rt: null, read: bridge_mdb };

function mdb_listen() {
	if (mdbw.tried) return mdbw.on;
	mdbw.tried = true;
	let rt;
	try { rt = mdbw.rt ?? require('rtnl'); } catch (e) { return false; }
	if (type(rt?.listener) != 'function' || rt.const?.RTNLGRP_MDB == null) return false;
	try {
		/* (a change read just before its notice was dispatched is no proof that
		 * none come: two of those in all the weeks of a run ended the listening) */
		mdbw.l = rt.listener(() => { mdbw.dirty = true; mdbw.miss = 0; }, [ rt.const.RTM_NEWMDB, rt.const.RTM_DELMDB ], [ rt.const.RTNLGRP_MDB ]);
	} catch (e) { mdbw.l = null; }
	mdbw.on = mdbw.l != null;
	return mdbw.on;
}

/* the entries without their timers: what a notice is about */
function mdb_sig(list) {
	return join(',', sort(map(list ?? [], (e) => `${e.grp}|${e.port}|${e.vid}|${e.state}`)));
}

function mdb_read(br, vid) {
	let m = mono();
	mdb_listen();
	let every = !mdbw.on ? 0 : length(mdbw.list ?? []) ? MDB_TIMERS : MDB_RESYNC;
	if (mdbw.list != null && !mdbw.dirty && m - mdbw.m < every - 0.2)
		return filter(mdbw.list, (e) => e.vid == null || e.vid == vid);
	let noticed = mdbw.dirty;
	mdbw.dirty = false;
	let l = mdbw.read(br);
	if (l == null) { mdbw.dirty = true; return null; }
	let sig = mdb_sig(l);
	/* changed with no notice: the notices do not come here */
	if (mdbw.on && mdbw.sig != null && sig != mdbw.sig && !noticed && ++mdbw.miss >= 2) mdbw.on = false;
	mdbw.sig = sig;
	mdbw.list = l;
	mdbw.m = m;
	mdbw.n++;
	return filter(l, (e) => e.vid == null || e.vid == vid);
}

/*
 * IPTV VLAN that is only bridged (eth1 -> br -> lan ports, the decoders get
 * their address from the ISP): there is no network device carrying only IPTV,
 * so the bitrate comes from the bridge's per-VLAN counters. The kernel keeps
 * them off by default; they are switched on here (bridge vlan_stats_enabled,
 * the same as `ip link set <br> type bridge vlan_stats_enabled 1`).
 * Unless vlan_stats_per_port is on, all ports show the same, VLAN-wide
 * counter: its RX is what entered the VLAN, i.e. the stream from the ISP.
 */

/* the helper's per-VLAN counters (tsmon -B) in the shape of `bridge -j -s
 * vlan show vid N`; null = not there or older than 3 s */
const TSQ_VLAN = `${VARDIR}/tsmon.vlan`;
let vsr = { n: 0, path: TSQ_VLAN, last: null, same: false };
function vs_read(vid) {
	if (!tsq.proc || tsq.no_b || !C.cfg.iptv.vlan) return null;
	let data = fs.readfile(vsr.path);
	vsr.same = data != null && data == vsr.last;
	vsr.last = data;
	if (data == null) return null;
	let lines = split(data, '\n');
	let t = match(lines[0] ?? '', /^ts ([0-9]+)$/);
	if (!t || absf(now() - +t[1]) > 3) return null;
	let out = [];
	for (let i = 1; i < length(lines); i++) {
		let f = split(lines[i], ' ');
		if (length(f) != 5 || !valid_dev(f[0])) continue;
		push(out, { ifname: f[0], vlans: [ { vid, rx_bytes: +f[1], rx_packets: +f[2], tx_bytes: +f[3], tx_packets: +f[4] } ] });
	}
	vsr.n++;
	return out;
}

function vlan_sample() {
	let vid = C.cfg.iptv.vlan;
	if (!BRIDGE) { vl.error = 'no_bridge_tool'; vl.cnt = null; return; }

	/* from the helper when it writes them (no process), else `bridge` */
	let j = vs_read(vid);
	vl.same = j != null && vsr.same;
	j ??= bridge_json(`-s vlan show vid ${vid}`);
	if (j == null) { vl.error = 'bridge_failed'; vl.cnt = null; return; }

	let ports = [], st = {};
	for (let e in j) {
		if (!valid_dev(e?.ifname)) continue;
		for (let v in (e.vlans ?? [])) {
			/* with -s the VLAN is "vid", without it "vlan" (+ "vlanEnd") */
			let lo = v.vid ?? v.vlan, hi = v.vlanEnd ?? lo;
			if (vid < lo || vid > hi) continue;
			push(ports, e.ifname);
			st[e.ifname] = v;
		}
	}

	/* which bridge and which port leads to the ISP: worked out again only
	 * when the ports of the VLAN change, else once a minute (this runs every
	 * second; the sysfs reads per port were most of its work) */
	let key = join(',', ports), mt = mono();
	if (key != vl.key || mt - (vl.topo_m ?? 0) >= 60) {
		vl.key = key;
		vl.topo_m = mt;
		/* the bridge itself is listed when it is a member too (br.387 exists) */
		let br = C.cfg.iptv.bridge || null;
		if (!br)
			for (let p in ports) {
				let m = base(fs.readlink(`${SYSNET}/${p}/master`));
				/* the name goes into bridge commands run by a shell: kernel
				 * names may hold characters the shell would act on */
				if (valid_dev(m)) { br = m; break; }
			}
		vl.bridge = br;
		vl.ports = filter(ports, (p) => p != br);
		/* routers where every port is a switch (DSA) port: the one named "wan" */
		vl.upstream = C.cfg.iptv.upstream || filter(vl.ports, is_uplink)[0] ||
			filter(vl.ports, (p) => match(p, /^wan/))[0] || null;
		/* the ISP's frames come untagged when the VLAN is the port's PVID:
		 * the helper must take frames without a tag too (tsmon -u) */
		vl.untagged = false;
		if (valid_dev(vl.upstream))
			for (let e in (bridge_json(`vlan show dev ${vl.upstream}`) ?? []))
				for (let v in (e?.vlans ?? [])) {
					let lo = v.vlan ?? v.vid, hi = v.vlanEnd ?? lo;
					if (vid >= lo && vid <= hi && index(v.flags ?? [], 'PVID') >= 0) vl.untagged = true;
				}

		if (br) {
			let on = rd(br, 'bridge/vlan_stats_enabled');
			if (on == '0') {
				fs.writefile(`${SYSNET}/${br}/bridge/vlan_stats_enabled`, '1');
				on = rd(br, 'bridge/vlan_stats_enabled');
			}
			vl.stats = on;
		}
	}
	let br = vl.bridge;

	if (!length(vl.ports)) { vl.error = 'vlan_not_found'; vl.cnt = null; return; }

	/* upstream port's RX (equals the VLAN-wide counter unless per-port) */
	let s = vl.upstream ? st[vl.upstream] : null;
	if (!s || s.rx_bytes == null)
		for (let p in vl.ports)
			if (st[p]?.rx_bytes != null && (!s || st[p].rx_bytes > s.rx_bytes)) s = st[p];

	vl.cnt_up = s != null && vl.upstream != null && s === st[vl.upstream];
	if (s?.rx_bytes == null) { vl.error = 'no_stats'; vl.cnt = null; }
	else { vl.error = (vl.stats == '0') ? 'stats_off' : null; vl.cnt = { b: s.rx_bytes, p: s.rx_packets ?? 0 }; }

	/* what the bridge sent on to the home ports (all their traffic, IPTV
	 * and the rest): a stream that reaches none of them is watched by
	 * nobody (see unwatched). Only with a known ISP-side port */
	if (vl.cnt && valid_dev(vl.upstream)) {
		let d = null;
		for (let p in vl.ports) {
			if (p == vl.upstream) continue;
			let x = num(rd(p, 'statistics/tx_bytes'), null);
			if (x != null) d = (d ?? 0) + x;
		}
		vl.cnt.d = d;
		/* everything the ISP's port received (see from_isp). Not a switch
		 * port's: sysfs misses there what the chip forwards by itself */
		vl.cnt.u = vl.sw(vl.upstream) ? null : num(rd(vl.upstream, 'statistics/rx_bytes'), null);
	}

	vl.mdb = (br && C.cfg.iptv.igmp) ? mdb_read(br, vid) : null;
	vl.mdb_m = mdbw.m;
}

/* ------------------------------------------------------------- decoders */

/*
 * Decoder restarts, so "the decoder restarted" is not taken for "the
 * stream vanished". In a bridged IPTV VLAN the decoders get their address
 * from the ISP, so the router has no neighbour entry for them; what it has
 * is the bridge's MAC table (bridge -s fdb: which MAC is behind which port,
 * and how many seconds ago a frame came from it). Every MAC learned in the
 * IPTV VLAN on a port other than the one to the ISP is a decoder; names
 * come from the settings. Signals, strongest first:
 *   link  - the port it is on went down (decoder directly on the port)
 *   fdb   - its entry vanished from the table and came back
 *   quiet - nothing from it for dec_silence s while the stream it watched
 *           stopped, then frames again (behind a switch the port stays up)
 *           and a trace of its start (its DHCP, see dec_quiet_proof)
 * Back within dec_off s: decoder_restart; longer: decoder_off / decoder_on.
 */

/* s: a decoder directly on a port whose link is down that long is off */
const DEC_LINK_OFF = 120;

/* does the bridge tool take "vlan" in fdb show: null = not known yet */
let fdb_vlan = null;

/*
 * The bridge's MAC table without a process (A1a): one RTM_GETNEIGH dump
 * (family AF_BRIDGE, filtered by the kernel to this bridge: NDA_MASTER)
 * through ucode-mod-rtnl, shared by everything that asks in the same
 * second (the decoders, the MACs of the other VLANs, one port's devices).
 * The entries in the shape of `bridge -j -s fdb show`: state permanent /
 * static, flags self, updated in seconds (the kernel gives clock ticks,
 * USER_HZ = 100, as iproute2 divides them). null = no ucode-mod-rtnl or the
 * dump failed: `bridge` is run as before. The VLAN is filtered here (the
 * kernel's dump has no VLAN filter, iproute2 filters it the same way).
 * A listener on the neighbour group was not used: it would wake the
 * collector for every MAC learned anywhere in the LAN.
 */
let fdbr = { rt: null, m: null, br: null, list: null };
const NUD_NOARP = 0x40, NUD_PERMANENT = 0x80, NTF_SELF = 0x02;

function fdb_rtnl(br) {
	if (fdbr.rt === false) return null;
	if (fdbr.rt == null) {
		try { fdbr.rt = require('rtnl'); } catch (e) { fdbr.rt = false; return null; }
		if (type(fdbr.rt?.request) != 'function' || !fdbr.rt.const) { fdbr.rt = false; return null; }
	}
	let m = mono();
	if (fdbr.list && fdbr.br == br && m - fdbr.m < 1) return fdbr.list;
	let c = fdbr.rt.const, r;
	try { r = fdbr.rt.request(c.RTM_GETNEIGH, c.NLM_F_DUMP, { family: c.AF_BRIDGE, master: br }); } catch (e) { r = null; }
	if (type(r) != 'array') return null;
	let out = [];
	for (let x in r) {
		if (x?.master != null && x.master != br) continue;
		push(out, { mac: x?.lladdr, ifname: x?.dev, master: x?.master, vlan: x?.vlan,
			state: (x?.state & NUD_PERMANENT) ? 'permanent' : (x?.state & NUD_NOARP) ? 'static' : '',
			flags: (x?.flags & NTF_SELF) ? [ 'self' ] : [],
			updated: (type(x?.cacheinfo?.updated) == 'int') ? int(x.cacheinfo.updated / 100) : null });
	}
	fdbr.m = m; fdbr.br = br; fdbr.list = out;
	return out;
}

/* MAC -> { port, age } of the decoders in the IPTV VLAN */
function dec_fdb() {
	/* only the IPTV VLAN: when it is part of the LAN bridge (br-lan / br-all)
	 * the whole table is every phone and PC at home, read and parsed every
	 * interval for the few decoders in it */
	let j = fdb_rtnl(vl.bridge);
	if (j == null) {
		j = (fdb_vlan !== false) ? bridge_json(`-s fdb show br ${vl.bridge} vlan ${int(C.cfg.iptv.vlan)}`) : null;
		if (j == null && fdb_vlan !== true) {
			j = bridge_json(`-s fdb show br ${vl.bridge}`);
			/* the whole table answers, the filtered one did not: no filter from now on */
			if (j != null && fdb_vlan == null) fdb_vlan = false;
		}
		else if (j != null) fdb_vlan = true;
	}
	if (j == null) return null;
	let out = {};
	for (let e in j) {
		let mac = lc(`${e?.mac ?? ''}`);
		if (!match(mac, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/)) continue;
		/* multicast / local entries, other VLANs, the ISP side */
		if (hex(substr(mac, 0, 2)) & 1) continue;
		if (e.state == 'permanent' || e.state == 'static' || index(e.flags ?? [], 'self') >= 0) continue;
		if (e.master && e.master != vl.bridge) continue;
		if (e.vlan != null && e.vlan != C.cfg.iptv.vlan) continue;
		if (!valid_dev(e.ifname) || e.ifname == vl.upstream || index(vl.ports, e.ifname) < 0) continue;
		out[mac] = { port: e.ifname, age: (type(e.updated) == 'int') ? e.updated : null };
	}
	return out;
}

/*
 * MACs the bridge also has in another VLAN: the switch, a router or an AP on
 * that port (a managed switch sends its loop-detection frames in every VLAN
 * it carries, so its own MAC turns up in the IPTV VLAN every few minutes).
 * They were taken for a decoder that was switched off and on all day. Kept
 * for a day after the last sighting (the entry ages out in between). A MAC
 * named in the settings or that got its address from the operator stays a
 * decoder.
 */
/* (m: monotonic - after the clock was set back it would not look for as long) */
let dec_other = { m: null, seen: {} };
function dec_other_vlans(t) {
	let m = mono();
	if (dec_other.m == null || m - dec_other.m >= 300) {
		dec_other.m = m;
		let j = fdb_rtnl(vl.bridge) ?? bridge_json(`-s fdb show br ${vl.bridge}`);
		for (let e in (j ?? [])) {
			let mac = lc(`${e?.mac ?? ''}`);
			if (e?.vlan != null && e.vlan != C.cfg.iptv.vlan && e.ifname != vl.upstream && index(vl.ports, e.ifname) >= 0)
				dec_other.seen[mac] = t;
		}
		for (let mac, ts in dec_other.seen) if (t - ts > 86400) delete dec_other.seen[mac];
	}
	return dec_other.seen;
}

function dec_not_decoder(mac, other) {
	return other[mac] != null && C.cfg.iptv.dec_labels[mac] == null && !(dhl.mac[mac]?.acks > 0);
}

/* did the stream stop (freeze, lost, off) between from and to? */
function dec_stream_hit(from, to) {
	let evs = C.events();
	for (let i = length(evs) - 1; i >= 0; i--) {
		let e = evs[i];
		if (e.ts < from - 60) break;
		if (e.host) continue;
		if (e.area == 'iptv' && e.ts >= from - 10 && e.ts <= to + 5 &&
		    (e.type == 'stream_stall' || e.type == 'stream_off' || e.type == 'stream_lost')) return true;
	}
	return false;
}

/* when the stream stopped between from and to; null = it did not */
function dec_stream_stop(from, to) {
	let evs = C.events();
	for (let i = length(evs) - 1; i >= 0; i--) {
		let e = evs[i];
		if (e.ts < from - 60) break;
		if (!e.host && e.area == 'iptv' && e.ts >= from && e.ts <= to &&
		    (e.type == 'stream_stall' || e.type == 'stream_off')) return e.ts;
	}
	return null;
}

/* were the operator's IGMP queries missing between from and now? A decoder
 * that only receives sends nothing but its IGMP reports, which answer the
 * queries: without them it goes silent and the bridge forgets it, and when it
 * speaks again (the queries are back, or a channel change) that is no
 * restart - taken for one, the freezes of the silence (the operator's fault)
 * were put down to the decoder and left out of the analysis */
function dec_noquery_hit(from) {
	/* nobody asks on the VLAN (the router's querier in mode router / backup
	 * is the one the decoders answer, not the operator): the same silence */
	if (C.querier_none()) return true;
	/* the router's own querier keeps the decoders talking: the operator's
	 * queries pausing (dropped anyway in mode router) silences nobody.
	 * Judged by who asked when the pause began, not now: in mode backup the
	 * router takes over only after the memberships expired, and the
	 * decoders' silence before that was the operator's pause */
	if (igq.silent && !igq.silent_router) return true;
	let evs = C.events();
	for (let i = length(evs) - 1; i >= 0; i--) {
		let e = evs[i];
		if (e.ts < from - 5) break;
		if (e.d?.router && (e.type == 'igmp_noquery' || e.type == 'igmp_noquery_ok')) continue;
		if (!e.host && (e.type == 'igmp_noquery' || e.type == 'igmp_noquery_ok' ||
		    e.type == 'igmp_no_querier' || e.type == 'igmp_no_querier_ok')) return true;
	}
	return false;
}

/* a "quiet" restart (silence, stream stopped, frames again) needs more than
 * that: a decoder that only watches speaks just when it answers the operator's
 * IGMP query (every ~125 s, plus up to max_resp), so a silence of a minute
 * or two is its normal rhythm, and any stall of the stream in it was taken for
 * a restart. A real restart asks for its address on the way up: a DHCP OFFER /
 * ACK of this decoder between the last frame before the silence and the first
 * one after it. Where the DHCP of this decoder is not seen at all, the silence
 * must be longer than the decoder takes to answer a query - counted from the
 * stop of the stream: while the channel still came, the decoder was on and
 * silent in its usual rhythm (switched off a minute after its last report and
 * talking again a minute later was "restarted, gone 1 min 59 s"). */
function dec_quiet_proof(mac, from, to) {
	let s = dhl.mac[mac];
	/* its DHCP is seen: only a boot of it (OFFER, ACK off the renewal
	 * schedule) in the silence proves a restart */
	if (s != null && (s.last_ack != null || s.boot_t != null))
		return s.boot_t != null && s.boot_t >= from - 5 && s.boot_t <= to + 15;
	/* the decoder answers the querier it hears: the router's own when it is
	 * the one (its interval may differ from the operator's) */
	from = max(from, dec_stream_stop(from, to) ?? from);
	return to - from > (C.querier_query() ?? igmpq_expected()) + ((igq.max_resp > 0) ? igq.max_resp / 10.0 : 10) + 15;
}

/* more than the decoders behind the port (any VLAN: a PC, the switch's own
 * address): a switch. Its link going down is the switch or its cable, not a
 * decoder restart. Read once a minute until known, then every 10 min (a
 * laptop plugged in once made the port a "switch" for good; back to "the
 * decoder alone" after an hour without other devices). An empty
 * table (the link is down, the port flushed) keeps what was known.
 * An unmanaged switch with only the decoder behind it sends nothing of its
 * own: it cannot be told from the decoder directly on the port. */
function dec_port_shared(port) {
	let p = dec.shared[port] ??= { m: null, v: false };
	if (p.m != null && mono() - p.m < (p.v ? 600 : 60)) return p.v;
	p.m = mono();
	let j = fdb_rtnl(vl.bridge);
	j = (j != null) ? filter(j, (e) => e.ifname == port) : bridge_json(`fdb show br ${vl.bridge} brport ${port}`);
	/* the table could not be read: keep what was known (a switch turned
	 * into a decoder on the port for a minute) */
	if (j == null) return p.v;
	let macs = {}, n = 0;
	for (let e in j) {
		let mac = lc(`${e?.mac ?? ''}`);
		if (!match(mac, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/) || (hex(substr(mac, 0, 2)) & 1)) continue;
		if (e.state == 'permanent' || e.state == 'static' || index(e.flags ?? [], 'self') >= 0) continue;
		if (!macs[mac]) { macs[mac] = true; n++; }
	}
	if (!n) return p.v;
	let decs = 0;
	for (let mac, d in dec.list) if (d.port == port) decs++;
	let v = n > max(1, decs);
	/* a switch becomes "the decoder alone" only after an hour without other
	 * devices: a PC or laptop behind it asleep for a while ages out of the
	 * table, and the switch losing power then was logged as the decoder off */
	if (v || !p.v) { p.v = v; p.no = null; }
	else if ((p.no ??= p.m) != null && p.m - p.no >= 3600) { p.v = false; p.no = null; }
	return p.v;
}

/* was this decoder the only one watching? Another port with a channel, or
 * another decoder on its own port that is on: then a freeze while it
 * restarted is the stream's (the bitrate is the whole VLAN's - below
 * min_kbps the others' channels stopped too), not the restart's */
function dec_alone(mac, port) {
	/* (a guide group that a decoder keeps joined in standby is no channel) */
	let chans = (gs) => length(filter(gs, (g) => !is_data(g)));
	for (let p in vl.ports)
		if (p != port && chans(port_groups(p))) return false;
	for (let m, o in dec.list)
		if (m != mac && o.port == port && o.present && !o.off) return false;
	/* another decoder that reports a channel, also behind the same port */
	let t = now();
	for (let m, o in dec.list)
		if (m != mac && !o.off && chans(mem_active(mem_host(m), t))) return false;
	return true;
}

/* the last on/off event of this decoder in this router's log is "off" */
function dec_off_logged(mac) {
	let evs = C.events();
	for (let i = length(evs) - 1; i >= 0; i--) {
		let e = evs[i];
		if (e.host || e.d?.mac != mac) continue;
		if (e.type == 'decoder_off') return true;
		if (e.type == 'decoder_on' || e.type == 'decoder_restart') return false;
	}
	return false;
}

/* is it watching again (on after off)? By its own IGMP: a report after it
 * went off (a decoder that is switched on joins its channel at once). Not
 * known by it: a channel on its port, or anything without membership data */
function dec_watches(mac, port, since, t, mdb_ok) {
	let mh = mem_host(mac);
	if (mh) {
		for (let g in mem_active(mh, t)) if (mh.groups[g] > (since ?? 0)) return true;
		return false;
	}
	return !mdb_ok || length(port_groups(port)) > 0;
}

/* shown as quiet (yellow) only beyond its normal rhythm: a decoder that
 * watches speaks when it answers a query, every ~125 s - with dec_silence
 * (40 s) it was "silent" for most of every two minutes */
function dec_is_quiet(d, t) {
	if (d.quiet_from == null) return false;
	let ask = (C.querier_query() ?? igmpq_expected()) + ((igq.max_resp > 0) ? igq.max_resp / 10.0 : 10) + 15;
	return t - d.quiet_from > max(C.cfg.iptv.dec_silence, ask);
}

function dec_poll() {
	if (!C.cfg.iptv.decoders || !C.cfg.iptv.vlan || !vl.bridge || !BRIDGE) { dec.err = null; return null; }
	let fdb = dec_fdb(), t = now();
	if (fdb == null) { dec.err = 'fdb_failed'; return null; }
	dec.err = null;
	/* the first reading of this run: a decoder silent since before it was off then already */
	dec.t0 ??= t;

	let other = dec_other_vlans(t);
	for (let mac in keys(fdb))
		if (dec_not_decoder(mac, other)) {
			delete fdb[mac];
			delete dec.list[mac];
		}
	for (let mac in keys(dec.list))
		if (dec_not_decoder(mac, other)) delete dec.list[mac];

	for (let mac, x in fdb) {
		let d = dec.list[mac] ??= { mac, present: true, since: t, port: x.port, gone_at: null, quiet_from: null, off: false };
		d.port = x.port;
		d.seen = t;
	}
	/* working membership data: a decoder that watches has a group on its port */
	let mdb_ok = vl.mdb != null && (igmp.seen || rd(vl.bridge, 'bridge/multicast_snooping') == '1');

	for (let mac, d in dec.list) {
		let x = fdb[mac], src = C.cfg.iptv.dec_labels[mac] || mac;
		let link = rd(d.port, 'carrier'), cc = rd(d.port, 'carrier_changes');
		let here = x != null && link != '0';
		let active = here ? t - (x.age ?? 0) : null;

		if (!here) {
			if (d.present) {
				d.present = false;
				/* the port's link went down, also only for less than a tick
				 * (the bridge flushed the port's entries, carrier is up again) */
				let lk = link == '0' || (cc != null && d.cc != null && cc != d.cc);
				/* the last frame, not the moment the entry vanished. Already
				 * off: the time it was switched off stays (a stray frame in
				 * standby moved it, and "back after" was the time since it) */
				if (!d.off) d.gone_at = (link == '0') ? t : (d.last_active ?? t);
				/* behind a switch the link is the switch's or its cable's;
				 * otherwise the entry aged out (300 s of silence: a decoder
				 * that only watches sends nothing between its IGMP reports) or
				 * the bridge flushed it - neither is a restart by itself: judged
				 * as "quiet" when it is back (it was logged as one, "fdb") */
				d.via = (lk && !dec_port_shared(d.port)) ? 'link' : lk ? 'port' : 'aged';
			}
			/* its own link down (decoder directly on the port): a restart takes
			 * the link down only for seconds, so after DEC_LINK_OFF it is off
			 * (unplugged, power) - not shown "not visible" for dec_off */
			let lim = (d.via == 'link' && link == '0') ? min(DEC_LINK_OFF, C.cfg.iptv.dec_off) : C.cfg.iptv.dec_off;
			if (!d.off && t - d.gone_at > lim) {
				d.off = true;
				C.emit('info', 'iptv', src, 'decoder_off', { mac, port: d.port, via: (d.via == 'port') ? 'link' : d.via,
					alone: dec_alone(mac, d.port), left_at: d.grp_left }, d.gone_at);
			}
		}
		else {
			if (!d.present) {
				let dur = max(1, t - d.gone_at);
				d.present = true;
				if (d.off) {
					/* in the table again by a stray frame in standby (DHCP, ARP,
					 * NTP - every few minutes): still off. It was logged as on,
					 * and off again by "leave" below a tick later, with the same
					 * time - a pair for every such frame. Without membership data
					 * the frame is all there is */
					if (dec_watches(mac, x.port, d.gone_at, t, mdb_ok)) {
						C.emit('info', 'iptv', src, 'decoder_on', { mac, port: x.port, dur });
						d.off = false;
						d.on_t = t;
						d.since = t;
					}
				}
				else if (d.via == 'aged') {
					/* back after a silence: a restart only as by "quiet" below
					 * (it was logged as one after every silence of 5 min, with
					 * the whole silence as its time) */
					let from = d.quiet_from ?? d.gone_at, qd = active - from;
					if (qd >= C.cfg.iptv.dec_silence && qd <= C.cfg.iptv.dec_off && dec_stream_hit(from, active) && !dec_noquery_hit(from) &&
					    dec_quiet_proof(mac, from, active))
						C.emit('info', 'iptv', src, 'decoder_restart', { mac, port: x.port, dur: qd, via: 'quiet', stream: true,
							alone: dec_alone(mac, x.port) }, from);
					d.since = t;
				}
				/* the switch it is behind lost its link: not the decoder */
				else if (d.via == 'port') d.since = t;
				else {
					C.emit('info', 'iptv', src, 'decoder_restart', { mac, port: x.port, dur, via: d.via,
						stream: dec_stream_hit(d.gone_at, t), alone: dec_alone(mac, x.port) }, d.gone_at);
					d.since = t;
				}
				d.quiet_from = null;
			}
			/* switched off by its channel being left (below): on again when
			 * it talks and watches again - not by a stray frame in standby */
			else if (d.off) {
				if (x.age != null && x.age < C.cfg.iptv.dec_silence && dec_watches(mac, d.port, d.gone_at, t, mdb_ok)) {
					C.emit('info', 'iptv', src, 'decoder_on', { mac, port: x.port, dur: max(1, t - d.gone_at) });
					d.off = false;
					d.on_t = t;
					d.since = t;
					d.quiet_from = null;
				}
			}
			/* quiet: a restart behind a switch, only when the stream stopped meanwhile */
			else if (x.age != null) {
				if (x.age >= C.cfg.iptv.dec_silence) d.quiet_from ??= active;
				else if (d.quiet_from != null) {
					let dur = active - d.quiet_from;
					if (dur >= C.cfg.iptv.dec_silence && dur <= C.cfg.iptv.dec_off && dec_stream_hit(d.quiet_from, active) &&
					    !dec_noquery_hit(d.quiet_from) && dec_quiet_proof(mac, d.quiet_from, active))
						C.emit('info', 'iptv', src, 'decoder_restart', { mac, port: x.port, dur, via: 'quiet', stream: true,
							alone: dec_alone(mac, x.port) }, d.quiet_from);
					d.quiet_from = null;
				}
			}
			d.last_active = active;
			d.cc = cc;
			/* known before its link goes down (that flushes the port's entries) */
			dec_port_shared(d.port);
		}

		/* switched off (standby, power): in the table, silent and no channel
		 * subscribed on its port. The MAC table alone tells it only after
		 * ageing_time (300 s) plus dec_off - until then it was shown "not
		 * visible" (red) while it was off, also when it was off already at
		 * the start. A decoder that watches answers every query, so its group
		 * stays in the MDB (a hard restart sends no leave: still a restart).
		 * Only with working membership data (snooping on), not while another
		 * decoder watches on the same port, nor while nobody asks (the
		 * operator's queries missing, no querier on the VLAN: then the groups
		 * expire by themselves). Only while it is in the table: gone (link
		 * down, aged out) is judged by dec_off above - a restart with the
		 * link down for more than dec_silence was logged as off and on */
		/* since when no channel is subscribed on its port (decoder_off: the
		 * analysis matches the stop of the stream to that moment, not only to
		 * its last frame, which may be minutes before) */
		if (mdb_ok) {
			if (length(port_groups(d.port))) d.grp_left = null;
			else d.grp_left ??= t;
		}
		let mh = mem_host(mac), left = !d.off && here && mh != null && mem_left(mac, mh) && !length(mem_active(mh, t));
		if (left && t - mh.leave >= C.cfg.iptv.dec_silence) {
			/* it left its channels itself and reports none since: switched
			 * off, also while another decoder behind the same port watches.
			 * Its stray frames in standby do not matter */
			d.off = true;
			d.gone_at = mh.leave;
			d.quiet_from = null;
			if (mh.leave >= dec.t0 - 5 || !dec_off_logged(mac))
				C.emit('info', 'iptv', src, 'decoder_off', { mac, port: d.port, via: 'leave', igmp: 1,
					alone: dec_alone(mac, d.port) }, mh.leave);
		}
		/* by its IGMP it still watches: not off, whatever the port shows */
		else if (!d.off && here && mdb_ok && !length(port_groups(d.port)) && !length(mem_active(mh, t))) {
			let last = active;
			if (last != null && t - last >= C.cfg.iptv.dec_silence && !dec_noquery_hit(last)) {
				d.off = true;
				d.gone_at = last;
				d.quiet_from = null;
				/* off already and logged by the run before (it was logged again
				 * after every restart of the collector - each Save & Apply - dated
				 * before monitor_start). Judged by the log, not by the start time:
				 * switched off less than dec_silence before a restart it was never
				 * logged by either run */
				if (last >= dec.t0 - 5 || !dec_off_logged(mac))
					C.emit('info', 'iptv', src, 'decoder_off', { mac, port: d.port, via: 'leave',
						alone: dec_alone(mac, d.port), left_at: d.grp_left }, last);
			}
		}
		/* auto-found and gone for a day: forget it */
		if (!here && C.cfg.iptv.dec_labels[mac] == null && t - (d.seen ?? t) > 86400) delete dec.list[mac];
	}

	let out = [];
	for (let mac, d in dec.list) {
		let mh = mem_host(mac), chs = mh ? mem_active(mh, t) : port_groups(d.port);
		push(out, { mac, label: C.cfg.iptv.dec_labels[mac] ?? '', port: d.port, present: d.present, off: d.off,
			since: (d.present && !d.off) ? d.since : d.gone_at, active: d.last_active, quiet: dec_is_quiet(d, t),
			groups: slice(chs, 0, 4), igmp: mh != null });
	}
	return sort(out, (a, b) => (a.port < b.port) ? -1 : (a.port > b.port) ? 1 : 0);
}

/* ------------------------------------------------------------------ IPTV */

const TSQ_STATE = `${VARDIR}/tsmon.json`;
const TSQ_WIN = 60;          /* s: thresholds count the errors of the last minute */
const TSQ_DROP_SHOW = 600;   /* s: how long packets the router dropped are shown */

/* state of the picture quality measurement, for the status page */
function tsq_out() {
	return { error: tsq.err, running: tsq.proc != null, since: tsq.proc ? tsq.started : null,
		window: TSQ_WIN, warn: C.cfg.iptv.q_warn, fail: C.cfg.iptv.q_fail, last: tsq.last,
		dropped: tsq.dropped, drop_ts: tsq.drop_ts || null, delay_ms: tsq.r?.delay_ms ?? null, zap_skip: tsq.zap_skip ?? 0 };
}

function iptv_on() {
	return C.cfg.iptv.enabled && (C.cfg.iptv.device || C.cfg.iptv.vlan);
}

function iptv_fast() {
	return iptv_on() && C.cfg.iptv.sample_interval > 0;
}

/* ------------------------------------------------- IPTV channel names */

/* where the helper listens: the ISP-side port of the IPTV VLAN, or the
 * configured device (the decoder port is measured outgoing) */
function tsq_target() {
	if (C.cfg.iptv.vlan) {
		if (!valid_dev(vl.upstream)) return null;
		return { dev: vl.upstream, vid: C.cfg.iptv.vlan, dir: 'in', untagged: !!vl.untagged };
	}
	if (!valid_dev(C.cfg.iptv.device)) return null;
	return { dev: C.cfg.iptv.device, vid: 0, dir: C.cfg.iptv.direction == 'tx' ? 'out' : 'in' };
}

/*
 * The name of each channel is in the stream itself (DVB SDT table, read by
 * the helper for every group that flows, see tsm_poll). Names set by hand in
 * the settings win. Learned names are kept in RUNDIR, so with data_dir they
 * survive a reboot.
 */
const CHN_MAX = 500;        /* groups remembered */

function chn_load() {
	let j;
	try { j = json(fs.readfile(`${RUNDIR}/channels.json`) || '{}'); } catch (e) { j = null; }
	chn.db = {};
	if (type(j) == 'object')
		for (let g, e in j)
			if (valid_group(g) && type(e) == 'object') chn.db[g] = e;
}

function chn_save() {
	let ks = keys(chn.db);
	if (length(ks) > CHN_MAX) {
		/* forget the groups seen longest ago */
		sort(ks, (a, b) => (chn.db[a].ts ?? 0) - (chn.db[b].ts ?? 0));
		for (let i = 0; i < length(ks) - CHN_MAX; i++) delete chn.db[ks[i]];
	}
	write_atomic(`${RUNDIR}/channels.json`, sprintf('%J', chn.db));
}

function chn_name(grp) {
	return C.cfg.iptv.channels[grp] ?? chn.db[grp]?.name ?? null;
}

/* the kinds the helper reports (groups[].av, nonts[]); written only when one changes */
function chn_kinds(r) {
	let changed = false, t = now();
	let put = (g, k) => {
		if (!valid_group(g) || k == null) return;
		let e = chn.db[g];
		if (e?.kind == k) return;
		chn.db[g] = { ...(e ?? { name: null }), kind: k, ts: e?.ts ?? t };
		changed = true;
	};
	for (let g in (r?.groups ?? [])) {
		let av = g?.av;
		/* (SDT service type 0x0C: a data broadcast service) */
		let k = (av == 'video') ? 'tv' : (av == 'audio') ? 'radio' : (av == 'none') ? 'data'
			: (g?.svc?.type == 12) ? 'data' : null;
		put(g?.grp, k);
	}
	/* (not one that carries TS too: a channel with an FEC stream beside it) */
	let ts = {};
	for (let g in (r?.groups ?? [])) if (g?.grp) ts[g.grp] = true;
	for (let x in (r?.nonts ?? []))
		if ((x?.idle ?? 99) <= 5 && !ts[x?.grp]) put(x.grp, 'data');
	if (changed) chn_save();
}

/*
 * The one channel being watched now (a group), null when it cannot be told.
 * Without an IGMP querier left groups stay joined for minutes, so the list
 * of joined groups is not the answer:
 *   1. the joined group the helper sees carrying the stream right now (the
 *      busiest one, when two decoders watch)
 *   2. without the helper: the newest join seen since the collector started
 *   3. the only joined group
 */
function chn_current() {
	let gs = igmp.groups ?? [];
	if (!length(gs)) return null;

	let f = tsq.flow;
	if (f && now() - f.ts <= 30) {
		/* a channel before a data group (the guide a decoder keeps joined
		 * may flow at a higher rate than a radio channel) */
		let best = null, bd = null;
		for (let e in f.groups)
			if ((e.idle ?? 0) <= 5 && index(gs, e.grp) >= 0) {
				if (is_data(e.grp)) { if (bd == null || (e.kbps ?? 0) > (bd.kbps ?? 0)) bd = e; }
				else if (best == null || (e.kbps ?? 0) > (best.kbps ?? 0)) best = e;
			}
		/* (during a freeze the guide that flows on is not the channel: it was
		 * named in the CSV rows of the freeze and as the channel "switched to") */
		if (best || (bd && iptv.state != 'stalled')) return (best ?? bd).grp;
	}

	let best = null;
	for (let g in gs) {
		let t = igmp.joined[g] ?? 0;
		/* (the guide of a decoder in standby joined last is not what is watched) */
		if (t > 0 && !is_data(g) && (best == null || t > igmp.joined[best])) best = g;
	}
	if (best) return best;
	if (iptv.state == 'stalled' && iptv.watch != null && index(gs, iptv.watch) >= 0) return iptv.watch;
	return length(gs) == 1 ? gs[0] : null;
}

/* "Name (group)", or the group when its name is not known */
function chn_label(g) {
	if (g == null) return null;
	let n = chn_name(g);
	return n ? `${n} (${g})` : g;
}

/*
 * The group carrying the TV stream right now, from a fresh read of the
 * helper (<= 3 s old), whether still joined or not: at a channel change the
 * decoder leaves the old group as it joins the new one, while the old data
 * is still arriving - picked by "newest join", the channel that played was
 * already the new one (a freeze at the switch was put on the new channel).
 * null when the helper was not read lately or nothing flows at TV bitrate.
 */
function chn_playing() {
	let f = tsq.flow;
	if (!f || now() - f.ts > 3) return null;
	let best = null, bd = null;
	for (let e in f.groups)
		if ((e.idle ?? 0) <= 2 && (e.kbps ?? 0) >= C.cfg.iptv.min_kbps) {
			if (is_data(e.grp)) { if (bd == null || e.kbps > bd.kbps) bd = e; }
			else if (best == null || e.kbps > best.kbps) best = e;
		}
	return (best ?? bd)?.grp;
}

/*
 * kbit/s of the data groups flowing now (helper read <= 15 s ago): the
 * bitrate is measured on the whole VLAN, so a guide that keeps flowing
 * while the channel stopped (0.8 Mbit/s, above min_kbps) hid the freeze
 * or made it "resume" on the guide - and then "switched off" and "started"
 * in the same minute. Not counted while a channel is watched.
 */
function data_kbps() {
	let f = tsq.flow;
	if (!f || now() - f.ts > 15) return 0;
	let k = 0;
	for (let e in f.groups)
		if ((e.idle ?? 0) <= 5 && is_data(e.grp)) k += e.kbps ?? 0;
	return k;
}

/* names (or groups, when not known) of the channels joined now, for C.events()
 * and the CSV; null when nobody watches or IGMP is not followed */
function chn_now() {
	if (!length(igmp.groups ?? [])) return null;
	/* the channel being watched, when it can be told: the list of all joined
	 * groups starts with the service groups the decoders keep joined also in
	 * standby (guide, updates), so it was the same "224.2.2.2, 225.0.71.1,
	 * 239.239.0.32, …" in every row and event - never the channel */
	let cur = chn_current();
	if (cur != null) return chn_label(cur);
	let out = [];
	for (let g in igmp.groups) {
		if (length(out) == 3) { push(out, '…'); break; }
		push(out, chn_name(g) ?? g);
	}
	return join(', ', out);
}

/* the channel fields of an IPTV event: ch = what is shown, grp = the one
 * channel it is about (the name is filled in later when it is learned only
 * after the event, see chn_learn) */
function ch_fields(g) {
	g ??= chn_current();
	/* not known which one: none. The list of every joined group ("224.x,
	 * 225.x, …" - the service groups first) named a freeze that was none */
	return (g != null) ? { ch: chn_label(g), grp: g } : { ch: null, grp: null };
}

/*
 * A channel just switched to has its name only once its SDT came (every
 * <= 2 s): the start or the resume logged at the first second of data
 * showed the bare group ("kanał 239.239.3.35", named in the next CSV row).
 * Events of the last 2 min about a group that just got its name get it.
 * (An event already sent to the second router or as a notification keeps
 * the group.)
 */
function chn_name_events(fresh, t) {
	let evs = C.events ? C.events() : null, n = 0;
	for (let i = length(evs ?? []) - 1; i >= 0; i--) {
		let e = evs[i];
		if (e.ts < t - 120) break;
		if (e.host || e.area != 'iptv') continue;
		/* the channel it is about, and the one switched to ("then switched to
		 * 239.x" stayed without a name: it is new just then) */
		for (let k in [ [ 'grp', 'ch' ], [ 'to_grp', 'to_ch' ] ]) {
			let g = e.d?.[k[0]];
			if (g == null || !fresh[g]) continue;
			let lbl = chn_label(g);
			if (e.d[k[1]] != lbl && (e.d[k[1]] == null || e.d[k[1]] == g)) { e.d[k[1]] = lbl; n++; }
		}
	}
	if (n && C.save_events) C.save_events();
}

/* names found in the streams (helper groups with .svc) */
function chn_learn(groups) {
	let changed = false, t = now(), fresh = {};
	for (let g in (groups ?? [])) {
		if (!valid_group(g?.grp) || !g.svc?.name) continue;
		let o = chn.db[g.grp], n = cut_text(g.svc.name, 64);
		if (o?.name != n || o?.sid != g.svc.sid || t - (o?.ts ?? 0) > 3600) {
			if (!o?.name) fresh[g.grp] = true;
			chn.db[g.grp] = { name: n, provider: g.svc.provider ? cut_text(g.svc.provider, 64) : null,
				sid: g.svc.sid, ts: t, kind: o?.kind };
			changed = true;
		}
	}
	if (changed) chn_save();
	if (length(fresh)) chn_name_events(fresh, t);
}

/* a stream that has played a while without a name: remember why */
function chn_missing(grp, why) {
	let e = chn.db[grp];
	if (e?.name || e?.why == why) return;
	chn.db[grp] = { name: null, why, ts: now(), kind: e?.kind };
	chn_save();
}

/* names for the groups shown on the status page */
function chn_out(o) {
	let want = {};
	for (let g in (igmp.groups ?? [])) want[g] = true;
	for (let e in (o.bridge?.mdb ?? [])) want[e.grp] = true;
	for (let e in (tsq.flow?.groups ?? [])) want[e.grp] = true;
	let names = {};
	for (let g in want) {
		let man = C.cfg.iptv.channels[g], e = chn.db[g];
		if (man) names[g] = { name: man, src: 'manual', kind: grp_kind(g) };
		else if (e?.name) names[g] = { name: e.name, provider: e.provider, src: 'sdt', kind: e.kind };
		else if (e) names[g] = { name: null, why: e.why, kind: e.kind };
	}
	return { enabled: C.cfg.iptv.names, error: chn.err, names };
}

/* request from the web UI: forget the learned names */
function handle_chn_forget() {
	let f = `${VARDIR}/channels_forget`;
	if (!fs.stat(f)) return;
	fs.unlink(f);
	chn.db = {};
	chn_save();
}

/* ------------------------------------------- IGMP journal (evidence) */

/*
 * Whose fault was a freeze? The counters and the bridge's table answer it
 * only roughly; the order of the IGMP messages on the ISP-side port answers
 * it for sure. The helper keeps every one of them for 3 min with its time
 * (tsmon.c, the journal): G general query in, Q group-specific query in,
 * r another subscriber's report in, R report out, L leave out.
 * Real case (20.12): a decoder behind the second router froze on TVN HD,
 * the main router said "kanał był zamówiony, operator przestał nadawać" -
 * but whether a leave went out first, or a query of the ISP about just that
 * channel came and nobody answered it, was not known.
 */
const JRN_KEEP = 180;

/*
 * The channel of an active test (tvtest.uc) is asked for by the router itself:
 * nobody watches it. Left out of all that is worked out here - the streams,
 * the journal, the decoders, the unanswered queries - so a test makes no
 * freeze, loss, channel change nor "decoder". A second is allowed on both
 * sides of the times it ran.
 */
function test_chan(grp, ts) {
	return !!C.test_chan?.(grp, ts ?? now());
}

/* the helper's state file, without the test channel (r.test: its groups);
 * tsq.r = the last one, for the observation of the TV test tab */
function tsq_json() {
	let r;
	try { r = json(fs.readfile(TSQ_STATE) || 'null'); } catch (e) { return null; }
	if (type(r) != 'object') return null;
	if (C.test_chan && type(r.groups) == 'array') {
		r.test = filter(r.groups, (g) => test_chan(g?.grp));
		if (length(r.test)) r.groups = filter(r.groups, (g) => !test_chan(g?.grp));
		if (type(r.nonts) == 'array') r.nonts = filter(r.nonts, (g) => !test_chan(g?.grp));
	}
	/* the test's reports carry the address of the port towards the ISP */
	let own = C.test_mac?.();
	if (own && type(r.members) == 'array') r.members = filter(r.members, (x) => lc(`${x?.mac ?? ''}`) != own);
	tsq.r = r;
	return r;
}
/* a join answered later than this (ms): the operator is slow to start a channel */
const JOIN_SLOW_MS = 3000;

/* the channel changes seen (join -> data -> PMT), the last ZAPS_KEEP:
 * { n, med, p95 (first packet, ms), pmt_med, pmt_p95 (first PMT, ms) } */
const ZAPS_KEEP = 200;
function pct(a, q) {
	if (!length(a)) return null;
	let s = sort([ ...a ], (x, y) => x - y);
	return s[min(length(s) - 1, int(q * (length(s) - 1) + 0.5))];
}
function zap_stats(since) {
	let z = filter(tsq.zaps ?? [], (x) => since == null || x.ts >= since);
	if (!length(z)) return null;
	let ms = map(z, (x) => x.ms), pm = map(filter(z, (x) => x.pmt != null), (x) => x.pmt);
	return { n: length(z), med: pct(ms, 0.5), p95: pct(ms, 0.95), pmt_n: length(pm), pmt_med: pct(pm, 0.5), pmt_p95: pct(pm, 0.95) };
}

/*
 * The journal proves "nobody left the channel" only where it is whole. It is
 * not over a restart of the helper (from the last read of the old one to the
 * start of the new one), when its ring ran over between two reads (a jump in
 * the numbers), and when its socket dropped packets (an IGMP message may have
 * been among them). Those times are kept as [ from, to ].
 */
function jrn_gap(a, b) {
	push(tsq.jrn_gaps ??= [], [ a, b ]);
}
function jrn_whole(a, b) {
	for (let g in (tsq.jrn_gaps ?? [])) if (g[0] <= b && g[1] >= a) return false;
	return true;
}

function jrn_ingest(r) {
	let t = now();
	if (type(r?.jrn) != 'array') { tsq.jrn_on = false; return; }
	if (r.pid != tsq.jrn_pid) {
		/* a new helper numbers from 1 again. What the one before it reported
		 * stays: a restart a minute before a freeze took the last reports and
		 * leaves with it - only what went by in between is not known */
		let up = (type(r.up) == 'int' || type(r.up) == 'double') ? t - r.up : null;
		if (up != null) jrn_gap((tsq.jrn_pid != null && tsq.jrn_t != null) ? min(tsq.jrn_t - 1, up) : 0, up);
		tsq.jrn_pid = r.pid;
		tsq.jrn_s = 0;
		tsq.jrn_drops = 0;
		tsq.join_s = 0;
		tsq.join_q = [];
	}
	if ((r.drops ?? 0) > (tsq.jrn_drops ?? 0)) jrn_gap((tsq.jrn_t ?? t) - 1, t);
	tsq.jrn_drops = r.drops ?? 0;
	tsq.jrn_on = true;
	tsq.jrn_t = t;
	tsq.jrn_gaps = filter(tsq.jrn_gaps ?? [], (g) => t - g[1] <= JRN_KEEP && g[1] <= t + 5);
	let l = filter(tsq.jrn ?? [], (e) => t - e.ts <= JRN_KEEP && e.ts <= t + 5);
	for (let e in r.jrn) {
		let s = int(e?.s ?? 0), k = e?.k, w = +(e?.w ?? 0);
		if (s <= tsq.jrn_s || !(w > 0) || index([ 'G', 'Q', 'r', 'R', 'L' ], k) < 0) continue;
		if (s > tsq.jrn_s + 1) jrn_gap(length(l) ? l[length(l) - 1].ts : 0, w);
		tsq.jrn_s = s;
		if (k != 'G' && (!valid_group(e.grp) || mc_ignored(e.grp))) continue;
		/* the active test's own channel (tvtest.uc): no decoder's message */
		if (k != 'G' && test_chan(e.grp, w)) continue;
		/* a leave of the router's own, to make the ISP ask (tvfault.uc): nobody
		 * at home has left the channel - so it looks from there too */
		if (k == 'L' && e.o && C.fault_at?.(w) != null) continue;
		/* h: which decoder sent it. The helper's numbers start anew with each run
		 * of it: with the pid no two decoders share one */
		push(l, { ts: w, k, grp: (k == 'G') ? null : e.grp,
			...((type(e.h) == 'int' && e.h >= 0) ? { h: `${r.pid}:${e.h}` } : {}),
			/* s, how long a query waits for its answer */
			...((k == 'G' || k == 'Q') && type(e.mr) == 'int' && e.mr > 0 ? { mr: e.mr / 10.0 } : {}) });
		if (k == 'R' || k == 'L') tsq.jrn_out = w;
		if (C.jrn_new) C.jrn_new(l[length(l) - 1]);
	}
	tsq.jrn = l;
	/* the joins answered: judged a little later, once the group's content is
	 * known (a decoder's guide or update group is no channel to wait for) */
	for (let j in (type(r.joins) == 'array' ? r.joins : [])) {
		let s = int(j?.s ?? 0);
		if (s <= tsq.join_s) continue;
		tsq.join_s = s;
		if (!valid_group(j.grp) || mc_ignored(j.grp) || !(+j.w > 0) || test_chan(j.grp, +j.w)) continue;
		push(tsq.join_q, { ts: int(+j.w + 0.5), grp: j.grp, ms: int(j.ms ?? -1), pmt: (j.pmt_ms != null) ? int(j.pmt_ms) : null, due: t + 20 });
	}
	while (length(tsq.join_q) > 16) shift(tsq.join_q);
	let keep = [];
	for (let j in tsq.join_q) {
		if (t < j.due) { push(keep, j); continue; }
		let chan = !is_data(j.grp) && (is_av(j.grp) || chn_name(j.grp) != null);
		/* the channel change times (B3): join -> first packet -> first PMT */
		if (chan && j.ms >= 0) {
			push(tsq.zaps ??= [], { ts: j.ts, ms: j.ms, pmt: (j.pmt != null && j.pmt >= 0) ? j.pmt : null });
			if (length(tsq.zaps) > ZAPS_KEEP) tsq.zaps = slice(tsq.zaps, -ZAPS_KEEP);
		}
		/* only a channel (picture or sound, or a name) that came late; one that
		 * never came is the "channel did not start" of a channel change */
		if (j.ms < JOIN_SLOW_MS || !chan) continue;
		let f = ch_fields(j.grp);
		C.emit('warn', 'iptv', 'igmp', 'join_slow', { ms: j.ms, ch: f.ch, grp: f.grp }, j.ts);
	}
	tsq.join_q = keep;
}

/* the journal is there and was read lately */
function jrn_fresh() {
	return !!tsq.jrn_on && now() - (tsq.jrn_t ?? 0) <= 30;
}

/* the last entry of kind k (about grp, null = any) between a and b */
function jrn_last(k, grp, a, b) {
	let x = null;
	for (let e in (tsq.jrn ?? []))
		if (e.k == k && (grp == null || e.grp == grp) && e.ts >= a && e.ts <= b) x = e;
	return x;
}

/* all entries of kind k about grp between a and b, oldest first */
function jrn_all(k, grp, a, b) {
	return filter(tsq.jrn ?? [], (e) => e.k == k && e.grp == grp && e.ts >= a && e.ts <= b);
}

/* the journal as the helper has it now (written once a second, read by the
 * tick every 10 s) */
function jrn_now() {
	if (!tsq.proc) return;
	let r = tsq_json();
	if (type(r?.jrn) == 'array' && r.pid == tsq.proc.pid() && now() - (r.ts ?? 0) <= 3) jrn_ingest(r);
}

/* a decoder here left grp and asked for it again between a and b */
function zap_back(grp, a, b) {
	jrn_now();
	if (!jrn_fresh()) return false;
	for (let l in jrn_all('L', grp, a, b)) if (jrn_last('R', grp, l.ts, b) != null) return true;
	return false;
}

/* the decoders' own messages are seen on this port at all (in the last hour):
 * where the switch passes them in hardware the helper never sees one, and
 * "no leave" or "no answer" would mean nothing */
function jrn_out_seen() {
	return tsq.jrn_out != null && now() - tsq.jrn_out < 3600;
}

/* a leave of grp sent out between a and b, not followed by a report for it
 * (a decoder leaving and joining the same channel again is retrying) */
function jrn_left(grp, a, b) {
	if (!jrn_fresh() || grp == null) return null;
	let lv = jrn_last('L', grp, a, b);
	if (lv == null || jrn_last('R', grp, lv.ts + 0.001, now() + 5) != null) return null;
	return lv;
}

/* the IPTV streams themselves are looked at only for the picture quality, the channel names and the decoders' DHCP */
function tsm_stream() {
	return C.cfg.iptv.quality || C.cfg.iptv.names || (C.cfg.iptv.dhcp && C.cfg.iptv.vlan);
}

/*
 * The helper writes what flows once a second, the tick read it every 10 s:
 * after a channel change the samples, the stall and the resume named the
 * channel of up to 10 s before (or a bare group, its name not yet read), and
 * a channel watched for a few seconds while zapping never got its name.
 * For PEEK_S s after a change of the joined groups, a start or a stop of the
 * stream, only what flows and the names are read every second (a few kB of
 * JSON; the counters, errors and DHCP stay with the tick). The name comes
 * with the channel's SDT, sent at least every 2 s, so it is known 1-3 s
 * after the switch - sooner is not possible without the SDT.
 */
function tsm_peek() {
	if (!tsq.proc || !(mono() < tsq.peek_until)) return;
	let m = mono();
	if (m - tsq.peek_m < 0.8) return;
	tsq.peek_m = m;
	let r = tsq_json();
	let t = now();
	if (type(r?.groups) != 'array' || r.pid != tsq.proc.pid() || !(t - (r.ts ?? 0) <= 3)) return;
	/* (the journal too: a freeze is judged ~2 s after the stop, the tick may
	 * be 10 s away) */
	jrn_ingest(r);
	let named = [];
	chn_kinds(r);
	tsq.flow = !tsm_stream() ? null : { ts: t, groups: map(filter(r.groups, (g) => valid_group(g?.grp)), (g) => {
		if (g.svc?.name) push(named, g);
		return { grp: g.grp, kbps: g.kbps, idle: g.idle };
	}) };
	if (C.cfg.iptv.names && length(named)) chn_learn(named);
}

/* -------------------------------------- IGMP queries of the operator */

/*
 * "Does the operator still ask?": the operator's router keeps the IPTV
 * memberships alive by sending an IGMP general query (to 224.0.0.1) about
 * every 125 s and the decoders (through the router's proxy) answer it.
 * When the queries stop, the memberships time out after about two intervals
 * - 260 s with the defaults - and the stream stops, again and again every
 * few minutes: the freezes look random but are an operator-side fault.
 * The helper (isp-tester-tsmon -Q) sees the queries on the port towards the
 * ISP and reports how many came and how long ago the last general one was.
 * The bridge's own "IGMP timers" (sysfs) are only this router's settings:
 * they say nothing about what the operator actually sends. Silence is judged
 * against the interval seen (the median of the last gaps, else the query's
 * own interval, else 125 s): more than two of them (plus the response time)
 * without a general query = the memberships can expire. Only when queries
 * were seen before, so an operator that never sends any is not reported as
 * "stopped" but shown as "none seen".
 */

/*
 * "Does the router answer in time?" Nothing on the router answers the
 * operator's queries itself (no IGMP proxy): the bridge passes the query to
 * the decoders and their reports back to the ISP, which keeps a channel only
 * while reports for it come. The helper checks every general query against
 * the groups flowing at that moment (tsmon.c, ans_query): a report for the
 * group sent out of the ISP-side port in time (ok), late, or none while the
 * stream went on (miss: the decoder did not get the query, or its report did
 * not get out). Logged per miss; not in mode "router" (the operator's
 * queries are dropped on purpose and the decoders answer the router's own)
 * nor while the router is the elected querier.
 * A miss is only an event once the channel stopped after it: the ISP keeps
 * a channel without reports for its membership time (igmpq_limit), so one
 * that went on for longer than that after the miss got its report - by a
 * way the helper does not see (the switch chip passes it to the uplink by
 * itself), or a moment after the response time. Real case: "no answer to
 * the ISP's query" on a channel that played on without a freeze. Judged
 * when that time has passed (ans_settle); counted apart then (unseen).
 */
/* IGMP snooping off on the bridge the reports cross. The bridge's own switch
 * (sysfs) first: off there is off in every VLAN, and it can be read without
 * the bridge tool (ip-bridge), which querier_off() needs */
function snoop_off() {
	let c = C.cfg.iptv, dev = c.vlan ? null : tsq_target()?.dev;
	/* the port towards the ISP is not in the bridge (routed, IGMP proxy): the
	 * reports leave through the CPU whatever the home bridge does */
	if (dev && !fs.stat(`${SYSNET}/${dev}/brport`)) return false;
	let br = c.bridge || (c.vlan ? vl.bridge : null);
	return (valid_dev(br) && rd(br, 'bridge/multicast_snooping') == '0') || !!C.querier_off?.();
}

/*
 * Can the answers be judged here at all? null = yes, else why not:
 *   router    the operator's queries are dropped (mode "only the router")
 *   snooping  IGMP snooping is off: the switch chip passes the decoders'
 *             reports from port to port by itself and the helper never sees
 *             them leave - all were "none" while the TV played. Not where one
 *             was seen leaving all the same (ports bridged by the CPU)
 *   ap        an access point (general.role): the main router answers the
 *             operator. Judged all the same when the user unlocked it
 *             (ap_keep igmpq); snooping off still counts then
 */
function ans_blind() {
	if (C.cfg.querier?.mode == 'router') return 'router';
	if (C.ap_skips?.('igmpq')) return 'ap';
	return (snoop_off() && !igq.ans_seen) ? 'snooping' : null;
}

function ans_ingest(a, t) {
	if (type(a) != 'object') return;
	let p = igq.ans;
	igq.ans = { ok: a.ok ?? 0, late: a.late ?? 0, miss: a.miss ?? 0, other: a.other ?? 0, lat_ms: a.lat_ms, lat_max_ms: a.lat_max_ms };
	if (!snoop_off()) igq.ans_seen = false;
	else if (p != null && igq.ans.ok + igq.ans.late > p.ok + p.late) igq.ans_seen = true;
	/* (the ones waiting too: they came from the same blind spot) */
	if (ans_blind()) { igq.ans_wait = []; return; }
	if (p == null) return;
	/* (the test did not answer on purpose) */
	if (test_chan(a.miss_grp)) return;
	let dm = igq.ans.miss - p.miss;
	if (dm <= 0 || C.querier_router()) return;
	let grp = valid_group(a.miss_grp) ? a.miss_grp : null;
	let f = ch_fields(grp);
	/* dated when the answer was due */
	let ts = int(t - ((a.miss_age ?? -1) >= 0 ? a.miss_age : 0) + 0.5);
	let lim = round(igmpq_limit(), 0);
	push(igq.ans_wait, { pid: igq.pid, ts: min(ts, int(t)), due: min(ts, int(t)) + lim + 30, d: { n: dm, ch: grp ? f.ch : null, grp,
		max_resp: (igq.max_resp > 0) ? igq.max_resp / 10.0 : null, limit: lim, src: igq.src } });
	/* bounded: one per query at most anyway */
	while (length(igq.ans_wait) > 20) shift(igq.ans_wait);
}

/* the misses whose time has come: the channel still flows on the uplink =
 * the report got there (dropped, counted unseen); it stopped while still
 * wanted here = the event, dated when the answer was due; left by the
 * viewer meanwhile = nothing can be told, dropped */
function ans_settle(t) {
	if (!length(igq.ans_wait)) return;
	let f = tsq.flow, fresh = f != null && now() - f.ts <= 30;
	let keep = [];
	for (let w in igq.ans_wait) {
		if (t < w.due) { push(keep, w); continue; }
		/* nothing known of the streams now (the helper is being restarted): it
		 * cannot be told whether the channel stopped - no event */
		if (!fresh) continue;
		let g = w.d.grp;
		let flowing = fresh && g != null && length(filter(f.groups ?? [], (x) => x.grp == g && (x.idle ?? 0) <= 2 && (x.kbps ?? 0) >= C.cfg.iptv.min_kbps));
		/* (a miss counted by the helper before this one is not in its count) */
		if (flowing) { if (w.pid == igq.pid) igq.ans_unseen += w.d.n; continue; }
		let wanted = g == null || igmp.groups == null || index(igmp.groups, g) >= 0;
		if (!wanted) continue;
		if (w.pid == igq.pid) igq.ans_miss += w.d.n;
		C.emit('warn', 'iptv', 'igmp', 'igmp_noanswer', w.d, w.ts);
	}
	igq.ans_wait = keep;
}

function igmpq_ingest(m, t, pid) {
	if (type(m) != 'object') { igq.on = false; return; }
	igq.on = true;
	if (igq.pid != pid) {
		/* a new helper counts from zero; time without it is unknown, not silence */
		igq.pid = pid;
		igq.gen = 0;
		igq.since = t;
		/* the queries the old one saw may have been missed in between:
		 * the gap to its last one is no interval */
		igq.fresh = true;
		/* its answer counters start from zero too: nothing is new yet */
		igq.ans = null;
		igq.ans_unseen = igq.ans_miss = 0;
		igq.ans_seen = false;
		/* a silence in progress stays open (and ends with igmp_noquery_ok at
		 * the next query): reset quietly, it never ended on the timeline and
		 * the analysis counted every later freeze as "no queries" */
	}
	let gen = m.gen ?? 0;
	if (gen > igq.gen) {
		/* whole seconds: the helper's age has a decimal, and a time like
		 * 1763793600.7 was the timestamp of igmp_noquery(_ok) and the "since"
		 * in it - a fraction that the clock fix (which moves int fields only)
		 * left behind on a clock step */
		let ts = int(t - ((m.gen_age ?? -1) >= 0 ? m.gen_age : 0) + 0.5);
		if (gen - igq.gen == 1 && !igq.fresh && igq.last_ts != null && ts > igq.last_ts) {
			push(igq.ivals, round(ts - igq.last_ts, 0));
			if (length(igq.ivals) > IGQ_RING) shift(igq.ivals);
		}
		if (igq.silent) {
			igq.silent = false;
			C.emit('info', 'iptv', 'igmp', 'igmp_noquery_ok', { dur: round(ts - igq.silent_ref, 0), src: m.src,
				router: igq.silent_router ? 1 : null }, ts);
			igq.silent_router = false;
		}
		/* (they stopped before this run began) */
		else if (!igq.ever) {
			let was = C.left_open?.('igmp_noquery', 'igmp_noquery_ok', 'igmp');
			if (was) C.emit('info', 'iptv', 'igmp', 'igmp_noquery_ok', { dur: round(ts - (was.d?.since ?? was.ts), 0), src: m.src,
				router: was.d?.router }, ts);
		}
		igq.total += gen - igq.gen;
		igq.gen = gen;
		igq.last_ts = ts;
		igq.fresh = false;
		igq.ever = true;
	}
	if (m.src) igq.src = m.src;
	ans_ingest(m.ans, t);
	ans_settle(t);
	igq.ver = m.ver || igq.ver;
	igq.qqic = (m.qqic > 0) ? m.qqic : igq.qqic;
	igq.max_resp = (m.max_resp > 0) ? m.max_resp : igq.max_resp;
}

function igmpq_check(t) {
	if (!igq.on || !igq.ever || igq.silent) return;
	let ref = max(igq.last_ts ?? 0, igq.since ?? t);
	/* up to the helper's last report: while it hangs (up to 90 s before it is
	 * started again) nothing is known, and with an operator that asks every
	 * 20-60 s that alone was longer than the memberships last */
	let sil = min(t, tsq.flow?.ts ?? tsq.r_ts ?? t) - ref;
	if (sil > igmpq_limit()) {
		igq.silent = true;
		igq.silent_ref = ref;
		/* the router asks the decoders itself (mode router: the operator's
		 * queries are dropped; backup: it took over): no membership expires,
		 * so the pause is only noted - it was a warning, it kept the card
		 * yellow and every freeze and switch-off in it went to the operator */
		igq.silent_router = C.querier_router();
		/* dated from when the memberships began to expire, so a freeze at that moment falls inside the period */
		C.emit(igq.silent_router ? 'info' : 'warn', 'iptv', 'igmp', 'igmp_noquery', { silent: round(sil, 0), expected: igmpq_expected(), src: igq.src,
			ver: igq.ver, since: ref, router: igq.silent_router ? 1 : null }, min(t, int(ref + 2 * igmpq_expected())));
	}
}

/* the operator has been silent long enough for the memberships to expire.
 * Then the groups vanish (from the bridge's table, which is not refreshed
 * without the queries) and the stream stops - exactly what a decoder being
 * switched off looks like: the freeze was logged as "decoder switched off"
 * (info), not counted, while it is the operator-side fault this is about.
 * Worked out here, not from igq.silent: that is set on the main tick, up to
 * an interval after the expiry the 1 s sampler sees first. */
function igq_expired(t) {
	if (!C.cfg.iptv.igmp_query || !igq.on || !igq.ever || C.querier_router()) return false;
	/* (a helper that hangs reports nothing: no silence, as in igmpq_check) */
	let rd_t = tsq.flow?.ts ?? tsq.r_ts, upto = (rd_t != null && t - rd_t > 30) ? rd_t : t;
	return igq.silent || upto - max(igq.last_ts ?? 0, igq.since ?? t) > igmpq_limit() - 5;
}

/* misses of this helper still waiting to be judged */
function ans_pending() {
	let n = 0;
	for (let w in igq.ans_wait) if (w.pid == igq.pid) n += w.d.n;
	return n;
}

function igmpq_out() {
	if (!C.cfg.iptv.igmp_query || !igq.on) return null;
	let t = now(), seen_for = t - (igq.since ?? t);
	return { gen: igq.total, last: igq.last_ts, age: igq.last_ts != null ? round(t - igq.last_ts, 0) : null,
		expected: igmpq_expected(), limit: igmpq_limit(), silent: igq.silent, router: igq.silent ? igq.silent_router : null, since: igq.silent ? igq.silent_ref : null,
		src: igq.src, ver: igq.ver, qqic: igq.qqic, max_resp: igq.max_resp, seen_for: round(seen_for, 0),
		/* only confirmed misses are misses. The helper's own count was shown,
		 * less the ones the channel outlived: "none" was red for the minutes
		 * each waits to be judged, and for good when the viewer had changed the
		 * channel meanwhile. pend = still waiting */
		ans: igq.ans ? { ...igq.ans, miss: igq.ans_miss, unseen: igq.ans_unseen,
			pend: ans_pending() } : null,
		ans_judged: ans_blind() == null, ans_blind: ans_blind(),
		/* nothing at all in more than the time the memberships last */
		never: !igq.ever && seen_for > igmpq_limit() + 60 };
}

/*
 * IGMPv1/v2 report suppression: a decoder that hears another one's report for
 * its channel keeps its own to itself, and a snooping bridge then drops the
 * channel on its port. Told by what happens, not by the setup (two ports on
 * one channel is no fault by itself):
 *   - on the main router: a port loses a channel that still arrives and that
 *     another port keeps (port_stall, see port_watch);
 *   - on a second router: somebody else's report for a channel playing here
 *     comes in on its uplink (igmp_foreign, below; sent to the main router
 *     like every event).
 * The overview turns the first into a suggestion ("always feed TV to these
 * ports", tvport-gen.uc), not a warning, and names the second with it; the
 * second alone is only in the timeline. Nothing is changed here.
 */
const SUP_EVERY = 1800;     /* s: one igmp_foreign per channel at most this often */
let sup = { up: null, last: {} };

function sup_uplink(groups, t) {
	if (C.cfg.peer?.role != 'send') return;
	for (let g in groups) {
		if (!valid_group(g?.grp) || !((g.frep_age ?? -1) >= 0) || g.frep_age >= 60 || is_data(g.grp)) continue;
		let ts = int(t - g.frep_age);
		sup.up = { ts, grp: g.grp, ch: chn_label(g.grp) };
		let last = sup.last[g.grp];
		/* (the time of one report comes out a second earlier or later with each
		 * read: "earlier than the last" was taken for a clock set back, and
		 * the same report was logged twice) */
		if (last != null && ts - last < SUP_EVERY && ts >= last - 5) continue;
		sup.last[g.grp] = ts;
		C.emit('info', 'iptv', 'igmp', 'igmp_foreign', { grp: g.grp, ch: chn_label(g.grp), port: vl.upstream }, ts);
	}
}

/*
 * A port of a switch chip (DSA) counts, in sysfs, only what passes the CPU on
 * most drivers: a stream the chip forwards from port to port is not in it,
 * and the port read 0 kbit/s while a decoder behind it watched 11 Mbit/s
 * (the second router: its decoder's port). The switch chip's own counters
 * (ethtool -S) are used instead when the driver has them (port_hw). Else a
 * port is taken for blind once a stream that must pass it was missing from
 * its counters for BLIND_N ticks - towards it: a channel on the port, a
 * decoder that is on behind it, or snooping off; from the ISP: the uplink -
 * and no longer when they show such a stream: "no data", not 0.
 */
const BLIND_N = 3;
let blind = { ports: {}, dsa: is_switch_port };

/* a decoder that is on is behind the port (bridge MAC table, see dec_poll) */
function dec_on_port(dev) {
	for (let mac, d in dec.list)
		if (d?.port == dev && d.present !== false && !d.off) return true;
	return false;
}

function port_blind(dev, up, delta, io) {
	let s = blind.ports[dev] ??= { n: 0, on: false };
	if (!up || !delta || !io?.vlan || io.state != 'playing' || !(io.kbps >= 1000) || !blind.dsa(dev))
		return s.on;
	if (index(io.vlan.ports ?? [], dev) < 0) return s.on;
	let bps;
	if (dev == io.vlan.upstream) bps = delta.rx_bps;
	else if (io.bridge?.snooping == '0' || dec_on_port(dev) ||
	         length(filter(io.bridge?.mdb ?? [], (e) => e?.port == dev && !is_data(e.grp) && (is_av(e.grp) || chn_name(e.grp) != null))))
		bps = delta.tx_bps;
	else return s.on;
	let kbps = bps / 1000.0;
	if (kbps >= io.kbps * 0.5) { s.n = 0; s.on = false; }
	else if (kbps < io.kbps * 0.25) { if (++s.n >= BLIND_N) s.on = true; }
	return s.on;
}

/* the switch chip's own byte counters of a port: { rx_bps, tx_bps } since the
 * last reading, null = none (not a switch port, sysfs already holds them, the
 * first reading). The reading is portq's, shared with the error counters of
 * the same interval (one ethtool call per port). A port without them is
 * asked again after HW_RETRY s */
const HW_RETRY = 600;

/* the chip's bytes of a port whose sysfs misses what the chip forwards; maxage:
 * how old the shared reading may be (s, see pq_read) */
function chip_bytes(dev, maxage) {
	let r = pq_read(dev, maxage);
	return (r && !r.sysfs && r.c.rx_bytes != null && r.c.tx_bytes != null) ? { rx: r.c.rx_bytes, tx: r.c.tx_bytes, m: r.m } : null;
}

let hwp = { ports: {}, read: chip_bytes, sw: is_switch_port };

function port_hw(dev) {
	let s = hwp.ports[dev] ??= { ok: null, prev: null, m: null, tried: null, rate: null };
	let m = mono();
	if (s.ok === false && s.tried != null && m - s.tried < HW_RETRY) return null;
	let c = hwp.sw(dev) ? hwp.read(dev) : null;
	if (!c) {
		/* it had counters before: one failed reading (ethtool timed out on a
		 * busy router) is asked again at the next one, not after HW_RETRY - the
		 * port was "no data" for 10 minutes */
		s.ok = (s.ok === true) ? null : false;
		s.tried = m; s.prev = null; s.rate = null;
		return null;
	}
	s.ok = true;
	let cm = c.m ?? m;
	/* the same shared reading as last time (read less often than asked):
	 * the same rate */
	if (s.prev && s.m == cm) return s.rate;
	let p = s.prev, pm = s.m;
	s.prev = c; s.m = cm;
	/* first reading, or the counters started again */
	s.rate = (!p || !(cm - pm > 0.5) || c.rx < p.rx || c.tx < p.tx) ? null
		: { rx_bps: (c.rx - p.rx) * 8 / (cm - pm), tx_bps: (c.tx - p.tx) * 8 / (cm - pm) };
	return s.rate;
}

/* (dec_off_now, declared further down) */
let dec_off_fn = null;
function iptv_out(devres) {
	let level = 'ok', reasons = [];

	if (iptv.state == 'stalled') {
		/* the new channel did not start after a channel change: yellow, the
		 * operator's stop of a channel being watched is red */
		level = iptv.stall_zap ? 'warn' : 'fail';
		push(reasons, { c: 'stream_stalled', since: iptv.stall_since });
	}
	else if (iptv.dip) {
		level = 'warn';
		push(reasons, { c: 'stream_dip' });
	}

	if (devres && devres.level != 'ok') {
		level = worst(level, devres.level);
		for (let r in devres.reasons) push(reasons, r);
	}
	if (level == 'ok' && C.recent_level('iptv', 'stream') != 'ok') {
		level = 'warn';
		push(reasons, { c: 'recent_events' });
	}

	/* picture quality: yellow for a while after errors, or when it cannot run */
	if (C.cfg.iptv.quality) {
		if (tsq.err) {
			level = worst(level, 'warn');
			push(reasons, { c: 'ts_' + tsq.err });
		}
		else if (C.recent_level('iptv', 'quality') != 'ok') {
			level = worst(level, 'warn');
			/* what the recent quality event was: "picture errors" (lost
			 * packets) was shown also for a delivery jitter or a TR 101 290
			 * note with nothing lost */
			push(reasons, { c: tsq_recent_reason() });
		}
		if (tsq.drop_ts && now() - tsq.drop_ts < TSQ_DROP_SHOW) {
			level = worst(level, 'warn');
			push(reasons, { c: 'ts_drops' });
		}
	}

	/* (the decoder went off, its entry waits: nothing plays) */
	let off = dec_off_fn ? dec_off_fn() : false;
	let o = {
		level, reasons, state: off ? 'idle' : iptv.state, since: off ? iptv.low_w : iptv.state == 'stalled' ? iptv.stall_since : iptv.since,
		kbps: iptv.kbps, pps: iptv.pps, avg: round(iptv.avg, 0),
		device: C.cfg.iptv.vlan ? sprintf('VLAN %d', C.cfg.iptv.vlan) : C.cfg.iptv.device,
		direction: C.cfg.iptv.direction, min_kbps: C.cfg.iptv.min_kbps,
		sample_interval: iptv_fast() ? C.cfg.iptv.sample_interval : C.cfg.interval,
		min: iptv.tick?.min, stall_s: iptv.tick?.stall_s
	};
	if (C.cfg.iptv.quality) o.quality = tsq_out();

	if (C.cfg.iptv.vlan) {
		o.vlan = { id: C.cfg.iptv.vlan, bridge: vl.bridge, upstream: vl.upstream, ports: vl.ports, error: vl.error };
		if (vl.error && vl.error != 'stats_off') {
			level = worst(level, 'warn');
			push(reasons, { c: 'vlan_' + vl.error, vlan: C.cfg.iptv.vlan });
			o.level = level;
		}
	}

	let brname = C.cfg.iptv.bridge || (C.cfg.iptv.vlan ? vl.bridge : null);
	if (brname) {
		let b = `${brname}`;
		/* (/ 100.0: as integers 25999 cs were 259 s, not rounded to 260) */
		let cs = (f) => { let v = num(rd(b, `bridge/${f}`), null); return (v == null) ? null : round(v / 100.0, 0); };
		o.bridge = {
			name: b,
			snooping: rd(b, 'bridge/multicast_snooping'),
			querier: rd(b, 'bridge/multicast_querier'),
			igmp_version: rd(b, 'bridge/multicast_igmp_version'),
			/* kernel timers are in centiseconds */
			membership_interval: cs('multicast_membership_interval'),
			query_interval: cs('multicast_query_interval'),
			mdb: C.cfg.iptv.vlan ? vl.mdb : bridge_mdb(b)
		};
	}

	if (C.cfg.iptv.igmp) {
		o.igmp = {
			dev: C.cfg.iptv.igmp_dev || null,
			found: igmp.found, version: igmp.version,
			groups: igmp.groups, current: chn_current(), last_change: igmp.last_change,
			proxy: igmp.proxy ?? igmp.last_name, proxy_running: igmp.proxy != null, proxy_seen: igmp.proxy_seen
		};
		if (igmp.proxy == null && igmp.proxy_seen) {
			level = worst(level, 'warn');
			push(reasons, { c: 'proxy_down', name: igmp.last_name });
			o.level = level;
		}
		o.igmpq = igmpq_out();
		if (o.igmpq?.silent && !o.igmpq.router) {
			level = worst(level, 'warn');
			push(reasons, { c: 'igmp_noquery', since: o.igmpq.since });
			o.level = level;
		}
	}
	o.channels = chn_out(o);
	return o;
}

/* the channel watched while the stream played is no longer subscribed, and
 * no other one was joined since the data stopped (that is a channel change) */
function watch_left() {
	if (iptv.watch == null || igmp.groups == null || index(igmp.groups, iptv.watch) >= 0) return false;
	let from = iptv.low_w ?? iptv.stall_since;
	if (from != null)
		for (let g in igmp.groups)
			/* (the guide a decoder joins on its way to standby is no channel) */
			if ((igmp.joined[g] ?? 0) > 0 && igmp.joined[g] >= from - 5 && !is_data(g)) return false;
	return true;
}

/* true when the membership data works (groups were seen before) and
 * nobody is subscribed to any channel right now: a decoder that is switched
 * off leaves its groups, a freeze with the decoder on does not (or the
 * decoder joins again within seconds) */
let ns_err = null;
function nobody_subscribed() {
	/* an error here left a stop undecided for good (asked every second
	 * until the stream came back): then it is judged a freeze */
	try {
		if (!C.cfg.iptv.igmp || !(C.cfg.iptv.off_after > 0) || !igmp.seen || igmp.groups == null || igq_expired(now()))
			return false;
		/* the proxy's upstream device is gone, or the proxy itself: the empty
		 * list is the router's doing, no decoder left anything (a proxy that
		 * crashed was logged as "decoder switched off") */
		if (!C.cfg.iptv.vlan && (igmp.found === false || (igmp.proxy_seen && igmp.proxy == null))) return false;
		/* nothing subscribed, or the channel that was being watched was left
		 * (another decoder or a service group may keep other groups joined) */
		return length(igmp.groups) == 0 || watch_left();
	}
	catch (e) {
		if (ns_err != `${e}`) {
			ns_err = `${e}`;
			warn(`isp-tester: iptv: membership check failed: ${e}\n${e.stacktrace?.[0]?.context ?? ''}\n`);
		}
		return false;
	}
}

/*
 * The home ports' counters cannot show that nobody got the stream:
 *  - the bridge does not snoop (it floods every port): the stream does go
 *    out of them, so counters that show (almost) nothing do not see what the
 *    switch chip forwards on its own (DSA hardware bridging);
 *  - the stream played for longer than an operator keeps sending a group
 *    nobody asks for (IGMPv2 membership: 260 s): someone behind this router
 *    kept asking for it.
 * Seen on the second router (its uplink to the main one, a decoder and a
 * phone on its ports, snooping off): every freeze of the decoder behind it -
 * the same second the main router logged it - was "this router passed it on
 * to nobody (nobody watched it here)", after three hours of watching.
 */
function fw_blind() {
	if (iptv.state == 'playing' && iptv.since != null && now() - iptv.since > 300) return true;
	let br = vl.bridge;
	return valid_dev(br) && rd(br, 'bridge/multicast_snooping') == '0';
}

/*
 * The stream comes in from the ISP but the bridge sent (almost) none of it
 * on to the home ports: nobody at home gets it, so its stop is nobody's
 * freeze. Seen at night: a decoder in standby fetches its guide/update
 * group for a minute; after it left, the operator still sent the group
 * for ~30 s until its own membership ran out, and that tail stopping was a
 * freeze "with the channel still subscribed" (the service groups the
 * decoders keep joined in standby are always listed) - an ISP fault in the
 * analysis. Judged on the last seconds the data flowed (the window is not
 * moved while it is below the threshold). Fail-safe: other traffic on the
 * home ports only makes it look watched; with snooping off the bridge
 * floods every port and it always does.
 * Only a stream that never reached the home: one that did and then stopped
 * being forwarded while still coming in is the bridge dropping a decoder's
 * membership (snooping/querier trouble at home) - left to the usual checks.
 */
function unwatched() {
	return !!C.cfg.iptv.vlan && C.cfg.iptv.off_after > 0 && !iptv.fw_seen && iptv.fw_n >= 3 &&
		iptv.fw_up > 0 && iptv.fw_dn < iptv.fw_up * 0.25 && !fw_blind();
}

/*
 * The decoders in standby fetch data every night (~04:27: programme guide,
 * update): a group of 1.5-2.5 Mbit/s for ~3 min, which reaches the home ports
 * (both decoders take it) and pauses on and off while it is sent. Each pause
 * was a freeze (err) and a "fail" sample, though nobody watched: the
 * unwatched check does not catch it, the data did reach the decoders.
 * Taken as such a fetch: a stream whose highest average stayed below
 * svc_kbps, far below the usual TV bitrate (30 %, once one was learned), and
 * whose group has no channel name (a TV or radio channel has one, from the
 * stream's own SDT) - a radio or SD channel is not mistaken for it.
 */
function svc_stream() {
	let lim = C.cfg.iptv.svc_kbps;
	/* a named channel played in this stream (TVN HD watched for 15 s while
	 * zapping, its end judged when the decoder had already joined the next,
	 * still unnamed group): not a data fetch */
	if (iptv.sess_named || iptv.sess_av) return false;
	/* what the stream carries, when the helper read it: decides alone (the
	 * bitrate and the name below are only a guess without it) */
	let gk = iptv.watch ?? chn_current();
	if (is_data(gk)) return true;
	if (is_av(gk)) return false;
	if (!(lim > 0) || iptv.sess_avg == null || iptv.sess_avg >= lim) return false;
	if (iptv.typ != null && iptv.sess_avg >= iptv.typ * 0.3) return false;
	let g = iptv.watch ?? chn_current();
	return !(g != null && chn_name(g) != null);
}

/*
 * A decoder's own leave of the channel that stopped, sent with the stop (from
 * 3 s before the data stopped to a sample and 2 s after it): the decoder was
 * switched off or went to standby. Seen by the helper (-M) on the port
 * towards the ISP. The bridge's table is no help there: with the operator as
 * the querier the bridge drops a group only after the operator's
 * group-specific queries (or when the membership runs out), while the
 * operator stops the stream at once - the channel was "still subscribed"
 * long after leave_wait(), and the switch-off was an err stream_stall (a
 * notification, red, counted against the operator), then a stream_resume
 * "channel change" on the guide the decoder keeps joined in standby, a
 * stream_off and a stream_start of that guide (real export 30.11 15:20).
 * Returns the time of the leave, null when there was none.
 */
function leave_with_stop(from) {
	let w = iptv.watch;
	if (!C.cfg.iptv.igmp || from == null || w == null) return null;
	let step = (C.cfg.iptv.sample_interval > 0) ? C.cfg.iptv.sample_interval : C.cfg.interval;
	let fresh = mem.hosts != null && mem.ts != null && now() - mem.ts <= 30;
	for (let mac, h in (fresh ? mem.hosts : {})) {
		if (h?.leave == null || h.leave < from - 3 || h.leave > from + step + 2) continue;
		/* its leave of that channel, or it left everything (the helper
		 * keeps only the last leave: the channel's may be hidden by the
		 * leave of another group in the same second) */
		if (h.leave_grp != w && !mem_left(mac, h)) continue;
		/* reported again since: still watching it */
		if ((h.groups?.[w] ?? 0) > h.leave) continue;
		return h.leave;
	}
	/* the journal keeps every leave, not only each decoder's last one */
	let lv = jrn_left(w, from - 3, from + step + 2);
	/* (to the millisecond: cut to the second, the decoder's last report of that
	 * same second, before the leave, read as "asked for again" - a freeze) */
	return lv ? lv.ts : null;
}

/* the channel left with the stop was asked for again (a decoder retrying
 * after a freeze leaves and joins the same channel): it is a freeze */
function lv_rejoined() {
	let w = iptv.watch;
	if (iptv.lv == null || w == null) return false;
	/* the leaves of the members (mem) are in whole seconds */
	let whole = iptv.lv == int(iptv.lv), lv = whole ? iptv.lv : int(iptv.lv + 0.5);
	if (jrn_fresh() && jrn_last('R', w, iptv.lv + (whole ? 0.5 : 0.001), now() + 5) != null) return true;
	if (mem.hosts == null || mem.ts == null || now() - mem.ts > 30) return false;
	for (let mac, h in mem.hosts)
		if ((h?.groups?.[w] ?? 0) > lv) return true;
	return false;
}

/*
 * This router saw the decoder go off just now: the data stopped, its own
 * leave came with it, and nobody here asked for the channel again. The entry
 * (stream_off) waits off_after s - a decoder may only be changing the channel -
 * but the card, the samples and the second router's status need not say
 * "playing" and "fault" meanwhile. Not for longer than about that: then it is
 * decided. Without a leave of its own (the bridge's list ran empty) the same,
 * once that was seen (held).
 */
function dec_off_now() {
	if (iptv.state != 'playing' || iptv.low_w == null || iptv.zap || iptv.unw || iptv.svc) return false;
	let t = now() - iptv.low_w;
	if (t < 0 || t > max(15, C.cfg.iptv.off_after) + C.cfg.interval) return false;
	/* another decoder reported the channel and did not leave it: it froze */
	for (let mac, h in (mem.ts != null && now() - mem.ts <= 30 ? mem.hosts ?? {} : {}))
		if (now() - (h?.groups?.[iptv.watch] ?? 0) <= 260) return false;
	if ((iptv.lv ?? leave_with_stop(iptv.low_w)) != null) {
		let lv = iptv.lv;
		iptv.lv ??= leave_with_stop(iptv.low_w);
		let again = lv_rejoined();
		iptv.lv = lv;
		return !again;
	}
	return !!iptv.held && nobody_subscribed();
}
dec_off_fn = dec_off_now;

/*
 * s from the start of a stop until a channel that is still subscribed may be
 * called a freeze. A decoder switched off (standby) sends an IGMP leave; the
 * bridge keeps the group in its table for its last-member time after it
 * (last_member_count x last_member_interval: 2 x 1 s by default, the
 * group-specific queries in between), while an operator with fast leave stops
 * the stream at once. Judged stall_after s after the stop (2 s), the channel
 * was often still listed: the switch-off was a freeze (err, a notification,
 * counted against the operator). The table is read once per sample, and the
 * stop may begin up to a sample before the first low reading: two samples
 * more. Only where the membership can tell "nobody watches" (bridged VLAN
 * with IGMP followed); a proxy leaves upstream only after its own wait, so
 * the stop never comes before the group is gone there.
 */
function leave_wait() {
	if (!C.cfg.iptv.vlan || !C.cfg.iptv.igmp || !(C.cfg.iptv.off_after > 0) || !igmp.seen || !valid_dev(vl.bridge)) return 0;
	let n = num(rd(vl.bridge, 'bridge/multicast_last_member_count'), 2);
	/* (in centiseconds) */
	let iv = num(rd(vl.bridge, 'bridge/multicast_last_member_interval'), 100) / 100.0;
	let step = (C.cfg.iptv.sample_interval > 0) ? C.cfg.iptv.sample_interval : C.cfg.interval;
	return min(10, max(1, n * iv)) + 2 * step + 0.5;
}

/*
 * The start logged before the channel could be told (the collector just
 * started: no join seen yet, the helper not read yet) showed the list of all
 * joined groups - "224.2.2.2, 225.0.71.1, 239.239.0.32, …" - while TVP2 HD
 * played. Its channel is filled in once it is known (first minute only).
 */
function start_channel() {
	let e = iptv.start_ev;
	if (e?.type != 'stream_start' || e.host || e.d == null || e.d.grp != null || e.d.svc) return;
	if (now() - e.ts > 60) return;
	let g = iptv.watch;
	if (g == null || is_data(g)) return;
	e.d.grp = g;
	e.d.ch = chn_label(g);
	if (C.save_events) C.save_events();
}

/* the decoder was switched off: the stream stopped with nobody subscribed */
function iptv_mark_off(w) {
	/* a data fetch of the decoders: logged once (its end), the pauses in it
	 * and its next pieces not at all */
	if (iptv.svc || iptv.svc_q) {
		/* logged when no next piece came for 2 min (svc_flush). Its start:
		 * of the first piece (svc_t0 is set again by the next stream that
		 * starts before the entry is written - the fetch was "1 s") */
		iptv.svc_until = now() + 120;
		iptv.svc_t1 ??= iptv.svc_t0 ?? iptv.since;
		iptv.svc_end = iptv.low_w ?? w;
		iptv.svc_max = max(iptv.svc_max ?? 0, iptv.sess_avg ?? 0);
	}
	else {
		C.emit('info', 'iptv', 'stream', 'stream_off', { avg: round(iptv.avg, 0), unwatched: iptv.unw || null }, iptv.low_w);
		/* a decoder going to standby keeps its guide joined, which flows on
		 * (0.8-1 Mbit/s, no name): that was a stream_start right after the
		 * switch-off. A low stream that starts within 2 min is taken for a
		 * data fetch (logged once, at its end), as after a fetch */
		iptv.svc_until = now() + 120;
	}
	iptv.svc = iptv.svc_q = false;
	iptv.start_ev = null;
	iptv.state = 'idle';
	iptv.since = w;
	/* (a dip noticed while it was going off kept the card yellow -
	 * "bitrate much lower than usual" - for as long as it stayed off) */
	iptv.dip = false;
	iptv.low_m = iptv.low_w = null;
	iptv.held = iptv.pend = iptv.unw = iptv.zap = false;
	iptv.lv = null;
	iptv.hold_def = 0;
	iptv.tmin = null;
}

/* the low seconds of a stop not decided yet count in the minimum only once
 * it is a freeze (or a short drop): a switch-off or a channel change are no
 * low bitrate of the stream */
function tmin_keep() {
	if (iptv.tmin != null && iptv.acc)
		iptv.acc.min = (iptv.acc.min == null) ? iptv.tmin : min(iptv.acc.min, iptv.tmin);
	iptv.tmin = null;
}

/*
 * When did the ISP last hear about the channel that stopped? A report for
 * it sent out of the ISP-side port (seen by the helper with the operator's
 * queries, -Q). Older than the time the operator keeps a channel without one
 * (twice its query interval plus the response time) = it dropped the channel
 * because no answer came from here: the router or the decoder, not the ISP.
 * Empty without the helper's data (no queries seen, an older helper).
 */
function stall_rep(grp, ts) {
	if (grp == null || ts == null || !igq.on || !igq.ever || tsq.flow == null || now() - tsq.flow.ts > 30) return {};
	let lim = round(igmpq_limit(), 0);
	/* A channel the ISP keeps sending is one it gets reports for: it stops a
	 * channel without them after `lim`. So "no report for X" can only be true
	 * up to about that long before the stop; with the channel flowing far
	 * longer, the reports went out where the helper cannot see them (the
	 * switch chip passes them from the decoder's port to the uplink by
	 * itself) - "no IGMP report for it went to the ISP in 5 d", "...in 2 d"
	 * on the main router. Nothing is claimed then */
	let cap = 2 * lim + 60;
	/* since when this channel flows (a gap of up to 2 min is the same session) */
	let seen = tsq.first?.[grp]?.from, last = null;
	for (let x in (tsq.reps?.[grp] ?? [])) if (x <= ts) last = x;
	if (last != null && (seen == null || last >= seen - 5)) {
		let ago = ts - last;
		return (ago <= cap) ? { rep_ago: ago, limit: lim } : {};
	}
	/* none in this session: evidence only once that is longer than the limit -
	 * and only where reports are seen at all (on a router whose switch passes
	 * every report in hardware the helper never sees one) */
	if (!tsq.rep_ever || igq.since == null || seen == null) return {};
	let dur = ts - max(igq.since, seen);
	return (dur > lim && dur <= cap) ? { rep_ago: dur, limit: lim, no_rep: 1 } : {};
}

/* log the start of a stall (ts = moment the data stopped). The channel is
 * the one that stopped (iptv.watch), not the one being switched to: at a
 * channel change the new group is already joined, it was the freeze's
 * channel. zap: the new channel did not start after a channel change */
/* the channel switched to that does not come: the group joined last (not
 * the one watched before, not a data group) */
function zap_target() {
	let t = now(), gs = igmp.groups ?? [];
	for (let i = length(igmp.hist) - 1; i >= 0; i--) {
		let h = igmp.hist[i];
		if (h.ts < t - 30) break;
		for (let x in (h.after ?? []))
			if (index(h.before ?? [], x) < 0 && x != iptv.watch && index(gs, x) >= 0 && !is_data(x)) return x;
	}
	return null;
}

/*
 * Did the channel really stop arriving from the ISP? Only then may the freeze
 * be called the operator's: 'gone' / 'flowing' / 'unknown'. A second router's
 * uplink is the main router, and an outgoing device says nothing about what
 * came in: unknown there. f: the helper's read to judge by, when not the last
 * one (iptv.low_f: the data is back already).
 */
function uplink_state(grp, ts, f) {
	if (C.cfg.peer?.role == 'send' || (!C.cfg.iptv.vlan && C.cfg.iptv.direction == 'tx')) return 'unknown';
	f ??= tsq.flow;
	/* the helper's view, when it is from after the data stopped */
	if (f && grp != null && ts != null && f.ts >= ts + 2 && now() - f.ts < 30) {
		let g = filter(f.groups, (x) => x.grp == grp)[0];
		return (g && (g.idle ?? 0) <= 2 && (g.kbps ?? 0) >= C.cfg.iptv.min_kbps) ? 'flowing' : 'gone';
	}
	/* else the counter the freeze was measured on, when it is the port
	 * towards the ISP's own (vlan_sample falls back to the busiest port) */
	if (C.cfg.iptv.vlan) return (vl.upstream && !vl.error && vl.cnt_up !== false) ? 'gone' : 'unknown';
	return (C.cfg.iptv.direction == 'rx') ? 'gone' : 'unknown';
}

/*
 * The ISP stops a channel it gets no IGMP report for. When the channel
 * stopped on the uplink, had any home port of this router still a
 * membership of it (the bridge's table, port_watch)? Without one nothing
 * reported it any more - the decoders' entries expired here first (report
 * suppression between two decoders, the router's own timers) - and the ISP
 * stopping it is what follows, not the cause: the router's side. Real case:
 * both decoders' entries expired, and 52 s later the ISP stopped sending.
 * The seconds since the last entry, null = held, or not known (no table:
 * snooping off, a second router; watched for less than a membership time)
 */
const HELD_SLACK = 5;
function home_held(grp, ts) {
	if (grp == null || ts == null || vl.held_since == null || C.cfg.peer?.role == 'send') return null;
	let last = vl.held[grp];
	if (last != null && last >= ts - HELD_SLACK) return null;
	/* never seen held: only after a whole membership interval of watching */
	if (last == null) return (ts - vl.held_since >= 260) ? max(0, int(ts - vl.held_since)) : null;
	return int(ts - last);
}

/*
 * The journal around a freeze, for its details: [ [ s relative to the stop,
 * kind (G Q r R L), channel, decoder (1, 2... in the order they appear here,
 * never a MAC), s a query waits ], ... ]. At most JR_MAX entries, those about
 * the channel that stopped first; null = nothing seen.
 */
const JR_FROM = 10, JR_TO = 3, JR_MAX = 12;
function jrn_slice(grp, ts) {
	if (!jrn_fresh() || ts == null) return null;
	/* (a second router whose switch passes the decoders' messages by itself
	 * would show queries nobody seems to answer) */
	if (C.cfg.peer?.role == 'send' && !jrn_out_seen()) return null;
	let l = [];
	for (let e in (tsq.jrn ?? []))
		if (e.ts >= ts - JR_FROM && e.ts <= ts + JR_TO) push(l, e);
	if (length(l) > JR_MAX) {
		let rank = map(l, (e, i) => ({ i, r: ((grp != null && e.grp == grp) ? 0 : (e.k == 'G' || e.k == 'L') ? 100 : 200) + absf(e.ts - ts) }));
		let keep = {};
		for (let x in slice(sort(rank, (a, b) => a.r - b.r), 0, JR_MAX)) keep[`${x.i}`] = true;
		l = filter(l, (e, i) => keep[`${i}`]);
	}
	if (!length(l)) return null;
	let num = {}, n = 0;
	return map(l, (e) => {
		if (e.h != null) num[e.h] ??= ++n;
		return [ round(e.ts - ts, 1), e.k, e.grp, (e.h != null) ? num[e.h] : null, e.mr ? round(e.mr, 1) : null ];
	});
}

/*
 * What came before the data did again (stream_resume d.by), a = when it
 * stopped, b = when it was back, to = the channel it came back on:
 *   join  another channel was asked for (the viewer switched)
 *   gq    the decoder's answer to the ISP's general query
 *   rep   a report for the channel on its own (joined again)
 *   unk   nothing of it seen
 * The ISP starts a channel within a second or two of the report: older
 * messages than that are not taken for the reason. null = no journal here.
 */
const BY_WIN = 5;
function resume_by(grp, to, a, b) {
	if (grp == null || C.cfg.peer?.role == 'send' || !jrn_fresh() || !jrn_out_seen()) return null;
	if (to != null && to != grp) return jrn_last('R', to, a - 3, b + 1) ? { by: 'join' } : { by: 'unk' };
	let r = jrn_last('R', grp, max(a, b - BY_WIN), b + 1);
	if (r) {
		let g = jrn_last('G', null, a - 10, r.ts);
		/* (a decoder that left it and asks again is no answer) */
		let l = jrn_last('L', grp, g?.ts ?? r.ts, r.ts);
		return { by: (g && r.ts - g.ts <= (g.mr ?? 10) + 1 && !l) ? 'gq' : 'rep', by_s: round(max(0, b - r.ts), 0) };
	}
	return { by: 'unk' };
}

/* until when a report may be the answer to these queries: that to a query
 * just before the stop may come after it */
function q_end(qs, ts) {
	let q = qs[length(qs) - 1];
	return max(ts + 1, q ? q.ts + (q.mr ?? 1) : 0);
}

/*
 * The ISP's last query about the channel before it stopped (from a on) and
 * the answer to it: { d: s from the query to the first report after it (null =
 * none), lim: s the query waits (null = not known) }, null = no query. It is
 * often sent several times within a second (last member query count): an answer
 * to any of them counts, measured from the last query before it. from(x): only
 * reports it takes.
 */
const Q_EDGE = 0.9;     /* an answer later than this part of the time is "on the edge" */
function q_answer(grp, a, ts, from) {
	let qs = jrn_all('Q', grp, a, ts + 1.5), n = length(qs);
	if (!n) return null;
	let i = n - 1;
	while (i > 0 && qs[i].ts - qs[i - 1].ts <= (qs[i - 1].mr ?? 1) + 0.5) i--;
	for (let r in jrn_all('R', grp, qs[i].ts, q_end(qs, ts))) {
		if (from && !from(r)) continue;
		let q = qs[i];
		for (let x in slice(qs, i)) if (x.ts <= r.ts) q = x;
		return { d: r.ts - q.ts, lim: q.mr };
	}
	return { d: null, lim: qs[n - 1].mr };
}

/*
 * The evidence of a freeze from the IGMP journal, and who it points at
 * (d.who). Seconds relative to the stop (negative = before it):
 *   ev.lv   a leave of the channel went out          ev.q   the ISP asked about just this channel
 *   ev.rep  s since the last report for it went out  ev.gq  s since the ISP's last general query
 *   ev.on / ev.off  other channels still flowing on the uplink / stopped in the same seconds
 *   ev.ans / ev.lim  s from the query to the answer, and how long the query waits for one
 * who:
 *   left     a decoder here left the channel with the stop and nobody else here reported it: the viewer or the decoder, not the ISP
 *   isp_q    nobody here left it, the ISP asked, the answer went out in time, it stopped anyway: probably
 *            the ISP (whether the answer got there is not seen; the query probably came from another
 *            subscriber's leave)
 *   zap_q    one decoder here left it, the ISP asked, ANOTHER one here answered in time, it stopped anyway:
 *            the ISP cut a channel that was still watched
 *   q_unsure the ISP asked and an answer went out, but it cannot be told whether that was enough (miss):
 *            edge / late  the answer came at 90-100 % of the time / after it
 *            lim   how long the query waits is not known (an older helper)
 *            gap   the journal may lack messages of these seconds
 *            dec   it is not known which decoder answered
 *            noq   another decoder reported it after the leave, but no query was seen
 *   q_noans  the ISP asked about the channel and nothing here answered: the home side
 *   norep    the ISP had heard nothing about it for longer than it keeps one: the home side
 *   isp_all  every channel from the ISP stopped at once: the ISP (or the line to it)
 *   isp      reports went out, no leave, and the ISP stopped just this channel: the ISP
 *   blind    the decoders' messages are not seen on this port: cannot be told
 * Only on the router at the ISP's port (a second router's uplink is the main
 * router: it gets the verdict from there, see peer.uc).
 */
function stall_ev(grp, ts, up, rep, nohome, f) {
	if (grp == null || ts == null || C.cfg.peer?.role == 'send' || !jrn_fresh()) return {};
	let ev = {}, r1 = (x) => round(x, 1);
	/* a leave after the stop, and the same channel joined again: the decoder
	 * retrying because the data stopped, not the reason why it did */
	let retry = (x) => x.ts > ts + 1.5 && jrn_last('R', grp, x.ts + 0.001, now() + 5) != null;
	/* (not simply the last one: the viewer who zaps after the freeze sends a
	 * leave and gets a query for it, and these hid the ones from before the
	 * stop - a query nobody answered read "reports went out ... the ISP") */
	let lvs = jrn_all('L', grp, ts - 10, ts + 3), qs = jrn_all('Q', grp, ts - 10, ts + 3);
	let real = filter(lvs, (x) => !retry(x)), lv = real[length(real) - 1] ?? lvs[length(lvs) - 1];
	let before = filter(qs, (x) => x.ts <= ts + 1.5), q = before[length(before) - 1] ?? qs[length(qs) - 1];
	let rp = jrn_last('R', grp, ts - JRN_KEEP, ts + 1), gq = jrn_last('G', null, ts - JRN_KEEP, ts);
	if (lv) ev.lv = r1(lv.ts - ts);
	if (q) ev.q = r1(q.ts - ts);
	if (rp) ev.rep = r1(ts - rp.ts);
	if (gq) ev.gq = r1(ts - gq.ts);
	let on = 0, off = 0;
	f ??= tsq.flow;
	if (f && now() - f.ts <= 30)
		for (let x in (f.groups ?? [])) {
			if (x.grp == grp || is_data(x.grp)) continue;
			let idle = x.idle ?? 0;
			if (idle <= 2 && (x.kbps ?? 0) >= C.cfg.iptv.min_kbps) on++;
			else if (absf(f.ts - idle - ts) <= 3) off++;
		}
	ev.on = on;
	ev.off = off;
	let who = null, miss = null, all_off = up == 'gone' && off > 0 && on == 0;
	let left = length(real) ? lv : null;
	/* a decoder other than the one that left reported it after the leave (o),
	 * or one that cannot be told apart from it (u) */
	let o = null, u = null;
	if (left)
		for (let x in jrn_all('R', grp, left.ts, q_end(jrn_all('Q', grp, left.ts - 0.1, ts + 1.5), ts))) {
			if (x.h != null && left.h != null) { if (x.h != left.h) o ??= x; }
			else u ??= x;
		}
	/* the answer to the ISP's query (after the leave, if there was one) */
	let an = q_answer(grp, left ? left.ts - 0.1 : ts - 10, ts, (left && o) ? ((x) => x.h != null && x.h != left.h) : null);
	if (an?.d != null) { ev.ans = round(an.d, 2); if (an.lim) ev.lim = round(an.lim, 1); }
	/* what keeps the answer from proving anything, null = nothing */
	let doubt = () => !jrn_whole(ts - 10, ts + 1) ? 'gap' : !(an.lim > 0) ? 'lim' :
		(an.d > an.lim) ? 'late' : (an.d >= an.lim * Q_EDGE) ? 'edge' : null;
	if (left && !o && !u) who = 'left';
	else if (!left && !jrn_out_seen()) who = 'blind';
	else if (left) {
		/* somebody else here still watched it */
		if (all_off) who = 'isp_all';
		else if (!o) { who = 'q_unsure'; miss = 'dec'; }
		else if (!an) { who = 'q_unsure'; miss = 'noq'; }
		else if (an.d == null) who = 'left';
		else {
			miss = doubt();
			who = miss ? 'q_unsure' : 'zap_q';
		}
		if (who != 'left' && up != 'gone') who = miss = null;
	}
	/* (a query after the stop, the ISP's reaction to such a leave, stopped nothing) */
	else if (an && an.d == null) {
		if (jrn_whole(ts - 10, ts + 1)) who = 'q_noans';
		else { who = 'q_unsure'; miss = 'gap'; }
	}
	else if (an && up == 'gone' && !all_off) {
		miss = doubt();
		who = miss ? 'q_unsure' : 'isp_q';
	}
	else if (nohome != null && up != 'flowing') who = 'norep';
	else if (rep?.limit && rep.rep_ago != null && rep.rep_ago > rep.limit) who = 'norep';
	else if (all_off) who = 'isp_all';
	else if (up == 'gone' && (rp != null || rep?.rep_ago != null)) who = 'isp';
	return { ev, ...(who ? { who } : {}), ...(miss ? { miss } : {}) };
}

/*
 * The port towards the ISP had trouble around the freeze: CRC/frame errors,
 * its link dropping for a moment or going down. Real case (20.12 12:42):
 * the router was moved, eth1 logged 7 CRC errors, the stream stopped 3 s
 * later, every ping target lost 17 % and the link dropped 7 s after that -
 * and the freeze read "the ISP stopped sending (the channel was gone on the
 * uplink)". The channel was gone because the cable did not carry it: a loose
 * plug or a bad crimp, not the operator. Judged on both sides of the stop
 * (the link event comes with the next port reading, up to 10 s later):
 * at the stall from the events before it, and again by link_mark() when a
 * port event comes after it.
 */
const LINK_WIN = 15;
const LINK_TYPES = { link_down: true, link_flap: true, errors: true, drops: true, port_pause: true };

function uplink_dev() {
	if (C.cfg.peer?.role == 'send') return null;
	/* IPTV set by its device (eth1.387), not by the VLAN: that device - it was
	 * no port at all, and a freeze with CRC errors on it was the operator's */
	return vl.upstream || C.cfg.iptv.upstream || (C.cfg.iptv.direction == 'rx' ? C.cfg.iptv.device : null) || null;
}

/* a port event that is trouble of the line or of the router's port, not of
 * the operator: link lost, errors with CRC; and from the chip's counters
 * (portq.uc): the port's receive buffer overflowing (drops d.buf: the
 * router could not take the data in) and pause frames the router sent the
 * ISP's device (d.tx: its receive buffer was full). Pause frames the ISP's
 * device sent (d.rx) only hold back the router's upload: not counted */
function link_bad(e, dev) {
	/* the port itself, or the port under a VLAN device */
	let on = e.d?.dev ?? e.src;
	if (e.host || !LINK_TYPES[e.type] || dev == null || (on != dev && on != replace(dev, /\.[0-9]+$/, '')) || e.d?.boot || e.d?.main || e.d?.peer || e.d?.ctest) return false;
	if (e.type == 'drops') return (e.d?.buf ?? 0) > 0;
	if (e.type == 'port_pause') return (e.d?.tx ?? 0) > 0;
	return e.type != 'errors' || (e.d?.crc ?? 0) > 0 || (e.d?.err ?? 0) > 0;
}

/* what the trouble was: crc (errors), link (down / flapping), overflow, pause;
 * test = the user's own test took the port down */
function link_why(e) {
	if (e.d?.fault == 'loop' || e.d?.fault == 'port') return 'test';
	return { errors: 'crc', drops: 'overflow', port_pause: 'pause' }[e.type] ?? 'link';
}

/* the time span the event covers: errors are counted since d.from */
function link_span(e) {
	return [ (e.type == 'errors' && type(e.d?.from) == 'int') ? min(e.d.from, e.ts) : e.ts, e.ts ];
}

/* the event on the port towards the ISP around ts that explains a freeze, or null */
function uplink_event(ts) {
	let dev = uplink_dev();
	if (dev == null || ts == null || !C.events) return null;
	let evs = C.events();
	for (let i = length(evs) - 1; i >= 0; i--) {
		let x = evs[i];
		if (x.ts < ts - 2 * LINK_WIN) break;
		let sp = link_span(x);
		if (link_bad(x, dev) && sp[1] >= ts - LINK_WIN && sp[0] <= ts + LINK_WIN) return x;
	}
	return null;
}

function uplink_trouble(ts) {
	return uplink_event(ts) ? uplink_dev() : null;
}

/* the fields a freeze gets when the port towards the ISP explains it */
function uplink_fields(ts) {
	let x = uplink_event(ts);
	return x ? { link: uplink_dev(), link_why: link_why(x) } : null;
}

/* a port event just logged: the freezes of the last seconds around it
 * (this router's, and the second router's judged by this one) were the line */
function link_mark(e) {
	let dev = uplink_dev();
	if (!link_bad(e, dev) || !C.events) return;
	let sp = link_span(e), evs = C.events(), n = 0, stalled = {};
	for (let i = length(evs) - 1; i >= 0; i--) {
		let x = evs[i];
		if (x.ts < sp[0] - 3 * LINK_WIN) break;
		if (x.area != 'iptv' || x.d?.zap || x.d?.main) continue;
		/* a link taken down by hand explains only what came of that */
		if (!!x.d?.fault != !!e.d?.fault) continue;
		let near = x.ts >= sp[0] - LINK_WIN && x.ts <= sp[1] + LINK_WIN;
		if (x.type == 'stream_stall' && near && x.d?.who != 'left') {
			if (x.host) { if (x.d.mw != 'link') { x.d.mw = 'link'; delete x.d.mmiss; x.d.mlink = dev; x.d.mlink_why = link_why(e); n++; } }
			else if (x.d.who != 'link') { x.d.who = 'link'; delete x.d.miss; x.d.link = dev; x.d.link_why = link_why(e); n++; }
			stalled[x.host ?? ''] = x.ts;
		}
	}
	/* their resumes ("the channel was subscribed, the ISP stopped sending") */
	for (let x in evs)
		if (x.area == 'iptv' && x.type == 'stream_resume' && stalled[x.host ?? ''] != null &&
		    x.ts >= stalled[x.host ?? ''] && x.ts - stalled[x.host ?? ''] <= 300 && x.d?.link == null) { x.d.link = dev; x.d.link_why = link_why(e); n++; }
	if (n && C.save_events) C.save_events();
}

/* the helper writes the journal once a second and a freeze is judged about
 * 2 s after the stop: what came just after it is added a few seconds later.
 * e = the entry, m = when (monotonic), fn = what to add */
let late = [];
const LATE_S = 5;
function late_add(typ, ts, s, fn) {
	let evs = C.events ? C.events() : [];
	for (let i = length(evs) - 1; i >= 0; i--) {
		let e = evs[i];
		if (e.ts < ts - 5) break;
		if (e.host || e.type != typ || e.area != 'iptv' || e.ts != ts) continue;
		push(late, { e, m: mono() + s, fn });
		return;
	}
}
function late_run(force) {
	if (!length(late)) return;
	let m = mono(), n = 0, keep = [];
	for (let x in late) {
		if (!force && m < x.m) { push(keep, x); continue; }
		x.fn(x.e);
		n++;
	}
	late = keep;
	if (n && C.save_events) C.save_events();
}

function iptv_flag_stall(kbps, zap) {
	let f = ch_fields(iptv.watch);
	/* zap: ch is the channel left, to_ch the one that did not start - the
	 * old one alone read "the new channel did not start · HBO HD" for a zap
	 * away from HBO HD */
	let to = zap ? zap_target() : null;
	/* a stop of a few seconds is judged only when the data is back: by what
	 * flowed during it - "the channel was still arriving on the uplink" was the
	 * data that had just come back, and a short stop of the ISP the router's */
	let fl = (kbps >= C.cfg.iptv.min_kbps) ? iptv.low_f : null;
	let up = zap ? null : uplink_state(f.grp, iptv.low_w, fl), rep = stall_rep(f.grp, iptv.low_w);
	let nh = (!zap && f.grp != null) ? home_held(f.grp, iptv.low_w) : null;
	let at = iptv.low_w, jr = jrn_slice(f.grp, at), fj = fl ?? tsq.flow;
	C.emit(zap ? 'warn' : 'err', 'iptv', 'stream', 'stream_stall', { kbps, avg: round(iptv.avg, 0),
		groups: igmp.groups != null ? length(igmp.groups) : null, ch: f.ch, grp: f.grp, zap: zap ? 1 : null,
		...(to != null ? { to_ch: chn_label(to), to_grp: to } : {}),
		...(zap ? {} : { up }),
		...(nh != null ? { nohome: nh } : {}),
		...rep,
		...(zap ? {} : ((ev, ln) => ln ? { ...ev, who: 'link', miss: null, ...ln } : ev)(stall_ev(f.grp, iptv.low_w, up, rep, nh, fl), uplink_fields(iptv.low_w))),
		...(jr ? { jr } : {}) }, iptv.low_w);
	late_add('stream_stall', at, LATE_S, (e) => {
		let j = jrn_slice(f.grp, e.ts);
		if (j) e.d.jr = j;
		/* the answer (or the query) came into the journal only now */
		if (zap || (e.d.who != 'q_noans' && e.d.who != 'isp')) return;
		let by = e.ts - at, x = stall_ev(f.grp, e.ts, up, rep, nh, fj ? { ...fj, ts: fj.ts + by } : fj);
		if (x.who == null || x.who == e.d.who) return;
		e.d.ev = x.ev;
		e.d.who = x.who;
		if (x.miss) e.d.miss = x.miss;
		/* the second router's entry of this freeze carries the verdict too */
		if (C.rejudged) C.rejudged(e);
	});
	iptv.state = 'stalled';
	iptv.stall_zap = !!zap;
	iptv.stall_to = to;
	iptv.stall_since = iptv.low_w;
	iptv.stall_m = iptv.low_m;
	iptv.low_m = iptv.low_w = null;
	iptv.held = iptv.pend = iptv.unw = iptv.zap = false;
	iptv.lv = null;
	if (iptv.acc) iptv.acc.stalls++;
	if (iptv.acc) iptv.acc.stall_s += iptv.hold_def;
	iptv.hold_def = 0;
	tmin_keep();
}

/*
 * The same seen on the wire (the IGMP journal): a leave of the channel that
 * stopped went out, and a join of another one, around the stop. The bridge's
 * table does not show it where the decoder sits behind a second router or
 * the switch passes its reports by itself: the main router's zap of 20.12
 * (TVN HD -> TVN 7 HD and back) could only be guessed. A join = a report for
 * a group that did not flow before (a refresh of another decoder's channel,
 * answering a query, is none).
 */
function jrn_zap(w, from, step) {
	if (w == null || !jrn_fresh() || jrn_left(w, from - 3, now() + 1) == null) return false;
	for (let e in tsq.jrn) {
		if (e.k != 'R' || e.grp == w || e.ts < from - 3 || e.ts > from + step + 2 || is_data(e.grp)) continue;
		let fl = tsq.first?.[e.grp];
		if (fl == null || fl.from >= from - 5) return true;
		/* zapped back to a channel left a moment ago: it had stopped before
		 * this one did (it counts as the same session for 2 min) */
		let g = filter(tsq.flow?.groups ?? [], (x) => x.grp == e.grp)[0];
		if (tsq.flow && now() - tsq.flow.ts <= 5 && (!g || tsq.flow.ts - (g.idle ?? 0) < from - 3)) return true;
	}
	return false;
}

/*
 * The channel that stopped was not left: the bridge listed it all along and no
 * decoder sent a leave of it. Another one leaving and joining then is a second
 * decoder's channel change - an outage of all channels in the same seconds was
 * not logged at all, or as "the new channel did not start". Only for a channel
 * known by its content or name and with the helper read (without it the
 * watched one is only a guess).
 */
function watch_stayed(from) {
	let w = iptv.watch;
	if (w == null || !(is_av(w) || chn_name(w) != null) || index(igmp.groups ?? [], w) < 0) return false;
	if (!tsq.flow || now() - tsq.flow.ts > 30) return false;
	for (let h in igmp.hist)
		if (h.ts >= from - 3 && index(h.after ?? [], w) < 0) return false;
	return jrn_left(w, from - 3, now() + 1) == null && leave_with_stop(from) == null;
}

/*
 * Two decoders switched off a few seconds apart: the bitrate fell below the
 * threshold with the second one, but the channel watched, known from a read
 * before the first one's, was still the first - its leave came long before
 * the stop, and the switch-off was a freeze. The one that flowed until the
 * stop is it (a fresh read of the helper tells since when each is silent).
 */
function last_stopped(from) {
	let f = tsq.flow, w = iptv.watch;
	/* no streams read: the channel is not known where no group is listed, or
	 * is already the one just joined. The one left with the stop is it (each
	 * switch-off and slower zap was a freeze) */
	if (from != null && !f && jrn_fresh() && (w == null || (igmp.joined[w] ?? 0) >= from - 3))
		iptv.watch = jrn_last('L', null, from - 3, from + max(C.cfg.iptv.sample_interval, 1) + 2)?.grp ?? w;
	if (w == null || from == null || !f || now() - f.ts > 3) return;
	let end = (e) => f.ts - (e.idle ?? 0), mine = filter(f.groups, (e) => e.grp == w)[0], best = null;
	if (!mine || end(mine) >= from - 2) return;
	for (let e in f.groups)
		if ((is_av(e.grp) || chn_name(e.grp) != null) && !is_data(e.grp) && absf(end(e) - from) <= 2 && (best == null || end(e) > end(best))) best = e;
	if (best) iptv.watch = iptv.tv = best.grp;
}

/* s a channel change may take before "the new channel did not start" */
const ZAP_MAX = 15;

/*
 * The stop came with a channel change: the channel that played was left and
 * another one joined, from 3 s before the data stopped to a sample and 2 s
 * after it (as in igmp_classify: a change seconds later is the viewer
 * reacting to a freeze). The gap of a zap is no freeze: it was an err
 * stream_stall, a red "fail" sample and 15 min of a yellow card for every
 * channel change - 11:16 / 12:35 in a real export. A group joined again
 * that was the one playing (a decoder retrying after an outage) is no change.
 */
function zap_seen(from) {
	if (from == null) return false;
	if (!C.cfg.iptv.igmp || igmp.groups == null) {
		let st = (C.cfg.iptv.sample_interval > 0) ? C.cfg.iptv.sample_interval : C.cfg.interval;
		return jrn_zap(iptv.watch, from, st);
	}
	let step = (C.cfg.iptv.sample_interval > 0) ? C.cfg.iptv.sample_interval : C.cfg.interval;
	/* joined: up to a sample and 2 s after the stop; left: any time since
	 * (the bridge drops a group only after its last-member time) */
	let add = {}, rem = {};
	for (let h in igmp.hist) {
		if (h.ts < from - 3) continue;
		for (let x in (h.before ?? [])) if (index(h.after ?? [], x) < 0) rem[x] = true;
		if (h.ts > from + step + 2) continue;
		for (let x in (h.after ?? [])) if (index(h.before ?? [], x) < 0) add[x] = true;
	}
	let w = iptv.watch, left = length(rem) > 0 || (w != null && index(igmp.groups, w) < 0);
	if (left && !watch_stayed(from))
		for (let x in add)
			if (!rem[x] && index(igmp.groups, x) >= 0 && !is_data(x)) return true;
	return jrn_zap(w, from, step);
}

/*
 * Stream state machine, fed with one bitrate measurement covering the time
 * from iptv.prev_m/prev_w to m/w. Runs every second with the fast sampler
 * (or once per tick when it is off). A stall is logged when the bitrate stays
 * below min_kbps for at least stall_after seconds; its timestamp is the
 * moment the data stopped, not the moment it was noticed.
 */
/* the decoders' data fetch is over (no next piece for 2 min): one entry */
/* force: a stream that is no next piece of it started (a channel): the
 * fetch is over now */
function svc_flush(force) {
	if (iptv.svc_end == null || (!force && (now() < iptv.svc_until || (iptv.state != 'idle' && iptv.svc_q)))) return;
	C.emit('info', 'iptv', 'stream', 'stream_off', { svc: 1, avg: round(iptv.svc_max, 0),
		dur: max(1, int(iptv.svc_end - (iptv.svc_t1 ?? iptv.svc_end))) }, iptv.svc_end);
	iptv.svc_end = iptv.svc_max = iptv.svc_t1 = null;
}

/*
 * The group of a stream just started is known to be data only once the
 * helper read its PMT (1-3 s): its start was already logged as a channel.
 * From then on it is a data fetch: the entry is marked as one (shown as
 * such; the fetch gets its usual entry at the end) and nothing in between is
 * logged. (An event already sent to the second router keeps its text.)
 */
function svc_late() {
	if (iptv.svc_q || iptv.svc || iptv.sess_av || iptv.sess_named || !is_data(iptv.watch) || !iptv.start_ev) return;
	iptv.svc_q = true;
	iptv.dip = false;
	let e = iptv.start_ev;
	iptv.start_ev = null;
	if (e?.type == 'stream_start' && !e.host) {
		e.d.svc = 1;
		if (C.save_events) C.save_events();
	}
}

/* a quiet piece (taken for the next piece of a data fetch) that is a
 * channel after all: its start is logged now, with the time it began.
 * The guide may have flowed for hours before the channel was switched on:
 * then the channel began when it was joined, or (from: the traffic before it
 * was data) now - its start was dated to when the guide began */
function svc_q_end(kbps, from) {
	iptv.svc_q = iptv.unid = false;
	svc_flush(true);
	let jt = igmp.joined[iptv.watch ?? ''] ?? 0;
	if (jt > iptv.since) from = jt;
	if (from != null && from > iptv.since) {
		iptv.since = from;
		iptv.avg = iptv.sess_avg = kbps;
	}
	iptv.svc_t0 = iptv.since;
	let f = ch_fields(iptv.watch);
	C.emit('info', 'iptv', 'stream', 'stream_start', { kbps: round(iptv.avg, 0), ch: f.ch, grp: f.grp }, iptv.since);
}

/*
 * Traffic above min_kbps that belongs to no channel: several groups joined
 * (the guide and other service groups a decoder keeps also when off) and the
 * helper sees none of them carrying a stream. A burst on them was a "stream"
 * with the list of groups as its channel, and its end a freeze - a stall /
 * resume pair every ~10 s for as long as the bursts went on. Without the
 * helper it cannot be told: then nothing changes.
 */
/* the group carrying a channel by the helper's last read (<= 30 s): a group
 * that is not data, flowing at the stream's threshold. null = none flows;
 * false = the helper was not read lately (not known) */
function chn_flowing() {
	let f = tsq.flow;
	if (!f || now() - f.ts > 30) return false;
	let best = null;
	for (let e in f.groups)
		if ((e.idle ?? 0) <= 5 && (e.kbps ?? 0) >= C.cfg.iptv.min_kbps && !is_data(e.grp) && (best == null || e.kbps > best.kbps))
			best = e;
	return best?.grp;
}

function no_channel() {
	if (iptv.watch != null || iptv.sess_named || iptv.sess_av || !C.cfg.iptv.igmp) return false;
	/* (one joined group, or a guide joined at the start, used to be needed:
	 * a decoder switched off keeps a few service groups, and traffic on the
	 * VLAN that is no stream of them - bursts of its unicast, the guide
	 * pausing - started and stopped a "stream" every ~10 s) */
	return chn_flowing() === null;
}

function iptv_update(kbps, m, w, from_m, from_w) {
	svc_flush();
	/* data again after a stop: what it is, is read now (in a long freeze the
	 * helper is read once a tick) */
	if (tsq.proc && iptv_fast() && (iptv.state == 'stalled' || iptv.low_m != null) && kbps >= C.cfg.iptv.min_kbps && now() - (tsq.flow?.ts ?? 0) > 1) {
		tsq.peek_until = mono() + PEEK_S;
		tsm_peek();
	}
	/* a channel is watched: the data groups flowing beside it are no part of
	 * it. Only where it decides (the channel's own part below min_kbps), and
	 * only on a fresh read of the helper: a data group that just stopped
	 * would make a channel that plays look stopped. A stale read asks for
	 * fresh ones (PEEK_S s of reads every second) */
	if (iptv.state != 'idle' && !iptv.svc_q && !iptv.svc && iptv.watch != null && !is_data(iptv.watch) &&
	    kbps >= C.cfg.iptv.min_kbps) {
		let dk = data_kbps();
		/* every second, from the last read (<= 15 s, data_kbps): only right
		 * after a read (<= 3 s) it went below and above the threshold with
		 * every read - a stall / resume pair every ~10 s while only the guide
		 * flowed. A fresher read is asked for */
		if (dk > 0 && kbps - dk < C.cfg.iptv.min_kbps) {
			kbps = max(0, kbps - dk);
			if (now() - (tsq.flow?.ts ?? 0) > 3) tsq.peek_until = mono() + PEEK_S;
		}
	}
	/* a bridge that lists no groups gives no sign of a channel change: the
	 * helper is asked when the bitrate changes a lot. A decoder going to standby
	 * joined its guide, which flowed on - the stop was noticed at the next tick,
	 * a freeze, too late for the leave that came with it; and a TV switched on
	 * was dated to when the guide had begun */
	if (iptv.state == 'playing' && !length(igmp.groups ?? []) && iptv.avg > 0 && now() - (tsq.flow?.ts ?? 0) > 0 &&
	    (kbps < iptv.avg / 2.0 || kbps > iptv.avg * 2)) tsq.peek_until = mono() + PEEK_S;
	kbps = round(kbps, 0);
	let active = kbps >= C.cfg.iptv.min_kbps;
	let off = false;

	/* seconds of data missing in this interval, judged against the usual
	 * bitrate; summed over a freeze it gives its length more exactly than
	 * the sample boundaries do (a gap rarely starts on a sample edge) */
	let def = (iptv.avg > 0) ? (m - from_m) * (1 - kbps / iptv.avg) : (active ? 0 : m - from_m);
	if (def < 0) def = 0;
	let prev_def = iptv.last_def ?? 0;
	iptv.last_def = def;
	let was_low = iptv.state == 'stalled' || iptv.low_m != null;

	/* the decoder joined the new channel only after the stop was put aside
	 * (nobody subscribed for a moment, or the old channel still listed): a
	 * channel change all the same, it was an err stream_stall. (Not when it
	 * was switched off on the way: nothing is joined any more) */
	if (iptv.state == 'playing' && (iptv.held || iptv.pend) && !iptv.unw &&
	    !(igmp.seen && length(igmp.groups ?? [ 1 ]) == 0) && zap_seen(iptv.low_w)) {
		iptv.zap = true;
		iptv.held = iptv.pend = false;
		iptv.lv = null;
	}
	let was_zap = !!iptv.zap;

	/* something flows again, but the helper does not show it yet, or only a
	 * guide: a guide that began in the freeze ended it, and a second freeze
	 * followed. The next second's read tells (two at most) */
	let back = (active && was_low && tsq.proc && tsm_stream() && iptv_fast() && C.cfg.iptv.sample_interval <= 2 && !iptv.unw &&
		iptv.watch != null && !is_data(iptv.watch)) ? chn_playing() : false;
	if ((back == null || is_data(back)) && (iptv.unseen ?? 0) < 2) {
		iptv.unseen = (iptv.unseen ?? 0) + 1;
		tsq.peek_until = mono() + PEEK_S;
		iptv.missing += def;
		if (iptv.held || iptv.pend || iptv.zap) iptv.hold_def += def;
		else if (iptv.acc) iptv.acc.stall_s += def;
		return;
	}
	iptv.unseen = 0;

	/* a stop with nobody subscribed was not reported yet (see below): decide */
	if (iptv.state == 'playing' && iptv.held) {
		/* the decoder left the channel with the stop and did not ask for it again */
		let lv_off = iptv.lv != null && !lv_rejoined();
		/* what flows again is not the channel that stopped (the guide the
		 * decoder keeps joined in standby): the decoder went off, nothing
		 * came back. Known from a fresh read of the helper only */
		let other = lv_off && active && chn_playing() != null && chn_playing() != iptv.watch;
		if (other) {
			iptv_mark_off(w);
			off = true;
		}
		else if (!active && (iptv.unw || lv_off || nobody_subscribed())) {
			/* still no channel after the grace time: the decoder was switched
			 * off (a start lost on the way is no reason to wait for ever).
			 * Unwatched: nothing to wait for, nobody had the stream */
			if (iptv.unw || iptv.low_m == null || !(m - iptv.low_m < C.cfg.iptv.off_after)) {
				iptv_mark_off(w);
				off = true;
			}
		}
		else if (active && iptv.unw) {
			/* the unwatched stream paused and goes on: still nobody's freeze */
			/* (and no data fetch for good: a channel whose first seconds looked
			 * like one was logged as a fetch when it was switched off, hours later) */
			iptv.held = iptv.unw = iptv.svc = false;
			iptv.low_m = iptv.low_w = null;
			iptv.hold_def = 0;
		}
		else {
			/* data is back or the decoder subscribed again: it was a freeze */
			iptv_flag_stall(kbps);
		}
	}
	/* waiting for the bridge to drop a channel just left (leave_wait), and the
	 * data is back: a freeze after all - a short one, logged as it lasted */
	else if (iptv.state == 'playing' && iptv.pend && active)
		iptv_flag_stall(kbps);

	switch (iptv.state) {
	case 'idle':
		if (active) {
			/* the next piece of a data fetch just ended: not logged */
			let lim = C.cfg.iptv.svc_kbps;
			/* with the helper read lately: only what flows is the channel (the
			 * newest joined group may be the guide of a decoder in standby) */
			let fl = chn_flowing();
			iptv.watch = chn_playing() ?? ((fl === false) ? chn_current() : fl);
			iptv.sess_named = iptv.watch != null && chn_name(iptv.watch) != null;
			iptv.sess_av = is_av(iptv.watch);
			iptv.tv = (iptv.sess_named || iptv.sess_av) ? iptv.watch : null;
			/* the next piece of a fetch (low, unnamed, soon after it), or a
			 * group known to carry data: not logged as a channel */
			/* no channel to name yet: logged once one shows (svc_q_end) */
			iptv.unid = no_channel();
			iptv.svc_q = iptv.unid || (!iptv.sess_av && (is_data(iptv.watch) ||
				(lim > 0 && now() < iptv.svc_until && kbps < lim && !iptv.sess_named && grp_kind(iptv.watch) == null)));
			/* the first piece of a new fetch starts here (svc_t0 was the
			 * start of the last channel, hours ago) */
			if (iptv.svc_q && iptv.svc_end == null) iptv.svc_t0 = w;
			if (!iptv.svc_q) {
				svc_flush(true);
				let f = ch_fields(iptv.watch);
				C.emit('info', 'iptv', 'stream', 'stream_start', { kbps, ch: f.ch, grp: f.grp });
				iptv.svc_t0 = w;
				/* (marked by svc_late when the group turns out to carry data) */
				let evs = C.events ? C.events() : null;
				iptv.start_ev = evs?.[length(evs) - 1];
			}
			iptv.sess_avg = kbps;
			iptv.state = 'playing';
			iptv.since = w;
			iptv.avg = kbps;
			iptv.dip = false;
			iptv.zap = false;
			tsq.peek_until = mono() + PEEK_S;
			iptv.fw_up = iptv.fw_dn = iptv.fw_n = 0;
			iptv.fw_seen = false;
		}
		break;

	case 'playing':
		if (active) {
			/* the data is back: a channel change is over (not counted as a
			 * stall, nor its seconds in the minimum), a short drop is kept */
			if (iptv.zap) {
				iptv.zap = false;
				iptv.hold_def = 0;
				iptv.tmin = null;
			}
			else tmin_keep();
			iptv.low_m = iptv.low_w = null;
			/* the channel being watched, for telling "switched off" from a
			 * freeze: the group the data flows on when the helper was just
			 * read (a joined group may already be the next channel) */
			let fresh = tsq.flow && now() - tsq.flow.ts <= 3;
			let cur = chn_playing() ?? (fresh ? null : chn_current()), was_data = is_data(iptv.watch);
			if (cur != null) iptv.watch = cur;
			/* a bridge that lists no groups (no snooping, the second router):
			 * the channel is the one the helper saw at its last read - it was
			 * forgotten 3 s after each read, a freeze then had no channel (nor
			 * is a guide that flows alone: a TV switched on after it was dated to
			 * when the guide had begun) */
			else if (!length(igmp.groups ?? []))
				iptv.watch = igmp.seen ? null : (chn_flowing() || (was_data ? iptv.watch : null));
			/* a group just joined turns out to be a guide (known 1-3 s after it
			 * began to flow, the first time after a boot): the channel before it
			 * stopped, it did not become the guide - neither a switch-off nor a
			 * freeze was logged, the guide "played" on */
			if (iptv.tv != null && is_data(iptv.watch)) iptv.watch = iptv.tv;
			else if (iptv.watch != null && (is_av(iptv.watch) || chn_name(iptv.watch) != null)) iptv.tv = iptv.watch;
			if (iptv.watch != null && chn_name(iptv.watch) != null) iptv.sess_named = true;
			if (is_av(iptv.watch)) iptv.sess_av = true;
			start_channel();
			if (iptv.unid && is_data(iptv.watch)) iptv.unid = false;
			if (iptv.svc_q && (iptv.sess_named || iptv.sess_av || (iptv.unid && iptv.watch != null))) svc_q_end(kbps, was_data ? w : null);
			else svc_late();
			break;
		}
		if (iptv.low_m == null) {
			iptv.low_m = from_m;
			iptv.low_w = from_w;
			/* the freeze probably began inside the previous interval */
			iptv.missing = prev_def;
			tsq.peek_until = mono() + PEEK_S;
		}
		iptv.low_f = tsq.flow;
		iptv.missing += def;
		/* a channel change: wait for the new channel (ZAP_MAX s), no freeze;
		 * switched off on the way (nothing joined any more): as below */
		if (iptv.zap) {
			/* (a bridge that does not snoop never lists a group: the change was
			 * seen on the wire, an empty list says nothing) */
			if (igmp.seen && length(igmp.groups ?? [ 1 ]) == 0) { iptv.zap = false; iptv.held = true; }
			else {
				if (m - iptv.low_m >= ZAP_MAX - 0.05) iptv_flag_stall(kbps, true);
				break;
			}
		}
		if (m - iptv.low_m >= C.cfg.iptv.stall_after - 0.05) {
			/* it never was a channel: over, with nothing to report */
			if (iptv.unid && !iptv.held) {
				iptv.state = 'idle';
				iptv.since = w;
				iptv.unid = iptv.svc_q = iptv.zap = iptv.pend = iptv.dip = false;
				iptv.low_m = iptv.low_w = null;
				iptv.hold_def = 0;
				iptv.tmin = null;
				off = true;
				break;
			}
			if (!iptv.held && !iptv.pend) last_stopped(iptv.low_w);
			if (!iptv.held && !iptv.unw && zap_seen(iptv.low_w)) {
				iptv.zap = true;
				iptv.pend = false;
				break;
			}
			/* nobody subscribed: wait before calling it a fault, it may be
			 * the decoder being switched off */
			if (!iptv.held && svc_stream()) { iptv.held = iptv.unw = iptv.svc = true; iptv.pend = false; }
			else if (!iptv.held && unwatched()) { iptv.held = iptv.unw = true; iptv.pend = false; }
			else if (!iptv.held && nobody_subscribed()) {
				iptv.held = true;
				iptv.pend = false;
				/* (its own leave too: another channel joined later, or a guide
				 * not known as one yet, is not this one coming back) */
				iptv.lv = leave_with_stop(iptv.low_w);
			}
			/* the decoder's own leave came with the stop, the bridge still
			 * lists the channel (see leave_with_stop) */
			else if (!iptv.held && (iptv.lv = leave_with_stop(iptv.low_w)) != null) { iptv.held = true; iptv.pend = false; }
			/* still subscribed: a freeze - once a leave that came with the
			 * stop would have emptied the bridge's table (asked again on
			 * every sample until then) */
			if (!iptv.held) {
				if (m - iptv.low_m >= max(C.cfg.iptv.stall_after, leave_wait()) - 0.05) iptv_flag_stall(kbps);
				else iptv.pend = true;
			}
		}
		break;

	case 'stalled':
		if (active) {
			/* data came back somewhere inside the last interval */
			let dur = round(iptv.missing + def, 0);
			/* the channel that stopped (iptv.watch is kept through the stall)
			 * and the one the data came back on: a viewer who switches away
			 * from a frozen channel made the resume read "the operator stopped
			 * sending · channel Polsat HD" - the operator stopped TVN HD */
			let stopped = iptv.watch;
			let f = ch_fields(chn_playing());
			/* (no group listed and the first second of it too thin to tell) */
			if ((f.grp == null || is_data(f.grp)) && stopped != null) f = ch_fields(stopped);
			let other = stopped != null && f.grp != null && f.grp != stopped;
			let ig = igmp_classify(iptv.stall_since);
			/* (a second decoder's channel change, see watch_stayed) */
			if (ig == 'zap' && !iptv.stall_zap && watch_stayed(iptv.stall_since)) ig = 'joined';
			let ln = iptv.stall_zap ? null : uplink_fields(iptv.stall_since);
			let wh = iptv.stall_zap ? null : resume_by(stopped, other ? f.grp : null, iptv.stall_since, from_w);
			let ats = now(), st0 = iptv.stall_since;
			C.emit('warn', 'iptv', 'stream', 'stream_resume', { dur: dur < 1 ? 1 : dur, kbps, ...(ln ?? {}),
				igmp: ig, ch: other ? chn_label(stopped) : f.ch, grp: other ? stopped : f.grp,
				...(other ? { to_ch: f.ch, to_grp: f.grp } : {}), ...(wh ?? {}) }, ats);
			if (wh?.by == 'unk') late_add('stream_resume', ats, 3, (e) => {
				let x = resume_by(stopped, other ? f.grp : null, st0 + (e.ts - ats), from_w + (e.ts - ats));
				if (x) e.d = { ...e.d, ...x };
			});
			iptv.state = 'playing';
			iptv.stall_zap = false;
			iptv.dip = false;
			tsq.peek_until = mono() + PEEK_S;
		}
		else {
			iptv.missing += def;
		}
		if (iptv.state == 'stalled' && m - iptv.stall_m >= C.cfg.iptv.idle_after) {
			/* the channel that stopped (or did not start): asked for "what is
			 * watched now" it was the guide a decoder keeps joined, the only
			 * group still flowing */
			let f = ch_fields(iptv.stall_zap ? iptv.stall_to : iptv.watch);
			/* zap: the channel switched to never came - outside the
			 * subscription, or the ISP does not send it; not a stream that
			 * stopped while watched */
			C.emit('warn', 'iptv', 'stream', 'stream_lost', { dur: round(m - iptv.stall_m, 0),
				groups: igmp.groups != null ? length(igmp.groups) : null, left: watch_left() || null, ch: f.ch, grp: f.grp,
				zap: iptv.stall_zap ? 1 : null });
			iptv.state = 'idle';
			iptv.stall_zap = false;
			iptv.since = w;
			iptv.dip = false;
		}
		break;
	}

	/* (the second a channel change ended in is not a stall's either) */
	let zap_over = was_zap && !iptv.zap && iptv.state == 'playing';
	if (iptv.acc && !off && !zap_over && (was_low || iptv.state == 'stalled' || iptv.low_m != null)) {
		/* (the seconds of a stop still undecided go to the stall only when it is one) */
		if (iptv.held || iptv.pend || iptv.zap) iptv.hold_def += def;
		else iptv.acc.stall_s += def;
	}
}

function iptv_counters() {
	if (C.cfg.iptv.vlan) return vl.cnt;
	let dev = C.cfg.iptv.device, tx = C.cfg.iptv.direction == 'tx';
	if (!fs.stat(`${SYSNET}/${dev}`)) return null;
	let b = num(rd(dev, `statistics/${tx ? 'tx' : 'rx'}_bytes`), null);
	let p = num(rd(dev, `statistics/${tx ? 'tx' : 'rx'}_packets`), null);
	return (b == null || p == null) ? null : { b, p };
}

/* the lowest bitrate of the stream in this tick (a = iptv.acc), after
 * iptv_update: only seconds it played (the idle seconds before a start gave
 * "min 14 kbit/s" next to 3 Mbit/s); those of a stop not decided yet only
 * once it is a freeze or a short drop (tmin_keep), not a switch-off or a
 * channel change */
function min_note(a, kbps) {
	if (iptv.state == 'stalled' || (iptv.state == 'playing' && iptv.low_m == null)) {
		if (a.min == null || kbps < a.min) a.min = kbps;
	}
	else if (iptv.state == 'playing' && (iptv.tmin == null || kbps < iptv.tmin)) iptv.tmin = kbps;
}

/*
 * One port losing a channel the others keep. The stream state machine above
 * works on the whole VLAN's bitrate: while one decoder keeps a channel, a
 * second one whose membership the bridge dropped froze without a trace here
 * (report suppression: it heard the first one's IGMPv2 report, kept quiet, and
 * its port's entry expired). Judged per port, from the bridge's table: a
 * channel that
 *   - leaves one port's entries while another home port keeps it,
 *   - with the port's link up, no decoder on it gone (switched off without a
 *     leave) and no other channel joined on the port around then (a zap),
 *   - not left by a decoder there,
 *   - and still arrives on the port towards the ISP (helper),
 * was stopped by this router on that port: port_stall.
 * "Not left" is known two ways. The bridge's own timer of the entry (bridge
 * -s mdb): an entry that ran out - counted down to 0 with no report
 * refreshing it - had no leave; a leave makes the bridge cut the timer to its
 * last-member time at once (a jump down) and drop the entry seconds later.
 * Else the decoders' own leaves (tsmon -M). With neither nothing is said: a
 * switch-off would look the same. Before, only the leaves were used: without
 * tsmon -M (an older helper, decoders not followed) or with the leaves read
 * late, the port's loss was never reported.
 * Not when the channel still reaches the port: a permanent multicast router
 * port of the VLAN (mcast_router 2, "always feed TV to these ports") gets
 * every channel whatever its entries say, and a port whose own transmit
 * counter (the switch chip's, or sysfs where that sees the traffic) carried
 * the channel's bitrate over the time it was missing from the table got it
 * all the same - "the router stopped passing the channel to lan2" while the
 * port sent 11 Mbit/s throughout.
 */
const PORT_CONFIRM = 10;    /* s the channel must be gone; the leaves are read once a tick */
const PORT_GIVEUP = 60;     /* s to find the evidence in */
const PORT_MAX = 900;       /* s a port is watched for the channel's return */
/* tm = per port|group: the entry's last timer (s), when it was read
 * (monotonic) and when it jumped down (a leave); router: is the port a
 * permanent multicast router port of the VLAN (without per-VLAN snooping that
 * value does nothing); tx: its transmit counter */
let pw = { prev: null, first: {}, cand: {}, tm: {},
	router: (port) => !tv.whole && have_of(port, C.cfg.iptv.vlan) == 2, tx: null };

/* a port's transmitted bytes as seen by a counter that sees the TV traffic:
 * { b, m }, null = none. A switch port's sysfs counters miss what the chip
 * forwards by itself: only its own counters (ethtool -S) then */
function port_tx(dev) {
	if (hwp.sw(dev)) {
		/* the evidence needs readings a few seconds apart: one at most 2 s old */
		let c = hwp.read(dev, 2);
		if (c) return { b: c.tx, m: c.m ?? mono() };
	}
	let b = num(rd(dev, 'statistics/tx_bytes'), null);
	return (b == null) ? null : { b, m: mono() };
}

pw.tx = port_tx;

/* the port sent at least the channel's bitrate since the reading x0 */
function port_sent(dev, x0, kbps) {
	if (x0 == null || !(kbps > 0)) return false;
	let x = pw.tx(dev);
	if (x == null || x.b < x0.b || !(x.m - x0.m >= 3)) return false;
	return (x.b - x0.b) * 8 / (x.m - x0.m) / 1000 >= kbps * 0.8;
}

function port_entries() {
	let out = {};
	for (let e in (vl.mdb ?? []))
		if (mdb_downstream(e)) (out[e.port] ??= {})[e.grp] = true;
	return out;
}

function port_left_it(c) {
	for (let mac, h in (mem.hosts ?? {})) {
		if (h?.leave == null || h.leave < c.t0 - 15) continue;
		let p = dec.list[mac]?.port;
		if (p != null && p != c.port) continue;
		if (h.leave_grp == c.grp || (p == c.port && mem_left(mac, h))) return true;
	}
	return false;
}

/* the entries' timers: refreshed by a report, counted down without one, cut
 * at once by a leave */
function port_timers(now_m) {
	/* when the table was read, not when it is looked at: it is read every
	 * MDB_TIMERS s, and a timer of 5 s noted anew each second still said 5 s
	 * when the entry ran out - "left", so the lost channel was not reported */
	let m = min(vl.mdb_m ?? now_m, now_m);
	for (let e in (vl.mdb ?? [])) {
		if (!mdb_downstream(e) || e.timer == null) continue;
		let k = `${e.port}|${e.grp}`, o = pw.tm[k];
		let drop = o?.drop;
		/* fell by far more than the time that passed: the bridge cut it (leave) */
		if (o && e.timer < o.timer - (m - o.m) - 5 && e.timer <= 10) drop = m;
		pw.tm[k] = { timer: e.timer, m, drop };
	}
	for (let k, x in pw.tm)
		if (now_m - x.m > PORT_GIVEUP + 10) delete pw.tm[k];
}

/* how an entry that is gone went: 'expired' (ran out, no report and no
 * leave), 'left' (a leave), null (not known: no timers) */
function port_how(port, grp, m) {
	let x = pw.tm[`${port}|${grp}`];
	if (x == null) return null;
	if (x.drop != null && m - x.drop < 30) return 'left';
	/* the last reading was close to 0: it ran out */
	return (x.timer <= (m - x.m) + 3 || x.timer <= 3) ? 'expired' : 'left';
}

/* a decoder on the port went away around then (switched off, unplugged): no
 * leave needed. Its last frame may be a membership time and an ageing time
 * before the entry ran out. One gone for longer says nothing: it is listed for
 * a day, and the port's other decoder losing its channel was never reported */
const PORT_DEC_GONE = 600;
function port_dec_gone(port, t0) {
	for (let mac, d in dec.list)
		if (d?.port == port && d.present === false && (d.gone_at == null || d.gone_at >= t0 - PORT_DEC_GONE)) return true;
	return false;
}

function port_watch(t) {
	/* one reading of the bridge that failed: nothing is known about this
	 * second, what was seen before still holds (a stopped port never got its
	 * "TV works again"). Longer: started over */
	if (C.cfg.iptv.vlan && pw.prev != null && (vl.mdb == null || vl.error)) {
		pw.err_m ??= mono();
		if (mono() - pw.err_m < 30) return;
	}
	if (C.cfg.iptv.vlan && vl.mdb != null && !vl.error) pw.err_m = null;
	if (!C.cfg.iptv.vlan || vl.mdb == null || vl.error) {
		pw.prev = null; pw.first = {}; pw.cand = {}; pw.tm = {}; vl.held = {}; vl.held_since = null;
		return;
	}
	let m = mono();
	let cur = port_entries(), holders = {}, first = {};
	vl.held_since ??= t;
	for (let p, gs in cur)
		for (let g in keys(gs)) {
			push(holders[g] ??= [], p);
			first[`${p}|${g}`] = pw.first[`${p}|${g}`] ?? (pw.prev == null ? 0 : t);
			vl.held[g] = t;
		}
	for (let g, x in vl.held) if (t - x > 3600) delete vl.held[g];
	/* the rest needs the helper's IGMP data */
	if (!C.cfg.iptv.igmp) { pw.prev = cur; pw.first = first; pw.cand = {}; return; }
	for (let p, gs in (pw.prev ?? {}))
		for (let g in keys(gs))
			if (!cur[p]?.[g] && length(holders[g] ?? []) && !is_data(g) && pw.cand[`${p}|${g}`] == null)
				pw.cand[`${p}|${g}`] = { port: p, grp: g, t0: t, flagged: false, how: port_how(p, g, m), tx0: pw.tx(p) };
	pw.prev = cur;
	pw.first = first;
	port_timers(m);

	for (let k in keys(pw.cand)) {
		let c = pw.cand[k], others = sort(filter(holders[c.grp] ?? [], (p) => p != c.port));
		if (cur[c.port]?.[c.grp]) {
			if (c.flagged)
				C.emit('info', 'iptv', c.port, 'port_resume', { port: c.port, ch: chn_label(c.grp), grp: c.grp, dur: max(1, t - c.t0) });
			delete pw.cand[k];
			continue;
		}
		if (!length(others) || rd(c.port, 'carrier') == '0' || t - c.t0 > PORT_MAX) { delete pw.cand[k]; continue; }
		if (c.flagged) continue;

		/* another channel joined on the port around then: a zap. Only a
		 * channel: the guide and other service groups a decoder joins and
		 * reports on its own say nothing */
		let zapped = false;
		for (let g in keys(cur[c.port] ?? {}))
			if (!is_data(g) && (is_av(g) || chn_name(g) != null) && (first[`${c.port}|${g}`] ?? 0) >= c.t0 - 10) zapped = true;
		if (zapped || c.how == 'left' || port_left_it(c) || port_dec_gone(c.port, c.t0) || t - c.t0 > PORT_GIVEUP) { delete pw.cand[k]; continue; }

		let f = tsq.flow;
		if (!f || t - f.ts > 3) { tsq.peek_until = mono() + PEEK_S; continue; }
		let up = filter(f.groups, (x) => x.grp == c.grp && (x.idle ?? 0) <= 2)[0];
		if (!up || !((up.kbps ?? 0) >= C.cfg.iptv.min_kbps)) { delete pw.cand[k]; continue; }
		/* a service group trickling along is no channel */
		if (!is_av(c.grp) && chn_name(c.grp) == null && up.kbps < C.cfg.iptv.svc_kbps) { delete pw.cand[k]; continue; }
		if (t - c.t0 < PORT_CONFIRM) continue;
		/* no leave: the entry ran out, or the decoders' leaves read after the channel went */
		if (c.how != 'expired' && (mem.hosts == null || mem.ts == null || mem.ts < c.t0 + 3)) continue;
		/* the channel still reaches the port: a permanent router port, or its
		 * own counter carried the channel all along */
		if (pw.router(c.port) || port_sent(c.port, c.tx0, up.kbps)) { delete pw.cand[k]; continue; }
		c.flagged = true;
		C.emit('warn', 'iptv', c.port, 'port_stall', { port: c.port, ch: chn_label(c.grp), grp: c.grp, others,
			...(c.how == 'expired' ? { expired: 1 } : {}) }, c.t0);
	}
}

/*
 * How much of what entered the IPTV VLAN (db bytes) can have come from the
 * ISP. The VLAN's counter holds every port's traffic, also what the home
 * sends: a device behind a home port uploading 1 Mbit/s for a second every
 * 20 s was a stream that starts and ends ("playing" / "idle" by turns with
 * the TV off), and one such second after a decoder was switched off made the
 * stop begin anew - logged 13 s late, so the second router's stop at the true
 * time was explained by nothing and stayed a fault. No more can have come in
 * than the ISP's port received (du). Summed over 3 s: some drivers update
 * their counters only every second or two. null = not known: as counted.
 */
const UP_RX_N = 3;
function from_isp(db, du) {
	if (du == null || du < 0) { vl.up_rx = []; return db; }
	push(vl.up_rx, du);
	if (length(vl.up_rx) > UP_RX_N) shift(vl.up_rx);
	if (length(vl.up_rx) < UP_RX_N) return db;
	let sum = 0;
	for (let x in vl.up_rx) sum += x;
	return min(db, sum);
}

/* (tsm_read, declared further down: ucode does not hoist it) */
let tsm_read_fn = null;

/* fast sampler: one counter reading per sample_interval */
function iptv_fast_sample() {
	late_run();
	if (C.cfg.iptv.vlan) vlan_sample();
	igmp_poll();
	/* with a long sampling interval (up to 300 s) the helper was read that
	 * seldom, and everything it says counts for 30 s only: whether a decoder
	 * left, whose freeze it was and which channel plays were "not known" most
	 * of the time */
	if (tsq.proc && C.cfg.interval > 15 && mono() - (tsq.read_m ?? 0) >= 10) tsm_read_fn?.();
	tsm_peek();
	port_watch(now());
	/* The helper writes the counters once a second, on its own timer: when the
	 * two timers meet, this one may read the same writing twice. That is no
	 * second without data (0 kbit/s, a second of stall in the CSV and on the
	 * chart while the channel played) - the next reading covers both */
	if (C.cfg.iptv.vlan && vl.same && iptv.prev && vl.cnt) return;
	let c = iptv_counters(), m = mono(), w = now();
	if (!c) {
		iptv.prev = null;
		return;
	}

	let p = iptv.prev, dt = p ? m - iptv.prev_m : 0;
	if (p && dt > 0.2 && c.b >= p.b && c.p >= p.p) {
		let all = c.b - p.b, db = from_isp(all, (c.u != null && p.u != null) ? c.u - p.u : null);
		let kbps = db * 8 / dt / 1000;
		let a = iptv.acc ??= { bytes: 0, pkts: 0, dt: 0, min: null, stall_s: 0, stalls: 0, n: 0 };
		a.bytes += db;
		a.pkts += (db < all) ? (c.p - p.p) * db / all : c.p - p.p;
		a.dt += dt;
		a.n++;
		iptv_update(kbps, m, w, iptv.prev_m, iptv.prev_w);
		min_note(a, kbps);
		/* in from the ISP / out to the home, while the data flows (unwatched);
		 * a port added to the VLAN makes the sum jump: not counted */
		if (c.d == null || p.d == null || c.d < p.d) iptv.fw_n = 0;
		else if (iptv.state == 'playing' && kbps >= C.cfg.iptv.min_kbps) {
			iptv.fw_up = iptv.fw_up * 0.7 + db;
			iptv.fw_dn = iptv.fw_dn * 0.7 + (c.d - p.d);
			iptv.fw_n++;
			if (iptv.fw_n >= 3 && iptv.fw_dn >= iptv.fw_up * 0.25) iptv.fw_seen = true;
		}
	}
	iptv.prev = c;
	iptv.prev_m = m;
	iptv.prev_w = w;
}

/* s after a channel change in which its usual bitrate is not known yet */
const CH_SETTLE = 30;

/* called once per main tick: summary of the fast samples, dip detection */
function sample_iptv(devres) {
	late_run();
	if (!iptv_on()) return null;

	let kbps = 0, pps = 0, ok = false;
	let fast = iptv_fast();

	if (fast) {
		let a = iptv.acc;
		iptv.acc = null;
		if (a && a.dt > 0) {
			kbps = a.bytes * 8 / a.dt / 1000;
			pps = a.pkts / a.dt;
			ok = true;
		}
		iptv.tick = a ? { min: round(a.min, 0), stall_s: round(a.stall_s, 0), stalls: a.stalls } : null;
	}
	else {
		let d = devres?.delta;
		if (d) {
			kbps = ((C.cfg.iptv.direction == 'tx') ? d.tx_bps : d.rx_bps) / 1000;
			pps = (C.cfg.iptv.direction == 'tx') ? d.tx_pps : d.rx_pps;
			ok = devres.present;
		}
		iptv.tick = null;
		if (ok) {
			let m = mono(), w = now();
			iptv.acc = { stall_s: 0, stalls: 0 };
			iptv_update(kbps, m, w, iptv.prev_m ?? m - C.cfg.interval, iptv.prev_w ?? w - C.cfg.interval);
			iptv.tick = { min: round(kbps, 0), stall_s: round(iptv.acc.stall_s, 0), stalls: iptv.acc.stalls };
			iptv.acc = null;
			iptv.prev_m = m;
			iptv.prev_w = w;
		}
		/* no reading this time (the device is away): the next one is not
		 * "nothing came since the last one", a freeze as long as the gap */
		else iptv.prev_m = iptv.prev_w = null;
	}

	/*
	 * A stop that was never decided: on one router the stream fell to
	 * 50 kbit/s when the decoder was switched off and the state stayed
	 * "playing" for an hour - no freeze, no switch-off logged, and the other
	 * router's freeze at that moment was put down to the cable between them.
	 * Every stop ends in a freeze or a switch-off within off_after + a tick;
	 * past that it is decided here, and the system log says it happened.
	 */
	/* judged on whole ticks below the threshold, not on low_m: a lost
	 * start of the stop is exactly what would leave it undecided */
	if (ok && iptv.state == 'playing' && kbps < C.cfg.iptv.min_kbps) {
		/* (nor before a channel change had its ZAP_MAX) */
		let m = mono(), lim = max(C.cfg.iptv.off_after, C.cfg.iptv.stall_after, ZAP_MAX) + C.cfg.interval * 2 + 5;
		iptv.wd_m ??= m - (iptv.tick ? C.cfg.interval : 0);
		iptv.wd_w ??= now() - (iptv.tick ? C.cfg.interval : 0);
		if (m - iptv.wd_m > lim) {
			warn(`isp-tester: iptv: a stop was not decided after ${round(m - iptv.wd_m, 0)} s (held: ${iptv.held}, pending: ${iptv.pend}, start known: ${iptv.low_m != null}), deciding now\n`);
			iptv.low_w ??= iptv.wd_w;
			iptv.low_m ??= iptv.wd_m;
			if (iptv.held) iptv_mark_off(now());
			else iptv_flag_stall(round(kbps, 0));
			iptv.wd_m = iptv.wd_w = null;
		}
	}
	else iptv.wd_m = iptv.wd_w = null;

	/* no reading at all (the counters vanished: VLAN gone, bridge tool
	 * failing): the watchdog above never ran and the card stayed "playing"
	 * (or red "stalled") with nothing measured. After the same time it is
	 * not known any more - idle, the reason (vlan_*) is shown on the card */
	if (!ok && iptv.state != 'idle') {
		let m = mono(), lim = max(C.cfg.iptv.off_after, C.cfg.iptv.stall_after) + C.cfg.interval * 2 + 5;
		iptv.nr_m ??= m;
		if (m - iptv.nr_m > lim) {
			warn(`isp-tester: iptv: no bitrate reading for ${round(m - iptv.nr_m, 0)} s, stream state ${iptv.state} reset\n`);
			/* a freeze in progress: its entry had no end, and the report counted
			 * it up to the next one, hours later */
			if (iptv.state == 'stalled') {
				let f = ch_fields(iptv.stall_zap ? iptv.stall_to : iptv.watch);
				C.emit('warn', 'iptv', 'stream', 'stream_lost', { dur: max(0, round(iptv.nr_m - iptv.stall_m, 0)), ch: f.ch, grp: f.grp,
					zap: iptv.stall_zap ? 1 : null, no_data: true });
			}
			iptv.state = 'idle';
			iptv.since = now();
			iptv.dip = iptv.held = iptv.pend = false;
			/* what was being decided about that stop is not the next stream's */
			iptv.unw = iptv.zap = iptv.svc = iptv.svc_q = iptv.unid = iptv.stall_zap = false;
			iptv.start_ev = iptv.tmin = null;
			iptv.lv = null;
			iptv.hold_def = 0;
			iptv.low_m = iptv.low_w = null;
			iptv.prev = null;
			iptv.nr_m = null;
		}
	}
	else iptv.nr_m = null;

	/* no reading (the device or the counters away): no data - it was a 0 kbit/s
	 * on the card, in the chart and the CSV, the same as a stopped stream */
	kbps = round(kbps ?? 0, 0);
	iptv.kbps = ok ? kbps : null;
	iptv.pps = ok ? round(pps ?? 0, 0) : null;

	/* bitrate dip relative to the running average; only on whole ticks
	 * without a stall, so normal VBR jitter and freezes don't count */
	/* not while a stop with nobody subscribed is being decided (held): its
	 * seconds go to hold_def, not stall_s, so the tick in which a decoder was
	 * switched off looked like a whole tick at a third of the usual rate - a
	 * stream_dip at every switch-off, and that tick lowered the average */
	if (ok && iptv.state == 'playing' && !iptv.held && !iptv.pend && !iptv.zap && !(iptv.tick?.stall_s > 0) && kbps >= C.cfg.iptv.min_kbps) {
		/* another channel has its own bitrate: from an HD channel (8 Mbit/s)
		 * to an SD one (3) was a "dip", and as the average is held during a
		 * dip, the card stayed yellow for as long as the SD channel played */
		/* the channel being watched (the group the helper sees the data on),
		 * else the joined groups: on a router whose bridge does not snoop
		 * (the second router, behind the main one) no group is ever listed -
		 * a switch from TVN HD (11 Mbit/s) to Polsat HD (4) was a dip "usual 11.1" */
		let chans = iptv.watch ?? join(',', igmp.groups ?? []);
		if (iptv.avg_ch != null && chans != iptv.avg_ch) {
			iptv.avg = kbps;
			iptv.dip = false;
			iptv.chan_t = now();
			/* the second router's dip of this change may be here already */
			if (C.chan_noted) C.chan_noted(iptv.chan_t);
			iptv.chan_m = mono();
		}
		iptv.avg_ch = chans;
		/* the tick of the change holds both channels, and the new one starts
		 * with a burst: the average is each tick's own rate until it settles
		 * (from TVN HD, 11 Mbit/s, to Polsat HD: a tick of 10.1, then "dropped
		 * to 3.8, usual 10.1") */
		if (iptv.chan_m != null && mono() - iptv.chan_m < CH_SETTLE) iptv.avg = kbps;
		if (C.cfg.iptv.dip_pct > 0 && iptv.avg > 0) {
			let ratio = kbps * 100 / iptv.avg;
			/* (a data fetch of the decoders swings on and off: no dip) */
			/* (nor in the first 30 s: a channel starts with a burst - 3 Mbit/s,
			 * then its 1 Mbit/s two seconds later was a "dip") */
			if (!iptv.dip && ratio < C.cfg.iptv.dip_pct && !iptv.svc_q && !svc_stream() && now() - iptv.since >= 30) {
				iptv.dip = true;
				iptv.dip_m = mono();
				let f = ch_fields(null);
				C.emit('warn', 'iptv', 'stream', 'stream_dip', { kbps, avg: round(iptv.avg, 0), ch: f.ch, grp: f.grp });
			}
			else if (iptv.dip && ratio >= C.cfg.iptv.dip_pct + 10) {
				iptv.dip = false;
			}
			/* a lower rate that lasts (without IGMP, or the same group with a
			 * new bitrate): logged once, then it is the usual one */
			else if (iptv.dip && mono() - iptv.dip_m >= 300) {
				iptv.dip = false;
				iptv.avg = kbps;
			}
		}
		if (!iptv.dip)
			iptv.avg = (iptv.avg ?? kbps) * 0.9 + kbps * 0.1;
	}
	/* the highest average of this stream, and the usual TV bitrate: from
	 * streams that played 2 min and more, slowly forgotten (halved in ~4 h) */
	if (ok && iptv.state == 'playing' && iptv.avg != null) {
		/* also the tick's own average when the whole tick played: the
		 * running average starts at the first second (a channel ramping up,
		 * 2 Mbit/s) and takes minutes to reach 10 Mbit/s - TVN HD watched
		 * for 15 s while zapping stayed "below 3 Mbit/s", a data fetch */
		if (kbps >= C.cfg.iptv.min_kbps)
			iptv.sess_avg = max(iptv.sess_avg ?? kbps, iptv.avg, (iptv.tick && !(iptv.tick.stall_s > 0) && !iptv.low_m) ? kbps : 0);
		/* a quiet piece that turned out to be a channel after all: now logged */
		/* (not one known to carry data: a nightly update runs at TV bitrates) */
		if (iptv.svc_q && !iptv.unid && !(iptv.sess_avg < C.cfg.iptv.svc_kbps) && !is_data(iptv.watch)) svc_q_end(kbps);
		if (!iptv.svc && !iptv.svc_q && now() - iptv.since >= 120 && !iptv.dip && iptv.avg >= C.cfg.iptv.svc_kbps && !is_data(iptv.watch))
			iptv.typ = (iptv.typ == null) ? iptv.avg : max(iptv.typ * 0.9995, iptv.avg);
	}
	else if (iptv.typ != null && ok) iptv.typ *= 0.9995;

	return iptv_out(devres);
}

/* ----------------------------------------------- IPTV picture quality */

/*
 * MPEG-TS continuity errors: what a viewer sees as pixelation. Nothing in
 * OpenWrt counts them, so this is the second own measurement. The helper
 * isp-tester-tsmon (C) listens on the IPTV port all the time, with a kernel
 * filter that passes only the IPTV multicast, counts every packet as it
 * arrives and writes cumulative counters per group to TSQ_STATE once a
 * second. Here the counters are read every tick: what changed since the last
 * read are the new errors, the thresholds count those of the last minute.
 * The measured channel is whichever group carries TS, i.e. the one being
 * watched; no group is picked from IGMP. The same helper reads the channel
 * names (DVB SDT) of every group that flows.
 * Packets the router itself dropped before the helper saw them (busy CPU) are
 * reported separately and never counted as errors of the ISP.
 */

/* the operator's queries come in on the port towards the ISP, not on a decoder's port */
function igq_want() {
	return C.cfg.iptv.igmp_query && C.cfg.iptv.igmp && tsq_target()?.dir == 'in';
}

/* the decoders' own IGMP, towards the ISP: on the ISP-side port of the VLAN */
function mem_want() {
	return C.cfg.iptv.decoders && C.cfg.iptv.vlan && !mem.off && tsq_target()?.dir == 'in';
}

/* the bridge's per-VLAN counters through the helper (-B): no bridge
 * process a second for the bitrate (vlan_sample) */
function vs_want() {
	return !!C.cfg.iptv.vlan && !tsq.no_b && tsq_target() != null;
}

function tsm_want() {
	return iptv_on() && (tsm_stream() || igq_want() || mem_want() || (vs_want() && !!TSMON));
}

function tsm_args(tg) {
	let a = [ '-i', tg.dev, '-d', tg.dir, '-g', `${max(0, C.cfg.iptv.q_gap)}`, '-o', TSQ_STATE ];
	if (tg.vid) push(a, '-v', `${int(tg.vid)}`);
	/* without it a port with the IPTV VLAN untagged gave the helper nothing */
	if (tg.vid && tg.untagged && !tsq.no_u) push(a, '-u');
	if (C.cfg.iptv.dhcp && tsm_stream()) push(a, '-D');
	if (igq_want()) push(a, '-Q');
	if (mem_want()) push(a, '-M');
	if (vs_want()) push(a, '-B', TSQ_VLAN);
	/* the headers around a freeze (proof.uc); a helper from before has no -P */
	let cap = tsm_stream() && !tsq.no_p ? C.cap_arg?.() : null;
	if (cap) push(a, '-P', cap);
	if (!tsm_stream()) push(a, '-I');
	return join(' ', a);
}

/* the helper is not running (stopped here, or it ended by itself): nothing it
 * reported goes on. igq.on stayed set when it ended by itself: after 4 min of
 * failed restarts "no query for longer than the memberships last" was taken for
 * the operator's silence, and a decoder switched off then was a freeze */
function tsm_gone() {
	tsq.proc = null;
	tsq.args = null;
	tsq.seen = {};
	tsq.drops = null;
	tsq.flow = null;
	igq.on = false;
	igq.pid = null;
	mem.hosts = null;
}

function tsm_stop() {
	let p = tsq.proc;
	tsm_gone();
	if (p) kill_pids('TERM', [ p.pid() ]);
	fs.unlink(TSQ_STATE);
}

function tsm_start(tg) {
	let args = tsm_args(tg);
	fs.unlink(TSQ_STATE);
	/* valid_dev() keeps the arguments free of shell characters; the helper
	 * ends by itself when the collector ends */
	let cmd = `N=; command -v nice >/dev/null 2>&1 && N='nice -n 5'; exec $N ${TSMON} ${args}`;
	let p;
	p = uloop.process('/bin/sh', [ '-c', cmd ], getenv(), (code) => {
		if (tsq.proc != p) return;
		tsm_gone();
		/* an older helper without -u / -M ends at once with its usage text
		 * (exit 2): started again without the newest of them, the rest keeps
		 * working */
		let al = split(args, ' ');
		if (code == 2 && now() - tsq.started < 10 && (index(al, '-u') >= 0 || index(al, '-M') >= 0 || index(al, '-B') >= 0 || index(al, '-P') >= 0)) {
			if (index(al, '-P') >= 0) {
				tsq.no_p = true;
				warn(`isp-tester: ${TSMON} has no -P (capture around a freeze): update isp-tester-tsmon\n`);
			}
			else if (index(al, '-B') >= 0) {
				tsq.no_b = true;
				warn(`isp-tester: ${TSMON} has no -B (bridge VLAN counters): update isp-tester-tsmon\n`);
			}
			else if (index(al, '-u') >= 0) {
				tsq.no_u = true;
				warn(`isp-tester: ${TSMON} has no -u (untagged IPTV VLAN): update isp-tester-tsmon\n`);
			}
			else {
				mem.off = true;
				warn(`isp-tester: ${TSMON} has no -M (decoders' IGMP): update isp-tester-tsmon\n`);
			}
			tsq.next = 0;
			return;
		}
		tsq.fails++;
		tsq.err = 'helper_failed';
		/* 10 s, 20 s, 40 s ... at most 5 min between restarts */
		let wait = min(300, 10 * (2 ** min(tsq.fails - 1, 5)));
		tsq.next = mono() + wait;
		warn(`isp-tester: ${TSMON} ended (exit ${code}), starting again in ${wait} s\n`);
	});
	if (!p) {
		tsq.err = 'helper_failed';
		tsq.next = mono() + 60;
		return;
	}
	tsq.proc = p;
	tsq.args = args;
	tsq.started = now();
	tsq.drops = 0;
}

/*
 * The helper's own list of losses and pauses, each with its time to the
 * millisecond, its PIDs and the packets that were really missing (tsmon.c,
 * loss_note). The counters say only that something came since the last read, up
 * to an interval ago, and 4 bits of them at that.
 */
const LOSS_KEEP = 300;
function loss_ingest(r, t) {
	let old = {}, l = [];
	for (let x in (tsq.loss ?? [])) if (t - x.w < LOSS_KEEP && x.w <= t + 5) old[x.id] = x;
	for (let e in (type(r.loss) == 'array' ? r.loss : [])) {
		if (!valid_group(e?.grp) || !(+e.w > 0) || test_chan(e.grp, +e.w)) continue;
		let id = `${r.pid}:${e.s}`;
		/* (its time as first told: a step of the clock moves it with the rest) */
		old[id] = { id, told: old[id]?.told, k: e.k, grp: e.grp, w: old[id]?.w ?? +e.w, ms: e.ms, n: e.n, rtp: e.rtp, sn: e.sn ?? -1, lo: e.lo, hi: e.hi, pids: length(e.pids), delay: e.delay };
	}
	for (let id, x in old) push(l, x);
	tsq.loss = sort(l, (a, b) => a.w - b.w);
}
/* of a channel between two times */
function loss_of(grp, a, b) { return filter(tsq.loss ?? [], (x) => x.grp == grp && x.w >= a && x.w <= b); }

/* what an entry says of them: at (when each began, 0.1 s), rtp (datagrams
 * missing by their numbers, exact), sn (the first of them), lo / hi (packets, by
 * the stream's own clock), pids (counters that jumped at once), late (ms the
 * router was behind with reading) */
function loss_fields(l, rtp) {
	let o = {}, L = filter(l, (x) => x.k == 'L'), sum = (k) => { let n = 0; for (let x in L) n += x[k] ?? 0; return n; };
	if (length(l)) o.at = map(slice(filter(l, (x) => x.k != 'S'), 0, 8), (x) => round(x.w, 1));
	if (rtp && length(L)) { o.rtp = sum('rtp'); o.sn = L[0].sn; }
	else if (length(L) && sum('hi') > 0) { o.lo = sum('lo'); o.hi = sum('hi'); }
	let p = max(0, ...map(L, (x) => x.pids ?? 0)), d = max(0, ...map(l, (x) => x.delay ?? 0));
	if (p > 1) o.pids = p;
	if (d >= 50) o.late = d;
	return o;
}

/*
 * A channel joined since `from` (others: such groups): does it explain errors of
 * grp? Only when the decoder that joined it had grp before - its zap stops grp
 * and starts it again. Told by its own IGMP messages; where they are not known,
 * by any zap. Two decoders: one that zapped hid the losses of the other one
 */
function zap_mutes(grp, others, from, t) {
	if (!length(others)) return false;
	if (!jrn_fresh() || !jrn_whole(from, t)) return true;
	let who = {}, mine = false;
	for (let e in tsq.jrn) if (e.k == 'R' && e.ts >= from - 2 && e.ts <= t + 1 && index(others, e.grp) >= 0) {
		if (e.h == null) return true;
		who[e.h] = true;
	}
	if (!length(who)) return true;
	/* (what it watched may be asked for only every two minutes) */
	for (let e in tsq.jrn) if ((e.k == 'L' && e.ts >= from - 2 || e.k == 'R' && e.ts < from) && e.grp == grp && (e.h == null || who[e.h])) mine = true;
	return mine;
}

/* s of watching in which the picture quality was measured, and was not (this
 * tick): the errors of a read whose helper lost packets itself are left out,
 * and that was seen nowhere */
function known_add(secs, known) {
	let a = tsq.known ??= { all: 0, un: 0 };
	a.all += secs;
	if (!known) a.un += secs;
}

/* level of one group from its errors in the last minute */
function tsq_level(s) {
	let bad = s.cc + s.tei;
	if (bad >= C.cfg.iptv.q_fail) return 'err';
	if (bad >= C.cfg.iptv.q_warn || (C.cfg.iptv.q_gap > 0 && s.gaps > 0)) return 'warn';
	return 'ok';
}

/*
 * One packet lost now and then (one gap of one or two packets) is hardly seen
 * and turned the status yellow for 15 min each time: noted (info), but a
 * warning only when it is more, or when it comes again - q_repeat gaps within
 * QREP_WIN s, counted from the entries, so also over a restart of the
 * collector. p: what is about to be logged, or the last minute's sum
 */
const QREP_WIN = 900;
function ts_level(p, t, noted, grp) {
	let lvl = tsq_level(p), n = p.cc + p.tei;
	if (lvl != 'warn' || (C.cfg.iptv.q_gap > 0 && p.gaps > 0) || p.lost + p.tei > 2 * n) return lvl;
	let evs = C.events ? C.events() : [], prev = noted ? 0 : n, at = noted ? null : t, most = prev;
	for (let i = length(evs) - 1; i >= 0; i--) {
		let e = evs[i];
		if (e.ts <= t - QREP_WIN) break;
		if (e.host || e.m || e.type != 'ts_errors' || e.ts > t) continue;
		/* (the same loss on two channels, read together, is one) */
		let c = (e.d.cc ?? 0) + (e.d.tei ?? 0);
		if (e.ts === at && !(e.ts == t && e.d.grp == grp)) { if (c > most) { prev += c - most; most = c; } }
		else { prev += c; at = e.ts; most = c; }
	}
	/* (noted: what p counts is in the entries already) */
	return (max(prev, n) >= (C.cfg.iptv.q_repeat ?? 3)) ? 'warn' : 'info';
}

/*
 * The delivery and structure of a channel that plays (tsmon B1 / B2):
 *   stream_jitter - the Delay Factor (RFC 4445: how far the stream's
 *     arrival swung against its own rate, in ms) at df_warn or more in at
 *     least two seconds of the interval, with no packet lost (MLR 0): the
 *     packets came late and bunched - delivery jitter. The decoder's buffer
 *     hides a little of it, a lot freezes the picture without any loss
 *   tr290 - TR 101 290: PAT / PMT missing for more than 0.5 s while the
 *     stream flowed (priority 1: the decoder cannot start or keep the
 *     channel), PCR more than 100 ms apart (priority 2: the decoder's clock
 *     drifts), PCR inaccurate (priority 2) - only on a constant-rate stream
 *     (tsmon's pcr_mode 'cbr'): on a variable-rate one, as IPTV is mostly
 *     sent, the check does not apply (TR 101 290 5.3.2.6) and is never an
 *     event. Made where the stream is made: the operator's side.
 * At most one of each per channel every 10 min.
 */
const QM_EVERY = 600;
/* s: a stream younger than this is not judged for jitter - the operator
 * starts a channel with a faster burst (fast channel change) and the
 * DF of the first seconds after every zap was over df_warn */
const JIT_SETTLE = 30;


function quality_more(g, d, t) {
	let dfs = (type(g.df) == 'array') ? g.df : [], mlrs = (type(g.mlr) == 'array') ? g.mlr : [];
	let w = C.cfg.iptv.df_warn;
	/* also when the clock was set back */
	let due = (k) => { let l = tsq.qm_last[k] ?? 0; return t - l >= QM_EVERY || t < l; };
	let hi = filter(dfs, (x) => x >= w), lost = length(filter(mlrs, (x) => x > 0));
	let last = tsq.qm_last ??= {};
	if (w > 0 && length(hi) >= 2 && !lost && iptv.state == 'playing' && (g.age ?? JIT_SETTLE) >= JIT_SETTLE &&
	    due(`j${g.grp}`)) {
		last[`j${g.grp}`] = t;
		let f = ch_fields(g.grp);
		C.emit('warn', 'iptv', 'quality', 'stream_jitter', { ch: f.ch, grp: f.grp, df: max(...dfs), secs: length(hi), of: length(dfs), kbps: g.kbps }, t);
		tsq_seen('stream_jitter', t);
	}
	let p1 = d.pat + d.pmt;
	let ac = (g.tr?.pcr_mode == 'cbr') ? (d.pcr_ac ?? 0) : 0;
	if ((p1 > 0 || d.pcr_gap > 0 || ac > 0) && due(`t${g.grp}`)) {
		last[`t${g.grp}`] = t;
		let f = ch_fields(g.grp);
		C.emit('warn', 'iptv', 'quality', 'tr290', { ch: f.ch, grp: f.grp, pat: d.pat, pmt: d.pmt, pcr_gap: d.pcr_gap,
			...(ac ? { pcr_ac: ac } : {}), prio: p1 > 0 ? 1 : 2 }, t);
		tsq_seen('tr290', t);
	}
}

/*
 * A delivery that gets worse slowly, below df_warn. Real case: a channel with
 * usually a DF of about 15 ms went from 35 to 96 ms within 14 min and back to
 * 17 at once - with the limit at 100 nothing was in the log. Noted (info, no
 * status) when the median of the last DFR_WIN s is at least three times what
 * this channel usually has and 40 % of df_warn; once, until it is back. The
 * usual value is learned per channel: down quickly, up slowly.
 */
const DFR_WIN = 300;
function df_trend(g, t) {
	let w = C.cfg.iptv.df_warn, dfs = (type(g.df) == 'array') ? g.df : [];
	if (!(w > 0) || !length(dfs) || iptv.state != 'playing' || (g.age ?? 0) < JIT_SETTLE) return;
	let s = (tsq.dfr ??= {})[g.grp] ??= { h: [], usual: null, on: false, t: 0 };
	/* (not watched for a while: the median starts anew, the usual stays) */
	if (t - s.t > 60 + C.cfg.interval || t < s.t) s.h = [];
	s.t = t;
	push(s.h, { t, v: pct(dfs, 0.5) });
	while (length(s.h) && t - s.h[0].t > DFR_WIN) shift(s.h);
	if (t - s.h[0].t < DFR_WIN * 0.8) return;
	let med = pct(map(s.h, (x) => x.v), 0.5), lim = max(w * 0.4, 3 * (s.usual ?? med));
	if (s.on) {
		if (med < max(w * 0.3, 2 * s.usual)) s.on = false;
		return;
	}
	if (s.usual != null && med >= lim) {
		s.on = true;
		let f = ch_fields(g.grp);
		C.emit('info', 'iptv', 'quality', 'df_rise', { ch: f.ch, grp: f.grp, df: med, usual: round(s.usual, 0), min: DFR_WIN / 60 }, t);
		return;
	}
	s.usual = (s.usual == null) ? med : (med < s.usual) ? s.usual * 0.8 + med * 0.2 : s.usual * 0.998 + med * 0.002;
}

/* datagrams that overtook each other or came twice (the helper puts them right):
 * no loss, but a decoder without a buffer for it may show it as one, and it has
 * another reason - two ways through the ISP's network. At most one entry per
 * channel every 10 min, with what came since */
function order_note(g, d, t) {
	if (!(d.reord > 0 || d.dup > 0)) return;
	let a = (tsq.ord ??= {})[g.grp] ??= { reord: 0, dup: 0, ts: null };
	a.reord += d.reord; a.dup += d.dup;
	if (a.ts != null && t >= a.ts && t - a.ts < QM_EVERY) return;
	let f = ch_fields(g.grp);
	C.emit('info', 'iptv', 'quality', 'ts_order', { ch: f.ch, grp: f.grp, n: a.reord, dup: a.dup }, t);
	tsq.ord[g.grp] = { reord: 0, dup: 0, ts: t };
}
/* 16 datagrams lost at once leave the counters where they stood: only the
 * stream's own clock says that something is missing. Possible, no proof.
 * Only one loss in 16 hides like that: again and again without a single one the
 * counters saw, it is the channel's uneven rate and no loss */
const MAYBE_MANY = 3, MAYBE_WIN = 3600;
function maybe_note(t) {
	for (let x in (tsq.loss ?? [])) {
		if (x.k == 'L') (tsq.may_vis ??= {})[x.grp] = x.w;
		if (x.k != 'S' || x.told || t - x.w < 2) continue;
		x.told = true;
		let a = (tsq.may ??= {})[x.grp] ??= { lo: 0, hi: 0, n: 0, ts: null };
		a.lo += x.lo; a.hi += x.hi; a.n++;
		push((tsq.may_at ??= {})[x.grp] ??= [], x.w);
	}
	let recent = (w) => w != null && absf(t - w) < MAYBE_WIN;
	for (let grp, a in (tsq.may ?? {})) {
		let at = (tsq.may_at ??= {})[grp] = filter(tsq.may_at[grp] ?? [], recent);
		if (length(at) >= MAYBE_MANY && !recent(tsq.may_vis?.[grp])) { a.lo = a.hi = a.n = 0; continue; }
		if (!a.n || (a.ts != null && t >= a.ts && t - a.ts < QM_EVERY)) continue;
		let f = ch_fields(grp);
		C.emit('info', 'iptv', 'quality', 'ts_maybe', { ch: f.ch, grp: f.grp, lo: a.lo, hi: a.hi, n: a.n }, t);
		tsq.may[grp] = { lo: 0, hi: 0, n: 0, ts: t };
	}
}

function tsm_read() {
	let r;
	tsq.read_m = mono();
	r = tsq_json();
	let t = now();
	/* not written yet, by an old helper, or not updated any more: a hung
	 * helper is stopped and started again */
	let ours = type(r?.groups) == 'array' && r.pid == tsq.proc.pid();
	let age = t - max(ours ? (r.ts ?? 0) : 0, tsq.started);
	/* written since the last read, only dated before a step of the clock (up to
	 * 1 s ago): no helper that hangs - it was stopped, and the picture quality
	 * and the operator's queries were not watched for the next 10-20 s */
	let moved = ours && tsq.r_ts != null && r.ts != tsq.r_ts;
	tsq.r_ts = ours ? r.ts : null;
	if (age > 30 && moved) return;
	if (age > 90) {
		warn(`isp-tester: ${TSMON} does not update ${TSQ_STATE}, restarting it\n`);
		tsm_stop();
		tsq.err = 'helper_stalled';
		tsq.next = mono() + 10;
		return;
	}
	if (age > 30) tsq.err = 'helper_stalled';
	if (!ours || age > 30) return;
	tsq.err = null;
	if (t - tsq.started > 120) tsq.fails = 0;
	/* what flows now, for the current channel (also without the quality).
	 * First: the unanswered queries are judged by it, and by the read before
	 * they never were with an interval over 30 s */
	chn_kinds(r);
	/* (as old as the helper wrote it: read as "now", up to 30 s old data was
	 * fresh proof that a channel still came, or was gone) */
	/* (-I: the helper takes no streams in, its empty list says nothing - "no
	 * channel flows" left a whole freeze unlogged; not known then) */
	tsq.flow = !tsm_stream() ? null : { ts: min(t, int(r.ts ?? t)), groups: map(filter(r.groups, (g) => valid_group(g?.grp)),
		(g) => ({ grp: g.grp, kbps: g.kbps, idle: g.idle })) };
	dhcp_ingest(r);
	igmpq_ingest(r.igmp, t, r.pid);
	mem_ingest(r, t);
	jrn_ingest(r);

	/* the socket overflowed: this router could not keep up, so lost packets
	 * in this interval may be its own, not the ISP's */
	let ddrop = (tsq.drops != null && r.drops >= tsq.drops) ? r.drops - tsq.drops : 0;
	tsq.drops = r.drops;
	if (ddrop > 0) {
		tsq.dropped += ddrop;
		tsq.drop_ts = t;
	}
	loss_ingest(r, t);
	/* the datagrams were read late: the pauses and the DF of this second may be
	 * the router's own (the kernel stamps them, but it was behind as well) */
	let behind = (r.delay_ms ?? 0) >= 100;

	/* the last reports for each group sent towards the ISP: a decoder that
	 * joins again after a freeze sends a new one, and the one before the
	 * freeze is what tells whether the ISP heard from here in time */
	/* a group not flowing right now keeps what is known of its reports */
	let reps = {}, first = {};
	for (let g, l in (tsq.reps ?? {}))
		if (length(l) && t - l[length(l) - 1] < 86400) reps[g] = l;
	/* since when each group flows (a gap of up to 2 min is the same session) */
	for (let g, x in (tsq.first ?? {}))
		if (t - x.last < 120) first[g] = x;
	for (let g in r.groups)
		if (valid_group(g?.grp)) first[g.grp] = { from: first[g.grp]?.from ?? t, last: t };
	tsq.first = first;
	for (let g in r.groups) {
		if (!valid_group(g?.grp) || !((g.rep_age ?? -1) >= 0)) continue;
		let ts = int(t - g.rep_age + 0.5), l = tsq.reps?.[g.grp] ?? [];
		if (!length(l) || ts > l[length(l) - 1] + 1) { l = [ ...l, ts ]; if (length(l) > 4) l = slice(l, -4); }
		reps[g.grp] = l;
		tsq.rep_ever = true;
	}
	tsq.reps = reps;
	sup_uplink(r.groups, t);

	let seen = {}, list = [], fresh = [], named = [];
	/* (an entry "from the future" after the clock was set back is dropped too) */
	tsq.win = filter(tsq.win, (e) => t - e.ts < TSQ_WIN && e.ts <= t);
	/* groups joined since the last read (and a few seconds before it): a
	 * channel change. Zapping away and back within a few seconds (A -> B ->
	 * A) stops group A at the operator and starts it again: its counter
	 * jumps and the pause is counted, under the helper's 5 s "new stream"
	 * limit - every quick zap was "picture errors" against the operator.
	 * Errors of a group are not counted while another group was just joined
	 * (a decoder leaving and joining the same group again - retrying after
	 * an outage - still counts). With two decoders, one zapping hides the
	 * other one's errors of these seconds. */
	let zj = {}, zfrom = (tsq.read_t ?? t) - 5;
	/* since when new errors are: the last read (with a long interval the helper
	 * is read more often than once a tick: 10 s of errors were "in 5 min") */
	let from = max(tsq.read_t ?? t - C.cfg.interval, tsq.started), watched = false, blurred = ddrop > 0;
	for (let h in igmp.hist)
		if (h.ts >= zfrom && h.ts <= t)
			for (let x in (h.after ?? [])) if (index(h.before ?? [], x) < 0) zj[x] = true;
	tsq.read_t = t;
	for (let g in r.groups) {
		if (!valid_group(g?.grp)) continue;
		let key = `${r.pid}:${g.id}`;
		let p = tsq.seen[key] ?? { cc: 0, lost: 0, tei: 0, gaps: 0, rtp_lost: 0, pat: 0, pmt: 0, pcr_gap: 0, pcr_ac: 0 };
		let d = {}, c = {};
		for (let k in [ 'cc', 'lost', 'tei', 'gaps', 'rtp_lost', 'reord', 'dup' ]) {
			c[k] = g[k] ?? 0;
			d[k] = max(0, c[k] - (p[k] ?? 0));
		}
		/* TR 101 290 counters (a helper from before them: none) */
		for (let k in [ 'pat', 'pmt', 'pcr_gap', 'pcr_ac' ]) {
			c[k] = g.tr?.[k] ?? 0;
			d[k] = max(0, c[k] - (p[k] ?? 0));
		}
		seen[key] = c;

		if (C.cfg.iptv.names) {
			/* learned together below: channels.json is written once, not once per group */
			if (g.svc?.name) push(named, g);
			else if ((g.age ?? 0) >= 15) chn_missing(g.grp, g.psi?.sdt ? 'no_service' : 'no_sdt');
		}
		if (!C.cfg.iptv.quality) continue;

		push(list, g);
		/* the stream's delivery (MDI) and structure (TR 101 290): only for
		 * a channel (picture or sound, or a name) that played on, not in its
		 * first seconds or while a channel was just joined, and not for a
		 * decoder's data fetch */
		let tv = !is_data(g.grp) && (is_av(g.grp) || chn_name(g.grp) != null);
		let muted = zap_mutes(g.grp, filter(keys(zj), (x) => x != g.grp), zfrom, t);
		let settled = tsq.seen[key] != null && (g.age ?? 0) >= C.cfg.interval + 5 && !muted;
		if (tv && (g.idle ?? 0) < 2) { watched = true; if (muted) blurred = true; }
		if (tv && settled && ddrop == 0) { if (!behind) { quality_more(g, d, t); df_trend(g, t); } order_note(g, d, t); }
		let bad = d.cc + d.tei + (C.cfg.iptv.q_gap > 0 ? d.gaps : 0);
		/* the first read of a group that just began to flow: the start of a
		 * channel just switched to comes in bursts and pauses for a few
		 * seconds while the old one is still being sent (FightBox HD: "~18
		 * lost in 10 s, 6 gaps" at 15-16 Mbit/s, the old channel and the new
		 * one together) - the switch, not the operator's fault. The same
		 * group's next reads count as usual */
		let young = tsq.seen[key] == null && (g.age ?? 0) < C.cfg.interval + 5;
		if (bad > 0 && (young || muted)) {
			tsq.zap_skip = (tsq.zap_skip ?? 0) + bad;
			continue;
		}
		if (ddrop == 0 && bad > 0) {
			push(tsq.win, { ts: t, grp: g.grp, cc: d.cc, tei: d.tei, lost: d.lost, gaps: d.gaps,
				gap: d.gaps ? (g.gap_last_ms ?? 0) : 0 });
			push(fresh, { g, d });
			tsq.cc_acc = (tsq.cc_acc ?? 0) + d.cc + d.tei;
		}
	}
	if (C.cfg.iptv.quality) maybe_note(t);
	if (watched && C.cfg.iptv.quality) known_add(max(0, min(t - from, 60)), !blurred);
	/* the test channel's counters are only kept: a decoder that switches to it
	 * starts from them, not from zero */
	for (let g in (r.test ?? []))
		seen[`${r.pid}:${g.id}`] = { cc: g.cc ?? 0, lost: g.lost ?? 0, tei: g.tei ?? 0, gaps: g.gaps ?? 0, rtp_lost: g.rtp_lost ?? 0,
			pat: g.tr?.pat ?? 0, pmt: g.tr?.pmt ?? 0, pcr_gap: g.tr?.pcr_gap ?? 0, pcr_ac: g.tr?.pcr_ac ?? 0 };
	tsq.seen = seen;
	if (length(named)) chn_learn(named);
	if (!C.cfg.iptv.quality) return;

	/* the last minute per group */
	let sum = {};
	for (let e in tsq.win) {
		let s = sum[e.grp] ??= { cc: 0, tei: 0, lost: 0, gaps: 0, gap: 0 };
		s.cc += e.cc; s.tei += e.tei; s.lost += e.lost; s.gaps += e.gaps;
		if (e.gap > s.gap) s.gap = e.gap;
	}

	let out = [];
	for (let g in list) {
		let s = sum[g.grp] ?? { cc: 0, tei: 0, lost: 0, gaps: 0, gap: 0 };
		/* streams that stopped (zapped away) are only kept while they have errors */
		if ((g.idle ?? 0) > 5 && !(s.cc + s.tei + s.gaps)) continue;
		let dfs = (type(g.df) == 'array') ? g.df : [], mlrs = (type(g.mlr) == 'array') ? g.mlr : [];
		push(out, { grp: g.grp, ch: chn_name(g.grp), kbps: g.kbps, pps: g.pps, cc: s.cc, tei: s.tei, lost: s.lost,
			gap: s.gap, gap_max: g.gap_max_ms, rtp_lost: g.rtp ? g.rtp_lost : null, total: (g.cc ?? 0) + (g.tei ?? 0),
			age: g.age, lvl: (ts_level(s, t, true, g.grp) == 'info') ? 'ok' : tsq_level(s),
			/* MDI of the last seconds (DF ms : MLR packets/s), TR 101 290 counts since the stream began */
			...(length(dfs) ? { df: max(...dfs), mlr: length(mlrs) ? max(...mlrs) : 0 } : {}),
			/* the accuracy only of a constant-rate stream (pcr_mode cbr); vbr =
			 * not applicable, null = not known yet (or a helper from before) */
			...(g.tr ? { tr: { pat: g.tr.pat, pmt: g.tr.pmt, pcr_gap: g.tr.pcr_gap, pcr_n: g.tr.pcr_n,
				pcr_mode: g.tr.pcr_mode ?? null, pcr_ac: g.tr.pcr_mode == 'cbr' ? g.tr.pcr_ac : null } } : {}) });
		if (length(dfs)) {
			tsq.df_acc = max(tsq.df_acc ?? 0, max(...dfs));
			tsq.mlr_acc = max(tsq.mlr_acc ?? 0, length(mlrs) ? max(...mlrs) : 0);
		}
	}
	tsq.last = { ts: t, up: r.up, groups: out };

	/* C.events(): new errors join the group's pending event; it is written when
	 * the cooldown allows it, or at once when the level gets worse */
	for (let x in fresh) {
		let g = x.g, d = x.d, s = sum[g.grp];
		let lvl = tsq_level(s);
		if (lvl == 'ok') continue;
		let p = tsq.pend[g.grp] ??= { cc: 0, lost: 0, tei: 0, gaps: 0, gap: 0, since: min(from, t), lvl: 'ok' };
		p.cc += d.cc;
		p.tei += d.tei;
		p.lost += d.lost;
		p.gaps += d.gaps;
		p.rtp = !!g.rtp;
		p.end = t;
		if (s.gap > p.gap) p.gap = s.gap;
		/* (the pending part alone may be under the limit of a minute) */
		let pl = (lvl == 'warn') ? ts_level(p, t, false, g.grp) : lvl;
		p.lvl = worst(p.lvl, (pl == 'ok') ? 'warn' : pl);
		p.kbps = g.kbps;
	}
	for (let grp, p in tsq.pend) {
		let le = tsq.last_ev[grp] ?? 0;
		if (t - le < C.cfg.err_cooldown && t >= le && LEVEL[p.lvl] <= LEVEL[tsq.last_lvl[grp] ?? 'ok'])
			continue;
		/* the event's own level comes from what it reports (the minute's
		 * level only decides when it is written) */
		/* dated by the first loss, not by when it was read: what came with it (a
		 * CRC error, a link that dropped) is looked for at that time. A helper
		 * from before says nothing of it */
		let own = () => loss_of(grp, p.since - 2, p.end ?? t), L = own(), at = length(L) ? int(L[0].w) : t;
		let el = ts_level(p, at, false, grp);
		if (el == 'ok') el = 'warn';
		/* a second router whose switch passes the leaves by itself sees only the
		 * pause and the counters of a zap away and back, the same as of a real
		 * break: the main router knows, it judges (peer.uc) */
		let ask = C.cfg.peer?.role == 'send' && p.gaps > 0 && !jrn_out_seen();
		if (ask) el = 'info';
		C.emit(el, 'iptv', 'quality', 'ts_errors', { ...(ask ? { ask: 1 } : {}), grp, ch: chn_name(grp), cc: p.cc, lost: p.lost, tei: p.tei,
			gap: p.gap, win: max(1, length(L) ? int(L[length(L) - 1].w - L[0].w + 1) : round(t - p.since, 0)), kbps: p.kbps, ...loss_fields(L, p.rtp) }, at);
		/* (the end of the last one may not have been told yet) */
		if (length(L)) late_add('ts_errors', at, LATE_S, (e) => { if (e.d.grp == grp) e.d = { ...e.d, ...loss_fields(own(), p.rtp) }; });
		if (el != 'info') tsq_seen('ts_errors', t);
		tsq.last_ev[grp] = t;
		tsq.last_lvl[grp] = p.lvl;
		delete tsq.pend[grp];
	}
	/* a level reached long ago does not hold back the next event */
	for (let grp in keys(tsq.last_lvl))
		if (t - tsq.last_ev[grp] >= C.cfg.err_cooldown || t < tsq.last_ev[grp]) { delete tsq.last_lvl[grp]; delete tsq.last_ev[grp]; }
}

tsm_read_fn = tsm_read;

/* every tick: keep the helper running where it should, and read it */
function tsm_poll() {
	if (!tsm_want()) {
		if (tsq.proc) tsm_stop();
		tsq.err = chn.err = null;
		return;
	}
	if (!TSMON) {
		tsq.err = chn.err = 'no_helper';
		return;
	}
	let tg = tsq_target();
	if (!tg) {
		if (tsq.proc) tsm_stop();
		tsq.err = chn.err = 'no_target';
		return;
	}
	/* the ISP-side port of the VLAN changed */
	if (tsq.proc && tsq.args != tsm_args(tg)) tsm_stop();
	if (!tsq.proc) {
		/* monotonic: a clock set back must not hold the restart for an hour */
		if (mono() >= tsq.next) tsm_start(tg);
		chn.err = (tsq.err == 'helper_failed') ? tsq.err : null;
		return;
	}
	tsm_read();
	igmpq_check(now());
	chn.err = tsq.err;
}

/* the clock was stepped while not trusted (see clock.uc clk_fix): the wall
 * times noted since the start move with it, so durations stay right */
function iptv_shift(by) {
	let mv = (o, ks) => { for (let k in ks) if (type(o[k]) == 'int' || type(o[k]) == 'double') o[k] += by; };
	mv(iptv, [ 'since', 'stall_since', 'low_w', 'prev_w', 'wd_w', 'svc_t0', 'svc_t1', 'svc_end', 'svc_until', 'chan_t', 'lv' ]);
	mv(igmp, [ 'proxy_since', 'last_change' ]);
	mv(tsq, [ 'started', 'drop_ts' ]);
	for (let g, t in igmp.joined) if (t > 0) igmp.joined[g] = t + by;
	for (let h in igmp.hist) h.ts += by;
	for (let mac, d in dec.list) mv(d, [ 'since', 'gone_at', 'seen', 'last_active', 'quiet_from', 'on_t', 'grp_left' ]);
	mv(dec, [ 't0' ]);
	mv(vl, [ 'held_since' ]);
	for (let w in igq.ans_wait) { w.ts += by; w.due += by; }
	for (let g, t in vl.held) vl.held[g] = t + by;
	for (let mac, h in (mem.hosts ?? {})) {
		mv(h, [ 'last', 'leave' ]);
		for (let g, ts in h.groups) h.groups[g] = ts + by;
	}
	mv(mem, [ 'ts' ]);
	for (let mac, ts in mem.rep) mem.rep[mac] = ts + by;
	/* (dec_other.seen below: a step forward made the switch's MAC "a day ago" -
	 * forgotten, a decoder again) */
	for (let k, c in pw.cand) c.t0 += by;
	for (let g, x in (tsq.first ?? {})) { x.from += by; x.last += by; }
	if (sup.up) sup.up.ts += by;
	for (let g, ts in sup.last) sup.last[g] = ts + by;
	for (let k, ts in pw.first) if (ts > 0) pw.first[k] = ts + by;
	for (let mac, ts in dec_other.seen) dec_other.seen[mac] = ts + by;
	/* the operator's queries: a step forward would look like a long silence
	 * (a false igmp_noquery), the decoders' leases like expired ones */
	mv(igq, [ 'last_ts', 'since', 'silent_ref' ]);
	mv(dhl, [ 'from', 'read_t' ]);
	for (let mac, s in dhl.mac) mv(s, [ 'offer_t', 'last_ack', 'boot_t' ]);
	for (let e in tsq.win) e.ts += by;
	for (let e in (tsq.loss ?? [])) e.w += by;
	for (let g, a in (tsq.ord ?? {})) if (a.ts != null) a.ts += by;
	for (let g, l in (tsq.may_at ?? {})) tsq.may_at[g] = map(l, (w) => w + by);
	for (let g in keys(tsq.may_vis ?? {})) tsq.may_vis[g] += by;
	mv(tsq, [ 'read_t' ]);
	for (let g, t in tsq.last_ev) tsq.last_ev[g] = t + by;
	for (let g, l in tsq.reps) tsq.reps[g] = map(l, (x) => x + by);
	for (let g, p in tsq.pend) mv(p, [ 'since', 'end' ]);
	if (tsq.flow) mv(tsq.flow, [ 'ts' ]);
	/* the quality events shown as the reason and their 10 min pause; the IGMP
	 * journal, by which a freeze is judged */
	for (let k in [ 'q_recent', 'qm_last' ]) for (let x, ts in (tsq[k] ?? {})) tsq[k][x] = ts + by;
	mv(tsq, [ 'jrn_t', 'jrn_out' ]);
	for (let e in tsq.jrn) e.ts += by;
	for (let g, s in (tsq.dfr ?? {})) { s.t += by; for (let x in s.h) x.t += by; }
	tsq.jrn_gaps = map(tsq.jrn_gaps ?? [], (g) => [ g[0] + by, g[1] + by ]);
	for (let j in tsq.join_q) mv(j, [ 'ts', 'due' ]);
	for (let z in (tsq.zaps ?? [])) z.ts += by;
}

export { loss_ingest, loss_of, loss_fields, zap_mutes, jrn_out_seen, tsq_json, zap_back, df_trend, dec_off_now, ts_level, jrn_slice, resume_by, late_run, dec_alone, dec_off_logged, leave_with_stop, lv_rejoined, dec_is_quiet, dec_quiet_proof, from_isp, quality_more, tsq_recent_reason, JIT_SETTLE, zap_stats, pct, vsr, vs_read, vs_want, TSQ_VLAN, mdbw, mdb_read, mdb_listen, MDB_TIMERS, MDB_RESYNC, fdbr, fdb_rtnl, link_mark, link_bad, uplink_dev, uplink_fields, uplink_trouble, jrn_ingest, jrn_fresh, jrn_whole, jrn_zap, stall_ev, JOIN_SLOW_MS, home_held, port_tx, port_sent, hwp, port_hw, dec_on_port, port_how, port_timers, stall_rep, blind, port_blind, uplink_state, sup, sup_uplink, pw, port_watch, grp_kind, is_data, is_av, chn_kinds, data_kbps, svc_late, iptv_init, iptv_shift, iptv, vl, igmp, igq, tsq, chn, dhl, dec, mem, mem_ingest, mem_host, mem_active, mem_left, mem_want, dec_watches, IGQ_RING, TSQ_STATE, TSQ_WIN, TSQ_DROP_SHOW, CHN_MAX, igmp_groups, igmp_poll, igmp_classify, proxy_process, sample_proxy, dhcp_src, dhcp_seen, dhcp_ingest, dhcp_log_line, dhcp_tick, vlan_sample, dec_fdb, dec_stream_hit, dec_poll, tsq_out, iptv_on, iptv_fast, tsq_target, chn_load, chn_save, chn_name, chn_label, chn_playing, ch_fields, chn_now, chn_current, zap_seen, tsm_peek, min_note, svc_stream, PEEK_S, ZAP_MAX, chn_learn, chn_missing, chn_out, handle_chn_forget, igmpq_ingest, igmpq_expected, igmpq_limit, igq_expired, igmpq_check, igmpq_out, iptv_out, nobody_subscribed, unwatched, fw_blind, iptv_flag_stall, iptv_update, iptv_counters, iptv_fast_sample, sample_iptv, tsm_stream, igq_want, tsm_want, tsm_args, tsm_gone, tsm_stop, tsm_start, tsq_level, tsm_read, tsm_poll };
