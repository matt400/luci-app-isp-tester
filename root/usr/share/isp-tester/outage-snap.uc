#!/usr/bin/ucode
'use strict';

/*
 * luci-app-isp-tester: a picture of the router at the moment of an outage
 * (round 32, A5). A process of its own, started by the collector:
 *   outage-snap.uc SPEC.json OUT
 * SPEC: { why, port, dev (WAN's L3), br, gw, hosts: [ two targets ], lan }
 * It only reads, except for a few pings. Every command ends after CMD_MS,
 * counters are read twice, GAP_S apart. The text is masked (lib/mask.uc)
 * before it touches a file and cut at MAX bytes: what matters most comes first.
 */

import * as fs from 'fs';
import { VARDIR, SYSNET, PROC, NFT, BRIDGE, ETHTOOL, IPCMD, LOGREAD, num, valid_dev, valid_ip, write_atomic } from './lib/common.uc';
import { versions } from './lib/sysinfo.uc';
import { mask_new, mask_text } from './lib/mask.uc';

const CMD_MS = 5000, GAP_S = 10, MAX = 20000, PART = 2600;
const TMP = `${VARDIR}/snap.${split(fs.readfile('/proc/self/stat') ?? '0', ' ')[0]}`;

let S;
try { S = json(fs.readfile(ARGV[0] ?? '') || 'null'); } catch (e) { S = null; }
if (type(S) != 'object' || !ARGV[1]) exit(2);
for (let k in [ 'port', 'dev', 'br' ]) if (!valid_dev(S[k])) S[k] = null;
if (!valid_ip(S.gw)) S.gw = null;
S.hosts = filter(S.hosts ?? [], valid_ip);

let out = [], M = mask_new();
function part(name, text) {
	text = trim(text ?? '');
	if (text == '') text = '(no data)';
	if (length(text) > PART) text = substr(text, 0, PART) + '\n[cut]';
	push(out, `== ${name}\n${mask_text(M, text)}\n`);
}
/* (system() ends the command itself after the time) */
function cmd(line) {
	system(`${line} >${TMP} 2>&1`, CMD_MS);
	let t = fs.readfile(TMP);
	fs.unlink(TMP);
	return t;
}
function tail(t, n) { let l = split(rtrim(t ?? '', '\n'), '\n'); return join('\n', slice(l, -n)); }
function pick(t, re) { return join('\n', filter(split(t ?? '', '\n'), (l) => match(l, re))); }

function counters() {
	let o = {};
	for (let d in (fs.lsdir(SYSNET) ?? [])) {
		if (!valid_dev(d) || (d != S.dev && !fs.stat(`${SYSNET}/${d}/device`))) continue;
		for (let k in [ 'rx_packets', 'rx_bytes', 'rx_errors', 'rx_dropped', 'tx_packets', 'tx_errors', 'tx_dropped' ])
			o[`${d} ${k}`] = num(trim(fs.readfile(`${SYSNET}/${d}/statistics/${k}`) ?? ''), null);
	}
	if (ETHTOOL && S.port) for (let l in split(cmd(`${ETHTOOL} -S ${S.port}`) ?? '', '\n')) {
		let m = match(l, /^\s*([A-Za-z0-9_.-]+):\s*([0-9]+)$/);
		if (m && !match(m[1], /queue|PktSz|xdp/)) o[`${S.port}: ${m[1]}`] = +m[2];
	}
	for (let l in split(fs.readfile(`${PROC}/interrupts`) ?? '', '\n')) {
		let f = split(trim(l), /\s+/), sum = 0, i = 1;
		if (!match(f[0] ?? '', /:$/)) continue;
		for (; i < length(f) && match(f[i], /^[0-9]+$/); i++) sum += int(f[i]);
		if (match(l, /eth|mtk|switch|mt75/)) o[`irq ${f[0]} ${join(' ', slice(f, i))}`] = sum;
	}
	let sn = [ 0, 0, 0 ];
	for (let l in split(trim(fs.readfile(`${PROC}/net/softnet_stat`) ?? ''), '\n')) {
		let f = split(l, ' ');
		for (let i = 0; i < 3; i++) sn[i] += hex(f[i] ?? '0') || 0;
	}
	o['softnet processed'] = sn[0]; o['softnet dropped'] = sn[1]; o['softnet time_squeeze'] = sn[2];
	return o;
}

/* the state (R running, S sleeping, D stuck) of the threads that take the
 * frames in, when the driver has them */
function napi() {
	let l = [];
	for (let p in (fs.lsdir(PROC) ?? [])) {
		if (!match(p, /^[0-9]+$/)) continue;
		let c = trim(fs.readfile(`${PROC}/${p}/comm`) ?? '');
		if (!match(c, /^(napi\/|ksoftirqd)/)) continue;
		let st = fs.readfile(`${PROC}/${p}/stat`) ?? '';
		push(l, `${c} ${substr(st, rindex(st, ')') + 2, 1)}`);
	}
	return join('\n', l);
}

let v = versions(), a = counters(), t0 = time();
part('router', `${trim(fs.readfile(`${PROC}/version`) ?? '')}\nOpenWrt ${v.o ?? '?'}, tester ${v.p ?? '?'}, up ${split(fs.readfile(`${PROC}/uptime`) ?? '', ' ')[0]} s\n` +
	pick(fs.readfile(`${PROC}/meminfo`), /^Mem(Total|Available)/) + `\nload ${trim(fs.readfile(`${PROC}/loadavg`) ?? '')}\n` +
	pick(cmd('uci -q show firewall'), /flow_offloading/));
part('ping', join('\n', map([ S.gw, ...S.hosts ], (h) => h ? `${h}: ${pick(cmd(`ping -c 3 -W 1 ${h}`), /transmitted|round-trip/)}` : '')));
part('gateway in ARP', S.gw && IPCMD ? cmd(`${IPCMD} -s neigh show ${S.gw}`) : null);
part('routes', IPCMD ? cmd(`${IPCMD} -4 route`) : null);
part('WAN (netifd)', S.iface && match(S.iface, /^[A-Za-z0-9_]+$/) ? cmd(`ubus call network.interface.${S.iface} status`) : null);
if (S.br) {
	part('bridge: VLANs of the port', BRIDGE && S.port ? cmd(`${BRIDGE} -d vlan show dev ${S.port}`) : null);
	part('bridge: state of the ports', BRIDGE ? cmd(`${BRIDGE} link`) : null);
	part('bridge: where the gateway is', (() => {
		let arp = split(trim(pick(fs.readfile(`${PROC}/net/arp`), /^[0-9]/)), '\n'), mac = null;
		for (let l in arp) { let f = split(trim(l), /\s+/); if (f[0] == S.gw) mac = f[3]; }
		return mac && BRIDGE && match(mac, /^[0-9a-f:]{17}$/) ? pick(cmd(`${BRIDGE} -s fdb show br ${S.br}`), regexp(`^${mac}`)) : null;
	})());
}
if (NFT) {
	let fw = cmd(`${NFT} list table inet fw4`);
	part('firewall', match(fw ?? '', /No such file/) ? 'NO table inet fw4' : `table inet fw4 is there; NAT rule: ${match(fw ?? '', /masquerade|snat/) ? 'yes' : 'NO'}`);
	part('filter of the tester', cmd(`${NFT} list table bridge isp_tester`));
}
{
	let n = trim(fs.readfile(`${PROC}/sys/net/netfilter/nf_conntrack_count`) ?? '?'), m = trim(fs.readfile(`${PROC}/sys/net/netfilter/nf_conntrack_max`) ?? '?');
	let ct = (num(n, 99999) <= 4000) ? fs.readfile(`${PROC}/net/nf_conntrack`) : null, off = null, un = null;
	if (ct != null) { off = 0; un = 0; for (let l in split(ct, '\n')) { if (index(l, 'OFFLOAD]') >= 0) off++; if (index(l, '[UNREPLIED]') >= 0) un++; } }
	part('connections', `${n} of ${m}, offloaded ${off ?? '?'}, without an answer ${un ?? '?'}`);
}
part('NAPI threads', napi());
let left = GAP_S - (time() - t0);
if (left > 0) sleep(left * 1000);
{
	let b = counters(), l = [];
	for (let k, x in b) if (x != null && a[k] != null && (x != a[k] || match(k, /drop|err|crc|fcs|irq|softnet/i))) push(l, `${k}: ${x} (+${x - a[k]})`);
	part(`counters (+ in ${time() - t0} s)`, join('\n', l));
}
part('kernel', tail(cmd('dmesg'), 30));
part('DHCP / netifd', tail(pick(LOGREAD ? cmd(LOGREAD) : null, /udhcpc|netifd|pppd|firewall/), 30));

let text = `${S.why ?? ''} ${localtime() ? sprintf('%04d-%02d-%02d %02d:%02d:%02d', localtime().year, localtime().mon, localtime().mday, localtime().hour, localtime().min, localtime().sec) : ''}\n`;
for (let p in out) {
	if (length(text) + length(p) > MAX) { text += '[the rest is cut]\n'; break; }
	text += p;
}
write_atomic(ARGV[1], text);
