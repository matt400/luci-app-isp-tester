'use strict';

/*
 * luci-app-isp-tester: a device in standby on a home port. Some devices (a TV,
 * a set-top box) switched off keep taking their link up for a moment every
 * few minutes. Real case: one port of the second router made 319 of the 378
 * entries of a day - no link 5 min after the TV was switched off, then up for
 * 0-80 s about every 5 min. Such cycles become one entry that is kept up to
 * date (link_standby). Only for ports that may be unplugged (expect_up 0) and
 * never for the port towards the ISP; errors, speed and duplex are not touched.
 *
 *   link_down (switched off)        stays
 *   up < SB_UP s, down  x n         one link_standby (from SB_MIN cycles on)
 *   up for longer than SB_UP        link_up, with the time it came up
 *
 * The link_up of a series is written only once the link stayed up: SB_UP s
 * late. init(ctx) gives it emit, events(), save_events, peer_update.
 */

import * as fs from 'fs';
import { VARDIR, now, write_atomic } from './common.uc';

const SB_UP = 120;       /* s: a link up for longer is in use, no standby cycle */
const SB_MIN = 3;        /* cycles before they are folded into one entry */
const SB_GAP = 1800;     /* s without a cycle: the series is over */
const SB_FILE = `${VARDIR}/standby.json`;

/* dev -> { up_t: since when the link is up (null = down), down_t: when it was
 * lost before the first cycle, cyc: [ [ up, down ] ] not folded yet, sum: the
 * open series { from, to, n, max, rx, tx } } */
let sb = {};
let C = null;

function sb_save() {
	let o = {};
	for (let dev, s in sb) if (s.sum || length(s.cyc)) o[dev] = s;
	if (length(o)) write_atomic(SB_FILE, sprintf('%J', o));
	else if (fs.stat(SB_FILE)) fs.unlink(SB_FILE);
}

function standby_init(ctx) {
	C = ctx;
	sb = {};
	/* settings saved during a series: it goes on */
	let j;
	try { j = json(fs.readfile(SB_FILE) || 'null'); } catch (e) { j = null; }
	for (let dev, s in (type(j) == 'object' ? j : {}))
		if (type(s) == 'object' && type(s.cyc) == 'array') sb[dev] = { ...s, first: true };
}

/* the logs were cleared */
function sb_clear() { sb = {}; sb_save(); }

function sb_of(dev) { return sb[dev] ??= { up_t: null, down_t: null, cyc: [], sum: null }; }

/* the entries of dev (host: of the second router) a series replaces */
function sb_covered(x, dev, from, to, host) {
	/* (the link_down from just before the first cycle is no part of it) */
	return (x.host ?? null) == (host ?? null) && x.src == dev && x.lvl == 'info' && x.ts >= from - (x.type == 'link_down' ? 0 : 1) && x.ts <= to + 1 &&
		(x.type == 'link_up' || x.type == 'link_down' || x.type == 'link_flap' || x.type == 'port_pause') && !x.d?.boot && !x.d?.ctest;
}

/* take them out of the timeline; returns what they held (pause frames) */
function sb_fold(evs, dev, from, to, host) {
	let r = { rx: 0, tx: 0 };
	for (let i = length(evs) - 1; i >= 0; i--) {
		let x = evs[i];
		if (x.ts < from - 1) break;
		if (!sb_covered(x, dev, from, to, host)) continue;
		if (x.type == 'port_pause') { r.rx += x.d?.rx ?? 0; r.tx += x.d?.tx ?? 0; }
		splice(evs, i, 1);
	}
	return r;
}

function sb_data(dev, u) {
	/* id: the same for as long as the series goes on, also when the clock is set */
	return { dev, id: u.id, n: u.n, from: u.from, to: u.to, max: u.max, ...((u.rx || u.tx) ? { rx: u.rx, tx: u.tx } : {}) };
}

/* the entry of the open series, brought up to date */
function sb_write(dev, area, u) {
	let evs = C.events();
	for (let i = length(evs) - 1; i >= 0; i--) {
		let x = evs[i];
		if (x.host || x.type != 'link_standby' || x.src != dev || x.d.id != u.id) continue;
		x.d = sb_data(dev, u);
		C.save_events();
		C.peer_update(x);
		return;
	}
	C.emit('info', area, dev, 'link_standby', sb_data(dev, u), u.from);
}

/* n cycles ended at `to`, the first began at `from`, the longest was up `max` s */
function sb_add(dev, area, s, from, to, n, len) {
	let u = s.sum;
	if (u) {
		u.n += n;
		u.to = to;
		if (len != null) u.max = max(u.max ?? 0, len);
		sb_write(dev, area, u);
		return;
	}
	if (length(s.cyc) && from - s.cyc[length(s.cyc) - 1][1] > SB_GAP) s.cyc = [];
	if (!length(s.cyc)) s.down_t = s.last_down;
	push(s.cyc, [ from, to, n, len ]);
	let sum = { id: s.cyc[0][0], from: s.cyc[0][0], to, n: 0, max: null, rx: 0, tx: 0 };
	for (let c in s.cyc) { sum.n += c[2]; if (c[3] != null) sum.max = max(sum.max ?? 0, c[3]); }
	if (sum.n < SB_MIN) return;
	let r = sb_fold(C.events(), dev, sum.from, to, null);
	sum.rx = r.rx;
	sum.tx = r.tx;
	s.sum = sum;
	s.cyc = [];
	sb_write(dev, area, sum);
}

/* the series is over when nothing came for SB_GAP s */
function sb_stale(s, t) {
	/* (not while its link_up is held back: that is decided first) */
	if (s.sum && s.up_t == null && t - s.sum.to > SB_GAP) { s.sum = null; s.cyc = []; }
}

/* up for longer than it was down before: in use, a loose plug - no standby */
function sb_used(s, from, len) {
	return (s.sum != null || length(s.cyc) > 0) && s.last_down != null && len != null && from - s.last_down < len;
}

/* the series ends with the link in use: the link_up held back is written */
function sb_release(dev, area, s, up) {
	if (s.sum && up != null) C.emit('info', area, dev, 'link_up', { dev, speed: s.speed, dur: max(0, up - (s.down_t ?? s.sum.to)) }, up);
	s.sum = null;
	s.cyc = [];
}

/* the link came up at t; true = held back (a series goes on) */
function sb_up(dev, t, speed) {
	let s = sb_of(dev);
	sb_stale(s, t);
	s.up_t = t;
	s.speed = speed;
	sb_save();
	return s.sum != null;
}

/* the link went down at t; true = part of an open series, no entry of its own.
 * Else the caller logs it, then calls sb_folds() */
function sb_down(dev, area, t) {
	let s = sb_of(dev), up = s.up_t;
	s.up_t = null;
	let open = s.sum != null;
	if (up == null || t - up > SB_UP || sb_used(s, up, t - up)) {
		sb_release(dev, area, s, up);
		s.last_down = t;
		sb_save();
		return false;
	}
	s.todo = [ up, t, 1, max(0, t - up) ];
	if (open) { sb_add(dev, area, s, ...s.todo); s.todo = null; s.last_down = t; }
	else s.next_down = t;
	sb_save();
	return open;
}

/* it blinked between two readings: n times up for a moment (down before and
 * after: up = false), or it was lost and came back (up = true: at `back`) */
function sb_flap(dev, area, t, n, len, up, back) {
	let s = sb_of(dev);
	sb_stale(s, t);
	let open = s.sum != null, from = t;
	if (up) {
		let since = s.up_t;
		/* in use: a real drop */
		if (since == null || t - since > SB_UP || sb_used(s, since, t - since)) {
			sb_release(dev, area, s, since);
			s.up_t = back ?? t;
			s.last_down = t;
			sb_save();
			return false;
		}
		from = since;
		len = max(0, t - since);
		s.up_t = back ?? t;
	}
	s.todo = [ from, t, n, len ];
	if (open) { sb_add(dev, area, s, ...s.todo); s.todo = null; s.last_down = t; }
	else s.next_down = t;
	sb_save();
	return open;
}

/* after the caller logged an entry of its own */
function sb_folds(dev, area) {
	let s = sb[dev];
	if (!s?.todo) return;
	let x = s.todo;
	s.todo = null;
	sb_add(dev, area, s, ...x);
	if (s.next_down != null) { s.last_down = s.next_down; s.next_down = null; }
	sb_save();
}

/* pause frames during a series belong to it; true = taken */
function sb_pause(dev, area, rx, tx) {
	let u = sb[dev]?.sum;
	if (!u) return false;
	u.rx = (u.rx ?? 0) + (rx ?? 0);
	u.tx = (u.tx ?? 0) + (tx ?? 0);
	sb_write(dev, area, u);
	sb_save();
	return true;
}

/* every reading: { ts, dur } when the link held back stayed up (its link_up
 * is due: since when, and how long the port was without one), else null */
function sb_tick(dev, area, up, t) {
	let s = sb[dev];
	if (!s) return null;
	if (s.first) {
		/* the first reading after a restart of the collector */
		delete s.first;
		if (up && s.up_t == null) s.up_t = t;
		else if (!up && s.up_t != null) { if (!sb_down(dev, area, t)) sb_folds(dev, area); }
	}
	sb_stale(s, t);
	if (!s.sum || !up || s.up_t == null || t - s.up_t <= SB_UP) return null;
	let r = { ts: s.up_t, dur: max(0, s.up_t - (s.down_t ?? s.sum.to)) };
	s.sum = null;
	s.cyc = [];
	sb_save();
	return r;
}

/* the clock was stepped: the times still running move with it */
function sb_shift(by) {
	for (let dev, s in sb) {
		for (let k in [ 'up_t', 'down_t', 'last_down' ]) if (s[k] != null) s[k] += by;
		for (let c in s.cyc) { c[0] += by; c[1] += by; }
		if (s.sum) { s.sum.from += by; s.sum.to += by; }
	}
	sb_save();
}

/* receiver: the series of a port of the second router. Its cycles were sent
 * one by one before, and so was the entry as it stood then */
function sb_peer(e, evs) {
	if (e.type != 'link_standby' || type(e.d?.from) != 'int' || type(e.d?.to) != 'int') return;
	sb_fold(evs, e.src, e.d.from, e.d.to, e.host);
	for (let i = length(evs) - 1; i >= 0 && evs[i].ts >= e.ts - 120; i--) {
		let x = evs[i];
		if (x.host == e.host && x.type == e.type && x.src == e.src && x.d?.id === e.d.id) splice(evs, i, 1);
	}
}

export { SB_UP, SB_MIN, SB_GAP, sb, standby_init, sb_clear, sb_up, sb_down, sb_flap, sb_folds, sb_pause, sb_tick, sb_shift, sb_peer };
