'use strict';

/*
 * luci-app-isp-tester: the counters of each watched port, through the driver
 * table of portdrv.uc. Sources, chosen per port when it is first seen and
 * kept (probed again when the device comes back, or after an hour while no
 * driver is known):
 *   1. the kernel's standard statistics (`ethtool -S dev --all-groups`,
 *      `ethtool -I -a dev`): only with ethtool-full (netlink); used for what
 *      the driver's own names lack (pause on mt7530 from 6.16, rtl83xx)
 *   2. `ethtool -S dev` with the driver's names (one call per read)
 *   3. /sys/class/net/<dev>/statistics - complete on a network card and on
 *      switches whose driver has get_stats64; on the others (mt7530 before
 *      6.16, qca8k, b53, mv88e6xxx) only the DSA software counters: errors,
 *      pause and drops are "no data" there, never 0
 * One `ethtool -S` per port per read, shared by everything that asks during
 * the same interval (bitrate, errors, pause, multicast share).
 */

import * as fs from 'fs';
import { SYSNET, PROC, ETHTOOL, TIMEOUT, mono, num, valid_dev, cmd_read } from './common.uc';
import { KEYS, DRIVERS, parse_stats, std_counters, driver_id, kver, sysfs_hw, raw_interesting, counters, missing } from './portdrv.uc';

/* s between two standard-statistics reads when they only fill gaps */
const STD_EVERY = 60;
/* s before a port without a known driver is probed again */
const REPROBE = 3600;
/* ... and one whose ethtool said nothing at all (it timed out on a router
 * that was starting): it stayed "no data, install ethtool" for good */
const RETRY = 60;

function sysrd(dev, f) {
	let v = fs.readfile(`${SYSNET}/${dev}/${f}`);
	return (v == null) ? null : trim(v);
}

function ethtool(args) {
	if (!ETHTOOL) return null;
	return cmd_read(`${TIMEOUT ? TIMEOUT + ' 5 ' : ''}${ETHTOOL} ${args} 2>/dev/null`);
}

/* the switch's driver of a DSA port: the port's parent device is the switch
 * (net/dsa/user.c: SET_NETDEV_DEV(user_dev, ds->dev)) */
function sw_driver(dev) {
	let d = fs.readlink(`${SYSNET}/${dev}/device/driver`);
	let p = split(d ?? '', '/'), n = p[length(p) - 1];
	let comp = fs.readfile(`${SYSNET}/${dev}/device/of_node/compatible`);
	return trim(join(' ', filter([ n, replace(comp ?? '', /\0/g, ' ') ], length)));
}

/* hooks, replaced by the tests */
let pq = {
	ports: {},
	/* s between two reads of one port (0 = every call) */
	iv: 0,
	kv: kver(getenv('ISP_TESTER_OSRELEASE') || trim(fs.readfile(`${PROC}/sys/kernel/osrelease`) ?? '')),
	/* ethtool-full seen (netlink: --all-groups answered) */
	full: null,
	run: ethtool,
	rd: sysrd,
	swdrv: sw_driver,
	/* a physical device (has a parent device): virtual ones (pppoe, VLAN,
	 * bridge) are read from sysfs without probing */
	phys: (dev) => fs.stat(`${SYSNET}/${dev}/device`) != null,
	/* a port of a switch chip: its switch id, or a link to the CPU port */
	dsa: (dev) => sysrd(dev, 'phys_switch_id') != null || sysrd(dev, 'ifindex') != sysrd(dev, 'iflink')
};

function pq_init(o) {
	for (let k, v in (o ?? {})) pq[k] = v;
}

function std_read(dev) {
	let out = pq.run(`-S ${dev} --all-groups`);
	let full = match(out ?? '', /Standard stats for /) != null;
	let raw = parse_stats(out) ?? {};
	let pa = pq.run(`-I -a ${dev}`);
	if (match(pa ?? '', /Statistics:/)) {
		full = true;
		for (let k, v in (parse_stats(pa) ?? {})) raw[k] ??= v;
	}
	return { full, std: std_counters(raw) };
}

/* what the port's counters come from */
function probe(dev) {
	let s = { t: mono(), id: null, src: 'sysfs', sysfs: true, std: false, std_keys: [], unknown: false, info: null };
	if (!pq.phys(dev)) return s;
	/* no ethtool at all (or one that answers nothing): a switch port whose
	 * sysfs is only the DSA software counters shows no errors, not 0 */
	let none = () => {
		s.need = 'ethtool';
		if (pq.dsa(dev)) {
			s.id = driver_id('dsa', pq.swdrv(dev), null);
			s.sysfs = s.id ? sysfs_hw(s.id, pq.kv) : false;
		}
		return s;
	};
	if (!ETHTOOL && pq.run === ethtool) return none();
	let iout = pq.run(`-i ${dev}`);
	let info = match(iout ?? '', /(^|\n)driver:\s*([^\n]+)/);
	s.info = info ? trim(info[2]) : null;
	let dsa = s.info == 'dsa' || pq.dsa(dev);
	let raw = parse_stats(pq.run(`-S ${dev}`));
	if (!length(iout ?? '') && raw == null) { s.retry = true; return none(); }
	s.id = driver_id(s.info, dsa ? pq.swdrv(dev) : null, raw);
	let st = std_read(dev);
	if (st.full) pq.full = true;
	else pq.full ??= false;
	s.sysfs = s.id ? sysfs_hw(s.id, pq.kv) : !dsa;
	if (s.id) {
		s.src = 'ethtool';
		/* what the standard statistics add to the driver's names */
		let c = counters(s.id, raw, null);
		if (st.std) s.std_keys = filter(KEYS, (k) => c[k] == null && st.std[k] != null);
		s.std = length(s.std_keys) > 0;
		if (!st.full && DRIVERS[s.id]?.pause_std && c.pause_rx == null) s.need = 'ethtool-full';
		if (!st.full && DRIVERS[s.id]?.sysfs_from && s.sysfs) s.need = 'ethtool-full';
	}
	else if (st.std) { s.src = 'std'; s.std = true; s.std_keys = filter(KEYS, (k) => st.std[k] != null); }
	else {
		/* a physical port of a driver nobody checked: the raw counters are
		 * shown, no events come from them */
		s.unknown = raw != null || dsa;
		if (!st.full && raw == null) s.need = 'ethtool-full';
	}
	return s;
}

/* the counters of events: what they were at the last reading that had them.
 * ethtool gave nothing for one interval (it timed out on a busy router - just
 * when drops happen): errors and drops counted between the good readings
 * around it were lost. (Not the byte and packet counters: those are rates) */
const CARRY = [ 'crc_rx', 'err_rx', 'err_tx', 'pause_rx', 'pause_tx', 'dropb_tx', 'dropb_rx', 'drop_rule', 'coll' ];

function sysfs_counters(dev, c) {
	let g = (k) => num(pq.rd(dev, `statistics/${k}`), null);
	c.crc_rx ??= g('rx_crc_errors');
	c.rx_bytes ??= g('rx_bytes');
	c.tx_bytes ??= g('tx_bytes');
	if (c.dropb_rx == null) {
		let a = g('rx_fifo_errors'), b = g('rx_missed_errors');
		if (a != null || b != null) c.dropb_rx = (a ?? 0) + (b ?? 0);
	}
}

/* packets sent, by kind: the multicast share */
const TX_KINDS = [ 'uc_tx', 'mc_tx', 'bc_tx' ];

/*
 * One reading of a port: { m, c (counters, null = no data), src, id, sysfs,
 * std, unknown, need, raw (unknown drivers only) }. The same reading is
 * returned to every caller within pq.iv s (or within maxage s when given:
 * a caller that needs a fresher one; true = read now).
 */
function pq_read(dev, maxage) {
	if (!valid_dev(dev)) return null;
	let s = pq.ports[dev];
	let m = mono();
	let age = (maxage === true) ? 0 : (maxage ?? (pq.iv - 0.5));
	if (s && s.last && m - s.last.m < age) return s.last;
	if (!s || !s.p || (s.p.unknown && m - s.p.t >= REPROBE) || (s.p.retry && m - s.p.t >= RETRY)) {
		s = pq.ports[dev] = { ...(s ?? {}), p: probe(dev), last: null, prev: null, std: null, std_m: null };
	}
	let p = s.p, raw = null, c = {}, std_dt = null;
	if (p.src == 'ethtool' || p.unknown) raw = parse_stats(pq.run(`-S ${dev}`));
	if (p.src == 'ethtool' && raw) c = counters(p.id, raw, null);
	if (p.std && (p.src == 'std' || s.std_m == null || m - s.std_m >= STD_EVERY)) {
		let was = s.std, was_m = s.std_m;
		s.std = std_read(dev).std;
		s.std_m = m;
		/* s the new counts cover, and the packets sent in them by kind */
		std_dt = (was_m != null) ? m - was_m : null;
		s.kinds = {};
		for (let k in TX_KINDS) {
			let a = s.std?.[k], b = was?.[k];
			s.kinds[k] = (a != null && b != null) ? max(0, a - b) : null;
		}
	}
	if (p.std && s.std)
		for (let k in p.std_keys) c[k] ??= s.std[k];
	/* the driver gave nothing this time (it failed, the device is going):
	 * no counters rather than the software ones */
	if (p.src == 'ethtool' && !raw) c = {};
	if (p.sysfs) sysfs_counters(dev, c);
	for (let k in KEYS) c[k] ??= null;
	/* lerr: sysfs rx_errors is no line error there (mtk_eth_soc): the
	 * errors are taken from the driver's counters (c). Also when it gave none
	 * this time (ethtool timed out): falling back to rx_errors then logged
	 * the bad checksums of that interval as port errors */
	let r = { m, c, src: p.src, id: p.id, sysfs: p.sysfs, std: p.std, unknown: p.unknown, need: p.need ?? null,
		lerr: !!DRIVERS[p.id]?.lerr, lcrc: !!DRIVERS[p.id]?.lcrc, missing: missing(c) };
	/* standard statistics that only fill gaps come once in STD_EVERY s: the
	 * multicast share (mt7530 from 6.16) holds until the next ones - it was on
	 * the page in one reading of six; pause frames then are those of std_dt s */
	if (p.src == 'ethtool' && index(p.std_keys, 'mc_tx') >= 0) r.kinds = s.kinds;
	if (p.src == 'ethtool' && index(p.std_keys, 'pause_rx') >= 0) r.pause_dt = std_dt;
	/* when the damaged frames were counted: the same number twice is no pause of them */
	r.crc_m = (p.src == 'ethtool' && index(p.std_keys ?? [], 'crc_rx') >= 0) ? s.std_m : m;
	r.base = {};
	for (let k in CARRY) r.base[k] = c[k] ?? s.last?.base?.[k];
	if (p.unknown && raw) r.raw = raw_interesting(raw);
	s.prev = s.last;
	s.last = r;
	return r;
}

/* the reading before the last one (for deltas) */
function pq_prev(dev) {
	return pq.ports[dev]?.prev;
}

/* a port came back (or another device took its name): probed again */
function pq_forget(dev) {
	delete pq.ports[dev];
}

/* per key: what was counted between two readings, null = no data; a counter
 * that went back (the chip or the driver started again) counts as 0 */
function pq_delta(cur, prev) {
	if (!cur || !prev || !(cur.m > prev.m)) return null;
	let d = { dt: cur.m - prev.m };
	for (let k in KEYS) {
		let a = cur.c[k], b = prev.c[k] ?? prev.base?.[k];
		d[k] = (a == null || b == null) ? null : (a >= b ? a - b : 0);
	}
	for (let k, v in (cur.kinds ?? {})) d[k] = v;
	return d;
}

/* the sum of the keys that are not null; null when all are */
function pq_sum(c, keys) {
	let s = null;
	for (let k in keys) if (c?.[k] != null) s = (s ?? 0) + c[k];
	return s;
}

/* "ethtool dev": autonegotiation of the port and of the other side, null =
 * not said. Read on a link change and every LINK_EVERY s, not per tick */
const LINK_EVERY = 600;

function link_parse(text) {
	if (!text) return null;
	let a = match(text, /\n\s*Auto-negotiation:\s*(on|off)/);
	let lp = match(text, /\n\s*Link partner advertised auto-negotiation:\s*(Yes|No)/);
	if (!a && !lp) return null;
	return { autoneg: a ? a[1] == 'on' : null, lp_autoneg: lp ? lp[1] == 'Yes' : null };
}

function pq_link(dev, force) {
	if (!valid_dev(dev) || (!ETHTOOL && pq.run === ethtool) || !pq.phys(dev)) return null;
	let s = pq.ports[dev] ??= { p: null, last: null, prev: null, std: null, std_m: null };
	let m = mono();
	if (!force && s.link_m != null && m - s.link_m < LINK_EVERY) return s.link;
	s.link_m = m;
	/* no answer (ethtool timed out on a busy router): what was read of this
	 * link before still holds; a new link starts unknown */
	s.link = link_parse(pq.run(dev)) ?? (force ? null : s.link);
	return s.link;
}

/* what is new about the mode of a link since the last look: mode = its speed
 * or duplex, an = its autonegotiation is found off. Kept apart: autonegotiation
 * is read by ethtool and may be known only later (its first read failed), and
 * then a known "half duplex" or "slower than expected" was logged a second
 * time. st = the port's own state, kept by the caller */
function link_news(st, speed, duplex, an) {
	let key = `${speed}|${duplex}`, mode = key != st.mode_key;
	let off = an === false && (mode || st.mode_an !== false);
	st.mode_key = key;
	if (mode || an != null) st.mode_an = an;
	return { mode, an: off };
}

export { link_parse, link_news, pq_link, LINK_EVERY, pq, pq_init, pq_read, pq_prev, pq_forget, pq_delta, pq_sum, probe, STD_EVERY };
