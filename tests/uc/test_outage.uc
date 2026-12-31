'use strict';

/* a whole outage through lib/outage.uc: the one of 27 December replayed, with
 * and without the single frames, and what must not be one. The port's
 * counters are files, the time is let pass by ISPT_SKIP */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';

const VAR = getenv('ISP_TESTER_VARDIR');
import { SYSNET, PROC } from '../../root/usr/share/isp-tester/lib/common.uc';
import { up } from '../../root/usr/share/isp-tester/lib/uplink.uc';
import { wansess, wanst, targets, wan_init, dns, sample_dns } from '../../root/usr/share/isp-tester/lib/wan.uc';
import { lease_line } from '../../root/usr/share/isp-tester/lib/wanlease.uc';
import { journal, patterns, compare, diff, journal_put, changes_tick } from '../../root/usr/share/isp-tester/lib/journal.uc';
import { outage_scripted, outage_init, outage_load, outage_tick, outage_out, outage_exit, outage_now, ostate, crc_sig } from '../../root/usr/share/isp-tester/lib/outage.uc';

if (index(SYSNET, '/tmp/') != 0) { print('outage: skipped (tests/run.sh sets the folders)\n'); exit(0); }

function absf(v) { return v < 0 ? -v : v; }

global.ISPT_SKIP = 0;
let t = () => time() + global.ISPT_SKIP;
let evs = [], cfg = { interval: 10, role: 'main', logread: true, outage: { enabled: true }, iptv: { enabled: true, vlan: 20 }, dns: { enabled: true, warn_pct: 10, min_queries: 5, dump: 0 },
	wan: { enabled: true, interface: 'wan', device: 'eth1.10', gw: '192.0.2.1', loss_warn: 5, loss_fail: 50, rtt_warn: 80, bloat_load: 70 } };
let emit = (lvl, area, src, type, d, ts) => push(evs, { ts: ts ?? t(), lvl, area, src, type, d: d ?? {} });
let tv = { there: true, bytes: 0, wanted: true, bad: false, igmp_q: true, querier: '192.0.2.99' };

let wr = (dev, f, v) => fs.writefile(`${SYSNET}/${dev}/${f}`, `${v}\n`);
let mk = (dev) => { fs.mkdir(`${SYSNET}/${dev}`); fs.mkdir(`${SYSNET}/${dev}/statistics`); fs.mkdir(`${SYSNET}/${dev}/device`);
	for (let f, v in { carrier: 1, operstate: 'up', carrier_changes: 2, speed: 1000, duplex: 'full', ifindex: 2, iflink: 2 }) wr(dev, f, v);
	for (let k in [ 'rx_bytes', 'tx_bytes', 'rx_packets', 'tx_packets', 'rx_crc_errors' ]) wr(dev, `statistics/${k}`, 0); };
/* the gateway does not answer the kernel's question (flags 0x0) */
fs.writefile(`${PROC}/net/arp`, 'IP address HW type Flags HW address Mask Device\n192.0.2.1 0x1 0x0 00:00:00:00:00:00 * eth1.10\n');
for (let d in [ 'eth1', 'lan1', 'eth1.10' ]) mk(d);
let C = { port: 0, wan: 0, lan: 0 };

wan_init({ cfg, emit });
let ctx = { cfg, emit, events: () => evs, boot: () => false, uptime: () => 900000, ver: () => ({ o: 'x' }), tv: () => tv,
	sys: () => ({ ct: false, mem: false, cpu: false, clock_bad: false }), own_addrs: () => ({}), log_since: () => 0, busy: () => false, helper: () => true,
	peer_ports: () => [], ask_peer: () => null, reboot_own: () => null };
outage_init(ctx);
outage_load();
wansess.dev = 'eth1.10'; wansess.up = true; wansess.uptime = 90000; wansess.since = t() - 90000; wansess.ip = '198.51.100.7'; wansess.proto = 'dhcp';
let ping = (ok) => {
	for (let h in [ '1.1.1.1', '8.8.8.8' ]) {
		let x = targets[h] ??= { host: h, label: h, fam: 4, active: true };
		x.res = { loss: ok ? 0 : 100, rtt: 5, ts: t() }; x.state = ok ? 'ok' : 'fail';
	}
	if (!ok && wanst.down == null) { wanst.down = t(); emit('err', 'wan', 'wan', 'wan_down', {}); }
	else if (ok && wanst.down != null) { emit('warn', 'wan', 'wan', 'wan_up', {}); wanst.down = null; }
};
/* n ticks of 10 s with so many bytes in each */
let run = (n, wan, tvb, ok) => {
	for (let i = 0; i < n; i++) {
		global.ISPT_SKIP += 10;
		C.wan += wan; C.port += wan + tvb; C.lan += 5; tv.bytes += tvb;
		wr('eth1', 'statistics/rx_bytes', C.port); wr('eth1.10', 'statistics/rx_bytes', C.wan); wr('lan1', 'statistics/rx_packets', C.lan);
		if (ok != null) ping(ok);
		outage_tick();
	}
};
let types = (re) => map(filter(evs, (e) => match(e.type, re)), (e) => e.type);
/* what isp-tester-tsmon -K has counted (pid 1: nobody ever stops that one) */
let heard = (n, ts) => {
	up.k.proc = { pid: () => 1 };
	fs.writefile(`${VAR}/tsmon.stray`, sprintf('%J', { pid: 1, ts: t() + 5, frames: n, own: 0, times: ts, vlans: [ { vid: 20, frames: n, igmp: n } ] }));
};
lease_line({ ts: t() - 40000, msg: 'broadcasting discover' }, true);
lease_line({ ts: t() - 40000, msg: 'lease of 198.51.100.7 obtained from 192.0.2.1, lease time 86400' }, true);

/* ---- a quiet night: next to nothing on the line, the pings are answered */
run(40, 20000, 14000, true);
tv.wanted = false;
run(12, 300, 100, true);
eq('a quiet night is no outage', [ outage_now(), types(/silent|outage/) ], [ null, [] ]);
eq('the strip: nothing is wrong', length(filter(outage_out().layers, (l) => l.st == 'bad')), 0);
run(4, 250, 100, true);
tv.wanted = false;
{
	let b = t();
	run(8, 0, 0, false);
	ok('an outage out of a quiet night begins when it begins', absf(outage_out().now.since - b) <= 20);
}
run(40, 20000, 14000, true);
journal.out = []; evs = []; tv.wanted = true;
run(40, 20000, 14000, true);

/* ---- 27 December */
let began = t();
let dns_n = 0, metrics = (un) => fs.writefile(getenv('ISP_TESTER_DNSMASQ'), sprintf('%J', { dns_queries_forwarded: dns_n += 20, dns_unanswered: un, dns_local_answered: 5 }));
let un = 0;
metrics(0); sample_dns();
/* dnsmasq's numbers are bad at once, the pings are judged half a minute later */
for (let i = 0; i < 3; i++) { run(1, 0, 0, null); metrics(un += 18); sample_dns(); }
heard(0, []);
for (let i = 0; i < 30; i++) { run(1, 0, 0, false); metrics(un += 18); sample_dns(); }
eq('no entry of the DNS in the outage', types(/^dns_/), []);
let o = outage_out().now;
eq('dead, nothing heard: not known whose', [ o.kind, o.main.id, o.main.g ], [ 'down', 'M2', 'N' ]);
ok('says how to find out', index(o.miss, 'loop') >= 0 || index(o.miss, 'pc') >= 0);
ok('from its first silent seconds on', absf(o.since - began) <= 20);
eq('one silence, of both', map(filter(evs, (e) => e.type == 'uplink_silent'), (e) => [ e.lvl, e.d.vl ]), [ [ 'err', [ 'wan', 'tv' ] ] ]);
/* single frames */
let ft = [ t() - 100, t() - 50 ];
heard(3, ft);
run(12, 0, 0, false);
o = outage_out().now;
eq('single frames: the ISP\'s side, probably', [ o.main.id, o.main.g, o.stray, o.stray_ts ], [ 'M1', 'PR', 3, ft ]);
ok('they are the proof', index(o.pro, 'stray') >= 0);
/* the TV comes back by itself */
run(30, 0, 1200000, false);
o = outage_out().now;
eq('two phases, two causes', [ length(o.phases), o.phases[0].main.id, o.phases[1].main.id ], [ 2, 'M1', 'T3' ]);
eq('the TV was first', map(filter(evs, (e) => e.type == 'uplink_silent_ok'), (e) => [ e.d.back, e.d.still, e.d.stray ]), [ [ [ 'tv' ], [ 'wan' ], 3 ] ]);
/* the lease runs out meanwhile, nobody could be asked: still the same cause */
global.ISPT_SKIP += 50000;
run(3, 0, 1200000, false);
eq('a lease that ended in the outage is a result of it', outage_out().now.main.id, 'T3');
/* WAN restarted by hand: the same address, the Internet at once */
wansess.uptime = 20; wansess.since = t();
lease_line({ ts: t(), msg: 'broadcasting discover' }, false);
lease_line({ ts: t() + 1, msg: 'lease of 198.51.100.7 obtained from 192.0.2.1, lease time 86400' }, false);
run(3, 20000, 1200000, true);
let l = outage_out().last;
eq('over', [ outage_out().now, l.fixed_by, l.back_first ], [ null, 'wan_restart', 'tv' ]);
run(8, 20000, 1200000, true);
let end = filter(evs, (e) => e.type == 'outage_cause' && e.d.end)[0];
eq('the last word: the ISP did not know the old session', [ end.d.id, end.d.g, end.d.fixed_by ], [ 'T2', 'PR', 'wan_restart' ]);
let j = journal.out[length(journal.out) - 1];
eq('kept', [ j.kind, j.main.id, length(j.phases), j.fixed_by, j.stray ], [ 'down', 'T2', 2, 'wan_restart', 3 ]);
ok('nothing in it that names anybody', !match(sprintf('%J', journal.out), /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]/));
ok('few entries for hours of it', length(filter(evs, (e) => e.type == 'outage_cause')) <= 6);
eq('still none of the DNS', types(/^dns_/), []);

/* ---- the same twice more: confirmed */
for (let i = 0; i < 2; i++) {
	run(60, 20000, 1200000, true);
	run(30, 0, 1200000, false);
	wansess.uptime = 20; wansess.since = t();
	run(12, 20000, 1200000, true);
}
end = filter(evs, (e) => e.type == 'outage_cause' && e.d.end);
eq('three times the same: confirmed', [ end[2].d.id, end[2].d.g ], [ 'T2', 'P' ]);

/* ---- the TV alone */
evs = [];
run(60, 20000, 1200000, true);
tv.igmp_q = false;
run(20, 20000, 0, true);
eq('only the TV', [ outage_out().now.kind, outage_out().now.main.id ], [ 'silent', 'T4' ]);
tv.igmp_q = true;
run(6, 20000, 1200000, true);
eq('back', outage_out().now, null);

/* ---- the cable */
run(12, 20000, 1200000, true);
wr('eth1', 'carrier', 0);
run(8, 0, 0, false);
eq('the link is gone', outage_out().now.main.id, 'K1');
wr('eth1', 'carrier', 1);
run(12, 20000, 1200000, true);

/* ---- damaged frames and flaps, F1 and F2 */
{
	let sig_of = (l, since) => { let s = {}; crc_sig(s, l, since); return s; };
	/* a reading in 10 s: [ damaged, frames ] each */
	let rows = (list) => { let n = 0, f = 0, out = [ [ 1000, 0, null, 0 ] ]; for (let i, x in list) push(out, [ 1010 + 10 * i, n += x[0], null, f += x[1] ]); return out; };
	eq('one damaged frame in five minutes is a note', sig_of(rows([ [ 1, 9000 ], [ 0, 9000 ], [ 0, 9000 ] ]), null), { crc: false, crc_n: 1, crc_ppm: 37, crc_few: true });
	eq('many, again and again: a bad cable', sig_of(rows([ [ 9, 9000 ], [ 8, 9000 ], [ 9, 9000 ] ]), null), { crc: true, crc_n: 26, crc_ppm: 962 });
	eq('of how many is not known: 26 are a note, 260 a bad cable', map([ 1, 10 ], (k) => { let s = {}; crc_sig(s, map(rows([ [ 9 * k, 1 ], [ 8 * k, 1 ], [ 9 * k, 1 ] ]), (r) => [ r[0], r[1], null, null ]), null); return s; }),
		[ { crc: false, crc_n: 26, crc_ppm: null, crc_few: true }, { crc: true, crc_n: 260, crc_ppm: null } ]);
	eq('many at once and never again', sig_of(rows([ [ 90, 9000 ], [ 0, 9000 ], [ 0, 9000 ] ]), null).crc, false);
	eq('many in a row, of very many frames', sig_of(rows([ [ 9, 900000 ], [ 8, 900000 ], [ 9, 900000 ] ]), null).crc, false);
	eq('all of them before the outage: not its reason', sig_of(rows([ [ 9, 9000 ], [ 8, 9000 ], [ 9, 9000 ], [ 0, 10 ], [ 0, 10 ], [ 0, 10 ] ]), 1030), { crc: false });
	eq('the outage has only begun: nothing is said', sig_of(rows([ [ 9, 9000 ], [ 8, 9000 ], [ 9, 9000 ] ]), 1040), {});

	/* three flaps half an hour ago, then the ISP's port goes silent */
	let cc = 10, flap = () => wr('eth1', 'carrier_changes', cc += 2);
	run(2, 20000, 1200000, true);
	for (let i = 0; i < 3; i++) { flap(); run(3, 20000, 1200000, true); }
	run(200, 20000, 1200000, true);
	heard(3, [ t() ]);
	run(12, 0, 0, false);
	heard(3, [ t() ]);
	run(8, 0, 0, false);
	let o = outage_out().now;
	ok('flaps of before take nobody\'s place', o.main.id != 'K2' && index(o.notes, 'Z8') >= 0 && !length(filter(o.also, (x) => x.id == 'K2')));
	run(12, 20000, 1200000, true);
	/* and one right before it */
	flap(); run(2, 20000, 1200000, true);
	run(12, 0, 0, false);
	ok('one right before it is evidence', outage_out().sig.flap_near === true);
	/* a script run from cron resets the port because the Internet is down */
	ostate.cc = [ [ t() - 600, cc ] ];
	let from = t();
	flap(); run(1, 0, 0, false);
	ok('a flap in the outage is evidence too', outage_out().sig.flap_near === true);
	outage_scripted(from, t());
	run(2, 0, 0, false);
	ok('... unless the script made it', outage_out().sig.flap_near === false && !outage_out().sig.flaps_old);
	run(4, 0, 0, false);
	flap(); run(1, 0, 0, false);
	ok('... and only that one', outage_out().sig.flap_near === true);
	run(12, 20000, 1200000, true);
}

/* ---- one server that does not answer */
evs = [];
for (let i = 0; i < 12; i++) { run(1, 20000, 1200000, true); targets['8.8.8.8'].state = 'fail'; targets['8.8.8.8'].res.loss = 100; outage_tick(); }
eq('one dead server is no outage', [ outage_now(), types(/outage|silent/) ], [ null, [] ]);

/* ---- a run that ends in the middle: one outage, not two */
run(12, 20000, 1200000, true);
run(12, 0, 1200000, false);
let n = length(journal.out), id = outage_now().id;
/* (the writes to flash allowed in a day are not the matter here: before half past eight in the
 * morning, UTC, all of this test is one day, and it has used them up) */
journal.w = null;
outage_exit();
ok('the open one is on flash', length(filter(json(fs.readfile(`${getenv('ISP_TESTER_ETC')}/outages.json`)).out, (x) => x.id == id && x.to == null)) == 1);

/* ---- patterns, before and after */
let day = 86400, t0 = 1700000000, mko = (ts) => ({ id: ts, from: ts, to: ts + 600, kind: 'down' });
ok('every 24 h, at one time of day', length(filter(patterns([ mko(t0), mko(t0 + day), mko(t0 + 2 * day) ]), (x) => x.k == 'hour' || (x.k == 'every' && absf(x.v - 1440) < 5))) == 2);
eq('three at random: nothing', patterns([ mko(t0), mko(t0 + 30000), mko(t0 + 200000) ]), []);
eq('two are no pattern', patterns([ mko(t0), mko(t0 + day) ]), []);
journal.chg = [ { ts: t0 + 4 * day, k: 'openwrt', from: '1', to: '2' } ];
journal.day = {};
for (let i = 0; i < 9; i++) { let x = localtime(t0 + i * day); journal.day[sprintf('%04d-%02d-%02d', x.year, x.mon, x.mday)] = { h: 24, n: i > 4 ? 1 : 0, z: i }; }
let cmp = compare();
eq('before and after the update', [ cmp.k, cmp.before.outages_day, cmp.after.outages_day, cmp.enough ], [ 'openwrt', 0, 1, true ]);
journal.day = {}; journal.day['2023-11-15'] = { h: 24, n: 1, z: 0 };
eq('too few days', compare().enough, false);
eq('what is different', map(diff({ o: '1', f: { '/etc/config/dhcp': 'a' }, pk: { x: '1' }, off: 'sw' }, { o: '1', f: { '/etc/config/dhcp': 'b' }, pk: { x: '2' }, off: 'off' }), (x) => [ x.k, x.n ]),
	[ [ 'offload', null ], [ 'file', '/etc/config/dhcp' ], [ 'pkgs', 'x' ] ]);

/* ---- F5: files that could not be read are no change */
{
	let R = getenv('ISP_TESTER_ROOT'), put = (f, v) => fs.writefile(`${R}${f}`, v), read = null;
	for (let d in [ '', '/etc', '/etc/config', '/etc/hotplug.d', '/etc/hotplug.d/iface' ]) fs.mkdir(`${R}${d}`);
	put('/etc/config/network', 'a'); put('/etc/config/dhcp', 'b');
	ctx.read = (c) => read ? read(c) : fs.popen(c, 'r').read('all');
	journal.now = null; journal.chg = [];
	let look = () => { evs = []; changes_tick(true); return map(filter(evs, (e) => e.type == 'cfg_changed')[0]?.d?.list ?? [], (x) => [ x.n, x.to, x.own ]); };
	eq('the first look', look(), []);
	read = () => null;
	eq('md5sum gives nothing', look(), []);
	read = (c) => split(fs.popen(c, 'r').read('all'), '\n')[0];
	eq('... or a part', look(), []);
	read = null;
	eq('and everything is as it was', look(), []);
	fs.unlink(`${R}/etc/config/dhcp`);
	eq('really removed: once', [ look(), look() ], [ [ [ '/etc/config/dhcp', 'gone', null ] ], [] ]);
	put('/etc/hotplug.d/iface/99-iptv-querier', '# written by isp-tester\n');
	eq('one the tester wrote', look(), [ [ '/etc/hotplug.d/iface/99-iptv-querier', null, 1 ] ]);
	put('/etc/hotplug.d/iface/99-iptv-querier', '# mine\n');
	eq('one of that name by the user', look(), [ [ '/etc/hotplug.d/iface/99-iptv-querier', null, null ] ]);
}

done('outage');
