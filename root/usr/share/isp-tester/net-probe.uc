#!/usr/bin/ucode
'use strict';

/*
 * luci-app-isp-tester: small checks run beside the collector, only when
 * something is suspected or the user asked (round 32, B1.3, B2, D3). Prints
 * one JSON object.
 *   net-probe.uc mtu HOST MTU    pings that must not be cut, from MTU down
 *   net-probe.uc tcp HOST SECS   one TCP connection kept busy: does it go on?
 *   net-probe.uc web HOST 0      does a name resolve, does a page open (or
 *                                something else in its place: a login page)?
 */

import * as fs from 'fs';

const socket = require('socket');
const HOST = ARGV[1] ?? '', N = int(ARGV[2] ?? 0);
if (!match(HOST, /^[0-9.]{7,15}$/)) exit(2);

function out(o) { print(sprintf('%J\n', o)); exit(0); }
function mono() { let c = clock(true); return c[0] + c[1] / 1e9; }

/* ICMP echo of `size` bytes with the IP header, "do not fragment" */
function echo_ok(size, seq) {
	let sk = socket.create(socket.AF_INET, socket.SOCK_RAW, 1);
	if (!sk) return null;
	/* 3 = IP_PMTUDISC_PROBE: sent as it is, whatever the kernel believes */
	if (!sk.setopt(socket.IPPROTO_IP, socket.IP_MTU_DISCOVER, 3)) { sk.close(); return null; }
	let id = 0x4950, body = '';
	while (length(body) < size - 28) body += 'isptester';
	body = substr(body, 0, size - 28);
	let sum = 0x0800 + id + seq;
	for (let i = 0; i < length(body); i += 2) sum += (ord(body, i) << 8) + (i + 1 < length(body) ? ord(body, i + 1) : 0);
	while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
	sum = ~sum & 0xffff;
	let sent = sk.send(chr(8, 0, sum >> 8, sum & 255, id >> 8, id & 255, seq >> 8, seq & 255) + body, 0, { address: HOST });
	/* (larger than the router's own device takes: refused here) */
	if (sent == null) { sk.close(); return false; }
	let end = mono() + 1.5, ok = false;
	while (!ok && mono() < end) {
		let p = socket.poll(int((end - mono()) * 1000) + 1, [ sk, socket.POLLIN ]);
		if (!(p?.[0]?.[1] & socket.POLLIN)) break;
		let d = sk.recv(2048), h = d ? (ord(d, 0) & 15) * 4 : 0;
		if (d && ord(d, h) == 0 && ord(d, h + 4) == (id >> 8) && ord(d, h + 5) == (id & 255) && (ord(d, h + 6) << 8) + ord(d, h + 7) == seq) ok = true;
	}
	sk.close();
	return ok;
}

if (ARGV[0] == 'mtu') {
	let mtu = (N >= 576 && N <= 9000) ? N : 1500, seq = 1, sizes = uniq(filter([ mtu, 1500, 1492, 1480, 1472, 1460, 1452, 1440, 1420, 1400, 1360, 1280, 1000, 576 ], (x) => x <= mtu));
	/* small ones first: without them nothing is known */
	let small = echo_ok(576, seq++) ?? 'x';
	if (small === 'x') out({ ok: false, why: 'unsupported' });
	if (!small && !echo_ok(576, seq++)) out({ ok: false, why: 'no_answer' });
	for (let s in sizes) {
		/* (a lost ping is no small MTU: three tries) */
		for (let i = 0; i < 3; i++) if (echo_ok(s, seq++)) out({ ok: true, mtu: s, full: mtu, bad: s < mtu, mss: s - 40 });
	}
	out({ ok: false, why: 'no_answer' });
}
else if (ARGV[0] == 'tcp') {
	/* HTTP to port 80 of a host that keeps connections open: one short
	 * question every 2 s. ICMP does not go through the flow offload, a TCP
	 * connection does - after its first packets */
	let sk = socket.create(socket.AF_INET, socket.SOCK_STREAM), t0 = mono(), n = 0, secs = min(max(N, 5), 60);
	if (!sk) out({ res: 'failed' });
	try { sk.setopt(socket.SOL_SOCKET, socket.SO_SNDTIMEO, { tv_sec: 5, tv_usec: 0 }); sk.setopt(socket.SOL_SOCKET, socket.SO_RCVTIMEO, { tv_sec: 6, tv_usec: 0 }); } catch (e) {}
	if (!sk.connect({ family: socket.AF_INET, address: HOST, port: int(ARGV[3] ?? 80) })) out({ res: 'noconn' });
	while (mono() - t0 < secs) {
		if (sk.send(`HEAD / HTTP/1.1\r\nHost: ${HOST}\r\nUser-Agent: isp-tester\r\nConnection: keep-alive\r\n\r\n`) == null) out({ res: n ? 'closed' : 'noconn', n, s: int(mono() - t0) });
		let d = sk.recv(4096);
		/* '' = the server closed it (it may), null = nothing came in 6 s */
		if (d == '') {
			if (mono() - t0 >= 15) out({ res: 'ok', n, s: int(mono() - t0) });
			out({ res: 'closed', n, s: int(mono() - t0) });
		}
		if (d == null) out({ res: n ? 'stall' : 'noconn', n, s: int(mono() - t0) });
		n++;
		sleep(2000);
	}
	out({ res: 'ok', n, s: int(mono() - t0) });
}
if (ARGV[0] == 'web') {
	/* a page made for this question: anything but its one word is a login page */
	const NAME = 'detectportal.firefox.com';
	let conn = (to, port, text) => {
		let sk = socket.create(socket.AF_INET, socket.SOCK_STREAM), d = null, ok;
		if (!sk) return null;
		try { sk.setopt(socket.SOL_SOCKET, socket.SO_SNDTIMEO, { tv_sec: 5, tv_usec: 0 }); sk.setopt(socket.SOL_SOCKET, socket.SO_RCVTIMEO, { tv_sec: 5, tv_usec: 0 }); } catch (e) {}
		ok = sk.connect({ family: socket.AF_INET, address: to, port });
		if (ok && text) { sk.send(text); d = sk.recv(4096); }
		sk.close();
		return ok ? (text ? (d ?? '') : true) : false;
	};
	let a = null;
	try { a = filter(socket.addrinfo(NAME, '80', { socktype: socket.SOCK_STREAM }) ?? [], (x) => x.addr?.family == socket.AF_INET)[0]?.addr?.address; } catch (e) {}
	let page = a ? conn(a, 80, `GET /success.txt HTTP/1.1\r\nHost: ${NAME}\r\nConnection: close\r\n\r\n`) : null;
	out({ name: a != null, ip: conn(HOST, 80) || conn(HOST, 443) || conn(HOST, 53), web: page == null ? null : index(page, 'success') >= 0, portal: type(page) == 'string' && page != '' && index(page, 'success') < 0 });
}
exit(2);
