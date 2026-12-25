'use strict';

/* round 29: less noise - a single lost packet, the same loss on both routers,
 * a decoder switched off behind the second router, delivery, zapping back */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { VARDIR, mono } from '../../root/usr/share/isp-tester/lib/common.uc';
import { zap_back, df_trend, iptv_update, iptv_out, dec_off_now, mem, vl, iptv_init, iptv, tsq, igmp, chn, tsm_read, TSQ_STATE } from '../../root/usr/share/isp-tester/lib/iptv.uc';
import { peer_rejudged, peer_init, peer, peer_ingest, peer_local, peer_tick } from '../../root/usr/share/isp-tester/lib/peer.uc';

fs.mkdir(VARDIR);
const A = '239.9.1.1', B = '239.9.1.2';
let evs = [];
let put = (e) => { let i = length(evs); while (i > 0 && evs[i - 1].ts > e.ts) i--; splice(evs, i, 0, e); };
let CFG = { interval: 10, err_cooldown: 60, warn_window: 900, peer: { role: 'off' }, iptv: { quality: true, names: false, dhcp: false, dec_labels: {}, channels: { [A]: 'TV A', [B]: 'TV B' },
	min_kbps: 500, stall_after: 2, idle_after: 60, off_after: 15, dip_pct: 40, svc_kbps: 3000, igmp: false, vlan: null, sample_interval: 1,
	q_warn: 1, q_fail: 30, q_gap: 500, q_repeat: 3, df_warn: 100 } };
let emit = (lvl, area, src, type, d, ts) => { let e = { ts: ts ?? time(), lvl, area, src, type, d: d ?? {} }; put(e); return e; };
iptv_init({ cfg: CFG, emit, recent_level: () => 'ok', events: () => evs, save_events: () => null, querier_none: () => false, querier_query: () => null, querier_router: () => false });

/* ---- one lost packet */
let NOW = time();
let c = {}, seen;
tsq.proc = { pid: () => 77 };
/* the counters of the helper `ago` s ago: { group: [ gaps, packets, pauses ] } more than before */
function rd(ago, add) {
	for (let g, x in (add ?? {})) { let y = c[g] ??= [ 0, 0, 0 ]; y[0] += x[0]; y[1] += x[1]; y[2] += x[2] ?? 0; }
	fs.writefile(TSQ_STATE, sprintf('%J', { pid: 77, ts: time(), up: 9000, drops: 0, groups: map(keys(c), (g, i) => ({ grp: g, id: ord(g, length(g) - 1), age: 900, idle: 0, kbps: 9000,
		cc: c[g][0], lost: c[g][1], tei: 0, gaps: c[g][2], gap_last_ms: c[g][2] ? 700 : 0, av: 'video' })) }));
	tsm_read();
	/* the entries just made happened then */
	for (let e in evs) if (!e.moved) { e.ts -= ago; e.moved = 1; }
	evs = sort(evs, (a, b) => a.ts - b.ts);
	/* (each time: long after the last one, the minute before it is over) */
	tsq.last_ev = {}; tsq.last_lvl = {}; tsq.win = [];
}
function fresh() { evs = []; tsq.q_recent = null; tsq.pend = {}; tsq.last_ev = {}; tsq.last_lvl = {}; tsq.win = []; }
let lv = () => map(filter(evs, (e) => e.type == 'ts_errors'), (e) => e.lvl);
tsq.started = NOW - 9000;
c = { [A]: [ 0, 0, 0 ] }; rd(0);
rd(700, { [A]: [ 1, 1 ] });
eq('one packet lost: noted, no warning', [ lv(), tsq.last.groups[0].lvl, tsq.q_recent?.ts_errors ], [ [ 'info' ], 'ok', null ]);
rd(400, { [A]: [ 1, 2 ] });
eq('again within 15 min: still', lv(), [ 'info', 'info' ]);
rd(100, { [A]: [ 1, 1 ] });
eq('three gaps in 15 min: a warning', [ lv(), tsq.q_recent?.ts_errors != null ], [ [ 'info', 'info', 'warn' ], true ]);
fresh();
rd(2000, { [A]: [ 1, 1 ] }); rd(1000, { [A]: [ 1, 1 ] }); rd(50, { [A]: [ 1, 1 ] });
eq('spread over half an hour: noted each time', lv(), [ 'info', 'info', 'info' ]);
fresh(); rd(0, { [A]: [ 1, 6 ] });
eq('6 packets at once: a warning', lv(), [ 'warn' ]);
fresh(); rd(0, { [A]: [ 40, 90 ] });
eq('many: a fault as before', lv(), [ 'err' ]);
fresh(); rd(0, { [A]: [ 0, 0, 1 ] });
eq('a pause of the stream (q_gap): a warning as before', lv(), [ 'warn' ]);
fresh(); CFG.iptv.q_repeat = 1; rd(0, { [A]: [ 1, 1 ] });
eq('q_repeat 1: each one', lv(), [ 'warn' ]);
CFG.iptv.q_repeat = 3;
fresh(); c[B] = [ 0, 0, 0 ]; rd(0); rd(300, { [A]: [ 1, 1 ], [B]: [ 1, 1 ] }); rd(0, { [A]: [ 1, 1 ], [B]: [ 1, 1 ] });
eq('the same moment on two channels is one', lv(), [ 'info', 'info', 'info', 'info' ]);
/* within the pause between two entries: the third gap is not held back */
fresh();
c = { [A]: [ 0, 0, 0 ] }; tsq.seen = {};
{
	let r1 = (n) => { fs.writefile(TSQ_STATE, sprintf('%J', { pid: 77, ts: time(), up: 9000, drops: 0, groups: [ { grp: A, id: 9, age: 900, idle: 0, kbps: 9000, cc: n, lost: n, tei: 0, gaps: 0, av: 'video' } ] })); tsm_read(); };
	r1(0); r1(1); r1(2);
	eq('the second one waits', lv(), [ 'info' ]);
	r1(3);
	eq('the third makes it a warning at once', map(evs, (e) => [ e.lvl, e.d.cc ]), [ [ 'info', 1 ], [ 'warn', 2 ] ]);
}

/* ---- the same loss seen by both routers */
let PC = { warn_window: 900, interval: 10, peer: { role: 'receive', host: '192.0.2.2', port: 5 } };
let off_seen = false;
peer_init({ cfg: PC, hostname: 'A', started: () => NOW - 9000, events: () => evs, save_events: () => null, store_event: put, emit,
	isp_side: () => false, own_restart: () => false, untrusted: () => false, chan_changed: () => null, maint_on: () => false, dec_off: () => off_seen, zap_back });
let q = 0, get = (l, hb) => peer_ingest({ h: 'B', ep: 7, now: time(), iv: 10, ev: map(l, (e) => ({ q: ++q, e })), hb }, null);
let loss = (dt, lost, grp) => ({ ts: NOW + dt, lvl: 'warn', area: 'iptv', src: 'quality', type: 'ts_errors', d: { grp: grp ?? A, cc: 1, lost, tei: 0, gap: 0 } });
let own = (e) => { put(e); peer_local(e); };
let li = () => map(evs, (e) => [ e.host ?? '-', e.lvl, e.d.lost, e.d.both ]);
evs = [];
own({ ...loss(-20, 1), lvl: 'info' }); get([ loss(-13, 1) ]);
eq('seen here first: one entry', li(), [ [ '-', 'warn', 1, 'B' ] ]);
evs = [];
get([ loss(-20, 2) ]); own(loss(-12, 1));
eq('seen there first: one entry', li(), [ [ '-', 'warn', 1, 'B' ] ]);
evs = [];
own(loss(-20, 1)); get([ loss(-13, 1, B) ]);
eq('another channel: two', length(evs), 2);
evs = [];
own(loss(-60, 1)); get([ loss(-13, 1) ]);
eq('another moment: two', length(evs), 2);
evs = [];
own(loss(-20, 1)); get([ loss(-13, 50) ]);
eq('far more lost there (between the routers): two', length(evs), 2);

/* ---- the delivery getting worse below the limit (24.12: 35 -> 96 ms in 14 min) */
evs = [];
iptv.state = 'playing';
let dt = NOW - 20000, df = (secs, v) => { for (let i = 0; i < secs / 10; i++) { dt += 10; let x = v(i * 10); df_trend({ grp: A, age: 900, df: [ x, x, x + 5 ] }, dt); } };
df(1800, (s) => 13 + (s / 10) % 3);
eq('as usual: nothing', evs, []);
df(840, (s) => 35 + s * 61 / 840);
eq('rises: noted once', map(evs, (e) => [ e.type, e.lvl ]), [ [ 'df_rise', 'info' ] ]);
ok('what it usually is', evs[0]?.d.usual >= 13 && evs[0]?.d.usual <= 16 && evs[0]?.d.df >= 40);
df(900, () => 14); df(840, (s) => 35 + s * 61 / 840);
eq('back, then again: noted again', length(evs), 2);
evs = []; tsq.dfr = null;
df(1800, (s) => 30 + (s / 10) % 5);
eq('a channel that is always at 30 ms: nothing', evs, []);
iptv.state = 'idle';

/* this router's verdict changed a few seconds later: on the second router's entry too */
evs = [ { ts: NOW - 30, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', host: 'B', d: { grp: A, mw: 'q_noans', mup: 'gone' } } ];
peer_rejudged({ ts: NOW - 31, type: 'stream_stall', d: { grp: A, who: 'q_unsure', miss: 'edge', up: 'gone' } });
eq('verdict passed on again', [ evs[0].d.mw, evs[0].d.mmiss ], [ 'q_unsure', 'edge' ]);

/* ---- a decoder behind the second router switched off: this router sees its
 * leave and the stop, the second router only the stop (status red at once) */
evs = [];
CFG.iptv.quality = false;
peer.sk = {};
let hb = (state, lvl) => ({ lvl, iptv: { state, kbps: 15, lvl }, ports: [ { dev: 'lan2', up: true, lvl: 'ok' } ] });
let w0 = time() - 34;
function play(leave, low) {
	/* 30 s of a channel, then `low` s without; the leave comes with the stop */
	iptv.state = 'idle'; iptv.low_m = iptv.low_w = iptv.lv = null; iptv.held = iptv.pend = iptv.zap = iptv.unw = iptv.svc = iptv.svc_q = false;
	w0 = time() - 30 - low;
	CFG.iptv.igmp = true; igmp.seen = false; igmp.groups = []; igmp.hist = [];
	tsq.first = { [A]: { from: w0 - 600, last: w0 } };
	tsq.jrn_on = true; tsq.jrn_t = time(); tsq.jrn_out = w0; tsq.jrn_gaps = [];
	tsq.jrn = [ { ts: w0 - 5, k: 'R', grp: A } ];
	if (leave) push(tsq.jrn, { ts: w0 + 29.6, k: 'L', grp: A });
	chn.db[A] = { name: 'TV A', kind: 'tv', ts: w0 };
	let m0 = mono() - 30 - low;
	for (let i = 0; i < 30 + low; i++) {
		tsq.flow = { ts: time(), groups: [ { grp: A, kbps: (i < 30) ? 8000 : 0, idle: (i < 30) ? 0 : i - 29 } ] };
		iptv_update((i < 30) ? 8000 : 15, m0 + i + 1, w0 + i + 1, m0 + i, w0 + i);
	}
}
play(true, 3);
eq('switched off 3 s ago: nothing plays, no entry yet', [ iptv_out(null).state, iptv_out(null).level, filter(map(evs, (e) => e.type), (x) => x != 'stream_start') ], [ 'idle', 'ok', [] ]);
get([], hb('stalled', 'fail'));
off_seen = dec_off_now();
eq('the second router\'s red status is that', [ peer_tick(null).level, peer_tick(null).reasons ], [ 'ok', [] ]);
evs = [];
play(true, 1);
ok('also in the first second, before anything is decided', dec_off_now());
tsq.jrn_t = time();
mem.ts = time(); mem.hosts = { 'aa:bb:cc:dd:ee:02': { groups: { [A]: time() - 40 } } };
ok('another decoder still watches it: a freeze', !dec_off_now());
mem.hosts = null;
/* a freeze: no leave */
evs = [];
play(false, 3);
ok('a freeze is no switch-off', !dec_off_now());
off_seen = dec_off_now();
eq('the second router\'s red status counts at once', [ peer_tick(null).level, peer_tick(null).reasons ], [ 'fail', [ { c: 'peer_level', name: 'B', lvl: 'fail' } ] ]);
/* the channel plays here, only the second router froze */
play(false, 0);
off_seen = dec_off_now();
eq('a freeze of the second router alone', [ off_seen, peer_tick(null).level ], [ false, 'fail' ]);
/* a decoder went off here, but a port of the second router is down too */
off_seen = true;
get([], { ...hb('stalled', 'fail'), ports: [ { dev: 'wan', up: false, lvl: 'fail' } ] });
eq('its port down is a fault of its own', peer_tick(null).level, 'fail');

/* ---- zapped away and back behind a second router that does not see the leave */
{
	let ask = (dt) => { let e = loss(dt, 194); e.lvl = 'info'; e.d.ask = 1; e.d.win = 10; e.d.gap = 2342; return e; };
	let jr = (l) => { tsq.jrn_on = true; tsq.jrn_t = time(); tsq.jrn = map(l, (x) => ({ ts: NOW + x[0], k: x[1], grp: A })); };
	PC.iptv = { quality: true };
	evs = []; jr([ [ -20, 'L' ], [ -16.5, 'R' ] ]);
	get([ ask(-13) ]);
	eq('this router saw it left and chosen again: no loss', evs, []);
	jr([ [ -60, 'R' ] ]);
	get([ ask(-13) ]);
	eq('it did not, and lost nothing itself: lost between the routers', map(evs, (e) => [ e.lvl, e.host, e.d.ask ]), [ [ 'warn', 'B', null ] ]);
	own(loss(-10, 190));
	eq('this router lost them too: one entry', li(), [ [ '-', 'warn', 190, 'B' ] ]);

	/* what the second router itself says */
	fresh(); CFG.iptv.quality = true; CFG.peer.role = 'send'; tsq.jrn_out = null; tsq.jrn_on = false; igmp.hist = [];
	c = { [A]: [ 0, 0, 0 ] }; tsq.seen = {}; rd(0);
	rd(0, { [A]: [ 20, 194, 1 ] });
	eq('a loss with a pause: noted, the main router judges', map(evs, (e) => [ e.lvl, e.d.ask ]), [ [ 'info', 1 ] ]);
	fresh(); rd(0, { [A]: [ 20, 194 ] });
	eq('without a pause: a warning of its own', map(evs, (e) => [ e.lvl, e.d.ask ]), [ [ 'warn', null ] ]);
	CFG.peer.role = 'off';
	fresh(); rd(0, { [A]: [ 20, 194, 1 ] });
	eq('the main router: a warning', map(evs, (e) => [ e.lvl, e.d.ask ]), [ [ 'warn', null ] ]);
}

done('test_round29');
