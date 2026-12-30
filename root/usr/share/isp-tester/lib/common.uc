'use strict';

/* luci-app-isp-tester: part of the collector (see ../collector.uc) */

import * as fs from 'fs';

const RUNDIR = getenv('ISP_TESTER_RUNDIR') || '/tmp/isp-tester';

/* testing with a JSON config: no ubus unless ISP_TESTER_UBUS is set */
const NO_UBUS = !!getenv('ISP_TESTER_CONFIG') && !getenv('ISP_TESTER_UBUS');

const VARDIR = getenv('ISP_TESTER_VARDIR') || '/var/run/isp-tester';

const SYSNET = getenv('ISP_TESTER_SYSNET') || '/sys/class/net';

const ROUTE = getenv('ISP_TESTER_ROUTE') || '/proc/net/route';

const PROC = getenv('ISP_TESTER_PROC') || '/proc';

function find_bin(env, names) {
	let e = getenv(env);
	if (e) return e;
	for (let n in names)
		if (fs.stat(n)) return n;
	return null;
}

const FETCH = find_bin('ISP_TESTER_FETCH', [ '/bin/uclient-fetch', '/usr/bin/uclient-fetch', '/usr/bin/wget', '/bin/wget' ]);

const LOGREAD = find_bin('ISP_TESTER_LOGREAD', [ '/sbin/logread', '/usr/sbin/logread' ]);

const RRDTOOL = find_bin('ISP_TESTER_RRDTOOL', [ '/usr/bin/rrdtool' ]);

const BRIDGE = find_bin('ISP_TESTER_BRIDGE', [ '/usr/sbin/bridge', '/sbin/bridge' ]);

/* the IGMP querier of the IPTV VLAN (querier.uc): ip for the bridge's own
 * multicast options, nft for the filter of the ISP's queries */
const IPCMD = find_bin('ISP_TESTER_IP', [ '/sbin/ip', '/usr/sbin/ip', '/usr/bin/ip' ]);

const NFT = find_bin('ISP_TESTER_NFT', [ '/usr/sbin/nft', '/sbin/nft' ]);

const PROXIES = [ 'igmpproxy', 'mcproxy', 'omcproxy', 'improxy' ];

/* picture quality and channel names: the helper of package isp-tester-tsmon */
const TSMON = find_bin('ISP_TESTER_TSMON', [ '/usr/sbin/isp-tester-tsmon' ]);

/* snapshot of the path at a loss: mtr when installed, else busybox traceroute */
const MTR = find_bin('ISP_TESTER_MTR', [ '/usr/sbin/mtr', '/usr/bin/mtr' ]);

const TRACEROUTE = find_bin('ISP_TESTER_TRACEROUTE', [ '/usr/bin/traceroute', '/bin/traceroute', '/usr/sbin/traceroute' ]);

const TRACEROUTE6 = find_bin('ISP_TESTER_TRACEROUTE6', [ '/usr/bin/traceroute6', '/bin/traceroute6', '/usr/sbin/traceroute6' ]);

const TIMEOUT = find_bin('ISP_TESTER_TIMEOUT', [ '/usr/bin/timeout', '/bin/timeout' ]);

/* the SFP / ONT module's own measurements (ethtool -m), see wan.uc */
const ETHTOOL = find_bin('ISP_TESTER_ETHTOOL', [ '/usr/sbin/ethtool', '/sbin/ethtool', '/usr/bin/ethtool' ]);

const STAT_KEYS = [
	'rx_bytes', 'tx_bytes', 'rx_packets', 'tx_packets',
	'rx_errors', 'tx_errors', 'rx_dropped', 'tx_dropped',
	'rx_crc_errors', 'rx_frame_errors', 'rx_fifo_errors', 'rx_missed_errors',
	'multicast', 'collisions'
];

const LEVEL = { ok: 0, info: 0, warn: 1, err: 2, fail: 2 };

/* (ISPT_SKIP: s the unit tests have let pass, an outage of hours in a second) */
function now() { return time() + (global.ISPT_SKIP ?? 0); }

function mono() {
	let c = clock(true);
	return (c ? c[0] + c[1] / 1e9 : time()) + (global.ISPT_SKIP ?? 0);
}

function num(v, dflt) {
	let n = +v;
	return (v == null || v == '' || n != n) ? dflt : n;
}

function bool(v, dflt) {
	if (v == null || v == '') return dflt;
	return (v == '1' || v == 'on' || v == 'true' || v == 'yes' || v == 'enabled' || v === true || v === 1);
}

function aslist(v) {
	if (v == null) return [];
	return (type(v) == 'array') ? v : [ v ];
}

function valid_host(h) {
	return type(h) == 'string' && length(h) > 0 && length(h) < 254 && match(h, /^[A-Za-z0-9.:_-]+$/) != null;
}

function valid_dev(d) {
	return type(d) == 'string' && length(d) > 0 && length(d) < 32 && match(d, /^[A-Za-z0-9._@-]+$/) != null;
}

/* IPv4 multicast group (224-239.x.x.x), safe to put into a capture filter */
function valid_group(g) {
	let m = match(`${g ?? ''}`, /^(22[4-9]|23[0-9])\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$/);
	return !!m && +m[2] <= 255 && +m[3] <= 255 && +m[4] <= 255;
}

/* multicast groups that are no TV channel: link-local (224.0.0.x, IPv6
 * ff0X::), SSDP / UPnP (239.255.255.250, which decoders and TVs join on
 * their own, also in standby) and SLP (239.255.255.253). The bridge's
 * multicast table (VLAN mode) lists them like channels: a decoder put in
 * standby still "watched" one, so its switch-off was logged as a freeze, and
 * the current channel / channel change were wrong. */
function mc_ignored(g) {
	g = `${g ?? ''}`;
	return g == '' || match(g, /^(224\.0\.0\.|ff0[0-9a-f]:)/i) != null || g == '239.255.255.250' || g == '239.255.255.253';
}

/* plain IPv4 address (no names: nothing to resolve at boot) */
function valid_ip(a) {
	let m = match(`${a ?? ''}`, /^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$/);
	return !!m && +m[1] <= 255 && +m[2] <= 255 && +m[3] <= 255 && +m[4] <= 255;
}

function write_atomic(path, data) {
	let tmp = path + '.tmp';
	/* (the size too: the ucode of OpenWrt 24.10 does not say that the last part
	 * did not fit, and a cut or empty file took the place of the good one) */
	if (fs.writefile(tmp, data) == null || fs.stat(tmp)?.size != length(data)) {
		/* no room (RAM or the USB stick full): the part that was written would
		 * stay there and take the last free space from every later write */
		fs.unlink(tmp);
		return false;
	}
	return fs.rename(tmp, path);
}

/* what a shell command prints, null = it could not be read to its end.
 * uloop's SIGCHLD handler has no SA_RESTART: any child that ends while the
 * pipe is waited for interrupts the read, and ucode's read('all') takes that
 * for the end - `bridge` "said nothing" although it had not answered yet. So
 * the end is marked, and read on until the mark. (The status is that of the
 * mark: nobody here needs the command's.) */
const CMD_END = '::isp-tester-end::\n';
function cmd_read(cmd) {
	let p = fs.popen(`${cmd}\necho ${rtrim(CMD_END)}`, 'r');
	if (!p) return null;
	let out = '', n = length(CMD_END);
	/* (a shell that was killed leaves no mark: at a real end every read is
	 * empty at once) */
	for (let empty = 0; empty < 50 && substr(out, -n) != CMD_END;) {
		let s = p.read('all') ?? '';
		empty = length(s) ? 0 : empty + 1;
		out += s;
	}
	p.close();
	return (substr(out, -n) == CMD_END) ? substr(out, 0, length(out) - n) : null;
}

function round(v, digits) {
	if (v == null) return null;
	let m = 10 ** (digits ?? 0);
	return int(v * m + (v >= 0 ? 0.5 : -0.5)) / (m * 1.0);
}

function absf(v) { return (v < 0) ? -v : v; }

/* send a signal to processes; one shell for all of them. uloop.process()
 * handles have no kill() (only pid() and delete()), so this is the way to
 * stop a child */
function kill_pids(sig, pids) {
	let l = filter(map(pids ?? [], (p) => int(p)), (p) => p > 1);
	if (length(l))
		system([ '/bin/sh', '-c', `kill -${sig} ${join(' ', l)} 2>/dev/null` ]);
}

/* A collector is ucode running this script: a search for the path anywhere
 * in the command line also took "vi .../collector.uc", a grep or less of it,
 * or an SSH shell whose command named it - and procd's run killed them (and
 * their children) at its start, or a run by hand did not start */
function is_collector(cmdline) {
	let a = split(rtrim(cmdline ?? '', '\0'), '\0');
	if (!match(a[0] ?? '', /(^|\/)ucode$/)) return false;
	for (let i = 1; i < length(a); i++)
		if (match(a[i], /(^|\/)isp-tester\/collector\.uc$/)) return true;
	return false;
}

/* at most n bytes of a text, never cut inside a UTF-8 character: half of a
 * Polish letter at the end of a note or a channel name made the text invalid
 * UTF-8 - Telegram refuses such a message, and as it stayed first in the
 * queue, no notification got out after it */
function cut_text(s, n) {
	s = `${s ?? ''}`;
	if (length(s) <= n) return s;
	while (n > 0 && (ord(s, n) & 0xc0) == 0x80) n--;
	return substr(s, 0, n);
}

/* a channel's text as a cell of samples.csv (no quoting there): several
 * channels "a, b, c" -> "a | b | c"; commas and quotes in a name -> spaces.
 * (A string given to replace() is replaced once: the third channel ran into
 * the second one) */
function csv_text(s) {
	return replace(replace(s, /, /g, ' | '), /[,"\r\n]/g, ' ');
}

/* where a warning ends (hysteresis): gap under / over its limit - halfway
 * to 0 / 100 when the limit is so close to it that the gap would lie beyond,
 * and the warning could never end (a CPU limit of 10 %: "below 0 %") */
function hyst_low(limit, gap) { return (limit > 2 * gap) ? limit - gap : limit / 2.0; }
function hyst_high(limit, gap) { return min(limit + gap, (limit + 100) / 2.0); }

function worst(a, b) {
	return (LEVEL[b] > LEVEL[a]) ? b : a;
}

/* well-known servers of different operators, asked only when nothing else can
 * tell whether the Internet is gone. One name for the addresses of one operator */
const FAR4 = [ [ '1.1.1.1', '1.0.0.1' ], [ '9.9.9.9', '149.112.112.112' ], [ '8.8.8.8', '8.8.4.4' ] ];
const FAR6 = [ [ '2606:4700:4700::1111', '2606:4700:4700::1001' ], [ '2620:fe::fe', '2620:fe::9' ], [ '2001:4860:4860::8888', '2001:4860:4860::8844' ] ];

/* n addresses to ask: those given, then others of operators not among them */
function far_pick(hosts, n, fam) {
	let out = slice(filter(hosts, valid_ip), 0, n);
	for (let op in (fam == 6) ? FAR6 : FAR4) {
		if (length(out) >= n) break;
		if (!length(filter(op, (a) => index(hosts, a) >= 0))) push(out, op[0]);
	}
	return out;
}

/* a shell command: 0 when any of them answers a ping (they are asked at once,
 * at most 3 s), 1 when none does, 127 without a ping command */
function ping_any(hosts) {
	return join(' ', map(hosts, (h, i) => `ping -c 2 -W 1 ${h} >/dev/null 2>&1 & p${i}=$!;`)) + ' r=1;' +
		join('', map(hosts, (h, i) => ` wait $p${i}; e=$?; if [ $e = 0 ]; then r=0; elif [ $e -gt 125 ] && [ $r = 1 ]; then r=127; fi;`)) + ' exit $r';
}

export { far_pick, ping_any, RUNDIR, NO_UBUS, VARDIR, SYSNET, ROUTE, PROC, find_bin, FETCH, LOGREAD, RRDTOOL, BRIDGE, PROXIES, TSMON, MTR, TRACEROUTE, TRACEROUTE6, TIMEOUT, STAT_KEYS, LEVEL, now, mono, num, bool, aslist, valid_host, valid_dev, valid_group, valid_ip, mc_ignored, write_atomic, cmd_read, round, absf, kill_pids, is_collector, worst, cut_text, csv_text, hyst_low, hyst_high, ETHTOOL, IPCMD, NFT };
