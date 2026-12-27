'use strict';

/*
 * luci-app-isp-tester: is the router itself in order (round 32, B3)? Looked at
 * only while something is wrong, every LOOK_S s at most: the bridge, the
 * routes, the firewall, the network chip. Reads only. Every answer is true,
 * false or null = cannot be told here; null is never "fine".
 */

import * as fs from 'fs';
import { SYSNET, PROC, ROUTE, NFT, IPCMD, ETHTOOL, TIMEOUT, find_bin, now, mono, num, valid_dev, cmd_read } from './common.uc';
import { rd, bridge_json, big_endian } from './sysinfo.uc';
import { vlan_ports, hashed } from './uplink.uc';

const LOOK_S = 60;
const FW4 = find_bin('ISP_TESTER_FW4', [ '/sbin/fw4' ]);

let ns = { m: null, r: {}, hw: null, good: {} };

function mac_of(ip, dev) {
	for (let l in split(fs.readfile(`${PROC}/net/arp`) ?? '', '\n')) {
		let f = split(trim(l), /[ \t]+/);
		if (f[0] == ip && (dev == null || f[5] == dev)) return (f[2] == '0x0' || f[3] == '00:00:00:00:00:00') ? '' : lc(f[3]);
	}
	return null;
}

/* the kernel asks the gateway again on its own as long as somebody sends to
 * it: an entry without an address is a question nobody answered */
function gw_arp(ip, dev) {
	if (!ip) return null;
	let m = mac_of(ip, dev);
	return m == null ? null : m != '';
}

/* where the gateway's and this router's own MAC are seen in the bridge */
function fdb_look(br, uplink, gw_mac, own_mac) {
	let o = { gw_lan: null, mac_dup: null };
	if (!br || !uplink) return o;
	let j = bridge_json(`fdb show br ${br}`);
	if (j == null) return o;
	if (gw_mac) o.gw_lan = false;
	if (own_mac) o.mac_dup = false;
	for (let e in j) {
		if (!e?.mac || e.state == 'permanent' || e.ifname == uplink || e.ifname == br) continue;
		if (gw_mac && lc(e.mac) == gw_mac) o.gw_lan = true;
		if (own_mac && lc(e.mac) == own_mac) o.mac_dup = true;
	}
	return o;
}

/* routes of the WAN device to a network none of its addresses is in: left
 * behind by the lease before */
function stale_route(dev, ip) {
	if (!dev || !ip) return null;
	let data = fs.readfile(ROUTE), w = map(split(ip, '.'), (x) => int(x));
	if (data == null || length(w) != 4) return null;
	let be = big_endian(), word = (h) => {
		let g = hex(h);
		return be ? g : ((g & 255) << 24) | ((g >> 8 & 255) << 16) | ((g >> 16 & 255) << 8) | (g >> 24 & 255);
	};
	let me = (w[0] << 24) | (w[1] << 16) | (w[2] << 8) | w[3], nets = 0, fits = 0;
	for (let l in split(data, '\n')) {
		let f = split(trim(l), /\s+/);
		if (length(f) < 8 || f[0] != dev || f[2] != '00000000') continue;
		let net = word(f[1]), mask = word(f[7]);
		/* a host route to the gateway belongs there */
		if (mask == 0 || mask == 0xffffffff) continue;
		nets++;
		if ((me & mask) == net) fits++;
	}
	return nets ? nets > fits : null;
}

/* the table fw4 and its NAT rule; null when there is no fw4 here at all */
function fw_look() {
	let o = { fw: null, nat: null };
	if (!NFT || !FW4) return o;
	let t = cmd_read(`${NFT} list table inet fw4 2>&1`);
	if (t == null) return o;
	if (match(t, /No such file/)) { o.fw = false; o.nat = false; return o; }
	if (!match(t, /table inet fw4/)) return o;
	o.fw = true;
	o.nat = match(t, /masquerade|snat (ip )?to/) != null;
	return o;
}

/* a filter of the tester itself that was left behind and drops */
function filter_look(busy) {
	if (!NFT) return null;
	let t = cmd_read(`${NFT} list tables bridge 2>/dev/null`);
	if (t == null) return null;
	/* (isp_tester_t...: the TV test, isp_tester_fault: a simulated fault. While one
	 * of them runs they belong there) */
	return !busy && match(t, /isp_tester_(t[0-9]+|f)/) != null;
}

/* the network chip: CPU ports that receive nothing at all while their
 * interrupts stand still and frames still go out. Two looks are needed */
function chip_read() {
	let o = { rx: null, tx: null, irq: null, n: 0 };
	for (let d in (fs.lsdir(SYSNET) ?? [])) {
		if (!valid_dev(d) || !fs.stat(`${SYSNET}/${d}/device`) || fs.stat(`${SYSNET}/${d}/phy80211`)) continue;
		/* a switch port hangs behind the CPU's port */
		if (rd(d, 'phys_switch_id') || rd(d, 'ifindex') != rd(d, 'iflink')) continue;
		if (rd(d, 'carrier') != '1') continue;
		o.n++;
		o.rx = (o.rx ?? 0) + num(rd(d, 'statistics/rx_packets'), 0);
		o.tx = (o.tx ?? 0) + num(rd(d, 'statistics/tx_packets'), 0);
	}
	for (let l in split(fs.readfile(`${PROC}/interrupts`) ?? '', '\n')) {
		if (!match(l, /ethernet|[^a-z]eth[0-9]*([^a-z]|$)|mtk_eth/)) continue;
		let sum = 0;
		for (let x in slice(split(trim(l), /\s+/), 1)) { if (!match(x, /^[0-9]+$/)) break; sum += int(x); }
		o.irq = (o.irq ?? 0) + sum;
	}
	return o;
}
function chip_look() {
	let a = ns.hw, b = chip_read();
	ns.hw = b;
	if (!a || !b.n || a.n != b.n || b.irq == null || a.irq == null) return null;
	/* nothing went out either: nothing to compare with */
	if (!(b.tx > a.tx + 5)) return b.rx > a.rx ? false : null;
	return b.rx == a.rx && b.irq == a.irq;
}

/* o: port, br, vid, dev (L3), ip, gw, busy (a test of the tester runs) */
function state_look(o) {
	let m = mono();
	if (ns.m != null && m - ns.m < LOOK_S) { ns.r.gw_arp = gw_arp(o.gw, o.dev); return ns.r; }
	ns.m = m;
	let r = { gw_arp: gw_arp(o.gw, o.dev), stale_route: stale_route(o.dev, o.ip), cpu_rx_dead: chip_look(), filter_blocks: filter_look(o.busy), ...fw_look() };
	let gm = o.gw ? mac_of(o.gw, o.dev) : null;
	if (gm) ns.gw_mac = gm;
	let om = o.port ? lc(rd(o.dev, 'address') ?? '') : null;
	r = { ...r, ...fdb_look(o.br, o.port, ns.gw_mac, om || null) };
	if (o.br && o.port && o.vid != null) {
		let p = vlan_ports(o.br, o.vid);
		r.vlan_there = p ? index(p, o.port) >= 0 : null;
	}
	/* 3 = forwarding (BR_STATE_FORWARDING) */
	let st = o.port ? num(rd(o.port, 'brport/state'), null) : null;
	r.stp_block = st != null ? (st == 1 || st == 2 || st == 4) : null;
	r.port_ok = (r.vlan_there === false || r.stp_block === true) ? false : (r.vlan_there === true && r.stp_block === false) ? true : null;
	ns.r = r;
	return r;
}
function state_reset() { ns.m = null; ns.hw = null; ns.r = {}; }

/* what the port's partner says of itself: the speeds it offers */
function partner(dev) {
	if (!ETHTOOL || !valid_dev(dev)) return null;
	let t = cmd_read(`${TIMEOUT ? TIMEOUT + ' 5 ' : ''}${ETHTOOL} ${dev} 2>/dev/null`);
	let i = index(t ?? '', 'Link partner advertised link modes:');
	if (i < 0) return null;
	let out = [];
	for (let l in split(substr(t, i + 35), '\n')) {
		for (let w in split(trim(l), /\s+/)) if (match(w, /^[0-9]+base/)) push(out, w);
		if (match(l, /:/)) break;
	}
	return length(out) ? join(',', sort(out)) : null;
}

/* what can be compared before and after an outage, as tokens (A3) */
function fingerprint(o) {
	let r = {}, gm = o.gw ? mac_of(o.gw, o.dev) : null;
	if (gm) r.gw_mac = hashed(gm);
	if (o.dhcp) r.dhcp = hashed(o.dhcp);
	if (o.igmp) r.igmp = hashed(o.igmp);
	if (o.ctl) r.lldp = o.ctl;
	if (o.ip) r.ip = hashed(o.ip);
	let lp = partner(o.port);
	if (lp) r.lp = lp;
	if (o.ttl != null) r.ttl = o.ttl;
	if (o.hops != null) r.hops = o.hops;
	return r;
}
/* only what is known on both sides */
function changed(a, b) {
	return filter(keys(a ?? {}), (k) => b?.[k] != null && a[k] != b[k]);
}

export { state_look, state_reset, stale_route, fw_look, chip_look, chip_read, fdb_look, gw_arp, mac_of, partner, fingerprint, changed, ns };
