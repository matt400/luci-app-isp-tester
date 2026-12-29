'use strict';

/*
 * luci-app-isp-tester: the TV test tab ("Test IPTV"), run by the collector.
 *   observation   tvobs.uc    sends nothing, up to the time chosen
 *   quick check   tvquick.uc  sends nothing, about a minute
 *   failures      tvfault.uc  brought about by hand on the channel watched
 *   active tests  tvactive.uc isp-tester-igmp asks the ISP for a channel nobody
 *                             here watches and leaves it again
 * The page only leaves requests (rpcd appends them to REQ) and reads STATE:
 * closing it stops nothing. One quick check or active run at a time; the
 * observation may go on beside them and does not see the test channel
 * (test_chan, iptv.uc). Whatever ends an active run - its end, Stop, the time
 * limit, a restart of the collector - the test channel is left and the filter
 * goes.
 *
 * The test channel must not flood the home: the bridge sends a channel nobody
 * asked for to every multicast router port ("always feed TV to these ports" =
 * mcast_router 2), 5-12 Mbit/s on a 100 Mbit/s port. So before anything is
 * sent, an nft rule drops its data where it enters the bridge. The packet
 * sockets of isp-tester-igmp and isp-tester-tsmon see it before that. The rule
 * names its groups in a set whose entries time out by themselves: even when
 * everything is killed at once, no channel stays blocked. A port of a switch
 * chip towards the ISP is another matter: the chip may pass the channel on
 * without the CPU, where no rule sees it - the user has to agree first.
 *
 * tvtest_init(ctx): cfg, emit, events(), save_events()
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { VARDIR, SYSNET, PROC, NFT, TSMON, find_bin, now, mono, num, round, valid_dev, valid_group, valid_ip, mc_ignored, write_atomic, kill_pids, absf, cmd_read } from './common.uc';
import { rd, read_cpus, is_switch_port, versions } from './sysinfo.uc';
import { pq_read } from './portq.uc';
import { tsq, vl, igmp, dec, hwp, port_tx, tsm_peek, PEEK_S, is_data, is_av, chn_name, igmpq_limit, resume_by, jrn_out_seen, jrn_whole, uplink_trouble, tsq_target, igmpq_expected } from './iptv.uc';
import { querier_out } from './querier.uc';
import { tvport_out } from './tvport.uc';
import { obs_init, obs_entry, obs_step, obs_out, obs_start, obs_stop, obs_load, obs_save, obs_on, obs_due, obs_shift, obs_hold } from './tvobs.uc';
import { quick_judge, quick_ready, QUICK_MAX } from './tvquick.uc';
import { TESTS, FULL, active_judge } from './tvactive.uc';
import { causes } from './tvcause.uc';
import { fault_init, fault_boot, fault_exit, fault_shift, fault_start, fault_stop, fault_tick, fault_out, fault_info, fault_answer, fault_on } from './tvfault.uc';

let C = null;

const IGMPT = find_bin('ISP_TESTER_IGMP', [ '/usr/sbin/isp-tester-igmp' ]);
const ETC = getenv('ISP_TESTER_ETC') || '/etc/isp-tester';
const REQ = `${VARDIR}/tvtest.req`, STATE = `${VARDIR}/tvtest.json`, RUN = `${VARDIR}/tvtest.run`;
const OUT = `${VARDIR}/tvtest.igmp`, STAMP = `${VARDIR}/tvtest.stamp`, RES = `${ETC}/tvtest.json`;
const KEEP = 5;             /* results kept on flash */
const ACTIVE_MAX = 1500;    /* s: no active run is longer */
const LINGER = 45;          /* s after a run in which the channel may still trail off */
const SETTLE_S = 12;        /* s after a run until the filter goes (the ISP stops the channel) */
const LISTEN_MAX = 4;       /* home ports listened to in a quick check */

/* (assigned further down: ucode does not hoist functions) */
let active_end = null, arm = null, busy_groups = null;

let T = { run: null, win: [], filt: null, timer: null, recs: [], err: null, wrote: 0, mac: null, causes: null, caus_t: 0, ver: null };

/* ---------------------------------------------------- the test channel */

/* was grp the test's own channel at ts? */
function test_chan(grp, ts) {
	for (let w in T.win)
		if (w.grp == grp && ts >= w.from - 1 && (w.to == null || ts <= w.to)) return true;
	return false;
}
function test_mac() { return T.mac; }

/* on an entry logged while an active run went on (its context, no verdict) */
const MARKED = { stream_stall: true, stream_dip: true, stream_jitter: true, ts_errors: true, port_stall: true, igmp_noanswer: true };
function tvtest_mark(e) {
	if (T.run?.what == 'active' && e.area == 'iptv' && !e.host && MARKED[e.type]) e.d.test = 1;
}

/* ------------------------------------------------------------ the filter */

function nft(text) {
	if (!NFT) return false;
	let p = fs.popen(`${NFT} -f - 2>/dev/null`, 'w');
	if (!p) return false;
	p.write(text);
	return p.close() == 0;
}

function filter_tables() {
	let out = [];
	for (let l in split((NFT ? cmd_read(`${NFT} list tables bridge 2>/dev/null`) : null) ?? '', '\n')) {
		let m = match(l, /^table bridge (isp_tester_t[0-9]+)$/);
		if (m) push(out, m[1]);
	}
	return out;
}

/* (its data only: the ISP's questions about it have the same address) */
function filter_text(tab, dev, vid, untagged, grps, secs) {
	let el = join(', ', map(grps, (g) => `${g} timeout ${secs}s`));
	return `table bridge ${tab} {\n` +
		`\tset g { type ipv4_addr; flags timeout; elements = { ${el} } }\n` +
		`\tchain pre {\n\t\ttype filter hook prerouting priority -300; policy accept;\n` +
		`\t\tiifname "${dev}" ether type 8021q vlan id ${vid} ip daddr @g ip protocol udp counter drop\n` +
		(untagged ? `\t\tiifname "${dev}" ether type ip ip daddr @g ip protocol udp counter drop\n` : '') +
		`\t}\n}\n`;
}

function filter_on(dev, vid, untagged, grps, secs) {
	let tab = `isp_tester_t${now() % 1000000}`;
	if (!nft(filter_text(tab, dev, vid, untagged, grps, secs))) return false;
	T.filt = { tab, off: null };
	return true;
}

/* some of its channels pass from now on, the others do not yet */
function filter_pass(grps) {
	if (T.filt && length(grps)) nft(`delete element bridge ${T.filt.tab} g { ${join(', ', grps)} }\n`);
}

function filter_off() {
	if (!T.filt) return;
	nft(`delete table bridge ${T.filt.tab}\n`);
	T.filt = null;
}

/* ---------------------------------------------------------- the results */

function recs_load() {
	let j;
	try { j = json(fs.readfile(RES) || 'null'); } catch (e) { j = null; }
	T.recs = (type(j?.list) == 'array') ? slice(filter(j.list, (r) => type(r) == 'object' && type(r.ts) == 'int'), -KEEP) : [];
}

function ver_key(v) { return `${v?.o}|${v?.k}|${v?.p}`; }

/* the newest result of one part, measured with the software of now */
function newest(part) {
	for (let i = length(T.recs) - 1; i >= 0; i--)
		if (T.recs[i][part] && ver_key(T.recs[i].ver) == ver_key(T.ver)) return T.recs[i][part];
	return null;
}

/* the last result of each active test, measured with the software of now: A8 done
 * by itself after the full set leaves the others standing, and a run that got
 * nowhere does not take the place of a good one. ts: of an older run */
function newest_active() {
	let by = {}, top = null, weak = (x) => x.res == 'unknown' && index([ 'not_run', 'no_stream', 'part' ], x.why) >= 0;
	for (let i = length(T.recs) - 1; i >= 0; i--) {
		let a = T.recs[i].active;
		if (!a || ver_key(T.recs[i].ver) != ver_key(T.ver)) continue;
		top ??= a;
		for (let x in (a.res ?? []))
			if (!by[x.id] || (weak(by[x.id]) && !weak(x))) by[x.id] = (a === top) ? x : { ...x, ts: a.ts };
	}
	return top ? { ...top, res: filter(map(TESTS, (t) => by[t]), (x) => x != null) } : null;
}

/* what the timeline of the last day says (causes: "log") */
function log_counts(t) {
	let o = { h: 0, port_stall: 0, link: 0, loss: 0, load: 0 }, evs = C.events ? C.events() : [], old = t;
	for (let e in evs) {
		if (e.host || e.ts > t) continue;
		if (e.ts < old) old = e.ts;
		if (e.ts < t - 86400 || e.m) continue;
		if (e.type == 'port_stall') o.port_stall++;
		else if (e.type == 'stream_stall' && e.d?.who == 'link') o.link++;
		else if (e.type == 'ts_errors' && e.lvl != 'info') o.loss++;
		else if (e.type == 'cpu_high' || e.type == 'conntrack_full' || e.type == 'port_full') o.load++;
	}
	o.h = min(24, int((t - old) / 3600));
	return o;
}

function conclude(t) {
	let o = obs_out() ?? newest('obs');
	T.causes = causes({ obs: o ? { ...o, now: t } : null, quick: newest('quick')?.res, active: newest_active()?.res, log: log_counts(t) });
	T.caus_t = t;
	return T.causes;
}

/* a part that is finished goes to flash (once per test, never while it runs).
 * Quick check, active run and observation of the same day and software are one
 * result, so "before" and "after" an update can be put side by side; a part
 * done again starts a new one */
function record(part, data) {
	let t = now(), r = T.recs[length(T.recs) - 1];
	T.ver = versions();
	if (!r || r[part] || ver_key(r.ver) != ver_key(T.ver) || absf(t - r.ts) > 86400) {
		r = { ts: t, ver: T.ver };
		push(T.recs, r);
		if (length(T.recs) > KEEP) T.recs = slice(T.recs, -KEEP);
	}
	r[part] = data;
	r.causes = conclude(t);
	fs.mkdir(ETC);
	write_atomic(RES, sprintf('%J', { v: 1, list: T.recs }));
}

function obs_brief(o) {
	return { ...o, recent: slice(filter(o.recent, (x) => x.stop), -10) };
}

/* ---------------------------------------------------------------- state */

function run_out() {
	let r = T.run;
	if (!r) return null;
	if (r.what == 'fault') return fault_out();
	let o = { what: r.what, ts: r.ts, tests: r.tests, ch: r.ch, stopping: r.stopping ? 1 : null };
	if (r.what == 'quick') {
		let s = mono() - r.m0, g = r.gq[0];
		o.secs = round(s, 0);
		o.wait = g ? 'answers' : 'query';
		let whole = g ? s + max(0, g.ts + (g.mr ?? 10) + 2 - now()) : min(QUICK_MAX, max(s + 5, igmpq_expected() + 10));
		o.left = round(max(0, whole - s), 0);
		o.pct = int(min(99, s * 100 / max(whole, 1)));
	}
	else for (let k in [ 'pct', 'left', 'cur', 'leaves', 'kbps' ]) o[k] = r.st?.[k];
	return o;
}

function state_write(force) {
	let t = now();
	if (!force && t - T.wrote < (T.run ? 1 : 5) && t >= T.wrote) return;
	T.wrote = t;
	write_atomic(STATE, sprintf('%J', { v: 1, ts: t, run: run_out(), obs: obs_out(), err: T.err, causes: T.causes,
		/* the port towards the ISP is one of the switch chip; no message of a
		 * decoder seen there although the helper has listened for a while */
		sw: valid_dev(vl.upstream) && is_switch_port(vl.upstream),
		/* what may not be the test channel: watched or arriving now */
		busy: busy_groups(),
		blind: tsq.proc != null && t - tsq.started > 900 && !jrn_out_seen() }));
}

/* for state.json (the report, the analysis): nothing was tested = null */
function tvtest_out() {
	let o = obs_out();
	if (!o && !length(T.recs)) return null;
	let r = T.recs[length(T.recs) - 1];
	if (now() - T.caus_t > 60 || now() < T.caus_t) conclude(now());
	return { run: T.run?.what, ver: T.ver, ts: r?.ts, quick: newest('quick'), active: newest_active(),
		obs: o ? obs_brief(o) : newest('obs'), causes: T.causes };
}

function fail(what, code, more) {
	T.err = { what, code, ts: now(), ...(more ?? {}) };
	state_write(true);
	return false;
}

/* one entry per start and end; no address in it, only the channel's name */
function log(op, what, more) {
	C.emit('info', 'iptv', 'test', 'iptv_test', { op, what, ...(more ?? {}) });
}

function tally(res) {
	let o = { ok: 0, problem: 0, unknown: 0, na: 0 };
	for (let x in res) o[x.res]++;
	return o;
}

/* --------------------------------------------------------- the quick check */

function softnet() {
	let n = null;
	for (let l in split(fs.readfile(`${PROC}/net/softnet_stat`) ?? '', '\n')) {
		let f = split(trim(l), /\s+/);
		if (length(f) > 2) n = (n ?? 0) + hex(f[1]);
	}
	return n;
}

function port_read(dev, up) {
	let c = pq_read(dev, true)?.c ?? {};
	let drop = (c.dropb_rx != null || c.dropb_tx != null) ? (c.dropb_rx ?? 0) + (c.dropb_tx ?? 0) : null;
	return { crc: c.crc_rx, drop, pause: c.pause_rx, carrier: num(rd(dev, 'carrier_changes'), null),
		speed: num(rd(dev, 'speed'), null), duplex: rd(dev, 'duplex'), up: rd(dev, 'carrier') != '0', uplink: up };
}

/* the channels watched here now: { grp: [ ports ] } */
function watched() {
	let out = {};
	for (let g in (igmp.groups ?? [])) {
		if (is_data(g) || !(is_av(g) || chn_name(g) != null)) continue;
		out[g] = [];
		for (let e in (vl.mdb ?? []))
			if (e.grp == g && valid_dev(e.port) && e.port != vl.upstream && e.port != vl.bridge &&
			    e.state != 'permanent' && e.state != 'static' && index(vl.ports, e.port) >= 0 && index(out[g], e.port) < 0) push(out[g], e.port);
	}
	return out;
}

function home_ports() {
	let out = [];
	for (let g, l in watched()) for (let p in l) if (index(out, p) < 0) push(out, p);
	for (let p in (C.cfg.tvport?.ports ?? [])) if (p != vl.upstream && index(vl.ports, p) >= 0 && index(out, p) < 0) push(out, p);
	return out;
}

function listen_state(p) { return `${VARDIR}/tvtest.${p}.json`; }

/* isp-tester-tsmon on a home port, IGMP only: it only listens */
function listen_start(r) {
	r.ears = {};
	let vid = C.cfg.iptv.vlan;
	if (!TSMON || !vid) return;
	for (let p in slice(r.ports, 0, LISTEN_MAX)) {
		fs.unlink(listen_state(p));
		let h = uloop.process(TSMON, [ '-i', p, '-v', `${int(vid)}`, '-u', '-d', 'in', '-Q', '-I', '-o', listen_state(p) ], getenv(), () => null);
		if (h) r.ears[p] = h;
	}
}

function listen_stop(r) {
	kill_pids('TERM', map(values(r.ears ?? {}), (h) => h.pid()));
	for (let p in keys(r.ears ?? {})) fs.unlink(listen_state(p));
	r.ears = {};
}

function listen_read(r) {
	for (let p in keys(r.ears)) {
		let j;
		try { j = json(fs.readfile(listen_state(p)) || 'null'); } catch (e) { j = null; }
		if (type(j?.jrn) != 'array') continue;
		let l = r.lan[p] ??= [], last = r.lan_s[p] ?? 0;
		for (let e in j.jrn)
			if (e.s > last) { r.lan_s[p] = e.s; if (e.k == 'r' && e.w >= r.ts) push(l, { grp: e.grp, ts: +e.w }); }
	}
}

function quick_start() {
	if (!C.cfg.iptv.enabled || !tsq.proc) return fail('quick', 'no_helper');
	let r = { what: 'quick', ts: now(), m0: mono(), gq: [], up: [], lan: {}, lan_s: {}, ch: null, n: 0, seen: {}, kbps: {}, q: {}, cpu: null, sirq: null };
	r.ports = home_ports();
	r.dev = vl.upstream || tsq_target()?.dev;
	r.p0 = {};
	for (let p in r.ports) r.p0[p] = port_read(p, false);
	if (valid_dev(r.dev)) r.p0[r.dev] = port_read(r.dev, true);
	r.tx0 = {};
	for (let p in r.ports) r.tx0[p] = port_tx(p);
	r.soft0 = softnet();
	r.cpus = read_cpus();
	r.cpu_m = mono();
	r.drops0 = tsq.r?.drops;
	T.run = r;
	T.err = null;
	listen_start(r);
	log('start', 'quick');
	return true;
}

function quick_sample(r) {
	r.n++;
	listen_read(r);
	for (let g, ports in watched()) {
		let s = r.seen[g] ??= { n: 0, ports: {} };
		s.n++;
		for (let p in ports) s.ports[p] = true;
	}
	let j = tsq.r;
	if (type(j?.groups) == 'array' && j.tsw !== r.tsw) {
		r.tsw = j.tsw;
		for (let g in j.groups) {
			let q = r.q[g.grp];
			if (!q || q.id != g.id || q.pid != j.pid) q = r.q[g.grp] = { id: g.id, pid: j.pid, a: g, secs: 0, k: 0, df: 0 };
			q.b = g;
			if ((g.idle ?? 0) <= 2) { q.secs++; q.k += g.kbps ?? 0; }
			/* (the burst at a channel's start is no jitter, as in quality_more) */
			let d = (type(g.df) == 'array') ? g.df[length(g.df) - 1] : null;
			if ((g.age ?? 0) >= 30 && d > q.df) q.df = d;
		}
	}
	/* the busiest core over 5 s at a time */
	if (mono() - r.cpu_m >= 5) {
		let c = read_cpus();
		for (let k, v in (c ?? {})) {
			let p = r.cpus?.[k], dt = p ? v.total - p.total : 0;
			if (dt <= 0) continue;
			let busy = 100 - (v.idle - p.idle) * 100.0 / dt;
			if (r.cpu == null || busy > r.cpu) { r.cpu = busy; r.sirq = (v.sirq - p.sirq) * 100.0 / dt; }
		}
		r.cpus = c;
		r.cpu_m = mono();
	}
}

/* what was noted, in the shape quick_judge() takes */
function quick_data(r) {
	let Q = querier_out(), s = mono() - r.m0, chans = [], q = {}, ports = {}, tx = {}, blind = {};
	for (let g, x in r.seen) {
		/* (a channel only passed by while zapping is not judged) */
		if (x.n < r.n * 0.8) continue;
		let m = r.q[g];
		push(chans, { grp: g, ch: chn_name(g) ?? null, ports: sort(keys(x.ports)), kbps: (m?.secs > 0) ? m.k / m.secs : 0 });
	}
	for (let i = 0; i < length(chans); i++) chans[i].ch ??= `#${i + 1}`;
	for (let g, m in r.q) {
		let d = (k) => max(0, (m.b?.[k] ?? 0) - (m.a?.[k] ?? 0)), tr = (k) => max(0, (m.b?.tr?.[k] ?? 0) - (m.a?.tr?.[k] ?? 0));
		q[g] = { cc: d('cc'), lost: d('lost'), tei: d('tei'), gaps: d('gaps'), pat: tr('pat'), pmt: tr('pmt'), pcr: tr('pcr_gap'), df: m.df, secs: m.secs };
	}
	for (let p, a in r.p0) {
		let b = port_read(p, a.uplink), inc = (k) => (a[k] != null && b[k] != null) ? max(0, b[k] - a[k]) : null;
		ports[p] = { ...b, crc: inc('crc'), drop: inc('drop'), pause: inc('pause'), carrier: inc('carrier') };
	}
	for (let p, a in r.tx0) {
		let b = port_tx(p);
		/* a switch port without the chip's own counters does not count what the chip forwards */
		if (hwp.sw(p) && !hwp.read(p)) blind[p] = true;
		if (a && b && b.m - a.m > 5 && b.b >= a.b) tx[p] = (b.b - a.b) * 8 / (b.m - a.m) / 1000;
	}
	let sn = softnet(), dr = tsq.r?.drops;
	return { upto: tsq.r?.tsw, secs: int(s), mode: C.cfg.querier?.mode, who: Q?.who, every: igmpq_expected(), snooping: Q?.conf?.snooping,
		filter: C.cfg.querier?.mode == 'router' && !!Q?.nft?.ok,
		gq: r.gq, seen: jrn_out_seen(), whole: jrn_whole(r.ts, now()), sw_up: valid_dev(r.dev) && is_switch_port(r.dev),
		up: r.up, lan: length(keys(r.lan)) ? r.lan : null, chans, fed: tvport_out()?.active ?? [], blind, tx, ports, q,
		peer: C.peer_tv?.(), df_warn: C.cfg.iptv.df_warn, cpu: r.cpu != null ? round(r.cpu, 0) : null, sirq: r.sirq != null ? round(r.sirq, 0) : null,
		cpu_warn: C.cfg.system?.cpu_warn, softnet: (sn != null && r.soft0 != null) ? max(0, sn - r.soft0) : null,
		tsdrop: (dr != null && r.drops0 != null) ? max(0, dr - r.drops0) : null };
}

function quick_end(why) {
	let r = T.run;
	if (why != 'stopped') {
		quick_sample(r);
		let data = quick_data(r);
		listen_stop(r);
		/* (before judging: whatever goes wrong there, the check has ended) */
		T.run = null;
		let res = quick_judge(data), n = tally(res);
		record('quick', { ts: r.ts, secs: int(mono() - r.m0), res });
		log('end', 'quick', n);
	}
	else {
		listen_stop(r);
		T.run = null;
		log('end', 'quick', { stopped: 1 });
	}
	state_write(true);
}

/* -------------------------------------------------------- the active tests */

/* the address of a decoder of this home that is on now (never a made-up one) */
function own_ip() {
	for (let x in (tsq.r?.members ?? []))
		if (valid_ip(x?.ip) && x.ip != '0.0.0.0' && (x.age ?? 9999) < 600 && dec.list[lc(x.mac ?? '')] && dec.list[lc(x.mac)].present !== false) return x.ip;
	return null;
}

/* somebody here watches it, or it comes already */
function in_use(g) {
	if (index(igmp.groups ?? [], g) >= 0) return true;
	for (let e in (vl.mdb ?? [])) if (e.grp == g && e.port != vl.upstream && e.port != vl.bridge) return true;
	return length(filter(tsq.flow?.groups ?? [], (x) => x.grp == g && (x.idle ?? 99) <= 3)) > 0;
}

busy_groups = () => {
	let o = {};
	for (let g in (igmp.groups ?? [])) o[g] = true;
	for (let g in (tsq.r?.groups ?? [])) if ((g.idle ?? 99) <= 3) o[g.grp] = true;
	return filter(keys(o), (g) => !test_chan(g, now()));
};

function active_start(q) {
	let vid = C.cfg.iptv.vlan, dev = vl.upstream, bad = (c, m) => fail('active', c, m);
	if (!C.cfg.iptv.enabled || !(vid >= 1 && vid <= 4094)) return bad('no_vlan');
	if (!valid_dev(dev) || !fs.stat(`${SYSNET}/${dev}`) || rd(dev, 'carrier') == '0') return bad('no_uplink');
	if (!IGMPT) return bad('no_tool');
	if (!NFT) return bad('no_nft');
	let tests = filter(TESTS, (t) => index(q.tests ?? [], t) >= 0);
	if (!length(tests)) return bad('no_tests');
	let grps = [ q.grp ];
	if (index(tests, 'a10') >= 0) push(grps, q.grp2);
	for (let g in grps) {
		if (!valid_group(g) || mc_ignored(g)) return bad('bad_channel');
		if (in_use(g)) return bad('watched');
	}
	if (length(grps) > 1 && grps[0] == grps[1]) return bad('bad_channel');
	if (is_switch_port(dev) && !q.flood_ok) return bad('switch');
	let src = null;
	if (q.own_src && !(src = own_ip())) return bad('no_src');
	/* (the filter left by the run just before: the same channels may be in it) */
	filter_off();
	if (!filter_on(dev, vid, !!vl.untagged, grps, ACTIVE_MAX + 60)) return bad('filter');

	let args = [ '-i', dev, '-v', `${int(vid)}`, '-g', grps[0] ];
	if (grps[1]) push(args, '-G', grps[1]);
	if (src) push(args, '-s', src);
	let r = { what: 'active', ts: now(), m0: mono(), tests, grps, ch: chn_name(grps[0]), args, src: src ? 1 : 0, st: null, took: {} };
	T.mac = lc(rd(dev, 'address') ?? '') || null;
	T.win = filter(T.win, (w) => index(grps, w.grp) < 0);
	for (let g in grps) push(T.win, { grp: g, from: r.ts, to: null });
	fs.unlink(OUT);
	write_atomic(RUN, sprintf('%J', { ts: r.ts, grps, args, mac: T.mac }));
	r.proc = uloop.process(IGMPT, [ ...args, '-t', join(',', tests), '-o', OUT, '-S', STAMP ], getenv(), (code) => {
		if (T.run === r) active_end(code);
	});
	if (!r.proc) {
		for (let w in T.win) if (w.to == null) w.to = r.ts;
		fs.unlink(RUN);
		filter_off();
		return bad('no_tool');
	}
	T.run = r;
	T.err = null;
	log('start', 'active', { tests, ch: r.ch });
	return true;
}

function active_read(r) {
	let j;
	try { j = json(fs.readfile(OUT) || 'null'); } catch (e) { j = null; }
	if (type(j) == 'object') r.st = j;
}

/* leave the channels of a run that could not do it itself */
function clean_up(args, only) {
	/* (only: the ones still ours; a decoder has the other one) */
	if (only) {
		let l = [];
		for (let i = 0; i < length(args); i++)
			if (args[i] == '-g' || args[i] == '-G') i++;
			else push(l, args[i]);
		args = [ ...l, '-g', only[0], ...(only[1] ? [ '-G', only[1] ] : []) ];
	}
	if (IGMPT) uloop.process(IGMPT, [ ...args, '-L', '-S', STAMP ], getenv(), () => null);
}

/* (a function expression: active_start names it before this line runs) */
active_end = function(code) {
	let r = T.run, t = now();
	active_read(r);
	T.run = null;
	fs.unlink(RUN);
	/* (the ucode of OpenWrt 24.10 and 25.12 says 0 for a killed process, too) */
	if (code == 0 && index([ 'done', 'aborted' ], r.st?.state) < 0) code = -1;
	let j = r.st ?? {}, bits = int(j.took ?? 0), took = filter(r.grps, (g, i) => r.took[g] || (bits & (1 << i)));
	/* (an older helper does not say which one) */
	if (code == 3 && !length(took)) took = r.grps;
	let taken = length(took) > 0, rest = filter(r.grps, (g) => index(took, g) < 0);
	/* a decoder switched to the channel: it is a real one from now on. The other
	 * one of A10 was left and trails off like after any run */
	for (let w in T.win) if (w.to == null) w.to = (index(took, w.grp) >= 0) ? t : t + LINGER;
	if (!length(rest)) filter_off();
	else if (T.filt) {
		filter_pass(filter(took, (g) => !r.took[g]));
		T.filt.off = mono() + ((j.ended?.stopped === true) ? 1 : SETTLE_S);
	}
	/* killed (code < 0) or crashed: it left nothing in order */
	if (length(rest) && (code < 0 || code > 6)) clean_up(r.args, rest);
	let why = taken ? 'decoder' : (r.late && j.state != 'done') ? 'too_long' : (r.stopping && j.state != 'done') ? 'stopped' : j.reason ?? ({ '2': 'usage', '4': 'busy', '5': 'stopped', '6': 'flowing' }[`${code}`]) ?? (code ? 'failed' : null);
	let part = {};
	for (let k, v in (j.tests ?? {})) if (length(v?.runs)) part[k] = true;
	if (length(part) || why == 'no_stream') {
		/* the ones that did run (a full set stopped after a3 has no "not run" x 6) */
		let res = active_judge(j, (why == null || why == 'no_stream') ? r.tests : filter(r.tests, (x) => part[x])), n = tally(res);
		record('active', { ts: r.ts, secs: t - r.ts, res, src: r.src, end: why, leaves: j.leaves, foreign: j.foreign_q, kbps: j.kbps, ch: r.ch });
		log('end', 'active', { ...n, why, ch: r.ch });
	}
	else log('end', 'active', { why: why ?? 'failed', ch: r.ch });
	if (why) fail('active', why, { wait: j.wait });
	state_write(true);
};

function active_tick(r) {
	active_read(r);
	/* a decoder asks for it: over at once, and the channel is not left */
	for (let e in (vl.mdb ?? []))
		if (!r.took[e.grp] && index(r.grps, e.grp) >= 0 && valid_dev(e.port) && e.port != vl.upstream && e.port != vl.bridge) {
			r.took[e.grp] = true;
			filter_pass([ e.grp ]);
			kill_pids(e.grp == r.grps[0] ? 'USR1' : 'USR2', [ r.proc.pid() ]);
		}
	if (!r.late && mono() - r.m0 > ACTIVE_MAX) { r.late = true; kill_pids('TERM', [ r.proc.pid() ]); }
	/* asked to stop and still there: killed, and the channel is left for it */
	if (r.stopping && mono() - r.stopping > 8) { r.stopping = mono(); kill_pids('KILL', [ r.proc.pid() ]); }
}

/* --------------------------------------------------------- the observation */

function obs_finish(why) {
	if (!obs_stop(why)) return;
	let o = obs_out(), n = 0, s = 0;
	for (let r in o.rows) if (r.watched) { n += r.n; s += r.stop; }
	record('obs', obs_brief(o));
	log('end', 'obs', { n, stop: s + o.nq.rep, dur: max(0, o.end - o.from) });
	state_write(true);
}

/* ------------------------------------------------------------- the engine */

/* the requests of the page */
function requests() {
	if (!fs.stat(REQ)) return;
	let work = `${REQ}.work`;
	if (!fs.rename(REQ, work)) return;
	let data = fs.readfile(work) ?? '';
	fs.unlink(work);
	for (let line in split(trim(data), '\n')) {
		let q;
		try { q = json(line); } catch (e) { continue; }
		/* (one left from long ago is not carried out now) */
		if (type(q) != 'object' || absf(now() - (q.ts ?? 0)) > 60) continue;
		if (C.cfg.role == 'ap') { fail(q.op ?? '', 'ap'); continue; }
		if (q.op == 'stop') {
			if (T.run?.what == 'quick') quick_end('stopped');
			else if (T.run?.what == 'fault') fault_stop();
			else if (T.run && !T.run.stopping) { T.run.stopping = mono(); kill_pids('TERM', [ T.run.proc.pid() ]); }
		}
		else if (q.op == 'obs_stop') obs_finish('stopped');
		else if (q.op == 'obs') {
			if (obs_on()) continue;
			if (!tsq.proc) { fail('obs', 'no_helper'); continue; }
			let h = index([ 0, 1, 24 ], q.hours) >= 0 ? q.hours : 24;
			obs_start(h ? now() + h * 3600 : null);
			T.err = null;
			log('start', 'obs', { hours: h });
		}
		else if (q.op == 'answer') fault_answer(q.id, q.i, q.a);
		else if (q.op == 'fault') {
			let bad = (T.run || C.lab_busy?.()) ? 'busy' : T.filt ? 'cleaning' : fault_start(q);
			if (bad) fail('fault', bad);
			else { T.run = { what: 'fault', ts: now() }; T.err = null; }
		}
		else if (q.op == 'quick' || q.op == 'active') {
			if (T.run || C.lab_busy?.()) fail(q.op, 'busy');
			else if (q.op == 'quick') quick_start();
			else active_start(q);
		}
	}
	state_write(true);
	arm();
}

function busy() {
	return T.run != null || obs_on() || T.filt != null || length(filter(T.win, (w) => w.to == null || w.to > now())) > 0;
}

function work() {
	/* the helper's reading of this second, whoever reads it */
	if (T.run || obs_on()) { tsq.peek_until = mono() + PEEK_S; tsm_peek(); }
	if (obs_on()) {
		obs_step(tsq.r);
		if (obs_due(now())) obs_finish('done');
		else obs_save();
	}
	let r = T.run;
	if (r?.what == 'quick') {
		quick_sample(r);
		let q = quick_ready(mono() - r.m0, r.gq[0], now());
		if (q) quick_end(q);
	}
	else if (r?.what == 'fault') {
		fault_tick();
		if (!fault_on()) { T.run = null; T.mac = null; }
	}
	else if (r) active_tick(r);
	else if (T.filt?.off != null && mono() >= T.filt.off) filter_off();
	/* the trail of the last run: a decoder that takes the channel ends it */
	if (!r) for (let w in T.win) if (w.to > now() && index(igmp.groups ?? [], w.grp) >= 0) w.to = now();
	state_write(false);
}

arm = function() {
	if (!busy()) { T.timer = null; return; }
	T.timer ??= uloop.timer(1000, () => {
		T.timer = null;
		try { work(); } catch (e) { warn(`isp-tester: tv test: ${e}\n${e.stacktrace?.[0]?.context ?? ''}\n`); }
		arm();
	});
};

/* every second or tick of the collector */
function tvtest_poll() {
	requests();
	fault_info();
}

/* a new message of the journal */
function tvtest_entry(e) {
	obs_entry(e);
	let r = T.run;
	if (r?.what != 'quick' || e.ts < r.ts) return;
	if (e.k == 'G') push(r.gq, { ts: e.ts, mr: e.mr });
	else if (e.k == 'R' || e.k == 'r') push(r.up, { grp: e.grp, ts: e.ts, k: e.k, h: e.h });
}

/* in the background: a run that hangs is waited for up to 6 s */
function fault_restore() {
	let cmd = split(rtrim(fs.readfile('/proc/self/cmdline') ?? '', '\0'), '\0'), l = [];
	for (let a in cmd) {
		let m = match(a, /^(.*)collector\.uc$/);
		push(l, `'${replace(m ? `${m[1]}tvfault-run.uc` : a, /'/g, '')}'`);
		if (m) { system(`${join(' ', l)} restore </dev/null >/dev/null 2>&1 &`); return true; }
	}
	return false;
}

function tvtest_init(ctx) {
	C = ctx;
	T.ver = versions();
	obs_init({ is_data, link: uplink_trouble, whole: jrn_whole, seen: jrn_out_seen, limit: igmpq_limit,
		label: (g) => chn_name(g), held: (g) => index(igmp.groups ?? [], g) >= 0,
		by: (g, a, b) => resume_by(g, g, a, b)?.by });
	fault_init({ cfg: C.cfg, emit: C.emit, events: C.events, peers: ctx.peers, watched, in_use, own_ip, hold: obs_hold, log: (op, more) => log(op, 'fault', more),
		mac: (m) => { T.mac = m; }, restore: fault_restore,
		/* its second channel is a test channel like any other */
		window: (g) => { let w = { grp: g, from: now(), to: null }; push(T.win, w); return () => { w.to = now() + LINGER; }; } });
	recs_load();
	/* set up another way (an access point): it does not go on */
	obs_load();
	if (C.cfg.role == 'ap') obs_stop('ap');
}

/* after uloop.init(): what a run cut short left behind */
function tvtest_start() {
	if (fault_boot()) {
		log('end', 'fault', { why: 'restart' });
		T.err = { what: 'fault', code: 'restart', ts: now() };
	}
	/* (it goes a little later: the ISP may still be sending) */
	for (let t in filter_tables()) {
		if (!T.filt) T.filt = { tab: t, off: mono() + SETTLE_S };
		else nft(`delete table bridge ${t}\n`);
	}
	let j;
	try { j = json(fs.readfile(RUN) || 'null'); } catch (e) { j = null; }
	if (type(j) == 'object') {
		fs.unlink(RUN);
		T.mac = j.mac;
		for (let g in (j.grps ?? [])) push(T.win, { grp: g, from: j.ts, to: now() + LINGER });
		/* (ended in order: isp-tester-igmp left the channel itself) */
		if (!j.ended) {
			/* (hours ago: the ISP has long stopped it, and a decoder may watch it by now) */
			if (type(j.args) == 'array' && absf(now() - (j.ts ?? 0)) < ACTIVE_MAX + 300) clean_up(j.args);
			log('end', 'active', { why: 'restart' });
		}
		T.err = { what: 'active', code: 'restart', ts: now() };
	}
	state_write(true);
	arm();
}

/* the collector ends (stop, Save & Apply): the active run too. isp-tester-igmp
 * leaves the channel; the filter stays until the ISP has stopped it */
function tvtest_exit() {
	let r = T.run;
	if (r?.what == 'fault') { fault_exit(); obs_hold(false); }
	if (r?.what == 'quick') {
		listen_stop(r);
		log('end', 'quick', { why: 'restart' });
	}
	if (r?.what == 'active') {
		kill_pids('TERM', [ r.proc.pid() ]);
		log('end', 'active', { why: 'restart' });
		write_atomic(RUN, sprintf('%J', { ts: r.ts, grps: r.grps, mac: T.mac, ended: 1 }));
	}
	if (T.filt) system(`(sleep ${SETTLE_S}; ${NFT} delete table bridge ${T.filt.tab}) </dev/null >/dev/null 2>&1 &`);
	if (obs_on()) obs_save(true);
}

/* the clock was stepped */
function tvtest_shift(by) {
	obs_shift(by);
	fault_shift(by);
	for (let w in T.win) { w.from += by; if (w.to != null) w.to += by; }
	if (T.err) T.err.ts += by;
	for (let p, l in (T.run?.lan ?? {})) for (let x in l) x.ts += by;
	if (T.run) { T.run.ts += by; for (let g in (T.run.gq ?? [])) g.ts += by; for (let u in (T.run.up ?? [])) u.ts += by; }
}

/* an active test or a simulated fault runs: its filter belongs there */
function tvtest_busy() { return T.run != null || T.filt != null; }

export { watched, home_ports, tvtest_busy, tvtest_init, tvtest_start, tvtest_poll, tvtest_entry, tvtest_exit, tvtest_shift, tvtest_out, tvtest_mark, test_chan, test_mac, T, work, record, filter_text };
