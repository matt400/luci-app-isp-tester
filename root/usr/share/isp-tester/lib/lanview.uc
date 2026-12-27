'use strict';

/*
 * luci-app-isp-tester: "the router has Internet, the devices do not" (round
 * 32, B1). Every 30 s the router's own connection table is read: new TCP
 * connections from home to the Internet that got no answer, against those that
 * did. Nothing is sent. Only numbers leave this file: the addresses are kept
 * in RAM from one look to the next, to tell a new connection from an old one.
 * Not read above CT_MAX entries (the reading itself would cost too much).
 */

import * as fs from 'fs';
import { PROC, SYSNET, now, mono, num, valid_dev } from './common.uc';
import { bridge_json, rd } from './sysinfo.uc';

const EVERY = 30;
const CT_MAX = 4000;
const TRIES = 5, HOSTS = 2, LASTS = 60;

let C = null;
let lan = { m: null, seen: null, bad: null, last: null, on: false, since: null, skipped: false, ok_ts: null };

function lan_init(ctx) { C = ctx; }

function is_private(ip) {
	let m = match(ip, /^([0-9]+)\.([0-9]+)\./);
	if (!m) return null;
	let a = +m[1], b = +m[2];
	return a == 10 || a == 127 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) || (a == 169 && b == 254) || (a == 100 && b >= 64 && b <= 127) || a >= 224 || a == 0;
}

/* one look: { tries, hosts, srcs_bad, srcs_ok, ok, off } of the text of
 * /proc/net/nf_conntrack. seen = the keys of the look before */
function ct_count(text, seen, own) {
	let r = { tries: 0, ok: 0, off: 0, bad: {}, good: {}, dst: {}, keys: {} };
	for (let l in split(text, '\n')) {
		let m = match(l, /^ipv4 +2 +tcp +6 +(([0-9]+) +)?(([A-Z_]+) +)?src=([0-9.]+) dst=([0-9.]+) sport=([0-9]+) dport=([0-9]+)/);
		if (!m) continue;
		let src = m[5], dst = m[6];
		if (!is_private(src) || is_private(dst) || own[src]) continue;
		let key = `${src}|${dst}|${m[7]}|${m[8]}`, off = index(l, 'OFFLOAD]') >= 0;
		if (off) r.off++;
		r.keys[key] = true;
		if (index(l, '[UNREPLIED]') >= 0) {
			if (m[4] != 'SYN_SENT') continue;
			r.tries++;
			r.dst[dst] = true;
			r.bad[src] = (r.bad[src] ?? 0) + 1;
		}
		/* answered, and it was not there before: a new one that works */
		else if (seen && !seen[key] && m[4] != 'SYN_SENT') { r.ok++; r.good[src] = true; }
	}
	r.hosts = length(keys(r.dst));
	return r;
}

/* how the devices are connected: { address: 'wifi' | port } */
function where_of(ips) {
	let mac = {}, out = {};
	for (let l in split(fs.readfile(`${PROC}/net/arp`) ?? '', '\n')) {
		let f = split(trim(l), /[ \t]+/);
		if (ips[f[0]] && f[3] && f[2] != '0x0') mac[lc(f[3])] = f[0];
	}
	if (!length(mac)) return out;
	for (let e in (bridge_json('fdb show') ?? [])) {
		let ip = mac[lc(e?.mac ?? '')];
		if (!ip || !valid_dev(e.ifname) || e.state == 'permanent') continue;
		out[ip] = (fs.stat(`${SYSNET}/${e.ifname}/phy80211`) || fs.stat(`${SYSNET}/${e.ifname}/wireless`)) ? 'wifi' : e.ifname;
	}
	return out;
}

/* who has no Internet: the value of the signal lan_fail */
function who(r) {
	let bad = keys(r.bad), good = keys(r.good);
	bad = filter(bad, (x) => !r.good[x]);
	if (!length(bad)) return 'no';
	if (!length(good)) return length(bad) > 1 ? 'many' : 'some';
	let w = where_of({ ...r.bad, ...r.good });
	let bw = uniq(map(bad, (x) => w[x])), gw = uniq(map(good, (x) => w[x]));
	if (length(bad) > 1 && length(bw) == 1 && bw[0] != null && index(gw, bw[0]) < 0) {
		if (bw[0] == 'wifi') return 'wifi';
		if (index(C.peer_ports ? C.peer_ports() : [], bw[0]) >= 0) return 'behind';
	}
	return length(bad) == 1 ? 'one' : 'some';
}

/* wan_ok: the router's own pings are answered (true / false / null) */
function lan_judge(r, wan_ok) {
	let t = now(), sus = r.tries >= TRIES && r.hosts >= HOSTS && r.ok == 0 && wan_ok === true;
	let part = null;
	if (r.tries >= TRIES && r.hosts >= HOSTS && r.ok > 0 && wan_ok === true) {
		part = who(r);
		if (part != 'wifi' && part != 'behind') part = null;
	}
	if (r.ok > 0) lan.ok_ts = t;
	if (sus || part) lan.bad ??= t;
	else lan.bad = null;
	lan.last = { tries: r.tries, hosts: r.hosts, ok: r.ok, off: r.off, who: (sus || part) ? (part ?? who(r)) : (r.ok > 0 ? 'no' : null) };
	if (!lan.on && lan.bad != null && t - lan.bad >= LASTS - EVERY / 2) {
		lan.on = true;
		lan.since = lan.bad;
		C.emit('err', 'wan', 'lan', 'lan_noinet', { tries: r.tries, hosts: r.hosts, who: lan.last.who }, lan.since);
	}
	/* over only when a connection works again: a home that went quiet shows nothing */
	else if (lan.on && (wan_ok === false || (!sus && !part && r.ok > 0))) {
		lan.on = false;
		C.emit('info', 'wan', 'lan', 'lan_noinet_ok', { dur: t - lan.since, ...(wan_ok === false ? { all_down: 1 } : {}) });
	}
}

function lan_tick(wan_ok, own) {
	let m = mono();
	if (lan.m != null && m - lan.m < EVERY - 0.5) return;
	lan.m = m;
	let n = num(trim(fs.readfile(`${PROC}/sys/net/netfilter/nf_conntrack_count`) ?? ''), null);
	if (n == null || n > CT_MAX) { lan.skipped = n != null; lan.seen = null; lan.last = null; return; }
	lan.skipped = false;
	let text = fs.readfile(`${PROC}/net/nf_conntrack`);
	if (text == null) { lan.last = null; return; }
	/* (most looks end here: hardly any connection waits for an answer, and the
	 * thousand others need not be taken apart line by line) */
	if (!lan.on && lan.bad == null && length(split(text, ' SYN_SENT ')) <= TRIES) {
		lan.seen = null;
		lan.last = { tries: 0, hosts: 0, ok: null, off: null, who: (wan_ok === true && index(text, ' ESTABLISHED ') >= 0) ? 'no' : null };
		return;
	}
	let r = ct_count(text, lan.seen, own);
	let first = lan.seen == null;
	lan.seen = r.keys;
	if (!first) lan_judge(r, wan_ok);
}

function lan_shift(by) { for (let k in [ 'bad', 'since', 'ok_ts' ]) if (lan[k] != null) lan[k] += by; }

export { lan, lan_init, lan_tick, lan_judge, ct_count, is_private, lan_shift };
