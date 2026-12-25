'use strict';

/* luci-app-isp-tester: part of the collector (see ../collector.uc) */

import * as fs from 'fs';
import { SYSNET, ROUTE, PROC, RRDTOOL, BRIDGE, TIMEOUT, ETHTOOL, STAT_KEYS, mono, num, valid_host, valid_group, mc_ignored, round } from './common.uc';
import { sfp_parse, cd_parse_val } from './parsers.uc';

function rd(dev, f) {
	let v = fs.readfile(`${SYSNET}/${dev}/${f}`);
	return (v == null) ? null : trim(v);
}

function read_dev(dev) {
	if (!fs.stat(`${SYSNET}/${dev}`))
		return null;

	let s = {};
	for (let k in STAT_KEYS)
		s[k] = num(rd(dev, `statistics/${k}`), 0);

	s.operstate = rd(dev, 'operstate') ?? 'unknown';
	s.carrier = rd(dev, 'carrier') == '1';
	s.carrier_changes = num(rd(dev, 'carrier_changes'), 0);
	s.speed = num(rd(dev, 'speed'), -1);
	s.duplex = rd(dev, 'duplex');
	s.up = s.carrier && (s.operstate == 'up' || s.operstate == 'unknown');
	return s;
}

/* the byte order of this router: byte 5 of any program's ELF header */
let endian = null;
function big_endian() {
	if (endian == null) {
		let e = getenv('ISP_TESTER_ENDIAN');
		if (!e) {
			let f = fs.open('/proc/self/exe', 'r'), h = f ? f.read(6) : null;
			f?.close();
			e = (ord(h ?? '', 5) == 2) ? 'big' : 'little';
		}
		endian = e;
	}
	return endian == 'big';
}

function default_gateway(dev) {
	let data = fs.readfile(ROUTE);
	if (!data) return null;

	for (let line in split(data, '\n')) {
		let f = split(trim(line), /\s+/);
		if (length(f) < 4 || f[1] != '00000000' || f[0] == 'Iface') continue;
		if (length(f) >= 8 && f[7] != '00000000') continue;     /* not a default route */
		if (dev && f[0] != dev) continue;
		let g = hex(f[2]);
		if (!g) continue;
		/* the address as the CPU's word: its bytes in memory order. (Taken as
		 * little-endian on every router: the gateway 192.0.2.1 was
		 * "1.2.0.192" on the big-endian ones - ath79, octeon - and no ping
		 * target was ever "the gateway") */
		if (big_endian()) return sprintf('%d.%d.%d.%d', (g >> 24) & 255, (g >> 16) & 255, (g >> 8) & 255, g & 255);
		return sprintf('%d.%d.%d.%d', g & 255, (g >> 8) & 255, (g >> 16) & 255, (g >> 24) & 255);
	}
	return null;
}

/* all addresses of this router { address: true }, as the kernel has them (IPv6
 * in the form of iptoarr / arrtoip); a file that is not there gives none */
function local_addrs() {
	let out = {}, a = null;
	for (let l in split(fs.readfile(`${PROC}/net/fib_trie`) ?? '', '\n')) {
		let m = match(l, /\|-- ([0-9.]+)$/);
		if (m) a = m[1];
		else if (a && match(l, /\/32 host LOCAL/)) out[a] = true;
	}
	for (let l in split(fs.readfile(`${PROC}/net/if_inet6`) ?? '', '\n')) {
		if (!match(l, /^[0-9a-f]{32} /)) continue;
		let g = [];
		for (let i = 0; i < 32; i += 4) push(g, substr(l, i, 4));
		let ip = iptoarr(join(':', g));
		if (ip) out[arrtoip(ip)] = true;
	}
	return out;
}

function sfp_read(dev) {
	let f = fs.popen(`${TIMEOUT ? TIMEOUT + ' 5 ' : ''}${ETHTOOL} -m ${dev} 2>&1`, 'r');
	if (!f) return { err: 'run' };
	let out = f.read('all') ?? '';
	f.close();
	let r = sfp_parse(out);
	if (!r.has_rx) {
		/* "Cannot get module EEPROM information: Operation not supported" - no module, or none with diagnostics */
		let first = trim(split(out, '\n')[0] ?? '');
		return { err: (first != '' && !match(first, /^Identifier/)) ? substr(first, 0, 80) : 'no_diag' };
	}
	return r;
}

/* ident -> { t: time of its last update (LISTVAL), v: value } */
let cd_cache = {};

function cd_unixsock(path) {
	let socket;
	try { socket = require('socket'); } catch (e) { return { error: 'no_socket_module' }; }

	let sk = socket.create(socket.AF_UNIX, socket.SOCK_STREAM);
	if (!sk) return { error: 'socket' };
	try { sk.setopt(socket.SOL_SOCKET, socket.SO_RCVTIMEO, { tv_sec: 2, tv_usec: 0 }); } catch (e) {}
	if (!sk.connect({ family: socket.AF_UNIX, path })) {
		sk.close();
		return { error: 'connect' };
	}

	let buf = '', broken = false;
	/* one command, answer: "<n> <text>\n" followed by n lines. An answer cut
	 * short (the 2 s receive timeout) is null, and nothing more is asked on
	 * this connection: the rest of that answer would still arrive and be read
	 * as the answer to the next command - its first line taken for the
	 * count, every later value read from the wrong lines */
	let query = (cmd) => {
		if (broken) return null;
		sk.send(cmd + '\n');
		let lines = null, need = null;
		/* ended by time, not by the number of reads: collectd writes every line
		 * on its own, so on a router with a few hundred values the list came in
		 * more than 200 pieces - "cut short" on every tick */
		for (let end = mono() + 5; mono() < end; ) {
			let nl = index(buf, '\n');
			while (nl >= 0) {
				let line = substr(buf, 0, nl);
				buf = substr(buf, nl + 1);
				if (lines == null) {
					need = +split(line, ' ')[0];
					lines = [];
					if (!(need > 0)) return [];
				}
				else push(lines, line);
				if (length(lines) >= need) return lines;
				nl = index(buf, '\n');
			}
			let chunk = sk.recv(4096);
			if (chunk == null || chunk == '') break;
			buf += chunk;
		}
		broken = true;
		return null;
	};

	let list = query('LISTVAL');
	if (list == null) {
		sk.close();
		return { error: 'read' };
	}
	let out = {}, cache = {};
	for (let line in list) {
		/* "<time> <host>/ping/ping_droprate-1.1.1.1" */
		let m = match(line, /^([0-9.]+) [^\/]+\/ping\/(ping|ping_droprate|ping_stddev)-(.+)$/);
		if (!m) continue;
		let ident = substr(line, index(line, ' ') + 1);
		/* LISTVAL gives the time of the last update: a value that did not
		 * change since the previous tick (collectd's interval is usually
		 * longer than ours) is not asked for again */
		let c = cd_cache[ident], val;
		if (c && c.t == m[1]) val = c.v;
		else {
			val = null;
			for (let r in (query(`GETVAL "${ident}"`) ?? [])) {
				let v = match(r, /^value=(.*)$/);
				if (v) val = cd_parse_val(v[1]);
			}
		}
		/* a failed read is asked again next time */
		if (val != null) cache[ident] = { t: m[1], v: val };
		let h = out[m[3]] ??= { ts: 0 };
		h[m[2]] = val;
		if (+m[1] > h.ts) h.ts = int(+m[1]);
	}
	sk.close();
	cd_cache = cache;
	/* the connection broke on the way: a host without its loss is no "0 %
	 * lost" - that reading was then never looked at again (same time stamp) */
	if (broken)
		for (let h in keys(out)) if (out[h].ping_droprate == null) delete out[h];
	return { hosts: out };
}

function rrd_last(file) {
	let f = fs.popen(`${RRDTOOL} lastupdate '${file}' 2>/dev/null`, 'r');
	if (!f) return null;
	let out = f.read('all');
	f.close();
	let m = match(out ?? '', /([0-9]+): *([^ \n]+)[ \n]*$/);
	return m ? { ts: +m[1], v: cd_parse_val(m[2]) } : null;
}

/* file -> { mtime, r }: rrdtool is started only for files written since the
 * last tick (collectd's rrdtool plugin writes every CacheTimeout s, a tick is
 * 10 s: most ticks needed no rrdtool at all, up to 3 per host before) */
let rrd_cache = {};
const RRD_GONE = 3600;

function cd_rrd(dir) {
	if (!RRDTOOL) return { error: 'no_rrdtool' };
	/* seen: when each value of `out` was written. A router that was renamed
	 * has a folder under each name: whichever came last in the listing won,
	 * and with the old one the ping stood still at its last value for good */
	let out = {}, cache = {}, seen = {};
	for (let host in (fs.lsdir(dir) ?? [])) {
		if (!valid_host(host)) continue;     /* the path goes into a shell command */
		let pdir = `${dir}/${host}/ping`;
		for (let f in (fs.lsdir(pdir) ?? [])) {
			let m = match(f, /^(ping|ping_droprate|ping_stddev)-(.+)\.rrd$/);
			if (!m || !match(m[2], /^[A-Za-z0-9.:_-]+$/)) continue;
			let file = `${pdir}/${f}`, mt = fs.stat(file)?.mtime, c = rrd_cache[file];
			let r = (c && mt != null && c.mtime == mt) ? c.r : rrd_last(file);
			if (!r) continue;
			cache[file] = { mtime: mt, r };
			if (seen[f] != null && seen[f] >= r.ts) continue;
			seen[f] = r.ts;
			let h = out[m[2]] ??= { ts: 0 };
			h[m[1]] = r.v;
			if (r.ts > h.ts) h.ts = r.ts;
		}
	}
	rrd_cache = cache;
	/* the files of a host taken out of the ping settings stay for good: such a
	 * target was "no data" for ever, hid "no ping configured" and kept the
	 * router's start period open. Not written for an hour (collectd
	 * writes every few minutes at most): gone */
	let t = time();
	for (let h in keys(out)) if (t - out[h].ts > RRD_GONE) delete out[h];
	return { hosts: out };
}

function pid_usage(pid, children) {
	let st = fs.readfile(`${PROC}/${pid}/stat`);
	if (!st) return null;
	let f = split(trim(substr(st, rindex(st, ')') + 2)), ' ');
	let ticks = int(f[11]) + int(f[12]) + (children ? int(f[13]) + int(f[14]) : 0);
	let rss = null;
	for (let l in split(fs.readfile(`${PROC}/${pid}/status`) ?? '', '\n')) {
		let m = match(l, /^VmRSS:\s+([0-9]+) kB/);
		if (m) { rss = int(m[1]); break; }
	}
	return { ticks, rss, m: mono() };
}

/* bridge multicast database: which group goes to which port */
function bridge_mdb(br) {
	if (!BRIDGE) return null;
	/* -s: with each entry's timer (s until it expires unless a report comes) */
	let f = fs.popen(`${BRIDGE} -j -s mdb show dev ${br} 2>/dev/null`, 'r');
	if (!f) return null;
	let out = f.read('all');
	f.close();
	let j;
	/* (nothing at all: bridge failed. An empty table is "[]" - "no channel
	 * joined" was taken for a decoder switched off) */
	try { j = json(out || 'null'); } catch (e) { return null; }
	if (type(j) != 'array') return null;

	let list = [];
	for (let blk in j)
		for (let e in (blk?.mdb ?? [])) {
			/* (IPv4 groups only: IPv6 ones (ff3x::, ff1x::) and layer 2 entries of
			 * the home network are no TV channel, and were counted as joined ones) */
			if (!valid_group(e?.grp) || mc_ignored(e.grp)) continue;
			let tm = num(trim(`${e.timer ?? ''}`), null);
			push(list, { grp: e.grp, port: e.port, state: e.state, vid: e.vid, ...(tm != null ? { timer: tm } : {}) });
		}
	return list;
}

function read_cpus() {
	let data = fs.readfile(`${PROC}/stat`);
	if (!data) return null;
	let out = {};
	for (let line in split(data, '\n')) {
		if (substr(line, 0, 3) != 'cpu') continue;
		let f = split(trim(line), /\s+/);
		let v = map(slice(f, 1, 9), (x) => num(x, 0));
		let total = 0;
		for (let x in v) total += x;
		/* user nice system idle iowait irq softirq steal */
		out[f[0]] = { total, idle: (v[3] ?? 0) + (v[4] ?? 0), sirq: v[6] ?? 0 };
	}
	return out;
}

function meminfo() {
	let data = fs.readfile(`${PROC}/meminfo`);
	if (!data) return null;
	let m = {};
	for (let line in split(data, '\n')) {
		let r = match(line, /^(\w+):\s+(\d+)/);
		if (r) m[r[1]] = +r[2];
	}
	let avail = m.MemAvailable ?? ((m.MemFree ?? 0) + (m.Cached ?? 0) + (m.Buffers ?? 0));
	return m.MemTotal ? { total: m.MemTotal, avail, pct: round(avail * 100.0 / m.MemTotal, 0) } : null;
}

function dnsmasq_pids() {
	let out = [];
	for (let pid in (fs.lsdir(PROC) ?? []))
		if (match(pid, /^[0-9]+$/) && trim(fs.readfile(`${PROC}/${pid}/comm`) ?? '') == 'dnsmasq') push(out, int(pid));
	return out;
}

function base(path) {
	let p = split(path ?? '', '/');
	return p[length(p) - 1] || null;
}

/* the port the ISP is on: not a switch (DSA) port, not wireless */
function is_uplink(p) {
	return rd(p, 'ifindex') == rd(p, 'iflink') &&
		!fs.stat(`${SYSNET}/${p}/wireless`) && !fs.stat(`${SYSNET}/${p}/phy80211`);
}

function bridge_json(args) {
	let f = fs.popen(`${BRIDGE} -j ${args} 2>/dev/null`, 'r');
	if (!f) return null;
	let out = f.read('all');
	f.close();
	let j;
	try { j = json(out || 'null'); } catch (e) { return null; }
	return (type(j) == 'array') ? j : null;
}

/* a port of a switch chip (DSA): its parent switch id, or a link to another
 * interface (the CPU's conduit port) */
function is_switch_port(dev) {
	if (rd(dev, 'phys_switch_id')) return true;
	let i = rd(dev, 'ifindex'), l = rd(dev, 'iflink');
	return i != null && l != null && i != l && !fs.stat(`${SYSNET}/${dev}/bridge`) && !fs.stat(`${SYSNET}/${dev}/wireless`);
}

/* what this router runs: { o: OpenWrt, k: kernel, p: this package } (a result of
 * the TV tests says with what it was measured) */
function versions() {
	let o = match(fs.readfile('/etc/openwrt_release') ?? '', /DISTRIB_RELEASE='([^']+)'/);
	let name = 'luci-app-isp-tester', p = null;
	/* opkg (24.10) keeps one control file per package, apk (25.x) one database */
	let c = match(fs.readfile(`/usr/lib/opkg/info/${name}.control`) ?? '', /(^|\n)Version: ([^\n]+)/);
	if (c) p = c[2];
	else {
		let db = fs.readfile('/lib/apk/db/installed') ?? '', i = index(db, `\nP:${name}\n`);
		let v = (i >= 0) ? match(substr(db, i, 400), /\nV:([^\n]+)/) : null;
		if (v) p = v[1];
	}
	return { o: o ? o[1] : null, k: trim(fs.readfile(`${PROC}/sys/kernel/osrelease`) ?? '') || null, p };
}

export { versions, is_switch_port, rd, read_dev, big_endian, default_gateway, local_addrs, sfp_read, cd_unixsock, rrd_last, cd_rrd, pid_usage, bridge_mdb, read_cpus, meminfo, dnsmasq_pids, base, is_uplink, bridge_json };
