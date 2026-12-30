'use strict';

/* luci-app-isp-tester: second router (see ../collector.uc); init(ctx) gives it
 * cfg, hostname, started(), maint_on(), maint_until(), store_event, save_events, emit, events(),
 * clock_check(), isp_side(dev, area) */

import * as uloop from 'uloop';
import * as fs from 'fs';
import { VARDIR, LEVEL, now, write_atomic, worst, absf, cut_text, valid_ip } from './common.uc';
import { versions } from './sysinfo.uc';
import { clk_fields } from './clock.uc';
import { sb_peer } from './standby.uc';

let C = null;

function peer_init(ctx) { C = ctx; }

/* --------------------------------------------------------- second router */

/*
 * Two routers, one timeline: the router behind the main one (role "send")
 * sends every event it logs to the main router (role "receive"), which puts
 * them on its own timeline marked with the sender's host name, so a decoder
 * or phone behind the second router shows up in one view.
 *
 * UDP, one JSON message per datagram, signed with HMAC-SHA256 of a shared
 * key (wire format: 64 hex characters of the MAC, then the JSON):
 *   sender -> receiver { v, h: host, ep: start time of the sender, now, iv,
 *                        lo: lowest sequence number still kept,
 *                        ev: [ { q: sequence number, e: event } ], hb: status }
 *   receiver -> sender { v, ack: highest sequence number stored, ep, to, now }
 * Unacknowledged events are sent again every interval, so a short outage of
 * the receiver (or of the cable between the routers) loses nothing; the
 * receiver drops what it has already stored (q <= last) and takes the events
 * only in order (q = last + 1): when the first of several datagrams of one
 * send is lost and a later one arrives, its events wait for the resend
 * instead of moving `last` past the lost ones (the ack would then tell the
 * sender to forget them). Events the sender itself had to drop (full outbox)
 * are skipped by `lo`. Every interval the
 * sender also sends a short status (heartbeat), so the receiver notices when
 * the second router stops reporting. Clocks: when the sender's clock is off
 * by more than 5 s, the receiver moves the events to its own time.
 */
const PEER_VER = 1;
const PEER_MAXPKT = 1350;       /* bytes of one datagram, below the usual MTU */
const PEER_OUTBOX = 300;        /* events kept for sending */
const PEER_HBMAX = 1200;        /* bytes of the status */

let peer = { sk: null, socket: null, h: null, err: null, ipad: null, opad: null, bad: 0, bad_addr: null, bad_ts: null,
	/* sender */ out: [], seq: 0, ep: 0, dropped: 0, last_send: 0, last_ack: null, send_err: null, kick: null,
	/* receiver */ peers: {} };
let peer_flush_fn = null;       /* set once uloop runs (see peer_start) */
let digest = null;

function unhex(h) {
	let out = '';
	for (let i = 0; i + 1 < length(h); i += 2) out += chr(hex(substr(h, i, 2)));
	return out;
}

/* HMAC-SHA256 (RFC 2104); the module returns hex, the inner hash is used raw */
function hmac_init(key) {
	try { digest ??= require('digest'); } catch (e) { return false; }
	if (length(key) > 64) key = unhex(digest.sha256(key));
	let ip = '', op = '';
	for (let i = 0; i < 64; i++) {
		let c = (i < length(key)) ? ord(key, i) : 0;
		ip += chr(c ^ 0x36);
		op += chr(c ^ 0x5c);
	}
	peer.ipad = ip;
	peer.opad = op;
	return true;
}

function hmac(msg) {
	return digest.sha256(peer.opad + unhex(digest.sha256(peer.ipad + msg)));
}

/* sender: what the main router has not confirmed yet, kept over a restart of
 * the collector (Save & Apply): the events of a main router's absence were
 * lost with it, though "events that cannot be delivered are sent again" */
const OUTBOX = `${VARDIR}/peer.out`;
function peer_out_save() {
	if (C.cfg.peer.role == 'send' && length(peer.out)) write_atomic(OUTBOX, sprintf('%J', map(peer.out, (x) => x.e)));
}
function peer_out_load() {
	let j;
	try { j = json(fs.readfile(OUTBOX) || 'null'); } catch (e) { j = null; }
	fs.unlink(OUTBOX);
	if (C.cfg.peer.role != 'send' || type(j) != 'array') return;
	let evs = C.events ? C.events() : [];
	for (let e in slice(j, -PEER_OUTBOX))
		if (type(e?.ts) == 'int' && type(e.type) == 'string') {
			/* the timeline's own entry: its times are put right when the clock is
			 * set (the monitor restarted at boot, before NTP), a copy kept the
			 * wrong ones */
			for (let i = length(evs) - 1; i >= 0 && evs[i].ts >= e.ts; i--) {
				let x = evs[i];
				if (!x.host && x.ts == e.ts && x.type == e.type && x.src == e.src) { e = x; break; }
			}
			push(peer.out, { q: ++peer.seq, e });
		}
}

/* sender: an own event goes into the outbox, sent within a moment */
function peer_queue(e) {
	if (C.cfg.peer.role != 'send' || C.cfg.peer.err || e.host) return;
	push(peer.out, { q: ++peer.seq, e });
	if (length(peer.out) > PEER_OUTBOX) {
		peer.dropped += length(peer.out) - PEER_OUTBOX;
		peer.out = slice(peer.out, length(peer.out) - PEER_OUTBOX);
	}
	if (peer_flush_fn && !peer.kick)
		peer.kick = uloop.timer(300, () => { peer.kick = null; peer_flush_fn(null); });
}

/* sender: an entry sent already has changed (link_standby): sent once more,
 * at most one copy of it waiting. One that is waiting may be on its way as it
 * stood before: then again once that is confirmed (peer_acked) */
function peer_update(e) {
	for (let x in peer.out) if (x.e === e) { x.again = true; return; }
	peer_queue(e);
}

function peer_pack(o) {
	let j = sprintf('%J', o);
	return hmac(j) + j;
}

/* null unless signed with our key */
function peer_unpack(data) {
	if (type(data) != 'string' || length(data) < 66) return null;
	let j = substr(data, 64);
	if (hmac(j) != substr(data, 0, 64)) return null;
	let o;
	try { o = json(j); } catch (e) { return null; }
	return (type(o) == 'object' && o.v == PEER_VER) ? o : null;
}

/* an event small enough for one datagram (traceroute hops are cut) */
function peer_fit(x) {
	/* (the clock-fix field list _fix, set shortly after boot, goes along: it
	 * tells the receiver which times are of the clock not set yet) */
	let fits = (e) => length(sprintf('%J', { q: x.q, e })) <= PEER_MAXPKT - 250;
	if (fits(x.e)) return x;
	/* a freeze: its slice of the IGMP journal is cut first, from the ends -
	 * the verdict and the times stay */
	if (type(x.e.d?.jr) == 'array') {
		let jr = sort([ ...x.e.d.jr ], (a, b) => absf(a?.[0] ?? 0) - absf(b?.[0] ?? 0));
		while (length(jr)) {
			pop(jr);
			let e = { ...x.e, d: { ...x.e.d, jr: sort([ ...jr ], (a, b) => (a?.[0] ?? 0) - (b?.[0] ?? 0)) } };
			if (!length(jr)) delete e.d.jr;
			if (fits(e)) return { q: x.q, e };
		}
	}
	let d = {};
	for (let k, v in x.e.d) {
		if (k == 'jr') continue;
		/* (the times of the verdict: a few numbers) */
		if (k == 'ev' && type(v) == 'object' && length(sprintf('%J', v)) < 200) { d[k] = v; continue; }
		if (type(v) == 'string') d[k] = cut_text(v, 120);
		else if (type(v) == 'array') d[k] = slice(v, 0, 8);
		else if (type(v) != 'object') d[k] = v;
	}
	let e = { ...x.e, d };
	if (length(sprintf('%J', e)) > PEER_MAXPKT - 250) e.d = { cut: true };
	return { q: x.q, e };
}

/* sender: everything not acknowledged yet (and the status, once per tick) */
function peer_flush(hb) {
	if (!peer.sk || C.cfg.peer.role != 'send') return;
	let dst = { address: C.cfg.peer.host, port: C.cfg.peer.port };
	let base = { v: PEER_VER, h: C.hostname, ep: peer.ep, now: now(), iv: C.cfg.interval,
		lo: length(peer.out) ? peer.out[0].q : peer.seq + 1 };
	let i = 0, pkts = 0;
	while (pkts < 8) {
		let o = { ...base, ev: [] };
		if (hb && pkts == 0) o.hb = hb;
		/* the size is added up per event (its JSON plus ", ") instead of
		 * printing the whole packet again after each one */
		let size = length(sprintf('%J', o));
		while (i < length(peer.out)) {
			let x = peer_fit({ q: peer.out[i].q, e: peer.out[i].e }), xl = length(sprintf('%J', x)) + 2;
			/* the first event always goes in - but not into the packet with the
			 * status: status (up to 1200 bytes) plus an event (up to 1100) made
			 * a datagram of twice the MTU, fragmented, and lost whole when one
			 * fragment was lost; the event waits for the next packet */
			if ((length(o.ev) || o.hb) && size + xl > PEER_MAXPKT) break;
			push(o.ev, x);
			size += xl;
			i++;
		}
		if (!length(o.ev) && !o.hb) break;
		if (peer.sk.send(peer_pack(o), 0, dst) == null) peer.send_err = now();
		pkts++;
		if (i >= length(peer.out)) break;
	}
	peer.last_send = now();
}

/* sender: the receiver stored everything up to o.ack */
function peer_acked(o) {
	if (o.ep != peer.ep || o.to != C.hostname) return;
	let q = int(o.ack);
	let again = filter(peer.out, (x) => x.q <= q && x.again);
	peer.out = filter(peer.out, (x) => x.q > q);
	for (let x in again) peer_queue(x.e);
	peer.last_ack = now();
	peer.send_err = null;
}

/* receiver: what the sender reports about itself, size-limited */
function peer_hb_clean(hb) {
	if (type(hb) != 'object' || length(sprintf('%J', hb)) > PEER_HBMAX) return null;
	return { ...hb, lvl: (LEVEL[hb.lvl] != null) ? hb.lvl : 'unknown' };
}

/*
 * Receiver: the times of an event noted by the sender's clock, which is `off`
 * s behind. Not all of them always: after a boot without a clock the event
 * lists those of this run (_fix); the last sign of life before the restart
 * and the start of the gap were noted with the right clock. Only ts was moved
 * (and always): the gap of a restart was hours away from the restart, and
 * "up since" and the span in its text kept the wrong clock.
 */
const PEER_TIMES = { data_gap: [ 'ts', 'd.from', 'd.to', 'd.boot' ], router_reboot: [ 'ts', 'd.boot', 'd.last' ],
	/* (d.boot: only a gap over a restart has it) */
	collector_restart: [ 'ts', 'd.last' ], igmp_noquery: [ 'ts', 'd.since' ], dhcp_expired: [ 'ts', 'd.last' ] };

function peer_times(typ, d, fix) {
	if (type(fix) == 'array') return filter(fix, (k) => type(k) == 'string' && (k == 'ts' || match(k, /^d\.[a-z_]+$/)));
	return PEER_TIMES[typ] ?? clk_fields(typ, d);
}

function peer_move(e, ks, by) {
	for (let k in ks) {
		if (k == 'ts') { e.ts += by; continue; }
		let f = substr(k, 2), v = e.d[f];
		if (type(v) == 'int') e.d[f] = v + by;
		else if (type(v) == 'array') e.d[f] = map(v, (x) => (type(x) == 'int') ? x + by : x);
	}
	if (e.type == 'data_gap' && type(e.d.from) == 'int' && type(e.d.to) == 'int') e.d.len = max(0, e.d.to - e.d.from);
}

/* receiver: an event as received, made safe to store */
function peer_event(x, host, off) {
	if (type(x) != 'object') return null;
	let lvl = `${x.lvl}`, area = `${x.area}`, typ = `${x.type}`;
	/* (types with a digit too: v6_down, v6_pd_lost, tr290 of the second router
	 * were thrown away without a word) */
	if (LEVEL[lvl] == null || !match(area, /^[a-z]{1,12}$/) || !match(typ, /^[a-z][a-z0-9_]{0,31}$/)) return null;
	let d = (type(x.d) == 'object' && length(sprintf('%J', x.d)) <= PEER_MAXPKT) ? x.d : {};
	let e = { ts: int(+x.ts || now()), lvl, area, src: cut_text(x.src, 64), type: typ, d, host };
	if (off) { peer_move(e, peer_times(typ, d, x._fix), off); e.skew = off; }
	/* logged during maintenance on the second router */
	if (x.m) e.m = 1;
	return e;
}

/* written on a change of what a restart needs (epoch, last stored event,
 * online), else at most every 20 s for "seen" - not on every datagram, of
 * which there are several per tick */
let peer_saved = { key: null, ts: 0 };

function peer_save(force) {
	let o = {};
	for (let n, p in peer.peers) o[n] = { ep: p.ep, last: p.last, seen: p.seen, lost_at: p.lost_at, online: p.online, iv: p.iv, maint: p.maint };
	let key = join(',', map(sort(keys(o)), (n) => `${n}:${o[n].ep}:${o[n].last}:${o[n].online}`)), t = now();
	if (!force && key == peer_saved.key && t - peer_saved.ts < 20 && t >= peer_saved.ts) return;
	peer_saved = { key, ts: t };
	write_atomic(`${VARDIR}/peers.json`, sprintf('%J', o));
}

function peer_load() {
	let j;
	try { j = json(fs.readfile(`${VARDIR}/peers.json`) || '{}'); } catch (e) { j = null; }
	for (let n, p in (type(j) == 'object' ? j : {}))
		if (type(p) == 'object')
			peer.peers[n] = { name: n, ep: int(p.ep ?? 0), last: int(p.last ?? 0), seen: p.seen ?? 0,
				lost_at: p.lost_at, online: !!p.online, hb: null,
				/* silent because of its maintenance: no warning after a restart here */
				maint: (type(p.maint) == 'int') ? p.maint : null,
				/* how often it reports: not known until its next message, one
				 * that reports every minute was "lost" after a restart here */
				iv: (type(p.iv) == 'int' && p.iv > 0) ? p.iv : null };
}

/* receiver: one datagram from the second router */
/*
 * The DHCP of a decoder behind the second router passes the main router too:
 * both logged the same lease, expiry or new address within seconds, and the
 * timeline showed each one twice. The second router's copy of an entry this
 * router already has (same type, device, address, <= 15 s apart) is dropped.
 */
const SAME_S = 2;            /* s the clocks of two routers with NTP may differ, and the way between them */
/* the same packets of the same channel lost at the same time (each router
 * reads its counters once an interval): x here, e on the second router */
function same_loss(e, x) {
	if (x.type != 'ts_errors' || e.type != 'ts_errors' || x.d?.grp == null || x.d.grp != e.d?.grp ||
	    absf(x.ts - e.ts) > max(10, C.cfg.interval ?? 10) + 2) return false;
	/* when both know it: by the time and the numbers. The sums alone were alike for
	 * two losses that had nothing to do with each other (4 bit counters: 21 lost
	 * is 5) - or unlike for one */
	if (length(x.d.at) && length(e.d.at)) {
		if (x.d.rtp > 0 && e.d.rtp > 0) return x.d.sn === e.d.sn && x.d.rtp == e.d.rtp;
		if (!length(filter(x.d.at, (p) => length(filter(e.d.at, (q) => absf(p - q) <= SAME_S)) > 0))) return false;
	}
	let a = (x.d.lost ?? 0) + (x.d.tei ?? 0), b = (e.d.lost ?? 0) + (e.d.tei ?? 0);
	/* (much more of it there: lost on the way between them, two faults) */
	return absf(a - b) <= max(2, (a > b ? a : b) / 2);
}

function both_saw(own, host, lvl) {
	own.d = { ...own.d, both: host };
	own.lvl = worst(own.lvl, lvl);
}

function peer_dup(e) {
	if (e.type == 'ts_errors' && C.events) {
		let evs = C.events();
		for (let i = length(evs) - 1; i >= 0 && evs[i].ts >= e.ts - 60; i--)
			if (!evs[i].host && !evs[i].d?.both && same_loss(e, evs[i])) { both_saw(evs[i], e.host, e.lvl); C.save_events(); return true; }
		return false;
	}
	if (!match(e.type, /^dhcp_/) || !C.events) return false;
	let evs = C.events();
	for (let i = length(evs) - 1; i >= 0; i--) {
		let x = evs[i];
		if (x.ts < e.ts - 15) break;
		if (!x.host && x.type == e.type && (x.d?.mac ?? x.src) == (e.d?.mac ?? e.src) && x.d?.ip == e.d?.ip && x.ts <= e.ts + 15) return true;
	}
	return false;
}

/*
 * Receiver: a decoder behind the second router switched off or fetching its
 * guide in standby. The second router's switch passes the decoder's IGMP
 * leave port to port, so it sees only the stream stop: "IPTV STREAM STOPPED"
 * (err) and "did not come back within 1 min" every time, and its status red
 * for a minute and yellow for the next 15 - on the main router's samples as
 * peer:fail / peer:warn. This router sees the leave (and the standby
 * fetches): a stop of the second router at a moment this router logged
 * the decoder switching off (+-10 s) or within a standby fetch is marked
 * (d.main: 'off' / 'svc') and taken as info, not a fault.
 */
const PEER_EXPLAIN = { stream_stall: true, stream_lost: true };

/* when the stream stopped on the second router (lost: dur after the stop) */
function peer_stop_ts(e) {
	return (e.type == 'stream_lost') ? e.ts - int(e.d?.dur ?? 0) : e.ts;
}

/* why the stream stopped at ts, as this router saw it: 'off', 'svc' or null */
function local_end(ts, x) {
	if (x.host || x.area != 'iptv' || x.type != 'stream_off' || x.d?.uplink) return null;
	if (x.d?.svc) return (ts >= x.ts - int(x.d.dur ?? 0) - 15 && ts <= x.ts + 15) ? 'svc' : null;
	return (ts >= x.ts - 10 && ts <= x.ts + 10) ? 'off' : null;
}

function peer_mark(e, why) {
	e.d = { ...e.d, main: why };
	e.lvl = 'info';
	let p = peer.peers[e.host];
	if (p) p.expl_until = now() + (C.cfg.warn_window ?? 900) + 60;
}

/*
 * This router (the main one) restarted: the second router behind it lost its
 * uplink, the stream, and after the start the channel stayed away for a few
 * minutes more (the bridge's multicast table starts empty; the channel is
 * sent again only when the decoder reports, at the next query). Its freezes
 * then were "the operator stopped sending: undetermined" and its uplink
 * "link DOWN" (err) - the main router's restart, not a fault.
 */
const REBOOT_EXPLAIN = { stream_stall: true, stream_lost: true, link_down: true, link_flap: true, link_up: true };

function reboot_explain(e) {
	if (!REBOOT_EXPLAIN[e.type] || e.d?.main || !C.own_restart) return false;
	/* (a port of the second router: only what went with its link towards here
	 * cannot be told apart from its other ports; every port event of it in
	 * that time is taken - its decoder's port does not go down with us) */
	if (e.area != 'iptv' && !(e.area == 'ports' || e.area == 'wan')) return false;
	if (!C.own_restart(peer_stop_ts(e))) return false;
	peer_mark(e, 'reboot');
	return true;
}

/*
 * A freeze of the second router that this router saw too (its own stall in
 * the same seconds, not a channel change): the second router cannot tell
 * whose it was ("czy operator przestał nadawać: nieustalone" - its uplink
 * is this router); this one judged it at the ISP's port. Its verdict is
 * copied over (d.mw = who, d.mup = uplink), the event stays a fault.
 */
function same_stall(e, x) {
	return x.type == 'stream_stall' && !x.host && !x.d?.zap && absf(x.ts - e.ts) <= 5 &&
		(e.d?.grp == null || x.d?.grp == null || e.d.grp == x.d.grp);
}

function peer_verdict(e, x) {
	if (e.d?.mw != null || e.d?.mup != null) return false;
	/* (with the port and what it was: without them a full buffer of this
	 * router's port was "cable or plug" on the second router's entry) */
	e.d = { ...e.d, ...(x.d?.who ? { mw: x.d.who } : {}), ...(x.d?.miss ? { mmiss: x.d.miss } : {}), ...(x.d?.up ? { mup: x.d.up } : {}),
		...(x.d?.who == 'link' ? { mlink: x.d.link, mlink_why: x.d.link_why } : {}) };
	return true;
}

/* this router judged its freeze again (the answer came into the journal later) */
function peer_rejudged(e) {
	if (C.cfg.peer?.role != 'receive' || !C.events) return;
	for (let x in C.events()) {
		if (!x.host || x.type != 'stream_stall' || x.d?.mw == null || x.d.mw == 'link' || !same_stall(x, e)) continue;
		delete x.d.mw; delete x.d.mup; delete x.d.mmiss;
		peer_verdict(x, e);
	}
}

/* an event just received: explained by what this router logged already? */
function peer_explain(e) {
	if (reboot_explain(e)) return true;
	/* the channel was changed: the second router often sees no IGMP and does
	 * not know, its bitrate dropped to that of the new channel */
	if (e.type == 'stream_dip' && e.area == 'iptv' && !e.d?.main) {
		let z = C.chan_changed ? C.chan_changed() : null;
		if (z == null || e.ts < z - 15 || e.ts > z + 45) return false;
		peer_mark(e, 'zap');
		return true;
	}
	if (!PEER_EXPLAIN[e.type] || e.area != 'iptv' || e.d?.main || !C.events) return false;
	let ts = peer_stop_ts(e), evs = C.events();
	for (let i = length(evs) - 1; i >= 0; i--) {
		let x = evs[i];
		if (x.ts < ts - 15) break;
		let why = local_end(ts, x);
		if (why) { peer_mark(e, why); return true; }
	}
	if (e.type == 'stream_stall' && !e.d?.zap)
		for (let i = length(evs) - 1; i >= 0; i--) {
			let x = evs[i];
			if (x.ts < e.ts - 15) break;
			if (same_stall(e, x)) { peer_verdict(e, x); break; }
		}
	return false;
}

/* The channel was changed at z, noted on this router's tick: a dip of the
 * second router that came before that tick (up to an interval) was judged
 * without it and stayed a warning. Looked at again, in the same window */
function peer_zap(z) {
	if (C.cfg.peer?.role != 'receive' || !C.events) return;
	let evs = C.events(), n = 0;
	for (let i = length(evs) - 1; i >= 0; i--) {
		let x = evs[i];
		if (x.ts < z - 15) break;
		if (!x.host || x.type != 'stream_dip' || x.area != 'iptv' || x.d?.main || x.ts > z + 45) continue;
		peer_mark(x, 'zap');
		n++;
	}
	if (n) C.save_events();
}

/* an event this router just logged: does it explain stops of the second
 * router received before it (the end of a standby fetch is logged when it
 * is over, minutes after the stop)? */
function peer_local(e) {
	if (C.cfg.peer?.role != 'receive' || e.host || !C.events) return;
	/* this router's freeze judged after the second router's came in */
	if (e.type == 'stream_stall' && !e.d?.zap) {
		let evs = C.events(), n = 0;
		for (let i = length(evs) - 1; i >= 0; i--) {
			let x = evs[i];
			if (x.ts < e.ts - 15) break;
			if (x.host && x.type == 'stream_stall' && !x.d?.zap && !x.d?.main && same_stall(x, e) && peer_verdict(x, e)) n++;
		}
		if (n) C.save_events();
		return;
	}
	/* the second router's entry of the same loss came first: one is enough */
	if (e.type == 'ts_errors') {
		let evs = C.events();
		for (let i = length(evs) - 1; i >= 0 && evs[i].ts >= e.ts - 60; i--) {
			let x = evs[i];
			if (!x.host || !same_loss(x, e)) continue;
			both_saw(e, x.host, x.lvl);
			splice(evs, i, 1);
			C.save_events();
			return;
		}
		return;
	}
	if (e.type != 'stream_off') return;
	let from = e.d?.svc ? e.ts - int(e.d.dur ?? 0) - 15 : e.ts - 10, evs = C.events(), n = 0;
	for (let i = length(evs) - 1; i >= 0; i--) {
		let x = evs[i];
		if (x.ts < from - 120) break;
		if (!x.host || !PEER_EXPLAIN[x.type] || x.area != 'iptv' || x.d?.main) continue;
		let why = local_end(peer_stop_ts(x), e);
		if (why) { peer_mark(x, why); n++; }
	}
	if (n) C.save_events();
}

/*
 * The second router restarted: this router's port towards it went down and
 * up again ("lan2: link DOWN", err) and it stopped reporting (peer_lost).
 * Known once it reports again with its router_reboot (its boot time and its
 * last sign of life before it): those entries of this router are marked as
 * its restart (d.peer, info). The port is the one whose link went down after
 * its last sign of life and came back after its boot, or only blinked (the
 * boot loader and the kernel take the link down for a few seconds each,
 * between two readings: only link_flap, never link_down).
 * A router whose log was in RAM does not know its last sign of life: seen =
 * when this router last heard it before.
 */
function peer_reboot_mark(name, r, seen) {
	if (!C.events || type(r?.ts) != 'int') return 0;
	let boot = r.ts, last = (type(r.d?.last) == 'int') ? r.d.last : seen;
	if (last == null) return 0;
	last = min(last, boot);
	let from = last - 30, to = boot + (C.STARTUP_MAX ?? 300);
	let evs = C.events(), dn = {}, down = {}, n = 0;
	for (let x in evs) {
		if (x.host || x.ts < from || x.ts > to) continue;
		/* never the port towards the ISP: a power cut that took the second router
		 * and the ISP's device made the line's loss "its restart" */
		if (C.isp_side && match(x.type, /^link_/) && C.isp_side(x.src, x.area)) continue;
		if (x.type == 'link_down' && x.ts <= boot + 30) dn[x.src] = true;
		else if (x.type == 'link_up' && x.ts >= boot - 5 && dn[x.src]) down[x.src] = true;
		/* not the port towards the ISP (area iptv / wan) */
		else if (x.type == 'link_flap' && x.area == 'ports' && x.ts >= last - 15 && x.ts <= boot + 5) down[x.src] = true;
	}
	for (let x in evs) {
		if (x.host || x.ts < from || x.ts > to) continue;
		let port = (x.type == 'link_down' || x.type == 'link_up' || x.type == 'link_flap') && down[x.src];
		let lost = (x.type == 'peer_lost' || x.type == 'peer_back') && x.src == name;
		if (!port && !lost) continue;
		if (x.lvl != 'info') x.lvl = 'info';
		x.d = { ...x.d, peer: name };
		n++;
	}
	if (n) C.save_events();
	return n;
}

/*
 * Lost packets with a pause of the stream, where the second router does not
 * see the decoders' leaves (d.ask): a channel left and chosen again looks the
 * same there as a break. This router saw the leave and the new report: no
 * loss, no entry (true). Else its own counters judge: the same loss here is
 * one entry (peer_dup, peer_local); none here = lost between the routers.
 */
function peer_asks(e) {
	if (e.type != 'ts_errors' || !e.d?.ask) return false;
	if (C.zap_back && C.zap_back(e.d.grp, e.ts - int(e.d.win ?? 10) - 10, e.ts + 2)) return true;
	delete e.d.ask;
	if (C.cfg.iptv?.quality && e.lvl == 'info') e.lvl = 'warn';
	return false;
}

/* the main router asks the routers behind it for a check only they can make
 * (outage.uc): it goes along with the next answers, until the result is there */
let ask = null;
function peer_ask(o) { ask = { ...o, t: now() }; }

/* the router behind: one TCP connection through the main router, for half a
 * minute (net-probe.uc). Started once per question */
let tcp = { id: null, proc: null, res: null };
function peer_asked(o) {
	let q = o.ask?.tcp;
	if (type(q?.id) != 'int' || q.id == tcp.id || tcp.proc || !valid_ip(q.host)) return;
	tcp.id = q.id;
	tcp.res = null;
	let f = `${VARDIR}/probe.peer`, p;
	p = uloop.process('/bin/sh', [ '-c', `exec ucode /usr/share/isp-tester/net-probe.uc tcp ${q.host} 30 >${f} 2>/dev/null` ], getenv(), () => {
		tcp.proc = null;
		let r;
		try { r = json(fs.readfile(f) || 'null'); } catch (e) { r = null; }
		fs.unlink(f);
		if (type(r) == 'object') tcp.res = { id: tcp.id, res: cut_text(r.res, 12), n: int(r.n ?? 0), s: int(r.s ?? 0) };
	});
	tcp.proc = p;
}

function peer_ingest(o, addr) {
	let name = `${o.h ?? ''}`;
	if (!match(name, /^[A-Za-z0-9._-]{1,32}$/)) return;
	/* both routers called the same (OpenWrt's default name): their events could
	 * not be told apart. Dropped without a word, and the other router said "no
	 * answer: wrong address or key" */
	if (name == C.hostname) { peer.same = { addr: addr?.address, ts: now() }; return; }
	let t = now();
	let p = peer.peers[name] ??= { name, ep: 0, last: 0, seen: 0, online: false, hb: null };
	let ep = int(+o.ep || 0);
	/* An older run of the sender (replayed) - unless the sender is offline: its
	 * epoch is the start time of its collector, and a router without a clock
	 * that reboots starts from an older time than its previous run. */
	if (ep < p.ep && p.online) return;
	if (ep != p.ep) { p.ep = ep; p.last = 0; p.seen_prev = p.seen || null; }

	let off = (type(o.now) == 'int') ? t - o.now : 0;
	if (off >= -5 && off <= 5) off = 0;
	if (!p.online && p.lost_at)
		C.emit('info', 'system', name, 'peer_back', { dur: t - p.lost_at, addr: addr?.address });
	p.online = true;
	p.lost_at = null;
	p.seen = t;
	p.off = off;
	p.iv = (type(o.iv) == 'int' && o.iv > 0) ? o.iv : 10;
	p.addr = addr?.address;
	if (o.hb) p.hb = peer_hb_clean(o.hb);
	if (ask?.tcp && p.hb?.tcp?.id == ask.tcp.id) {
		ask = null;
		if (C.peer_result) C.peer_result({ res: `${p.hb.tcp.res}`, n: int(+p.hb.tcp.n || 0), from: name });
	}
	/* (nobody answered: an older version there) */
	else if (ask && (t - ask.t > 180 || t < ask.t)) ask = null;

	let added = 0;
	/* what the sender no longer has (dropped from a full outbox) is not waited for */
	let lo = (type(o.lo) == 'int') ? o.lo : null;
	if (lo != null && lo > p.last + 1) p.last = lo - 1;
	for (let x in (type(o.ev) == 'array' ? o.ev : [])) {
		let q = int(+x?.q || 0);
		if (q <= p.last) continue;
		/* a gap: an earlier datagram was lost, wait for the resend (a sender
		 * without `lo` - older version - is taken as before) */
		if (lo != null && q != p.last + 1) break;
		let e = peer_event(x.e, name, off);
		p.last = q;
		if (!e || peer_dup(e) || peer_asks(e)) continue;
		/* a freeze there that this router cannot explain: its status counts again */
		if (!peer_explain(e) && e.type == 'stream_stall' && e.lvl == 'err') p.expl_until = null;
		/* turned into this router's time while its own clock is not set yet:
		 * moved with its own entries when the clock is set (clock.uc) - they
		 * kept the old time, minutes or hours before the second router's own */
		if (C.untrusted && C.untrusted()) e._fix = peer_times(e.type, e.d, x.e._fix);
		/* (its series of standby cycles takes the place of the single ones) */
		sb_peer(e, C.events ? C.events() : []);
		C.store_event(e);
		if (e.type == 'router_reboot') peer_reboot_mark(name, e, p.seen_prev);
		added++;
	}
	if (added) C.save_events();

	if (addr?.address && addr?.port)
		peer.sk.send(peer_pack({ v: PEER_VER, ack: p.last, ep: p.ep, to: name, now: t, ...(ask ? { ask: { tcp: ask.tcp } } : {}) }), 0,
			{ address: addr.address, port: addr.port });
	peer_save();
}

function peer_recv() {
	for (let i = 0; i < 64; i++) {
		let addr = {};
		let data = peer.sk.recv(4096, peer.socket.MSG_DONTWAIT, addr);
		if (data == null || data == '') break;
		let o = peer_unpack(data);
		if (!o) {
			/* wrong key, or not ours */
			peer.bad++;
			peer.bad_addr = addr.address;
			peer.bad_ts = now();
			continue;
		}
		if (C.cfg.peer.role == 'send') { if (o.ack != null) { peer_acked(o); if (o.to == C.hostname) peer_asked(o); } }
		else if (o.ack == null) peer_ingest(o, addr);
	}
}

/* open the socket (after uloop.init) */
function peer_start() {
	if (C.cfg.peer.role == 'off' || C.cfg.peer.err) return;
	if (!hmac_init(C.cfg.peer.key)) { C.cfg.peer.err = 'no_digest'; return; }
	let socket;
	try { socket = require('socket'); } catch (e) { C.cfg.peer.err = 'no_socket_module'; return; }
	let sk = socket.create(socket.AF_INET, socket.SOCK_DGRAM);
	if (!sk) { C.cfg.peer.err = 'socket'; return; }
	if (C.cfg.peer.role == 'receive') {
		try { sk.setopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); } catch (e) {}
		if (!sk.bind({ family: socket.AF_INET, address: '0.0.0.0', port: C.cfg.peer.port })) {
			sk.close();
			C.cfg.peer.err = 'bind';
			return;
		}
		peer_load();
	}
	peer.sk = sk;
	peer.socket = socket;
	/* the run's epoch: its start time x 1000 plus a random part. In whole
	 * seconds two runs could share it (a router without a clock starts each
	 * boot from about the same saved time, a quick restart): the receiver
	 * then kept the last sequence number of the old run and dropped the new
	 * run's events (numbered from 1 again) until they passed it. Still
	 * ordered by time, as the receiver's replay check expects */
	let rnd = fs.readfile('/dev/urandom', 2) ?? '';
	peer.ep = C.started() * 1000 + ((length(rnd) == 2) ? (ord(rnd, 0) * 256 + ord(rnd, 1)) % 1000 : 0);
	peer.h = uloop.handle(sk, () => {
		/* a step of the clock before what is noted now (peer_back, "seen"),
		 * as in the main tick: found only there, those times were moved by
		 * the step a second time */
		try { if (C.clock_check) C.clock_check(); } catch (e) {}
		try { peer_recv(); }
		catch (e) { warn(`isp-tester: peer receive failed: ${e}\n`); }
	}, uloop.ULOOP_READ);
	peer_flush_fn = peer_flush;
}

/* sender: short status of this router for the receiver's view */
function peer_hb(overall, iptv_res, ports) {
	/* ver: what it runs (OpenWrt, kernel, this package), for the report */
	peer.ver ??= versions();
	let hb = { lvl: overall, up: C.started(), ver: { o: cut_text(peer.ver.o, 24), k: cut_text(peer.ver.k, 24), p: cut_text(peer.ver.p, 24) } };
	if (tcp.res) hb.tcp = tcp.res;
	if (C.maint_on()) hb.maint = C.maint_until();
	if (iptv_res) hb.iptv = { state: iptv_res.state, kbps: iptv_res.kbps, lvl: iptv_res.level,
		dec: map(slice(iptv_res.decoders ?? [], 0, 4), (x) => ({ label: cut_text(x.label || x.mac, 24), port: x.port, up: x.present, ...(x.off ? { off: 1 } : {}) })) };
	hb.ports = map(slice(ports, 0, 8), (x) => ({ dev: x.dev, label: cut_text(x.label, 24), up: x.up, speed: x.speed, lvl: x.level }));
	/* the receiver refuses a longer one as a whole: the last ports are left out */
	while (length(hb.ports) && length(sprintf('%J', hb)) > PEER_HBMAX) pop(hb.ports);
	return hb;
}

/* every tick: send (sender), notice a silent second router (receiver) */
function peer_tick(hb) {
	if (!peer.sk) return null;
	if (C.cfg.peer.role == 'send') {
		peer_flush(hb);
		return null;
	}
	let t = now(), list = [], level = 'ok', reasons = [], changed = false;
	for (let n, p in peer.peers) {
		/* (not before this run listened that long itself: after a stop of the
		 * collector here every second router was "lost" and "back") */
		if (p.online && t - max(p.seen, min(t, C.started())) > max(60, (p.iv ?? 60) * 4)) {
			p.online = false;
			p.lost_at = p.seen;
			changed = true;
			/* it had said that it is being worked on: its silence is part of
			 * that (it was a warning, sent, and kept the page yellow) */
			/* (a time of its own clock, p.off behind this one) */
			let mu = (type(p.hb?.maint) == 'int') ? p.hb.maint + (p.off ?? 0) : null;
			p.maint = (mu != null && mu > p.seen) ? mu : null;
			C.emit(p.maint ? 'info' : 'warn', 'system', n, 'peer_lost', { last: p.seen, addr: p.addr, ...(p.maint ? { maint: 1 } : {}) });
		}
		if (!p.seen) continue;
		/* a router that did not report for an hour is shown, but not judged */
		let pl = p.online ? (p.hb?.lvl ?? 'unknown') : (t - p.seen < 3600 && !(p.maint > t) ? 'warn' : 'unknown');
		/* its IPTV status after a stop explained here (decoder off, standby
		 * fetch) - not while one of its ports is as bad */
		if (p.online && p.expl_until && t < p.expl_until && (pl == 'warn' || pl == 'fail') &&
		    p.hb?.iptv?.lvl == pl && !length(filter(p.hb?.ports ?? [], (x) => x?.lvl == pl)))
			pl = 'ok';
		/* the stop it reports is the decoder this router just saw going off (the
		 * entry that explains it comes only when that is certain): no red sample */
		else if (p.online && pl == 'fail' && p.hb?.iptv?.lvl == pl && p.hb.iptv.state == 'stalled' && C.dec_off && C.dec_off() &&
		    !length(filter(p.hb?.ports ?? [], (x) => x?.lvl == pl)))
			pl = 'ok';
		if (!p.online && pl == 'warn') push(reasons, { c: 'peer_offline', name: n, since: p.seen });
		else if (pl == 'warn' || pl == 'fail') push(reasons, { c: 'peer_level', name: n, lvl: pl });
		if (LEVEL[pl] != null) level = worst(level, pl);
		push(list, { name: n, addr: p.addr, online: p.online, seen: p.seen, off: p.off, iv: p.iv, level: pl, hb: p.online ? p.hb : null });
	}
	if (changed) peer_save(true);
	return { level, reasons, list };
}

/* the TV as the second router sees it, null = none that reports (tvtest.uc) */
function peer_tv() {
	if (C.cfg.peer.role != 'receive') return null;
	for (let n, p in peer.peers)
		if (p.online && p.hb?.iptv) return { kbps: p.hb.iptv.kbps, state: p.hb.iptv.state };
	return null;
}

/* the second routers that report, by name (tvfault.uc: the port they are behind) */
function peer_list() { return peer.peers; }

function peer_out() {
	if (C.cfg.peer.role == 'off') return null;
	let o = { role: C.cfg.peer.role, port: C.cfg.peer.port, err: C.cfg.peer.err, bad: peer.bad, bad_addr: peer.bad_addr, bad_ts: peer.bad_ts };
	if (C.cfg.peer.role == 'send') {
		o.host = C.cfg.peer.host;
		o.last_ack = peer.last_ack;
		o.pending = length(peer.out);
		o.dropped = peer.dropped;
		/* nothing acknowledged for a while: receiver down, wrong address or key */
		if (!o.err && peer.sk && now() - (peer.last_ack ?? C.started()) > max(60, C.cfg.interval * 6)) o.err = 'no_ack';
	}
	else if (!o.err && peer.same && now() - peer.same.ts < 600) { o.err = 'same_name'; o.same_addr = peer.same.addr; }
	return o;
}

/* the clock was stepped while not trusted (see clock.uc clk_fix): without
 * this a step forward made every second router look silent (a false
 * peer_lost and peer_back) and the sender show "no answer" */
function peer_shift(by) {
	let mv = (o, ks) => { for (let k in ks) if (type(o[k]) == 'int' || type(o[k]) == 'double') o[k] += by; };
	mv(peer, [ 'last_send', 'last_ack', 'bad_ts', 'send_err' ]);
	for (let n, p in peer.peers) mv(p, [ 'seen', 'seen_prev', 'lost_at', 'expl_until', 'maint', 'off' ]);
	if (peer.same) peer.same.ts += by;
	peer_saved.ts = 0;
}

export { peer_tv, peer_list, peer_ask, peer_asked, peer_rejudged, peer_update, peer_acked, peer_out_save, peer_out_load, peer_event, peer_fit, peer_zap, peer_ingest, peer_reboot_mark, reboot_explain, peer_explain, peer, peer_shift, peer_init, peer_local, peer_queue, peer_start, peer_hb, peer_tick, peer_out, peer_save, peer_load };
