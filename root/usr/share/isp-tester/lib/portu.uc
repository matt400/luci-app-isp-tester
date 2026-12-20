'use strict';

/*
 * luci-app-isp-tester: how full a port is (C2). Use in % of the link speed,
 * as an average over the interval and - where the kernel's own counters see
 * all the traffic (a network card, a switch whose driver has get_stats64,
 * mt7530 from 6.16) and the link is 100 Mbit/s or slower - as the busiest
 * second, read by a light 1 s timer (two sysfs files per such port). On a
 * switch port counted only by the chip (mt7530 before 6.16...) the 1 s peak
 * would take an ethtool call a second: only the average there.
 * Share of multicast in what the port sent: TxMulticast / (unicast +
 * multicast + broadcast), where the driver counts them.
 */

import * as fs from 'fs';
import { SYSNET, mono, num, round } from './common.uc';

/* Mbit/s: ports at this speed or slower get the 1 s peak */
const PEAK_MAX_SPEED = 100;
/* % of the link speed that is "full" */
const FULL_PCT = 95;

let pu = {
	/* dev -> { b: { rx, tx }, m, max } of the 1 s sampler */
	peak: {},
	rd: (dev, k) => num(trim(fs.readfile(`${SYSNET}/${dev}/statistics/${k}`) ?? ''), null)
};

/* the ports the 1 s sampler reads: set once per tick */
function peak_set(devs) {
	let keep = {};
	for (let d in devs) keep[d] = pu.peak[d] ?? { b: null, m: null, max: null };
	pu.peak = keep;
}

/* one 1 s reading of every port in the list */
function peak_tick() {
	let m = mono();
	for (let dev, s in pu.peak) {
		let rx = pu.rd(dev, 'rx_bytes'), tx = pu.rd(dev, 'tx_bytes');
		if (rx == null || tx == null) { s.b = null; continue; }
		if (s.b && m - s.m > 0.5 && rx >= s.b.rx && tx >= s.b.tx) {
			let bps = max(rx - s.b.rx, tx - s.b.tx) * 8 / (m - s.m);
			if (s.max == null || bps > s.max) s.max = bps;
		}
		s.b = { rx, tx };
		s.m = m;
	}
}

/* the busiest second since the last call (bit/s), null = not sampled */
function peak_take(dev) {
	let s = pu.peak[dev];
	if (!s) return null;
	let v = s.max;
	s.max = null;
	return v;
}

/* does a port get the 1 s peak: right sysfs counters, a slow link */
function peak_wanted(sysfs_ok, up, speed) {
	return !!sysfs_ok && !!up && speed > 0 && speed <= PEAK_MAX_SPEED;
}

/* use of a port: { avg, peak (null = no 1 s sampling), mc (% multicast of
 * what it sent, null = not counted), full } from the interval's rates (bit/s)
 * and the counter deltas of the chip (uc_tx, mc_tx, bc_tx) */
function port_use(speed, rx_bps, tx_bps, peak_bps, qd) {
	if (!(speed > 0)) return null;
	let cap = speed * 1e6;
	let avg = (rx_bps == null && tx_bps == null) ? null : round(max(rx_bps ?? 0, tx_bps ?? 0) * 100 / cap, 1);
	let peak = (peak_bps == null) ? null : round(min(peak_bps * 100 / cap, 100), 1);
	let mc = null;
	if (qd && qd.mc_tx != null && qd.uc_tx != null) {
		let all = qd.mc_tx + qd.uc_tx + (qd.bc_tx ?? 0);
		if (all > 0) mc = round(qd.mc_tx * 100.0 / all, 0);
	}
	if (avg != null && avg > 100) avg = 100.0;
	let top = peak ?? avg;
	return { avg, peak, mc, full: top != null && top >= FULL_PCT };
}

export { pu, PEAK_MAX_SPEED, FULL_PCT, peak_set, peak_tick, peak_take, peak_wanted, port_use };
