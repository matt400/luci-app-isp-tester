'use strict';
'require baseclass';
'require isp_tester.outage as outage';

/*
 * Heuristic fault attribution: looks at the events of a time window and
 * decides whether problems most likely come from the ISP or from the home
 * side (router, cables, switch, decoder).
 *
 * Every finding has a side:
 *   isp  - ISP line / access network / backbone / multicast source
 *   home - router configuration, LAN cabling, switch, devices
 *   edge - the boundary (WAN cable, ONT/modem) - counts half for both
 *   info - context only, no weight
 */

var NEAR = 30;          /* seconds for "happened at the same time" */
var CAP = 5;            /* max occurrences counted per finding */

/* the end of a problem (logged as a warning so the card stays yellow for a
 * while): counted as a problem of its own it doubled every outage */
var RECOVERY = { stream_resume: 1, stream_lost: 1, wan_up: 1, link_up: 1, wan_if_up: 1, proxy_up: 1, v6_up: 1 };

/* On whose side the cause of an outage is, by the number of its rule
 * (lib/wancause.uc). The ones left out are nobody's fault, or not known: a
 * note without weight. */
var CAUSE_SIDE = {};
[ [ 'isp', 'M1 M3 M5 M9 M10 T1 T2 T3 T4 L1 L3 L6 L8 S1 S3 S4' ],
	[ 'edge', 'K1 K2 K3 K4 K5 T7 L7' ],
	[ 'home', 'K6 M4 M6 M7 M8 T5 T6 T8 L2 L5 L9 L10 S5 S6 R1 R2 R3 R4 R5 R6 R7 R8 R9 R10 R11 R12' ]
].forEach(function(a) { a[1].split(' ').forEach(function(id) { CAUSE_SIDE[id] = a[0]; }); });

/* a cause that is only a guess ("N") is on nobody's side */
function causeSide(id, g) {
	return (g === 'P' || g === 'PR') && CAUSE_SIDE[id] || 'info';
}

/* findings against the ISP that hold in any outage (no light in the fibre, the
 * cause itself), and those told without blame when its cause is another's or
 * not known; the rest is then left out */
var EVIDENCE = { outage: 1, sfp_los: 1, sfp_drop: 1, sfp_with_wan: 1 };
var NEUTRAL = { wan_session: 1, stall_with_wan: 1, log_isp_auth: 1 };

/* what shows the fault itself, not only something that came with it */
var DIRECT = { sfp_los: 1, sfp_drop: 1, wan_errors: 1, wan_link: 1, stall_isp_proof: 1, stall_no_report: 1, port_errors: 1, port_duplex: 1, log_nic: 1, out_loss: 1 };
/* The kind of clue a finding is. Two of one kind are one clue seen twice: the
 * loss at the gateway, its latency and the path snapshot all come from pings */
var KIND = {};
[ [ 'ping', 'gw_loss gw_latency gw_jitter far_loss trace_hop trace_first_hop' ], [ 'session', 'wan_session log_ppp_echo log_isp_auth' ], [ 'optics', 'sfp_los sfp_drop sfp_with_wan sfp_alarm sfp_gone' ],
	[ 'v6', 'v6_down v6_prefix v6_no_ra v6_session v6_loss log_dhcp6' ], [ 'dns', 'dns_fail dns_server' ], [ 'stream', 'ts_errors stream_jitter tr290 stream_dip' ],
	[ 'igmp', 'stall_isp_proof stall_isp_q stall_zap_q stall_no_query stall_querier_switch stall_no_querier stall_no_report stall_periodic stall_igmp_left stall_upstream_joined stall_router isp_no_queries join_slow no_querier port_stall' ], [ 'inside', 'out_loss' ],
	[ 'dhcp', 'dhcp_change dhcp_bad' ], [ 'proxy', 'proxy_down log_proxy stall_with_proxy' ], [ 'busy', 'router_busy' ], [ 'chip', 'log_nic stall_with_nic' ],
	[ 'port', 'port_link port_speed port_errors port_drops port_duplex dev_missing stall_with_port stall_with_dev stall_with_pause stall_port_full wan_link wan_errors' ],
	[ 'outage', 'outage stall_with_wan' ]
].forEach(function(a) { a[1].split(' ').forEach(function(c) { KIND[c] = a[0]; }); });

/* logged while the router was starting (the collector marks it d.boot = 1;
 * router_reboot's d.boot is its boot time) */
function startEv(e) {
	return !!(e && e.d && e.d.boot === 1 && e.type !== 'router_reboot');
}

/*
 * The devices whose link the Internet connection hangs on: the WAN device
 * itself (eth1, pppoe-wan, br-lan.10), the port under it (wan.phys: eth1 of
 * eth1.10 or of a PPPoE session) and, when that is a bridge, the bridge's
 * port towards the ISP (the uplink of the IPTV VLAN on the same bridge). With
 * only the device itself, the cable to the ISP pulled out of eth1 was "the
 * Internet completely down while the WAN link stayed up - outage in the ISP
 * network" on every router whose WAN is a VLAN or PPPoE.
 */
function wanPorts(st) {
	var w = (st && st.wan) || {}, v = (st && st.iptv && st.iptv.vlan) || {}, out = [];
	var add = function(x) { if (x && out.indexOf(x) < 0) out.push(x); };
	add(w.device);
	add(w.phys);
	if (w.device && /\.\d+$/.test(w.device)) add(w.device.replace(/\.\d+$/, ''));
	if (v.bridge && v.upstream && out.indexOf(v.bridge) >= 0) add(v.upstream);
	return out;
}

/* the port the IPTV stream comes in on, null = not known (or a port towards the decoder) */
function iptvPort(st) {
	var t = (st && st.iptv) || {};
	return (t.vlan ? t.vlan.upstream : t.direction === 'rx' && t.device) || null;
}

/* A VLAN's link goes down with its port's: eth1.10 (WAN) and eth1 (listed
 * under Ports) tell of the same pull of the cable - counted once, the VLAN's
 * own entry left out. */
function onePull(list) {
	return list.filter(function(e) {
		return !(/\.\d+$/.test(e.src || '') && list.some(function(o) {
			return o.type === e.type && !o.host === !e.host && Math.abs(o.ts - e.ts) <= 10 &&
				o.src === e.src.replace(/\.\d+$/, '');
		}));
	});
}

/* A decoder behind the second router: its restart is logged there (its link)
 * and here (its silence) - one restart. The one of this router is kept. */
function oneRestart(list) {
	return list.filter(function(e) {
		return !(e.host && e.d && e.d.mac && list.some(function(o) {
			return !o.host && o.d && o.d.mac === e.d.mac &&
				e.ts <= o.ts + (o.d.dur || 0) + 15 && o.ts <= e.ts + (e.d.dur || 0) + 15;
		}));
	});
}

function near(list, ts, win) {
	win = win || NEAR;
	for (var i = 0; i < list.length; i++)
		if (Math.abs(list[i].ts - ts) <= win) return true;
	return false;
}

function lastTs(list) {
	var m = 0;
	list.forEach(function(e) { if (e.ts > m) m = e.ts; });
	return m;
}

function uniq(list, key) {
	var seen = {}, out = [];
	list.forEach(function(e) {
		var k = e[key] != null ? e[key] : (e.d && e.d[key]);
		/* a port of the second router: "router2:lan1" */
		if (key === 'src' && e.host) k = e.host + ':' + k;
		if (!seen[k]) { seen[k] = true; out.push(k); }
	});
	return out;
}

/* first event after ts (sorted list) matching pred. The start is found by
 * halving: it is asked for every freeze, bufferbloat and IPv6 outage, and the
 * scan from the start of the list for each of them was the slowest part of
 * the analysis, run on every 5 s refresh (24 h window: tens of thousands of
 * steps per freeze) */
function nextOf(sorted, ts, pred) {
	var lo = 0, hi = sorted.length;
	while (lo < hi) { var mid = (lo + hi) >> 1; if (sorted[mid].ts < ts) lo = mid + 1; else hi = mid; }
	for (var i = lo; i < sorted.length; i++)
		if (pred(sorted[i])) return sorted[i];
	return null;
}

/* the monitor stopped or started here: what was going on is not known to go on */
function isCut(e) {
	return e.type === 'monitor_start' || e.type === 'data_gap';
}

/*
 * The end of the fault that began with sorted[i]: { ts, end (the event, null =
 * only cut off by a restart of the monitor), ongoing }. isStart / isEnd: the
 * events of this kind. The monitor restarted during it (Save & Apply): it
 * does not log a fault again that goes on, only its end - so an end that comes
 * before a new start belongs to this one, and the restart is no end. (An
 * outage of 40 minutes with the settings saved in between counted only up to
 * then.) A restarted router starts over.
 */
function faultEnd(sorted, i, isStart, isEnd, until) {
	var cut = null;
	for (var j = i + 1; j < sorted.length; j++) {
		var e = sorted[j];
		if (isEnd(e)) return { ts: e.ts, end: e, over: cut != null };
		if (isStart(e)) break;
		if (e.type === 'router_reboot' || (e.type === 'data_gap' && e.d && e.d.why === 'reboot')) return { ts: cut || e.ts, end: null };
		if (isCut(e) && cut == null) cut = e.ts;
	}
	if (cut != null) return { ts: cut, end: null };
	return j < sorted.length ? { ts: sorted[j].ts, end: null } : { ts: until, end: null, ongoing: true };
}

/* [from, to] periods between a start event (e.g. cpu_high) and its "_ok" end */
function periods(sorted, types, until) {
	var out = [], till = {};
	sorted.forEach(function(e, i) {
		if (types.indexOf(e.type) < 0) return;
		/* (written again while it goes on: one period) */
		if (till[e.type] != null && e.ts <= till[e.type]) return;
		var r = faultEnd(sorted, i, function() { return false; }, function(x) { return x.type === e.type + '_ok'; }, until);
		till[e.type] = r.ts;
		out.push({ from: e.ts, to: r.ts });
	});
	return out;
}

function inPeriods(list, ts, slack) {
	for (var i = 0; i < list.length; i++)
		if (ts >= list[i].from - slack && ts <= list[i].to + slack) return true;
	return false;
}

/*
 * The ISP stopped a channel it had just been told about: proved on its port
 * (d.who), no leave went out, and its last query was answered (d.ev, seconds
 * before the stop). Nothing a decoder does afterwards is the reason. A decoder
 * without power answers no query any more: its channel ends later, unanswered.
 */
function ispStopped(s) {
	var d = (s && s.d) || {}, v = d.ev || {};
	return (d.who === 'isp' || d.who === 'isp_all' || d.who === 'isp_q') && v.lv == null && v.rep != null && v.gq != null && v.rep <= v.gq;
}

/*
 * A decoder switched off that was the only one watching (decoder_off with
 * d.alone): the stream stops when its channel is gone at the operator - at
 * once after its leave, or up to a membership interval after its last report
 * when it lost power (no leave: the operator's membership just expires). A
 * "freeze" then is the switch-off: nobody watched, so there was no stream to
 * freeze. It was a freeze against the operator whenever the bridge still
 * listed the channel at that moment. r = decoder_off, s = stream_stall,
 * starts = stream_start / decoder_on events (watched again in between: the
 * freeze is the new session's), mi = the bridge's membership interval (s).
 * Older events (no d.alone) are not taken.
 */
function offCovers(r, s, starts, mi) {
	if (!(r.d && r.d.alone === true)) return false;
	/* the ISP stopped it first, the viewer pulled the plug then: a decoder that
	 * only watches is dated off by its last frame, from before the stop. (A
	 * report after that frame is a decoder in standby fetching its guide). Not
	 * when it left the channel itself before the stop (d.igmp): the freeze's own
	 * evidence knows a leave of the last 10 s only */
	if (ispStopped(s) && !(r.d.igmp && r.ts <= s.ts) && s.ts - s.d.ev.rep <= r.ts + 5) return false;
	/* logged by the other router: with two channels or more subscribed here
	 * another decoder watched (as for restarts) */
	if ((r.host || '') !== (s.host || '') && s.d && s.d.groups >= 2) return false;
	var left = (r.d.left_at > 0) ? r.d.left_at : r.ts;
	var lo = Math.min(r.ts, left) - 15;
	var hi = Math.max(r.ts, left) + (r.d.igmp ? 30 : (mi > 0 ? mi : 260) + 60);
	if (s.ts < lo || s.ts > hi) return false;
	return !starts.some(function(x) { return (x.host || '') === (s.host || '') && x.ts > lo && x.ts < s.ts && x.ts > r.ts; });
}

/* "1 h 5 min" without the view's helpers (this module has none) */
function fmtSec(s) {
	s = Math.max(0, Math.round(s || 0));
	var h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60);
	if (h) return _('%d h %d min').format(h, m);
	if (m) return _('%d min %d s').format(m, s % 60);
	return _('%d s').format(s);
}

/* a number with its decimals as the language of LuCI writes them (-21,4) */
function dec(v) {
	var l = (typeof document === 'undefined' ? '' : document.documentElement.getAttribute('lang') || '').replace(/_/g, '-');
	try { return Number(v).toLocaleString(l && l !== 'auto' ? l : undefined, { maximumFractionDigits: 2 }); } catch (e) { return String(v); }
}

/* what the observation of the IPTV test tab saw of the same kind (context
 * only: it changes no verdict) */
function obsNote(o) {
	return (o && o.stop) ? ' ' + _('The IPTV test saw the same: %d of %d cut in spite of the answer.').format(o.stop, o.n) : '';
}

/* regular spacing of stalls -> IGMP membership/query timeout. Judged on the
 * usual gap (median), not the mean: the hours with the TV off between two
 * evenings, or one freeze of another cause, made the spread huge and a clear
 * timeout cycle was never found - its freezes went to the ISP instead.
 * Gaps far above the usual one (another viewing session) are left out; most
 * of the rest must be close to it. */
function periodicity(list) {
	if (list.length < 4) return null;
	var ts = list.map(function(e) { return e.ts; }).sort(function(a, b) { return a - b; });
	var gaps = [];
	for (var i = 1; i < ts.length; i++) gaps.push(ts[i] - ts[i - 1]);
	var med = gaps.slice().sort(function(a, b) { return a - b; })[gaps.length >> 1];
	/* IGMP timers are minutes, not seconds: dense random freezes are not periodic */
	if (!(med >= 60)) return null;
	/* the absolute tolerance covers the sampling interval jitter */
	var tol = Math.max(12, med * 0.15);
	var inSess = gaps.filter(function(g) { return g <= med * 2.5; });
	var hit = inSess.filter(function(g) { return Math.abs(g - med) <= tol; });
	if (hit.length < 3 || hit.length < inSess.length * 0.6) return null;
	return Math.round(hit.reduce(function(a, b) { return a + b; }, 0) / hit.length);
}

/* The tester against the viewer: freezes measured that were seen (hit) or not
 * (wrong), and reports of a frozen picture with nothing measured (missed) */
function viewerSum(events, from, to) {
	var o = { hit: 0, wrong: 0, missed: 0 };
	events.forEach(function(e) {
		if (e.host || e.m || e.ts < from || e.ts > to || !e.d) return;
		if (e.type === 'stream_stall') { if (e.d.seen === 'yes') o.hit++; else if (e.d.seen === 'no') o.wrong++; }
		else if (e.type === 'user_mark' && (e.d.what === 'tv_freeze' || e.d.what === 'tv_pixel') && e.d.found != null) { if (e.d.found) o.hit++; else o.missed++; }
	});
	o.n = o.hit + o.wrong + o.missed;
	return o;
}
function viewerText(o) {
	return _('found %d, missed %d, wrongly reported %d (of %d)').format(o.hit, o.missed, o.wrong, o.n) + (o.n < 10 ? ' · ' + _('too few cases to judge the tester by them') : '');
}

return baseclass.extend({
	viewerSum: viewerSum, viewerText: viewerText,
	/* the view counts problems per hour with the same list */
	recovery: RECOVERY,
	causeSide: causeSide,
	wanPorts: wanPorts,
	iptvPort: iptvPort,
	onePull: onePull,
	oneRestart: oneRestart,
	/* the report leaves out the same freezes as the analysis */
	offCovers: offCovers,
	ispStopped: ispStopped,
	/* and ends an outage at the same event */
	faultEnd: faultEnd,
	periods: periods,

	/*
	 * events: [{ ts, lvl, area, src, type, d }]
	 * ctx: { wan_device, iptv_direction, bridge: { name, snooping, querier } }
	 */
	analyze: function(events, from, to, ctx) {
		ctx = ctx || {};
		/* ctx.inHours: only these hours of every day count (report) */
		/* e.m: logged during maintenance (the user worked on the network) */
		/* nor what was logged while a router was starting (d.boot: ports
		 * coming up, the first pings) - the restart itself is counted once */
		var evAll = events.filter(function(e) { return e.ts >= from && e.ts <= to && !e.m && !startEv(e) &&
			/* a cable test the user started: its link drop was "the WAN port lost its link" */
			!(e.d && e.d.ctest) && (!ctx.inHours || ctx.inHours(e.ts)); });
		/*
		 * Events of the second router (e.host) are evidence for the home side
		 * only (its ports, Wi-Fi, decoders, your reports there); Internet and
		 * IPTV stream analysis uses what this router measured, so the same
		 * freeze seen by both routers is not counted twice.
		 */
		var ev = evAll.filter(function(e) { return !e.host; });
		var remote = evAll.filter(function(e) { return !!e.host; });
		var by = function(f) { return ev.filter(f); };
		var byAll = function(f) { return evAll.filter(f); };
		/* oldest first. The page's list is newest first: sorted by time alone, the
		 * entries of one second stayed turned around - a freeze that began in the
		 * second the one before ended took that one's end for its own */
		var old1st = (events.length && events[0].ts > events[events.length - 1].ts) ? events.slice().reverse() : events;
		/* resume / "_ok" events can come after the window end; look a bit further */
		var sorted = old1st.filter(function(e) { return !e.host && e.ts >= from - 3600 && e.ts <= to + 3600; })
			.sort(function(a, b) { return a.ts - b.ts; });
		/* what began hours before the period and went on into it (a link full
		 * all evening, no IGMP queries since noon): from the whole timeline */
		var longAgo = old1st.filter(function(e) { return !e.host && e.ts <= to + 3600 && !startEv(e); })
			.sort(function(a, b) { return a.ts - b.ts; });

		var wanDev = ctx.wan_device;
		var wanPs = ctx.wan_ports || (wanDev ? [ wanDev ] : []);
		var onWan = function(e) { return !e.host && wanPs.indexOf(e.src) >= 0; };
		var isJitter = function(e) { return e.type === 'target_degraded' && e.d && e.d.why === 'jitter'; };
		/* bufferbloat periods: high ping there is the own traffic, not the ISP */
		var bloats      = by(function(e) { return e.type === 'bufferbloat'; });
		/* the periods are worked out once: inBloat() is asked for every ping
		 * warning (several times each), and scanned the whole list per call */
		var bloatPer = periods(longAgo, [ 'bufferbloat' ], to);
		var inBloat = function(ts) { return inPeriods(bloatPer, ts, 60); };
		/* a high ping / jitter (no loss) while the link was full belongs to the bufferbloat finding */
		var bloatLag = function(e) { return e.type === 'target_degraded' && e.d && !(e.d.loss > 0) && inBloat(e.ts); };
		/* IPv6 targets are judged on their own (IPv6 can break while IPv4 works) */
		var isV6 = function(e) { return !!(e.d && e.d.fam === 6); };
		/* (not one lost ping of a collectd reading with one ping: 1 of 1 lost is
		 * "100 %", no outage) */
		/* a loss while the line was full (d.load, the busiest second of that
		 * ping reading): the own traffic, not the ISP */
		var loadFull = function(e) { return !!(e.d && e.d.load && e.d.load.full && e.d.loss > 0); };
		var isLoss = function(e) { return e.area === 'wan' && (e.type === 'target_degraded' || e.type === 'target_fail') && !isJitter(e) && !bloatLag(e) && !isV6(e) && !(e.d && e.d.one) && !loadFull(e); };
		var fullLoss = by(function(e) { return e.area === 'wan' && (e.type === 'target_degraded' || e.type === 'target_fail') && !isV6(e) && !(e.d && e.d.one) && loadFull(e); });
		/* the router's own queue dropped packets then (tc qdisc) */
		var qDrops = by(function(e) { return e.type === 'qdisc_drops'; });
		var gwJitter = by(function(e) { return e.area === 'wan' && e.src === 'gateway' && isJitter(e) && !bloatLag(e); });

		/* (not a port without link yet while the router starts) */
		/* (also a drop shorter than one reading, link_flap: it was in no
		 * finding, and the outage it caused was "while the WAN link stayed up") */
		var wanLinkEv   = function(e) { return (e.type === 'link_down' || e.type === 'link_flap') && !(e.d && (e.d.boot || e.d.ctest)) && (e.area === 'wan' || onWan(e)); };
		var wanLinkDown = onePull(by(wanLinkEv));
		/* the WAN's network card itself gone (USB, its driver), not the device of a
		 * session, which goes with every drop of it: this router's fault. What
		 * followed was "Internet down while the WAN link stayed up - ISP" */
		var wanCardGone = function(e) { return e.type === 'dev_missing' && (e.area === 'wan' || onWan(e)) && !e.host &&
			!/^(ppp|l2tp|pptp|3g-|4g-|wg|tun|tap|6)|\.|-wan/.test(e.src || ''); };
		/* the times the WAN port had no link. What follows from it is seen
		 * later: the pings are judged once per reading of collectd (30 s, two of
		 * them with one ping each), the session comes back after the link does */
		var linkPer = [];
		longAgo.forEach(function(e, i) {
			var gone = wanCardGone(e);
			if (!gone && !wanLinkEv(e)) return;
			if (e.type === 'link_flap') { linkPer.push({ from: e.ts, to: e.ts + ((e.d && e.d.down_s) || 0) }); return; }
			var r = faultEnd(longAgo, i, function(x) { return x.type === e.type && x.src === e.src; },
				function(x) { return x.type === (gone ? 'dev_present' : 'link_up') && x.src === e.src; }, to);
			linkPer.push({ from: e.ts, to: r.ts });
		});
		/* the network chip hung: what the Internet did then is the router's too, not
		 * "completely down while the WAN link stayed up - ISP" */
		var isHang = function(e) { return e.type === 'log' && e.d && e.d.kind === 'nic_timeout'; };
		longAgo.filter(isHang).forEach(function(e) { linkPer.push({ from: e.ts, to: e.ts }); });
		var byWanLink = function(ts) { return linkPer.some(function(p) { return ts >= p.from - 30 && ts <= p.to + 90; }); };
		var wanDown     = by(function(e) { return e.type === 'wan_down'; });
		/* the times the Internet was down (one that began before the period too) */
		var downPer = [];
		longAgo.forEach(function(e, i) {
			if (e.type !== 'wan_down') return;
			downPer.push({ from: e.ts, to: faultEnd(longAgo, i, function(x) { return x.type === 'wan_down'; }, function(x) { return x.type === 'wan_up'; }, to).ts });
		});
		/* An outage is held against somebody only with a cause the router found
		 * (outage_cause; the one written after the end is the last word). The
		 * link being up proves nothing: a port of the router that hangs looks the
		 * same. Without one - an older version, the outage part switched off, no
		 * rule that fits - it is undetermined. */
		var causes = longAgo.filter(function(e) { return e.type === 'outage_cause'; });
		var downBy = {}, outs = [];
		wanDown.filter(function(e) { return !byWanLink(e.ts); }).forEach(function(e) {
			var p = null, end = faultEnd(longAgo, longAgo.indexOf(e), function(x) { return x.type === 'wan_down'; }, function(x) { return x.type === 'wan_up'; }, to);
			/* (the last word comes a minute after the end, but belongs to no later outage) */
			var next = nextOf(longAgo, end.ts + 1, function(x) { return x.type === 'wan_down'; });
			var till = Math.min(end.ts + 180, next ? next.ts : Infinity);
			causes.forEach(function(c) {
				if (c.ts < e.ts - 5 || c.ts > till || !c.d || (c.d.kind && c.d.kind !== 'down')) return;
				if (!p || !p.d.end || c.d.end) p = c;
			});
			var id = p && !p.d.unknown && p.d.id, side = id ? causeSide(id, p.d.g) : 'info';
			outs.push({ from: e.ts, to: end.ts, side: side });
			var k = side + '|' + (id || '') + '|' + (id ? p.d.g : '');
			(downBy[k] = downBy[k] || { side: side, id: id || null, g: id ? p.d.g : null, list: [] }).list.push(e);
		});
		/* what else happened in an outage that is not shown to be the ISP's: the
		 * lost pings, the path that ends at the first hop. All of it looked the
		 * same with a dead port of the router - so it proves nothing either */
		var notIsp = function(ts) { return outs.some(function(o) { return o.side !== 'isp' && ts >= o.from - 60 && ts <= o.to + 90; }); };
		var gwLoss      = by(function(e) { return isLoss(e) && e.src === 'gateway'; });
		var farLoss     = by(function(e) { return isLoss(e) && e.src !== 'gateway'; });
		/* the WAN L3 device vanishing (e.g. pppoe-wan when the PPP session drops) is a WAN problem */
		var wanDevGone  = by(function(e) { return e.type === 'dev_missing' && (e.area === 'wan' || onWan(e)); });
		/* (not the ones somebody here restarted) */
		var byHand      = by(function(e) { return e.type === 'wan_restarted' && e.d && e.d.who && e.d.who !== 'netifd'; });
		var wanSess     = by(function(e) { return (e.type === 'wan_reconnect' || e.type === 'wan_if_down') && !near(byHand, e.ts, 60); });
		var logOf       = function(kinds) { return by(function(e) { return e.type === 'log' && e.d && kinds.indexOf(e.d.kind) >= 0; }); };
		var pppEcho     = logOf([ 'ppp_echo' ]);
		var pppIsp      = logOf([ 'ppp_auth', 'ppp_discovery', 'dhcp_fail' ]);
		var pppDown     = logOf([ 'ppp_down' ]);
		var anyWan      = gwLoss.concat(farLoss, wanDown, wanLinkDown, wanDevGone, wanSess, pppEcho, pppIsp, pppDown);
		/* IPv6 */
		var v6Down      = by(function(e) { return e.type === 'v6_down'; });
		var v6Pd        = by(function(e) { return e.type === 'v6_pd_lost' || e.type === 'v6_pd_change'; });
		var v6Route     = by(function(e) { return e.type === 'v6_no_route'; });
		var v6If        = by(function(e) { return e.type === 'v6_if_down'; });
		var v6Log       = logOf([ 'dhcp6_fail' ]);
		/* (one of several IPv6 targets that does not answer at all is a loss too;
		 * one lost ping of a reading with one ping, or on a full line, is none) */
		var v6Loss      = by(function(e) { return e.area === 'wan' && (e.type === 'target_degraded' || e.type === 'target_fail') && isV6(e) && e.d.loss > 0 && !e.d.one && !loadFull(e); });

		/* ports of both routers (a port of the second router is never the WAN of this one) */
		/* a port that may be unplugged (decoder, PC switched off) logs its link changes as info: not a fault */
		var portLink    = byAll(function(e) { return e.area === 'ports' && e.lvl !== 'info' && (e.type === 'link_down' || e.type === 'link_flap'); });
		/* (any watched port: the WAN's or the IPTV uplink falling to 100 Mbit/s
		 * was in no finding) */
		var portSpeed   = byAll(function(e) { return (e.type === 'speed_change' && e.d && e.d.to < e.d.from) ||
			e.type === 'speed_low'; });
		/* (slower, and below the expected speed: one fault, logged as both) */
		portSpeed = portSpeed.filter(function(e) {
			return !(e.type === 'speed_low' && portSpeed.some(function(o) {
				return o.type === 'speed_change' && o.src === e.src && !o.host === !e.host && Math.abs(o.ts - e.ts) <= 15;
			}));
		});
		/* a link in half duplex, or a duplex mismatch: frames lost under load */
		var portDuplex  = byAll(function(e) { return e.type === 'duplex_half' || e.type === 'duplex_mismatch'; });
		var portErr     = byAll(function(e) { return e.area === 'ports' && (e.type === 'errors' || e.type === 'drops'); });
		var portMissing = byAll(function(e) { return e.type === 'dev_missing' && (e.host || wanCardGone(e) || (e.area !== 'wan' && !onWan(e))); });
		/* the WAN port listed under Ports too: its link and errors are the WAN
		 * findings' (wan_link, wan_errors), not a second time "at home" */
		var notWan      = function(e) { return !onWan(e); };
		var wanErr      = by(function(e) { return (e.area === 'wan' || !notWan(e)) && e.type === 'errors'; });
		var iptvDevErr  = by(function(e) { return e.area === 'iptv' && (e.type === 'errors' || e.type === 'drops' || ((e.type === 'link_down' || e.type === 'link_flap') && e.lvl !== 'info')); });
		var anyPort     = portLink.concat(portSpeed, portErr, portDuplex);
		/* flow control and drops in the switch on a home port (not the one
		 * towards the ISP, d.up): that port, its cable or the home network */
		var homePause   = byAll(function(e) { return e.type === 'port_pause' && !(e.d && e.d.up); });
		var homeRoom    = byAll(function(e) { return e.type === 'drops' && e.d && e.d.room > 0 && !e.d.up; });
		/* a home port used to its limit (a 100 Mbit/s decoder port with several channels and a download) */
		var homeFull    = byAll(function(e) { return e.type === 'port_full' && !(e.d && e.d.up); });

		var allStalls   = by(function(e) { return e.type === 'stream_stall'; });
		var dips        = by(function(e) { return e.type === 'stream_dip' && !(e.d && e.d.main); });
		var tsErr       = by(function(e) { return e.type === 'ts_errors'; });
		/* MDI: delivery jitter without loss; TR 101 290: the stream itself */
		var jitter      = by(function(e) { return e.type === 'stream_jitter'; });
		var tr290       = by(function(e) { return e.type === 'tr290'; });
		var proxyBad    = by(function(e) { return e.type === 'proxy_down' || e.type === 'proxy_restart' ||
			(e.type === 'log' && e.d && e.d.kind === 'proxy_log'); });
		var marks       = byAll(function(e) { return e.type === 'user_mark'; });
		/* traceroute/mtr snapshots that found where the loss starts */
		/* (taken while the WAN cable was out it shows the cable: "loss from the first
		 * hop" was counted against the ISP) */
		var traces      = by(function(e) { return e.type === 'trace' && e.d && e.d.first_bad && !byWanLink(e.ts); });
		/* the second router: freezes seen only there, times it did not report */
		/* (d.main: explained by this router already - its own restart, a decoder
		 * switched off, a standby fetch. It was still "lost between the routers"
		 * when the stream came back only after this router's start was over) */
		var remoteStalls = remote.filter(function(e) { return e.type === 'stream_stall' && !(e.d && e.d.main); });
		/* (not when it was restarting: that is its router_reboot) */
		var peerLost    = by(function(e) { return e.type === 'peer_lost' && !(e.d && (e.d.peer || e.d.maint)); });
		var busy        = periods(longAgo, [ 'cpu_high', 'mem_low', 'conntrack_full' ], to);
		/* single moments from the system log count as short overload periods */
		logOf([ 'conntrack_drop', 'oom', 'dns_limit' ]).forEach(function(e) { busy.push({ from: e.ts, to: e.ts }); });
		var nicHang     = logOf([ 'nic_timeout' ]);

		/* what IGMP did during each freeze is stored on the matching resume event */
		var endOf = function(e) { return e.type === 'stream_resume' || e.type === 'stream_lost' || e.type === 'monitor_start' || e.type === 'data_gap'; };
		var igmpOf = function(s) {
			/* (from the freeze itself on: one that began in the second the one
			 * before ended took that one's resume for its own) */
			var r = null;
			for (var i = sorted.indexOf(s) + 1; i < sorted.length && !r; i++) if (endOf(sorted[i])) r = sorted[i];
			return (r && r.type === 'stream_resume' && r.d) ? r.d.igmp : null;
		};
		/* decoder restarts (both routers): a freeze while a decoder was away is the decoder, not the stream */
		var decRestarts = byAll(function(e) { return e.type === 'decoder_restart'; });
		/* only a decoder that was the only one watching (d.alone): with another
		 * one watching, the freeze stopped its channel too - the stream's */
		/* a restart logged by the other router: its "alone" knows only its own
		 * ports. With two channels or more subscribed here when the stream
		 * stopped, another decoder watched - the VLAN-wide stop was not that
		 * restart (the freeze was "the decoder" and left out of the analysis) */
		var covers = function(r, s) {
			if ((r.host || '') !== (s.host || '') && s.d && s.d.groups >= 2) return false;
			/* (restarted because of it: its silence is dated from before the stop) */
			if (ispStopped(s)) return false;
			return !(r.d && r.d.alone === false) && s.ts >= r.ts - 15 && s.ts <= r.ts + ((r.d && r.d.dur) || 0) + 10;
		};
		var duringRestart = function(s) {
			return decRestarts.some(function(r) { return covers(r, s); });
		};
		/* the only decoder watching was switched off (see offCovers); its
		 * event is dated back to the switch-off, a stall may also come before
		 * the end of the window: looked for an hour around it, as `sorted` */
		var near1h = events.filter(function(e) { return e.ts >= from - 3600 && e.ts <= to + 3600 && !e.m; });
		var decOffs = near1h.filter(function(e) { return e.type === 'decoder_off' && e.d && e.d.alone === true; });
		/* (a data fetch of the decoders that started is nobody watching) */
		var watchAgain = near1h.filter(function(e) { return (e.type === 'stream_start' && !(e.d && e.d.svc)) || e.type === 'decoder_on'; });
		var mi = ctx.membership_interval;
		/* the stream had just ended with nobody subscribed (stream_off) and a
		 * short burst came after it with no decoder back: what the operator
		 * still sends until its own membership runs out (a decoder in standby
		 * fetching its guide at night), not a freeze anybody saw. Older logs:
		 * a newer collector logs that tail as stream_off (unwatched) itself */
		var streamOffs = sorted.filter(function(e) { return e.type === 'stream_off'; });
		var decBack = sorted.filter(function(e) { return e.type === 'decoder_on' || e.type === 'decoder_restart'; });
		var offTail = function(s) {
			/* (a collector that notes the uplink (d.up) tells the tail itself: a
			 * TV switched on again within 2 min, its freezes were "the only
			 * decoder watching () was switched off") */
			if (!s.host && s.d && s.d.up) return false;
			return streamOffs.some(function(o) {
				return o.ts < s.ts && s.ts - o.ts <= 120 &&
					!decBack.some(function(b) { return b.ts > o.ts && b.ts <= s.ts; });
			});
		};
		var afterOff = function(s) {
			return offTail(s) || decOffs.some(function(r) { return offCovers(r, s, watchAgain, mi); });
		};
		/* the operator stopped sending IGMP queries: from the first silent moment until they were back */
		/* not while the router asked the decoders itself (d.router): then no
		 * membership expires, the operator's pause did not matter */
		var qRouter = function(e) { return (e.type === 'igmp_noquery' || e.type === 'igmp_noquery_ok') && e.d && e.d.router; };
		var noQuery = periods(longAgo.filter(function(e) { return !qRouter(e); }), [ 'igmp_noquery' ], to);
		/* the bridge's querier went from the ISP to this router: the ISP did
		 * not ask for 255 s, and it may have dropped the channels meanwhile */
		var qSwitch = by(function(e) { return e.type === 'igmp_querier' && e.d && (e.d.from === 'isp' || e.d.from === 'other') && e.d.to === 'router'; });
		/* nobody asked at all on the IPTV VLAN */
		var noQuerier = periods(longAgo, [ 'igmp_no_querier' ], to);
		var zaps = [], noStart = [], stalls = [], igmpLeft = [], igmpJoined = [], decStalls = [], offStalls = [];
		allStalls.forEach(function(s) {
			var ig = igmpOf(s);
			if (ig === 'zap') { zaps.push(s); return; }
			/* the channel switched to did not come (d.zap): no channel being
			 * watched stopped - it was a freeze "undetermined (a second router,
			 * or an event from an older version)" */
			if (s.d && s.d.zap) { noStart.push(s); return; }
			/* a decoder here left the channel with the stop (the IGMP journal
			 * on the ISP's port): a channel change or standby, not a freeze */
			if (s.d && s.d.who === 'left') { zaps.push(s); return; }
			/* the second router's freeze that the main router logged too: counted
			 * there once, with its verdict (d.mw) */
			if (s.host && s.d && (s.d.mw != null || s.d.mup != null)) return;
			/* without the operator's queries a decoder that only watches goes
			 * silent and looks restarted when it speaks again: a freeze then is
			 * the missing queries, not the decoder */
			if (duringRestart(s) && !inPeriods(noQuery, s.ts, 30)) { decStalls.push(s); return; }
			/* (nor then: without queries the memberships expire by themselves) */
			if (afterOff(s) && !inPeriods(noQuery, s.ts, 30)) { offStalls.push(s); return; }
			stalls.push(s);
			if (ig === 'left') igmpLeft.push(s);
			else if (ig === 'joined') igmpJoined.push(s);
		});

		var findings = [];
		var add = function(side, base, code, list, args) {
			if (side === 'isp' && !EVIDENCE[code]) {
				var open = list.filter(function(e) { return notIsp(e.ts); });
				list = list.filter(function(e) { return open.indexOf(e) < 0; });
				if (NEUTRAL[code]) add('info', 0, code, open, args);
			}
			if (!list.length) return;
			findings.push({
				side: side, code: code, n: list.length, last: lastTs(list), args: args || {},
				weight: side === 'info' ? 0 : base * Math.min(list.length, CAP)
			});
		};

		/* ---- WAN */
		/* the optical signal: hard evidence of the line, no ping can say that */
		var sfpLos   = by(function(e) { return e.type === 'sfp_los'; });
		var sfpDrop  = by(function(e) { return e.type === 'sfp_rx_drop'; });
		var sfpAlarm = by(function(e) { return e.type === 'sfp_alarm'; });
		var sfpGone  = by(function(e) { return e.type === 'sfp_gone'; });
		var sfpPer   = periods(longAgo, [ 'sfp_los', 'sfp_rx_drop' ], to);
		var maxFall = 0, minRx = null;
		sfpDrop.forEach(function(e) {
			if (e.d && e.d.base != null && e.d.rx != null) maxFall = Math.max(maxFall, e.d.base - e.d.rx);
			if (e.d && e.d.rx != null && (minRx == null || e.d.rx < minRx)) minRx = e.d.rx;
		});
		add('isp', 5, 'sfp_los', sfpLos);
		add('isp', 4, 'sfp_drop', sfpDrop, { fall: Math.round(maxFall * 10) / 10, rx: minRx });
		add('edge', 1, 'sfp_alarm', sfpAlarm, { flags: uniq(sfpAlarm.map(function(e) { return { d: { f: (e.d.flags || []).join(', ') } }; }), 'f').join('; ') });
		add('home', 1.5, 'sfp_gone', sfpGone);
		add('edge', 3, 'wan_link', wanLinkDown, { dev: wanDev });

		var duringSfp = wanDown.concat(wanLinkDown, gwLoss, farLoss, wanSess, pppEcho).filter(function(e) { return inPeriods(sfpPer, e.ts, 30); });
		add('isp', 3, 'sfp_with_wan', duringSfp);

		Object.keys(downBy).forEach(function(k) {
			var o = downBy[k];
			add(o.side, 3, o.id ? 'outage' : 'wan_down', o.list, { id: o.id, g: o.g });
		});

		var gwOnly = gwLoss.filter(function(e) { return !near(wanDown, e.ts) && !byWanLink(e.ts); });
		/* The gateway's own answers to pings: often limited, while what passes
		 * through it arrives. It counts against the ISP only when a target behind
		 * it suffered in the same reading. behind: yes | no | null = no such target,
		 * or not measured. (d.far: noted by the router, before it: the events) */
		var farBad = by(function(e) { return e.area === 'wan' && e.src !== 'gateway' && (e.type === 'target_degraded' || e.type === 'target_fail') && !isV6(e); });
		var behind = function(e, lag) {
			var f = e.d && e.d.far;
			if (f) return !f.n ? null : f.lost > 0 || (lag && f.lag > 0) ? 'yes' : 'no';
			if (near(farBad.filter(function(x) { return lag || x.d && x.d.loss > 0; }), e.ts, 15)) return 'yes';
			return ctx.far_targets == null ? null : ctx.far_targets > 0 ? 'no' : null;
		};
		var gwSplit = function(list, lag, base, code) {
			add('isp', base, code, list.filter(function(e) { return behind(e, lag) === 'yes'; }));
			gwAlone = gwAlone.concat(list.filter(function(e) { return behind(e, lag) === 'no'; }));
			gwOpen = gwOpen.concat(list.filter(function(e) { return behind(e, lag) === null; }));
		}, gwAlone = [], gwOpen = [];
		var gwLat  = gwOnly.filter(function(e) { return e.d && !(e.d.loss > 0); });
		var gwLost = gwOnly.filter(function(e) { return e.d && e.d.loss > 0; });
		gwSplit(gwLost, false, 2, 'gw_loss');
		/* loss while the line was idle: nothing at home filled it */
		var idleLost = gwLost.filter(function(e) { return behind(e, false) === 'yes'; }).concat(farLoss).filter(function(e) { return e.d && e.d.load && e.d.load.idle; });
		add('info', 0, 'loss_idle', idleLost);
		add('home', 1, 'loss_full', fullLoss, { max: Math.max.apply(null, fullLoss.map(function(e) { return e.d.load.max || 0; }).concat([ 0 ])),
			qdisc: fullLoss.filter(function(e) { return near(qDrops, e.ts, 300); }).length });
		gwSplit(gwLat, true, 0.5, 'gw_latency');
		gwSplit(gwJitter.filter(function(e) { return !near(wanDown, e.ts) && !byWanLink(e.ts); }), true, 0.5, 'gw_jitter');
		add('info', 0, 'gw_alone', gwAlone);
		add('info', 0, 'gw_open', gwOpen);

		var farOnly = farLoss.filter(function(e) { return !near(gwLoss, e.ts) && !near(wanDown, e.ts) && !byWanLink(e.ts); });
		var farHosts = uniq(farOnly, 'src');
		if (farHosts.length >= 2)
			add('isp', 1, 'far_loss', farOnly);
		else
			add('info', 0, 'one_target', farOnly, { host: farHosts[0] });

		add('edge', 1, 'wan_errors', wanErr, { dev: wanDev });

		/* IPv6 broken while IPv4 works: browsers try IPv6 first, so pages hang
		 * for a while before falling back - "the Internet is slow" */
		var v6Total = 0, v6Long = 0;
		/* (one that came with an outage of IPv4 too is not counted, nor its time) */
		var v6Alone = v6Down.filter(function(e) { return !near(wanDown, e.ts, 60) && !byWanLink(e.ts); });
		v6Alone.forEach(function(e) {
			/* still going on, or cut off by a stop of the monitor: until then
			 * (it was "0 s in total") */
			var r = faultEnd(longAgo, longAgo.indexOf(e), function(x) { return x.type === 'v6_down'; }, function(x) { return x.type === 'v6_up'; }, to);
			var d = Math.max(r.ts - e.ts, (r.end && r.end.d && r.end.d.dur) || 0);
			v6Total += d; if (d > v6Long) v6Long = d;
		});
		add('isp', 2, 'v6_down', v6Alone, { total: v6Total, longest: v6Long });
		/* (nor what the WAN port losing its link did to the prefix and the route) */
		v6Pd = v6Pd.filter(function(e) { return !byWanLink(e.ts); });
		add('isp', 1.5, 'v6_prefix', v6Pd, { lost: v6Pd.filter(function(e) { return e.type === 'v6_pd_lost'; }).length,
			changed: v6Pd.filter(function(e) { return e.type === 'v6_pd_change'; }).length });
		add('isp', 1, 'v6_no_ra', v6Route.filter(function(e) { return !byWanLink(e.ts); }));
		add('isp', 1, 'v6_session', v6If.filter(function(e) { return !byWanLink(e.ts) && !near(wanSess, e.ts, 60); }));
		add('isp', 1, 'log_dhcp6', v6Log.filter(function(e) { return !byWanLink(e.ts); }));
		add('isp', 0.5, 'v6_loss', v6Loss.filter(function(e) { return !near(v6Down, e.ts) &&
			/* (lost over IPv4 at that moment too: counted there, not "over IPv6 only") */
			!near(gwLoss.concat(farLoss, wanDown), e.ts) && !byWanLink(e.ts); }));

		/* DNS failing while the line works: the upstream DNS server; during an
		 * outage it is just part of it */
		var dnsFail = by(function(e) { return e.type === 'dns_fail' && !near(anyWan, e.ts, 60) && !inPeriods(downPer, e.ts, 60); });
		var dnsSrv  = by(function(e) { return e.type === 'dns_server_bad' && !near(anyWan, e.ts, 300) && !inPeriods(downPer, e.ts, 300); });
		add('isp', 1.5, 'dns_fail', dnsFail);
		add('isp', 1, 'dns_server', dnsSrv, { servers: uniq(dnsSrv, 'src').join(', ') });

		/* lags only with the link full: own traffic fills a buffer; SQM at home fixes it */
		if (bloats.length) {
			var maxAdd = 0, dirs = {};
			bloats.forEach(function(e) { maxAdd = Math.max(maxAdd, e.d.add || 0); dirs[e.d.dir || 'down'] = true; });
			add('home', 1, 'bufferbloat', bloats, { add: maxAdd, dir: Object.keys(dirs).join('+'),
				lags: by(bloatLag).length });
		}

		/* PPPoE/DHCP session dropped while the cable link stayed up */
		add('isp', 2, 'wan_session', wanSess.filter(function(e) { return !byWanLink(e.ts); }));

		/* what pppd / udhcpc wrote to the system log */
		add('isp', 2, 'log_ppp_echo', pppEcho.filter(function(e) { return !byWanLink(e.ts); }));
		add('isp', 3, 'log_isp_auth', pppIsp.filter(function(e) { return !byWanLink(e.ts); }));
		add('info', 0, 'log_ppp_down', pppDown);
		add('home', 3, 'log_nic', nicHang);

		/* ---- router overloaded at the time of the problems (freezes only: a
		 * channel changed or a decoder switched off then is no problem) */
		var problemsAll = anyWan.concat(stalls, by(function(e) { return e.area === 'ports' && e.lvl !== 'info'; }))
			/* each once: the WAN port listed under Ports is in both lists, and a
			 * link that came back is no second problem */
			.filter(function(e, i, a) { return e.type !== 'log' && !RECOVERY[e.type] && a.indexOf(e) === i; });
		var duringBusy = problemsAll.filter(function(e) { return inPeriods(busy, e.ts, 20); });
		if (duringBusy.length)
			add('home', 2, 'router_busy', duringBusy);
		else
			add('info', 0, 'router_load', by(function(e) { return e.type === 'cpu_high' || e.type === 'mem_low' || e.type === 'conntrack_full' ||
				(e.type === 'log' && e.d && [ 'conntrack_drop', 'oom', 'dns_limit' ].indexOf(e.d.kind) >= 0); }));

		/* ---- IPTV: classify every stall by what happened at the same time */
		/* only an Internet problem that stops traffic (loss, outage, session):
		 * a high ping alone does not stop multicast, and a freeze within 30 s
		 * of one was a "shared cause on the ISP line" */
		/* nor a loss of the one far server that lost anything in the period
		 * (judged "most likely that server" above): a freeze near one of its
		 * losses was put down to the ISP line */
		var oneHost = (farHosts.length === 1) ? farHosts[0] : null;
		var wanHard = anyWan.filter(function(e) {
			if (e.type === 'target_degraded' && e.d && !(e.d.loss > 0)) return false;
			return !(oneHost != null && e.src === oneHost && farOnly.indexOf(e) >= 0);
		});
		/* (one ping per reading: the first one lost is only noted (d.one), the
		 * outage is logged a reading later - too late for the freeze it came with,
		 * "the ISP stopped sending while the Internet was fine") */
		wanHard = wanHard.concat(by(function(e) {
			return e.type === 'target_degraded' && e.d && e.d.one && !loadFull(e) &&
				wanDown.some(function(x) { return x.ts >= e.ts && x.ts - e.ts <= (e.d.read_s || 30) + 15; });
		}));
		/* the WAN's network card vanished: this router's fault (see wanCardGone) */
		var cardGone = by(wanCardGone);
		var withWan = [], withPort = [], withNic = [], withPause = [], withFull = [], withDev = [], withProxy = [], withNoQuery = [], withQSwitch = [], withNoQuerier = [], withNoReport = [], withIspProof = [], withUnsure = [], lonely = [];
		/* the ISP had no report for the channel for longer than it keeps one
		 * (d.rep_ago, d.limit: stream_stall), or a query about it went
		 * unanswered shortly before: the answer did not get from here to the ISP */
		var noAnswer = by(function(e) { return e.type === 'igmp_noanswer'; });
		/* the order of the IGMP messages on the ISP's port proved it (d.who) */
		/* (isp_q / zap_q: its query was answered from here in time) */
		var ispProven = function(s) { return !!(s.d && [ 'isp', 'isp_all', 'isp_q', 'zap_q' ].indexOf(s.d.who) >= 0); };
		var unheard = function(s) {
			if (s.d && (s.d.who === 'q_noans' || s.d.who === 'norep')) return true;
			/* reports went out and the ISP stopped it: not "unheard" */
			if (ispProven(s)) return false;
			/* no home port of this router had the channel any more when it
			 * stopped (d.nohome): nothing reported it, the ISP's stop followed */
			if (s.d && s.d.nohome != null && s.d.up !== 'flowing') return true;
			/* (an older entry with days in it: the reports were not seen, not missing) */
			if (s.d && s.d.limit && s.d.rep_ago != null && s.d.rep_ago > s.d.limit + 5 && s.d.rep_ago <= 2 * s.d.limit + 60) return true;
			return noAnswer.some(function(e) { return e.ts <= s.ts && s.ts - e.ts <= ((e.d && e.d.limit) || 260) &&
				(!e.d || !e.d.grp || !s.d || !s.d.grp || e.d.grp === s.d.grp); });
		};
		var byLink = function(s) { return !!(s.d && (s.d.who === 'link' || s.d.mw === 'link')); };
		/* (as pause frames below: a home port with errors all day took every
		 * freeze over, also those proved on the ISP's port) */
		var wanPort = anyPort.filter(onWan), wanDevErr = iptvDevErr.filter(onWan);
		stalls.forEach(function(s) {
			/* (an error it logs stops no channel whose reports were seen going out) */
			if (near(ispProven(s) ? proxyBad.filter(function(e) { return e.type !== 'log'; }) : proxyBad, s.ts, 60)) withProxy.push(s);
			/* the port towards the ISP had errors or lost its link then (d.who):
			 * the cable. Its ping loss and link drop at that moment are the same
			 * cable - first, or they made the freeze "the ISP line" */
			else if (byLink(s)) withPort.push(s);
			/* (its reports are seen going out before the chip: "proved" says nothing then) */
			else if (near(nicHang, s.ts)) withNic.push(s);
			else if (near(cardGone, s.ts)) withPort.push(s);
			else if (near(wanHard, s.ts) || inPeriods(downPer, s.ts, 30)) withWan.push(s);
			/* (a home port cannot stop a channel on the ISP's port: not when
			 * the order of the messages there proved the ISP. A device that
			 * sends pause frames all day took every freeze over) */
			else if (!ispProven(s) && near(homePause.concat(homeRoom), s.ts)) withPause.push(s);
			else if (!ispProven(s) && near(homeFull, s.ts)) withFull.push(s);
			else if (near(ispProven(s) ? wanPort : anyPort, s.ts)) withPort.push(s);
			else if (near(ispProven(s) ? wanDevErr : iptvDevErr, s.ts)) withDev.push(s);
			/* the ISP lets the membership expire about when the router takes over: just before or after it */
			else if (near(qSwitch, s.ts, 90)) withQSwitch.push(s);
			else if (inPeriods(noQuerier, s.ts, 30)) withNoQuerier.push(s);
			else if (inPeriods(noQuery, s.ts, 30)) withNoQuery.push(s);
			/* it asked, an answer went out, whether that was enough is not known */
			else if (s.d && s.d.who === 'q_unsure') withUnsure.push(s);
			else if (unheard(s)) withNoReport.push(s);
			else if (ispProven(s)) withIspProof.push(s);
			else lonely.push(s);
		});
		/* lonely freezes where the membership was dropped: IGMP timeout */
		var left = lonely.filter(function(s) { return igmpLeft.indexOf(s) >= 0; });
		lonely = lonely.filter(function(s) { return igmpLeft.indexOf(s) < 0; });

		add('info', 0, 'stall_zap', zaps, { total: allStalls.length });
		add('info', 0, 'zap_no_start', noStart);
		add('info', 0, 'stall_decoder', decStalls, { total: allStalls.length,
			devs: uniq(decRestarts.filter(function(r) { return decStalls.some(function(s) { return covers(r, s); }); }), 'src').join(', ') });
		add('info', 0, 'stall_decoder_off', offStalls, { total: allStalls.length,
			devs: uniq(decOffs.filter(function(r) { return offStalls.some(function(s) { return offCovers(r, s, watchAgain, mi); }); }), 'src').join(', ') });
		/* a decoder that restarts by itself: power supply, firmware, overheating */
		var ownRestarts = oneRestart(decRestarts);
		add('home', 1, 'decoder_restarts', ownRestarts, { devs: uniq(ownRestarts, 'src').join(', ') });

		/* the decoders' lease at the operator */
		var dhChange = by(function(e) { return e.type === 'dhcp_ip_change'; });
		/* not the ones without decoder data (d.unk): maybe just switched off overnight */
		var dhBad = by(function(e) { return e.type === 'dhcp_nak' || ((e.type === 'dhcp_expired' || e.type === 'dhcp_late') && !(e.d && e.d.unk)); });
		add('isp', 1.5, 'dhcp_change', dhChange, { devs: uniq(dhChange, 'src').join(', ') });
		add('isp', 1.5, 'dhcp_bad', dhBad, { devs: uniq(dhBad, 'src').join(', ') });
		var proxyStop = proxyBad.filter(function(e) { return e.type !== 'log'; });
		add('home', 3, 'proxy_down', proxyStop, { name: proxyStop[0] && proxyStop[0].d && proxyStop[0].d.name });
		add('home', 1, 'log_proxy', proxyBad.filter(function(e) { return e.type === 'log'; }));
		add('home', 2, 'stall_with_proxy', withProxy, { total: stalls.length });
		add('isp', 2, 'stall_with_wan', withWan, { total: stalls.length });
		/* the ports that had a problem at the time of those freezes, not every
		 * port with a problem somewhere in the period */
		add('home', 2, 'stall_with_port', withPort, { total: stalls.length,
			devs: uniq(anyPort.filter(function(p) { return near(onWan(p) ? withPort : withPort.filter(function(s) { return !ispProven(s); }), p.ts); }), 'src')
				.concat(uniq(cardGone.filter(function(p) { return near(withPort, p.ts); }), 'src'))
				.concat(withPort.map(function(s) { return byLink(s) ? (s.d.link || s.d.mlink) : null; }))
				.filter(function(v, i, a) { return v && a.indexOf(v) === i; }).join(', ') });
		add('home', 2, 'stall_with_nic', withNic, { total: stalls.length });
		add('edge', 1.5, 'stall_with_dev', withDev, { total: stalls.length });
		add('home', 2, 'stall_with_pause', withPause, { total: stalls.length,
			devs: uniq(homePause.concat(homeRoom).filter(function(p) { return near(withPause, p.ts); }), 'src').join(', ') });
		add('home', 1.5, 'stall_port_full', withFull, { total: stalls.length,
			devs: uniq(homeFull.filter(function(p) { return near(withFull, p.ts); }), 'src').join(', ') });
		/* pause frames at other times: context */
		/* (the ports of these, not one whose pauses came at a freeze: "on lan2,
		 * not at a freeze" named the port of the finding above) */
		var quietPause = homePause.filter(function(p) { return !near(withPause, p.ts); });
		add('info', 0, 'port_pause', quietPause, { devs: uniq(quietPause, 'src').join(', ') });
		/* the memberships expired because the operator's queries stopped: not the router's timers */
		add('isp', 3, 'stall_no_query', withNoQuery, { total: stalls.length });
		add('info', 0, 'igmp_noquery', by(function(e) { return e.type === 'igmp_noquery' && !qRouter(e); }).filter(function(e) { return withNoQuery.length === 0; }));
		add('isp', 3, 'stall_querier_switch', withQSwitch, { total: stalls.length });
		add('home', 3, 'stall_no_querier', withNoQuerier, { total: stalls.length });
		add('home', 3, 'stall_no_report', withNoReport, { total: stalls.length });
		var byWho = function(w) { return withIspProof.filter(function(s) { return s.d.who === w; }); };
		add('isp', 3, 'stall_isp_proof', withIspProof.filter(function(s) { return s.d.who === 'isp' || s.d.who === 'isp_all'; }), { total: stalls.length,
			all: byWho('isp_all').length });
		/* (weaker: whether the answer got to the ISP is not seen here) */
		add('isp', 2, 'stall_isp_q', byWho('isp_q'), { total: stalls.length, obs: ctx.obs && ctx.obs.out });
		add('isp', 2.5, 'stall_zap_q', byWho('zap_q'), { total: stalls.length, obs: ctx.obs && ctx.obs.home });
		add('info', 0, 'stall_q_unsure', withUnsure, { total: stalls.length });
		/* the ISP took seconds to start a channel a decoder asked for */
		add('isp', 1, 'join_slow', by(function(e) { return e.type === 'join_slow'; }));
		if (!withNoReport.length)
			add('info', 0, 'igmp_noanswer', noAnswer);
		if (!withQSwitch.length)
			add('info', 0, 'querier_switches', qSwitch);
		/* the operator never asked at all while the freezes went on */
		var iq = ctx.igmpq;
		/* (only for freezes it can explain: not one with a cable, port or proxy fault of its own) */
		if (stalls.length > withPort.length + withNic.length + withPause.length + withFull.length + withDev.length + withProxy.length + withWan.length &&
		    iq && iq.gen === 0 && iq.never)
			findings.push({ side: 'isp', code: 'isp_no_queries', n: 1, last: 0, weight: 2, args: { mins: Math.round((iq.seen_for || 0) / 60) } });

		/* freezes nothing shows a reason for */
		var bare = [], unknown = [];
		var period = periodicity(lonely.concat(left));
		var timer = null;
		if (period) {
			[ [ 'membership', ctx.membership_interval ], [ 'query', ctx.query_interval ] ].forEach(function(x) {
				if (!timer && x[1] > 0 && Math.abs(period - x[1]) <= Math.max(15, x[1] * 0.15)) timer = x;
			});
			/* IGMP timers are minutes: a cycle of more than 15 min that matches
			 * no timer here is not one (random freezes about once an hour were
			 * "a typical IGMP membership timeout", weight 3 for the home side) */
			if (!timer && period > 900) period = null;
		}
		if (period) {
			add('home', timer ? 4 : 3, 'stall_periodic', lonely.concat(left), { period: period, total: stalls.length, timer: timer && timer[0], timer_s: timer && timer[1] });
		}
		else {
			add('home', 3, 'stall_igmp_left', left, { total: stalls.length });
			if (ctx.iptv_direction === 'tx')
				add('home', 1, 'stall_router', lonely, { total: stalls.length });
			else {
				/* "the ISP stopped sending" only where the channel was seen gone on
				 * the uplink; a second router, older events: undetermined */
				var upIs = function(v) { return lonely.filter(function(s) { return ((s.d && s.d.up) || 'unknown') === v; }); };
				var gone = upIs('gone');
				add('home', 1, 'stall_router', upIs('flowing'), { total: stalls.length });
				add('info', 0, 'stall_undetermined', upIs('unknown'), { total: stalls.length });
				/* still subscribed while the data stopped: stronger hint at the ISP */
				var joined = gone.filter(function(s) { return igmpJoined.indexOf(s) >= 0; });
				add('isp', 1.5, 'stall_upstream_joined', joined, { total: stalls.length });
				/* (the channel stopped on the ISP's port, but nothing says why: no
				 * IGMP message was seen. Five of these were "the ISP, medium
				 * confidence") */
				bare = gone.filter(function(s) { return joined.indexOf(s) < 0; });
				add('info', 0, 'stall_upstream', bare, { total: stalls.length });
				unknown = upIs('unknown');
			}
		}

		/* not while the ISP (or another device) is the elected querier, or a
		 * querier the bridge does not elect (0.0.0.0) still asks: then the
		 * router's own one is not needed */
		if (stalls.length && ctx.bridge && ctx.bridge.snooping === '1' && ctx.bridge.querier !== '1' &&
		    ctx.bridge.elected !== 'isp' && ctx.bridge.elected !== 'other' && ctx.bridge.elected !== 'wire')
			findings.push({ side: 'home', code: 'no_querier', n: 1, last: 0, weight: 1, args: { bridge: ctx.bridge.name } });
		if (stalls.length && ctx.igmp && ctx.igmp.dev && ctx.igmp.proxy_seen === false && ctx.iptv_direction !== 'tx')
			findings.push({ side: 'info', code: 'no_proxy', n: 1, last: 0, weight: 0, args: {} });

		/* the second router saw a freeze that this router (nearer the ISP) did not:
		 * the stream got lost between the routers or on the second one */
		var portStalls = by(function(e) { return e.type === 'port_stall'; });
		if (ctx.iptv_on) {
			/* only freezes the second router saw for sure, and only where this
			 * router measured at the time: a decoder (or a TV) switched off or
			 * going to standby behind it, a channel change, its own restart or
			 * settings being saved were "lost between the routers" */
			var remSorted = old1st.filter(function(e) { return !!e.host && e.ts >= from - 3600 && e.ts <= to + 3600; })
				.sort(function(a, b) { return a.ts - b.ts; });
			/* this router saw the stream stop too: a stall at the same moment,
			 * or the end of the stream a bit later - with nobody else watching
			 * the bridge keeps sending until the membership expires (~260 s) */
			var localStop = by(function(e) { return e.type === 'stream_off' || e.type === 'stream_lost' || e.type === 'stream_dip'; });
			var localGaps = by(function(e) { return e.type === 'data_gap'; })
				.map(function(e) { return { from: e.d.from || e.d.to, to: e.d.to }; });
			var remoteCheck = function(s) {
				var host = function(x) { return x.host === s.host; };
				/* what ended it on the second router: resume, lost (no resume) or nothing */
				var end = nextOf(remSorted, s.ts + 1, function(x) { return host(x) && (x.type === 'stream_resume' || x.type === 'stream_lost' ||
					x.type === 'stream_off' || x.type === 'monitor_start' || x.type === 'data_gap'); });
				if (!end || end.type !== 'stream_resume') return false;
				if ((end.d && end.d.igmp === 'zap') || (s.d && s.d.zap)) return false;
				/* its collector just started (Save & Apply, reboot) or its IPTV device vanished */
				if (remSorted.some(function(x) { return host(x) && ((x.type === 'monitor_start' && x.ts <= s.ts && s.ts - x.ts <= 300) ||
					(x.type === 'dev_missing' && Math.abs(x.ts - s.ts) <= 300)); })) return false;
				/* a port of the second router went down at that moment: the device on it went away */
				if (remSorted.some(function(x) { return host(x) && x.area === 'ports' && (x.type === 'link_down' || x.type === 'link_flap') &&
					Math.abs(x.ts - s.ts) <= 30; })) return false;
				if (duringRestart(s) || afterOff(s)) return false;
				/* this router did not measure then: nothing to compare */
				if (inPeriods(localGaps, s.ts, 30)) return false;
				return true;
			};
			var remoteSure = remoteStalls.filter(remoteCheck);
			var onlyThere = remoteSure.filter(function(e) {
				/* (nor what this router stopped passing to the port the second
				 * router is on: counted as that below, not a cable as well) */
				return !near(allStalls, e.ts) && !near(portStalls.filter(function(p) { return !p.d.grp || !e.d.grp || p.d.grp === e.d.grp; }), e.ts, 15) && !localStop.some(function(x) { return x.ts >= e.ts - 30 && x.ts <= e.ts + 300; });
			});
			add('home', 2, 'stall_remote_only', onlyThere, { total: remoteSure.length, hosts: uniq(onlyThere, 'host').join(', ') });
		}
		/* one port lost a channel that kept arriving and kept going to another port */
		add('home', 2, 'port_stall', portStalls, { ports: uniq(portStalls, 'src').join(', ') });
		var outLoss = by(function(e) { return e.type === 'out_loss'; });
		add('home', 2, 'out_loss', outLoss, { ports: uniq(outLoss, 'src').join(', ') });
		add('home', 1, 'peer_lost', peerLost, { hosts: uniq(peerLost, 'src').join(', ') });

		/* ---- path snapshots: the most common hop where the loss started */
		/* the snapshot's own loss: while the line was full it shows the own
		 * traffic's buffer; of the one server that lost anything, with the loss
		 * only at that server, it shows the server. Both counted against the
		 * ISP, next to "the own traffic" and "not your connection" */
		var lossOf = function(t, list) {
			return /^target_/.test(t.d.trig || '') && list.some(function(e) {
				return t.d.after != null ? Math.abs(t.ts - t.d.after - e.ts) <= 2 : e.ts <= t.ts && t.ts - e.ts <= 300;
			});
		};
		var atServer = function(t) {
			var h = t.d.hops || [], z = h[h.length - 1];
			return !t.d.bad_ip || !!(z && z.n === t.d.first_bad);
		};
		var ownFull = by(function(e) { return e.area === 'wan' && (e.type === 'target_degraded' || e.type === 'target_fail') && loadFull(e); });
		traces = traces.filter(function(t) {
			return !lossOf(t, ownFull) && !(oneHost != null && t.src === oneHost && atServer(t) && lossOf(t, farOnly));
		});
		if (traces.length) {
			var hopN = {};
			traces.forEach(function(e) { var k = e.d.first_bad + '|' + (e.d.bad_ip || '?'); hopN[k] = (hopN[k] || 0) + 1; });
			var top = Object.keys(hopN).sort(function(a, b) { return hopN[b] - hopN[a]; })[0].split('|');
			add('isp', 1, +top[0] === 1 ? 'trace_first_hop' : 'trace_hop', traces, { hop: +top[0], ip: top[1], same: hopN[top.join('|')] });
		}

		add(ctx.iptv_direction === 'tx' ? 'info' : 'isp', 0.5, 'stream_dip', dips);
		/* counted on the stream as it arrives, before the router: lost packets are upstream */
		/* (not those of a freeze: a stop shorter than 5 s leaves one step in the
		 * counter of each of its PIDs, a dozen at most. That is the freeze, judged
		 * above - a channel the router let expire was "not your home network" too) */
		/* (d.at: the losses with their own time, else only when they were read) */
		var tsAt = function(e) { return e.d && e.d.at && e.d.at.length ? e.d.at : null; };
		var tsFrom = function(e) { return tsAt(e) ? e.d.at[0] : e.ts - ((e.d && e.d.win) || 0); };
		var tsTo = function(e) { return tsAt(e) ? e.ts + ((e.d && e.d.win) || 0) : e.ts; };
		var tsFree = tsErr.filter(function(e) {
			var n = allStalls.filter(function(s) { return s.ts >= tsFrom(e) - (tsAt(e) ? 3 : 10) && s.ts <= tsTo(e) + 2; }).length;
			return !n || (e.d && (e.d.cc || 0) + (e.d.tei || 0) > 16 * n);
		});
		/* nor those lost on the cable to the ISP: errors or a link drop of that port at the time */
		var upPs = ctx.uplink ? wanPs.concat([ ctx.uplink ]) : wanPs;
		var lineBad = by(function(e) { return upPs.indexOf(e.src) >= 0 && (e.type === 'errors' || e.type === 'link_down' || e.type === 'link_flap' ||
			(e.type === 'drops' && e.d && e.d.buf > 0)); });
		var onLine = function(e) {
			/* the port's counters are read every 10 s or so (d.from: since when they
			 * grew), the link as it happens: with the losses' own time half a minute
			 * around is not needed - a CRC error of 20 s before explained them */
			return byWanLink(e.ts) || lineBad.some(function(b) {
				var a = (b.d && b.d.from) || b.ts, at = tsAt(e);
				if (at) return at.some(function(t) { return t >= a - 3 && t <= b.ts + 3; });
				return a - 15 <= e.ts && b.ts + 15 >= tsFrom(e);
			});
		};
		/* only a pause (q_gap): nothing was lost */
		var isPause = function(e) { return !!(e.d && !e.d.cc && !e.d.tei && e.d.gap); };
		var tsPause = tsFree.filter(function(e) { return isPause(e) && !onLine(e); });
		add(ctx.iptv_direction === 'tx' ? 'info' : 'isp', 1.5, 'ts_errors', tsFree.filter(function(e) { return !isPause(e) && !onLine(e) && e.lvl !== 'info'; }));
		add('info', 0, 'ts_line', tsFree.filter(function(e) { return !isPause(e) && onLine(e); }));
		add('info', 0, 'ts_pause', tsPause, { max: Math.max.apply(null, tsPause.map(function(e) { return e.d.gap; }).concat([ 0 ])) });
		/* measured on the port towards the ISP: what the operator's network delivered */
		add(ctx.iptv_direction === 'tx' ? 'info' : 'isp', 1, 'stream_jitter', jitter, { stalls: jitter.filter(function(e) { return near(allStalls, e.ts, 60); }).length });
		add('isp', 1.5, 'tr290', tr290);

		/* ---- the user's own reports: was anything measured at that moment? */
		var measured = evAll.filter(function(e) { return e.lvl !== 'info' && e.area !== 'user' &&
			/* (of the router: only what a user can notice - it was busy, its network
			 * card hung. "Nothing measured" was said also then) */
			(e.area !== 'system' || e.type === 'cpu_high' || e.type === 'mem_low' || e.type === 'conntrack_full' || e.type === 'log'); });
		var seen = [], unseen = [];
		/* people notice a problem a little after it starts */
		var around = function(list, m) { return list.some(function(e) { return e.ts >= m.ts - 120 && e.ts <= m.ts + 30; }); };
		marks.forEach(function(m) {
			if (around(measured, m)) seen.push(m);
			else unseen.push(m);
		});
		add('info', 0, 'marks_seen', seen, { total: marks.length });
		add('info', 0, 'marks_unseen', unseen, { total: marks.length });

		/* ---- home network */
		add('home', 2, 'port_speed', portSpeed, { devs: uniq(portSpeed, 'src').join(', ') });
		add('home', 2, 'port_duplex', portDuplex, { devs: uniq(portDuplex, 'src').join(', ') });
		add('home', 1.5, 'port_link', portLink.filter(notWan), { devs: uniq(portLink.filter(notWan), 'src').join(', ') });
		/* (also a decoder's port, listed under IPTV, and the second router's port
		 * towards this one: their errors were in no finding, "No problems in this
		 * period") */
		var tvErr = byAll(function(e) { return e.type === 'errors' && notWan(e) && (e.area === 'iptv' || (e.area === 'wan' && e.host)); });
		var homeErr = portErr.filter(function(e) { return notWan(e) && e.type === 'errors'; }).concat(tvErr);
		/* dropped frames are no sign of a bad cable: there was no room for them */
		var homeDrop = portErr.filter(function(e) { return e.type === 'drops'; });
		add('home', 1, 'port_errors', homeErr, { devs: uniq(homeErr, 'src').join(', ') });
		add('home', 1, 'port_drops', homeDrop, { devs: uniq(homeDrop, 'src').join(', ') });
		/* (on the WAN or an IPTV port, not one listed under Ports: a note - the
		 * timeline had the warnings, the answer was "No problems in this period") */
		var lineDrop = byAll(function(e) { return e.type === 'drops' && e.area !== 'ports'; });
		add('info', 0, 'port_drops', lineDrop, { devs: uniq(lineDrop, 'src').join(', ') });
		add('home', 2, 'dev_missing', portMissing, { devs: uniq(portMissing, 'src').join(', ') });

		/* ---- what is not known: the router was off or did not measure */
		var reboots = by(function(e) { return e.type === 'router_reboot'; });
		add('home', 1, 'router_reboot', reboots);
		/* (also one that began before the period: a router off since the evening
		 * before was "not measured: 0") */
		var gapLen = 0, gaps = events.filter(function(e) { return !e.host && !e.m && e.type === 'data_gap' && e.d && e.d.to > from && (e.d.from || e.d.to) < to; });
		/* (with hours chosen: what of it falls into them, as the report's
		 * coverage counts - not by when it began, with its whole length) */
		var gapIn = function(e) {
			var a = Math.max(e.d.from || e.d.to, from), b = Math.min(e.d.to, to);
			return ctx.clip ? ctx.clip(a, b) : Math.max(0, b - a);
		};
		if (ctx.clip) gaps = gaps.filter(function(e) { return gapIn(e) > 0; });
		gaps.forEach(function(e) { gapLen += gapIn(e); });
		add('info', 0, 'not_measured', gaps, { len: gapLen });

		/* ---- verdict */
		var isp = 0, home = 0;
		findings.forEach(function(f) {
			if (f.side === 'isp') isp += f.weight;
			else if (f.side === 'home') home += f.weight;
			else if (f.side === 'edge') { isp += f.weight / 2; home += f.weight / 2; }
		});

		var total = isp + home;
		var verdict = (total === 0) ? (findings.length ? 'minor' : 'none')
			: (isp >= home * 2) ? 'isp'
			: (home >= isp * 2) ? 'home'
			: 'mixed';

		/* How sure: by what kind of evidence there is, not by how often the same
		 * clue came. Four lost pings of the gateway were "high confidence", and so
		 * was 8 against 15 */
		var side = function(s) { return findings.filter(function(f) { return f.weight > 0 && (f.side === s || f.side === 'edge'); }); };
		var won = verdict === 'isp' || verdict === 'home' ? side(verdict) : [];
		var direct = won.some(function(f) { return DIRECT[f.code] || (f.code === 'outage' && f.args.g === 'P'); });
		var kinds = {};
		won.forEach(function(f) { if (KIND[f.code]) kinds[KIND[f.code]] = 1; });
		var confidence = (total >= 8 && (direct || Object.keys(kinds).length >= 2)) ? 'high' : (total >= 3) ? 'medium' : 'low';

		/* of the freezes: shown whose doing, only a clue, nothing */
		var proven = withIspProof.filter(function(s) { return s.d.who === 'isp' || s.d.who === 'isp_all'; }).length + withPort.filter(byLink).length +
			withNoReport.filter(function(s) { return s.d && (s.d.who === 'q_noans' || s.d.who === 'norep'); }).length;
		var open = withUnsure.length + bare.length + unknown.length;

		findings.sort(function(a, b) { return b.weight - a.weight || b.last - a.last; });

		return {
			verdict: verdict,
			confidence: confidence,
			isp: isp,
			home: home,
			stalls: stalls.length,
			proof: { direct: proven, clue: Math.max(0, stalls.length - proven - open), open: open },
			/* the freezes counted (the report adds up their time) */
			counted: stalls,
			zaps: zaps.length,
			decoder_stalls: decStalls.length,
			decoder_off_stalls: offStalls.length,
			marks: marks.length,
			/* (your own reports are no measured problem) */
			problems: evAll.filter(function(e) { return e.lvl !== 'info' && e.type !== 'trace' && e.type !== 'user_mark' && !RECOVERY[e.type]; }).length,
			findings: findings
		};
	},

	sideText: function(side) {
		switch (side) {
		case 'isp':  return _('ISP');
		case 'home': return _('Router / home');
		case 'edge': return _('Line / ONT');
		default:     return _('Note');
		}
	},

	verdictText: function(v) {
		switch (v) {
		case 'isp':   return _('Most likely an ISP problem');
		case 'home':  return _('Most likely on your side (router / home network)');
		case 'mixed': return _('Mixed – problems on both sides');
		case 'minor': return _('Nothing serious found');
		default:      return _('No problems in this period');
		}
	},

	confidenceText: function(c) {
		switch (c) {
		case 'high':   return _('high confidence');
		case 'medium': return _('medium confidence');
		default:       return _('low confidence – little data');
		}
	},

	findingText: function(f) {
		var a = f.args || {};
		switch (f.code) {
		case 'wan_link':        return _('WAN port lost link %d× – cable to the ONT/modem, or the ONT itself (power, fault).').format(f.n);
		case 'wan_down':        return _('Internet completely down %d× while the WAN link stayed up. What caused it is undetermined: the ISP or the router.').format(f.n);
		case 'outage':          return _('Internet completely down %d×. %s (%s)').format(f.n, outage.answer(a), outage.gradeText(a.g));
		case 'gw_loss':         return _('Packet loss already at the ISP gateway (%d×) – problem on the line / ISP access network.').format(f.n);
		case 'gw_alone':        return _('The ISP gateway left some pings unanswered or answered late (%d×) while everything behind it was reached normally – it limits its answers to pings, no traffic was lost.').format(f.n);
		case 'gw_open':         return _('The ISP gateway lost pings or answered late (%d×), but no target behind it was measured then: undetermined whether traffic was lost. Add ping targets behind it.').format(f.n);
		case 'gw_latency':      return _('High latency to the ISP gateway (%d×) – congestion at the ISP (or a busy router).').format(f.n);
		case 'gw_jitter':       return _('High jitter to the ISP gateway (%d×) – unstable line or congestion at the ISP (or a busy router).').format(f.n);
		case 'far_loss':        return _('Loss only beyond the gateway (%d×) – ISP backbone / peering.').format(f.n);
		case 'one_target':      return _('Only %s had loss (%d×) – most likely that server, not your connection.').format(a.host, f.n);
		case 'wan_errors':      return _('Errors on the WAN port (%d×) – cable to the ONT/modem or its port.').format(f.n);
		case 'v6_down':         return _('IPv6 did not work while IPv4 did (%d×, %s in total, longest %s) – browsers try IPv6 first, so pages load slowly or hang. ISP IPv6 (prefix, routing) – ask them to check it, or switch IPv6 off as a workaround.').format(f.n, fmtSec(a.total), fmtSec(a.longest));
		case 'v6_prefix':       return _('IPv6 prefix from the ISP lost %d× / changed %d× – devices at home lose or change their IPv6 addresses, open connections break. ISP DHCPv6 (prefix delegation).').format(a.lost, a.changed);
		case 'v6_no_ra':        return _('No IPv6 router advertisement from the ISP (%d×) – the IPv6 default route vanished. ISP side (less often the router\'s firewall dropping ICMPv6).').format(f.n);
		case 'v6_session':      return _('IPv6 (DHCPv6) session dropped %d× while IPv4 stayed up – ISP DHCPv6.').format(f.n);
		case 'log_dhcp6':       return _('odhcp6c: no answer or no prefix from the ISP\'s DHCPv6 server (%d×).').format(f.n);
		case 'v6_loss':         return _('Packet loss over IPv6 only (%d×) – ISP IPv6 routing.').format(f.n);
		case 'dns_fail':        return _('DNS failed %d× while ping worked – pages do not open although the line is fine. The upstream DNS server (the ISP\'s, or the one set in the router) does not answer: try another one.').format(f.n);
		case 'dns_server':      return _('DNS server %s retried or failed many queries (%d×) – slow or overloaded; consider another server.').format(a.servers, f.n);

		case 'stall_with_wan':  if (f.side === 'info') return _('%d of %d IPTV freezes came during an Internet outage – see its cause.').format(f.n, a.total);
			return _('%d of %d IPTV freezes happened together with Internet problems – shared cause on the ISP line.').format(f.n, a.total);
		case 'stall_with_port': return _('%d of %d IPTV freezes coincided with port problems (%s) – cable or switch at home.').format(f.n, a.total, a.devs);
		case 'stall_with_nic':  return _('%d of %d IPTV freezes came when the router\'s network driver or switch chip hung – the router, not the ISP.').format(f.n, a.total);
		case 'stall_with_pause': return _('%d of %d IPTV freezes came with pause frames or drops for lack of room in the switch on a home port (%s) – that port, its cable or the home network (a device that cannot keep up, or a port flooded with traffic), not the ISP.').format(f.n, a.total, a.devs);
		case 'port_duplex':     return _('Half duplex or a duplex mismatch on %s (%d×) – frames are lost under load: cable, plug or the settings of the device on that port.').format(a.devs, f.n);
		case 'loss_idle':       return _('%d× the pings were lost while the Internet line was almost idle – nothing at home filled it, the loss is on the line or at the ISP.').format(f.n);
		case 'loss_full':       return _('%d× the pings were lost while the Internet line was full (up to %d%% of its speed) – the own traffic filled a buffer (bufferbloat / the home line), not an ISP fault. SQM on the router helps.').format(f.n, a.max) +
			(a.qdisc ? ' ' + _('The router\'s own queue dropped packets at %d of those times.').format(a.qdisc) : '');
		case 'stream_jitter':   return _('High delivery jitter without lost packets (%d×, %d of them near a freeze): the IPTV packets reached the router late and bunched – the operator\'s network delivers unevenly (Delay Factor, MDI).').format(f.n, a.stalls);
		case 'tr290':           return _('Errors in the structure of the IPTV stream itself (%d×: PAT/PMT missing or PCR gaps, TR 101 290) – made where the stream is made, the operator\'s side.').format(f.n);
		case 'stall_port_full': return _('%d of %d IPTV freezes came while a home port was used to its limit (%s) – too little room on that link for TV and the rest (a 100 Mbit/s port, a download at the same time): home network, not the ISP.').format(f.n, a.total, a.devs);
		case 'port_pause':      return _('Pause frames on %s (%d×, not at a freeze) – a device there could not keep up for a moment.').format(a.devs, f.n);
		case 'stall_with_dev':  return _('%d of %d IPTV freezes came with errors on the IPTV device – cable/port on the IPTV path.').format(f.n, a.total);
		case 'stall_periodic':  return a.timer
			? _('IPTV freezes repeat every ~%d s – the same as the bridge\'s IGMP %s interval (%d s): the membership times out. Enable the IGMP querier on the bridge or fix the proxy.').format(a.period, a.timer === 'membership' ? _('membership') : _('query'), a.timer_s)
			: _('IPTV freezes repeat every ~%d s – typical IGMP membership timeout: check the IGMP querier / snooping / proxy on the router.').format(a.period);
		case 'stall_no_query':  return _('%d of %d IPTV freezes happened while the operator sent no IGMP queries – the memberships expire without them: ISP multicast side, not the router.').format(f.n, a.total);
		case 'igmp_noquery':    return _('The operator\'s IGMP queries stopped %d× (see the timeline).').format(f.n);
		case 'stall_querier_switch': return _('%d of %d IPTV freezes came within a minute and a half of the IGMP querier passing from the ISP to the router – the ISP asks irregularly, and during the 255 s hand-over it lets the channel expire. Fix on the router: Settings → IPTV → IGMP querier → Who asks: “Only the router”; also worth reporting to the ISP.').format(f.n, a.total);
		case 'stall_no_querier': return _('%d of %d IPTV freezes happened while nobody sent IGMP queries on the IPTV VLAN – the channels expire. Switch the router\'s querier on: Settings → IPTV → IGMP querier → Who asks.').format(f.n, a.total);
		case 'stall_isp_proof': return _('%d of %d IPTV freezes: the IGMP messages on the ISP\'s port show the decoder kept reporting the channel, nobody left it, and the ISP stopped sending it anyway (%d of them: every channel at once) – ISP multicast side, with evidence.').format(f.n, a.total, a.all || 0);
		case 'stall_isp_q':     return _('%d of %d IPTV freezes: the ISP asked about the channel although nobody here had left it (probably another subscriber did), the answer left the router in time, and the channel stopped anyway – probably the ISP side; whether the answer reached the ISP cannot be seen here.').format(f.n, a.total) + obsNote(a.obs);
		case 'stall_zap_q':     return _('%d of %d IPTV freezes: one decoder left the channel, the ISP asked, another decoder here answered in time that it still watched, and the ISP cut the channel anyway – ISP side.').format(f.n, a.total) + obsNote(a.obs);
		case 'stall_q_unsure':  return _('%d of %d IPTV freezes came right after the ISP asked about the channel; whether it got an answer in time is undetermined – what is missing is in the timeline.').format(f.n, a.total);
		case 'join_slow':       return _('The ISP took over 3 s to start a channel a decoder asked for (%d×) – slow multicast start on the operator side.').format(f.n);
		case 'stall_no_report': return _('%d of %d IPTV freezes: the ISP had not received an IGMP report for the channel for longer than it keeps one, or its query shortly before went unanswered – it stopped the channel because no answer came from here. The router (query not passed to the decoder, report not passed to the ISP) or the decoder, not the ISP\'s network; compare with the decoder connected straight to the ISP\'s line.').format(f.n, a.total);
		case 'igmp_noanswer':   return _('%d× an IGMP query of the operator got no answer from here while the channel was playing (no freeze followed) – see the timeline.').format(f.n);
		case 'querier_switches': return _('The IGMP querier passed from the ISP to the router %d× – the ISP\'s queries paused for over 4 minutes (no freeze at those moments).').format(f.n);
		case 'isp_no_queries':  return _('No IGMP query from the operator was seen in %d min although IPTV freezes occurred – the ISP side does not keep the memberships alive (check that the capture port faces the ISP).').format(a.mins);
		case 'stall_igmp_left': return _('%d of %d IPTV freezes started when the IGMP membership was dropped, then the decoder joined again – IGMP timeout on the router/switch (querier, snooping, proxy).').format(f.n, a.total);
		case 'stall_upstream_joined': return _('%d of %d IPTV freezes: the router stayed subscribed to the channel but the ISP stopped sending – ISP multicast side.').format(f.n, a.total);
		case 'stall_undetermined': return _('%d of %d IPTV freezes: undetermined whether the ISP stopped sending – the channel on the uplink could not be checked (a second router, or an event from an older version). Not counted against the ISP.').format(f.n, a.total);
		case 'stall_zap':       return _('%d IPTV interruptions were channel changes – ignored.').format(f.n);
		case 'zap_no_start':    return _('%d× the channel switched to did not start in time after a channel change – not in the subscription, or the ISP does not send it. Not a freeze of a channel being watched.').format(f.n);
		case 'stall_with_proxy': return _('%d of %d IPTV freezes happened when the multicast proxy stopped, restarted or logged an error.').format(f.n, a.total);
		case 'proxy_down':      return _('Multicast proxy %s stopped or restarted (%d×) – router: check its configuration and the system log.').format(a.name || '', f.n);
		case 'no_proxy':        return _('No multicast proxy (igmpproxy / mcproxy) is running – fine if the IPTV VLAN is bridged, otherwise IPTV cannot work reliably.');
		case 'wan_session':     if (f.side === 'info') return _('WAN session dropped/restarted %d× during an Internet outage – see its cause.').format(f.n);
			return _('WAN session dropped/restarted %d× (PPPoE/DHCP) while the cable link stayed up – ISP side (authentication, BRAS, DHCP server).').format(f.n);
		case 'log_ppp_echo':    return _('pppd: the ISP stopped answering LCP echo requests (%d×) – line or ISP access network.').format(f.n);
		case 'log_isp_auth':    if (f.side === 'info') return _('pppd/udhcpc: no answer or a refused login during an Internet outage (%d×) – see its cause.').format(f.n);
			return _('pppd/udhcpc: no PPPoE access server, failed authentication or no DHCP lease (%d×) – ISP side.').format(f.n);
		case 'log_ppp_down':    return _('pppd: connection terminated %d× (see the timeline for the reason).').format(f.n);
		case 'log_proxy':       return _('The multicast proxy logged errors (%d×) – check its configuration (upstream / downstream interfaces).').format(f.n);
		case 'log_nic':         return _('Network driver / switch chip hung (%d×, kernel "transmit timed out") – router hardware or driver.').format(f.n);
		case 'router_busy':     return _('%d problems happened while the router was overloaded (CPU / RAM / connection table) – the router itself may be dropping packets.').format(f.n);
		case 'sfp_los':         return _('No light came from the line (SFP RX at the noise floor, %d×) – the fibre is broken or unplugged, a connector is dirty or loose, or the ISP\'s equipment is down. Hard evidence of a fault in the line, not in the router: clean and re-seat the connector first, then show this to the ISP.').format(f.n);
		case 'sfp_drop':        return _('The received optical power fell %d× (by up to %s dB, down to %s dBm) – a fault in the line: fibre bent or damaged, a dirty or loose connector, a splitter or the ISP\'s side. Hard evidence, no ping can show it.').format(f.n, dec(a.fall), a.rx != null ? dec(a.rx) : '?');
		case 'sfp_with_wan':    return _('%d Internet problems happened while the optical signal was weak or gone – they have the same cause, in the line.').format(f.n);
		case 'sfp_alarm':       return _('The SFP module raised an alarm (%d×: %s) – overheating, laser current or voltage; the module may be failing.').format(f.n, a.flags);
		case 'sfp_gone':        return _('The SFP module stopped answering %d× – taken out, or it hung (power, a faulty module).').format(f.n);
		case 'router_load':     return _('The router was overloaded %d× (no problems at those moments).').format(f.n);
		case 'marks_seen':      return _('%d of %d of your reports match a measured problem.').format(f.n, a.total);
		case 'marks_unseen':    return _('%d of %d of your reports have nothing measured around them – the problem is not visible on this router: check the IPTV device setting, or the cause is the decoder, the TV or Wi-Fi. With a bridged IPTV VLAN, a channel the router stops passing to one port only (another decoder keeps it) is seen only with the isp-tester-tsmon package.').format(f.n, a.total);
		case 'bufferbloat':     return _('Bufferbloat %d×: the ping went up by as much as %d ms only while the link was full (%s) – your own traffic fills a buffer in the modem or at the ISP. Not an outage and not the ISP\'s fault: SQM (luci-app-sqm, cake) set a bit below the line speed fixes it.').format(f.n, a.add,
			a.dir === 'up' ? _('upload') : a.dir === 'down' ? _('download') : _('download and upload')) +
			(a.lags ? ' ' + _('%d high-ping warnings at those times are not counted against the ISP.').format(a.lags) : '');
		case 'stall_decoder':   return _('%d of %d IPTV freezes happened while a decoder (%s) restarted – the decoder, not a lost stream; not counted against the ISP.').format(f.n, a.total, a.devs);
		case 'stall_decoder_off': return _('%d of %d IPTV freezes came when the only decoder watching (%s) was switched off – the end of watching, not a lost stream; not counted against the ISP.').format(f.n, a.total, a.devs);
		case 'decoder_restarts': return _('Decoder %s restarted %d× – power supply, firmware update or overheating (or someone switched it off and on).').format(a.devs, f.n);
		case 'dhcp_change':     return _('The operator gave decoder %s a different address %d× – each change interrupts the picture; the operator\'s DHCP (address pool, lease).').format(a.devs, f.n);
		case 'dhcp_bad':        return _('Decoder %s: lease refused or not renewed in time (%d×) – the operator\'s DHCP server.').format(a.devs, f.n);
		case 'trace_hop':       return _('Path snapshots (%d): the loss started at hop %d (%s) and carried on to the destination (%d× there) – inside the ISP\'s network or beyond; the hops before it were fine. Show this to the ISP.').format(f.n, a.hop, a.ip, a.same);
		case 'trace_first_hop': return _('Path snapshots (%d): the loss started already at the first hop (%s) – the access line or the ISP\'s first router.').format(f.n, a.ip);
		case 'stall_router':    return _('%d of %d IPTV freezes: the router stopped sending to the decoder while everything else was fine – IGMP snooping/querier on the router.').format(f.n, a.total);
		case 'stall_upstream':  return _('%d of %d IPTV freezes: the channel stopped arriving from the ISP, but nothing shows why (no IGMP messages were seen): undetermined, held against nobody.').format(f.n, a.total);
		case 'no_querier':      return _('IGMP snooping is on but the querier is off on %s – streams can time out on the switch.').format(a.bridge);
		case 'stream_dip':      return _('IPTV bitrate dropped sharply %d× – unstable stream from the ISP.').format(f.n);
		case 'stall_remote_only': return _('%d of %d IPTV freezes seen by %s did not happen here – the stream is lost between the routers (cable, the second router, its Wi-Fi or switch), not at the ISP.').format(f.n, a.total, a.hosts);
		case 'out_loss':        return _('%d× TV packets came in whole from the ISP and were missing in what the router sent to a port (%s) – lost inside the router: the bridge, a full queue or the processor. Not the ISP.').format(f.n, a.ports);
		case 'port_stall':      return _('%d× the router stopped passing a channel to one port (%s) while the channel kept arriving and another port got it – IGMP snooping on the router, typically report suppression between two IGMPv2 decoders. Fix: Settings → IPTV → “Always feed TV to this port” for that port. Not the ISP.').format(f.n, a.ports);
		case 'peer_lost':       return _('Router %s stopped reporting %d× – switched off, rebooted or the cable between the routers.').format(a.hosts, f.n);
		case 'ts_errors':       return _('Lost packets were counted in the IPTV stream (%d×) – the picture glitches come with the stream itself: ISP IPTV/multicast side, not your home network.').format(f.n);
		case 'ts_line':         return _('Lost packets in the IPTV stream %d× while the port towards the ISP had errors or lost its link – that cable, its plug or the port, not the ISP\'s IPTV service.').format(f.n);
		case 'ts_pause':        return _('The IPTV stream paused %d× (for up to %d ms) without losing a packet – possibly a short freeze. Not counted against the ISP.').format(f.n, a.max);
		case 'port_speed':      return _('Link renegotiated to a lower speed (%s, %d×) – damaged cable or connector (e.g. only 2 pairs working).').format(a.devs, f.n);
		case 'port_link':       return _('Link drops on %s (%d×) – cable, connector, power of the connected device, or switch.').format(a.devs, f.n);
		case 'port_errors':     return _('Errors on %s (%d×) – cable or connector.').format(a.devs, f.n);
		case 'port_drops':      return _('Frames dropped on %s (%d×) – more traffic than the port or the router could take at that moment, not the cable.').format(a.devs, f.n);
		case 'dev_missing':     return _('Network device %s disappeared (%d×) – driver, configuration or reboot.').format(a.devs, f.n);
		case 'router_reboot':   return _('The router restarted %d× – a power cut, a crash or on purpose. Problems at those moments are not the ISP\'s.').format(f.n);
		case 'not_measured':    return _('Not measured for %s in this period (%d×: router off, monitoring off) – nothing is known about that time.').format(fmtSec(a.len), f.n);

		default:                return f.code;
		}
	}
});
