#!/usr/bin/ucode
/*
 * luci-app-isp-tester - collector daemon
 *
 * Takes its data from what OpenWrt already provides and does not measure
 * anything itself that the system measures already:
 *   - ping loss / latency / jitter: collectd ping plugin (luci-app-statistics),
 *     live through the unixsock plugin or from the RRD files
 *   - WAN session: netifd (ubus network.interface.<wan> status)
 *   - interface counters / link state: /sys/class/net
 *   - IGMP groups: /proc/net/igmp, multicast proxy from /proc, bridge MDB
 *   - router load: /proc (only to explain problems, no graphs)
 *   - system log (logread): pppd, udhcpc, igmpproxy, kernel, dnsmasq messages
 * The IPTV bitrate is one own measurement: read from the interface
 * counters every second, which nothing in OpenWrt does. The other is the
 * picture quality (lost MPEG-TS packets), counted continuously by the small
 * helper isp-tester-tsmon (C, separate package). When the IPTV VLAN
 * is only bridged (no eth1.387 / br-lan.387 device on the router), it is read
 * from the bridge's per-VLAN counters instead (`bridge -s vlan`), and the
 * channels from the bridge's multicast database (`bridge mdb`).
 *
 * It turns state changes into events:
 *   <RUNDIR>/events.json   - event timeline (ring buffer)
 *   <RUNDIR>/history.json  - 24 h of 1-minute aggregates
 *   <RUNDIR>/samples.csv   - one row per tick (ring buffer, for export)
 *   <RUNDIR>/channels.json - IPTV channel names found in the streams (SDT)
 *   <VARDIR>/state.json    - current health + last hour for the charts (rpcd)
 * RUNDIR is in RAM unless the init script links it to a folder on USB.
 *
 * Environment overrides (used for testing off-device):
 *   ISP_TESTER_RUNDIR, ISP_TESTER_VARDIR, ISP_TESTER_SYSNET, ISP_TESTER_CONFIG
 *   (JSON file instead of UCI), ISP_TESTER_ROUTE (/proc/net/route path),
 *   ISP_TESTER_PROC (/proc), ISP_TESTER_WANSTATUS, ISP_TESTER_LOGREAD,
 *   ISP_TESTER_FETCH, ISP_TESTER_BRIDGE, ISP_TESTER_RRDTOOL, ISP_TESTER_ETHTOOL,
 *   ISP_TESTER_OSRELEASE (kernel version for the port counter drivers)
 */
'use strict';

import * as fs from 'fs';
import * as uloop from 'uloop';
import { RUNDIR, NO_UBUS, VARDIR, SYSNET, PROC, LOGREAD, MTR, TRACEROUTE, LEVEL, now, mono, num, write_atomic, round, absf, worst, kill_pids, is_collector, cut_text, csv_text, hyst_low, hyst_high, cmd_read, TSMON } from './lib/common.uc';
import { parse_log_line, cable_parse } from './lib/parsers.uc';
import { log_rule, log_again, log_restep } from './lib/logrules.uc';
import { rd, read_dev, pid_usage, read_cpus, meminfo, local_addrs, versions } from './lib/sysinfo.uc';
import { pq_init, pq_read, pq_delta, pq_sum, pq_forget, pq_link, link_news } from './lib/portq.uc';
import { pu, peak_set, peak_tick, peak_take, peak_wanted, port_use } from './lib/portu.uc';
import { TC, qdisc_devs, qdisc_tick } from './lib/qdisc.uc';
import { lm, lm_watch, lm_start, lm_take, lm_down, lm_shift } from './lib/linkmon.uc';
import { standby_init, sb_clear, sb_up, sb_down, sb_flap, sb_folds, sb_pause, sb_tick, sb_shift } from './lib/standby.uc';
import { ls, ls_start, ls_tick, ls_take, ls_stop } from './lib/logstream.uc';
import { load_config } from './lib/config.uc';
import { tstamp_off } from './lib/messages.uc';
import { zap_back, dec_off_now, late_run, iptv, zap_stats, link_mark, iptv_init, iptv_shift, vl, tsq, dec, igmp_poll, sample_proxy, dhcp_log_line, dhcp_tick, dec_poll, iptv_on, iptv_fast, chn_load, chn_name, chn_now, handle_chn_forget, iptv_fast_sample, igmp, igq, sample_iptv, tsm_poll, port_blind, port_hw } from './lib/iptv.uc';
import { up, uplink_second } from './lib/uplink.uc';
import { lease_line } from './lib/wanlease.uc';
import { outage_init, outage_load, outage_tick, outage_out, outage_log, outage_exit, outage_shift, outage_result, outage_scripted, ostate } from './lib/outage.uc';
import { repair_init, repair_tick, repair_request, repair_out, repair_exit, sim_on, sim_at } from './lib/repair.uc';
import { day_add, days_around } from './lib/journal.uc';
import { wl_tick, wan_init, wan_shift, targets, source, wansess, wanst, trace, bloat, sfp, target_why, target_level, bloat_load_peak, bloat_tick, bloat_out, sample_sfp, sfp_out, gateway_ip, sample_pings, ping_coarse, v6s, v6_out, dns_log_line, dns_judge_servers, sample_dns, refresh_wan6, refresh_wan_device } from './lib/wan.uc';
import { clock_init, clk, ntp, clk_fields, clk_check, clk_fix_events, clk_shift_hist, clk_tail, ev_resort, ntp_poll, ntp_out, clk_init } from './lib/clock.uc';
import { peer_rejudged, peer_update, peer_out_save, peer_out_load, peer_init, peer_local, peer_queue, peer_start, peer_hb, peer_tick, peer_out, peer_shift, peer_zap, peer_tv, peer_list, peer_ask } from './lib/peer.uc';
import { querier_init, querier_tick, querier_out, querier_shift, querier_none, querier_query, querier_router, querier_off } from './lib/querier.uc';
import { boot_init, su, run, startup_init, startup_check, boot_mark, own_restart, run_start, boot_resume, restated, restate_on, full_dur, left_open, boot_step, prev_step, start_event, boot_shift, STARTUP_MAX } from './lib/boot.uc';
import { tvport_init, tvport_tick, tvport_out } from './lib/tvport.uc';
import { fault_at, fault_on, fault_snoop, peer_ports } from './lib/tvfault.uc';
import { um_init, um_take, um_tick, um_shift } from './lib/usermark.uc';
import { proof_init, proof_tick, proof_event, proof_shift, proof_exit, cap_arg } from './lib/proof.uc';
import { ow_init, ow_event, ow_tick, ow_out, ow_shift, ow_exit } from './lib/outwatch.uc';
import { lab_event, lab_log, lab_init, lab_boot, lab_poll, lab_exit, lab_shift, lab_at, lab_on, lab_busy, lab_changes } from './lib/lab.uc';
import { watched, home_ports, tvtest_init, tvtest_start, tvtest_poll, tvtest_entry, tvtest_exit, tvtest_shift, tvtest_out, tvtest_mark, tvtest_busy, test_chan, test_mac } from './lib/tvtest.uc';
import { RECOVERY, notify_init, notify_known, notify_queue, notify_flush, notify_test, notify_status, notify_save, notify_load } from './lib/notify.uc';

/* ------------------------------------------------------------------ state */

let cfg = load_config();
/* the cause of an outage: the main router's, an access point has no Internet
 * of its own */
const outage_on = cfg.wan.enabled && cfg.role != 'ap' && !!cfg.outage?.enabled;
let events = [];
/* what is worth a send of its own to the other device (push_tick): an outage, or
 * the result of a long test */
let push_want = false;
function push_worth(e) {
	return (e.type == 'outage_cause' && !!e.d?.end && e.d.kind != 'partial') || (e.type == 'change_test' && e.d?.op == 'end' && !!e.d.long);
}
let history = { t: [], s: {} };
let history_min = { t: [], s: {} };
let devstate = {};      /* dev -> { prev, link, since, err_acc, drop_acc, last_err_ev, ... } */
let csv_rows = 0;
let ubus_conn = null;     /* one ubus connection, (re)opened on demand */

/* names of the ubus objects matching re; list() with a pattern would return
 * their method signatures, not their names */
let ubus_list = { ts: null, names: null, conn: null };
function ubus_objects(re) {
	/* the list of all objects is asked once a minute (and again on a new
	 * connection), not on every tick for the few dnsmasq objects in it */
	let m = mono();
	if (ubus_list.names == null || ubus_list.conn != ubus_conn || m - ubus_list.ts >= 60) {
		let l = ubus_conn?.list();
		ubus_list = { ts: m, names: (type(l) == 'array') ? l : [], conn: ubus_conn };
	}
	return filter(ubus_list.names, (n) => type(n) == 'string' && match(n, re) != null);
}
/* a cooldown since `last` is over; also when the clock was set back
 * before `last`, which would otherwise keep the events away until the
 * clock catches up (an hour back = an hour without events) */
function due(t, last, cd) {
	return t - last >= cd || t < last;
}
let csv_header = null;
let last_mono = null;
let started = now();
/* the same moment, monotonic; and when the first run of this boot started */
const started_m = mono();
let first_run = started;
let sys = { prev: null, cpu_n: 0, cpu: false, mem: false, ct: false, cpu_since: 0, mem_since: 0, ct_since: 0 };
/* tail = the last lines of the previous read (where it ended), null before
 * the first read; min_ts = with nothing to anchor on, older lines are skipped */
let logst = { tail: null, min_ts: null, step: 0, kinds: {} };
const HOSTNAME = trim(fs.readfile(`${PROC}/sys/kernel/hostname`) ?? '') || 'OpenWrt';
notify_init({ cfg, hostname: HOSTNAME });

/* ------------------------------------------------------ one collector only */

/*
 * Two collectors at once (one left from a start by hand, or by a restart
 * that did not end the old run) each logged every stream event: a pair 0-1 s
 * apart, one with the channel and one without (the second run has no helper
 * of its own), and while one saw the decoder switched off the other logged
 * a freeze ("err") at the same second. Both rewrote the same timeline.
 * The run started by procd (with its watchdog) ends the others and their
 * helpers; a run started by hand while procd's runs does not start.
 */
function other_collectors() {
	let me = fs.readlink(`${PROC}/self`), out = [];
	for (let d in (fs.lsdir(PROC) ?? [])) {
		if (!match(d, /^[0-9]+$/) || d == me) continue;
		if (is_collector(fs.readfile(`${PROC}/${d}/cmdline`))) push(out, int(d));
	}
	return out;
}

function their_helpers(pids) {
	let set = {}, out = [];
	for (let p in pids) set[p] = true;
	for (let d in (fs.lsdir(PROC) ?? [])) {
		if (!match(d, /^[0-9]+$/)) continue;
		let st = fs.readfile(`${PROC}/${d}/stat`);
		let f = st ? split(trim(substr(st, rindex(st, ')') + 2)), ' ') : null;
		if (f && set[int(f[1])]) push(out, int(d));
	}
	return out;
}

{
	let others = other_collectors();
	if (length(others)) {
		if (!getenv('ISP_TESTER_WATCHDOG')) {
			warn(`isp-tester: the collector already runs (pid ${join(', ', others)}), not starting a second one\n`);
			exit(1);
		}
		let kids = their_helpers(others);
		warn(`isp-tester: ending an older collector (pid ${join(', ', others)})\n`);
		kill_pids('TERM', others);
		kill_pids('TERM', kids);
		/* its last write of the timeline must be done before this run reads it */
		for (let i = 0; i < 10 && length(other_collectors()); i++) system('sleep 0.5');
		kill_pids('KILL', other_collectors());
	}
}

/* ----------------------------------------------------------------- events */

/* The whole list is rewritten, so a burst of events (or many in one tick)
 * would rewrite it again and again - on a USB stick that is flash wear.
 * Once the loop runs, the write is postponed by half a second and done once;
 * before that (the first events at start) it is immediate. */
let events_timer = null, loop_up = false;

/* the overview asks for the newest events every 5 s: rpcd parsed the whole
 * timeline for it (up to max_events, megabytes with a long one) each time.
 * The newest ones are written aside too, to RAM (VARDIR: no flash wear) */
const RECENT_N = 200;

/* a number that changes with every write of the timeline: the overview
 * asks with the one it has and gets the events only when it changed. It must
 * fit 32 bits: rpcd refuses a larger number for an integer argument ("invalid
 * argument"). It was time() * 1000, so every poll but the page's first one
 * failed, and new events showed up only with the whole file, every 30 s */
let events_ver = time();
try {
	let v = json(fs.readfile(`${VARDIR}/events.recent.json`) || 'null')?.ver;
	/* later than the run before, also with the clock set back */
	if (type(v) == 'int' && v >= events_ver && v < 0x7fff0000) events_ver = v + 1;
} catch (e) {}

function flush_events() {
	if (events_timer) { events_timer.cancel(); events_timer = null; }
	write_atomic(`${RUNDIR}/events.json`, sprintf('%J', events));
	let n = length(events);
	write_atomic(`${VARDIR}/events.recent.json`, sprintf('%J',
		{ total: n, ver: ++events_ver, events: (n > RECENT_N) ? slice(events, n - RECENT_N) : events }));
}

function save_events() {
	if (!loop_up) return flush_events();
	events_timer ??= uloop.timer(500, () => { events_timer = null; flush_events(); });
}

/* when the log this run knows begins (the lease of the WAN, wanlease.uc) */
let log_from = null;

/* ------------------------------------------------------------- the clock */

/*
 * Times in the log are only worth something with a synchronized clock.
 * After a reboot the router starts with the time of its newest file
 * (sysfixtime) until NTP sets it, so the first events of a boot can carry
 * a wrong time. Two sources:
 *   - the NTP client's own reports: /etc/hotplug.d/ntp/90-isp-tester notes
 *     every hotplug "ntp" event (busybox ntpd: stratum / step / unsync /
 *     periodic, chrony: stratum) in VARDIR/ntp.last and ntp.pending
 *   - a step of the clock itself: wall time minus monotonic time changes
 * Events logged by this run while the clock was not confirmed (shortly
 * after boot) are marked (_fix); when the clock is stepped they are moved by
 * the step, with the charts' points of this run, and only then written to
 * the archive. After an hour without a step they are kept as they are.
 */
/*
 * Maintenance ("I am working on the network for 30 min"): events logged
 * meanwhile are kept but flagged (m: 1) - left out of the analysis, the
 * report's counts, the cards' "problems in the last minutes" and the
 * notifications, so re-plugging cables is not an outage. Kept in VARDIR, so
 * a collector restart (saving settings) does not end it.
 */
let maint = { until: null, since: null, note: '' };
/* (also on flash, written only when somebody starts, extends or ends one:
 * working on the network often means a reboot, and the maintenance ended
 * with it - everything after it was counted and sent) */
const MAINT_KEEP = `${getenv('ISP_TESTER_ETC') || '/etc/isp-tester'}/maint.json`;

function maint_on() {
	return maint.until != null && now() < maint.until;
}

/* was the network being worked on at ts? An entry may be dated back (a stop
 * found seconds later) or come late (the second router's, kept there while the
 * cable between the two was out): judged by the time it came in, a fault of
 * an hour before the maintenance was left out of the analysis, and what
 * happened during it counted when it arrived after its end.
 * maint_last = the one that ended last; 60 s: the start of what was found
 * just as the maintenance began */
let maint_last = null;
function maint_at(ts) {
	if (maint_on() && (ts >= maint.since - 60 || now() < maint.since)) return true;
	/* it ran out, its end is noted at the next tick (up to an interval later) */
	if (maint.until != null && ts >= maint.since - 60 && ts < maint.until) return true;
	return maint_last != null && ts >= maint_last.since && ts < maint_last.until;
}

function maint_save(user) {
	write_atomic(`${VARDIR}/maint.json`, sprintf('%J', maint));
	if (maint.until == null) fs.unlink(MAINT_KEEP);
	else if (user) {
		fs.mkdir(replace(MAINT_KEEP, /\/[^\/]*$/, ''));
		write_atomic(MAINT_KEEP, sprintf('%J', maint));
	}
}

/* the clock was set: a maintenance started before the step would end at once
 * (step forward) or last for as long as the step (step back) */
function maint_shift(by) {
	if (maint.until == null || maint.abs) return;
	maint.until += by;
	maint.since += by;
	maint_save(true);
}

/* the timeline cut to max_events, the oldest first. Not what waits for the
 * clock to be set (_fix): at a start it is dated days back, before all that a
 * full timeline on a USB stick holds, and the router's restart was thrown
 * away as it was logged */
function cut_events(list) {
	let over = length(list) - cfg.max_events;
	if (over <= 0) return list;
	if (!length(filter(slice(list, 0, over), (x) => x?._fix != null))) return slice(list, over);
	return filter(list, (x) => x?._fix != null || --over < 0);
}

/* store one event (own or received from the second router). The list is
 * kept in time order: events dated back (data_gap, router_reboot, a stall
 * dated to when the data stopped, a user mark, the second router's) go to
 * their place, so the readers that stop at the first old event
 * (recent_level, count_events, dec_stream_hit, rpcd "newest first") see
 * everything that is newer. */
function store_event(e) {
	if (e.type != 'maint_start' && e.type != 'maint_end' && maint_at(e.ts)) e.m = 1;
	/* what the user brought about by hand (tvfault.uc) counts nowhere either */
	let fc = (e.type != 'iptv_test' && e.type != 'loop_test' && e.type != 'net_sim' && e.type != 'change_test' && e.type != 'maint_start' && e.type != 'maint_end' && e.type != 'user_mark') ? (fault_at(e.ts) ?? lab_at(e.ts, e.area) ?? sim_at(e.ts, e)) : null;
	if (fc != null) { e.m = 1; e.d ??= {}; e.d.fault = fc; }
	let n = length(events), i = n;
	while (i > 0 && events[i - 1].ts > e.ts) i--;
	if (i == n) push(events, e);
	else splice(events, i, 0, e);
	events = cut_events(events);
	lab_event(e);
	if (cfg.push?.enabled && !e.host && push_worth(e)) push_want = true;
	ow_event(e);
	proof_event(e);
	notify_queue(e);
}

function uptime_s() {
	return num(split(trim(fs.readfile(`${PROC}/uptime`) ?? ''), ' ')[0], null);
}

function emit(lvl, area, src, typ, data, ts) {
	/* whole seconds: one worked out with round() is a double, written as
	 * 1797000250.0, and the self-check took the timeline for a damaged file */
	let e = { ts: int(ts ?? now()), lvl, area, src, type: typ, d: data ?? {} };
	/* the clock was set back (a trusted one: nothing is moved) since the
	 * fault began: "back after -58m" */
	if (e.d.dur < 0) e.d.dur = 0;
	/* it began before the settings were saved: the whole time */
	let whole = full_dur(e);
	if (whole != null) { e.d.dur = whole; delete e.d.first; delete e.d.read_s; }
	/* logged already by the run before (this one was restarted); its end is to
	 * be sent, as the fault was */
	let was = restated(e);
	if (was) { notify_known(was); return; }
	/* the router is starting: not a fault */
	boot_mark(e);
	/* an active TV test was going on (tvtest.uc) */
	tvtest_mark(e);
	if (clk.on) e._fix = clk_fields(typ, e.d);
	/* how far its time can be trusted, for the report: known only now */
	if (lvl != 'info' || typ == 'user_mark') e.nt = ntp.state == 'synced' ? 1 : 0;
	/* the second router's copy of this DHCP entry came first: this one is kept */
	if (match(typ, /^dhcp_/))
		for (let i = length(events) - 1; i >= 0 && events[i].ts >= e.ts - 15; i--) {
			let x = events[i];
			if (x.host && x.type == typ && (x.d?.mac ?? x.src) == (e.d.mac ?? src) && x.d?.ip == e.d.ip) {
				splice(events, i, 1);
				break;
			}
		}
	store_event(e);
	peer_local(e);
	/* freezes a day, for "before and after the change" (journal.uc) */
	if (outage_on && typ == 'stream_stall' && lvl == 'err' && !e.m) day_add(e.ts, 'z');
	/* a CRC error or a dropped link on the port towards the ISP: the freezes
	 * just before it were the cable, not the operator */
	link_mark(e);

	save_events();
	peer_queue(e);
}

/* rows of samples.csv this boot wrote from t0 to t1 (old clock): their time moved
 * too, or the first rows after a boot carried the wrong clock - a sample
 * "before" the router's own restart */
function csv_shift(t0, by, t1) {
	let path = `${RUNDIR}/samples.csv`;
	let data = fs.readfile(path);
	if (data == null) return;
	let lines = split(trim(data), '\n'), n = 0;
	/* from the end, up to the first row of the boot before (see clk_tail) */
	for (let i = length(lines) - 1; i > 0; i--) {
		/* with the UTC offset, or without it (rows from an older version) */
		let m = match(lines[i], /^([0-9]{4})-([0-9]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})(([+-])([0-9]{2}):([0-9]{2}))?,/);
		if (!m) continue;
		let tm = { year: +m[1], mon: +m[2], mday: +m[3], hour: +m[4], min: +m[5], sec: +m[6] };
		let ts = m[7] ? timegm(tm) - (m[8] == '-' ? -60 : 60) * (+m[9] * 60 + +m[10]) : timelocal({ ...tm, isdst: -1 });
		if (ts == null || ts < t0 - 1 || ts > t1) break;
		t1 = ts;
		lines[i] = tstamp_off(ts + by) + substr(lines[i], m[7] ? 25 : 19);
		n++;
	}
	if (n) write_atomic(path, join('\n', lines) + '\n');
}

/* what the run before (same boot) noted before the clock was set: moved
 * now (see boot.uc prev_step), events, chart points and CSV rows */
function prev_run_fix() {
	let st = prev_step(time() - mono());
	if (st) {
		let n = clk_fix_events(st.by);
		clk_shift_hist(history, clk_tail(history.t, st.lo, st.hi), st.by);
		/* (a minute is dated to its start) */
		let nm = clk_tail(history_min.t, st.lo - st.lo % 60, st.hi);
		clk_shift_hist(history_min, nm, st.by);
		if (nm)
			write_atomic(`${RUNDIR}/history.json`, sprintf('%J', history_min));
		csv_shift(st.lo, st.by, st.hi);
		save_events();
		emit('info', 'system', 'clock', 'clock_step', { by: st.by, fixed: n, ntp: ntp.state, between: 1 });
	}
	/* what is left marked was noted with a clock that turned out right (this
	 * run has it confirmed), or this run's own step will move it */
	if (!clk.on) for (let e in events) delete e._fix;
	return st?.by ?? 0;
}

/* ----------------------------------------------------- reboots and gaps */

/*
 * "The router did not measure from X to Y": without it the ISP can say the
 * report is incomplete. The collector notes that it is alive once a minute
 * (alive.json in RUNDIR, so on USB it survives a reboot) with the kernel's
 * boot id. At start:
 *   - another boot id: the router restarted -> router_reboot (boot time from
 *     /proc/uptime) and data_gap from the last sign of life to now
 *   - same boot, a gap longer than a few intervals -> data_gap: monitoring
 *     was off (the init script marks a clean stop), or the collector died
 *   - data in RAM after a reboot: nothing survived, only router_reboot
 * While running: a tick that came far too late (blocked) -> data_gap.
 */
const ALIVE = `${RUNDIR}/alive.json`;
const STOPPED = `${VARDIR}/stopped`;
const BOOT_ID = trim(fs.readfile(`${PROC}/sys/kernel/random/boot_id`) ?? '') || null;
/* procd's watchdog timeout (set by the init script) */
const WATCHDOG = num(getenv('ISP_TESTER_WATCHDOG'), 60);
let alive_ts = 0;

/* off = wall minus monotonic time (the monotonic clock counts from the boot,
 * the same for every run of one boot): a run that starts after the clock was
 * set finds a different one, and moves what the run before it noted with the
 * wrong clock (see prev_run_fix). su / su_end = the router's start period (boot.uc) */
let su_cc = {};   /* what the run before saved (see flaps_split) */
/* a step of the clock this run has seen, while state.json (written at the end
 * of a tick) still has the times of before it: a run started in between moves
 * them. The 1 s sampler finds a step up to an interval before the next tick */
let moved = 0;
function alive_save(t) {
	alive_ts = t;
	/* the ports not read yet keep what the run before noted: the first save of
	 * a run comes before its first reading, and settings saved twice within a
	 * minute brought the flaps of the router's start back into the totals */
	let cc = { ...su_cc };
	for (let dev, ds in devstate)
		if (ds.cc_su != null) cc[dev] = ds.cc_su;
	let n = length(cc);
	write_atomic(ALIVE, sprintf('%J', { ts: t, boot_id: BOOT_ID, started, first: first_run, host: HOSTNAME,
		off: round(time() - mono(), 1), su: su.boot, su_on: su.on || null, su_end: su.end, su_last: su.last, ...(moved ? { moved } : {}), ...(n ? { su_cc: cc } : {}) }));
}

/*
 * The link changes of each port during the router's start (boot.uc su): the
 * ports come up one by one and negotiate, often more than once - that is the
 * router starting, not a fault. carrier_changes counts from the boot, so
 * the panel showed "3 flaps" four minutes after a restart. Kept apart:
 * cc_su = the port's carrier_changes when the start ended; the totals show
 * only those after it (boot_flaps = those of the start). Saved in
 * alive.json, so a collector restarted later in the same boot (settings
 * saved) still tells them apart. Unknown (a run that did not start with the
 * router and found nothing saved): all are counted, as before.
 */
function flaps_split(ds, dev, cc) {
	if (cc == null) return { after: null, boot: null };
	if (su.on) ds.cc_su = cc;
	else if (ds.cc_su == null && su_cc[dev] != null) ds.cc_su = su_cc[dev];
	/* the device came back with fresh counters */
	if (ds.cc_su != null && cc < ds.cc_su) ds.cc_su = 0;
	return { after: cc - (ds.cc_su ?? 0), boot: ds.cc_su };
}

function gap_check() {
	let t = now(), up = uptime_s(), a, prev = null;
	try { a = json(fs.readfile(ALIVE) || 'null'); } catch (e) { a = null; }
	let st;
	try { st = json(fs.readfile(`${VARDIR}/state.json`) || 'null'); } catch (e) { st = null; }
	/* a state without a time (damaged, half written by an older version) is
	 * no sign of life: t - null was taken as "silent since 1970" ('hung') */
	if (type(st?.ts) != 'int') st = null;
	if (type(a?.moved) == 'int' && a.boot_id == BOOT_ID) {
		clk_shift_hist(history, length(history.t), a.moved);
		if (st) st.ts += a.moved;
	}
	let stop = num(trim(fs.readfile(STOPPED) ?? ''), null);
	fs.unlink(STOPPED);

	/* last sign of life: alive.json, the state of the same boot, own events */
	let last = (type(a?.ts) == 'int') ? a.ts : null;
	if (st && (last == null || st.ts > last)) last = st.ts;
	for (let i = length(events) - 1; i >= 0 && i >= length(events) - 50; i--)
		if (!events[i].host && events[i].ts <= t && (last == null || events[i].ts > last)) last = events[i].ts;

	/* the clock starts behind the last sign of life (no battery: the time of
	 * the newest file on the flash): "not measured for -3 h". The end is
	 * moved with the clock (clk_fix), the length counted again then */
	let gap = (from) => max(0, t - from);
	let boot = (up != null) ? int(t - up) : null;
	let rebooted = (a?.boot_id && BOOT_ID) ? a.boot_id != BOOT_ID : (up != null && up < 900 && st == null);

	if (rebooted) {
		/* a run of an earlier boot that ended before its clock was confirmed
		 * left its events marked (_fix): a step of this boot's clock says
		 * nothing about them, they must not be moved by it */
		for (let e in events) delete e._fix;
		emit('warn', 'system', 'router', 'router_reboot', { boot, uptime: int(up ?? 0), last, ram: a == null }, boot ?? t);
		su.last = last;
		if (last != null)
			emit('info', 'system', 'collector', 'data_gap', { from: last, to: t, len: gap(last), why: 'reboot', boot }, last);
	}
	else if (last != null) {
		/* an earlier run of this boot: what it noted is continued, not
		 * repeated, and moved first when the clock was set since (its last
		 * sign of life too: the gap and "silent for" would carry the step) */
		let same = a?.boot_id && BOOT_ID && a.boot_id == BOOT_ID;
		if (same) {
			if (type(a?.su_cc) == 'object') su_cc = a.su_cc;
			prev = { ...a };
			run_start(prev);
			let by = prev_run_fix();
			boot_resume(by);
			if (by) { last += by; if (st) st.ts += by; maint_shift(by); }
			/* the clock may still be set in this run: the chart points and CSV
			 * rows of the runs before it (same boot, same wrong clock) are to be
			 * moved then too - only their events were */
			first_run = ((type(a.first) == 'int') ? a.first : (type(a.started) == 'int') ? a.started : started - by) + by;
			if (clk.on) {
				clk.run_hist = clk_tail(history.t, first_run, t);
				/* (a minute is dated to its start) */
				clk.run_min = clk_tail(history_min.t, first_run - first_run % 60, t);
			}
		}
		/* same boot: stopped cleanly, or ended by itself / by the watchdog.
		 * (The stop time is the init script's, in the clock of that moment) */
		let clean = stop != null && (stop >= last - 5 || (prev && stop >= (type(a?.ts) == 'int' ? a.ts : last) - 5));
		/* the watchdog kills it WATCHDOG s after its last report */
		let why = clean ? 'stopped' : (st != null && t - st.ts >= WATCHDOG * 0.8) ? 'hung' : 'crash';
		if (!clean && st != null)
			emit('warn', 'system', 'collector', 'collector_restart', { why, last: st.ts, after: gap(st.ts) });
		if (t - last > cfg.interval * 3 + 30)
			emit('info', 'system', 'collector', 'data_gap', { from: last, to: t, len: t - last, why }, last);
		if (prev) prev.why = why;
	}
	if (!prev) run_start(null);
	alive_save(t);
}

/* procd's instance watchdog: report after every completed tick; when the
 * reports stop (hung in a command, or every tick fails), procd kills the collector and starts it again */
let wd = { err: null, last: 0, mode: null };

function watchdog_ping() {
	if (NO_UBUS || !getenv('ISP_TESTER_WATCHDOG')) return;
	try {
		ubus_conn ??= require('ubus').connect();
		let r = ubus_conn?.call('service', 'watchdog', { name: 'isp_tester', instance: 'instance1' });
		wd.mode = r?.mode;
		wd.last = now();
		wd.err = (r == null) ? 'no_answer' : null;
		/* no answer: the connection may be dead (ubusd restarted) - it does
		 * not throw then, so without this every later ubus call (WAN status,
		 * dnsmasq) failed too until procd's watchdog killed the collector */
		if (r == null) ubus_conn = null;
	}
	catch (e) {
		ubus_conn = null;
		wd.err = 'ubus';
	}
}

/* the cards show this router only: events of the second router (e.host)
 * are skipped; they may also be a bit older than the newest own event */
function recent_level(area, src) {
	let lvl = 'ok', cutoff = now() - cfg.warn_window, alone = null;
	for (let i = length(events) - 1; i >= 0; i--) {
		let e = events[i];
		/* the list is in time order: stop at the first old one, also when it
		 * is the second router's or from a maintenance (those used to be
		 * skipped before the check, so a long run of them was scanned to
		 * the start of the list) */
		if (e.ts < cutoff) break;
		if (e.host || e.m) continue;
		if (e.area != area || (src != null && e.src != src)) continue;
		/* one ping target that lost while the others answered: that host. Over,
		 * it is no trouble of the line (it kept the card yellow for 15 min) */
		if (e.d?.others_ok && !e.d.multi) {
			/* (now this one, now another: a line that loses a little at random) */
			alone ??= e.src;
			if (e.src == alone) continue;
		}
		if (e.lvl == 'warn' || e.lvl == 'err') lvl = 'warn';
	}
	return lvl;
}

function count_events(since) {
	let n = { warn: 0, err: 0 };
	for (let i = length(events) - 1; i >= 0; i--) {
		let e = events[i];
		if (e.ts < since) break;
		/* a recovery (link up, Internet back, stream resumed) ends a problem
		 * already counted: one outage is one problem, not two. A path
		 * snapshot (trace) is evidence for the loss it was taken for, not a
		 * problem of its own (as in the analysis and the per-hour chart); nor
		 * is a report of the user a warning of the router's */
		if (e.host || e.m || RECOVERY[e.type] || e.type == 'trace' || e.type == 'user_mark') continue;
		if (e.lvl == 'warn') n.warn++;
		else if (e.lvl == 'err') n.err++;
	}
	return n;
}

/* (after count_events: ucode does not hoist functions - called before
 * its declaration it was an undeclared variable, every tick failed and
 * state.json was never written)
 * the 24 h count walks most of the list (up to max_events, 20000 at most)
 * on every tick: it is counted again only when the list changed or a minute
 * went by (old events leave the window) */
let counts24 = { key: null, n: null };

function count_events24(t) {
	let n = length(events);
	let key = `${n}|${n ? events[n - 1].ts : 0}|${n ? events[0].ts : 0}|${int(t / 60)}`;
	if (key != counts24.key) counts24 = { key, n: count_events(t - 86400) };
	return counts24.n;
}

/* ---------------------------------------------------------------- history */

/* append one point; keeps all series aligned with h.t (missing -> null) */
function hist_add(h, t, vals, max) {
	push(h.t, t);
	let n = length(h.t);

	for (let k, v in vals)
		if (v != null && h.s[k] == null) {
			h.s[k] = [];
			for (let i = 0; i < n - 1; i++) push(h.s[k], null);
		}

	for (let k, arr in h.s)
		push(arr, vals[k]);

	if (n > max) {
		let cut = n - max;
		h.t = slice(h.t, cut);
		let empty = [];
		for (let k in keys(h.s)) {
			let arr = h.s[k] = slice(h.s[k], cut);
			/* a series with no value left is dropped; searched from the end,
			 * where a live series has its values, so it stops at once */
			let i = length(arr) - 1;
			while (i >= 0 && arr[i] == null) i--;
			if (i < 0) push(empty, k);
		}
		/* deleted after the loop, not from the object being iterated */
		for (let k in empty) delete h.s[k];
	}
}

/* 1-minute aggregates for the long (24 h) history */
const AGG_MODE = { rtt: 'avg', rttmax: 'max', loss: 'max', jit: 'max',
	'iptv:kbps': 'avg', 'iptv:min': 'min', 'iptv:cc': 'sum', 'iptv:w': 'sum', 'iptv:u': 'sum', 'iptv:df': 'max', 'iptv:mlr': 'max', err: 'sum', drop: 'sum', lvl: 'max', maint: 'max', 'self:cpu': 'max',
	'sfp:rx': 'min', 'sfp:tx': 'min', 'sfp:temp': 'max', use: 'max', qdrop: 'sum' };

let agg = null;

function agg_mode(k) {
	return AGG_MODE[k] ?? AGG_MODE[split(k, ':')[0]] ?? 'avg';
}

function agg_vals(a) {
	let vals = {};
	for (let k, x in a.v) {
		switch (agg_mode(k)) {
		case 'max': vals[k] = x.max; break;
		case 'min': vals[k] = x.min; break;
		case 'sum': vals[k] = x.sum; break;
		default:    vals[k] = round(x.sum / (x.n * 1.0), 1);   /* int / int truncates in ucode */
		}
	}
	return vals;
}

function agg_put(a, vals) {
	for (let k, v in vals) {
		if (v == null) continue;
		let x = a.v[k] ??= { sum: 0, n: 0, min: v, max: v };
		x.sum += v;
		x.n++;
		if (v < x.min) x.min = v;
		if (v > x.max) x.max = v;
	}
}

function agg_flush() {
	if (!agg) return;
	let n = length(history_min.t), vals = agg_vals(agg);
	/* the run before this one ended within this minute and wrote its part of
	 * it: one point of both, not two of the same time */
	if (n && history_min.t[n - 1] == agg.t) {
		for (let k, arr in history_min.s) {
			let a = arr[n - 1], b = vals[k], mode = agg_mode(k);
			if (a == null || b == null) vals[k] = a ?? b;
			else vals[k] = (mode == 'max') ? max(a, b) : (mode == 'min') ? min(a, b) : (mode == 'sum') ? a + b : round((a + b) / 2.0, 1);
			pop(arr);
		}
		pop(history_min.t);
	}
	else if (clk.on) clk.run_min++;
	hist_add(history_min, agg.t, vals, cfg.long_history);
	write_atomic(`${RUNDIR}/history.json`, sprintf('%J', history_min));
	agg = null;
}

function agg_add(t, vals) {
	let m = t - t % 60;
	/* a clock set back (not by clk_fix: the clock was trusted) would flush
	 * the open minute with a time after the new one: it is dropped */
	if (agg && agg.t > m) agg = null;
	if (agg && agg.t != m) agg_flush();
	agg ??= { t: m, v: {} };
	agg_put(agg, vals);
}

/* --------------------------------------------------------------- devices */

/*
 * The port under a PPPoE session (eth1 of pppoe-wan): only the session's
 * device was watched. With the cable to the ISP out that one just vanished,
 * nothing told of the port, and the analysis said "the Internet completely
 * down while the WAN link stayed up - outage in the ISP network". Not for a
 * VLAN (eth1.10): its link goes down with the port's, every drop would be told
 * twice. Not a bridge (its uplink is watched with the IPTV VLAN) nor Wi-Fi;
 * kept once seen, so that a USB network card pulled out is still noticed.
 */
let wan_port = null;
function wan_phys() {
	let p = wansess.phys;
	/* (the WAN on a VLAN of the bridge: that device keeps its link as long as any
	 * port has one, so nothing told of the ISP's cable) */
	if (!p || (p != wansess.dev && !wansess.over && !wansess.bridged)) return null;
	if (p != wan_port && p != cfg.wan.device && fs.stat(`${SYSNET}/${p}`) &&
	    !fs.stat(`${SYSNET}/${p}/bridge`) && !fs.stat(`${SYSNET}/${p}/wireless`) && !fs.stat(`${SYSNET}/${p}/phy80211`))
		wan_port = p;
	return (wan_port == p) ? wan_port : null;
}

/* The WAN's device. It is learned from a session that is up: with the cable
 * out since before the router's start none was known, and nothing told why
 * there is no Internet. Until then the one netifd has set up */
function wan_dev() {
	if (cfg.wan.device || !cfg.wan.auto_device) return cfg.wan.device;
	return (wansess.dev && !wansess.over && fs.stat(`${SYSNET}/${wansess.dev}`)) ? wansess.dev : null;
}

/* list of monitored devices: { dev, area, label, expect_up } */
function monitored_devices() {
	let list = [], seen = {};
	let add = (dev, area, label, expect, speed) => {
		if (!dev || seen[dev]) return;
		seen[dev] = true;
		push(list, { dev, area, label: label ?? '', expect_up: expect, ...(speed > 0 ? { expect_speed: speed } : {}) });
	};

	/* (the speed goes with its own port: a device listed twice is not added
	 * again, and its speed was then put on the port before it in the list) */
	for (let p in cfg.ports)
		add(p.device, 'ports', p.label, p.expect_up, p.expect_speed);
	if (cfg.wan.enabled) {
		add(wan_dev(), 'wan', 'WAN', true);
		add(wan_phys(), 'wan', 'WAN', true);
	}
	if (cfg.iptv.enabled)
		add(cfg.iptv.device, 'iptv', 'IPTV', true);
	if (cfg.iptv.enabled && cfg.iptv.vlan) {
		/* the bridge ports of the IPTV VLAN: upstream must be up, the
		 * decoder-side ports are reported but may be unplugged */
		add(vl.upstream, 'iptv', sprintf('IPTV %d (ISP)', cfg.iptv.vlan), true);
		for (let p in vl.ports)
			if (p != vl.upstream) add(p, 'iptv', sprintf('IPTV %d', cfg.iptv.vlan), false);
	}

	return list;
}

/* the router is starting (boot.uc) */
function booting() {
	return su.on;
}

/* is the port on the way to the ISP: the WAN device, the IPTV VLAN's uplink,
 * the device the incoming IPTV is measured on (or the port under it) */
function isp_side(dev, area) {
	if (area == 'wan' || dev == cfg.wan.device || dev == wansess.phys) return true;
	if (cfg.iptv.vlan) return dev == vl.upstream;
	return !!cfg.iptv.device && cfg.iptv.direction != 'tx' &&
		(dev == cfg.iptv.device || dev == replace(cfg.iptv.device, /\.[0-9]+$/, ''));
}

/* the port towards the ISP (the IPTV VLAN's uplink, the WAN device - also one
 * listed under Ports, whose area is 'ports'): d.up of its entries */
function up_port(dev, area) {
	/* (phys: the port under a WAN on a VLAN or PPPoE) */
	return dev == vl.upstream || area == 'wan' || dev == cfg.wan.device || dev == wansess.phys;
}

/*
 * A port that must be up (the uplink) lost its link: an IPTV stream that
 * ended in the seconds before did not end because nobody watched - its
 * data stopped because the way to the ISP went (the main router
 * restarting: the stream stops a few seconds before the link does).
 * The stream's end gets the cause.
 */
function uplink_lost(dev, area) {
	/* any other port that must be up (a decoder's, the second router's): a
	 * decoder switched off took its link down, and the stream it had ended
	 * read "the link towards the ISP went down (lan1)" */
	if (!isp_side(dev, area)) return;
	let t = now();
	for (let i = length(events) - 1; i >= 0; i--) {
		let e = events[i];
		if (e.ts < t - 30) break;
		if (e.host || e.type != 'stream_off' || e.d?.svc) continue;
		e.d.uplink = dev;
		delete e.d.unwatched;
		save_events();
		break;
	}
}

/* --------------------------------------------------------- cable test */

/*
 * A cable test started from the web UI (rpcd runs `ethtool --cable-test` in
 * the background): the port loses its link for a few seconds. Its link
 * events meanwhile are information marked as the test (d.ctest), not a
 * fault; the result is logged once (cable_test, a warning when a pair is
 * not OK) and written for the web UI.
 */
const CT = `${VARDIR}/cable_test`;
let ctest = { dev: null, until: 0 };
function ctest_tick() {
	if (!fs.stat(`${CT}.json`)) { ctest.dev = null; return; }
	let j;
	try { j = json(fs.readfile(`${CT}.json`) || 'null'); } catch (e) { j = null; }
	if (type(j?.ts) != 'int' || !j.dev) return;
	/* refused, the link was never touched: a link drop now is a real one */
	if (j.unsup) { ctest = { dev: null, until: 0 }; return; }
	/* the link comes back some seconds after the test ends */
	ctest = { dev: j.dev, until: j.ts + 60 };
	if (j.logged || fs.readfile(`${CT}.rc`) == null) return;
	let r = cable_parse(fs.readfile(`${CT}.out`));
	/* ("Unknown": the chip could not measure that pair - no fault of the cable) */
	let bad = filter(r.pairs, (x) => x.code != 'OK' && x.code != 'Unknown');
	emit(length(bad) ? 'warn' : 'info', 'ports', j.dev, 'cable_test', { dev: j.dev, pairs: r.pairs, ok: r.ok,
		...(r.unsup ? { unsup: 1 } : r.err ? { err: r.err } : {}) },
		/* made while monitoring was off: dated to the test, not to this start */
		(now() - j.ts > 120) ? j.ts : null);
	write_atomic(`${CT}.res`, sprintf('%J', r));
	j.logged = true;
	if (r.unsup) {
		j.unsup = true;
		ctest = { dev: null, until: 0 };
	}
	write_atomic(`${CT}.json`, sprintf('%J', j));
}

/* the clock was stepped: the test's start is kept in its file */
function ctest_shift(by) {
	ctest.until += by;
	let j;
	try { j = json(fs.readfile(`${CT}.json`) || 'null'); } catch (e) { j = null; }
	if (type(j?.ts) != 'int') return;
	j.ts += by;
	write_atomic(`${CT}.json`, sprintf('%J', j));
}

/* a link event of a port under a cable test */
function ctest_on(dev) {
	/* (its start lies ahead after the clock was set back: long over) */
	return ctest.dev == dev && now() <= ctest.until && now() >= ctest.until - 65;
}

/*
 * A port without link since the collector started, through which nothing
 * ever went since the router started (all its byte counters 0, the chip's
 * where it has them): an empty socket. It makes no events (no "link down"
 * at every start) and no row in the report until it gets a link. Decided
 * at its first reading only.
 */
function unused(ds, q, cur, needed) {
	/* the way to the ISP is needed, whatever went through it: a WAN cable
	 * unplugged before the router's start was an "empty socket", and the
	 * missing Internet had no "link down" to explain it */
	if (needed) ds.unused = false;
	if (ds.unused == null) {
		let rx = q?.c?.rx_bytes ?? cur.rx_bytes, tx = q?.c?.tx_bytes ?? cur.tx_bytes;
		ds.unused = !cur.up && !rx && !tx;
	}
	return ds.unused;
}

/*
 * Duplex and autonegotiation of a port whose link is up:
 *   half duplex           - warn: a modern device should never need it
 *   autonegotiation off   - info, once per link: a port set to a fixed
 *                           speed while the other side negotiates falls
 *                           back to half duplex on that side
 *   speed below expect_speed (per port, Mbit/s) - warn: a 1 Gbit/s device
 *                           at 100 Mbit/s is a damaged pair in the cable
 *   collisions / deferred frames while full duplex - warn: they exist only
 *                           in half duplex, so the other side runs half:
 *                           a duplex mismatch (late collisions, lost frames)
 */
const MISMATCH_EVERY = 600;
/* s after a link change in which collisions say nothing: a device that starts
 * takes its link up and down, at half duplex in between (one collision while
 * the second router booted was a "duplex mismatch") */
const MISMATCH_SETTLE = 60;
function link_mode(m, ds, cur, p, d) {
	let lk = pq_link(m.dev, ds.link_n == null);
	ds.link_n = 1;
	let nw = link_news(ds, cur.speed, cur.duplex, lk?.autoneg);
	if (nw.mode && cur.duplex == 'half')
		emit('warn', m.area, m.dev, 'duplex_half', { dev: m.dev, speed: cur.speed, ...(lk?.autoneg === false ? { an: 0 } : {}) });
	else if (nw.an && cur.duplex != 'half')
		emit('info', m.area, m.dev, 'autoneg_off', { dev: m.dev, speed: cur.speed, duplex: cur.duplex,
			...(lk.lp_autoneg != null ? { lp: lk.lp_autoneg ? 1 : 0 } : {}) });
	if (nw.mode && m.expect_speed > 0 && cur.speed > 0 && cur.speed < m.expect_speed)
		emit('warn', m.area, m.dev, 'speed_low', { dev: m.dev, speed: cur.speed, expect: m.expect_speed });
	if (cur.carrier_changes != ds.mm_cc) {
		if (ds.mm_cc != null) { ds.mm_m = mono(); ds.coll_acc = 0; }
		ds.mm_cc = cur.carrier_changes;
	}
	if (d && d.coll > 0 && cur.duplex == 'full' && (ds.mm_m == null || mono() - ds.mm_m >= MISMATCH_SETTLE)) {
		ds.coll_acc = (ds.coll_acc ?? 0) + d.coll;
		if (due(now(), ds.last_mm_ev ?? 0, MISMATCH_EVERY)) {
			emit('warn', m.area, m.dev, 'duplex_mismatch', { dev: m.dev, n: ds.coll_acc, speed: cur.speed,
				...(lk?.autoneg === false ? { an: 0 } : {}), ...(lk?.lp_autoneg === false ? { lp: 0 } : {}) });
			ds.coll_acc = 0;
			ds.last_mm_ev = now();
		}
	}
}

/* what a port still has waiting for its cooldown: at the end of the run, or
 * when the device vanishes */
function write_acc(ds, dev, area) {
	/* (up as in the entries of the tick: without it drops on the ISP's port
	 * written at the end of a run were those of a home port) */
	let a, up = up_port(dev, area) ? { up: 1 } : {}, pw = cfg.portq.pause_warn;
	if ((a = ds.err_acc)) emit('warn', area, dev, 'errors', { dev, err: a.err, crc: a.crc, from: a.from });
	if ((a = ds.drop_acc)) emit('warn', area, dev, 'drops', { dev, n: a.n, from: a.from,
		...(a.room != null ? { room: a.room } : {}), ...(a.buf != null ? { buf: a.buf } : {}), ...up });
	if ((a = ds.pause_acc)) emit((pw > 0 && a.max >= pw && !booting()) ? 'warn' : 'info', area, dev, 'port_pause',
		{ dev, rx: a.rx, tx: a.tx, from: a.from, ...up });
	ds.err_acc = ds.drop_acc = ds.pause_acc = null;
}

function sample_device(m, dt) {
	let ds = devstate[m.dev] ??= { prev: null, link: null, since: now(), err_acc: null, drop_acc: null, last_err_ev: 0, last_drop_ev: 0, missing: false };
	ds.area = m.area;
	let cur = read_dev(m.dev);
	let out = { dev: m.dev, area: m.area, label: m.label, expect_up: m.expect_up, present: cur != null };

	if (!cur) {
		if (!ds.missing) {
			ds.missing = true;
			/* what was counted just before it vanished (a USB network
			 * card, an SFP cage) was dropped unwritten */
			write_acc(ds, m.dev, m.area);
			emit('err', m.area, m.dev, 'dev_missing', { dev: m.dev });
		}
		out.level = 'fail';
		out.reasons = [ { c: 'dev_missing', dev: m.dev } ];
		ds.prev = null;
		/* forget the link state, so a device that comes back with link down
		 * is reported as such and "since" restarts */
		ds.link = null;
		return out;
	}

	if (ds.missing) {
		ds.missing = false;
		/* it may be another device under the same name now: its counters
		 * are probed again */
		pq_forget(m.dev);
		ds.q = null;
		emit('info', m.area, m.dev, 'dev_present', { dev: m.dev });
	}

	/* the port's own counters (portq.uc): on a switch port whose sysfs holds
	 * only the DSA software counters (mt7530 before 6.16, qca8k, b53,
	 * mv88e6xxx) the errors, CRC and drops come from the chip - sysfs had
	 * rx_crc_errors 0 there whatever the cable did. Without them: no data */
	/* one reading per portq.interval, shared with the bitrate (port_hw); a
	 * port without link counts nothing: not read until it comes up */
	let qp = ds.q, q = (cur.up || !qp) ? pq_read(m.dev) : qp;
	ds.q = q;
	/* same: no new reading since the last tick - nothing new counted */
	let same = q != null && q === qp;
	let qd = (q && qp && !same) ? pq_delta(q, qp) : null;
	let chip = q != null && !q.sysfs;
	unused(ds, q, cur, m.expect_up && isp_side(m.dev, m.area));

	/* what the kernel announced since the last reading (linkmon.uc) */
	let lk = lm_take(m.dev);
	let p = ds.prev;
	let d = { err: 0, drop: 0, crc: 0, rx_bps: 0, tx_bps: 0 };
	let up = up_port(m.dev, m.area);

	if (p && dt > 0) {
		let delta = (k) => { let v = cur[k] - p[k]; return v < 0 ? 0 : v; };   /* counter reset */
		d.err  = delta('rx_errors') + delta('tx_errors');
		d.crc  = delta('rx_crc_errors') + delta('rx_frame_errors');
		d.drop = delta('rx_dropped') + delta('tx_dropped');
		d.rx_bps = delta('rx_bytes') * 8 / dt;
		d.tx_bps = delta('tx_bytes') * 8 / dt;
		d.rx_pps = delta('rx_packets') / dt;
		d.tx_pps = delta('tx_packets') / dt;
		d.mcast_pps = delta('multicast') / dt;
		let z = (k) => same ? ((q.c[k] != null) ? 0 : null) : qd ? qd[k] : null;
		let zs = (ks) => { let v = null; for (let k in ks) { let x = z(k); if (x != null) v = (v ?? 0) + x; } return v; };
		/* sysfs holds the bytes and drops, but its rx_errors counts no line
		 * error (mtk_eth_soc: the offload's bad IP / UDP checksums) */
		if (!chip && q?.lerr) {
			d.crc = z('crc_rx') ?? d.crc;
			d.err = zs([ 'crc_rx', 'err_rx', 'err_tx' ]) ?? d.crc;
		}
		/* its rx_crc_errors is always 0 (mvneta, mvpp2, bgmac): a bad cable was
		 * "port errors, CRC 0", or not seen at all */
		if (!chip && q?.lcrc) {
			d.crc = z('crc_rx') ?? d.crc;
			d.err = max(d.err, d.crc);
		}
		if (chip) {
			d.crc = z('crc_rx');
			d.err = zs([ 'crc_rx', 'err_rx', 'err_tx' ]);
			/* no room in the switch / FIFO overflow; a VLAN or ingress rule
			 * dropping frames (RxIngressDrop, RxArlDrop, RxFiltering) is no fault */
			d.drop = zs([ 'dropb_tx', 'dropb_rx' ]);
			d.drop_room = z('dropb_tx');
			d.drop_buf = z('dropb_rx');
		}
		/* pause and half-duplex symptoms from the chip (any port the driver
		 * table knows) */
		if (q && !q.unknown) {
			d.pause_rx = z('pause_rx');
			d.pause_tx = z('pause_tx');
			d.coll = z('coll');
		}

		/* link state transitions. While the router starts (netifd and the
		 * switch bring the ports up, often more than once) a port without
		 * link is no fault: every reboot logged "link DOWN" (err) on all
		 * ports and "back after 10 s" right after. A port that comes up
		 * without its loss logged (down at the start) did not "come back" */
		/* a cable test of this port (web UI) takes its link down for a
		 * moment: counted like the router's start - information only */
		let ct = ctest_on(m.dev), boot = booting() || ct;
		let bootf = ct ? { ctest: 1 } : boot ? { boot: 1 } : {};
		/* a home port that may be unplugged: a device in standby takes its link
		 * up for a moment again and again (standby.uc) */
		let may = !m.expect_up && !boot && !up && !isp_side(m.dev, m.area);
		if (ds.link != null && cur.up != ds.link) {
			/* a port that may be unplugged (decoder switched on) coming up is not a problem */
			if (cur.up) {
				let first = !ds.down_ev;
				/* when it really came up, with the kernel's announcements */
				let z = lk?.downs?.[length(lk?.downs ?? []) - 1];
				let at = (z?.dur != null) ? min(now(), int(z.t + z.dur + 0.5)) : now();
				/* (in a series of standby cycles: written once it stays up) */
				if (!may || !sb_up(m.dev, at, cur.speed)) emit((m.expect_up && !first) ? 'warn' : 'info', m.area, m.dev, 'link_up', { dev: m.dev, speed: cur.speed, dur: now() - ds.since,
					...(first ? { first: 1 } : {}), ...bootf });
				ds.down_ev = false;
				ds.link_n = null;
			}
			else {
				/* the second the kernel announced it, not the reading's (up
				 * to an interval later): matched against a freeze */
				let at = (lk?.first_down != null && lk.first_down <= now()) ? lk.first_down : null;
				if (!may || !sb_down(m.dev, m.area, at ?? now())) emit((m.expect_up && !boot) ? 'err' : 'info', m.area, m.dev, 'link_down', { dev: m.dev, ...bootf,
					...(at != null ? { nl: 1 } : {}) }, at);
				if (may) sb_folds(m.dev, m.area);
				ds.down_ev = !boot;
				if (m.expect_up && !boot) uplink_lost(m.dev, m.area);
			}
			ds.since = (!cur.up && lk?.first_down != null && lk.first_down <= now()) ? lk.first_down : now();
		}
		else if (cur.carrier_changes - p.carrier_changes >= 2) {
			/* went down and up again between two samples; with the kernel's
			 * announcements: when, and for how long (a 300 ms blink) */
			let fl = filter(lk?.downs ?? [], (x) => !x.cont && x.dur != null);
			let sum = 0;
			for (let x in fl) sum += x.dur;
			let nf = int((cur.carrier_changes - p.carrier_changes) / 2), taken = false;
			if (may) {
				/* how long it was up between two downs (not known without them) */
				let len = null, dn = lk?.downs ?? [];
				if (!cur.up) for (let i = 1; i < length(dn); i++)
					if (dn[i - 1].dur != null) len = max(len ?? 0, int(dn[i].t - dn[i - 1].t - dn[i - 1].dur + 0.5));
				let z = length(fl) ? fl[length(fl) - 1] : null;
				taken = sb_flap(m.dev, m.area, length(fl) ? fl[0].t : now(), nf, len, cur.up, z ? min(now(), int(z.t + z.dur + 0.5)) : now());
			}
			if (!taken) emit((m.expect_up && !boot) ? 'warn' : 'info', m.area, m.dev, 'link_flap', { dev: m.dev, n: int((cur.carrier_changes - p.carrier_changes) / 2),
				...bootf,
				/* no link before and after: it came up for a moment */
				...(!cur.up ? { down: 1 } : {}),
				...(length(fl) ? { at: map(slice(fl, 0, 10), (x) => x.t), down_s: int(sum * 1000 + 0.5) / 1000.0 } : {}) },
				length(fl) ? fl[0].t : null);
			if (may) sb_folds(m.dev, m.area);
			/* the link is up since it came back, not since before it dropped */
			if (cur.up) {
				let z = length(fl) ? fl[length(fl) - 1] : null;
				ds.since = z ? min(now(), int(z.t + z.dur + 0.5)) : now();
			}
		}

		/* (after a cable test the link negotiates again: no fault either) */
		if (cur.up && p.up && p.speed > 0 && cur.speed > 0 && cur.speed != p.speed)
			emit(ct ? 'info' : 'warn', m.area, m.dev, 'speed_change', { dev: m.dev, from: p.speed, to: cur.speed, ...(ct ? { ctest: 1 } : {}) });

		/* duplex and autonegotiation, judged on a link up for two readings
		 * (they settle while the link comes up) */
		if (cur.up && p.up && !boot) link_mode(m, ds, cur, p, chip || (q && !q.unknown) ? d : null);

		/* errors: aggregated, at most one event per cooldown */
		let t = now();
		if (d.err > 0 || d.crc > 0) {
			/* a chip without a CRC counter: not known, no "CRC: 0" */
			ds.err_acc ??= { err: 0, crc: null, from: t };
			ds.err_acc.err += d.err;
			if (d.crc != null) ds.err_acc.crc = (ds.err_acc.crc ?? 0) + d.crc;
		}
		if (ds.err_acc && due(t, ds.last_err_ev, cfg.err_cooldown)) {
			emit('warn', m.area, m.dev, 'errors', { dev: m.dev, err: ds.err_acc.err, crc: ds.err_acc.crc, from: ds.err_acc.from });
			ds.err_acc = null;
			ds.last_err_ev = t;
		}

		if (d.drop >= cfg.drop_warn) {
			ds.drop_acc ??= { n: 0, from: t, room: null, buf: null };
			ds.drop_acc.n += d.drop;
			/* where the chip dropped them: no room in the switch (egress, e.g.
			 * TxDrop) or on receive (buffer / FIFO overflow) */
			if (chip && d.drop_room != null) ds.drop_acc.room = (ds.drop_acc.room ?? 0) + d.drop_room;
			if (chip && d.drop_buf != null) ds.drop_acc.buf = (ds.drop_acc.buf ?? 0) + d.drop_buf;
		}
		if (ds.drop_acc && due(t, ds.last_drop_ev, cfg.err_cooldown)) {
			let a = ds.drop_acc;
			emit('warn', m.area, m.dev, 'drops', { dev: m.dev, n: a.n, from: a.from,
				...(a.room != null ? { room: a.room } : {}), ...(a.buf != null ? { buf: a.buf } : {}), ...(up ? { up: 1 } : {}) });
			ds.drop_acc = null;
			ds.last_drop_ev = t;
		}

		/* pause frames (flow control): the other side asked this port to wait
		 * (rx) or the port asked it to (tx). Info unless above portq.pause_warn
		 * per interval: a slow device may send them all day; the analysis
		 * looks for them at the moment of a freeze */
		if (d.pause_rx > 0 || d.pause_tx > 0) {
			ds.pause_acc ??= { rx: 0, tx: 0, from: t, max: 0 };
			ds.pause_acc.rx += d.pause_rx ?? 0;
			ds.pause_acc.tx += d.pause_tx ?? 0;
			/* the limit is per interval: a count read once a minute (mt7530
			 * from 6.16, rtl83xx) was held against it whole */
			let part = (qd && q.pause_dt > qd.dt) ? qd.dt / q.pause_dt : 1;
			ds.pause_acc.max = max(ds.pause_acc.max, ((d.pause_rx ?? 0) + (d.pause_tx ?? 0)) * part);
		}
		if (ds.pause_acc && due(t, ds.last_pause_ev ?? 0, cfg.err_cooldown)) {
			let a = ds.pause_acc, pw = cfg.portq.pause_warn;
			if (!may || !sb_pause(m.dev, m.area, a.rx, a.tx)) emit((pw > 0 && a.max >= pw && !boot) ? 'warn' : 'info', m.area, m.dev, 'port_pause',
				{ dev: m.dev, rx: a.rx, tx: a.tx, from: a.from, ...(up ? { up: 1 } : {}) });
			ds.pause_acc = null;
			ds.last_pause_ev = t;
		}
	}
	else if (ds.link == null && !cur.up && m.expect_up && !ds.unused) {
		/* (also at the first reading of a run started during a cable test) */
		let ct = ctest_on(m.dev);
		emit(ct ? 'info' : 'err', m.area, m.dev, 'link_down', { dev: m.dev, ...(ct ? { ctest: 1 } : {}) });
		/* its loss is in the log: when it is back it came back (a recovery),
		 * not "link up" for the first time */
		ds.down_ev = !booting() && !ct;
	}
	else if (ds.link == null && cur.up && ds.down_ev) {
		/* its link went first, then the device itself (a USB network card, an
		 * SFP cage), and it is back with the link up: the entry "link DOWN" had
		 * no end, the report counted it as down from then on */
		emit(m.expect_up ? 'warn' : 'info', m.area, m.dev, 'link_up', { dev: m.dev, speed: cur.speed, dur: now() - ds.since });
		ds.down_ev = false;
	}

	/* standby cycles: the link stayed up, the device is on again */
	if (!m.expect_up && !booting()) {
		let on = sb_tick(m.dev, m.area, cur.up, now());
		if (on) {
			emit('info', m.area, m.dev, 'link_up', { dev: m.dev, speed: cur.speed, dur: on.dur }, on.ts);
			ds.down_ev = false;
		}
	}

	if (ds.link != cur.up && ds.link == null) ds.since = now();
	ds.link = cur.up;
	ds.prev = cur;
	if (!cur.carrier) lm_down(m.dev);
	/* in use from the first link on */
	if (cur.up) ds.unused = false;

	let level = 'ok', reasons = [];
	/* (an empty socket too: its changes at the router's start were flaps of
	 * the port once something was plugged in) */
	let fl = flaps_split(ds, m.dev, cur.carrier_changes);
	if (ds.unused) {
		/* no link and no traffic since the router started: an empty socket,
		 * not a fault - no events, no row in the report */
		out.level = 'ok';
		out.reasons = [];
		out.unused = true;
		out.up = false;
		out.speed = cur.speed;
		out.since = ds.since;
		out.delta = null;
		out.totals = {};
		out.cur = cur;
		return out;
	}
	if (!cur.up && m.expect_up) {
		level = 'fail';
		push(reasons, { c: 'link_down', dev: m.dev, since: ds.since });
	}
	/* (kept until the cooldown is over: "right now" only when this reading had some) */
	if (ds.err_acc) { level = worst(level, 'warn'); push(reasons, { c: (d.err > 0 || d.crc > 0) ? 'errors_now' : 'recent_events', dev: m.dev }); }
	let rl = recent_level(m.area, m.dev);
	if (rl != 'ok' && level == 'ok') { level = 'warn'; push(reasons, { c: 'recent_events', dev: m.dev }); }

	out.level = level;
	out.reasons = reasons;
	out.up = cur.up;
	out.speed = cur.speed;
	out.duplex = cur.duplex;
	out.operstate = cur.operstate;
	out.since = ds.since;
	out.delta = (p && dt > 0) ? d : null;
	out.totals = chip ? {
		rx_errors: pq_sum(q.c, [ 'crc_rx', 'err_rx' ]), tx_errors: q.c.err_tx,
		rx_dropped: q.c.dropb_rx, tx_dropped: q.c.dropb_tx,
		rx_crc_errors: q.c.crc_rx, carrier_changes: fl.after, boot_flaps: fl.boot
	} : q?.lerr ? {
		rx_errors: pq_sum(q.c, [ 'crc_rx', 'err_rx' ]), tx_errors: cur.tx_errors,
		rx_dropped: cur.rx_dropped, tx_dropped: cur.tx_dropped,
		rx_crc_errors: cur.rx_crc_errors, carrier_changes: fl.after, boot_flaps: fl.boot
	} : {
		rx_errors: q?.lcrc ? max(cur.rx_errors, q.c.crc_rx ?? 0) : cur.rx_errors, tx_errors: cur.tx_errors,
		rx_dropped: cur.rx_dropped, tx_dropped: cur.tx_dropped,
		rx_crc_errors: q?.lcrc ? (q.c.crc_rx ?? cur.rx_crc_errors) : cur.rx_crc_errors, carrier_changes: fl.after, boot_flaps: fl.boot
	};
	if (q && !q.unknown) { out.totals.pause_rx = q.c.pause_rx; out.totals.pause_tx = q.c.pause_tx; }
	/* for the use of the port (portu.uc): its rate comes from the chip */
	out.chip = chip;
	out.qd = same ? null : qd;
	/* where the counters come from, and what the port cannot show */
	if (q && (q.src != 'sysfs' || !q.sysfs || q.unknown || q.need))
		out.counters = { src: q.src, drv: q.id, sysfs: q.sysfs, std: q.std || null, need: q.need, unknown: q.unknown || null,
			missing: length(q.missing) ? q.missing : null, ...(q.raw ? { raw: q.raw } : {}) };
	out.cur = cur;
	return out;
}

/* ------------------------------------------------- the tester's own load */

/*
 * Proof that measuring does not load the router (and is not what breaks
 * IPTV): CPU and RAM of the collector (with the commands it runs: logread,
 * bridge, rrdtool... - their time is added to it when they end) and of
 * tsmon, from /proc/<pid>/stat and status. CPU in % of the whole router
 * (all cores); USER_HZ is 100 on Linux.
 */
let selfu = { prev: null, tsm: null, start: null, cpu: null, max: 0, ncpu: null };

function cpu_pct(cur, prev) {
	if (!cur || !prev || cur.m <= prev.m || cur.ticks < prev.ticks) return null;
	return round((cur.ticks - prev.ticks) / (cur.m - prev.m) / (selfu.ncpu || 1), 2);
}

function sample_self() {
	if (selfu.ncpu == null) {
		let n = 0;
		for (let l in split(fs.readfile(`${PROC}/stat`) ?? '', '\n'))
			if (match(l, /^cpu[0-9]+ /)) n++;
		selfu.ncpu = n || 1;
	}
	let me = pid_usage('self', true);
	let c = cpu_pct(me, selfu.prev);
	selfu.prev = me;
	selfu.start ??= me;
	if (c != null) { selfu.cpu = c; if (c > selfu.max) selfu.max = c; }

	let tsm = null;
	if (tsq.proc) {
		let pid = int(tsq.proc.pid());
		let u = pid_usage(pid, false);
		if (u) {
			let p = (selfu.tsm?.pid == pid) ? selfu.tsm : null;
			let tc = cpu_pct(u, p);
			selfu.tsm = { ...u, pid, first: p?.first, cpu: tc ?? p?.cpu, max: max(p?.max ?? 0, tc ?? 0) };
			tsm = { cpu: selfu.tsm.cpu, max: selfu.tsm.max, rss: u.rss };
		}
	}
	else selfu.tsm = null;

	let avg = cpu_pct(me, selfu.start);
	/* tsmon's own average since it started (its last interval stood in the
	 * report as the average of the whole time) */
	if (tsm) { selfu.tsm.first ??= { ticks: selfu.tsm.ticks, m: selfu.tsm.m }; tsm.avg = cpu_pct(selfu.tsm, selfu.tsm.first); }
	let total = (selfu.cpu ?? 0) + (tsm?.cpu ?? 0);
	return { cpu: selfu.cpu, avg, max: selfu.max, rss: me?.rss, tsmon: tsm, total: round(total, 2),
		rss_total: (me?.rss ?? 0) + (tsm?.rss ?? 0), ncpu: selfu.ncpu };
}

/* ---------------------------------------------------------- router load */

/* a fault left open by the run before (boot.uc left_open): its end is sent too,
 * also when that run crashed and could not leave what it had sent */
function open_before(typ, end, src) {
	let e = left_open(typ, end, src);
	if (e) notify_known(e);
	return e;
}

/* raise/clear a load condition with hysteresis */
function load_flag(key, on, off, typ, data) {
	/* the run before this one logged it: it goes on. Below the limit but not yet
	 * well again (or with another limit saved) this run saw no fault, nor its end */
	if (!sys[key + '_asked']) {
		sys[key + '_asked'] = true;
		let was = open_before(typ, typ + '_ok', 'router');
		if (was) { sys[key] = true; sys[key + '_since'] = was.ts; }
	}
	if (!sys[key] && on) {
		sys[key] = true;
		sys[key + '_since'] = now();
		emit('warn', 'system', 'router', typ, data);
	}
	else if (sys[key] && off) {
		sys[key] = false;
		emit('info', 'system', 'router', typ + '_ok', { dur: now() - sys[key + '_since'] });
	}
}

function sample_system() {
	if (!cfg.system.enabled) return null;
	let o = {};

	let c = read_cpus();
	if (c && sys.prev) {
		let best = null, cores = 0;
		for (let k, v in c) {
			let p = sys.prev[k];
			if (!p) continue;
			let dt = v.total - p.total;
			if (dt <= 0) continue;
			let busy = 100 - (v.idle - p.idle) * 100.0 / dt, si = (v.sirq - p.sirq) * 100.0 / dt;
			if (k == 'cpu') {
				o.cpu = round(busy, 0);
				o.sirq = round(si, 0);
			}
			else {
				cores++;
				if (best == null || busy > best.busy) best = { core: k, busy, si };
			}
		}
		/* packet forwarding often saturates a single core: judge by the busiest */
		o.cores = cores;
		o.cpu_max = best ? round(best.busy, 0) : o.cpu;
		o.sirq_max = best ? round(best.si, 0) : o.sirq;
		o.core = best?.core;
	}
	sys.prev = c;

	let la = split(trim(fs.readfile(`${PROC}/loadavg`) ?? ''), ' ');
	o.load = num(la[0], null);

	let mem = meminfo();
	if (mem) { o.mem_pct = mem.pct; o.mem_total = mem.total; }

	let ctn = num(trim(fs.readfile(`${PROC}/sys/net/netfilter/nf_conntrack_count`) ?? ''), null);
	let ctm = num(trim(fs.readfile(`${PROC}/sys/net/netfilter/nf_conntrack_max`) ?? ''), null);
	if (ctn != null && ctm > 0) { o.ct = ctn; o.ct_max = ctm; o.ct_pct = round(ctn * 100.0 / ctm, 0); }

	let y = cfg.system;
	if (o.cpu_max != null && y.cpu_warn > 0) {
		/* two intervals in a row, so a single busy moment (e.g. opkg) does not
		 * count: the run is counted only above the limit (it was kept between
		 * limit - 10 and the limit, so two busy moments an hour apart counted
		 * as "two in a row"); it ends 10 below the limit (hysteresis) */
		if (o.cpu_max >= y.cpu_warn) sys.cpu_n++;
		else sys.cpu_n = 0;
		load_flag('cpu', sys.cpu_n >= 2, o.cpu_max < hyst_low(y.cpu_warn, 10), 'cpu_high', { cpu: o.cpu_max, sirq: o.sirq_max, core: o.core });
	}
	if (o.mem_pct != null && y.mem_warn > 0)
		load_flag('mem', o.mem_pct < y.mem_warn, o.mem_pct >= hyst_high(y.mem_warn, 5), 'mem_low', { pct: o.mem_pct });
	if (o.ct_pct != null && y.conntrack_warn > 0)
		load_flag('ct', o.ct_pct >= y.conntrack_warn, o.ct_pct < hyst_low(y.conntrack_warn, 5), 'conntrack_full', { pct: o.ct_pct, n: o.ct, max: o.ct_max });

	/* no card of its own (only events for the analysis): no level or
	 * reasons to work out, no scan of the timeline for them */
	return o;
}

/* ------------------------------------------------------------ user marks */

/* "problem now" reports from the web UI (appended by rpcd) */
function handle_marks() {
	let f = `${VARDIR}/marks.pending`, work = `${VARDIR}/marks.work`;
	if (!fs.stat(f) || !fs.rename(f, work)) return;
	let data = fs.readfile(work) ?? '';
	fs.unlink(work);

	let t = now();
	for (let line in split(trim(data), '\n')) {
		let m;
		try { m = json(line); } catch (e) { continue; }
		um_take(m, t);
	}
}

/* what was measured between two times, for a report of the user: the samples of
 * the charts, the losses, the decoders' IGMP messages (s from its middle) */
function measured_around(from, to) {
	let o = { kbps: [], min: [], df: null, cc: 0 }, mid = int((from + to) / 2);
	for (let i = length(history.t) - 1; i >= 0 && history.t[i] >= from; i--) {
		if (history.t[i] > to) continue;
		let v = (k) => history.s[k]?.[i];
		unshift(o.kbps, v('iptv:kbps')); unshift(o.min, v('iptv:min'));
		if (v('iptv:df') != null) o.df = max(o.df ?? 0, v('iptv:df'));
		o.cc += v('iptv:cc') ?? 0;
	}
	o.loss = map(filter(tsq.loss ?? [], (x) => x.w >= from && x.w <= to), (x) => [ int(x.w - mid), x.k, x.n, x.ms ]);
	o.jrn = map(slice(filter(tsq.jrn ?? [], (e) => e.ts >= from && e.ts <= to && index([ 'R', 'L', 'Q' ], e.k) >= 0), -20), (e) => [ int(e.ts - mid), e.k ]);
	return o;
}

/* request from the web UI: start, extend or end the maintenance */
function handle_maint() {
	let t = now();
	if (maint.until != null && t >= maint.until) {
		/* (dated to when it ended: the collector may have been off then) */
		emit('info', 'system', 'user', 'maint_end', { dur: maint.until - maint.since, note: maint.note }, maint.until);
		maint_last = { ...maint };
		maint = { until: null, since: null, note: '' };
		maint_save();
	}
	/* taken away first (as the marks): a request written while this one is
	 * read is not deleted unread */
	let f = `${VARDIR}/maint.pending`, work = `${VARDIR}/maint.work`;
	if (!fs.stat(f) || !fs.rename(f, work)) return;
	let r;
	try { r = json(fs.readfile(work) || 'null'); } catch (e) { r = null; }
	fs.unlink(work);
	if (type(r) != 'object') return;
	let min = int(+r.minutes || 0), note = cut_text(replace(`${r.note ?? ''}`, /[[:cntrl:]]+/g, ' '), 120);
	if (min <= 0) {
		if (maint.until != null) {
			emit('info', 'system', 'user', 'maint_end', { dur: t - maint.since, note: maint.note, early: true });
			maint_last = { ...maint, until: t };
		}
		maint = { until: null, since: null, note: '' };
	}
	else if (maint.until != null) {
		maint.until = t + min * 60;
		delete maint.abs;
		if (note) maint.note = note;
		emit('info', 'system', 'user', 'maint_start', { until: maint.until, note: maint.note, min, extend: true });
	}
	else {
		maint = { until: t + min * 60, since: t, note };
		emit('info', 'system', 'user', 'maint_start', { until: maint.until, note, min });
	}
	maint_save(true);
}

function maint_load() {
	let j;
	try { j = json(fs.readfile(`${VARDIR}/maint.json`) || 'null'); } catch (e) { j = null; }
	/* started before the router's restart; abs: its times are from a clock that
	 * was right, they are not moved when this boot's clock is set */
	if (j == null) {
		try { j = json(fs.readfile(MAINT_KEEP) || 'null'); } catch (e) { j = null; }
		if (type(j) == 'object') j.abs = true;
	}
	if (type(j?.until) == 'int' && type(j?.since) == 'int')
		maint = { until: j.until, since: j.since, note: `${j.note ?? ''}`, ...(j.abs ? { abs: true } : {}) };
}

/* ------------------------------------------------------------ system log */

function log_emit(k) {
	let st = logst.kinds[k];
	emit(st.lvl, st.area, k, 'log', { kind: k, prog: st.prog, msg: cut_text(st.msg, 160), n: st.n }, st.ts);
	st.n = 0;
	st.last = now();
}

const LOG_TAIL = 5;

/* the lines after the end of the previous read. Found by the text of its
 * last lines, not by the time stamps: after the clock is set back (NTP after
 * a boot with a wrong time) every new line looks "older" than the last one
 * seen, and the time stamps would hide the log until the clock caught up.
 * Not found: more than the whole buffer was logged in one tick, or logd
 * restarted with an empty buffer - either way all of it is new. */
function log_new_lines(lines) {
	let tl = logst.tail, k = length(tl);
	if (!k) return lines;
	for (let i = length(lines) - 1; i >= k - 1; i--) {
		let j = 0;
		while (j < k && lines[i - j] == tl[k - 1 - j]) j++;
		if (j == k) return slice(lines, i + 1);
	}
	return lines;
}

/* the log lines since the last tick: from the running `logread -f`
 * (logstream.uc), else one `logread -l 300` read as before */
function log_lines() {
	if (ls.on || ls.starts > 0) {
		ls_tick();
		let t = ls_take();
		/* what a (re)started logread repeats: only after what was seen */
		let fresh = [];
		if (length(t.replay)) {
			/* the first start: all of it is history */
			if (length(logst.tail ?? [])) fresh = log_new_lines(t.replay);
			logst.tail = slice(t.replay, -LOG_TAIL);
		}
		for (let l in t.lines) push(fresh, l);
		/* the last LOG_TAIL lines seen, not only this tick's: one line alone
		 * (a message repeated every minute) was found again too late in the
		 * replay - or, gone from it, all of the replay was logged as new */
		if (length(t.lines)) logst.tail = slice([ ...(logst.tail ?? []), ...t.lines ], -LOG_TAIL);
		if (logst.tail == null) { logst.tail = []; logst.min_ts = now(); }
		else if (length(fresh)) logst.min_ts = null;
		return fresh;
	}
	let data = cmd_read(`${LOGREAD} -l 300 2>/dev/null`) ?? '';

	let lines = filter(split(data, '\n'), (l) => l != '');
	let first = (logst.tail == null);
	let fresh = first ? [] : log_new_lines(lines);
	/* on start only remember where the log ends; old lines are history.
	 * Nothing readable then (logd not up yet): later only lines from now on */
	if (length(lines)) { logst.tail = slice(lines, -LOG_TAIL); logst.min_ts = null; }
	else if (first) { logst.tail = []; logst.min_ts = now(); }
	return fresh;
}

/* what the log says before "Interface 'wan' is now down": who restarted the
 * WAN. A command typed in, or the button in LuCI, writes nothing: then nobody
 * is named (who: null), it is not put down to the user */
let who = { cron: null, link: null };
function wan_who(l) {
	if (l.prog == 'crond') {
		if (match(l.msg, /(cmd|CMD).*(ifup|ifdown|network|wan|ubus|watchdog)/)) who.cron = l.ts;
		return;
	}
	let m = match(l.msg, /^(Network device|Interface) '([^']+)' (link is down|is now down|has link connectivity loss)/);
	if (!m) return;
	if (m[1] == 'Network device' || m[3] == 'has link connectivity loss') { if (m[2] == cfg.wan.interface || m[2] == up.for_dev || m[2] == up.dev) who.link = l.ts; return; }
	if (m[2] != cfg.wan.interface) return;
	let near = (t, s) => t != null && l.ts - t >= 0 && l.ts - t <= s;
	let w = near(ostate.own_restart, 30) ? 'tester' : near(who.link, 5) ? 'netifd' : near(who.cron, 90) ? 'cron' : null;
	if (w == 'cron') outage_scripted(who.cron, l.ts);
	/* the start of the router brings it up, that is no restart */
	if (!su.on) emit('info', 'wan', 'netifd', 'wan_restarted', { who: w }, l.ts);
}

function read_log() {
	if (!cfg.logread || !LOGREAD) return;
	let min_ts = logst.min_ts, step = logst.step;
	let fresh = log_lines();
	logst.step = 0;

	/* only the new lines are parsed (the regex and timelocal were the
	 * costly part, done for all 300 lines every tick) */
	for (let line in fresh) {
		let l = parse_log_line(line);
		if (!l) continue;
		/* written before the first NTP sync, read after it: "PPPoE: no answer"
		 * of ten seconds ago was dated days back */
		if (step) l.ts = log_restep(l.ts, step, now());
		if (min_ts != null && l.ts < min_ts - 1) continue;

		if (!outage_on) {}
		else if (l.prog == 'udhcpc' && l.iface == cfg.wan.interface) lease_line(l, false);
		else if (l.prog == 'netifd' || l.prog == 'crond') wan_who(l);
		lab_log(l);
		if (l.prog == 'dnsmasq' && cfg.dns.enabled && dns_log_line(l)) continue;
		if (outage_on && outage_log(l)) continue;
		if (l.prog == 'dnsmasq-dhcp' && cfg.iptv.dhcp && dhcp_log_line(l)) continue;
		let r = log_rule(l, { v4: cfg.wan.interface, v6: [ cfg.wan.interface6 || v6s.iface || 'wan6', `${cfg.wan.interface}_6` ] });
		if (!r) continue;
		let k = r[2];
		let st = logst.kinds[k] ??= { n: 0, last: 0 };
		if (log_again(st, k, l)) continue;
		if (st.n == 0) {
			st.ts = l.ts;
			st.msg = l.msg;
			st.prog = l.prog;
			st.lvl = r[3];
			st.area = r[4];
		}
		st.n++;
		/* repeated messages: at most one event per cooldown, with a count */
		if (due(now(), st.last, cfg.err_cooldown)) log_emit(k);
	}

	for (let k, st in logst.kinds)
		if (st.n > 0 && due(now(), st.last, cfg.err_cooldown)) log_emit(k);
}

/* ------------------------------------------------------------------- CSV */

/* ping targets with a column in the CSV. Kept when a target goes quiet
 * (collectd restarted, one tick without values): a header change moves
 * samples.csv to samples.prev.csv, and two of them in a row (the targets
 * gone, then back) overwrote the previous 24 h with a file of one row. A
 * target that is not measured just has empty cells; only a new one changes
 * the header. Seeded from the file's own header at start, so a restart with
 * collectd not answering yet does not start a new file either. */
let csv_tl = null;
/* the same for the devices: the WAN device is known only once the WAN is up
 * (at boot the collector starts before PPPoE / DHCP), a VLAN port can be
 * missing from one reading of the bridge. Their columns came and went: at
 * every reboot the header changed twice (without the WAN, then with it), and
 * with the data on USB the second change moved the few rows from before the
 * WAN was up over samples.prev.csv - the 24 h before the reboot were lost.
 * A device that is not watched now has empty cells. */
let csv_dl = null;

/* the header of samples.csv as it is (seeds the two lists at start) */
function csv_file_cols() {
	let f = fs.open(`${RUNDIR}/samples.csv`, 'r');
	let first = f ? (f.read('line') ?? '') : '';
	if (f) f.close();
	return split(trim(first), ',');
}

function csv_devices(devs) {
	if (csv_dl == null) {
		csv_dl = [];
		for (let c in csv_file_cols()) {
			let m = match(c, /^(.+)_link$/);
			if (m) push(csv_dl, m[1]);
		}
	}
	for (let d in devs)
		if (index(csv_dl, d.dev) < 0) push(csv_dl, d.dev);
	return csv_dl;
}

/* by host, not by label: the gateway is called "gateway" only once netifd
 * names it (WAN up), so at boot its column was first ping_<address>_* and
 * then ping_gateway_* - another header change of the kind above. (A file
 * from before, with ping_gateway_*, starts once more.) */
function csv_targets() {
	if (csv_tl == null) {
		csv_tl = [];
		for (let c in csv_file_cols()) {
			let m = match(c, /^ping_(.+)_loss$/);
			if (m && m[1] != 'gateway') push(csv_tl, m[1]);
		}
	}
	for (let k, x in targets)
		if (x.active && index(csv_tl, x.host) < 0) push(csv_tl, x.host);
	let by = {};
	for (let k, x in targets)
		if (x.active) by[x.host] = x;
	return map(csv_tl, (h) => ({ label: h, t: by[h] }));
}

function csv_columns(dlist, tlist) {
	let cols = [ 'time', 'overall', 'overall_why' ];
	for (let t in tlist) push(cols, `ping_${t.label}_loss`, `ping_${t.label}_rtt`, `ping_${t.label}_jitter`);
	if (iptv_on()) push(cols, 'iptv_state', 'iptv_kbps', 'iptv_min_kbps', 'iptv_stall_s', 'iptv_pps', 'iptv_channel', 'iptv_df_ms', 'iptv_mlr');
	for (let d in dlist) push(cols, `${d}_link`, `${d}_speed`, `${d}_err`, `${d}_crc`, `${d}_drop`, `${d}_rx_kbps`, `${d}_tx_kbps`, `${d}_use_pct`);
	return cols;
}

function csv_open(cols) {
	let header = join(',', cols);
	let path = `${RUNDIR}/samples.csv`;
	let existing = fs.readfile(path);

	if (existing != null) {
		let nl = index(existing, '\n');
		let first = (nl >= 0) ? substr(existing, 0, nl) : existing;
		if (first == header) {
			csv_rows = length(split(trim(existing), '\n')) - 1;
			csv_header = header;
			return;
		}
		/* columns only added (a ping target that answers a minute after
		 * boot, a port that came up): the rows are kept in the same file,
		 * the new cells empty. Moved to samples.prev.csv, the first rows of
		 * every boot ended up there, apart from the rest */
		let old = split(trim(first), ','), pos = [], lost = false;
		for (let c in cols) push(pos, index(old, c));
		for (let c in old) if (index(cols, c) < 0) lost = true;
		if (!lost && length(old) > 1 && old[0] == 'time') {
			let out = [ header ];
			for (let l in slice(split(trim(existing), '\n'), 1)) {
				let v = split(l, ',');
				push(out, join(',', map(pos, (i) => (i >= 0) ? (v[i] ?? '') : '')));
			}
			/* (no room for the copy: a new file, as below - the rows went on in
			 * the old one with its header, their values under the wrong names) */
			if (write_atomic(path, join('\n', out) + '\n')) {
				csv_rows = length(out) - 1;
				csv_header = header;
				return;
			}
		}
		fs.rename(path, `${RUNDIR}/samples.prev.csv`);
	}

	fs.writefile(path, header + '\n');
	csv_rows = 0;
	csv_header = header;
}

function csv_append(row) {
	let path = `${RUNDIR}/samples.csv`;
	let f = fs.open(path, 'a');
	if (!f) return;
	f.write(join(',', map(row, (v) => (v == null) ? '' : `${v}`)) + '\n');
	f.close();
	csv_rows++;

	/* full (keep_h of rows): the file becomes samples.prev.csv and a new
	 * one starts - a rename, not a rewrite. Before, every 10 % over the limit
	 * the whole file (2 MB for 24 h) was read and written again, on a USB
	 * stick too. The two files together always hold at least keep_h; the
	 * export joins them and cuts them to keep_h */
	if (csv_rows >= cfg.max_samples) {
		if (!fs.stat(path)) { csv_header = null; return; }
		fs.rename(path, `${RUNDIR}/samples.prev.csv`);
		fs.writefile(path, csv_header + '\n');
		csv_rows = 0;
	}
}

/* ------------------------------------------------------------ data push */

/*
 * Sends the timeline, history and CSV to another device over SSH (push.sh,
 * dropbear's dbclient) every push.interval_h hours, so the long history is
 * kept there and not on this router. The script writes push.json; a failed
 * try is repeated after 30 minutes at the earliest.
 */
const PUSH_SH = '/usr/share/isp-tester/push.sh';
/* monotonic time of the last start: a send that cannot write push.json
 * (busy with an older one, VARDIR full) would otherwise be started again on
 * every tick */
let push_m = null;
/* the evidence of an outage or of a long test is in RAM until the next send: a
 * restart of the router before that lost it. One more send then, at most every
 * PUSH_MORE s */
const PUSH_MORE = 3600;

function push_tick() {
	/* (monotonic: with the clock set back it was "just started" for as long
	 * as the step, and nothing was sent) */
	if (!cfg.push.enabled || mono() - started_m < 120) return;
	if (push_m != null && mono() - push_m < 300) return;
	let st;
	try { st = json(fs.readfile(`${VARDIR}/push.json`) || 'null'); } catch (e) { st = null; }
	let wait = cfg.push.interval_h * 3600;
	if (push_want) wait = min(wait, PUSH_MORE);
	/* a "running" left behind by a send that was killed (dbclient itself
	 * gives up after 300 s) counts as failed, not as sent */
	if (st && !st.ok && (st.state != 'running' || now() - (st.ts ?? 0) > 900)) wait = min(wait, 1800);
	/* (a try "in the future" after the clock was set back counts as over) */
	if (st?.ts && now() - st.ts < wait && now() >= st.ts) return;
	push_m = mono();
	push_want = false;
	system(`/bin/sh ${PUSH_SH} send >/dev/null 2>&1 &`);
}

/* ------------------------------------------------- the router's queues */

/* drops of the WAN device's own queues (qdisc.uc), summed over QDISC_EVERY:
 * one information event when they reach drop_warn - a shaper (SQM) drops
 * by design; the analysis takes them when a loss comes at the same time */
const QDISC_EVERY = 300;
let qdst = { acc: null, last: 0 };
function wan_qdisc() {
	if (!TC || !cfg.wan.device) return null;
	let list = qdisc_tick(qdisc_devs(cfg.wan.device));
	if (!length(list)) return null;
	let t = now(), n = 0, ol = 0, back = 0;
	/* a few drops now and then never reached drop_warn on their own, but were
	 * kept and added up for hours, and then reported as one burst */
	/* (due() was asked the wrong way round and never said so) */
	if (qdst.acc && (t - qdst.acc.from >= QDISC_EVERY || qdst.acc.from > t)) qdst.acc = null;
	for (let x in list) { n += x.dropped ?? 0; ol += x.overlimits ?? 0; back = max(back, x.backlog_p ?? 0); }
	if (n > 0) {
		qdst.acc ??= { n: 0, ol: 0, back: 0, from: t, devs: {} };
		qdst.acc.n += n; qdst.acc.ol += ol; qdst.acc.back = max(qdst.acc.back, back);
		for (let x in list) if (x.dropped > 0) qdst.acc.devs[x.dev] = x.kind;
	}
	if (qdst.acc && qdst.acc.n >= cfg.drop_warn && due(t, qdst.last, QDISC_EVERY)) {
		let a = qdst.acc;
		emit('info', 'wan', cfg.wan.device, 'qdisc_drops', { dev: join(', ', keys(a.devs)), n: a.n, ol: a.ol, backlog: a.back,
			kind: join(', ', uniq(values(a.devs))), from: a.from });
		qdst.acc = null;
		qdst.last = t;
	}
	return { list: map(list, (x) => ({ dev: x.dev, kind: x.kind, dropped: x.dropped, total: x.total, backlog: x.backlog_p })), n };
}

/* -------------------------------------------------------- use of ports */

/* the 1 s sampler: the busiest second of slow ports (portu.uc) and the WAN
 * load at a ping loss (wan.uc). Two sysfs files per port a second; runs
 * only while something needs it */
let peak_t = null, peak_on = false;
function sec_need() {
	return peak_on || (cfg.wan.enabled && !!cfg.wan.device);
}
function sec_work() {
	try { if (peak_on) peak_tick(); } catch (e) {}
	try { if (cfg.wan.enabled) wl_tick(cfg.wan.device); } catch (e) {}
	try { if (outage_on) uplink_second(); } catch (e) {}
}

/* the IPTV sampler already wakes the collector every second: the 1 s work
 * rides on it then, one wake-up a second instead of two */
let sec_shared = false;

function peak_timer(on) {
	peak_on = on;
	let need = sec_need() && !sec_shared;
	if (need && !peak_t && loop_up)
		peak_t = uloop.timer(1000, () => {
			peak_t.set(1000);
			sec_work();
		});
	else if (!need && peak_t) { peak_t.cancel(); peak_t = null; }
}

/* a port used to its limit for two readings in a row: information (a
 * decoder's night download may fill a 100 Mbit/s link and is no fault); the
 * analysis takes it when a freeze comes at the same time */
const FULL_EVERY = 600;
function port_full(m, r) {
	let ds = devstate[m.dev];
	if (!ds) return;
	if (r.use?.full) ds.full_n = (ds.full_n ?? 0) + 1;
	else { ds.full_n = 0; ds.full_ev = false; }
	/* once per time it is full; one that began within FULL_EVERY of the entry
	 * before was never logged, however long it lasted (looked at only in its
	 * second reading) */
	if (ds.full_n >= 2 && !ds.full_ev && due(now(), ds.last_full_ev ?? 0, FULL_EVERY)) {
		ds.last_full_ev = now();
		ds.full_ev = true;
		emit('info', m.area, m.dev, 'port_full', { dev: m.dev, speed: r.speed, pct: r.use.peak ?? r.use.avg,
			...(r.use.peak != null ? { peak: 1 } : {}), ...(r.use.mc != null ? { mc: r.use.mc } : {}),
			...(up_port(m.dev, m.area) ? { up: 1 } : {}) });
	}
}

/* ------------------------------------------- faults that did not go away */

/*
 * What is logged while the router starts (d.boot) or during a maintenance (m)
 * is not counted and not sent - and a state is logged once, when it changes.
 * An Internet that was not there after a restart, or did not come back when
 * the cables were plugged in again, stayed "the router's start" for the hours
 * it lasted: no notification, "Internet outages: 0" in the report. Still
 * there STARTUP_MAX s after the boot, or when the maintenance is over: logged
 * again, as the fault it is (d.still). Every device had its time to start by
 * then.
 */
let still_seen = {};
function still_down(devs, res) {
	let up = uptime_s(), list = [], cur = {};
	if (maint.until != null || fault_on() || lab_on() || sim_on() || su.on || restate_on() || (up != null && up < STARTUP_MAX)) {
		/* looked at again afterwards: it may have come back and gone meanwhile */
		still_seen = {};
		return;
	}
	for (let d in devs) {
		let r = res[d.dev];
		if (d.expect_up && r?.present && !r.up && !r.unused && !ctest_on(d.dev))
			push(list, [ 'link_down', 'link_up', d.area, d.dev, { dev: d.dev } ]);
		/* the device itself did not appear (a USB network card, an SFP cage) */
		else if (d.expect_up && r && !r.present)
			push(list, [ 'dev_missing', 'dev_present', d.area, d.dev, { dev: d.dev } ]);
	}
	if (wansess.up === false) push(list, [ 'wan_if_down', 'wan_if_up', 'wan', 'netifd', { iface: cfg.wan.interface } ]);
	if (wanst.down != null) push(list, [ 'wan_down', 'wan_up', 'wan', 'wan', {} ]);
	for (let x in list) {
		let key = `${x[0]}|${x[3]}`;
		cur[key] = true;
		/* looked for once per fault: the search goes through the timeline */
		if (still_seen[key]) continue;
		for (let i = length(events) - 1; i >= 0; i--) {
			let e = events[i];
			if (e.host || e.src != x[3] || (e.type != x[0] && e.type != x[1])) continue;
			/* (nor did the link come back after a cable test) */
			if (e.type == x[0] && (e.m || e.d?.boot === 1 || e.d?.ctest)) {
				emit('err', x[2], x[3], x[0], { ...x[4], ...((e.m || e.d?.boot === 1) ? { still: 1 } : {}) });
				/* its end is a recovery then, not "link up" for the first time */
				if (x[0] == 'link_down') devstate[x[3]].down_ev = true;
			}
			break;
		}
	}
	still_seen = cur;
}

/* ------------------------------------------------------------- outages */

/* what the TV shows of the line (outage.uc) */
function tv_view() {
	let there = !!(cfg.iptv.enabled && (cfg.iptv.vlan ? !vl.error || vl.cnt : cfg.iptv.device && cfg.iptv.direction == 'rx'));
	if (!there) return { there: false, bytes: null };
	let bytes = cfg.iptv.vlan ? (vl.cnt && vl.cnt_up !== false ? vl.cnt.b : null)
		: num(trim(fs.readfile(`${SYSNET}/${cfg.iptv.device}/statistics/rx_bytes`) ?? ''), null);
	let stuck = false;
	for (let i = length(events) - 1; i >= 0 && events[i].ts >= now() - 600; i--) {
		let e = events[i];
		if (e.host) continue;
		if (e.type == 'port_resume') break;
		if (e.type == 'port_stall') { stuck = true; break; }
	}
	return { there, bytes, wanted: length(keys(igmp.joined ?? {})) > 0 || iptv.state == 'stalled',
		bad: iptv.state == 'stalled' ? true : iptv.state == 'playing' ? false : null,
		/* packets of the picture lost in the last minute (null = not measured) */
		loss: (cfg.iptv.quality && tsq.last && now() - tsq.last.ts < 90 && length(tsq.last.groups)) ? length(filter(tsq.win, (e) => e.lost > 0 || e.cc > 0)) > 0 : null,
		ch_up: stuck ? true : null, ch_dec: stuck ? false : null,
		igmp_q: (cfg.iptv.igmp_query && igq.on && igq.ever) ? !igq.silent : null, querier: igq.src };
}

function outage_state() {
	let o = outage_out();
	if (o) o.repair = repair_out();
	return o;
}

/* did the router go down in order? The init script leaves a note at a
 * shutdown; without one it lost its power or crashed. null = the tester did
 * not run here before */
let clean_stop = null;
{
	let f = `${getenv('ISP_TESTER_ETC') || '/etc/isp-tester'}/clean_stop`, there = fs.stat(f) != null;
	if (there) fs.unlink(f);
	if (fs.stat(`${VARDIR}/booted`) == null) {
		fs.mkdir(VARDIR);
		fs.writefile(`${VARDIR}/booted`, there ? '1' : fs.stat(replace(f, 'clean_stop', 'outages.json')) ? '0' : '');
	}
	let v = fs.readfile(`${VARDIR}/booted`);
	clean_stop = v == '1' ? true : v == '0' ? false : null;
}

/* ------------------------------------------------------------------ tick */

function handle_clear_request() {
	let flag = `${VARDIR}/clear`;
	if (!fs.stat(flag)) return;
	fs.unlink(flag);
	events = [];
	history = { t: [], s: {} };
	history_min = { t: [], s: {} };
	agg = null;
	fs.unlink(`${RUNDIR}/history.json`);
	fs.unlink(`${RUNDIR}/samples.prev.csv`);
	/* started again on the next tick, with the columns of the ping targets
	 * measured now (a target removed from collectd keeps its column until then) */
	fs.unlink(`${RUNDIR}/samples.csv`);
	csv_header = null;
	csv_tl = [];
	csv_dl = [];
	csv_rows = 0;
	sb_clear();
	emit('info', 'system', 'collector', 'cleared', {});
	/* the maintenance goes on: without its start in the log the rest of it was
	 * ordinary time for the charts and the report */
	if (maint_on()) emit('info', 'system', 'user', 'maint_start', { until: maint.until, note: maint.note, min: int((maint.until - now()) / 60 + 0.5) });
}

function tick() {
	clk_check();
	ntp_poll();
	tvtest_poll();
	lab_poll();
	/* with due(): after the clock was set back it would not be written
	 * again until the clock caught up, and a reboot meanwhile would date the
	 * data gap from the old time */
	if (due(now(), alive_ts, 60)) alive_save(now());
	handle_clear_request();
	ctest_tick();
	push_tick();
	handle_marks();
	um_tick(false);
	handle_maint();
	notify_test();
	handle_chn_forget();
	try { ow_tick(lab_busy()); } catch (e) { warn(`isp-tester: the port's stream: ${e}\n`); }
	try { proof_tick(); } catch (e) { warn(`isp-tester: the evidence: ${e}\n`); }
	refresh_wan_device();
	refresh_wan6();
	sample_proxy();
	if (!iptv_fast()) igmp_poll();
	sample_system();
	read_log();
	dns_judge_servers();
	let dns_res = sample_dns();
	sample_pings();
	/* the start is over: a run started after this one knows it */
	if (startup_check()) alive_save(now());

	let m = mono();
	let dt = (last_mono != null) ? m - last_mono : 0;
	last_mono = m;
	/* this tick came far too late: nothing was measured in between */
	if (dt > cfg.interval * 3 + 10)
		emit('info', 'system', 'collector', 'data_gap', { from: int(now() - dt), to: now(), len: int(dt), why: 'stall' }, int(now() - dt));

	let devs = monitored_devices();
	lm_watch(map(devs, (x) => x.dev));
	let res = {};
	for (let d in devs)
		res[d.dev] = sample_device(d, dt);
	still_down(devs, res);
	/* (on its own: a mistake in it must not stop the measuring) */
	if (outage_on)
		try { outage_tick(); repair_tick(); }
		catch (e) { warn(`isp-tester: outage check failed: ${e}\n${e.stacktrace?.[0]?.context ?? ''}\n`); }

	/* ---- WAN */
	let wan = null;
	if (cfg.wan.enabled) {
		let level = 'ok', reasons = [], tl = [];
		let n_active = 0, n_fail = 0;

		for (let k, t in targets) {
			if (!t.active) continue;
			let r = t.res;
			/* the judged level (wan.uc): one lost ping of a reading with one
			 * ping is yellow, not the red "not responding" */
			let lv = (r && !t.own) ? (t.state ?? target_level(r)) : 'ok';
			push(tl, {
				label: t.label, host: t.host, level: r ? lv : 'unknown', one: r?.one || null,
				loss: r?.loss, rtt: r?.rtt, jitter: r?.jitter, since: t.since, own: t.own || null
			});
			/* the router's own address: measures nothing of the line */
			if (!r || t.own) continue;
			n_active++;
			if (lv == 'fail') n_fail++;
			if (lv != 'ok') push(reasons, { c: lv == 'fail' ? 'target_fail' : 'target_degraded', ...(t.lone ? { others_ok: 1 } : {}), t: t.label, loss: r.loss, rtt: r.rtt, jitter: r.jitter, why: target_why(r),
				...(r.one ? { one: true, read_s: cfg.wan.ping_read_s ?? 30 } : {}) });
			/* (only that host: marked in the list, the card says so) */
			if (!t.lone) level = worst(level, lv == 'fail' ? 'warn' : lv);
		}
		if (n_active > 0 && n_fail == n_active) level = 'fail';
		/* only while there is ping data: with collectd stopped (or its values
		 * older than 5 min) an outage in progress cannot end, and the card
		 * showed "Internet unreachable" for good; it is ended (wan_up) by
		 * the first values again, so no second outage is logged */
		if (wanst.down != null && n_active > 0) push(reasons, { c: 'wan_down', since: wanst.down });
		if (wansess.up === false) {
			level = 'fail';
			push(reasons, { c: 'wan_if_down', iface: cfg.wan.interface, since: wansess.since });
		}
		/* also with collectd running but no ping host configured: nothing is measured */
		if (!source.type || !length(tl))
			push(reasons, { c: 'no_ping_source', error: source.error, plugin: source.ping_plugin });

		let wdev = cfg.wan.device ? res[cfg.wan.device] : null;
		let qres = wan_qdisc();
		/* also without counters (WAN device gone): a bufferbloat in progress must be able to end */
		bloat_tick(now(), wdev?.delta?.rx_bps, wdev?.delta?.tx_bps);
		sample_sfp();
		let sfp_res = sfp_out();
		if (sfp_res?.gone) { level = worst(level, 'warn'); push(reasons, { c: 'sfp_gone', dev: sfp_res.dev, since: sfp_res.gone_since }); }
		if (sfp_res?.los) { level = worst(level, 'warn'); push(reasons, { c: 'sfp_los', since: sfp.los_since }); }
		else if (sfp_res?.drop) { level = worst(level, 'warn'); push(reasons, { c: 'sfp_weak', rx: sfp_res.rx, base: sfp_res.base }); }
		if (sfp_res?.alarm) { level = worst(level, 'warn'); push(reasons, { c: 'sfp_alarm', flags: sfp_res.flags }); }
		if (bloat.active) {
			level = worst(level, 'warn');
			push(reasons, { c: 'bufferbloat_now', add: bloat.max_add, load: bloat.bad?.load, dir: bloat.bad?.dir });
		}
		if (wdev && wdev.level != 'ok') {
			level = worst(level, wdev.level);
			for (let r in wdev.reasons) push(reasons, r);
		}
		/* the port under it; the device of a WAN not up since the start */
		for (let dev in uniq(filter([ wansess.phys, wansess.dev ], (x) => x && x != cfg.wan.device))) {
			let pdev = res[dev];
			if (pdev?.area != 'wan' || pdev.level == 'ok') continue;
			level = worst(level, pdev.level);
			for (let r in pdev.reasons) push(reasons, r);
		}
		/* IPv6 trouble while IPv4 works: yellow (pages are slow, not gone) */
		if (dns_res?.bad) {
			level = worst(level, 'warn');
			push(reasons, { c: 'dns_fail_now', pct: dns_res.bad_pct, since: dns_res.since });
		}
		for (let x in (dns_res?.servers ?? []))
			if (x.bad) { level = worst(level, 'warn'); push(reasons, { c: 'dns_server_bad', server: x.server }); }
		let v6 = v6_out();
		if (v6 && length(v6.reasons)) {
			level = worst(level, 'warn');
			for (let r in v6.reasons) push(reasons, r);
		}
		if (level == 'ok' && recent_level('wan') != 'ok') {
			level = 'warn';
			push(reasons, { c: 'recent_events' });
		}

		wan = { level, reasons, targets: tl, device: cfg.wan.device, phys: wansess.phys, interface: cfg.wan.interface,
			/* one ping per collectd reading: the card says so (no loss %, no jitter) */
			ping_coarse: ping_coarse() ? { per: cfg.wan.ping_per_read, read_s: cfg.wan.ping_read_s } : null,
			trace: cfg.wan.trace ? { tool: MTR ? 'mtr' : (TRACEROUTE ? 'traceroute' : null), running: !!trace.proc, last: trace.last || null,
				n: trace.n, cooldown: cfg.wan.trace_cooldown } : null,
			bloat: bloat_out(),
			qdisc: qres,
			sfp: sfp_res,
			v6,
			dns: dns_res,
			rx_kbps: wdev?.delta ? round(wdev.delta.rx_bps / 1000, 0) : null,
			tx_kbps: wdev?.delta ? round(wdev.delta.tx_bps / 1000, 0) : null,
			source: { type: source.type, error: source.error, sock_error: source.sock_error, ping_plugin: source.ping_plugin, gateway: gateway_ip() },
			session: (wansess.up != null) ? { up: wansess.up, uptime: wansess.uptime, ip: wansess.ip, proto: wansess.proto, reconnects: wansess.reconnects, since: wansess.since } : null };
	}

	/* ---- IPTV */
	let iptv_dev = cfg.iptv.vlan ? vl.upstream : cfg.iptv.device;
	let iptv_res = sample_iptv(iptv_dev ? res[iptv_dev] : null);
	tsm_poll();
	/* channel change times (join -> first packet -> first PMT) */
	if (iptv_res) { let z = zap_stats(null); if (z) iptv_res.zap = z; }
	let dhcp_res = dhcp_tick();
	if (iptv_res && dhcp_res != null) iptv_res.dhcp = dhcp_res;
	let decs = dec_poll();
	if (iptv_res && decs != null) {
		iptv_res.decoders = decs;
		if (dec.err) push(iptv_res.reasons, { c: 'dec_' + dec.err });
	}
	/* who sends the IGMP queries on the IPTV VLAN (and, when managed, keep the router's querier on) */
	if (iptv_res) {
		querier_tick(vl, iptv_res.igmpq);
		let qo = querier_out();
		if (qo) {
			iptv_res.querier = qo;
			for (let r in qo.reasons) {
				/* (changed by a test: said, no warning) */
				if (r.c != 'querier_test') iptv_res.level = worst(iptv_res.level, 'warn');
				push(iptv_res.reasons, r);
			}
			/* with per-VLAN snooping the bridge-wide snooping / querier / timers
			 * (sysfs) are not what the IPTV VLAN uses: the "querier off" hint was
			 * shown while the VLAN's own querier asked every 125 s */
			if (iptv_res.bridge && qo.conf?.per_vlan) {
				let c = qo.conf;
				iptv_res.bridge.snooping = (c.snooping != null) ? `${c.snooping}` : iptv_res.bridge.snooping;
				iptv_res.bridge.querier = (c.querier != null) ? `${c.querier}` : iptv_res.bridge.querier;
				if (c.version != null) iptv_res.bridge.igmp_version = `${c.version}`;
				if (c.membership) iptv_res.bridge.membership_interval = c.membership;
				if (c.query) iptv_res.bridge.query_interval = c.query;
				iptv_res.bridge.per_vlan = c.snooping != null;
			}
			if (iptv_res.bridge) iptv_res.bridge.elected = qo.who;
		}
		/* "always feed TV to these ports": what the ports have now */
		tvport_tick(vl, qo?.conf);
		let going = ow_out();
		if (going) iptv_res.out = going;
		let tv = tvport_out();
		if (tv) {
			iptv_res.tvport = tv;
			if (length(tv.diff)) {
				iptv_res.level = worst(iptv_res.level, 'warn');
				push(iptv_res.reasons, { c: 'tvport_diff', ports: tv.diff });
			}
		}
	}

	/* ---- ports */
	let ports = [];
	let ports_level = 'ok';
	for (let d in devs) {
		if (d.area != 'ports') continue;
		let r = res[d.dev];
		ports_level = worst(ports_level, r.level);
		/* the switch chip's own counters, when its driver has them; else
		 * counters that do not see what the chip forwards: no rate rather than 0 */
		let hw = r.delta ? port_hw(r.dev) : null;
		if (hw) {
			r.delta.rx_bps = hw.rx_bps;
			r.delta.tx_bps = hw.tx_bps;
			r.nodata = false;
		}
		else r.nodata = port_blind(r.dev, r.up, r.delta, iptv_res);
		push(ports, {
			dev: r.dev, label: r.label, level: r.level, reasons: r.reasons, present: r.present,
			up: r.up, speed: r.speed, duplex: r.duplex, since: r.since, expect_up: r.expect_up,
			err: r.delta?.err, crc: r.delta?.crc, drop: r.delta?.drop, counters: r.counters,
			rx_kbps: (r.delta && !r.nodata) ? round(r.delta.rx_bps / 1000, 0) : null,
			tx_kbps: (r.delta && !r.nodata) ? round(r.delta.tx_bps / 1000, 0) : null,
			...(r.nodata ? { nodata: true } : {}), ...(hw ? { hw: true } : {}), ...(r.unused ? { unused: true } : {}),
			totals: r.totals
		});
	}

	/* ---- how full each port is: average of the interval, the busiest
	 * second where it is sampled, the multicast share (portu.uc) */
	{
		let want = [];
		for (let d in devs) {
			let r = res[d.dev];
			if (!r.present) continue;
			let hw = r.chip ? port_hw(r.dev) : null;
			let rx = r.chip ? hw?.rx_bps : r.delta?.rx_bps, tx = r.chip ? hw?.tx_bps : r.delta?.tx_bps;
			r.use = r.up ? port_use(r.speed, rx, tx, peak_take(r.dev), r.qd) : null;
			if (peak_wanted(!r.chip, r.up, r.speed)) push(want, r.dev);
			port_full(d, r);
		}
		peak_set(want);
		peak_timer(length(want) > 0);
		for (let p in ports) if (res[p.dev]?.use) p.use = res[p.dev].use;
	}

	let overall = 'ok';
	if (wan) overall = worst(overall, wan.level);
	if (iptv_res) overall = worst(overall, iptv_res.level);
	overall = worst(overall, ports_level);
	/* this router's own state, before the second router's is added */
	let own = overall;

	/* ---- second router */
	let peers = peer_tick(cfg.peer.role == 'send' ? peer_hb(own, iptv_res, ports) : null);
	if (peers && length(peers.list)) overall = worst(overall, peers.level);

	/* why the row is not ok, as reason codes per area (CSV): a yellow row
	 * without an event of this router was the second router's state, or a
	 * warning kept for warn_window after an event - not readable from the
	 * row before */
	let why = [];
	let why_add = (area, lvl, reasons) => {
		if (lvl == null || lvl == 'ok') return;
		for (let r in (reasons ?? []))
			if (r?.c && index(why, `${area}:${r.c}`) < 0) push(why, `${area}:${r.c}`);
	};
	why_add('wan', wan?.level, wan?.reasons);
	why_add('iptv', iptv_res?.level, iptv_res?.reasons);
	for (let p in ports) why_add(p.dev, p.level, p.reasons);
	if (peers && length(peers.list) && peers.level != 'ok') push(why, `peer:${peers.level}`);

	/* ---- history (skip the baseline tick without deltas) */
	let t = now();
	let me = sample_self();
	let mdi_row = null;
	if (dt > 0) {
		let hv = { lvl: LEVEL[overall] };
		if (maint_on() || fault_on() || lab_on() || sim_on()) hv.maint = 1;
		if (me.cpu != null) hv['self:cpu'] = me.total;
		if (wan?.sfp?.ok) {
			if (wan.sfp.rx != null) hv['sfp:rx'] = wan.sfp.rx;
			if (wan.sfp.tx != null) hv['sfp:tx'] = wan.sfp.tx;
			if (wan.sfp.temp != null) hv['sfp:temp'] = wan.sfp.temp;
		}
		if (wan?.qdisc) hv['qdrop'] = wan.qdisc.n;
		if (wan?.rx_kbps != null) {
			hv['wan:rx'] = wan.rx_kbps;
			hv['wan:tx'] = wan.tx_kbps;
		}
		for (let x in (wan?.targets ?? [])) {
			hv[`rtt:${x.label}`] = x.rtt;
			hv[`loss:${x.label}`] = x.loss;
			hv[`jit:${x.label}`] = x.jitter;
		}
		if (iptv_res) {
			hv['iptv:kbps'] = iptv_res.kbps;
			/* lowest 1 s bitrate in this interval, so short freezes show on the chart */
			if (iptv_res.min != null) hv['iptv:min'] = iptv_res.min;
			/* picture errors found by the quality scan since the last tick */
			if (cfg.iptv.quality) {
				hv['iptv:cc'] = tsq.cc_acc;
				tsq.cc_acc = null;
				/* the worst Delay Factor / Media Loss Rate of the interval (MDI) */
				if (tsq.df_acc != null) { hv['iptv:df'] = tsq.df_acc; hv['iptv:mlr'] = tsq.mlr_acc; }
				mdi_row = { df: tsq.df_acc, mlr: tsq.mlr_acc };
				tsq.df_acc = tsq.mlr_acc = null;
				/* s watched, and those of them without a measured quality */
				if (tsq.known) { hv['iptv:w'] = tsq.known.all; hv['iptv:u'] = tsq.known.un; tsq.known = null; }
			}
		}
		for (let d in devs) {
			let r = res[d.dev];
			/* rx_errors already includes the CRC / frame errors: the larger of the two, not the sum */
			hv[`err:${d.dev}`] = (r.delta && (r.delta.err != null || r.delta.crc != null)) ? max(r.delta.err ?? 0, r.delta.crc ?? 0) : null;
			hv[`drop:${d.dev}`] = r.delta ? r.delta.drop : null;
			if (r.use) hv[`use:${d.dev}`] = r.use.peak ?? r.use.avg;
		}
		hist_add(history, t, hv, cfg.history);
		if (clk.on) clk.run_hist++;

		let mv = { ...hv };
		for (let x in (wan?.targets ?? [])) mv[`rttmax:${x.label}`] = x.rtt;
		if (iptv_res) mv['iptv:min'] = iptv_res.min ?? iptv_res.kbps;
		agg_add(t, mv);

		/* ---- CSV */
		let tlist = csv_targets(), dlist = csv_devices(devs);
		let cols = csv_columns(dlist, tlist);
		/* also when the file is gone (deleted, the USB stick re-mounted):
		 * appending would make a file without the header line */
		if (join(',', cols) != csv_header || !fs.stat(`${RUNDIR}/samples.csv`)) csv_open(cols);

		let row = [ tstamp_off(t), overall, length(why) ? join(' ', why) : null ];
		for (let x in tlist) push(row, x.t?.res?.loss, x.t?.res?.rtt, x.t?.res?.jitter);
		if (iptv_on()) {
			/* no quoting in this CSV: commas and quotes in names become spaces */
			let ch = chn_now();
			/* the name comes from the stream: a leading = + - @ would be a formula in a spreadsheet.
			 * ("-" first in the class: ucode turned "\-" into "-", and "+-@" was
			 * the range + .. @ - every group address got the apostrophe) */
			if (ch && match(ch, /^[-=+@\t]/)) ch = `'${ch}`;
			push(row, iptv_res?.state, iptv_res?.kbps, iptv_res?.min, iptv_res?.stall_s, iptv_res?.pps,
				ch ? csv_text(ch) : null, mdi_row?.df, mdi_row?.mlr);
		}
		for (let d in dlist) {
			let r = res[d];
			if (!r) { push(row, null, null, null, null, null, null, null, null); continue; }
			push(row, r.present ? (r.up ? 'up' : 'down') : 'missing', r.speed,
				r.delta?.err, r.delta?.crc, r.delta?.drop,
				r.nodata ? 'no data' : r.delta ? round(r.delta.rx_bps / 1000, 0) : null,
				r.nodata ? 'no data' : r.delta ? round(r.delta.tx_bps / 1000, 0) : null,
				r.use ? (r.use.peak ?? r.use.avg) : null);
		}
		csv_append(row);
	}

	let state = {
		outage: outage_on ? outage_state() : null,
		ts: t,
		host: HOSTNAME,
		started: started,
		interval: cfg.interval,
		overall,
		wan,
		iptv: iptv_res,
		/* the last results of the TV test tab, null = nothing tested */
		iptv_test: tvtest_out(),
		/* boot: when the router started (the counters count from then); su:
		 * its start period is still going on (boot.uc) */
		ports: { level: ports_level, list: ports, nl: lm.on || null, boot: uptime_s() != null ? int(t - uptime_s()) : null, su: su.on || null },
		own,
		peer: peer_out(),
		/* set by hand (general.role); keep = the parts unlocked on an access point */
		role: { role: cfg.role, keep: cfg.ap_keep },
		peers: peers ? peers : null,
		counts: { h1: count_events(t - 3600), h24: count_events24(t) },
		history,
		csv_rows,
		csv_keep_s: cfg.max_samples * cfg.interval,
		data: { dir: RUNDIR, link: (fs.lstat(RUNDIR)?.type == 'link') ? fs.readlink(RUNDIR) : null },
		ntp: ntp_out(),
		self: { ...me, log_stream: ls.on ? { restarts: ls.starts - 1, port: ls.port } : null,
			/* timers waking the collector every second (A6) */
			sec_timers: (iptv_fast() ? 1 : 0) + (peak_t ? 1 : 0) },
		watchdog: { timeout: WATCHDOG, mode: wd.mode, last: wd.last || null, err: wd.err },
		maint: maint.until != null ? { until: maint.until, since: maint.since, note: maint.note, active: maint_on() } : null,
		notify: notify_status()
	};
	write_atomic(`${VARDIR}/state.json`, sprintf('%J', state));
	if (moved) { moved = 0; alive_save(now()); }
	/* only after a whole tick: one that fails every time (state.json never
	 * written) must not keep procd's watchdog satisfied */
	watchdog_ping();

	notify_flush(false);
}

/* the times still running (since when, last seen), not what was logged:
 * also at a step of a trusted clock */
function shift_state(by) {
	/* ("running for 3 days" a minute after a step of 3 days, and "≥" at the
	 * uptimes that begin with this run, whose start is moved below) */
	started += by;
	first_run += by;
	for (let d, ds in devstate) {
		if (type(ds.since) == 'int') ds.since += by;
		/* since when errors, drops and pause frames are being added up */
		for (let k in [ 'err_acc', 'drop_acc', 'pause_acc' ]) if (ds[k]?.from != null) ds[k].from += by;
	}
	if (qdst.acc) qdst.acc.from += by;
	if (qdst.last) qdst.last += by;
	/* a cable test going on (web UI): its link drop would be a fault after a
	 * step forward, and every real one "the test" for as long as a step back */
	if (ctest.dev != null) ctest_shift(by);
	/* the link changes the kernel announced since the last reading */
	lm_shift(by);
	for (let k in [ 'cpu_since', 'mem_since', 'ct_since' ]) if (sys[k]) sys[k] += by;
	if (logst.min_ts != null) logst.min_ts += by;
	/* and the lines not read yet (read_log) */
	logst.step += by;
	/* messages waiting for their cooldown keep the time of the first one */
	for (let k, st in logst.kinds) { if (st.n > 0) st.ts += by; if (st.inc_ts != null) st.inc_ts += by; }
	maint_shift(by);
	if (maint_last != null && !maint_last.abs) { maint_last.until += by; maint_last.since += by; }
	sb_shift(by);
	peer_shift(by);
	wan_shift(by);
	iptv_shift(by);
	querier_shift(by);
	tvtest_shift(by);
	lab_shift(by);
	ow_shift(by);
	proof_shift(by);
	um_shift(by);
	if (outage_on) outage_shift(by);
	for (let k in [ 'cron', 'link' ]) if (who[k] != null) who[k] += by;
	boot_shift(by);
}

/* the clock was stepped while not trusted (clk_fix): the wall times this
 * run noted are moved too, or durations (link up "after 3 days", the load
 * flags' "normal again after") would carry the step */
function shift_run(by) {
	csv_shift(min(first_run, started), by, now() - by + 2);
	shift_state(by);
}

/* ------------------------------------------------------------------ main */

fs.mkdir(RUNDIR);
fs.mkdir(VARDIR);

/*
 * Collected in RAM before the USB folder was there (the init script puts it
 * aside in <RUNDIR>/ram when the folder already holds a timeline): joined to
 * what the stick has. It used to be copied over it - a stick mounted after
 * the monitor had started lost its whole timeline and history to the few
 * minutes in RAM.
 */
function merge_ram() {
	let dir = `${RUNDIR}/ram`;
	if (fs.stat(dir)?.type != 'directory') return;
	let rd = (p, dflt) => { try { return json(fs.readfile(p) || 'null') ?? dflt; } catch (e) { return dflt; } };
	let a = rd(`${RUNDIR}/events.json`, []), b = rd(`${dir}/events.json`, []);
	if (type(b) == 'array' && length(b)) {
		/* (a copy of what the stick has already comes back with it when the
		 * folder was cleared in the settings and set again: once only) */
		let all = (type(a) == 'array') ? a : [], have = {};
		let key = (e) => `${e?.ts}|${e?.host ?? ''}|${e?.src}|${e?.type}|${sprintf('%J', e?.d)}`;
		for (let e in all) have[key(e)] = true;
		for (let e in b) if (!have[key(e)]) push(all, e);
		ev_resort(all);
		write_atomic(`${RUNDIR}/events.json`, sprintf('%J', cut_events(all)));
	}
	let ha = rd(`${RUNDIR}/history.json`, null), hb = rd(`${dir}/history.json`, null);
	if (type(hb?.t) == 'array' && type(hb?.s) == 'object') {
		if (type(ha?.t) != 'array' || type(ha?.s) != 'object') ha = { t: [], s: {} };
		let from = length(ha.t) ? ha.t[length(ha.t) - 1] : null;
		for (let i = 0; i < length(hb.t); i++) {
			if (from != null && hb.t[i] <= from) continue;
			let v = {};
			for (let k, arr in hb.s) v[k] = arr[i];
			hist_add(ha, hb.t[i], v, cfg.long_history);
		}
		write_atomic(`${RUNDIR}/history.json`, sprintf('%J', ha));
	}
	let sa = fs.readfile(`${RUNDIR}/samples.csv`), sb = fs.readfile(`${dir}/samples.csv`);
	let nb = index(sb ?? '', '\n');
	if (nb > 0) {
		if (sa != null && substr(sa, 0, nb + 1) == substr(sb, 0, nb + 1)) {
			let have = {};
			for (let l in split(sa, '\n')) have[l] = true;
			let add = filter(split(substr(sb, nb + 1), '\n'), (l) => l != '' && !have[l]);
			write_atomic(`${RUNDIR}/samples.csv`, rtrim(sa, '\n') + '\n' + (length(add) ? join('\n', add) + '\n' : ''));
		}
		else {
			/* other columns: the stick's rows are the file before */
			if (sa != null) fs.rename(`${RUNDIR}/samples.csv`, `${RUNDIR}/samples.prev.csv`);
			write_atomic(`${RUNDIR}/samples.csv`, sb);
		}
	}
	/* the rest (channel names, the line's peak): when the stick has none */
	for (let f in (fs.lsdir(dir) ?? [])) {
		if (fs.stat(`${RUNDIR}/${f}`) == null) write_atomic(`${RUNDIR}/${f}`, fs.readfile(`${dir}/${f}`) ?? '');
		fs.unlink(`${dir}/${f}`);
	}
	fs.rmdir(dir);
}
try { merge_ram(); } catch (e) { warn(`isp-tester: the data from RAM could not be joined: ${e}\n`); }

let old;
try { old = json(fs.readfile(`${RUNDIR}/events.json`) || '[]'); } catch (e) { old = null; }
if (type(old) == 'array') events = old;
/* (written by a version before emit() made them whole) */
for (let e in events) if (type(e?.ts) == 'double') e.ts = int(e.ts);

/* keep chart history across collector restarts (e.g. after saving settings) */
let load_hist = (name, max) => {
	let h;
	try { h = json(fs.readfile(`${name == 'state.json' ? VARDIR : RUNDIR}/${name}`) || 'null'); } catch (e) { h = null; }
	if (name == 'state.json') h = h?.history;
	if (type(h?.t) != 'array' || type(h?.s) != 'object') return { t: [], s: {} };
	let n = length(h.t);
	for (let k, arr in h.s)
		if (type(arr) != 'array' || length(arr) != n) return { t: [], s: {} };
	if (n > max) {
		h.t = slice(h.t, n - max);
		for (let k, arr in h.s) h.s[k] = slice(arr, n - max);
	}
	return h;
};
/* the chip counters of the ports: one ethtool call per port per this many s */
pq_init({ iv: cfg.portq.interval || cfg.interval });
iptv_init({ cfg, emit, recent_level, events: () => events, save_events, querier_none, querier_query, querier_router, querier_off,
	left_open: open_before, chan_noted: peer_zap, rejudged: peer_rejudged,
	/* the TV test tab: its channel is no decoder's, the journal goes to it too */
	test_chan, test_mac, jrn_new: tvtest_entry, fault_at,
	/* a part an access point has no use for, not unlocked by the user */
	ap_skips: (part) => cfg.role == 'ap' && index(cfg.ap_keep, part) < 0 });
querier_init({ cfg, emit, left_open: open_before,
	testing: () => [ ...lab_changes(), ...(fault_snoop() ? [ { id: 'snooping' } ] : []) ] });
tvport_init({ cfg });
tvtest_init({ cfg, emit, events: () => events, peer_tv, peers: peer_list, lab_busy });
lab_init({ cfg, emit, watched, home_ports, wan_dev: () => wansess.dev, maint: maint_on,
	busy: () => tvtest_busy() || fs.stat(`${VARDIR}/outage.undo`) != null });
um_init({ emit, events: () => events, save_events, measured: measured_around });
proof_init({ cfg, helper: TSMON, emit, chn_name, in_state: () => tsq.r, up: () => vl.upstream, days: days_around,
	/* what the port itself has lost: frames that did not get here */
	crc: (p) => { let c = pq_read(p, 5)?.c, n = num(rd(p, 'statistics/rx_dropped'), 0) + num(rd(p, 'statistics/rx_errors'), 0); return n + (c?.crc_rx ?? 0) + (c?.err_rx ?? 0) + (c?.dropb_rx ?? 0); },
	ask: () => { /* (only one that says it captures: an older helper would end) */ if (tsq.r?.cap && tsq.proc) kill_pids('USR1', [ tsq.proc.pid() ]); } });
ow_init({ cfg, helper: TSMON, emit, watched, chn_name, in_state: () => tsq.r, port_drops: (p) => { let c = pq_read(p, 5)?.c; return c?.dropb_tx ?? null; },
	/* (the journal is by the wall's clock) */
	left: (grp, a, b) => { let o = now() - mono(); return length(filter(tsq.jrn ?? [], (e) => e.k == 'L' && e.grp == grp && e.ts - o >= a && e.ts - o <= b)) > 0; } });
wan_init({ cfg, emit, left_open: open_before, ubus: () => (ubus_conn ??= require('ubus').connect()), ubus_drop: () => { ubus_conn = null; }, ubus_objects });
if (outage_on) {
	let ver = versions(), tv_c = { m: null };
	outage_init({ cfg, emit, events: () => events, boot: () => su.on, uptime: uptime_s, ver: () => ver,
		/* (asked several times a tick) */
		tv: () => { let m = mono(); if (tv_c.m == null || m - tv_c.m > 1) tv_c = { m, v: tv_view() }; return tv_c.v; },
		sys: () => ({ ct: cfg.system.enabled ? !!sys.ct : null, mem: !!sys.mem, cpu: !!sys.cpu, clock_bad: ntp.state == 'unsynced' ? true : ntp.state == 'synced' ? false : null }),
		own_addrs: local_addrs, log_since: () => log_from, busy: () => fault_on() || tvtest_busy() || lab_busy(true), helper: () => !!TSMON, sim: () => fault_on() || lab_on() || sim_on(),
		peer_ports, ask_peer: peer_ask, request: repair_request, reboot_own: () => clean_stop == null ? null : !clean_stop });
	repair_init({ cfg, emit, busy: () => fault_on() || tvtest_busy() || lab_busy(true), maint: maint_on, peers: peer_list, ask_peer: peer_ask });
	try { outage_load(); } catch (e) { warn(`isp-tester: the outage journal was not loaded: ${e}\n`); }
}
clock_init({ events: () => events, history: () => history, history_min: () => history_min,
	/* (a minute starts at :00 also after a step of 137 s: the next point
	 * of the same minute found another start, and the minute was written in two) */
	agg_shift: (by) => { if (agg) { agg.t += by; agg.t -= agg.t % 60; } }, shift_started: shift_run, shift_state: (by) => { shift_state(by); boot_step(by); },
	step_alive: (by) => { moved += by; alive_save(now()); }, emit, save_events, uptime_s });
peer_init({ cfg, hostname: HOSTNAME, peer_result: (r) => { if (outage_on) outage_result('tcp', r); }, started: () => started, maint_on, maint_until: () => maint.until,
	store_event, save_events, emit, clock_check: clk_check, events: () => events,
	isp_side, own_restart, untrusted: () => clk.on, chan_changed: () => iptv.chan_t, dec_off: dec_off_now, zap_back, STARTUP_MAX });
try { peer_out_load(); } catch (e) {}
standby_init({ events: () => events, emit, save_events, peer_update });
boot_init({ cfg, events: () => events, uptime_s, ntp: () => ntp, targets: () => targets, wansess: () => wansess });
maint_load();
history = load_hist('state.json', cfg.history);
chn_load();
try { notify_load(events); } catch (e) {}
history_min = load_hist('history.json', cfg.long_history);

clk_init();
startup_init();
gap_check();

/* one monitor_start per boot's start: a run restarted within the first
 * minutes (procd after a crash, settings saved at once) is noted on the first */
{
	let ms = start_event();
	if (ms) {
		ms.d.restarts = (ms.d.restarts ?? 0) + 1;
		ms.d.restart_why = run.prev.why;
		save_events();
	}
	else
		emit('info', 'system', 'collector', 'monitor_start', { interval: cfg.interval, iptv_interval: iptv_fast() ? cfg.iptv.sample_interval : null,
			uptime: int(uptime_s() ?? 0), ...(run.prev ? { prev: run.prev.why } : {}) });
}

uloop.init();
loop_up = true;
/* link changes as the kernel announces them, when ucode-mod-rtnl is there */
try { lm_start(); } catch (e) {}
/* the system log as a stream: one logread -f instead of one logread a tick */
if (cfg.logread) try { ls_start(); } catch (e) {}
/* one of these failing at the router's start (an interface not up yet)
 * ended the whole run, and procd started it again: two runs and two
 * monitor_start in the first 20 s. Each one on its own, the run goes on */
/* the lease got before this run: the log still has it, unless it is too short */
function lease_history() {
	if (!outage_on || !cfg.logread || !LOGREAD) return;
	let first = parse_log_line(trim(cmd_read(`${LOGREAD} 2>/dev/null | head -n 1`) ?? ''));
	log_from = first?.ts ?? now();
	for (let l in split(cmd_read(`${LOGREAD} -e udhcpc 2>/dev/null`) ?? '', '\n')) {
		let x = parse_log_line(l);
		if (x?.prog == 'udhcpc' && x.iface == cfg.wan.interface) lease_line(x, true);
	}
}
for (let f in [ peer_start, bloat_load_peak, refresh_wan_device, lease_history, read_log, tvtest_start, lab_boot ]) {
	try { f(); }
	catch (e) { warn(`isp-tester: start step failed: ${e}\n${e.stacktrace?.[0]?.context ?? ''}\n`); }
}

let timer;
timer = uloop.timer(1000, () => {
	timer.set(cfg.interval * 1000);
	try {
		tick();
	}
	catch (e) {
		warn(`isp-tester: tick failed: ${e}\n${e.stacktrace?.[0]?.context ?? ''}\n`);
	}
});

let iptv_timer;
sec_shared = iptv_fast() && cfg.iptv.sample_interval == 1;
if (iptv_fast()) {
	try { iptv_fast_sample(); }
	catch (e) { warn(`isp-tester: iptv sample failed: ${e}\n`); }
	iptv_timer = uloop.timer(int(cfg.iptv.sample_interval * 1000), () => {
		iptv_timer.set(int(cfg.iptv.sample_interval * 1000));
		try {
			/* a step of the clock is caught here too, not only on the next
			 * main tick: what this sampler noted after the step (the times of
			 * joins, the start of a stop, a stall event marked for fixing) was
			 * moved by the step once more when the tick found it - a channel
			 * joined "an hour from now" kept a switch-off from being seen */
			clk_check();
			iptv_fast_sample();
			tvtest_poll();
			lab_poll();
			if (sec_shared) sec_work();
		}
		catch (e) {
			warn(`isp-tester: iptv sample failed: ${e}\n${e.stacktrace?.[0]?.context ?? ''}\n`);
		}
	});
}

uloop.run();

/* uloop ends on SIGTERM / SIGINT (procd's stop, a restart after saving the
 * settings): what is still waiting is written, so the last half second of
 * events is not lost */
/* what waits for its cooldown (errors, drops, pause frames of a port, repeated
 * messages of the system log): Save & Apply within a minute of the last entry
 * lost it - CRC errors counted and never written */
function flush_waiting() {
	late_run(true);
	for (let dev, ds in devstate) write_acc(ds, dev, ds.area ?? 'ports');
	for (let k, st in logst.kinds) if (st.n > 0) log_emit(k);
}
try { tvtest_exit(); } catch (e) {}
try { lab_exit(); } catch (e) {}
try { ow_exit(); } catch (e) {}
try { proof_exit(); } catch (e) {}
try { um_tick(true); } catch (e) {}
if (outage_on) try { repair_exit(); outage_exit(); } catch (e) {}
try { flush_waiting(); } catch (e) {}
try { notify_save(); } catch (e) {}
try { peer_out_save(); } catch (e) {}
try { flush_events(); } catch (e) {}
/* and the minute not over yet: every Save & Apply left a hole of up to a
 * minute in the 24 h chart */
try { agg_flush(); } catch (e) {}
try { ls_stop(); } catch (e) {}
