'use strict';

/*
 * luci-app-isp-tester: the port towards the ISP and its silence (round 32, A2).
 * Which physical port the WAN goes through is read from the bridge's VLAN
 * table, not from the interface's name: with the WAN on "br-lan.10" cutting
 * ".10" off gives the bridge, and the state of the ISP's cable was looked for
 * on a device that has none.
 *
 * Every SAMPLE_S s: the bytes received by the port, by the Internet's VLAN and
 * by the TV's. "Silent" = two samples in a row below QUIET_B and below a fifth
 * of what the last hour had. Without that hour: not known, never "silent".
 * A silent port says nothing yet about who is at fault. So while it lasts
 * isp-tester-tsmon -K counts every single frame that still arrives: one whole
 * frame from outside = cable, port and driver received at that moment. No
 * frame proves nothing.
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { VARDIR, SYSNET, PROC, BRIDGE, TSMON, now, mono, num, round, valid_dev, kill_pids } from './common.uc';
import { rd, is_uplink, is_switch_port, bridge_json } from './sysinfo.uc';
import { median } from './parsers.uc';
import { pq_read } from './portq.uc';

const SAMPLE_S = 10;
const QUIET_B = 5000;       /* bytes in SAMPLE_S */
const QUIET_PART = 0.2;     /* of the usual */
const RING = 360;           /* one hour */
const RING_MIN = 30;        /* 5 min: enough to say what is usual */
const TOPO_S = 60;          /* s between two looks at the bridge's VLANs */
const STRAY = `${VARDIR}/tsmon.stray`, CTL = `${VARDIR}/tsmon.ctl`, LANW = `${VARDIR}/tsmon.lan`;

let C = null;
/* why = what makes the port "not known" (UI, tests) */
let up = { dev: null, vid: null, br: null, why: 'start', topo_m: null, for_dev: null, seen_vlan: false,
	m: null, prev: null, last: null, r: { port: [], wan: [], tv: [] }, low: { port: 0, wan: 0, tv: 0 }, tvz: [],
	quiet: { port: null, wan: null, tv: null },
	/* the single frames of this silence */
	stray: null, k: { proc: null, off: false, next: 0 }, l: { proc: null, next: 0 }, t: { proc: null, next: 60, end: null } };

function uplink_init(ctx) { C = ctx; }

/* ----------------------------------------------------- which port it is */

/* a VLAN device ("br-lan.10", or any name): { base, vid }, null = none */
function vlan_dev(dev) {
	for (let l in split(fs.readfile(`${PROC}/net/vlan/${dev}`) ?? '', '\n')) {
		let v = match(l, /VID: ([0-9]+)/);
		if (v) up._v = int(v[1]);
		let d = match(l, /^Device: +([^ ]+)/);
		if (d && up._v != null) { let r = { base: d[1], vid: up._v }; up._v = null; return r; }
	}
	let m = match(dev, /^(.+)\.([0-9]+)$/);
	return m ? { base: m[1], vid: int(m[2]) } : null;
}

function brports(br) {
	return filter(fs.lsdir(`${SYSNET}/${br}/brif`) ?? [], valid_dev);
}

/* the member ports of a VLAN of the bridge; null = cannot be read */
function vlan_ports(br, vid) {
	let j = BRIDGE ? bridge_json('vlan show') : null;
	if (j == null) return null;
	let out = [], all = brports(br);
	for (let e in j) {
		if (e?.ifname == br || index(all, e?.ifname) < 0) continue;
		for (let v in (e.vlans ?? [])) {
			let lo = v.vlan ?? v.vid, hi = v.vlanEnd ?? lo;
			if (vid >= lo && vid <= hi) { push(out, e.ifname); break; }
		}
	}
	return out;
}

/* one of several ports leads to the ISP only when nothing else fits: the one
 * set for the IPTV, else the only one that is no switch port and no Wi-Fi,
 * else the one named "wan". Two that fit: not known, not a guess */
function pick_uplink(ports) {
	let set = C.cfg.iptv?.upstream;
	if (set && index(ports, set) >= 0) return set;
	if (length(ports) == 1) return ports[0];
	let own = filter(ports, is_uplink);
	if (length(own) == 1) return own[0];
	let named = filter(ports, (p) => match(p, /^wan[0-9]*$/));
	return length(named) == 1 ? named[0] : null;
}

/* { dev, vid, br, why } of the WAN's lower device (netifd's "device") */
function uplink_find(dev) {
	if (!valid_dev(dev)) return { dev: null, why: 'no_wan' };
	let v = vlan_dev(dev), base = v?.base ?? dev, vid = v?.vid ?? null;
	if (!valid_dev(base) || !fs.stat(`${SYSNET}/${base}`)) return { dev: null, vid, why: 'gone' };
	if (!fs.stat(`${SYSNET}/${base}/bridge`)) return { dev: base, vid, br: null, why: null };
	let ports = vid != null ? vlan_ports(base, vid) : brports(base);
	if (ports == null) return { dev: null, vid, br: base, why: 'no_bridge_tool' };
	if (!length(ports)) return { dev: null, vid, br: base, why: 'vlan_empty' };
	let p = pick_uplink(ports);
	return { dev: p, vid, br: base, why: p ? null : 'ambiguous' };
}

/* the port, looked at once a minute; the last one found is kept when its
 * VLAN has just gone from the bridge: that is a fault of that port */
function uplink_port(dev) {
	let m = mono();
	if (up.topo_m != null && dev == up.for_dev && m - up.topo_m < TOPO_S && up.why != 'start') return up.dev;
	let was = up.dev, f = uplink_find(dev), same = dev == up.for_dev;
	up.topo_m = m;
	up.for_dev = dev;
	up.vlan_there = null;
	if (f.why == 'vlan_empty' && same && was) { up.vlan_there = false; up.why = f.why; return was; }
	if (f.br && f.vid != null && f.dev) up.vlan_there = true;
	up.dev = f.dev; up.vid = f.vid; up.br = f.br; up.why = f.why;
	if (up.dev != was) {
		up.prev = null;
		up.r = { port: [], wan: [], tv: [] };
		up.quiet = { port: null, wan: null, tv: null };
	}
	return up.dev;
}

/* ------------------------------------------------------------- silence */

/* cumulative bytes received: { port, wan, tv }, null = no data */
function counters() {
	let o = { port: null, wan: null, tv: null };
	if (!up.dev) return o;
	/* a switch port: the chip's counter, sysfs misses what the chip passes
	 * on by itself */
	if (is_switch_port(up.dev)) {
		let q = pq_read(up.dev);
		o.port = q ? (q.c?.rx_bytes ?? null) : null;
	}
	else o.port = num(rd(up.dev, 'statistics/rx_bytes'), null);
	if (valid_dev(up.for_dev)) o.wan = num(rd(up.for_dev, 'statistics/rx_bytes'), null);
	o.tv = C.tv_bytes ? C.tv_bytes() : null;
	return o;
}

/* the traffic of the Internet that its own device does not count: with flow
 * offload most of it never passes there. What is left of the port without the
 * TV, when it is more than the headers of the TV's frames make up */
function wan_rest(d) {
	if (d.port == null) return d.wan;
	let rest = d.port - (d.tv ?? 0);
	if (d.tv == null && C.tv_there && C.tv_there()) return d.wan;
	return (rest > (d.tv ?? 0) * 0.05 + QUIET_B) ? max(rest, d.wan ?? 0) : (d.wan ?? rest);
}

function usual(k) {
	return length(up.r[k]) >= RING_MIN ? median(up.r[k]) : null;
}

/* true / false / null (nothing to compare with) */
function is_quiet(k, v) {
	if (v == null) return null;
	let u = usual(k);
	if (u == null) return null;
	return v < QUIET_B && v < u * QUIET_PART;
}

/* one sample: bytes since the last one, scaled to SAMPLE_S */
function uplink_put(d) {
	d = { ...d, wan: wan_rest(d) };
	up.last = d;
	for (let k in [ 'port', 'wan', 'tv' ]) {
		let q = is_quiet(k, d[k]);
		if (q === true) {
			if (++up.low[k] == 1) up.low_ts = { ...(up.low_ts ?? {}), [k]: now() - SAMPLE_S };
			if (up.low[k] >= 2) up.quiet[k] ??= up.low_ts[k];
		}
		else {
			up.low[k] = 0;
			if (q === false) up.quiet[k] = null;
		}
		/* the silence itself never becomes the usual */
		if (d[k] != null && up.low[k] == 0) {
			push(up.r[k], d[k]);
			if (length(up.r[k]) > RING) shift(up.r[k]);
		}
	}
	/* does the TV's VLAN go on in the silence, however little (the ISP's IGMP
	 * questions come all night with nobody watching)? */
	if (up.quiet.port == null) up.tvz = [];
	else {
		push(up.tvz, d.tv);
		if (length(up.tvz) > 18) shift(up.tvz);
	}
}

/* little traffic, and yet the pings sent since then are answered: a quiet
 * night. It is what is usual now, and a real silence that follows begins anew
 * (it was dated back to the evening) */
function uplink_fine() {
	for (let k in [ 'port', 'wan' ]) {
		if (up.quiet[k] == null) continue;
		up.quiet[k] = null;
		up.low[k] = 0;
		if (up.last?.[k] != null) push(up.r[k], up.last[k]);
	}
}

function uplink_sample() {
	let m = mono();
	if (up.m != null && m - up.m < SAMPLE_S - 0.5) return false;
	let c = counters(), p = up.prev, dt = up.m != null ? m - up.m : 0;
	up.m = m;
	up.prev = c;
	/* (a pause of the collector: the average of minutes hides a silence) */
	if (!p || dt > SAMPLE_S * 4) return false;
	let d = {};
	for (let k, v in c) d[k] = (v != null && p[k] != null && v >= p[k]) ? (v - p[k]) * SAMPLE_S / dt : null;
	uplink_put(d);
	return true;
}

function tv_alive() {
	let n = 0;
	for (let v in up.tvz) if (v > 0) n++;
	/* (a few single frames an hour are none) */
	return n >= 6 && n * 3 >= length(up.tvz);
}

/* what is silent, before anything else is asked: { st, since }.
 * tv_wanted: somebody here asked for a channel. Nobody watching is no
 * silence of the ISP */
function uplink_quiet(tv_wanted) {
	let q = up.quiet;
	if (q.port != null && !tv_alive()) return { st: 'all', since: q.port };
	if (q.wan != null) return { st: 'wan', since: q.wan };
	if (q.tv != null && tv_wanted) return { st: 'tv', since: q.tv };
	if (usual('port') == null) return { st: null };
	return { st: 'none' };
}

/* ------------------------------------------- the frames that still come */

function salt() {
	up.salt ??= trim(fs.readfile(`${VARDIR}/salt`) ?? '') || null;
	if (up.salt == null) {
		let r = fs.readfile('/dev/urandom', 12) ?? '', s = '';
		for (let i = 0; i < length(r); i++) s += sprintf('%02x', ord(r, i));
		up.salt = s;
		/* (RAM: a restart of the monitor in the middle of an outage must still be
		 * able to compare; after a reboot nobody can) */
		if (s) { fs.writefile(`${VARDIR}/salt`, s); fs.chmod(`${VARDIR}/salt`, 0600); }
	}
	return up.salt;
}

/* something that must never be written down (a MAC, an address), as a token */
function hashed(v) {
	if (v == null || v == '' || !salt()) return null;
	let h = [ 0x811c9dc5, 0x01000193 ], s = `${up.salt}|${lc(`${v}`)}|${up.salt}`;
	for (let i = 0; i < length(s); i++) {
		h[0] = ((h[0] ^ ord(s, i)) * 16777619) & 0xffffffff;
		h[1] = ((h[1] ^ h[0]) * 16777619) & 0xffffffff;
	}
	return sprintf('%08x%08x', h[0], h[1]);
}

function read_k(path) {
	let j;
	try { j = json(fs.readfile(path) || 'null'); } catch (e) { j = null; }
	return (type(j) == 'object') ? j : null;
}

function k_start(slot, args, file) {
	let s = up[slot];
	if (s.proc || up.k.off || !TSMON || mono() < (s.next ?? 0)) return;
	fs.unlink(file);
	let p, t0 = mono();
	/* (the words are ours or checked by valid_dev) */
	p = uloop.process('/bin/sh', [ '-c', `exec ${TSMON} ${args} 2>/dev/null` ], { TSMON_SALT: salt() ?? '' }, (code) => {
		if (s.proc != p) return;
		s.proc = null;
		s.next = mono() + 30;
		/* a helper from before -K prints its usage */
		if (code == 2 && mono() - t0 < 5) up.k.off = true;
	});
	if (p) s.proc = p;
}
function k_stop(slot) {
	let s = up[slot], p = s.proc;
	s.proc = null;
	if (p) kill_pids('TERM', [ p.pid() ]);
}

/* during a silence: listen, and keep what came. The counts of a listener that
 * was started again are added to those of the one before */
function stray_tick(on) {
	if (!on || !up.dev) {
		if (up.k.proc) k_stop('k');
		return;
	}
	if (!up.stray) up.stray = { n: 0, own: 0, ts: [], kinds: {}, vl: {}, base: null, pid: null, heard: false };
	let s = up.stray, j = up.k.proc ? read_k(STRAY) : null;
	if (j && j.pid == up.k.proc.pid() && now() - j.ts < 30) {
		if (s.pid != j.pid) { s.pid = j.pid; s.base = { n: s.n, own: s.own }; }
		s.heard = true;
		s.n = s.base.n + j.frames;
		s.own = s.base.own + (j.own ?? 0);
		for (let t in (j.times ?? [])) if (index(s.ts, t) < 0) push(s.ts, t);
		if (length(s.ts) > 60) s.ts = slice(s.ts, -60);
		for (let v in (j.vlans ?? [])) {
			let who = (v.vid != null && v.vid == up.vid) ? 'wan' : (v.vid != null && v.vid == C.cfg.iptv?.vlan) ? 'tv' : (v.vid == null) ? 'none' : 'other';
			s.vl[who] = v.frames;
			for (let k in [ 'arp', 'dhcp', 'igmp', 'ctl', 'mcast' ]) if (v[k] > 0) s.kinds[k] = true;
		}
		if (j.ctl) up.ctl = j.ctl;
	}
	k_start('k', `-i ${up.dev} -K ${STRAY}`, STRAY);
}
function stray_take() { let s = up.stray; up.stray = null; return s; }

/* once an hour, 40 s: who sends LLDP / STP on the ISP's cable. Only those
 * frames pass the filter */
function ctl_tick(healthy) {
	let s = up.t, m = mono();
	if (s.proc) {
		if (m < s.end) return;
		let j = read_k(CTL);
		if (j?.ctl) up.ctl = j.ctl;
		k_stop('t');
		s.next = m + 3600;
		return;
	}
	if (!healthy || !up.dev || m < s.next) return;
	s.end = m + 40;
	k_start('t', `-i ${up.dev} -K ${CTL} -k`, CTL);
	if (!s.proc) s.next = m + 3600;
}

/* DHCP offers of somebody else at home, and our own address used by another:
 * [ { dev, dhcp, arp } ] of this router's ports (tsmon -X) */
function lanw_tick(on, ips) {
	if (!on) { if (up.l.proc) k_stop('l'); return null; }
	k_start('l', `-X ${LANW}${length(ips) ? ` -a ${join(',', ips)}` : ''}`, LANW);
	let j = up.l.proc ? read_k(LANW) : null;
	if (!j || j.pid != up.l.proc.pid()) return null;
	return filter(j.ports ?? [], (p) => valid_dev(p?.dev) && p.dev != up.dev && !fs.stat(`${SYSNET}/${p.dev}/bridge`));
}

/* Once a second (collector.uc sec_work): the port without a single byte for
 * GAP_MIN..GAP_MAX seconds in the middle of steady traffic. The pings, read
 * once in 30 s, do not show it. Only where something comes every second - the
 * TV, or collectd's pings - a pause is one */
const GAP_MIN = 2, GAP_MAX = 10, GAP_EVERY = 300;
let gp = { v: null, run: 0, full: 0, last: null, n: 0 };
function uplink_second(read) {
	if (!up.dev || is_switch_port(up.dev)) { gp.v = null; return; }
	let v = (read ?? (() => num(rd(up.dev, 'statistics/rx_bytes'), null)))(), was = gp.v;
	gp.v = v;
	if (v == null || was == null || v < was) { gp.run = gp.full = 0; return; }
	if (v == was) { gp.run++; return; }
	/* half a minute with something in every second before it */
	if (gp.run >= GAP_MIN && gp.run <= GAP_MAX && gp.full >= 30) {
		let t = now();
		gp.at = t;
		gp.n++;
		if (gp.last == null || t - gp.last >= GAP_EVERY || t < gp.last) {
			gp.last = t;
			C.emit('info', 'wan', up.dev, 'uplink_gap', { dev: up.dev, secs: gp.run, n: gp.n }, t - gp.run);
			gp.n = 0;
		}
	}
	gp.full = (gp.run > 1) ? 0 : gp.full + 1;
	gp.run = 0;
}

function uplink_out() {
	let k = (b) => (b == null) ? null : round(b * 8 / 1000.0 / SAMPLE_S, 1), l = up.last ?? {}, tv = C.tv_there && C.tv_there();
	return { dev: up.dev, why: up.why, rx_kbps: k(l.port), usual_kbps: k(usual('port')),
		vlans: { wan: { kbps: k(l.wan), usual: k(usual('wan')) }, ...(tv ? { tv: { kbps: k(l.tv), usual: k(usual('tv')) } } : {}) } };
}

function uplink_stop() { for (let s in [ 'k', 'l', 't' ]) k_stop(s); }

function uplink_shift(by) {
	for (let k in [ 'port', 'wan', 'tv' ]) {
		if (up.quiet[k] != null) up.quiet[k] += by;
		if (up.low_ts?.[k] != null) up.low_ts[k] += by;
	}
	if (up.stray) up.stray.ts = map(up.stray.ts, (t) => t + by);
}

export { uplink_init, up, uplink_second, gp, vlan_dev, vlan_ports, pick_uplink, uplink_find, uplink_port, uplink_sample, uplink_put, uplink_fine, uplink_quiet, uplink_out,
	uplink_stop, uplink_shift, stray_tick, stray_take, ctl_tick, lanw_tick, hashed, salt, SAMPLE_S, RING_MIN };
