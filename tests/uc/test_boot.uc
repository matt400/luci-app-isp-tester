'use strict';

/* The router's start, collector restarts and the clock (lib/boot.uc,
 * lib/clock.uc, lib/peer.uc): regression "router B restarts, then router A,
 * with the clock set after the boot" */

import { eq, ok, done } from './t.uc';
import { boot_init, su, run, startup_init, startup_check, boot_mark, own_restart, run_start, restated, prev_step, start_event, STARTUP_MAX, STATE_FAMILY } from '../../root/usr/share/isp-tester/lib/boot.uc';
import { clock_init, clk_fix_events, clk_fields } from '../../root/usr/share/isp-tester/lib/clock.uc';
import { peer_init, peer_ingest, peer_zap, peer_fit } from '../../root/usr/share/isp-tester/lib/peer.uc';
import { mono } from '../../root/usr/share/isp-tester/lib/common.uc';

let UP = 40, NTP = { state: 'unknown' }, TG = {}, WS = { up: null }, evs = [];
const CFG = { wan: { enabled: true }, peer: { role: 'receive' }, warn_window: 900, interval: 10 };
boot_init({ cfg: CFG, events: () => evs, uptime_s: () => UP, ntp: () => NTP, targets: () => TG, wansess: () => WS });
clock_init({ events: () => evs });

let T = time();
function ev(ts, type, src, d, lvl) {
	let e = { ts, lvl: lvl ?? 'warn', area: 'system', src, type, d: d ?? {} };
	boot_mark(e);
	return e;
}

/* ---- the start period */
startup_init();
ok('start: on 40 s after the boot', su.on);
eq('start: boot time', su.boot, T - 40);
let e = ev(T, 'target_fail', 'gw', { loss: 100 }, 'err');
eq('start: a failing target is the router starting', [ e.lvl, e.d.boot ], [ 'info', 1 ]);
e = ev(T, 'link_down', 'lan1', {}, 'err');
eq('start: a port without link too', [ e.lvl, e.d.boot ], [ 'info', 1 ]);
e = ev(T, 'router_reboot', 'router', { boot: T - 40 });
eq('start: router_reboot keeps its boot time', [ e.lvl, e.d.boot ], [ 'warn', T - 40 ]);
e = ev(T, 'user_mark', 'user', {}, 'warn');
ok('start: a user mark is not touched', e.d.boot == null);

ok('start: goes on while the clock is not set', !startup_check() && su.on);
NTP.state = 'synced';
ok('start: goes on until the WAN was read', !startup_check() && su.on);
WS.up = true; TG = { gw: { active: true, res: { ts: T - 60 } } };
ok('start: a reading from before the boot does not count', !startup_check() && su.on);
TG.gw.res.ts = T;
ok('start: over once the clock is set and the WAN read', startup_check() && !su.on);
e = ev(T + 5, 'target_fail', 'gw', {}, 'err');
eq('after the start: a fault again', e.lvl, 'err');

/* at most STARTUP_MAX s, also without NTP or WAN */
su.on = false; su.boot = null; su.end = null;
UP = 100; NTP.state = 'unknown'; TG = {};
startup_init();
UP = STARTUP_MAX;
ok('start: ends at STARTUP_MAX at the latest', startup_check() && !su.on);
UP = 900; su.on = false; su.boot = null;
startup_init();
ok('a collector started long after the boot: no start period', !su.on && su.boot == null);

/* ---- B restarts, then A. On A the first run of the collector logs with
 * the old clock (sysfixtime, 12.5 min behind), is restarted 20 s later
 * (procd), and the NTP step comes in between */
const STEP = 750;
let REAL = T, OLD = T - STEP;
let off_old = OLD - mono(), off_new = REAL - mono();
su.on = true; su.boot = OLD - 30; su.end = null; su.last = OLD - 3600; UP = 30;
evs = [];
let fixd = (x) => { x._fix = clk_fields(x.type, x.d); return x; };
push(evs, fixd({ ts: OLD - 30, lvl: 'warn', area: 'system', src: 'router', type: 'router_reboot', d: { boot: OLD - 30, last: OLD - 3600 } }));
push(evs, fixd({ ts: OLD - 5, lvl: 'info', area: 'system', src: 'collector', type: 'monitor_start', d: { interval: 10 } }));
push(evs, fixd({ ts: OLD - 4, lvl: 'info', area: 'ports', src: 'lan3', type: 'link_down', d: { dev: 'lan3', boot: 1 } }));
for (let x in [ 't1', 't2', 't3', 't4' ])
	push(evs, fixd({ ts: OLD, lvl: 'info', area: 'wan', src: x, type: 'target_fail', d: { boot: 1 } }));
/* run 2 starts: same boot, alive.json of run 1 */
run_start({ ts: OLD, started: OLD - 5, off: off_old, su: su.boot, su_on: true, why: 'crash' });
let st = prev_step(off_new);
eq('restart after the step: the step is found', st?.by, STEP);
ok('restart after the step: the old span starts after the boot before', st.lo == OLD - 3600 + 1 || st.lo >= OLD - 3600);
eq('restart after the step: every entry of run 1 moved', clk_fix_events(st.by), 7);
eq('restart after the step: none left at the old time', length(filter(evs, (x) => x.ts < REAL - 100)), 0);
eq('restart after the step: router_reboot with its boot time', [ evs[0].ts, evs[0].d.boot, evs[0].d.last ], [ REAL - 30, REAL - 30, OLD - 3600 ]);
ok('restart after the step: marked as moved', evs[0].d.clock_fixed == STEP);
/* run 2 sees the same states again: not logged twice */
UP = 60;
ok('restart: the same failing target is not logged again', restated({ ts: REAL + 20, src: 't1', type: 'target_fail' }));
ok('restart: the same port without link neither', restated({ ts: REAL + 20, src: 'lan3', type: 'link_down' }));
ok('restart: a change is logged', !restated({ ts: REAL + 20, src: 'lan3', type: 'link_up' }));
ok('restart: a target never logged is', !restated({ ts: REAL + 20, src: 't9', type: 'target_fail' }));
eq('restart: no second monitor_start, the first one is marked', start_event()?.type, 'monitor_start');
run.prev = null;
ok('a first run logs everything', !restated({ ts: REAL + 20, src: 't1', type: 'target_fail' }));
ok('no step between the runs: nothing to move', (run_start({ ts: REAL, started: REAL - 5, off: off_new }), prev_step(off_new) == null));
run.prev = null;

/* ---- B's view, received on A: B lost its stream while A restarted (and for
 * minutes after its start, until the decoder reported again) */
let PE = [], UNTRUSTED = false, CHAN = null;
peer_init({ cfg: CFG, hostname: 'router-a', events: () => evs, store_event: (x) => { push(evs, x); push(PE, x); }, save_events: () => null,
	emit: () => null, own_restart, untrusted: () => UNTRUSTED, chan_changed: () => CHAN, STARTUP_MAX });
su.on = false; su.boot = REAL - 30; su.end = REAL + 90; su.last = REAL - 120;
let send = (list, ep, now) => peer_ingest({ v: 1, h: 'router-b', ep: ep ?? 1, now: now ?? time(), iv: 10, lo: list[0].q, ev: list }, null);
send([ { q: 1, e: { ts: REAL - 100, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: { up: 'unknown' } } },
	{ q: 2, e: { ts: REAL + 200, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: { up: 'unknown' } } },
	{ q: 3, e: { ts: REAL - 110, lvl: 'err', area: 'ports', src: 'wan', type: 'link_down', d: { dev: 'wan' } } },
	{ q: 4, e: { ts: REAL + 2000, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: { up: 'unknown' } } } ]);
eq('B freezes while A goes down: the main router restarting', [ PE[0].d.main, PE[0].lvl ], [ 'reboot', 'info' ]);
eq('B freezes minutes after A started (empty MDB): the same', [ PE[1].d.main, PE[1].lvl ], [ 'reboot', 'info' ]);
eq('B\'s uplink down while A restarts: the same', [ PE[2].d.main, PE[2].lvl ], [ 'reboot', 'info' ]);
eq('a freeze of B half an hour later: still undetermined', [ PE[3].d.main, PE[3].lvl ], [ null, 'err' ]);

/* ---- B restarted (before A): A's port towards it went down and up */
evs = []; PE = [];
let BB = REAL - 5000;
push(evs, { ts: BB - 50, lvl: 'warn', area: 'system', src: 'router-b', type: 'peer_lost', d: {} });
push(evs, { ts: BB - 40, lvl: 'err', area: 'ports', src: 'lan2', type: 'link_down', d: { dev: 'lan2' } });
push(evs, { ts: BB - 40, lvl: 'err', area: 'ports', src: 'lan4', type: 'link_down', d: { dev: 'lan4' } });
push(evs, { ts: BB + 8, lvl: 'warn', area: 'ports', src: 'lan2', type: 'link_up', d: { dev: 'lan2', dur: 48 } });
send([ { q: 1, e: { ts: BB, lvl: 'warn', area: 'system', src: 'router', type: 'router_reboot', d: { boot: BB, last: BB - 55 } } } ], 2);
eq('B restarted: A\'s port towards it is its restart, not a fault', [ evs[1].lvl, evs[1].d.peer, evs[3].lvl, evs[3].d.peer ], [ 'info', 'router-b', 'info', 'router-b' ]);
eq('B restarted: so is "stopped reporting"', [ evs[0].lvl, evs[0].d.peer ], [ 'info', 'router-b' ]);
eq('B restarted: another port that did not come back is left alone', [ evs[2].lvl, evs[2].d.peer ], [ 'err', null ]);

/* ---- B lost its power for a moment (21.12): A's port only blinked, and B,
 * with its log in RAM, does not know its last sign of life */
evs = []; PE = [];
let NW = time();
send([ { q: 1, e: { ts: NW - 5, lvl: 'info', area: 'system', src: 'x', type: 'monitor_start', d: {} } } ], 3);
push(evs, { ts: NW - 1000, lvl: 'warn', area: 'ports', src: 'lan2', type: 'link_flap', d: { dev: 'lan2', n: 1 } });
push(evs, { ts: NW + 2, lvl: 'warn', area: 'ports', src: 'lan2', type: 'link_flap', d: { dev: 'lan2', n: 1 } });
push(evs, { ts: NW + 3, lvl: 'warn', area: 'iptv', src: 'eth1', type: 'link_flap', d: { dev: 'eth1', n: 1 } });
push(evs, { ts: NW + 20, lvl: 'warn', area: 'ports', src: 'lan2', type: 'link_flap', d: { dev: 'lan2', n: 1 } });
push(evs, { ts: NW + 20, lvl: 'warn', area: 'ports', src: 'lan4', type: 'link_flap', d: { dev: 'lan4', n: 1 } });
send([ { q: 1, e: { ts: NW + 10, lvl: 'warn', area: 'system', src: 'router', type: 'router_reboot', d: { boot: NW + 10, last: null, ram: true } } } ], 4);
let fl = filter(evs, (x) => x.type == 'link_flap');
eq('B restarted: the blinks of its port are its restart', [ fl[1].lvl, fl[1].d.peer, fl[3].lvl, fl[3].d.peer ], [ 'info', 'router-b', 'info', 'router-b' ]);
eq('... not a blink long before, the ISP\'s port, or another port after its boot', map([ fl[0], fl[2], fl[4] ], (x) => x.d.peer), [ null, null, null ]);

/* ---- B's bitrate "dropped": A saw the channel changed */
PE = []; CHAN = NW - 16;
send([ { q: 2, e: { ts: NW, lvl: 'warn', area: 'iptv', src: 'stream', type: 'stream_dip', d: { kbps: 3600, avg: 10800 } } },
	{ q: 3, e: { ts: NW + 600, lvl: 'warn', area: 'iptv', src: 'stream', type: 'stream_dip', d: { kbps: 3600, avg: 10800 } } } ], 4);
eq('B: a dip right after a channel change is information', [ PE[0].lvl, PE[0].d.main ], [ 'info', 'zap' ]);
eq('B: a dip at another time stays a warning', [ PE[1].lvl, PE[1].d.main ], [ 'warn', null ]);

/* ---- the dip came first, A's tick that notices the change after it */
evs = []; PE = []; CHAN = NW - 4000;
send([ { q: 4, e: { ts: NW, lvl: 'warn', area: 'iptv', src: 'stream', type: 'stream_dip', d: { kbps: 3600, avg: 10800 } } } ], 4);
eq('B: the change is not known yet', PE[0].lvl, 'warn');
CFG.peer = { role: 'receive' };
peer_zap(NW + 6);
eq('B: known a few seconds later', [ PE[0].lvl, PE[0].d.main ], [ 'info', 'zap' ]);

/* ---- times inside an entry move with the clock too */
evs = [ { ts: 100, type: 'link_flap', d: { at: [ 100, 103 ] }, _fix: clk_fields('link_flap', {}) },
	{ ts: 110, type: 'errors', d: { from: 105 }, _fix: clk_fields('errors', {}) },
	{ ts: 120, type: 'speed_change', d: { from: 1000, to: 100 }, _fix: clk_fields('speed_change', {}) } ];
clk_fix_events(5000);
eq('clock step: when the link blinked', evs[0].d.at, [ 5100, 5103 ]);
eq('clock step: errors counted since', [ evs[1].ts, evs[1].d.from ], [ 5110, 5105 ]);
eq('clock step: a link speed is no time', [ evs[2].ts, evs[2].d.from ], [ 5120, 1000 ]);

/* ---- received while this router's clock is not set yet: moved with it */
evs = []; PE = [];
UNTRUSTED = true;
send([ { q: 1, e: { ts: REAL, lvl: 'info', area: 'iptv', src: 'stream', type: 'stream_start', d: {} } } ], 5, REAL + STEP);
eq('copy taken into the old clock', PE[0].ts, REAL - STEP);
eq('and moved with it at the step', [ clk_fix_events(STEP), PE[0].ts ], [ 1, REAL ]);

/* ---- B started without a clock, 2 h behind: what its last run noted with the
 * right clock is not moved, what this run noted is */
UNTRUSTED = false; evs = []; PE = [];
const OFF = 7200, NB = time();
let pk = (x) => peer_fit({ q: 1, e: x }).e;
{
	/* a freeze with a long slice of the IGMP journal: the verdict and the times get through */
	let jr = [];
	for (let i = 0; i < 12; i++) push(jr, [ i - 9.5, 'R', '239.100.100.10' + i, i, null ]);
	let ev = { q: -1.7, rep: 1.0, ans: 0.7, lim: 1.0, on: 0, off: 0 };
	let big = { ts: 1700000000, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: { kbps: 10, avg: 8000, who: 'isp_q', up: 'gone', ev, jr, note: join('', map(jr, () => 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx')) } };
	let e = pk(big);
	eq('too big: verdict and times kept, nothing "cut"', [ e.d.who, e.d.ev, e.d.cut ], [ 'isp_q', ev, null ]);
	ok('the journal shortened, the entries nearest the stop kept', length(e.d.jr) > 0 && length(e.d.jr) < 12 && length(filter(e.d.jr, (x) => x[0] == -0.5)) == 1);
	ok('fits a datagram', length(sprintf('%J', { q: 1, e })) <= 1100);
	eq('the entry here is whole', length(big.d.jr), 12);
	big.d.note += big.d.note;
	e = pk(big);
	eq('no room for the journal at all', [ e.d.who, e.d.ev, e.d.jr, e.d.cut ], [ 'isp_q', ev, null, null ]);
}
let gone = pk({ ts: NB - 90, lvl: 'info', area: 'system', src: 'collector', type: 'data_gap', d: { from: NB - 90, to: NB - 10 - OFF, len: 80 - OFF, why: 'reboot' }, _fix: clk_fields('data_gap', { why: 'reboot' }) });
let rb = pk({ ts: NB - 40 - OFF, lvl: 'warn', area: 'system', src: 'router', type: 'router_reboot', d: { boot: NB - 40 - OFF, last: NB - 90 }, _fix: clk_fields('router_reboot', {}) });
send([ { q: 1, e: rb }, { q: 2, e: gone } ], 6, NB - OFF);
eq('B without a clock: its restart, up since', [ PE[0].ts, PE[0].d.boot, PE[0].d.last ], [ NB - 40, NB - 40, NB - 90 ]);
eq('B without a clock: the gap is where it was', [ PE[1].ts, PE[1].d.from, PE[1].d.to, PE[1].d.len ], [ NB - 90, NB - 90, NB - 10, 80 ]);
/* a clock that is always off (no NTP): all of it is moved, a speed is no time */
PE = [];
send([ { q: 3, e: { ts: NB - OFF, lvl: 'info', area: 'system', src: 'collector', type: 'data_gap', d: { from: NB - 60 - OFF, to: NB - OFF, len: 60 } } },
	{ q: 4, e: { ts: NB - OFF, lvl: 'warn', area: 'ports', src: 'lan3', type: 'speed_change', d: { from: 1000, to: 100 } } } ], 6, NB - OFF);
eq('B always 2 h behind: the whole gap', [ PE[0].d.from, PE[0].d.to ], [ NB - 60, NB ]);
eq('B always 2 h behind: a link speed is no time', [ PE[1].ts, PE[1].d.from ], [ NB, 1000 ]);

/* ---- the state "no NTP client" is not logged again after every restart */
eq('ntp_off is a state', [ STATE_FAMILY.ntp_off, STATE_FAMILY.ntp_sync ], [ 'N', 'N' ]);
/* ---- every moment of an entry follows the clock's step */
eq('times moved with the clock', [ clk_fields('igmp_noquery', {}), clk_fields('dhcp_expired', {}), clk_fields('peer_lost', {}) ],
	[ [ 'ts', 'd.since' ], [ 'ts', 'd.last' ], [ 'ts', 'd.last' ] ]);

done('test_boot');
