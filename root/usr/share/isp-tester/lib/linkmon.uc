'use strict';

/*
 * luci-app-isp-tester: link changes as the kernel announces them (RTM_NEWLINK
 * through ucode-mod-rtnl's listener), between two readings of the ports.
 * The readings (every interval) see the carrier as it is and carrier_changes
 * counts how often it changed; the announcements add when it went down and
 * how long it stayed down - a link that blinked for 300 ms between two
 * readings, the exact second a port went down (matched against an IPTV
 * freeze). Without ucode-mod-rtnl only the readings are used, as before.
 */

import { now, mono, absf } from './common.uc';

const KEEP = 32;   /* changes kept per port between two readings */

let lm = { on: false, rt: null, l: null, ev: {}, watched: {} };

function round_ms(s) {
	return int(s * 1000 + 0.5) / 1000.0;
}

/* a change of a port's carrier, from the listener (or a test) */
function lm_note(dev, carrier, t, m) {
	if (!lm.watched[dev] || carrier == null) return;
	let l = lm.ev[dev] ??= [];
	let last = l[length(l) - 1];
	/* the kernel sends a NEWLINK for other changes too (MTU, flags) */
	if (last && last.up == carrier) return;
	push(l, { t: t ?? now(), m: m ?? mono(), up: !!carrier });
	if (length(l) > KEEP) lm.ev[dev] = slice(l, -KEEP);
}

/* the ports whose changes are kept */
function lm_watch(devs) {
	let w = {};
	for (let d in devs) w[d] = true;
	lm.watched = w;
	for (let d in keys(lm.ev)) if (!w[d]) delete lm.ev[d];
}

/* start listening; false = no ucode-mod-rtnl (or no listener in it) */
function lm_start(req) {
	if (lm.on) return true;
	try { lm.rt = (req ?? require)('rtnl'); } catch (e) { lm.rt = null; }
	let rt = lm.rt;
	if (!rt || type(rt.listener) != 'function' || !rt.const) return false;
	try {
		/* an exception in the callback ends uloop (the whole collector):
		 * nothing may get out of it */
		lm.l = rt.listener((msg) => {
			try {
				let x = msg?.msg;
				if (type(x?.ifname) == 'string') lm_note(x.ifname, x.carrier, null, null);
			} catch (e) {}
		}, [ rt.const.RTM_NEWLINK ], [ rt.const.RTNLGRP_LINK ]);
	}
	catch (e) { lm.l = null; }
	lm.on = lm.l != null;
	return lm.on;
}

/*
 * What happened on a port since the last call: { downs: [ { t, dur, cont } ]
 * (when it went down, for how long - dur null = still down, cont = reported
 * by the call before already), n = new downs, first_down = when the first
 * new one was }, null = nothing announced (or no listener)
 */
function lm_take(dev) {
	let l = lm.ev[dev];
	if (!l || !length(l)) return null;
	delete lm.ev[dev];
	let downs = [];
	for (let i = 0; i < length(l); i++) {
		if (l[i].up) continue;
		let back = (i + 1 < length(l) && l[i + 1].up) ? l[i + 1] : null;
		/* cont: a down already reported by the call before (still down
		 * then): only its length is new */
		push(downs, { t: l[i].t, dur: back ? round_ms(back.m - l[i].m) : null, ...(l[i].cont ? { cont: true } : {}) });
	}
	/* the port is down now: what follows starts from that change */
	let last = l[length(l) - 1];
	if (!last.up) lm.ev[dev] = [ { ...last, cont: true } ];
	let fresh = filter(downs, (x) => !x.cont);
	return { downs, n: length(fresh), first_down: length(fresh) ? fresh[0].t : null };
}

/* a port read without a carrier of which nothing is kept (down since before
 * the listener started): known as down. The kernel tells of other changes of
 * such a port too, and the first of them read as "went down just now" */
function lm_down(dev) {
	if (lm.watched[dev] && !lm.ev[dev]) lm.ev[dev] = [ { t: now(), m: mono(), up: false, cont: true } ];
}

/* the clock was stepped while not trusted (clock.uc clk_fix): the changes
 * not read yet carry the old time - a port that lost its link in the seconds
 * around the first NTP sync was logged hours or days ago */
function lm_shift(by) {
	/* (one announced between the step and this call has the new time already:
	 * its distance to the monotonic clock tells) */
	let off = now() - mono();
	for (let dev, l in lm.ev) for (let x in l) if (absf(off - (x.t - x.m)) > absf(by) / 2.0) x.t += by;
}

export { lm, lm_note, lm_watch, lm_start, lm_take, lm_down, lm_shift };
