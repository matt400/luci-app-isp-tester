'use strict';

/*
 * luci-app-isp-tester: the DHCP lease of the WAN (round 32, A4), from what
 * udhcpc writes to the system log and netifd knows (the length). udhcpc asks
 * for a renewal at half of the lease and, when nobody answers, again at half
 * of what is left. What it writes (busybox networking/udhcp/dhcpc.c):
 *   lease of A obtained from B, lease time N     also at every renewal
 *   sending renew to server B / broadcasting renew
 *   broadcasting discover / broadcasting select for ...
 *   received DHCP NAK / lease lost, entering init state / no lease, failing
 * Only problems become entries. "It did not even ask" is said only when the
 * log was read without a gap since before the time it was due.
 */

import { now, mono, absf } from './common.uc';

const ANSWER_S = 120;       /* s a renewal may wait for its answer */
const LATE_S = 600;         /* s after the due time without a try */

let C = null;
let ls = { got: null, len: null, renewed: null, asked: null, asks: 0, disc: null, disc_ok: null, nak: 0, lost: null, st: null, moves: [], server: null, from: null, ev: {} };

function lease_init(ctx) { C = ctx; ls.from = now(); }

function lease_due() {
	return (ls.got != null && ls.len > 0) ? ls.got + int(ls.len / 2) : null;
}

function say(why, lvl, ts, more) {
	/* once per lease: it asks again and again */
	if (ls.ev[why] == (ls.got ?? 0)) return;
	ls.ev[why] = ls.got ?? 0;
	C.emit(lvl, 'wan', 'dhcp', 'wan_dhcp', { why, next: lease_due(), last: ls.got, ...(more ?? {}) }, ts);
}

/* a line of udhcpc for the WAN; history = read at the start, no entries */
function lease_line(l, history) {
	let m;
	if ((m = match(l.msg, /^lease of ([0-9.]+) obtained from ([0-9.]+), lease time ([0-9]+)/))) {
		/* a discover before it: a new lease, else a renewal */
		let fresh = ls.disc != null && (ls.renewed == null || ls.disc > ls.renewed);
		if (ls.asks > 0 && !fresh) ls.st = 'ok';
		if (fresh) ls.disc_ok = true;
		/* the renewals were ignored, asked anew it got one at once */
		ls.ignored = fresh && ls.asks > 0 && ls.st == 'noreply';
		ls.got = ls.renewed = l.ts;
		ls.len = int(m[3]);
		ls.server = m[2];
		ls.asked = null; ls.asks = 0; ls.disc = null; ls.lost = null;
		if (!ls.ignored) ls.st = 'ok';
	}
	else if (match(l.msg, /^(sending|broadcasting) renew/)) {
		ls.asked ??= l.ts;
		ls.asks++;
	}
	else if (match(l.msg, /^(sending|broadcasting) discover/)) {
		ls.disc ??= l.ts;
		ls.discs = (ls.discs ?? 0) + 1;
		ls.disc_ok = null;
	}
	else if (match(l.msg, /^received DHCP NAK/)) {
		ls.st = 'nak';
		push(ls.moves, l.ts);
		if (!history) say('nak', 'warn', l.ts);
	}
	else if (match(l.msg, /^(lease lost|no lease, failing)/)) {
		ls.lost ??= l.ts;
		if (ls.asks > 0) ls.st = 'noreply';
		/* (no entry of its own: the message itself is one, logrules.uc dhcp_fail) */
	}
	else return false;
	ls.moves = slice(ls.moves, -10);
	return true;
}

/* netifd has the length of a lease got before the log began */
function lease_netifd(st, t) {
	if (st?.proto != 'dhcp') return;
	let len = +(st.data?.leasetime ?? 0);
	if (ls.got == null && len > 0 && st.up === true && type(st.uptime) == 'int') {
		/* it was renewed since, when is not known: only the length is */
		ls.len = len;
		if (st.uptime < len / 2) ls.got = t - st.uptime;
	}
}

function lease_tick(proto) {
	if (proto != 'dhcp') { ls.na = proto != null; return; }
	ls.na = false;
	let t = now(), due = lease_due();
	if (ls.asked != null && t - ls.asked > ANSWER_S && ls.st != 'nak') {
		ls.st = 'noreply';
		say('noreply', 'warn', ls.asked);
	}
	else if (due != null && ls.asked == null && ls.lost == null && t > due + LATE_S) {
		/* a buffer that begins after the due time hides the try */
		if (C.log_since() == null || C.log_since() > due - 30) ls.st = 'unknown';
		else { ls.st = 'notry'; say('notry', 'warn', due + LATE_S); }
	}
}

function lease_moved(t) { push(ls.moves, t); ls.moves = slice(ls.moves, -10); }

/* signals for the cause; null = no data */
function lease_sig() {
	let t = now(), o = {};
	if (ls.na) return o;
	o.renew = (ls.st == 'unknown') ? null : ls.st;
	if (ls.lost != null || ls.disc != null) o.discover = ls.disc_ok ? 'ok' : (ls.disc != null && t - ls.disc > 60) ? 'noreply' : null;
	else if (ls.disc_ok) o.discover = 'ok';
	if (ls.ignored) { o.renew = 'noreply'; o.discover = 'ok'; }
	if (ls.got != null && ls.len > 0) o.lease_ok = ls.lost == null && t < ls.got + ls.len;
	o.ip_moves = length(filter(ls.moves, (x) => t - x < 7 * 86400)) >= 3 ? true : null;
	return o;
}

function lease_out() {
	if (ls.na) return { st: 'na' };
	return { got: ls.got, len: ls.len, renewed: ls.renewed, next: lease_due(), st: ls.st ?? 'unknown' };
}

function lease_shift(by) {
	for (let k in [ 'got', 'renewed', 'asked', 'disc', 'lost', 'from' ]) if (ls[k] != null) ls[k] += by;
	ls.moves = map(ls.moves, (x) => x + by);
}

export { ls as lease, lease_init, lease_line, lease_netifd, lease_tick, lease_moved, lease_sig, lease_out, lease_shift, lease_due };
