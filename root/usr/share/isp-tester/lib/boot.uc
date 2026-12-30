'use strict';

/* luci-app-isp-tester: the router's start and restarts of the collector (see
 * ../collector.uc). init(ctx) gives it cfg, events(), uptime_s(), ntp(),
 * targets(), wansess() */

import { now, mono, round } from './common.uc';

let C = null;

function boot_init(ctx) { C = ctx; }

/*
 * From the boot until the clock is set (first NTP sync) and the WAN was read
 * once in full (session up, every ping target read) - at most STARTUP_MAX s
 * after the boot. Ports come up one by one, the WAN session and the pings
 * start, the bridge has no IPTV members yet: what is logged then is the
 * router starting, not a fault. Marked (d.boot = 1), info: left out of the
 * analysis ("Internet down N× while the WAN link was up"), the counts and the
 * notifications. (router_reboot's own d.boot is its boot time, not this mark.)
 */
const STARTUP_MAX = 300;
const BOOT_TYPES = { link_down: 1, link_up: 1, link_flap: 1, speed_change: 1, dev_missing: 1, dev_present: 1,
	wan_down: 1, wan_up: 1, wan_if_down: 1, wan_if_up: 1, wan_reconnect: 1, target_fail: 1, target_degraded: 1, trace: 1,
	v6_down: 1, v6_up: 1, igmp_querier: 1, igmp_no_querier: 1, igmp_no_querier_ok: 1, igmp_noquery: 1, igmp_noanswer: 1,
	stream_stall: 1, stream_resume: 1, stream_lost: 1, stream_dip: 1, port_stall: 1, port_resume: 1, out_loss: 1, errors: 1, drops: 1,
	/* every service starts at once: the CPU is busy; the multicast proxy is
	 * started again by each interface that comes up; the DNS servers and the
	 * IPv6 session answer only once the WAN is there */
	cpu_high: 1, cpu_high_ok: 1, proxy_down: 1, proxy_up: 1, proxy_restart: 1, dns_fail: 1, dns_ok: 1, dns_server_bad: 1, dns_server_ok: 1,
	v6_if_down: 1, v6_if_up: 1, v6_no_route: 1, v6_route_back: 1, v6_pd_lost: 1, v6_pd_back: 1,
	/* the first channel of a decoder that starts together with the router:
	 * the picture's packets are lost while the CPU is busy starting services */
	join_slow: 1, ts_errors: 1, stream_jitter: 1, tr290: 1, igmp_noquery_ok: 1 };
/* messages of the system log (log, d.kind) that are the start too: a client
 * asking before the line is up. (Not: out of memory, a hung network card,
 * a refused login) */
const BOOT_LOGS = { ppp_echo: 1, ppp_discovery: 1, ppp_down: 1, dhcp_fail: 1, dhcp6_fail: 1, proxy_log: 1 };

/* on = the start is going on, boot = when the router started, end = when the
 * start was over; last = the last sign of life before this boot (router_reboot) */
let su = { on: false, boot: null, end: null, last: null };

/* the router started less than STARTUP_MAX s ago: its start period begins */
function startup_init() {
	let up = C.uptime_s();
	if (up == null || up >= STARTUP_MAX) return;
	su.on = true;
	su.boot = int(now() - up);
}

/* the WAN read once in full since the boot: session up and every ping
 * target with a reading of this boot */
function wan_read() {
	if (!C.cfg.wan?.enabled) return true;
	if (C.wansess().up === false) return false;
	let n = 0;
	for (let k, x in C.targets()) {
		if (!x.active || x.own) continue;
		if (x.res?.ts == null || x.res.ts < su.boot) return false;
		n++;
	}
	return n > 0;
}

/* every tick: the start is over once the clock is set and the WAN was read.
 * True when it just ended */
function startup_check() {
	if (!su.on) return false;
	let up = C.uptime_s(), st = C.ntp().state;
	let clock_ok = st == 'synced' || st == 'off';
	if ((clock_ok && wan_read()) || up == null || up >= STARTUP_MAX) {
		su.on = false;
		su.end = now();
		return true;
	}
	return false;
}

/* an event logged now: marked as the router's start */
function boot_mark(e) {
	if (!su.on || !(BOOT_TYPES[e.type] || (e.type == 'log' && BOOT_LOGS[e.d?.kind])) || su.boot == null || e.ts < su.boot - 5) return;
	e.lvl = 'info';
	e.d.boot = 1;
}

/*
 * This router's own restart as the second router sees it: from a while before
 * its last sign of life (the stream stops when it goes down) until a few
 * minutes after its start ended - the bridge's multicast table starts empty,
 * and a channel comes back only when the decoder reports again (the next
 * query). false when this run did not start with the router.
 */
const REFILL_S = 300;
function own_restart(ts) {
	if (su.boot == null) return false;
	let from = (su.last ?? su.boot) - 180;
	let to = (su.on ? now() : (su.end ?? su.boot)) + REFILL_S;
	return ts >= from && ts <= to;
}

/*
 * The run before this one in the same boot (alive.json), when there was one:
 * a collector that was restarted (procd: crash, watchdog; settings saved)
 * found every state fresh and logged it again - a second monitor_start, the
 * link of a port that was down, the ping targets that were failing - and
 * what the first run noted before the clock was set kept the wrong time.
 */
let run = { prev: null, m0: null, by: 0, open: {} };

/* the state events: a new one is a change only against the last of its kind
 * for the same source */
const STATE_FAMILY = { target_fail: 't', target_degraded: 't', target_ok: 't', link_down: 'l', link_up: 'l',
	wan_down: 'w', wan_up: 'w', wan_if_down: 'i', wan_if_up: 'i', dev_missing: 'd', dev_present: 'd', v6_down: '6', v6_up: '6',
	igmp_no_querier: 'q', igmp_no_querier_ok: 'q', stream_start: 's', stream_off: 's', stream_lost: 's', stream_stall: 's', stream_resume: 's',
	/* the mode of a link: noted once per link, not again by a restarted run */
	/* no NTP client at all: a warning again after every Save & Apply */
	ntp_off: 'N', ntp_sync: 'N', ntp_unsync: 'N',
	duplex_half: 'H', autoneg_off: 'A', speed_low: 'S',
	/* found again by every restarted run while the fault goes on */
	proxy_down: 'p', proxy_up: 'p', dns_fail: 'D', dns_ok: 'D', dns_server_bad: 'V', dns_server_ok: 'V',
	v6_if_down: 'I', v6_if_up: 'I', v6_no_route: 'r', v6_route_back: 'r', v6_pd_lost: 'P', v6_pd_back: 'P',
	mem_low: 'm', mem_low_ok: 'm', cpu_high: 'c', cpu_high_ok: 'c', conntrack_full: 'C', conntrack_full_ok: 'C',
	sfp_los: 'L', sfp_los_ok: 'L', sfp_gone: 'G', sfp_gone_ok: 'G', sfp_rx_drop: 'R', sfp_rx_drop_ok: 'R', sfp_alarm: 'a', sfp_alarm_ok: 'a' };

/* at the start of this run: prev = alive.json of the run before in this boot
 * (with why it ended), or null */
function run_start(prev) {
	run.prev = prev;
	run.m0 = mono();
	run.by = 0;
	run.open = {};
	/* the start period goes on where that run left it */
	if (prev?.su_end != null && !prev.su_on && su.on) { su.on = false; su.end = prev.su_end; }
}

/* and once what that run noted was moved by `by` s (the clock set between the
 * two): when the router started, also for a run that began long after it. An
 * entry of the second router that comes late was a fault of its own after the
 * settings were saved, not this router's restart (own_restart) */
function boot_resume(by) {
	let p = run.prev;
	if (type(p?.su) != 'int') return;
	su.boot ??= p.su + by;
	if (!su.on) su.end = (type(p.su_end) == 'int') ? p.su_end + by : su.boot + STARTUP_MAX;
	if (type(p.su_last) == 'int') su.last = p.su_last;
}

/* the first minutes of a run that follows another run of this boot */
function restate_on() {
	return run.prev != null && run.m0 != null && mono() - run.m0 < 180;
}

/* logged already by the run before: the same state of the same source. Its
 * entry, or null */
function restated(e) {
	let f = STATE_FAMILY[e.type];
	if (!f || !restate_on()) return null;
	let up = C.uptime_s(), boot = (up != null) ? now() - up - 5 : 0, evs = C.events();
	for (let i = length(evs) - 1; i >= 0; i--) {
		let x = evs[i];
		if (x.ts < boot) break;
		if (x.host || x.src != e.src || STATE_FAMILY[x.type] != f) continue;
		return (x.type == e.type) ? x : null;
	}
	return null;
}

/* the end of a fault that the run before this one had logged: this run found
 * it going on when it started, so its own count began there - "Internet back
 * after 40 s" for an outage of an hour during which the settings were saved.
 * How long since its entry, when that is longer; else null */
const ENDS = { target_ok: 1, link_up: 1, wan_up: 1, wan_if_up: 1, dev_present: 1, v6_up: 1, v6_if_up: 1, proxy_up: 1, v6_route_back: 1, v6_pd_back: 1 };
function full_dur(e) {
	let f = STATE_FAMILY[e.type];
	if (!f || run.prev == null || e.d?.dur == null || !(ENDS[e.type] || match(e.type, /_ok$/))) return null;
	/* (known since a step of the clock, see boot_step) */
	let key = `${f}|${e.src}`, evs = C.events(), up = C.uptime_s(), known = run.open[key], from = known;
	delete run.open[key];
	let boot = (up != null) ? now() - up - 5 : 0, start = now() - (mono() - run.m0) - 2;
	for (let i = length(evs) - 1; known == null && i >= 0; i--) {
		let x = evs[i];
		if (x.ts < boot) break;
		if (x.host || x.src != e.src || STATE_FAMILY[x.type] != f) continue;
		if (ENDS[x.type] || match(x.type, /_ok$/)) break;
		/* (several levels of one trouble: from the first) */
		from = x.ts;
	}
	/* (one that began in this run is counted right) */
	if (from == null || from >= start) return null;
	let d = int(e.ts - from);
	return (d > e.d.dur) ? d : null;
}

/* a fault this run cannot see (the multicast proxy that is not there, the
 * operator's queries that stopped, a lost IPv6 prefix are missed only once they
 * were seen): the entry of the run before, when it has no end yet, else null.
 * Its end was never logged after a Save & Apply, and "back" never sent */
function left_open(type, end, src) {
	let evs = C.events(), up = C.uptime_s();
	if (run.prev == null || up == null) return null;
	for (let i = length(evs) - 1; i >= 0 && evs[i].ts >= now() - up - 5; i--) {
		let x = evs[i];
		if (x.host || x.src != src || (x.type != type && x.type != end)) continue;
		if (x.type != type) return null;
		/* (when it began, in the clock set since: see boot_step) */
		let known = run.open[`${STATE_FAMILY[type]}|${src}`];
		return (known != null) ? { ...x, ts: known } : x;
	}
	return null;
}

/*
 * A trusted clock was set by `by` s: the entries keep their old time, so a
 * fault of the run before that still goes on would last the step longer ("back
 * after 3 days"), or since this run's start only. When each of them began, in
 * the new clock.
 */
function boot_step(by) {
	let had = {}, over = {}, evs = C.events(), boot = now() - by - (C.uptime_s() ?? 0) - 5;
	for (let k in run.open) { run.open[k] += by; had[k] = true; }
	if (run.prev == null) return;
	for (let i = length(evs) - 1; i >= 0 && evs[i].ts >= boot; i--) {
		let x = evs[i], f = STATE_FAMILY[x.type], k = `${f}|${x.src}`;
		if (x.host || !f || over[k] || had[k]) continue;
		if (ENDS[x.type] || match(x.type, /_ok$/)) over[k] = true;
		else run.open[k] = x.ts + by;
	}
}

/*
 * The clock was set between the run before and this one: what that run noted
 * with the wrong clock (_fix) was never moved - it ended first, and this run,
 * started after the step, saw no step. The step, and the span of this boot
 * in the old clock (from the boot, wall time at monotonic 0, but not into the
 * boot before: its last sign of life), or null.
 */
function prev_step(off_now) {
	let p = run.prev;
	if (!p || !(type(p.off) == 'int' || type(p.off) == 'double')) return null;
	let by = int(round(off_now - p.off, 0));
	if (by < 3 && by > -3) return null;
	run.by = by;
	let lo = int(p.off), hi = ((type(p.ts) == 'int') ? p.ts : now() - by) + 120;
	if (su.last != null && su.last >= lo) lo = su.last + 1;
	return { by, lo, hi };
}

/* whether to note this run's start: not again when a run of this boot
 * started minutes ago (the first one is marked instead). The event to mark,
 * or null to log a new monitor_start */
function start_event() {
	let p = run.prev, up = C.uptime_s();
	/* (its start in the clock of then: moved by a step found since) */
	if (!p || up == null || type(p.started) != 'int' || now() - (p.started + run.by) >= 180) return null;
	let evs = C.events(), boot = now() - up - 5;
	for (let i = length(evs) - 1; i >= 0 && evs[i].ts >= boot; i--)
		if (!evs[i].host && evs[i].type == 'monitor_start') return evs[i];
	return null;
}

function boot_shift(by) {
	for (let k in [ 'boot', 'end' ]) if (su[k] != null) su[k] += by;
}

export { boot_init, STARTUP_MAX, REFILL_S, BOOT_TYPES, STATE_FAMILY, su, run, startup_init, wan_read, startup_check, boot_mark,
	own_restart, run_start, boot_resume, restate_on, restated, full_dur, left_open, boot_step, prev_step, start_event, boot_shift };
