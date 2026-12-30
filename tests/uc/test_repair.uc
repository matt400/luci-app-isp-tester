'use strict';

/* the repair and the deciding tests (lib/repair.uc): the order of the steps,
 * what each needs, the limits, and who keeps it from acting. No command is
 * run: they are collected, and answered as the test wants */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { SYSNET, PROC, VARDIR } from '../../root/usr/share/isp-tester/lib/common.uc';
import { up } from '../../root/usr/share/isp-tester/lib/uplink.uc';
import { wansess, wanst, targets, wan_init } from '../../root/usr/share/isp-tester/lib/wan.uc';
import { lease, lease_line } from '../../root/usr/share/isp-tester/lib/wanlease.uc';
import { journal } from '../../root/usr/share/isp-tester/lib/journal.uc';
import { outage_init, outage_tick, outage_out, outage_now, ostate } from '../../root/usr/share/isp-tester/lib/outage.uc';
import { repair_init, repair_tick, repair_request, repair_out, sim_on, sim_at, repair, STAMP } from '../../root/usr/share/isp-tester/lib/repair.uc';

if (index(SYSNET, '/tmp/') != 0) { print('repair: skipped (tests/run.sh sets the folders)\n'); exit(0); }

global.ISPT_SKIP = 0;
let t = () => time() + global.ISPT_SKIP;
let evs = [], cfg = { interval: 10, role: 'main', logread: true, outage: { enabled: true, repair: true }, iptv: { enabled: true, vlan: 20 }, dns: { enabled: false },
	wan: { enabled: true, interface: 'wan', device: 'eth1.10', gw: '192.0.2.1', loss_warn: 5, loss_fail: 50, rtt_warn: 80, bloat_load: 70 } };
let emit = (lvl, area, src, type, d, ts) => push(evs, { ts: ts ?? t(), lvl, area, src, type, d: d ?? {} });
let tv = { there: true, bytes: 0, wanted: true, bad: false }, busy = false, maint = false, asked = [], peers = {};

/* what is started: { kind, cmd, cb }; helps = the step after which pings are answered */
/* (watches: beside a step, back_s after it they get their first answer) */
let watches = [], back_s = 6;
let cmds = [], helps = null, fixed = false, pending = [];
const KIND = [ [ /neigh del/, 'arp' ], [ /kill -USR1/, 'renew' ], [ /vlan add/, 'state' ], [ /firewall restart/, 'state' ], [ /ifup/, 'restart' ], [ /outage-run.uc port/, 'port' ],
	[ /outage-run.uc offload/, 'offload' ], [ /LOOP/, 'loop' ], [ /outage-run.uc sim/, 'sim' ], [ /cut -d' ' -f1 .proc.uptime/, 'watch' ], [ /ping -c/, 'ping' ] ];
global.ULOOP_PROCESS = (sh, args, env, cb) => {
	let k = filter(KIND, (x) => match(args[1], x[0]))[0]?.[1];
	if (!k) return null;
	if (k == 'watch') { let w = { pid: () => 1, k, cb }; push(watches, w); return w; }
	push(pending, { k, cb });
	if (k != 'ping') push(cmds, k);
	return { pid: () => 1 };
};
let answers = {};
let settle = () => {
	while (length(pending)) {
		let p = shift(pending);
		if (p.k == helps) fixed = true;
		if (p.k == 'sim') { global.SIM = p; continue; }
		if (p.k == 'offload') { fs.writefile(`${VARDIR}/outage.undo.on`, '1'); global.OFF = p; continue; }
		if (answers[p.k]) fs.writefile(`${VARDIR}/repair.out`, sprintf('%J', answers[p.k]));
		p.cb(p.k == 'ping' ? (fixed ? 0 : 1) : 0);
	}
	if (fixed && length(watches)) {
		let w = watches[length(watches) - 1];
		watches = [];
		fs.writefile(`${VARDIR}/repair.back`, `${(repair.cyc?.t0 ?? 0) + back_s}\n`);
		w.cb(0);
	}
};

let wr = (dev, f, v) => fs.writefile(`${SYSNET}/${dev}/${f}`, `${v}\n`);
for (let dev in [ 'eth1', 'lan1', 'eth1.10' ]) {
	fs.mkdir(`${SYSNET}/${dev}`); fs.mkdir(`${SYSNET}/${dev}/statistics`); fs.mkdir(`${SYSNET}/${dev}/device`);
	for (let f, v in { carrier: 1, operstate: 'up', carrier_changes: 2, speed: 1000, duplex: 'full', ifindex: 2, iflink: 2 }) wr(dev, f, v);
	for (let k in [ 'rx_bytes', 'tx_bytes', 'rx_packets', 'tx_packets', 'rx_crc_errors' ]) wr(dev, `statistics/${k}`, 0);
}
fs.writefile(`${PROC}/net/arp`, 'IP address HW type Flags HW address Mask Device\n192.0.2.1 0x1 0x0 00:00:00:00:00:00 * eth1.10\n');
/* a DHCP client that is there: this process, called udhcpc */
let me = split(fs.readfile('/proc/self/stat'), ' ')[0];
fs.writefile(`${getenv('ISP_TESTER_RUN')}/udhcpc-eth1.10.pid`, `${me}\n`);

wan_init({ cfg, emit });
outage_init({ cfg, emit, events: () => evs, boot: () => false, uptime: () => 900000, ver: () => ({}), tv: () => tv, sys: () => ({}), own_addrs: () => ({}),
	log_since: () => 0, busy: () => busy, helper: () => true, peer_ports: () => [], ask_peer: (o) => push(asked, o), reboot_own: () => null, request: repair_request, sim: sim_on });
repair_init({ cfg, emit, busy: () => busy, maint: () => maint, peers: () => peers, ask_peer: (o) => push(asked, o) });
wansess.dev = 'eth1.10'; wansess.up = true; wansess.uptime = 90000; wansess.since = t() - 90000; wansess.ip = '198.51.100.7'; wansess.proto = 'dhcp';

lease_line({ ts: t() - 100, msg: 'broadcasting discover' }, true);
lease_line({ ts: t() - 100, msg: 'lease of 198.51.100.7 obtained from 192.0.2.1, lease time 864000' }, true);

let C = { port: 0, wan: 0, lan: 0 };
let ping = (ok) => {
	let x = targets['1.1.1.1'] ??= { host: '1.1.1.1', label: '1.1.1.1', fam: 4, active: true };
	x.res = { loss: ok ? 0 : 100, rtt: 5, ts: t() }; x.state = ok ? 'ok' : 'fail';
	if (!ok) wanst.down ??= t(); else wanst.down = null;
};
let run = (n, wan, tvb, alive) => {
	for (let i = 0; i < n; i++) {
		global.ISPT_SKIP += 10;
		C.wan += wan; C.port += wan + tvb; C.lan += 5; tv.bytes += tvb;
		wr('eth1', 'statistics/rx_bytes', C.port); wr('eth1.10', 'statistics/rx_bytes', C.wan); wr('lan1', 'statistics/rx_packets', C.lan);
		ping(alive || fixed);
		outage_tick(); repair_tick(); settle();
	}
};
let healthy = (n) => { fixed = false; run(n, 20000, 1200000, true); };
let fixes = () => map(filter(evs, (e) => e.type == 'wan_fix'), (e) => `${e.d.step}${e.d.ok ? '+' : '-'}`);
let fresh = () => { evs = []; cmds = []; helps = null; fixed = false; fs.unlink(STAMP); };

/* ---- each step helps in turn */
healthy(45);
let want = { arp: [ 'arp+' ], renew: [ 'arp-', 'renew+' ], restart: [ 'arp-', 'renew-', 'restart+' ] };
for (let s, w in want) {
	fresh(); helps = s;
	run(11, 0, 1200000, false);
	eq(`${s}: nothing before two minutes`, cmds, []);
	run(40, 0, 1200000, false);
	eq(`${s} helps: nothing after it`, fixes(), w);
	eq(`${s}: noted as what helped`, outage_out().last?.fixed_by, { arp: 'arp', renew: 'renew', restart: 'wan_restart' }[s]);
	healthy(12);
}

/* ---- F4: whose merit? */
{
	let j0 = journal.out, last = () => outage_out().last, one = (why, s, back) => {
		fresh(); helps = s; back_s = back;
		run(60, 0, 1200000, false); healthy(12);
		return map([ last().fixed_by, last().fix_sure, last().fix_s ], (x) => x);
	};
	journal.out = [];
	eq('back 6 s after a new session: it helped', one('', 'restart', 6), [ 'wan_restart', 1, 6 ]);
	eq('back 1 s after the step began: not its merit', one('', 'restart', 1), [ 'wan_restart', 0, 1 ]);
	eq('said so', map(filter(evs, (e) => e.type == 'wan_fix' && e.d.ok), (e) => [ e.d.s, e.d.maybe ]), [ [ 1, 1 ] ]);
	ok('and the cause does not rest on it', last().main.id != 'T2');
	/* four of five that lasted this long ended by themselves about then */
	let was = filter(journal.out, (x) => x.fixed_by == 'wan_restart')[0], at = was.dur;
	journal.out = map([ 0, 1, 2, 3, 900 ], (x) => ({ id: x, from: x, to: x + at, dur: at + x, kind: 'down', fixed_by: 'self' }));
	eq('they end by themselves about then', one('', 'restart', 20)[1], 0);
	journal.out = map([ 900, 901, 902, 903 ], (x) => ({ id: x, from: x, to: x + at, dur: at + x, kind: 'down', fixed_by: 'self' }));
	eq('they last much longer', one('', 'restart', 6)[1], 1);
	/* it came back by itself between two looks: nothing is touched */
	journal.out = [];
	fresh(); run(11, 0, 1200000, false); fixed = true;
	{ let alive = false; for (let i = 0; i < 4; i++) { global.ISPT_SKIP += 10; ping(false); outage_tick(); repair_tick(); settle(); } }
	eq('back before the first step: no step', [ cmds, repair.cyc ], [ [], null ]);
	journal.out = j0; back_s = 6;
	healthy(12);
}

/* ---- the TV works: the port is left alone; none helps */
fresh();
run(60, 0, 1200000, false);
eq('none helps, the TV is not interrupted', fixes(), [ 'arp-', 'renew-', 'restart-' ]);
let n = length(cmds);
run(3, 0, 1200000, false);
eq('one round in ten minutes', length(cmds), n);
repair.cyc = null;
run(1, 0, 1200000, false);
eq('a restart of the monitor does not begin a new one', length(cmds), n);
let first = outage_now().failed;
ok('said to the cause', length(keys(first ?? {})) == 1);
healthy(12);

/* ---- everything silent: the port too, but six times a day only */
fresh();
run(260, 0, 0, false);
let ports = length(filter(cmds, (c) => c == 'port'));
eq('the port is among the steps now', [ ports > 1, index(fixes(), 'port-') > 0 ], [ true, true ]);
run(900, 0, 0, false);
eq('never more than six', length(filter(cmds, (c) => c == 'port')), 6);
eq('none left', repair_out().port_left, 0);
healthy(12);

/* ---- a wrong state of the router: put right before the session is touched */
fresh(); helps = 'state';
ostate.x = null;
run(6, 0, 1200000, false);
wansess.proto = 'static';
ostate.sig.nat = false;
{
	/* (netstate.uc looks at a real firewall: tests/outage. Here only its answer) */
	let keep = repair_tick;
	for (let i = 0; i < 40; i++) { global.ISPT_SKIP += 10; ping(fixed); outage_tick(); ostate.sig.nat = false; repair_tick(); settle(); }
}
eq('the firewall first', slice(fixes(), 0, 2), [ 'arp-', 'state+' ]);
wansess.proto = 'dhcp';
healthy(12);

/* ---- waiting for an address: not restarted again */
fresh();
wansess.up = false; wansess.since = t();
lease_line({ ts: t() + 200, msg: 'broadcasting discover' }, false);
run(30, 0, 1200000, false);
eq('it asks already: no second restart', index(cmds, 'restart') < 0 && index(cmds, 'renew') < 0, true);
wansess.up = true; lease.disc = null;
healthy(12);

/* ---- what keeps it from acting */
for (let why in [ 'watchdog', 'busy', 'maint', 'off', 'cable', 'ap' ]) {
	fresh();
	if (why == 'watchdog') fs.writefile(getenv('ISP_TESTER_CRONTAB'), '# x\n*/5 * * * * /root/wan-watchdog.sh\n');
	if (why == 'busy') busy = true;
	if (why == 'maint') maint = true;
	if (why == 'off') cfg.outage.repair = false;
	if (why == 'cable') wr('eth1', 'carrier', 0);
	if (why == 'ap') cfg.role = 'ap';
	repair.wd_m = null;
	run(40, 0, 1200000, false);
	eq(`${why}: nothing is done`, cmds, []);
	if (why == 'watchdog') ok('and said', repair_out().watchdog);
	fs.writefile(getenv('ISP_TESTER_CRONTAB'), '#*/5 * * * * /root/wan-watchdog.sh\n');
	busy = maint = false; cfg.outage.repair = true; cfg.role = 'main'; wr('eth1', 'carrier', 1); repair.wd_m = null;
	healthy(12);
}
ok('a line commented out is none', !repair_out().watchdog);

/* ---- D1: only on a dead line or a healthy one, and what it says */
fresh(); cfg.outage.repair = false;
answers.loop = { res: 'back', sent: 20, got: 20 };
repair_request({ op: 'loop' }); settle();
eq('on a healthy line: remembered', [ repair.said.err, journal.now?.loop_ok ], [ null, 1 ]);
run(20, 0, 1200000, false);
repair_request({ op: 'loop' });
eq('half the line works: not interrupted', repair.said.err, 'not_silent');
healthy(45);
run(20, 0, 0, false);
eq('nobody heard anything: undetermined', outage_out().now.main.id, 'M2');
answers.loop = { res: 'lost', sent: 20, got: 0 };
repair_request({ op: 'loop' }); settle(); run(1, 0, 0, false);
eq('lost here, back when it was healthy: the router\'s port', [ outage_out().now.main.id, outage_out().now.main.g ], [ 'M4', 'P' ]);
answers.loop = { res: 'back', sent: 20, got: 20 };
repair_request({ op: 'loop' }); settle(); run(1, 0, 0, false);
eq('back: behind the port', outage_out().now.main.id, 'M3');
healthy(12);
run(20, 0, 0, false);
repair_request({ op: 'pc', res: true }); run(1, 0, 0, false);
eq('D2, the computer works: the router', outage_out().now.main.id, 'M6');
healthy(12);

/* ---- a port that gives nothing back on a good line: remembered until the driver changes */
fs.mkdir(`${PROC}/sys`); fs.mkdir(`${PROC}/sys/kernel`);
let kernel = (v) => { fs.writefile(`${PROC}/sys/kernel/osrelease`, `${v}\n`); healthy(70); };
kernel('6.12.1');
answers.loop = { res: 'lost', sent: 20, got: 0 };
repair_request({ op: 'loop' }); settle();
eq('says nothing on this port', repair_out().loop_ref, 0);
kernel('6.12.1');
eq('still so', repair_out().loop_ref, 0);
kernel('6.12.2');
eq('another kernel: may be tried again', repair_out().loop_ref, null);
answers.loop = { res: 'back', sent: 20, got: 20 };
repair_request({ op: 'loop' }); settle();
kernel('6.12.3');
eq('one that works is not forgotten', repair_out().loop_ref, 1);

/* ---- a simulated outage: seen, named, kept nowhere, not repaired */
fresh(); cfg.outage.repair = true;
/* (days without an outage left out: at midnight of the simulated time an empty one is added) */
let kept = length(journal.out), days = () => filter(map(values(journal.day), (d) => d.n), (n) => n > 0), day = days(), real = outage_out().last?.since;
{
	repair_request({ op: 'sim', kind: 'net' }); settle();
	eq('it began', [ repair.said.err, repair_out().run, repair_out().sim.on ], [ null, 'sim', true ]);
	let t0 = t();
	eq('its start is in the log', map(filter(evs, (e) => e.type == 'net_sim'), (e) => e.d), [ { op: 'start', kind: 'net' } ]);
	repair_request({ op: 'sim', kind: 'net' });
	eq('one at a time', repair.said.err, 'busy');
	for (let i = 0; i < 18 && !fs.stat(`${VARDIR}/outage.stop`); i++) run(1, 0, 1200000, false);
	ok('told to end once it has said the same for a while', fs.stat(`${VARDIR}/outage.stop`));
	eq('shown as a simulated one', outage_out().now?.sim, 1);
	eq('nothing is repaired', cmds, [ 'sim' ]);
	fs.unlink(`${VARDIR}/outage.stop`);
	fs.writefile(`${VARDIR}/repair.out`, '{"ok":true}');
	global.SIM.cb(0);
	healthy(2);
	ok('its end belongs to it', sim_on());
	healthy(10);
	let r = repair_out();
	eq('over', [ r.run, r.sim ], [ null, null ]);
	eq('what the monitor said', [ r.sim_last.kind, r.sim_last.seen != null, r.sim_last.main?.id, r.sim_last.why ], [ 'net', true, 'T1', null ]);
	eq('its end too, with what the monitor said', map(filter(evs, (e) => e.type == 'net_sim'), (e) => [ e.d.op, e.d.main?.id ]), [ [ 'start', null ], [ 'end', 'T1' ] ]);
	ok('the time of it is known', sim_at(t0 + 5) == 'net' && sim_at(t0 - 60) == null && sim_at(t() + 60) == null);
	eq('kept nowhere', [ length(journal.out), days(), outage_out().last?.since ], [ kept, day, real ]);

	/* the Internet stays away afterwards: a real one */
	fresh();
	repair_request({ op: 'sim', kind: 'port' }); settle();
	fs.writefile(`${VARDIR}/repair.out`, '{"ok":true}');
	run(6, 0, 0, false);
	global.SIM.cb(0);
	run(40, 0, 0, false);
	eq('not back after five minutes: a real one', [ sim_on(), outage_out().now?.sim, length(journal.out) ], [ false, null, kept + 1 ]);
	repair_request({ op: 'sim', kind: 'net' });
	ok('none while there is no Internet', index([ 'no_net', 'busy' ], repair.said.err) >= 0);
	repair.cyc = null;
	healthy(45);
	repair_request({ op: 'sim', kind: 'x' });
	eq('an unknown one', repair.said.err, 'bad_test');
	cfg.outage.repair = false;
}

/* ---- the loop test on a healthy line: its flap, the freeze after it and the
 * CRC error are the test, not a bad cable (28.12: "confirmed: the cable") */
{
	healthy(45); fresh();
	/* (one real flap within the hour before stays known) */
	let cc = 100, crc = 0, flap = (n, bad) => { cc += 2 * n; wr('eth1', 'carrier_changes', cc); crc += bad; wr('eth1', 'statistics/rx_crc_errors', crc); };
	flap(1, 0); healthy(40);
	let n = length(journal.out), was = days(), base = outage_out().sig.flaps_h, t0 = t();
	answers.loop = { res: 'lost', sent: 20, got: 0 };
	repair_request({ op: 'loop' }); settle();
	let link = { type: 'link_flap', src: 'eth1', d: { dev: 'eth1' } };
	eq('its time is known', [ sim_at(t0 + 2, link), sim_at(t0 + 2), sim_on() ], [ 'loop', 'loop', true ]);
	flap(1, 1); tv.bad = true;
	run(6, 3000, 0, true);
	ok('it lasts until the TV is back', sim_on());
	tv.bad = false;
	healthy(8);
	ok('and ends then', !sim_on());
	eq('kept nowhere', [ length(journal.out), days() ], [ n, was ]);
	eq('no sign of a bad cable afterwards', [ outage_out().sig.flaps_h, !!outage_out().sig.crc ], [ base, false ]);
	ok('what comes later counts', sim_at(t(), link) == null);

	/* refused: the port was not touched */
	answers.loop = { res: 'failed', why: 'refused' };
	repair_request({ op: 'loop' }); settle();
	ok('not touched: nothing is excused', !sim_on() && sim_at(t() + 1, link) == null);

	/* on a dead line only the port's own flap is the test */
	run(20, 0, 0, false);
	answers.loop = { res: 'lost', sent: 20, got: 0 };
	repair_request({ op: 'loop' }); settle();
	eq('a real outage stays one', [ sim_at(t(), link), sim_at(t(), { type: 'wan_down', src: 'wan', d: {} }), sim_on(), outage_now()?.sim ], [ 'loop', null, false, null ]);
	run(4, 0, 0, false);
	ok('over soon', sim_at(t(), link) == null);
	healthy(12);
}

/* ---- D3 */
let ab = (list) => {
	evs = []; asked = []; peers = { ap: { online: true } };
	repair_request({ op: 'offload' });
	if (repair.said.err) return repair.said.err;
	for (let r in [ ...list, null ]) {
		for (let i = 0; i < 4 && length(asked) == 0 && repair.ab; i++) { global.ISPT_SKIP += 2; repair_tick(); settle(); }
		if (!repair.ab) break;
		asked = [];
		if (r != null) ostate.res.tcp = { res: r, m: 0 };
		repair_tick(); settle();
		if (fs.stat(`${VARDIR}/outage.stop`)) { fs.unlink(`${VARDIR}/outage.stop`); fs.unlink(`${VARDIR}/outage.undo.on`); let p = global.OFF; global.OFF = null; if (p) { fs.writefile(`${VARDIR}/repair.out`, '{"ok":true}'); p.cb(0); } }
	}
	let e = filter(evs, (x) => x.type == 'offload_test')[0];
	return e ? [ e.d.res, e.d.n ] : null;
};
eq('stops with it, goes on without, twice', ab([ 'stall', 'ok', 'stall', 'ok' ]), [ 'offload', 2 ]);
eq('once only: not proven', ab([ 'stall', 'ok', 'ok', 'ok' ]), [ 'same', 1 ]);
eq('works both ways', ab([ 'ok', 'ok', 'ok', 'ok' ]), [ 'same', 0 ]);
peers = {};
repair_request({ op: 'offload' });
eq('nobody behind this router who could try', repair.said.err, 'no_peer');

done('repair');
