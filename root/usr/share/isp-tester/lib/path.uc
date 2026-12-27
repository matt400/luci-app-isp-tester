'use strict';

/*
 * luci-app-isp-tester: the way to the Internet when it is healthy (round 32,
 * B6). Once an hour one traceroute to each of two targets; what both ways have
 * in common is the ISP's own network. During an outage the first look tells
 * whether the way ends inside that part or beyond it. In RAM only.
 */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { VARDIR, TRACEROUTE, now, mono, valid_ip, kill_pids } from './common.uc';
import { trace_parse_tr } from './parsers.uc';

const EVERY = 3600, FILE = `${VARDIR}/path.out`;
let pt = { good: {}, isp: null, m: null, proc: null, timer: null, end: null, hops: null, queue: [] };

/* the hops both ways share from the start: { n, last }; the target itself is
 * never part of it */
function common_part(a, b) {
	let n = 0;
	for (let i = 0; i < length(a) && i < length(b); i++) {
		if (a[i].ip == null || b[i].ip == null) continue;
		if (a[i].ip != b[i].ip) break;
		n = a[i].n;
	}
	return n;
}

/* where a broken way ends, compared with the healthy one to the same host:
 * 'isp' / 'beyond' / null */
function end_of(good, bad, isp) {
	if (!length(good ?? []) || !(isp > 0) || !length(bad ?? [])) return null;
	let last = 0;
	for (let h in bad) if (h.ip) last = h.n;
	/* (hops that never answer are not where it ends) */
	let quiet = 0;
	for (let h in good) if (h.n > last && h.ip == null) quiet++; else if (h.n > last) break;
	if (last >= good[length(good) - 1].n) return null;
	return last + quiet < isp ? 'isp' : 'beyond';
}

function run(host, cb) {
	if (pt.proc || !TRACEROUTE || !valid_ip(host)) return false;
	let p;
	p = uloop.process('/bin/sh', [ '-c', `exec ${TRACEROUTE} -n -q 1 -w 1 -m 15 ${host} >${FILE} 2>/dev/null` ], getenv(), () => {
		if (pt.proc != p) return;
		pt.proc = null;
		pt.timer?.cancel();
		pt.timer = null;
		let h = trace_parse_tr(fs.readfile(FILE) ?? '');
		fs.unlink(FILE);
		cb(h);
	});
	if (!p) return false;
	pt.proc = p;
	pt.timer = uloop.timer(30000, () => { pt.timer = null; if (pt.proc == p) kill_pids('TERM', [ p.pid() ]); });
	return true;
}

/* hosts: the targets; ok: everything works / false: an outage goes on */
function path_tick(hosts, ok) {
	let m = mono();
	if (pt.proc) return;
	if (length(pt.queue)) {
		let h = shift(pt.queue), bad = !ok;
		run(h, (hops) => {
			let reached = length(hops) && hops[length(hops) - 1].ip == h;
			if (bad) { pt.end = reached ? null : end_of(pt.good[h], hops, pt.isp); return; }
			if (!reached) return;
			pt.good[h] = hops;
			pt.hops = length(hops);
			let l = filter(map(hosts, (x) => pt.good[x]), (x) => x);
			if (length(l) >= 2) pt.isp = common_part(l[0], l[1]);
		});
		return;
	}
	if (ok) {
		pt.end = null; pt.asked = null;
		if (length(hosts) && (pt.m == null || m - pt.m >= EVERY)) { pt.m = m; pt.queue = slice(hosts, 0, 2); }
	}
	/* once a quarter of an hour while it lasts */
	else if (length(hosts) && (pt.asked == null || m - pt.asked >= 900)) { pt.asked = m; pt.queue = [ hosts[0] ]; }
}

export { pt as path, path_tick, common_part, end_of };
