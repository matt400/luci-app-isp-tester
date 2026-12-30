'use strict';

/*
 * luci-app-isp-tester: outages and changes that outlive a restart (round 32,
 * B5). One small file on flash, kept over a sysupgrade:
 *   { v, out: [ outages ], chg: [ changes ], day: { date: [ h, outages, freezes ] }, now: { what is installed / set } }
 * Written at the start and the end of an outage, at a change, and once a day;
 * never more than WRITES times a day, the counters wait for the next one. A
 * file that cannot be read is put aside, not a reason to stop.
 * Of a changed file only its name and the time are kept, of the outage only
 * what the rules found: no address, no content.
 */

import * as fs from 'fs';
import { PROC, VARDIR, now, mono, num, write_atomic, cmd_read, absf } from './common.uc';
import { versions } from './sysinfo.uc';

const ETC = getenv('ISP_TESTER_ETC') || '/etc/isp-tester';
const FILE = `${ETC}/outages.json`;
const SYSUP = getenv('ISP_TESTER_SYSUPGRADE') || '/etc/sysupgrade.conf';
const ROOT = getenv('ISP_TESTER_ROOT') || '';
const KEEP = 50, WRITES = 20, DAYS = 60, LOOK_S = 600, MIN_DAYS = 3;
const FILES = [ '/etc/config/network', '/etc/config/firewall', '/etc/config/dhcp', '/etc/rc.local', '/etc/sysctl.conf' ];
const DIRS = [ '/etc/hotplug.d/iface', '/etc/hotplug.d/net', '/etc/nftables.d' ];
/* written by the tester itself (the IGMP querier, the TV's ports): said so */
const OWN = [ '/etc/hotplug.d/iface/98-iptv-igmpfix', '/etc/hotplug.d/iface/99-iptv-querier', '/etc/hotplug.d/iface/98-iptv-tvport' ];

let C = null;
let J = { v: 1, out: [], chg: [], day: {}, now: null, w: null }, look_m = null, dirty = false, day_m = null;

function journal_init(ctx) { C = ctx; }

function date_of(ts) { let l = localtime(ts); return sprintf('%04d-%02d-%02d', l.year, l.mon, l.mday); }

function journal_load() {
	let t = fs.readfile(FILE), j;
	if (t == null) return;
	try { j = json(t); } catch (e) { j = null; }
	if (type(j?.out) != 'array' || type(j.chg) != 'array') {
		/* half written, or no JSON: kept for a look, a new one is begun */
		fs.rename(FILE, `${FILE}.bad`);
		warn(`isp-tester: ${FILE} cannot be read, starting a new one\n`);
		return;
	}
	let item = (x) => type(x) == 'object' && type(x.from ?? x.ts) == 'int';
	J.out = slice(filter(j.out, item), -KEEP);
	J.chg = slice(filter(j.chg, item), -KEEP);
	J.day = (type(j.day) == 'object') ? j.day : {};
	J.now = (type(j.now) == 'object') ? j.now : null;
	J.w = (type(j.w) == 'object') ? j.w : null;
}

/* force: the start / end of an outage; still within the day's number */
function journal_save(force) {
	dirty = true;
	let d = date_of(now());
	if (J.w?.d != d) J.w = { d, n: 0 };
	/* (some are kept for what matters: a changing file does not use them up) */
	if (J.w.n >= (force ? WRITES : WRITES - 8)) return false;
	J.w.n++;
	if (fs.stat(ETC)?.type != 'directory') fs.mkdir(ETC);
	if (!write_atomic(FILE, sprintf('%J', J))) return false;
	dirty = false;
	/* sysupgrade keeps only what is listed (the folder is no package file) */
	let c = fs.readfile(SYSUP);
	if (c != null && index(c, FILE) < 0) {
		let f = fs.open(SYSUP, 'a');
		if (f) { f.write(((c == '' || substr(c, -1) == '\n') ? '' : '\n') + FILE + '\n'); f.close(); }
	}
	return true;
}

/* one outage: found by its start; new or brought up to date */
let told_m = null;
function journal_put(o) {
	for (let i = length(J.out) - 1; i >= 0; i--)
		if (J.out[i].id == o.id) { J.out[i] = o; told_m = null; return; }
	push(J.out, o);
	J.out = slice(J.out, -KEEP);
	told_m = null;
}

/* ------------------------------------------------------------- changes */

function packages() {
	let out = {};
	let db = fs.readfile(`${ROOT}/lib/apk/db/installed`);
	if (db != null) {
		let p = null;
		for (let l in split(db, '\n')) {
			if (substr(l, 0, 2) == 'P:') p = substr(l, 2);
			else if (p && substr(l, 0, 2) == 'V:') { out[p] = substr(l, 2); p = null; }
		}
		return out;
	}
	db = fs.readfile(`${ROOT}/usr/lib/opkg/status`);
	if (db == null) return null;
	let p = null;
	for (let l in split(db, '\n')) {
		if (substr(l, 0, 9) == 'Package: ') p = substr(l, 9);
		else if (p && substr(l, 0, 9) == 'Version: ') { out[p] = substr(l, 9); p = null; }
	}
	return out;
}

function offload_mode() {
	let sw = null, hw = null;
	try {
		require('uci').cursor().foreach('firewall', 'defaults', (s) => { sw = s.flow_offloading == '1'; hw = sw && s.flow_offloading_hw == '1'; });
	} catch (e) {}
	return sw == null ? null : hw ? 'hw' : sw ? 'sw' : 'off';
}

/* { file: sum }, null = it could not be read this time. (An md5sum that gave
 * nothing once - no memory, a full process table - made every file "gone" and
 * new again with the next look, and the outages after it "after a change") */
function sums() {
	let l = filter(FILES, (f) => fs.stat(ROOT + f)?.type == 'file');
	for (let d in DIRS) {
		let names = fs.lsdir(ROOT + d);
		if (!names && fs.stat(ROOT + d)) return null;
		for (let f in sort(names ?? [])) if (match(f, /^[A-Za-z0-9._-]+$/) && fs.stat(`${ROOT}${d}/${f}`)?.type == 'file') push(l, `${d}/${f}`);
	}
	if (!length(l)) return {};
	let out = {};
	for (let x in split((C?.read ?? cmd_read)(`md5sum ${join(' ', map(l, (f) => `'${ROOT}${f}'`))} 2>/dev/null`) ?? '', '\n')) {
		let m = match(x, /^([0-9a-f]{32}) +(.+)$/);
		/* a part of the sum is enough to see a change, and says nothing about the content */
		if (m) out[substr(m[2], length(ROOT))] = substr(m[1], 0, 12);
	}
	for (let f in l) if (!out[f] && fs.stat(ROOT + f)) return null;
	return out;
}

function facts() {
	let v = versions();
	return { o: v.o, k: v.k, p: v.p, off: offload_mode(), f: sums(), pk: packages() };
}

/* (a file of that name the user wrote himself has no such note in it) */
function is_own(f) {
	if (index(OWN, f) < 0) return false;
	let t = fs.readfile(ROOT + f, 4096);
	return t == null || index(t, 'isp-tester') >= 0 || index(t, 'ISP Tester') >= 0;
}

/* what is different, as entries { k, n, from, to } */
function diff(a, b) {
	let out = [];
	let one = (k, n, x, y) => { if (x != null && y != null && x != y) push(out, { k, n, from: x, to: y }); };
	one('openwrt', null, a.o, b.o);
	one('kernel', null, a.k, b.k);
	one('tester', null, a.p, b.p);
	one('offload', null, a.off, b.off);
	if (a.f && b.f) for (let f in uniq([ ...keys(a.f), ...keys(b.f) ]))
		if (a.f[f] != b.f[f]) push(out, { k: 'file', n: f, from: a.f[f] ? null : 'new', to: b.f[f] ? null : 'gone', ...(is_own(f) ? { own: 1 } : {}) });
	if (a.pk && b.pk && a.o == b.o) {
		let l = [];
		for (let p in uniq([ ...keys(a.pk), ...keys(b.pk) ]))
			if (a.pk[p] != b.pk[p] && !match(p, /isp-tester/)) push(l, { k: 'pkgs', n: p, from: a.pk[p] ?? 'new', to: b.pk[p] ?? 'gone' });
		/* (a big update: named by the first ones) */
		for (let x in slice(l, 0, 5)) push(out, x);
		if (length(l) > 5) push(out, { k: 'pkgs', n: `+${length(l) - 5}`, from: null, to: null });
	}
	return out;
}

/* a sysupgrade replaces hundreds of packages: only that is said */
function changes_tick(force) {
	let m = mono();
	if (!force && look_m != null && m - look_m < LOOK_S) return;
	look_m = m;
	let f = facts();
	if (J.now == null) { J.now = f; journal_save(false); return; }
	let d = diff(J.now, f);
	/* another OpenWrt or kernel has another driver: a port that gave no frame back
	 * in the loop test may be tried again */
	if (J.now.loop_ok === 0 && length(filter(d, (x) => x.k == 'openwrt' || x.k == 'kernel'))) delete J.now.loop_ok;
	/* what could not be read this time is no change */
	for (let k, v in J.now) f[k] ??= v;
	J.now = f;
	if (!length(d)) return;
	let t = now();
	for (let x in d) push(J.chg, { ts: t, ...x });
	J.chg = slice(J.chg, -KEEP);
	C.emit('info', 'system', 'router', 'cfg_changed', { list: slice(d, 0, 12) });
	journal_save(false);
}

/* ---------------------------------------------------------- day by day */

/* h = hours watched, n = outages that began, z = TV freezes */
function day_get(ts) { return J.day[date_of(ts)] ??= { h: 0, n: 0, z: 0 }; }
function day_add(ts, k) { day_get(ts)[k]++; dirty = true; }
function day_tick() {
	let m = mono();
	if (day_m == null) { day_m = m; return; }
	if (m - day_m < 300) return;
	let d = date_of(now()), nw = J.day[d] == null;
	day_get(now()).h += (m - day_m) / 3600.0;
	day_m = m;
	let l = sort(keys(J.day));
	while (length(l) > DAYS) delete J.day[shift(l)];
	/* once a day the numbers of the day before go to flash */
	if (nw) journal_save(false);
}

/* outages and freezes a day before and after the last change of the system
 * (or, without one, of a setting or package) */
function compare() {
	let c = null;
	for (let i = length(J.chg) - 1; i >= 0 && !c; i--) if (J.chg[i].k == 'openwrt') c = J.chg[i];
	for (let i = length(J.chg) - 1; i >= 0 && !c; i--) if (index([ 'offload', 'file', 'pkgs' ], J.chg[i].k) >= 0) c = J.chg[i];
	if (!c) return null;
	let a = { days: 0.0, outages: 0, freezes: 0 }, b = { ...a }, at = date_of(c.ts);
	for (let d, x in J.day) {
		/* (the day itself belongs to neither) */
		if (d == at) continue;
		let s = (d < at) ? a : b;
		s.days += (x.h ?? 0) / 24.0; s.outages += x.n ?? 0; s.freezes += x.z ?? 0;
	}
	for (let s in [ a, b ]) {
		s.days = int(s.days * 10 + 0.5) / 10.0;
		s.outages_day = s.days > 0 ? int(s.outages / s.days * 100 + 0.5) / 100.0 : null;
		s.freezes_day = s.days > 0 ? int(s.freezes / s.days * 100 + 0.5) / 100.0 : null;
	}
	return { ts: c.ts, k: c.k, n: c.n ?? c.to, before: a, after: b, enough: a.days >= MIN_DAYS && b.days >= MIN_DAYS };
}

/* freezes a day before and after a day (the switch put into the line, proof.uc) */
function days_around(ts) {
	let at = date_of(ts), a = { days: 0.0, freezes: 0 }, b = { days: 0.0, freezes: 0 };
	for (let d, x in J.day) {
		if (d == at) continue;
		let s = (d < at) ? a : b;
		s.days += (x.h ?? 0) / 24.0; s.freezes += x.z ?? 0;
	}
	for (let s in [ a, b ]) s.days = int(s.days * 10 + 0.5) / 10.0;
	return { before: a, after: b };
}

/* ------------------------------------------------------------ patterns */

/* what at least three outages have in common. list = [ { from, renew, load, tv } ] */
function patterns(list) {
	let out = [], l = sort(filter(list ?? J.out, (x) => x.kind != 'partial'), (a, b) => a.from - b.from), n = length(l);
	if (n < 3) return out;
	let sod = map(l, (x) => { let t = localtime(x.from); return t.hour * 3600 + t.min * 60 + t.sec; });
	/* the same time of day: three different days within a quarter of an hour, and
	 * most of all outages */
	let best = 0, at = null;
	for (let i = 0; i < n; i++) {
		let days = {};
		for (let k = 0; k < n; k++) { let d = absf(sod[i] - sod[k]); if (min(d, 86400 - d) <= 900) days[date_of(l[k].from)] = true; }
		if (length(days) > best) { best = length(days); at = sod[i]; }
	}
	if (best >= 3 && best * 2 >= n) push(out, { k: 'hour', n: best, v: sprintf('%02d:%02d', at / 3600, at % 3600 / 60) });
	/* a steady distance, of at least an hour: the last gaps alike to 3 % */
	let gaps = [];
	for (let i = 1; i < n; i++) push(gaps, l[i].from - l[i - 1].from);
	for (let g in gaps) {
		if (g < 3600) continue;
		let same = length(filter(gaps, (x) => absf(x - g) <= max(300, g * 0.03)));
		if (same >= 2 && same * 2 >= length(gaps)) { push(out, { k: 'every', n: same + 1, v: int(g / 60.0 + 0.5) }); break; }
	}
	for (let k in [ 'renew', 'load', 'tv', 'change' ]) {
		let c = length(filter(l, (x) => x[k]));
		if (c >= 3 && c * 2 >= n) push(out, { k, n: c, v: null });
	}
	return out;
}

/* additions to a cause (Z1-Z5) */
function hints(id, t) {
	let o = {}, c = compare(), p = patterns();
	let had = (from, to) => length(filter(J.out, (x) => x.main?.id == id && x.from >= from && x.from < to));
	if (c?.enough && id && !had(0, c.ts) && c.after.outages >= 1) {
		if (c.k == 'openwrt') o.z_upgrade = true;
		else o.z_change = c.n;
	}
	/* gone with the old version, back with the new one */
	let up = filter(J.chg, (x) => x.k == 'openwrt');
	if (length(up) >= 3) {
		let l = slice(up, -3), a = l[0], b = l[1], d = l[2];
		let q = (f, to) => { let h = 0, n = 0; for (let day, x in J.day) if (day > date_of(f) && day < date_of(to)) { h += x.h; n += x.n; } return h >= 24 * MIN_DAYS ? n : null; };
		if (a.to == d.to && q(a.ts, b.ts) > 0 && q(b.ts, d.ts) === 0 && q(d.ts, t) > 0) o.z_back = true;
	}
	for (let x in p) {
		if (x.k == 'hour') o.z_hour = true;
		if (x.k == 'every' && C.lease_len && C.lease_len() > 0) {
			let L = C.lease_len() / 60.0;
			if (absf(x.v - L) <= L * 0.05 || absf(x.v - L / 2) <= L * 0.03) o.z_lease = true;
		}
	}
	return o;
}

/* (only where it was clearly that, see fix_sure in outage.uc) */
function same_count(id, fixed) {
	return length(filter(J.out, (x) => x.fixed_by == fixed && (x.fix_sure == 1 || fixed == 'self') && length(filter([ x.main, ...map(x.phases ?? [], (p) => p.main) ], (m) => m && m.id == id))));
}

/* worked out here, read by the page (rpcd) */
function journal_tell(force) {
	if (!force && told_m != null && mono() - told_m < 300) return;
	told_m = mono();
	write_atomic(`${VARDIR}/outage.json`, sprintf('%J', { compare: compare(), patterns: patterns() }));
}

function journal_tick() {
	changes_tick();
	day_tick();
	if (dirty && J.w?.d != date_of(now())) journal_save(false);
	journal_tell(false);
}
function journal_exit() { if (dirty) journal_save(true); }
function journal_clear() { J.out = []; J.chg = []; J.day = {}; journal_save(true); }
function journal_shift(by) { for (let o in J.out) if (o._run) { o.from += by; if (o.to != null) o.to += by; } }

export { days_around, J as journal, changes_tick, journal_init, journal_load, journal_save, journal_put, journal_tick, journal_exit, journal_clear, journal_shift, day_add, compare, patterns, hints, same_count, diff, facts, offload_mode, date_of, FILE as JOURNAL_FILE };
