'use strict';

/* a device in standby whose link comes up every few minutes (lib/standby.uc),
 * its entries here and on the main router */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { VARDIR } from '../../root/usr/share/isp-tester/lib/common.uc';
import { standby_init, sb, sb_clear, sb_up, sb_down, sb_flap, sb_folds, sb_pause, sb_tick, sb_shift } from '../../root/usr/share/isp-tester/lib/standby.uc';
import { peer_init, peer, peer_queue, peer_update, peer_acked, peer_ingest } from '../../root/usr/share/isp-tester/lib/peer.uc';

fs.mkdir(VARDIR);
let evs = [], sent = [];
let put = (e) => { let i = length(evs); while (i > 0 && evs[i - 1].ts > e.ts) i--; splice(evs, i, 0, e); };
let emit = (lvl, area, src, type, d, ts) => { put({ ts, lvl, area, src, type, d }); };
let init = () => standby_init({ events: () => evs, emit, save_events: () => null, peer_update: (e) => push(sent, sprintf('%J', e)) });
let t = 1700000000, down_ev = false;
/* as the collector does it */
let up = (d) => { t += d; if (!sb_up('lan3', t)) emit('info', 'ports', 'lan3', 'link_up', { dev: 'lan3' }, t); };
let down = (d) => { t += d; if (!sb_down('lan3', 'ports', t)) emit('info', 'ports', 'lan3', 'link_down', { dev: 'lan3' }, t); sb_folds('lan3', 'ports'); };
let tick = (d, is_up) => { t += d; let on = sb_tick('lan3', 'ports', is_up, t); if (on) emit('info', 'ports', 'lan3', 'link_up', { dev: 'lan3', dur: on.dur }, on.ts); };
let list = () => map(evs, (e) => [ e.type, e.ts ]);

init();
up(0); let on0 = t;
down(7200); let off = t;
/* 50 cycles, one of them 79 s long */
let first;
for (let i = 0; i < 50; i++) { up(300); first ??= t; down(i == 7 ? 79 : 5); if (i == 1) eq('two cycles are still single entries', length(evs), 6); }
let last = t;
eq('50 cycles: switched off, then one entry', list(), [ [ 'link_up', on0 ], [ 'link_down', off ], [ 'link_standby', first ] ]);
eq('how often, from when to when, the longest', evs[2].d, { dev: 'lan3', id: first, n: 50, from: first, to: last, max: 79 });
sent = [];

ok('pause frames in it belong to it', sb_pause('lan3', 'ports', 3, 0));
eq('counted there', [ evs[2].d.rx, evs[2].d.tx, length(evs) ], [ 3, 0, 3 ]);

/* settings saved in the middle of a cycle */
up(300); t += 4;
init();
tick(1, true);
down(5);
eq('goes on over a restart of the collector', [ evs[2].d.n, evs[2].d.max, length(evs) ], [ 51, 79, 3 ]);
/* it went down while the collector was away */
up(300); init(); tick(20, false);
eq('the link went meanwhile', [ evs[2].d.n, length(evs) ], [ 52, 3 ]);

/* switched on for good */
up(300); let on1 = t;
tick(100, true);
eq('up for 100 s: not known yet', length(evs), 3);
tick(30, true);
eq('up for more than 2 min: its own entry, dated to when it came up', [ evs[3].type, evs[3].ts, evs[3].d.dur ], [ 'link_up', on1, on1 - off ]);
tick(10, true);
eq('once', length(evs), 4);
ok('pause frames are the port\'s own again', !sb_pause('lan3', 'ports', 1, 0));
/* a drop while it is in use */
t += 1000;
ok('a blink in use is no standby', !sb_flap('lan3', 'ports', t, 1, null, true, t + 1));
sb_folds('lan3', 'ports');
down(3600);
eq('off again: logged', evs[length(evs) - 1].type, 'link_down');

/* blinks between two readings */
let n0 = length(evs);
for (let i = 0; i < 4; i++) {
	t += 300;
	if (!sb_flap('lan3', 'ports', t, 1, 2, false, null)) emit('info', 'ports', 'lan3', 'link_flap', { dev: 'lan3', n: 1, down: 1 }, t);
	sb_folds('lan3', 'ports');
}
eq('up for a moment between two readings: folded too', map(slice(evs, n0), (e) => [ e.type, e.d.n ]), [ [ 'link_standby', 4 ] ]);

let series = () => { sb_clear(); evs = []; down(10); for (let i = 0; i < 3; i++) { up(300); down(5); } };
/* on for good just before the series would be over */
series(); up(1750); let on2 = t;
for (let i = 0; i < 20; i++) tick(10, true);
eq('its link_up is not lost', list()[2], [ 'link_up', on2 ]);
/* up for a bit more than 2 min, lost before the next reading */
series(); up(300); on2 = t; tick(118, true); down(7);
eq('up for 125 s: both entries', slice(list(), 2), [ [ 'link_up', on2 ], [ 'link_down', t ] ]);
/* the first cycle right after the switch-off */
sb_clear(); evs = []; down(10); let d0 = t;
up(1); down(3); for (let i = 0; i < 3; i++) { up(300); down(5); }
eq('the link_down before it stays', list()[0], [ 'link_down', d0 ]);
/* a loose plug: in use, a drop of a second every minute */
sb_clear(); evs = []; up(10); t += 500;
for (let i = 0; i < 10; i++) { t += 60; if (!sb_flap('lan3', 'ports', t, 1, null, true, t + 1)) emit('info', 'ports', 'lan3', 'link_flap', { dev: 'lan3' }, t); sb_folds('lan3', 'ports'); }
eq('no standby: every drop', [ length(evs), evs[10].type ], [ 11, 'link_flap' ]);
/* the clock, trusted, was corrected: the entries stay where they are */
series(); sb_shift(-300); t -= 300; up(300); down(5);
eq('a trusted clock set: still one entry', map(filter(evs, (e) => e.type == 'link_standby'), (e) => e.d.n), [ 4 ]);

/* a cycle an hour is no series */
sb_clear(); evs = [];
down(10);
for (let i = 0; i < 5; i++) { up(3600); down(5); }
eq('one an hour: single entries', length(evs), 11);

/* the clock was set during a series */
sb_clear(); evs = [];
down(10);
for (let i = 0; i < 3; i++) { up(300); down(5); }
for (let e in evs) { e.ts += 5000; if (e.d.from) { e.d.from += 5000; e.d.to += 5000; } }
sb_shift(5000); t += 5000;
up(300); down(5);
eq('the clock set meanwhile: still one entry', [ length(evs), evs[1].d.n ], [ 2, 4 ]);

/* ---- the main router: the cycles came one by one, then the series */
let main = [], NOW = time();
let CFG = { warn_window: 900, interval: 10, peer: { role: 'receive', host: '192.0.2.2', port: 5 } };
let store = (e) => { let i = length(main); while (i > 0 && main[i - 1].ts > e.ts) i--; splice(main, i, 0, e); };
peer_init({ cfg: CFG, hostname: 'A', started: () => NOW - 9000, events: () => main, save_events: () => null, store_event: store, emit: () => null,
	isp_side: () => false, own_restart: () => false, untrusted: () => false, chan_changed: () => null, maint_on: () => false });
let q = 0, get = (l) => peer_ingest({ h: 'B', ep: 7, now: time(), iv: 10, ev: map(l, (e) => ({ q: ++q, e })) }, null);
let pe = (dt, type, d) => ({ ts: NOW - 3000 + dt, lvl: 'info', area: 'ports', src: 'lan3', type, d: { dev: 'lan3', ...(d ?? {}) } });
get([ pe(0, 'link_down'), pe(300, 'link_up'), pe(305, 'link_down'), pe(600, 'link_up'), pe(605, 'link_down') ]);
store({ ...pe(400, 'link_up'), src: 'lan3' });     /* this router's own lan3 */
get([ pe(300, 'link_standby', { id: 1, n: 3, from: NOW - 2700, to: NOW - 2095, max: 5 }) ]);
eq('single entries give way to the series', map(filter(main, (e) => e.host), (e) => e.type), [ 'link_down', 'link_standby' ]);
get([ pe(306, 'link_standby', { id: 1, n: 4, from: NOW - 2700, to: NOW - 1795, max: 5 }), pe(1500, 'link_up') ]);
eq('its later state takes the place of the earlier', map(filter(main, (e) => e.host), (e) => [ e.type, e.d.n ]), [ [ 'link_down', null ], [ 'link_standby', 4 ], [ 'link_up', null ] ]);
eq('the port of the same name here is another one', length(filter(main, (e) => !e.host)), 1);

/* ---- the sender: an entry that changes is sent once more, not each time */
CFG.peer.role = 'send';
peer.out = []; peer.ep = 9;
let e = { ts: NOW, type: 'link_standby', src: 'lan3', d: { n: 3 } };
peer_queue(e);
for (let i = 0; i < 20; i++) peer_update(e);
eq('one copy waiting', length(peer.out), 1);
peer_acked({ ep: 9, to: 'A', ack: peer.out[0].q });
eq('confirmed as it was: sent again as it is now', length(peer.out), 1);
peer_acked({ ep: 9, to: 'A', ack: peer.out[0].q });
eq('and that is all', length(peer.out), 0);

done('test_standby');
