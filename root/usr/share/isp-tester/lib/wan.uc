'use strict';

/* luci-app-isp-tester: WAN side (ping targets, path snapshot, bufferbloat, SFP, WAN session,
 * IPv6, DNS) - see ../collector.uc. init(ctx) gives it cfg, emit, ubus(), ubus_drop(),
 * ubus_objects(re) */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { absf, RUNDIR, VARDIR, SYSNET, NO_UBUS, LOGREAD, MTR, TRACEROUTE, TRACEROUTE6, ETHTOOL, now, mono, num, round, valid_dev, valid_host, write_atomic, kill_pids, far_pick, ping_any } from './common.uc';
import { trace_parse_mtr, trace_parse_tr, trace_judge, median, sfp_median, uniq_list } from './parsers.uc';
import { uplink_find } from './uplink.uc';
import { default_gateway, local_addrs, sfp_read, cd_unixsock, cd_rrd, dnsmasq_pids } from './sysinfo.uc';
import { dnsmasq_logqueries, wan_dns_set } from './config.uc';

let C = null;

function wan_init(ctx) { C = ctx; }

let targets = {};       /* collectd ping host -> { host, label, state, since, res, last_ts, active } */
let source = { type: null, error: null };
let wansess = { up: null, uptime: null, seen: null, ip: null, since: now(), reconnects: 0 };
/* IPv6 of the WAN (see v6_session): found = a DHCPv6 interface exists */
let v6s = { iface: null, found: false, up: null, since: now(), prefixes: null, addr: null, route: null,
	pd_seen: false, route_seen: false, pd_lost: null, route_lost: null, nr_logged: false, reconnects: 0 };
let wanst = { down: null, v6_down: null,     /* since when: all IPv4 targets lost / IPv6 alone lost */
	first: null, alone: null, ask: null };   /* the only far target is silent: since when, and when another address last answered */

/* ------------------------------------------------------------------- WAN */

/* why a target is not ok: 'loss', 'rtt', 'jitter' or null */
function target_why(r) {
	if (r.loss >= C.cfg.wan.loss_warn) return 'loss';
	if (r.rtt != null && C.cfg.wan.rtt_warn > 0 && r.rtt >= C.cfg.wan.rtt_warn) return 'rtt';
	if (r.jitter != null && C.cfg.wan.jitter_warn > 0 && r.jitter >= C.cfg.wan.jitter_warn) return 'jitter';
	return null;
}

function target_level(r) {
	if (r.loss >= C.cfg.wan.loss_fail) return 'fail';
	return target_why(r) ? 'warn' : 'ok';
}

/* ------------------------------------------------------ path snapshot */

/*
 * When a loss starts (a target goes to loss, or the whole WAN is down) one
 * traceroute is run - mtr -r (10 rounds) when installed, else busybox
 * traceroute -  so the timeline shows at which hop the loss starts: proof for
 * the ISP. Loss at a hop that does not carry on to the destination is just
 * a router that answers ICMP slowly, so only loss that continues to the
 * end counts. One at a time, at most every trace_cooldown seconds.
 */
let trace = { proc: null, last: 0, timer: null, n: 0 };

function trace_file() { return `${VARDIR}/trace.out`; }

function trace_request(host, label, trig, trig_ts) {
	if (!C.cfg.wan.trace || trace.proc || (!MTR && !TRACEROUTE)) return;
	if (now() - trace.last < C.cfg.wan.trace_cooldown && now() >= trace.last) return;
	if (!valid_host(host) || substr(host, 0, 1) == '-') return;
	/* IPv6: mtr handles it; busybox traceroute only as traceroute6 */
	let v6 = index(host, ':') >= 0;
	if (v6 && !MTR && !TRACEROUTE6) return;
	let tool = MTR ? 'mtr' : 'traceroute';
	/* valid_host() keeps the host free of shell characters. -w: without it
	 * mtr cuts a hop's address at 33 characters - a long IPv6 one came out as
	 * another address, in the evidence for the ISP */
	let cmd = MTR ? `exec ${MTR} -n -r -w -c 10 -i 0.5 ${host}`
		: `exec ${v6 ? TRACEROUTE6 : TRACEROUTE} -n -q 3 -w 1 -m 20 ${host}`;
	let t0 = now();
	/* how long the loss had lasted when the snapshot was taken. The start is
	 * collectd's time of the reading, which may be from before the clock was
	 * set at boot: "the loss began 2 h ago" was the clock's step. A reading
	 * is at most a few intervals old - anything else is not known */
	let ago = (trig_ts != null) ? t0 - trig_ts : null;
	if (ago != null && (ago < 0 || ago > max(600, (C.cfg.wan.ping_read_s ?? 30) * 4))) ago = null;
	trace.last = t0;
	trace.n++;
	let p;
	p = uloop.process('/bin/sh', [ '-c', `${cmd} > ${trace_file()} 2>&1` ], getenv(), (code) => {
		if (trace.proc != p) return;
		trace.proc = null;
		trace.timer?.cancel();
		trace.timer = null;
		let txt = fs.readfile(trace_file()) ?? '';
		fs.unlink(trace_file());
		/* (as wan_shift moved it: a clock set while the trace ran dated the
		 * entry by the old one, and the step was in its duration) */
		let t0 = trace.last;
		let hops = slice((tool == 'mtr') ? trace_parse_mtr(txt) : trace_parse_tr(txt), 0, 30);
		if (!length(hops)) {
			C.emit('info', 'wan', label, 'trace', { host, tool, trig, err: substr(trim(txt), 0, 120) || `exit ${code}`, hops: [] }, t0);
			return;
		}
		let j = trace_judge(hops);
		C.emit(j.first_bad ? 'warn' : 'info', 'wan', label, 'trace',
			{ host, tool, trig, hops, ...j, dur: now() - t0, after: ago }, t0);
	});
	if (!p) return;
	trace.proc = p;
	/* never let a stuck trace block the next one (traceroute to a silent
	 * host takes 20 hops x 3 x 1 s = 60 s: ended at 60 s it was cut off just
	 * before its end) */
	trace.timer = uloop.timer(90000, () => {
		trace.timer = null;
		/* the tool runs under "exec", so its pid is the process' pid; its
		 * exit callback then clears trace.proc */
		if (trace.proc == p) kill_pids('TERM', [ p.pid() ]);
	});
}

/* the target to trace: the gateway itself shows nothing beyond hop 1, so a
 * far target (of the same address family) is traced when the gateway (or
 * everything) loses */
function trace_target(t, fam) {
	if (t && t.label != 'gateway') return t;
	fam ??= t?.fam ?? 4;
	for (let k, x in targets)
		if (x.active && !x.own && x.label != 'gateway' && x.fam == fam) return x;
	return t;
}

/* ---------------------------------------------------------- bufferbloat */

/*
 * "Lags only when the link is full": collectd's ping (one average per its
 * interval) is matched with the WAN traffic of the same interval, read
 * from the WAN device's counters every tick. The line's speed is the
 * highest 30 s rate seen (slowly forgotten, kept in RUNDIR) unless set in
 * the settings. Ping at low load (< 20 %) is the base; ping at a load of
 * bloat_load % or more that is bloat_ms above the base, twice in a row,
 * is bufferbloat: the own traffic fills a buffer (modem, ISP) - not an
 * outage, and fixable at home with SQM. No own speed test.
 */
const BLOAT_IDLE = 0.2;
let bloat = { host: null, ring: [], peak_rx: 0, peak_tx: 0, peak_saved: 0, idle: [], seen: {},
	active: false, since: null, bad_n: 0, ok_n: 0, max_add: 0, first: null,
	stat: { idle_n: 0, idle_sum: 0, load_n: 0, load_sum: 0, bloat_n: 0 }, last: null };

function bloat_load_peak() {
	let j;
	try { j = json(fs.readfile(`${RUNDIR}/wanpeak.json`) || 'null'); } catch (e) { j = null; }
	if (type(j) == 'object') {
		bloat.peak_rx = +j.rx || 0;
		bloat.peak_tx = +j.tx || 0;
	}
}

/* the target whose ping is used: the gateway (the first buffer on the way),
 * else an IPv4 one (IPv6 may be broken on its own) */
function bloat_target() {
	let best = null;
	for (let k, t in targets) {
		/* (not the router's own address: 0.1 ms whatever the line does) */
		if (!t.active || !t.res || t.own) continue;
		if (t.label == 'gateway') return t;
		if (best == null || (best.fam == 6 && t.fam == 4)) best = t;
	}
	return best;
}

/* every tick: WAN traffic in bit/s; checks a new collectd value when there is one */
function bloat_tick(t, rx, tx) {
	if (!C.cfg.wan.bloat) return;
	/* rx null (no WAN counters this tick): only the end of a bufferbloat
	 * without data below is checked */
	if (rx != null) push(bloat.ring, [ t, rx, tx ?? 0 ]);
	while (length(bloat.ring) && (bloat.ring[0][0] < t - 900 || bloat.ring[0][0] > t)) shift(bloat.ring);

	/* line speed: a 30 s rate, so a burst or an uneven tick does not count; forgotten by ~8 %/day */
	let n = length(bloat.ring), w = 0, sr = 0, stx = 0;
	for (let i = n - 1; i >= 0 && bloat.ring[i][0] > t - 30; i--) { sr += bloat.ring[i][1]; stx += bloat.ring[i][2]; w++; }
	let dec = 0.999999 ** C.cfg.interval;
	/* (30 s of readings: the first one after a start is one interval, and a
	 * burst in it became the line's speed for days) */
	if (w * C.cfg.interval < 25) w = 0;
	bloat.peak_rx = max(bloat.peak_rx * dec, w ? sr / w : 0);
	bloat.peak_tx = max(bloat.peak_tx * dec, w ? stx / w : 0);
	if (t - bloat.peak_saved >= 600 || t < bloat.peak_saved) {
		bloat.peak_saved = t;
		write_atomic(`${RUNDIR}/wanpeak.json`, sprintf('%J', { rx: round(bloat.peak_rx, 0), tx: round(bloat.peak_tx, 0), ts: t }));
	}

	let tg = bloat_target();
	/* another target now (the gateway stopped answering, or became known
	 * only when the WAN came up): the ping at low load of the one before is
	 * not its base - 1 ms to the gateway made 35 ms to a far host "bufferbloat" */
	if (tg && tg.host != bloat.host) {
		if (bloat.host != null) {
			if (bloat.active)
				C.emit('info', 'wan', bloat.src ?? tg.label, 'bufferbloat_ok', { dur: t - bloat.since, max_add: round(bloat.max_add, 0), no_data: true });
			bloat.active = false;
			bloat.idle = [];
			bloat.bad_n = bloat.ok_n = 0;
			bloat.first = null;
			bloat.stat = { idle_n: 0, idle_sum: 0, load_n: 0, load_sum: 0, bloat_n: 0 };
		}
		else {
			/* settings saved during it (see boot.uc left_open): it goes on, with
			 * its base - without one this run could not see it, nor its end */
			let was = C.left_open?.('bufferbloat', 'bufferbloat_ok', tg.label);
			if (was?.d?.base != null && was.d.host == tg.host) {
				let b = was.d.base;
				bloat.active = true;
				bloat.src = tg.label;
				bloat.since = was.ts;
				bloat.max_add = was.d.add ?? 0;
				bloat.bad = { load: was.d.load, dir: was.d.dir };
				bloat.idle = [ b, b, b, b, b ];
			}
		}
		bloat.host = tg.host;
	}
	/* no ping values any more (collectd stopped, the target was removed):
	 * nothing can show that it is over, so it is ended here instead of
	 * keeping the WAN card yellow for good */
	if (bloat.active && (!tg || t - tg.res.ts > 300)) {
		bloat.active = false;
		bloat.bad_n = bloat.ok_n = 0;
		bloat.first = null;
		C.emit('info', 'wan', bloat.src ?? tg?.label ?? 'wan', 'bufferbloat_ok', { dur: t - bloat.since, max_add: round(bloat.max_add, 0), no_data: true });
	}
	if (!tg) return;
	let ts = tg.res.ts, prev = bloat.seen[tg.host];
	if (ts == prev) return;
	bloat.seen[tg.host] = ts;
	/* (prev long ago: collectd was stopped meanwhile. The traffic of all that
	 * time says nothing about this ping, and a bufferbloat found with it was
	 * dated back to before the pause) */
	if (prev == null || ts - prev > 300 || tg.res.rtt == null || tg.res.loss >= 100) return;

	/* average traffic over the same interval as the ping value */
	let cr = 0, ct = 0, m = 0;
	for (let x in bloat.ring)
		if (x[0] > prev && x[0] <= ts + 1) { cr += x[1]; ct += x[2]; m++; }
	if (!m) return;
	cr /= m;
	ct /= m;
	let cap_rx = C.cfg.wan.down_mbit > 0 ? C.cfg.wan.down_mbit * 1e6 : bloat.peak_rx;
	let cap_tx = C.cfg.wan.up_mbit > 0 ? C.cfg.wan.up_mbit * 1e6 : bloat.peak_tx;
	/* a speed that was never seen above 1 Mbit/s cannot tell what "full" is */
	let lr = cap_rx >= 1e6 ? cr / cap_rx : 0, lt = cap_tx >= 1e6 ? ct / cap_tx : 0;
	let load = max(lr, lt), dir = (lt > lr) ? 'up' : 'down';
	let rtt = tg.res.rtt;

	bloat.last = { ts, rtt, load: round(min(load, 1) * 100, 0), dir, rx: round(cr / 1000, 0), tx: round(ct / 1000, 0) };
	if (load < BLOAT_IDLE) {
		push(bloat.idle, rtt);
		if (length(bloat.idle) > 60) shift(bloat.idle);
		bloat.stat.idle_n++;
		bloat.stat.idle_sum += rtt;
	}
	let base = (length(bloat.idle) >= 5) ? median(bloat.idle) : null;
	let full = load * 100 >= C.cfg.wan.bloat_load;
	let add = (base != null) ? rtt - base : null;
	let bad = full && add != null && add >= C.cfg.wan.bloat_ms;
	if (full && base != null) {
		bloat.stat.load_n++;
		bloat.stat.load_sum += rtt;
		if (bad) bloat.stat.bloat_n++;
	}

	if (bad) {
		bloat.ok_n = 0;
		bloat.bad_n++;
		/* the load it was seen at: the card named the last reading's, "the
		 * link is 3% full" once the download had ended */
		bloat.bad = { load: bloat.last.load, dir };
		bloat.first ??= { ts: prev, rtt, add, load: bloat.last.load, dir };
		if (bloat.active) bloat.max_add = max(bloat.max_add, add);
		else if (bloat.bad_n >= 2) {
			bloat.active = true;
			/* its end goes under the same name: the gateway's end written
			 * under the next target's left the one that was sent open */
			bloat.src = tg.label;
			bloat.since = bloat.first.ts;
			bloat.max_add = max(add, bloat.first.add);
			C.emit('warn', 'wan', tg.label, 'bufferbloat', { host: tg.host, base: round(base, 1), rtt: round(rtt, 1),
				add: round(add, 0), load: bloat.last.load, dir, rx_mbit: round(cr / 1e6, 1), tx_mbit: round(ct / 1e6, 1),
				cap_rx_mbit: round(cap_rx / 1e6, 1), cap_tx_mbit: round(cap_tx / 1e6, 1),
				learned: !(C.cfg.wan.down_mbit > 0 && C.cfg.wan.up_mbit > 0) }, bloat.since);
		}
	}
	else {
		bloat.bad_n = 0;
		bloat.first = null;
		if (bloat.active && ++bloat.ok_n >= 2) {
			bloat.active = false;
			C.emit('info', 'wan', bloat.src ?? tg.label, 'bufferbloat_ok', { host: tg.host, dur: ts - bloat.since, max_add: round(bloat.max_add, 0) });
		}
	}
}

function bloat_out() {
	if (!C.cfg.wan.bloat) return null;
	let s = bloat.stat, base = median(bloat.idle);
	return {
		active: bloat.active, since: bloat.since, base: round(base, 1),
		idle_avg: s.idle_n ? round(s.idle_sum / s.idle_n, 1) : null,
		load_avg: s.load_n ? round(s.load_sum / s.load_n, 1) : null,
		idle_n: s.idle_n, load_n: s.load_n, bloat_n: s.bloat_n,
		cap_rx: round((C.cfg.wan.down_mbit > 0 ? C.cfg.wan.down_mbit * 1e6 : bloat.peak_rx) / 1000, 0),
		cap_tx: round((C.cfg.wan.up_mbit > 0 ? C.cfg.wan.up_mbit * 1e6 : bloat.peak_tx) / 1000, 0),
		learned: !(C.cfg.wan.down_mbit > 0 && C.cfg.wan.up_mbit > 0),
		learned_rx: !(C.cfg.wan.down_mbit > 0), learned_tx: !(C.cfg.wan.up_mbit > 0),
		last: bloat.last, ms: C.cfg.wan.bloat_ms, load_pct: C.cfg.wan.bloat_load
	};
}

/* --------------------------------------------- WAN load at a ping loss */

/*
 * "Was the line busy when the pings got lost?" (D1). The WAN device's
 * counters are read once a second (two sysfs files) into a ring of the last
 * minutes; when a reading of collectd's ping lost packets, the load in the
 * seconds of that reading is put into the event: loss on an idle line is the
 * operator, loss on a full one is the own traffic (bufferbloat, the home
 * line), not the operator. In % of the line speed (down_mbit / up_mbit, or
 * the speed learned for the bufferbloat check).
 */
const WL_KEEP = 180;
let wl = { ring: [], prev: null, dev: null,
	rd: (dev, k) => num(trim(fs.readfile(`${SYSNET}/${dev}/statistics/${k}`) ?? ''), null) };

/* one reading a second of the WAN device */
function wl_tick(dev) {
	if (!valid_dev(dev)) { wl.prev = null; return; }
	let rx = wl.rd(dev, 'rx_bytes'), tx = wl.rd(dev, 'tx_bytes'), m = mono(), t = now();
	if (rx == null || tx == null) { wl.prev = null; return; }
	let p = wl.prev;
	if (p && p.dev == dev && m - p.m > 0.5 && rx >= p.rx && tx >= p.tx) {
		push(wl.ring, [ t, (rx - p.rx) * 8 / (m - p.m), (tx - p.tx) * 8 / (m - p.m) ]);
		if (length(wl.ring) > WL_KEEP) wl.ring = slice(wl.ring, -WL_KEEP);
	}
	wl.prev = { dev, rx, tx, m };
}

/* the load from t0 to t1 (wall time): { avg, max (% of the line, null when
 * its speed is not known), dir, rx_mbit, tx_mbit (the busiest second), n,
 * idle, full } or null without readings */
function wan_load_at(t0, t1) {
	let n = 0, sr = 0, st = 0, mr = 0, mt = 0, mx = 0, sum = 0;
	let cap_rx = C.cfg.wan.down_mbit > 0 ? C.cfg.wan.down_mbit * 1e6 : bloat.peak_rx;
	let cap_tx = C.cfg.wan.up_mbit > 0 ? C.cfg.wan.up_mbit * 1e6 : bloat.peak_tx;
	/* judged by the directions whose speed is known: with an upload never
	 * seen above 1 Mbit/s a full download was "load not known", and its lost
	 * pings went to the operator */
	let kr = cap_rx >= 1e6, kt = cap_tx >= 1e6, known = kr && kt;
	let dir = 'down';
	for (let x in wl.ring) {
		if (x[0] < t0 || x[0] > t1) continue;
		n++; sr += x[1]; st += x[2];
		if (x[1] > mr) mr = x[1];
		if (x[2] > mt) mt = x[2];
		if (kr || kt) {
			let lr = kr ? x[1] / cap_rx : 0, lt = kt ? x[2] / cap_tx : 0, l = max(lr, lt);
			sum += l;
			if (l > mx) { mx = l; dir = (lt > lr) ? 'up' : 'down'; }
		}
	}
	if (!n) return null;
	/* one direction only: it can show a full line, never an idle one */
	if (!known && mx * 100 >= C.cfg.wan.bloat_load) known = true;
	let r = { n, rx_mbit: round(mr / 1e6, 1), tx_mbit: round(mt / 1e6, 1), dir,
		avg: known ? round(min(sum / n, 1) * 100, 0) : null, max: known ? round(min(mx, 1) * 100, 0) : null };
	r.idle = r.max != null && r.max < BLOAT_IDLE * 100;
	r.full = r.max != null && r.max >= C.cfg.wan.bloat_load;
	return r;
}

/* ----------------------------------------------- optical signal (SFP / ONT) */

/*
 * "Is the light from the line weaker?": when the WAN goes through an SFP
 * module (or an ONT in an SFP cage) the router can read the module's own
 * measurements - `ethtool -m <port>`: RX / TX power (dBm), temperature,
 * voltage, laser current and the module's alarm flags. A fall in the received
 * power is a hard proof of a fault in the line (fibre, connector, splitter,
 * the ISP's side) that no ping can give. Read every sfp_interval s (the
 * EEPROM is slow); without a module (ethtool says so) it is asked again
 * every 10 minutes and nothing is shown. Only reads.
 *   no light (RX at the noise floor)            -> sfp_los
 *   RX sfp_drop_db below its usual level, or below the module's low-power
 *   warning / sfp_rx_min                         -> sfp_rx_drop
 *   any other alarm/warning flag of the module  -> sfp_alarm
 *   the module stopped answering                 -> sfp_gone
 */
const SFP_RING = 20;         /* readings behind "its usual level" */
const SFP_NOLIGHT = -40;     /* dBm: at or below it there is no light */
let sfp = { dev: null, ok: null, err: null, next: 0, last: null, ts: null, ring: [], fails: 0,
	los: false, los_since: 0, los_n: 0, drop: false, drop_since: 0, drop_n: 0, drop_min: null, base: null,
	alarm: false, alarm_since: 0, gone: false, gone_since: 0, min_rx: null, max_temp: null };

function sfp_device() {
	let d = C.cfg.wan.sfp_device || wansess.phys;
	return valid_dev(d) ? d : null;
}

/* another module: its usual level, warnings and extremes are its own - the
 * one before made a weaker but healthy module "RX power dropped" */
function sfp_reset(dev) {
	/* a fault of the module before can end no other way: its entry stayed
	 * open on the timeline and in the notifications */
	let tn = now();
	for (let x in [ [ 'gone', 'sfp_gone_ok' ], [ 'los', 'sfp_los_ok' ], [ 'drop', 'sfp_rx_drop_ok' ], [ 'alarm', 'sfp_alarm_ok' ] ])
		if (sfp[x[0]] && sfp.dev) C?.emit('info', 'wan', 'sfp', x[1], { dev: sfp.dev, dur: tn - sfp[`${x[0]}_since`], no_data: true });
	let n = { dev, ok: null, err: null, next: 0, last: null, ts: null, ring: [], fails: 0,
		los: false, los_n: 0, drop: false, drop_n: 0, drop_min: null, base: null, alarm: false, gone: false,
		min_rx: null, max_temp: null };
	for (let k, v in n) sfp[k] = v;
}

/* a fault of the module the run before this one logged (boot.uc left_open): it
 * goes on until this run sees its end. A module that does not answer is missed
 * only once it answered, weak light only against the level before it */
function sfp_resume(dev) {
	for (let x in [ [ 'gone', 'sfp_gone' ], [ 'los', 'sfp_los' ], [ 'drop', 'sfp_rx_drop' ], [ 'alarm', 'sfp_alarm' ] ]) {
		let was = C.left_open?.(x[1], x[1] + '_ok', 'sfp');
		if (!was) continue;
		if (was.d?.dev != dev) {
			C.emit('info', 'wan', 'sfp', x[1] + '_ok', { dev: was.d?.dev, dur: now() - was.ts, no_data: true });
			continue;
		}
		sfp[x[0]] = true;
		sfp[`${x[0]}_since`] = was.ts;
		if (x[0] == 'gone') sfp.ok = true;
		if (x[0] == 'drop') {
			let b = sfp.base = was.d.base;
			sfp.drop_min = was.d.rx;
			if (b != null) sfp.ring = [ b, b, b, b, b ];
		}
	}
}

function sample_sfp() {
	if (!C.cfg.wan.enabled || !C.cfg.wan.sfp || !ETHTOOL) return;
	let t = mono(), dev = sfp_device();
	if (!dev) return;
	if (dev != sfp.dev) { sfp_reset(dev); sfp_resume(dev); }
	if (t < sfp.next) return;

	let r = sfp_read(dev), tn = now();
	if (r.err) {
		sfp.err = r.err;
		sfp.fails++;
		/* a module that was there stopped answering; one without any is asked again later */
		if (sfp.ok) {
			if (sfp.fails >= 2 && !sfp.gone) {
				sfp.gone = true;
				sfp.gone_since = tn;
				C.emit('warn', 'wan', 'sfp', 'sfp_gone', { dev });
			}
			sfp.next = t + C.cfg.wan.sfp_interval;
		}
		else
			sfp.next = t + 600;
		return;
	}
	sfp.next = t + C.cfg.wan.sfp_interval;
	sfp.fails = 0;
	sfp.err = null;
	if (sfp.gone) {
		sfp.gone = false;
		C.emit('info', 'wan', 'sfp', 'sfp_gone_ok', { dev, dur: tn - sfp.gone_since });
	}
	sfp.ok = true;
	sfp.last = r;
	sfp.ts = tn;
	if (r.temp != null && (sfp.max_temp == null || r.temp > sfp.max_temp)) sfp.max_temp = r.temp;

	/* no light */
	let nolight = (r.rx == null) || r.rx <= SFP_NOLIGHT;
	if (nolight) sfp.los_n++; else sfp.los_n = 0;
	if (!sfp.los && sfp.los_n >= 2) {
		sfp.los = true;
		sfp.los_since = tn - C.cfg.wan.sfp_interval;
		C.emit('err', 'wan', 'sfp', 'sfp_los', { dev, tx: r.tx }, sfp.los_since);
	}
	else if (sfp.los && !nolight) {
		sfp.los = false;
		C.emit('info', 'wan', 'sfp', 'sfp_los_ok', { dev, dur: tn - sfp.los_since, rx: r.rx });
	}

	/* weaker light: against its usual level (median of the last readings, frozen during a drop) */
	if (!nolight) {
		let base = (length(sfp.ring) >= 5) ? sfp_median(sfp.ring) : null;
		let low = false, why = null;
		if (base != null && r.rx <= base - C.cfg.wan.sfp_drop_db) { low = true; why = 'drop'; }
		else if (C.cfg.wan.sfp_rx_min != null && r.rx < C.cfg.wan.sfp_rx_min) { low = true; why = 'min'; }
		else for (let fl in r.flags) if (match(fl, /rx power low/i)) { low = true; why = 'module'; }
		let recovered = !low && (base == null || r.rx > base - C.cfg.wan.sfp_drop_db / 2.0);

		if (low) sfp.drop_n++; else sfp.drop_n = 0;
		/* (from the first weak reading on: the weakest may be that one) */
		if (!low && !sfp.drop) sfp.drop_min = null;
		if ((low || sfp.drop) && (sfp.drop_min == null || r.rx < sfp.drop_min)) sfp.drop_min = r.rx;
		if (!sfp.drop && sfp.drop_n >= 2) {
			sfp.drop = true;
			sfp.drop_since = tn - C.cfg.wan.sfp_interval;
			sfp.base = base ?? sfp.base;
			C.emit('warn', 'wan', 'sfp', 'sfp_rx_drop', { dev, rx: r.rx, base: sfp.base, why, tx: r.tx }, sfp.drop_since);
		}
		else if (sfp.drop && recovered) {
			sfp.drop = false;
			C.emit('info', 'wan', 'sfp', 'sfp_rx_drop_ok', { dev, dur: tn - sfp.drop_since, min: sfp.drop_min, rx: r.rx });
			sfp.drop_min = null;
			sfp.ring = [];
		}
		if (!sfp.drop && !low) {
			push(sfp.ring, r.rx);
			if (length(sfp.ring) > SFP_RING) shift(sfp.ring);
			sfp.base = sfp_median(sfp.ring);
		}
		if (sfp.min_rx == null || r.rx < sfp.min_rx) sfp.min_rx = r.rx;
	}

	/* other alarms of the module (temperature, laser current, voltage, TX power, RX too strong) */
	let other = filter(r.flags, (fl) => !match(fl, /rx power low/i));
	if (!sfp.alarm && length(other)) {
		sfp.alarm = true;
		sfp.alarm_since = tn;
		C.emit('warn', 'wan', 'sfp', 'sfp_alarm', { dev, flags: other, temp: r.temp, rx: r.rx, tx: r.tx });
	}
	else if (sfp.alarm && !length(other)) {
		sfp.alarm = false;
		C.emit('info', 'wan', 'sfp', 'sfp_alarm_ok', { dev, dur: tn - sfp.alarm_since });
	}
}

function sfp_out() {
	if (!C.cfg.wan.sfp) return null;
	/* nothing to show without a module (most routers have none), unless a device was set by hand */
	if (!sfp.ok && !C.cfg.wan.sfp_device) return null;
	let r = sfp.last ?? {};
	return { dev: sfp.dev, ok: sfp.ok && !sfp.gone, err: sfp.err, ethtool: !!ETHTOOL, ts: sfp.ts,
		rx: r.rx, tx: r.tx, temp: r.temp, vcc: r.vcc, bias: r.bias, flags: r.flags,
		gone: sfp.gone || null, gone_since: sfp.gone ? sfp.gone_since : null,
		/* (a module that does not answer: its last reading is no "now") */
		base: sfp.base, drop: sfp.drop && !sfp.gone, los: sfp.los && !sfp.gone, alarm: sfp.alarm && !sfp.gone, min_rx: sfp.min_rx, max_temp: sfp.max_temp,
		drop_db: C.cfg.wan.sfp_drop_db };
}

/* one form of an address (IPv6 may be written in several) */
function ip_norm(ip) {
	let a = iptoarr(`${ip}`);
	return a ? arrtoip(a) : lc(`${ip}`);
}

/* responding / all targets of one address family */
/* a ping target that is this router itself (its WAN or LAN address, loopback):
 * the ping never leaves the router - 0.1 ms, never lost. It said nothing about
 * the line, and as one of the targets that "still answer" it kept a full
 * outage from being seen as "Internet down" */
let own = { next: 0, addrs: {} };
function own_host(host) {
	/* the LAN's and any other address of it, looked up once a minute */
	if (mono() >= own.next) own = { next: mono() + 60, addrs: local_addrs() };
	if (own.addrs[index(host, ':') >= 0 ? ip_norm(host) : host]) return true;
	if (host == wansess.ip || match(host, /^127\./) || host == '::1') return true;
	/* its IPv6 address: netifd gives it with the prefix length, and collectd
	 * the host as it was typed */
	return index(host, ':') >= 0 && v6s.addr != null && ip_norm(host) == ip_norm(split(v6s.addr, '/')[0]);
}

function fam_count(fam) {
	let all = 0, failed = 0;
	for (let k, t in targets) {
		if (!t.active || t.own || t.res == null || t.fam != fam) continue;
		all++;
		/* (the judged level: one lost ping of a 1-ping reading is no outage) */
		if (t.state == 'fail') failed++;
	}
	return { all, failed };
}

/*
 * Internet down = every IPv4 target lost (only IPv6 targets: those). IPv6
 * is judged on its own: all IPv6 targets lost while IPv4 still answers is
 * "IPv6 down" - the case where pages load slowly because the browser tries
 * IPv6 first and falls back after a delay.
 */

/* s without a value after which a target is measured no more */
const PING_GONE = 600;

/*
 * One far target alone (the gateway is none) says little: its server may be the
 * one that is down, and with the repair switched on that restarted the WAN. Two
 * other addresses are asked before anything is said. true = the Internet is gone
 */
const LOOK_S = 60;
let look_again = null;
function really_down(fam) {
	let far = [];
	for (let k, t in targets) if (t.active && !t.own && t.res != null && t.fam == fam && t.label != 'gateway') push(far, t.host);
	if (length(uniq(far)) >= 2 || wansess.up === false) return true;
	let a = wanst.ask, m = mono();
	if (a?.down) return true;
	if (a && (a.proc || m - a.m < LOOK_S)) return false;
	a = wanst.ask = { m, proc: null, down: false };
	let run = C.spawn ?? uloop.process;
	a.proc = run('/bin/sh', [ '-c', ping_any(far_pick(far, 3, fam)) ], getenv(), (code) => {
		if (wanst.ask !== a) return;
		a.proc = null;
		if (code == 0) wanst.alone = now();
		/* (no ping at all here, or it was killed: nothing is known) */
		else if (code == 1) { a.down = true; look_again(); }
	});
	return false;
}

function check_wan_down() {
	let c4 = fam_count(4), c6 = fam_count(6);
	let c = c4.all ? c4 : c6;
	/* an outage the run before this one logged, over by the first reading of
	 * this one: it had no end */
	if (c.all && !wanst.asked) {
		wanst.asked = true;
		wanst.down ??= C.left_open?.('wan_down', 'wan_up', 'wan')?.ts;
		wanst.v6_down ??= C.left_open?.('v6_down', 'v6_up', 'ipv6')?.ts;
	}
	/* the IPv6 targets are measured no more (taken out of collectd) while the
	 * others are: "IPv6 down" had no end and went on in the report for good */
	if (c6.all || wanst.v6_down == null || !c4.all) wanst.v6_gone = null;
	else if (now() - (wanst.v6_gone ??= now()) > PING_GONE) {
		C.emit('info', 'wan', 'ipv6', 'v6_up', { dur: max(0, wanst.v6_gone - wanst.v6_down), no_data: true });
		wanst.v6_down = wanst.v6_gone = null;
	}
	if (c.all) {
		if (c.failed < c.all) wanst.first = wanst.alone = wanst.ask = null;
		else wanst.first ??= now();
		if (c.failed == c.all && wanst.down == null && really_down(c4.all ? 4 : 6)) {
			/* (from the last answer of another address on, not from the silence of the one) */
			wanst.down = wanst.ask ? (wanst.alone ?? wanst.first) : now();
			wanst.alone = null;
			C.emit('err', 'wan', 'wan', 'wan_down', {}, wanst.down);
			let tt = trace_target(null, c4.all ? 4 : 6);
			if (tt) trace_request(tt.host, tt.label, 'wan_down', wanst.down);
		}
		else if (c.failed < c.all && wanst.down != null) {
			C.emit('warn', 'wan', 'wan', 'wan_up', { dur: now() - wanst.down });
			wanst.down = null;
		}
	}

	/* IPv6 alone: needs IPv4 targets that still answer */
	let v6bad = C.cfg.wan.ipv6 && c6.all > 0 && c6.failed == c6.all && c4.all > 0 && c4.failed < c4.all;
	if (v6bad && wanst.v6_down == null) {
		wanst.v6_down = now();
		C.emit('err', 'wan', 'ipv6', 'v6_down', { n: c6.all, pd: v6s.prefixes, route: v6s.route != null });
		let tt = trace_target(null, 6);
		if (tt) trace_request(tt.host, tt.label, 'v6_down', wanst.v6_down);
	}
	/* (no values at all - collectd restarting - is no end of it, as for
	 * "Internet down": it was "IPv6 works again" and a new outage after) */
	else if (!v6bad && wanst.v6_down != null && c6.failed < c6.all) {
		C.emit('warn', 'wan', 'ipv6', 'v6_up', { dur: now() - wanst.v6_down });
		wanst.v6_down = null;
	}
	else if (!v6bad && wanst.v6_down != null && c6.all && c4.failed == c4.all) {
		/* now everything is down: that is the Internet outage, not IPv6. Its
		 * entry is ended (it had no end: "IPv6 down" for the rest of the
		 * report, and no "back" after the message that was sent) */
		C.emit('info', 'wan', 'ipv6', 'v6_up', { dur: now() - wanst.v6_down, all_down: true });
		wanst.v6_down = null;
	}
}

look_again = check_wan_down;

/* ------------------------------------------------- ping data from collectd */

/*
 * The collectd ping plugin (luci-app-statistics) pings the configured hosts
 * once a second and reports per collectd interval: average RTT (ping),
 * lost fraction (ping_droprate) and RTT standard deviation (ping_stddev).
 * Live values come from the unixsock plugin; without it the RRD files are
 * read, which lag behind by the rrdtool cache time.
 */

function collectd_ping() {
	let w = C.cfg.wan;
	if (w.collectd_socket && fs.stat(w.collectd_socket)) {
		let r = cd_unixsock(w.collectd_socket);
		/* (cleared again: a socket that failed once, e.g. while collectd
		 * restarted, was shown as failing for good) */
		source.sock_error = r.error;
		if (!r.error) return { type: 'unixsock', hosts: r.hosts };
	}
	else source.sock_error = null;
	if (fs.stat(w.rrd_dir)?.type == 'directory') {
		let r = cd_rrd(w.rrd_dir);
		return r.error ? { type: null, error: r.error } : { type: 'rrd', hosts: r.hosts };
	}
	return { type: null, error: 'no_collectd' };
}

/* collectd sends one ping (or none) per reading: loss is 0 or 100 %, no jitter */
function ping_coarse() {
	let n = C.cfg.wan.ping_per_read;
	return n != null && n < 2;
}

function gateway_ip() {
	return C.cfg.wan.gateway || C.cfg.wan.gw || default_gateway(C.cfg.wan.device) || default_gateway(null);
}

/* the trouble of a target as the run before this one left it: over by the first
 * reading of this run, or no trouble any more by the limits just saved, it had
 * no end (see boot.uc left_open) */
function target_resume(t) {
	t.asked = true;
	let was = null;
	/* (the gateway: known by its address only while the WAN is down) */
	for (let src in uniq_list([ t.label, 'gateway' ]))
		for (let typ in [ 'target_fail', 'target_degraded' ]) {
			let e = C.left_open?.(typ, 'target_ok', src);
			if (e && (src == t.label || e.d?.host == t.host) && (!was || e.ts > was.ts)) was = e;
		}
	if (!was) return;
	t.state = (was.type == 'target_fail') ? 'fail' : 'warn';
	t.since = t.bad_since = was.ts;
	t.bad_src = was.src;
	if (t.state == 'fail') t.lost_n = 1;
}

/* one read of collectd's ping values (host -> { ts, ping, ping_droprate,
 * ping_stddev }): the targets' levels, their events, "Internet down" */
function ping_judge(hosts) {
	let gw = gateway_ip(), t_now = now();
	let seen = {}, changed = [];
	for (let host, v in hosts) {
		if (!valid_host(host)) continue;
		seen[host] = true;
		let t = targets[host] ??= { host, state: 'ok', since: t_now, res: null, last_ts: null,
			fam: (index(host, ':') >= 0) ? 6 : 4 };
		t.active = true;
		t.label = (host == gw) ? 'gateway' : host;
		t.own = own_host(host);

		/* collectd reports once per its interval: only new values count */
		/* (nor an older one: the socket failed once and the RRD files, which lag
		 * behind, were read instead - a loss from two minutes ago was logged as a
		 * new one. last_ts after now: the clock was set back) */
		if (v.ts == t.last_ts || (t.last_ts != null && v.ts < t.last_ts && t.last_ts <= t_now + 1)) {
			/* no new value for a long time: collectd stopped or the host vanished */
			if (t.res && t_now - t.res.ts > 300) t.res = null;
			continue;
		}
		t.last_ts = v.ts;
		/* the first reading of this run may be the last one of a collectd
		 * that stopped hours ago (its RRD files stay): judged, a loss in it was
		 * "not responding" and "Internet down", dated back to then */
		if (t_now - v.ts > 300) {
			/* (or one of the seconds before the clock was set) */
			if (t.res && t_now - t.res.ts > 300) t.res = null;
			t.seen ??= v.ts;
			continue;
		}
		/* last_ts as collectd gave it, to know the same reading again; seen is
		 * moved with the clock (wan_shift): a target that failed while the clock
		 * was set at the boot was "not measured any more" */
		t.seen = v.ts;
		let loss = (v.ping_droprate != null) ? round(v.ping_droprate * 100, 0) : null;
		/* a reading without a value: the one before it does not stand for ever */
		if (loss == null && v.ping == null) {
			if (t.res && t_now - t.res.ts > 300) t.res = null;
			continue;
		}
		/* one ping per reading (see ping_coarse): its stddev is always 0 - no
		 * jitter was measured, it is no "0 ms" */
		let coarse = ping_coarse();
		/* jitter to 0.01 ms: a stable line's few hundredths all came out as 0 */
		let res = { loss: loss ?? 0, rtt: round(v.ping, 1), jitter: coarse ? null : round(v.ping_stddev, 2), ts: v.ts };
		t.res = res;
		/* this router itself: shown, never judged */
		if (t.own) {
			/* (an address the router got only now: "not responding" until
			 * then, which had no end) */
			if (t.state != 'ok') {
				C.emit('info', 'wan', t.bad_src ?? t.label, 'target_ok', { host, dur: t_now - (t.bad_since ?? t.since),
					fam: (t.fam == 6) ? 6 : null, no_data: true });
				t.since = t_now;
				t.bad_since = t.bad_src = null;
			}
			t.state = 'ok';
			t.lost_n = 0;
			continue;
		}

		if (!t.asked) target_resume(t);
		t.lost_n = (res.loss >= 100) ? (t.lost_n ?? 0) + 1 : 0;
		let lvl = target_level(res);
		/* one ping lost of the one sent in this reading: a lost ping, not a
		 * host that stopped answering - "not responding" only when the next
		 * reading lost its ping too */
		if (coarse && lvl == 'fail' && t.lost_n < 2) { lvl = 'warn'; res.one = true; }
		push(changed, { t, lvl, res, v });
	}

	/* the levels of all targets first, then the events: judged one by one, the
	 * first of two targets that both lost in this reading saw the other still
	 * "ok" - "1.1.1.1: the other targets answer: this host, not the line" in
	 * the same second as "8.8.8.8: not responding" and "Internet down" */
	for (let x in changed) x.t.new_lvl = x.lvl;
	/* only this target loses, the others (of the same family) answered every
	 * ping of the same reading: that host, not the line. Looked at with each
	 * reading: a loss that spreads to the others is the line's */
	let alone = (t, v) => {
		let n = 0;
		for (let k, y in targets) {
			if (y == t || !y.active || y.own || y.fam != t.fam || !y.res) continue;
			if (y.res.loss > 0 || (y.new_lvl ?? y.state) != 'ok') return 0;
			/* (a value of another reading says nothing about this one) */
			if (absf(y.res.ts - v.ts) <= max(10, (C.cfg.wan.ping_read_s ?? 30) / 2)) n++;
		}
		return n;
	};
	/* the ISP's gateway: did the targets behind it lose (or lag) in the same
	 * reading, too? What passes through a router without loss is not hurt by it
	 * being too busy to answer pings itself */
	let behind = (t, v) => {
		let o = { n: 0, lost: 0, lag: 0 };
		for (let k, y in targets) {
			if (y == t || !y.active || y.own || y.label == 'gateway' || y.fam != t.fam || !y.res) continue;
			if (absf(y.res.ts - v.ts) > max(10, (C.cfg.wan.ping_read_s ?? 30) / 2)) continue;
			o.n++;
			if (y.res.loss > 0) o.lost++;
			else if ((y.new_lvl ?? y.state) != 'ok') o.lag++;
		}
		return o;
	};
	for (let x in changed) {
		let t = x.t, lvl = x.lvl, res = x.res, v = x.v;
		let single = (lvl != 'ok' && res.loss > 0) ? alone(t, v) : 0;
		t.lone = single > 0;
		if (lvl != t.state) {
			let fam = (t.fam == 6) ? 6 : null;
			if (t.state == 'ok') { t.bad_since = t_now; t.bad_src = t.label; }
			if (lvl == 'ok') {
				/* since it was last ok, not since the level last changed ("not
				 * responding" for 10 min, then slow for 30 s: "ok after 30 s"),
				 * and under the name its trouble has: a gateway that changed
				 * with the reconnect is another name now, and the end of the
				 * fault that was sent never was */
				let dur = t_now - (t.bad_since ?? t.since);
				C.emit('info', 'wan', t.bad_src ?? t.label, 'target_ok', { host: t.host, dur, loss: res.loss, rtt: res.rtt, fam,
					/* the trouble was one reading: how long it really lasted is not known */
					...((dur <= (C.cfg.wan.ping_read_s ?? 30) + 15) ? { read_s: C.cfg.wan.ping_read_s ?? 30 } : {}) });
				t.bad_since = t.bad_src = null;
			}
			else {
				/* one far host not answering while the others (of the same
				 * family, the gateway among them) do is that host or its ICMP
				 * limit, not the line: a warning, said so */
				let others = 0;
				for (let k, y in targets)
					if (y != t && y.active && !y.own && y.fam == t.fam && y.res && (y.new_lvl ?? y.state) == 'ok') others++;
				let lone = lvl == 'fail' && others > 0;
				if (lvl != 'fail') others = single;
				/* the line's load in the seconds of this reading (D1) */
				let ld = (res.loss > 0) ? wan_load_at(v.ts - (C.cfg.wan.ping_read_s ?? 30), v.ts + 1) : null;
				C.emit((lvl == 'fail' && !lone) ? 'err' : 'warn', 'wan', t.bad_src ?? t.label, lvl == 'fail' ? 'target_fail' : 'target_degraded',
					{ host: t.host, loss: res.loss, rtt: res.rtt, jitter: res.jitter, why: target_why(res), fam,
						...((lone || t.lone) ? { others_ok: others } : {}),
						...((t.label == 'gateway') ? { far: behind(t, v) } : {}),
						/* (some of the others lost a ping too: the line may have a part in it) */
						...((lone && !t.lone) ? { multi: 1 } : {}),
						...(res.one ? { one: true, read_s: C.cfg.wan.ping_read_s ?? 30 } : {}),
						...(ld ? { load: ld } : {}) }, v.ts);
			}
			/* a loss started: one snapshot of the path (not for one lost ping) */
			if (lvl != 'ok' && target_why(res) == 'loss' && !res.one) {
				let tt = trace_target(t);
				trace_request(tt.host, tt.label, lvl == 'fail' ? 'target_fail' : 'target_degraded', v.ts);
			}
			t.state = lvl;
			t.since = t_now;
		}
	}
	for (let x in changed) delete x.t.new_lvl;
	for (let k, t in targets)
		if (!seen[k]) t.active = false;

	check_wan_down();
}

/* a target in trouble that is measured no more (taken out of collectd, or
 * collectd stopped): its "not responding" had no end, and the report counted
 * the loss up to now. An Internet outage in progress is ended by the first
 * values again (check_wan_down) */
function ping_gone() {
	if (wanst.down != null) return;
	let t_now = now();
	for (let k, t in targets) {
		if (t.state == 'ok' || (t.active && t.res) || t_now - (t.seen ?? t.last_ts ?? t.since) <= PING_GONE) continue;
		let from = t.bad_since ?? t.since, last = t.seen ?? t.last_ts;
		C.emit('info', 'wan', t.bad_src ?? t.label, 'target_ok', { host: t.host, dur: max(0, (last ?? t_now) - from),
			fam: (t.fam == 6) ? 6 : null, no_data: true }, (last != null) ? last + 1 : null);
		t.state = 'ok';
		t.since = t_now;
		t.lost_n = 0;
		t.bad_since = t.bad_src = null;
	}
}

function sample_pings() {
	if (!C.cfg.wan.enabled) return;
	let r = collectd_ping();
	source.type = r.type;
	source.error = r.error;
	source.ping_plugin = C.cfg.wan.ping_plugin;
	if (!r.hosts) {
		for (let k, t in targets) t.active = false;
		ping_gone();
		return;
	}
	ping_judge(r.hosts);
	ping_gone();
}

/* ----------------------------------------------------------- WAN session */

/* netifd status of the WAN interface: up/down, session uptime, address */
function wan_session(st) {
	let up = st.up === true;
	let upt = (type(st.uptime) == 'int' || type(st.uptime) == 'double') ? st.uptime : null;
	let ip = st['ipv4-address']?.[0]?.address;
	let iface = C.cfg.wan.interface, t = now();

	if (wansess.up != null) {
		if (wansess.up && !up) {
			C.emit('err', 'wan', 'netifd', 'wan_if_down', { iface, prev: wansess.uptime });
		}
		else if (!wansess.up && up) {
			/* down since the collector started (at boot it starts before
			 * PPPoE / DHCP is up): no fault was logged, so coming up is no
			 * recovery - it was a warning, which kept the WAN card yellow for
			 * the first 15 min after every reboot and counted a reconnect */
			let first = !wansess.was_up;
			if (!first) wansess.reconnects++;
			C.emit(first ? 'info' : 'warn', 'wan', 'netifd', 'wan_if_up', { iface, dur: t - wansess.since, ip, ...(first ? { first: true } : {}) });
		}
		else if (up && upt != null && wansess.uptime != null && upt < wansess.uptime) {
			/* went down and up again between two checks (PPPoE / DHCP session restart) */
			wansess.reconnects++;
			C.emit('warn', 'wan', 'netifd', 'wan_reconnect', { iface, prev: wansess.uptime, ip });
		}
		if (up && ip && wansess.ip && ip != wansess.ip)
			C.emit('info', 'wan', 'netifd', 'wan_ip_change', { iface, from: wansess.ip, to: ip });
	}

	/* (a session that restarted between two checks is a new one too) */
	if (up != wansess.up || (up && upt != null && wansess.uptime != null && upt < wansess.uptime)) wansess.since = t;
	if (up) wansess.was_up = true;
	wansess.up = up;
	wansess.uptime = up ? upt : null;
	wansess.proto = st.proto;
	if (ip) wansess.ip = ip;
}


/* ------------------------------------------------------------ IPv6 (WAN) */

/*
 * odhcp6c reports to netifd, so the DHCPv6 interface (wan6, or wan_6 when
 * IPv6 is set to "auto" on wan) shows what it got: the delegated prefix
 * (ipv6-prefix, what the LAN addresses come from) and the default route,
 * which comes from the ISP's router advertisement. Logged:
 *   v6_if_down / v6_if_up   - the interface (DHCPv6 session) went down
 *   v6_pd_lost / v6_pd_back - the delegated prefix vanished (LAN has no IPv6)
 *   v6_pd_change            - a new prefix: LAN devices renumber, open
 *                             connections over IPv6 break
 *   v6_no_route / v6_route_back - no default route for ra_after s: the
 *                             ISP's router advertisements stopped
 * Only what was seen once is missed: an ISP without IPv6 is not a fault.
 */

function v6_prefixes(st) {
	let out = [];
	for (let p in (st['ipv6-prefix'] ?? []))
		if (p?.address && p.mask != null) push(out, `${p.address}/${p.mask}`);
	return sort(out);
}

function v6_session(st) {
	let t = now(), iface = v6s.iface;
	let up = st.up === true;
	let pd = up ? v6_prefixes(st) : [];
	let addr = st['ipv6-address']?.[0];
	let gw = null;
	for (let r in (st.route ?? []))
		if ((r.target == '::' || r.target == '::/0') && r.mask == 0) { gw = r.nexthop ?? '::'; break; }

	if (v6s.up != null) {
		if (v6s.up && !up) {
			C.emit('warn', 'wan', 'ipv6', 'v6_if_down', { iface, prev: v6s.prefixes });
		}
		else if (!v6s.up && up) {
			/* down since the start (the router is booting): it did not come
			 * back, it came up (as wan_if_up) */
			let first = !v6s.was_up;
			if (!first) v6s.reconnects++;
			C.emit('info', 'wan', 'ipv6', 'v6_if_up', { iface, dur: t - v6s.since, ...(first ? { first: true } : {}) });
		}
	}
	if (up != v6s.up) v6s.since = t;
	if (up) v6s.was_up = true;

	if (up && v6s.up != null) {
		let had = v6s.prefixes ?? [];
		/* back after a loss: reported by v6_pd_back below (with "same"), not
		 * a second time as a change */
		if (length(pd) && length(had) && v6s.pd_lost == null && join(' ', pd) != join(' ', had))
			C.emit('warn', 'wan', 'ipv6', 'v6_pd_change', { iface, from: had, to: pd });
		/* gone at two readings in a row: right after a reconnect odhcp6c reports
		 * the address and the route first, the prefix a moment later */
		else if (!length(pd) && length(had) && v6s.pd_lost == null && v6s.pd_miss == null) v6s.pd_miss = t;
		else if (!length(pd) && length(had) && v6s.pd_lost == null) {
			v6s.pd_lost = v6s.pd_miss;
			v6s.pd_prev = had;
			C.emit('warn', 'wan', 'ipv6', 'v6_pd_lost', { iface, prev: had }, v6s.pd_lost);
		}
		if (length(pd) && v6s.pd_lost != null) {
			C.emit('info', 'wan', 'ipv6', 'v6_pd_back', { iface, dur: t - v6s.pd_lost, prefix: pd,
				same: join(' ', pd) == join(' ', v6s.pd_prev ?? []) });
			v6s.pd_lost = null;
		}
	}
	if (length(pd) || !up) v6s.pd_miss = null;
	/* (lost before this run began, see boot.uc left_open) */
	if (length(pd) && !v6s.pd_seen) {
		let was = C.left_open?.('v6_pd_lost', 'v6_pd_back', 'ipv6');
		if (was) C.emit('info', 'wan', 'ipv6', 'v6_pd_back', { iface, dur: t - was.ts, prefix: pd, same: join(' ', pd) == join(' ', was.d?.prev ?? []) });
	}
	if (length(pd)) { v6s.pd_seen = true; v6s.prefixes = pd; }
	else if (!up) {
		/* (the session is down: that entry goes on instead; without this end
		 * the lost prefix stayed "lost" for the rest of the report) */
		if (v6s.pd_lost != null) C.emit('info', 'wan', 'ipv6', 'v6_pd_back', { iface, dur: t - v6s.pd_lost, prefix: [], down: true });
		v6s.pd_lost = null;
	}
	else if (v6s.pd_lost == null && v6s.pd_miss == null) v6s.prefixes = pd;

	/* default route from the router advertisement */
	if (up && v6s.route_seen && gw == null) {
		v6s.route_lost ??= t;
		if (!v6s.nr_logged && t - v6s.route_lost >= C.cfg.wan.ra_after) {
			v6s.nr_logged = true;
			C.emit('warn', 'wan', 'ipv6', 'v6_no_route', { iface, after: t - v6s.route_lost }, v6s.route_lost);
		}
	}
	if (gw != null) {
		let was = v6s.route_seen ? null : C.left_open?.('v6_no_route', 'v6_route_back', 'ipv6');
		if (v6s.nr_logged || was) C.emit('info', 'wan', 'ipv6', 'v6_route_back', { iface, dur: t - (was?.ts ?? v6s.route_lost), gw });
		v6s.route_lost = null;
		v6s.nr_logged = false;
		v6s.route_seen = true;
	}
	if (!up) {
		if (v6s.nr_logged) C.emit('info', 'wan', 'ipv6', 'v6_route_back', { iface, dur: t - v6s.route_lost, down: true });
		v6s.route_lost = null;
		v6s.nr_logged = false;
	}

	v6s.up = up;
	v6s.route = gw;
	v6s.addr = addr ? `${addr.address}/${addr.mask}` : null;
	v6s.proto = st.proto;
	v6s.uptime = up ? st.uptime : null;
}

function v6_out() {
	if (!C.cfg.wan.ipv6) return null;
	let c6 = fam_count(6), c4 = fam_count(4);
	let o = { iface: v6s.iface, found: v6s.found, up: v6s.up, since: v6s.since, uptime: v6s.uptime, proto: v6s.proto,
		prefixes: v6s.prefixes, addr: v6s.addr, route: v6s.route, pd_seen: v6s.pd_seen, route_seen: v6s.route_seen,
		pd_lost: v6s.pd_lost, route_lost: v6s.nr_logged ? v6s.route_lost : null, down: wanst.v6_down,
		targets: c6.all, targets_ok: c6.all - c6.failed, v4_targets: c4.all, reasons: [] };
	/* (as wan_down in the collector: only while IPv6 targets have values) */
	if (wanst.v6_down != null && c6.all) push(o.reasons, { c: 'v6_down', since: wanst.v6_down });
	if (v6s.found && v6s.up === false && v6s.pd_seen) push(o.reasons, { c: 'v6_if_down', iface: v6s.iface, since: v6s.since });
	if (v6s.pd_lost != null) push(o.reasons, { c: 'v6_pd_lost', since: v6s.pd_lost });
	if (v6s.nr_logged) push(o.reasons, { c: 'v6_no_route', since: v6s.route_lost });
	return o;
}


/* netifd status of a logical interface (testing: a JSON file in env) */
function iface_status(name, env) {
	let f = getenv(env);
	if (f) {
		try { return json(fs.readfile(f) || 'null'); } catch (e) { return null; }
	}
	if (NO_UBUS) return null;
	try {
		let ubus_conn = C.ubus();
		return ubus_conn?.call(`network.interface.${name}`, 'status');
	}
	catch (e) {
		C.ubus_drop();
		return null;
	}
}

function wan_status() {
	return iface_status(C.cfg.wan.interface, 'ISP_TESTER_WANSTATUS');
}

/* -------------------------------------------------------------------- DNS */

/*
 * DNS of the router, from dnsmasq itself - no own resolver test:
 *   - ubus "dnsmasq metrics" every tick: queries forwarded upstream,
 *     answered from the cache / locally, and dns_unanswered (forwarded,
 *     but no server answered: timeout). A share of unanswered queries of
 *     warn_pct % or more within a minute (at least min_queries forwarded)
 *     is "DNS failing"; it ends when the share stays below half of it.
 *   - per upstream server: SIGUSR1 makes dnsmasq write its statistics to
 *     the system log ("server 1.1.1.1#53: queries sent 120, retried 3,
 *     failed 0, nxdomain replies 4, avg. latency 18ms"); sent every dump s
 *     (5 lines or so in the log), read by read_log. Retried = no answer in
 *     time, failed = SERVFAIL / REFUSED.
 */
const DNS_WIN = 60;
const DNS_QUIET = 600;
let dns = { ok: null, err: null, prev: null, win: [], bad: false, since: null, max_pct: 0, last: null,
	srv: {}, raw: {}, raw_prev: {}, srv_bad: {}, dump_ts: 0, dump_got: null, pids: [] };

function dnsmasq_metrics() {
	let f = getenv('ISP_TESTER_DNSMASQ');
	if (f) {
		let j;
		try { j = json(fs.readfile(f) || 'null'); } catch (e) { j = null; }
		return (type(j) == 'object') ? j : null;
	}
	if (NO_UBUS) return null;
	try {
		let ubus_conn = C.ubus();
		let sum = null;
		/* one object per dnsmasq instance */
		for (let o in C.ubus_objects(/^dnsmasq(\.|$)/)) {
			let r = ubus_conn.call(o, 'metrics');
			r = r?.metrics ?? r;
			if (type(r) != 'object') continue;
			sum ??= {};
			for (let k, v in r) if (type(v) == 'int') sum[k] = (sum[k] ?? 0) + v;
		}
		return sum;
	}
	catch (e) {
		/* a broken connection is opened again next time, as in iface_status */
		C.ubus_drop();
		return null;
	}
}

/* the dump in the log, one line per upstream server (read_log). Kept per
 * dnsmasq instance (pid + server): with several instances (a second one for
 * a guest network, an IPTV VLAN...) the lines of the same server overwrote
 * each other, and the next dump's difference mixed the counters of two
 * instances - a false "dnsmasq restarted" or a false bad server */
/*
 * Which upstream servers are judged: dnsmasq lists every server it knows
 * (also ones from DHCP on other interfaces, a VPN, a second instance), and
 * servers nobody set showed up. Only the DNS of the WAN: the ones entered on
 * the WAN interface (and its IPv6 one), or, when none were entered, the ones
 * the ISP gave it (netifd's dns-server). null = not known yet: all shown.
 */
const dns_norm = ip_norm;

function dns_allowed() {
	let w6 = C.cfg.wan.interface6 || v6s.iface;
	let set = wan_dns_set(uniq_list([ C.cfg.wan.interface, w6 ]));
	let src = 'wan';
	if (!length(set)) {
		src = 'isp';
		for (let st in [ wan_status(), w6 ? iface_status(w6, 'ISP_TESTER_WAN6STATUS') : null ])
			for (let x in ((type(st?.['dns-server']) == 'array') ? st['dns-server'] : []))
				push(set, x);
		/* netifd lists none while the WAN is down: the last known ones */
		if (!length(set) && dns.allow?.src == 'isp') return dns.allow;
	}
	return { src, list: uniq_list(map(set, dns_norm)) };
}

function dns_wanted(server) {
	return dns.allow == null || index(dns.allow.list, dns_norm(server)) >= 0;
}

function dns_log_line(l) {
	let m = match(l.msg, /^server ([0-9A-Fa-f.:]+)#([0-9]+): queries sent ([0-9]+), retried ([0-9]+), failed ([0-9]+)(, nxdomain replies ([0-9]+))?(, avg\. latency ([0-9]+)ms)?/);
	let old = m ? null : match(l.msg, /^server ([0-9A-Fa-f.:]+)#([0-9]+): queries sent ([0-9]+), retried or failed ([0-9]+)/);
	if (!m && !old) return false;
	let k = (m ?? old)[1], key = `${l.pid ?? 0}|${k}`, was = dns.raw[key];
	dns.raw[key] = m
		? { server: k, sent: +m[3], retried: +m[4], failed: +m[5], nx: m[7] != null ? +m[7] : null, lat: m[9] != null ? +m[9] : null, ts: l.ts }
		: { server: k, sent: +old[3], retried: +old[4], failed: 0, nx: null, lat: null, ts: l.ts };
	/* several instances in procd's jails are all "dnsmasq[1]": their lines of
	 * one dump are added up, whatever order they come in */
	if (was && l.pid == 1) {
		let x = dns.raw[key], nx = max(1, x.sent), nw = max(1, was.sent);
		if (x.lat != null && was.lat != null) x.lat = (x.lat * nx + was.lat * nw) / (1.0 * (nx + nw));
		else x.lat ??= was.lat;
		for (let c in [ 'sent', 'retried', 'failed' ]) x[c] += was[c];
		if (was.nx != null) x.nx = (x.nx ?? 0) + was.nx;
	}
	dns.dump_got = now();
	return true;
}

/* after a dump: what each server did since the previous one, summed over
 * the dnsmasq instances that use it */
/* with the whole Internet gone no server answers: that is the outage, not the
 * servers. Nothing is judged, what was open is ended, and the counters start
 * anew afterwards (27.12: one outage wrote more than 100 entries) */
function dns_hold() {
	if (wanst.down == null && wansess.up !== false) {
		if (dns.held && now() - dns.held > DNS_WIN) dns.held = null;
		return dns.held != null;
	}
	if (dns.bad) {
		dns.bad = false;
		dns.quiet = null;
		C.emit('info', 'wan', 'dns', 'dns_ok', { dur: max(0, (wanst.down ?? now()) - dns.since), max_pct: dns.max_pct, no_data: true, all_down: 1 });
	}
	for (let k in keys(dns.srv_bad)) {
		delete dns.srv_bad[k];
		C.emit('info', 'wan', k, 'dns_server_ok', { server: k, no_data: true, all_down: 1 });
	}
	dns.win = [];
	dns.prev = null;
	dns.held = now();
	return true;
}

/* is it only DNS? Pings read after the first lost answer tell: they come up to
 * a minute later than dnsmasq's numbers, and until then it may be the line */
function dns_alone() {
	let any = false;
	for (let k, t in targets) {
		if (!t.active || t.own || !t.res) continue;
		any = true;
		if (t.res.ts >= dns.first_bad && t.res.loss < 100) return true;
	}
	return !any || now() - dns.first_bad > 120;
}

function dns_judge_servers() {
	if (dns.dump_got == null) return;
	dns.dump_got = null;
	let cur = dns.raw, by = {};
	dns.raw = {};
	if (dns_hold()) { dns.raw_prev = {}; return; }
	for (let key, s in cur) {
		if (!dns_wanted(s.server)) continue;
		let a = by[s.server] ??= { sent: 0, retried: 0, failed: 0, nx: null, lat: null, ts: s.ts, d: null, lw: 0, ls: 0 };
		a.sent += s.sent;
		a.retried += s.retried;
		a.failed += s.failed;
		if (s.nx != null) a.nx = (a.nx ?? 0) + s.nx;
		/* the latency of the instances, weighted by their queries */
		if (s.lat != null) { a.ls += s.lat * max(1, s.sent); a.lw += max(1, s.sent); }
		if (s.ts > a.ts) a.ts = s.ts;
		let p = dns.raw_prev[key];
		if (!p || s.sent < p.sent) continue;          /* first dump of this instance, or it restarted */
		let r = max(0, s.retried - p.retried), f = max(0, s.failed - p.failed);
		let d = a.d ??= { sent: 0, bad: 0, retried: 0, failed: 0, win: 0 };
		d.sent += s.sent - p.sent;
		d.retried += r;
		d.failed += f;
		d.bad += r + f;
		d.win = max(d.win, s.ts - p.ts);
	}
	/* kept per instance (a dump read over two ticks is judged in two
	 * parts); an instance that is gone (restarted under another pid) is
	 * forgotten */
	for (let key, s in cur) dns.raw_prev[key] = s;
	if (length(dns.pids))
		for (let key in keys(dns.raw_prev)) {
			let pid = int(split(key, '|')[0]);
			/* (1: procd runs dnsmasq in a jail with its own pid numbers. It was
			 * never among the router's pids, so the dump before was always
			 * forgotten, and a bad server was never found) */
			if (pid > 1 && index(dns.pids, pid) < 0) delete dns.raw_prev[key];
		}
	for (let k, a in by) {
		a.lat = a.lw ? round(a.ls / (a.lw * 1.0), 0) : null;
		delete a.lw;
		delete a.ls;
		dns.srv[k] = a;
		if (!a.d) continue;
		let worse = a.d.sent >= 10 && a.d.bad * 100 >= a.d.sent * C.cfg.dns.warn_pct;
		if (worse && !dns.srv_bad[k]) {
			dns.srv_bad[k] = true;
			/* (logged by the run before this one: found again only with the second
			 * dump, 5 min after Save & Apply - it was logged and sent once more) */
			if (!C.left_open?.('dns_server_bad', 'dns_server_ok', k)) C.emit('warn', 'wan', k, 'dns_server_bad', { server: k, ...a.d, lat: a.lat });
		}
		/* (bad before this run began: its first dumps came after it was good again) */
		else if (!worse && a.d.sent >= 5 && (dns.srv_bad[k] || C.left_open?.('dns_server_bad', 'dns_server_ok', k))) {
			delete dns.srv_bad[k];
			C.emit('info', 'wan', k, 'dns_server_ok', { server: k, ...a.d, lat: a.lat });
		}
	}
}

function sample_dns() {
	if (!C.cfg.dns.enabled) return null;
	let t = now(), m = dnsmasq_metrics(), hold = dns_hold();
	if (m == null) {
		dns.err = 'no_metrics';
		dns.prev = null;
	}
	else {
		dns.err = null;
		let cur = { fwd: m.dns_queries_forwarded ?? 0, local: (m.dns_local_answered ?? 0) + (m.dns_auth_answered ?? 0),
			stale: m.dns_stale_answered ?? 0, unans: m.dns_unanswered, cache: m.dns_cache_inserted ?? 0 };
		let p = dns.prev;
		if (p && cur.fwd >= p.fwd && cur.local >= p.local)
			push(dns.win, { ts: t, fwd: cur.fwd - p.fwd, local: cur.local - p.local, stale: max(0, cur.stale - p.stale),
				unans: (cur.unans != null && p.unans != null) ? max(0, cur.unans - p.unans) : null });
		dns.prev = cur;
		dns.has_unans = cur.unans != null;
	}
	dns.win = filter(dns.win, (x) => t - x.ts < DNS_WIN && x.ts <= t);

	let s = { fwd: 0, local: 0, stale: 0, unans: 0, n: length(dns.win) };
	for (let x in dns.win) { s.fwd += x.fwd; s.local += x.local; s.stale += x.stale; s.unans += x.unans ?? 0; }
	/* 100.0: two ints are divided as integers in ucode, 9.9 % would be 9 and
	 * stay below a warning at 10 % */
	/* (the answer that did not come is counted a while after its query: 3
	 * queries and 5 given up in one minute were "167 % without an answer") */
	let pct = (s.fwd > 0) ? min(100, round(s.unans * 100.0 / s.fwd, 0)) : 0;
	dns.last = { ...s, pct, q: s.fwd + s.local };

	if (!(s.unans > 0)) dns.first_bad = null;
	if (dns.has_unans && s.n && !hold) {
		if (!dns.bad && s.unans > 0) dns.first_bad ??= t;
		if (!dns.bad && s.fwd >= C.cfg.dns.min_queries && pct >= C.cfg.dns.warn_pct && !dns_alone()) dns.waiting = true;
		else if (!dns.bad && s.fwd >= C.cfg.dns.min_queries && pct >= C.cfg.dns.warn_pct) {
			dns.bad = dns.asked = true;
			dns.quiet = null;
			/* from the first interval with unanswered queries */
			dns.since = (filter(dns.win, (x) => x.unans > 0)[0] ?? dns.win[0]).ts - C.cfg.interval;

			dns.max_pct = dns.bad_pct = pct;
			C.emit('warn', 'wan', 'dns', 'dns_fail', { pct, fwd: s.fwd, unans: s.unans, win: DNS_WIN }, dns.since);
		}
		else if (dns.bad) {
			if (pct > dns.max_pct) dns.max_pct = pct;
			if (s.fwd > 0) dns.bad_pct = pct;
			/* a minute without a query shows nothing: "DNS works again" at
			 * night, and a new failure with the next query. Ended after
			 * DNS_QUIET without any, said so */
			if (s.fwd > 0) dns.quiet = null;
			else dns.quiet ??= t;
			let quiet = dns.quiet != null && (t - dns.quiet >= DNS_QUIET || t < dns.quiet);
			if ((s.fwd > 0 && pct * 2 < C.cfg.dns.warn_pct) || quiet) {
				dns.bad = false;
				dns.quiet = null;
				C.emit('info', 'wan', 'dns', 'dns_ok', { dur: t - dns.since, max_pct: dns.max_pct, ...(quiet ? { no_data: true } : {}) });
			}
		}
		/* (failing before this run began, and over when it could tell) */
		else if (!dns.asked && s.fwd >= C.cfg.dns.min_queries && pct * 2 < C.cfg.dns.warn_pct) {
			let was = C.left_open?.('dns_fail', 'dns_ok', 'dns');
			if (was) C.emit('info', 'wan', 'dns', 'dns_ok', { dur: t - was.ts, max_pct: was.d?.pct ?? 0 });
			dns.asked = true;
		}
	}

	/* the per-server dump: needs the system log */
	let dump_on = C.cfg.logread && LOGREAD && C.cfg.dns.dump > 0;
	let dump_due = dump_on && (t - dns.dump_ts >= C.cfg.dns.dump || t < dns.dump_ts);
	if (dump_due) {
		dns.dump_ts = t;
		C.cfg.dns.logqueries = dnsmasq_logqueries();
	}
	if (dump_due || dns.allow == null) dns.allow = dns_allowed();
	dump_on = dump_on && !C.cfg.dns.logqueries;
	if (dump_on && dump_due) {
		dns.pids = dnsmasq_pids();
		kill_pids('USR1', dns.pids);
	}

	/* a server not in the dumps any more (taken out of the DNS settings), or
	 * no dumps at all (switched off, dnsmasq logging every query): its last
	 * verdict is stale - a "bad" one kept the WAN card yellow until the
	 * collector restarted */
	let keep = (dump_on ? 3 * C.cfg.dns.dump : 0) + 120;
	for (let k in keys(dns.srv)) {
		let x = dns.srv[k];
		/* a server that is not the WAN's (any more): gone at once */
		/* (its warning is ended too: the entry stayed open on the timeline) */
		if (dns_wanted(k) && t - (x.ts ?? 0) <= keep) continue;
		if (dns.srv_bad[k]) C.emit('info', 'wan', k, 'dns_server_ok', { server: k, no_data: true });
		delete dns.srv[k];
		delete dns.srv_bad[k];
	}

	let srv = [];
	for (let k, x in dns.srv)
		push(srv, { server: k, sent: x.sent, retried: x.retried, failed: x.failed, lat: x.lat, ts: x.ts, d: x.d, bad: !!dns.srv_bad[k] });
	/* without statistics for a minute (dnsmasq's ubus object gone) a DNS
	 * failure in progress cannot end: not shown as going on for good; it is
	 * ended (dns_ok) by the first statistics again */
	return { err: dns.err, unans: dns.has_unans, bad: dns.bad && s.n > 0,
		/* of the last minute with queries: a quiet one read "0% get no answer" */
		bad_pct: dns.bad ? dns.bad_pct : null, since: dns.since, last: dns.last, servers: srv,
		dump: dump_on ? C.cfg.dns.dump : 0, logqueries: !!C.cfg.dns.logqueries, warn_pct: C.cfg.dns.warn_pct,
		only: dns.allow?.list, only_src: dns.allow?.src };
}


/* the DHCPv6 interface: as set, else wan6 or <wan>_6 (IPv6 "auto" on wan) */
function refresh_wan6() {
	if (!C.cfg.wan.enabled || !C.cfg.wan.ipv6) return;
	/* no DHCPv6 interface (an ISP without IPv6, IPv6 switched off): looked
	 * for once a minute, not with two failing ubus calls on every tick */
	if (!v6s.found && v6s.next_m != null && mono() < v6s.next_m) return;
	let names = C.cfg.wan.interface6 ? [ C.cfg.wan.interface6 ] : uniq_list([ v6s.iface, 'wan6', `${C.cfg.wan.interface}_6` ]);
	/* the first one that is up; none: the first there is. OpenWrt's default
	 * config has a "wan6" that never comes up where the ISP gives IPv6 over
	 * PPPoE (wan_6): IPv6 worked and the card said "wan6 down" */
	let pick = null;
	for (let n in names) {
		if (!n) continue;
		let st = iface_status(n, 'ISP_TESTER_WAN6STATUS');
		if (type(st) != 'object') continue;
		pick ??= [ n, st ];
		if (st.up === true) { pick = [ n, st ]; break; }
	}
	if (pick) {
		let n = pick[0], st = pick[1];
		/* wan_6 (IPv6 over PPPoE) is gone from netifd while the session is
		 * down, and the unused wan6 of the default config is all there is:
		 * "wan6 went down", which never was up */
		if (v6s.was_up && v6s.iface && st.up !== true) n = v6s.iface;
		v6s.iface = n;
		v6s.found = true;
		v6_session(st);
		return;
	}
	/* gone, also at the next look a minute later, and netifd does answer:
	 * taken out of the network settings. Its session is down then - what was
	 * open (no prefix, no route) kept the WAN card yellow for good */
	if (!v6s.found && v6s.up && length(C.ubus_objects(/^network\.interface\./) ?? [])) v6_session({ up: false });
	v6s.found = false;
	v6s.next_m = mono() + 60;
}

function refresh_wan_device() {
	if (!C.cfg.wan.enabled || !C.cfg.wan.interface) return;
	let st = wan_status();
	if (type(st) != 'object') return;

	wan_session(st);

	/* the physical port (for ethtool -m): without the VLAN, not pppoe-* */
	if (valid_dev(st.device)) {
		wansess.dev = st.device;
		/* the WAN on a VLAN of the bridge: the port is the one in that VLAN
		 * towards the ISP, not the bridge that is left when ".10" is cut off.
		 * Asked again once a minute; not known (two ports fit) = none */
		if (st.device != wansess.phys_of || mono() - (wansess.phys_m ?? 0) >= 60) {
			let f = uplink_find(st.device);
			/* (the VLAN gone from its port for a moment: still that port) */
			if (f.dev || st.device != wansess.phys_of || f.why != 'vlan_empty') wansess.phys = f.dev;
			wansess.bridged = f.br != null;
			wansess.phys_of = st.device;
			wansess.phys_m = mono();
		}
		/* a session on top of it (pppoe-wan), with a device of its own */
		wansess.over = match(st.proto ?? '', /^ppp/) != null || (!!st.l3_device && st.l3_device != st.device);
	}

	if (st.up === false) return;      /* keep last known device / gateway while WAN is down */
	let dev = st.l3_device ?? st.device ?? '';
	if (C.cfg.wan.auto_device && valid_dev(dev)) C.cfg.wan.device = dev;

	/* the gateway is wanted with a device override too */
	let gw = null;
	for (let r in (st.route ?? []))
		if (r.target == '0.0.0.0' && r.mask == 0 && r.nexthop && r.nexthop != '0.0.0.0') { gw = r.nexthop; break; }
	gw ??= st['ipv4-address']?.[0]?.ptpaddress;
	C.cfg.wan.gw = valid_host(gw) ? gw : null;
}

/* the clock was stepped while not trusted (see clock.uc clk_fix): the wall
 * times noted since the start move with it, so durations stay right */
function wan_shift(by) {
	let mv = (o, ks) => { for (let k in ks) if (type(o[k]) == 'int' || type(o[k]) == 'double') o[k] += by; };
	for (let h, t in targets) {
		mv(t, [ 'since', 'bad_since', 'seen' ]);
		/* the last reading too: its old time beside the moved ring made the next
		 * reading's load an average over the whole step */
		if (t.res) mv(t.res, [ 'ts' ]);
	}
	mv(wansess, [ 'since' ]);
	mv(v6s, [ 'since', 'pd_lost', 'pd_miss', 'route_lost' ]);
	mv(wanst, [ 'down', 'v6_down', 'v6_gone', 'first', 'alone' ]);
	mv(bloat, [ 'since', 'peak_saved' ]);
	mv(sfp, [ 'los_since', 'drop_since', 'alarm_since', 'gone_since', 'ts' ]);
	mv(dns, [ 'since', 'dump_ts', 'quiet', 'held', 'first_bad' ]);
	mv(trace, [ 'last' ]);
	/* the reading judged last: else the next one's interval holds the step */
	for (let h in keys(bloat.seen)) if (bloat.seen[h] != null) bloat.seen[h] += by;
	/* the traffic ring and the DNS minute are kept by wall time too: a
	 * step forward would empty them, a step back keep them "in the future" */
	for (let x in bloat.ring) x[0] += by;
	for (let x in wl.ring) x[0] += by;
	if (bloat.first) bloat.first.ts += by;
	for (let x in dns.win) x.ts += by;
	/* the per-server statistics carry the time of their log line: after a
	 * step forward the servers were dropped as "no statistics any more", and
	 * the next dump's interval (new line minus old one) included the step */
	for (let k, x in dns.srv) mv(x, [ 'ts' ]);
	for (let k, x in dns.raw_prev) mv(x, [ 'ts' ]);
}

export { ip_norm, own_host, wl, wl_tick, wan_load_at, dns_norm, dns_allowed, dns_wanted, wan_init, wan_shift, targets, source, wansess, v6s, wanst, trace, bloat, sfp, dns, target_why, target_level, trace_file, trace_request, trace_target, ping_coarse, bloat_load_peak, bloat_target, bloat_tick, bloat_out, sfp_device, sample_sfp, sfp_reset, sfp_out, fam_count, check_wan_down, collectd_ping, gateway_ip, sample_pings, ping_gone, ping_judge, wan_session, v6_prefixes, v6_session, v6_out, dnsmasq_metrics, dns_log_line, dns_judge_servers, sample_dns, iface_status, wan_status, refresh_wan6, refresh_wan_device };
