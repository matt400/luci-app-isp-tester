'use strict';

/* what goes out of a decoder's port against what came in from the ISP */

import * as fs from 'fs';
import { eq, done } from './t.uc';
import { VARDIR, mono } from '../../root/usr/share/isp-tester/lib/common.uc';
import { ow_compare, ow_init, ow_event, ow_tick, ow_out } from '../../root/usr/share/isp-tester/lib/outwatch.uc';

const A = '239.1.1.1', B = '239.1.1.2';
let L = (s, m, o) => ({ s, k: 'L', grp: A, m, ms: 20, n: 5, rtp: 0, ...(o ?? {}) });
let cmp = (i, o, more) => map(ow_compare({ mono: 1000, loss: i, ...(more?.I ?? {}) }, { loss: o }, { seen: {}, m0: 900 }, more?.left ?? (() => false)), (x) => x.s);
eq('the same loss on both sides: before the router', cmp([ L(9, 950) ], [ L(1, 950.03) ]), []);
eq('only on the way out: inside the router', cmp([ L(9, 950) ], [ L(1, 950.03), L(2, 960) ]), [ 2 ]);
eq('another channel lost then: no excuse', cmp([ L(9, 960, { grp: B }) ], [ L(2, 960) ]), [ 2 ]);
eq('not over yet, or later than the last look at what comes in', cmp([], [ L(1, 960, { o: 1 }), L(2, 999.8) ]), []);
eq('just begun to listen; a pause without a loss', cmp([], [ L(1, 901), L(2, 960, { k: 'G' }) ]), []);
eq('the decoder left the channel then', cmp([], [ L(1, 960) ], { left: (g, a, b) => g == A && a <= 955 && b >= 955 }), []);

/* ---- the whole of it: a second helper on the port, for a while after a freeze */
let evs = [], started = [], watch = { [A]: [ 'lan1' ] }, I = null;
let spawn = (cmd, args) => { push(started, join(' ', args)); return { pid: () => 1 }; };
let cfg = { iptv: { vlan: 10, quality: true, out_check: true } };
ow_init({ cfg, helper: '/x/tsmon', spawn, emit: (lvl, area, src, type, d) => push(evs, { lvl, src, type, d }), watched: () => watch, chn_name: () => 'TV A', in_state: () => I, left: () => false, port_drops: () => 7 });
ow_tick(false);
eq('not without a reason', started, []);
ow_event({ type: 'ts_errors', lvl: 'info' });
ow_event({ type: 'stream_stall', lvl: 'err', host: 'router2' });
ow_tick(false);
eq('nor for a note or the second router\'s freeze', started, []);
ow_event({ type: 'stream_stall', lvl: 'err' });
ow_tick(false);
eq('after a freeze: what goes out of the port, IPTV VLAN only', started, [ `-i lan1 -v 10 -u -d out -g 0 -o ${VARDIR}/tsmon.out.lan1.json` ]);
let t = mono(), O = (loss, idle) => fs.writefile(`${VARDIR}/tsmon.out.lan1.json`, sprintf('%J', { mono: t, drops: 0, groups: idle == null ? [] : [ { grp: A, idle } ], loss }));
global.ISPT_SKIP = 20;
t = mono();
I = { mono: t, drops: 0, groups: [ { grp: A, idle: 0 } ], loss: [] };
O([], null);
ow_tick(false);
eq('the chip forwards it by itself: no data, not "lost"', [ ow_out()[0].res, evs ], [ 'nodata', [] ]);
O([], 0);
ow_tick(false);
eq('it goes out', [ ow_out()[0].res, ow_out()[0].lost ], [ 'seen', 0 ]);
O([ L(1, t - 5) ], 0);
ow_tick(false);
eq('a loss of the router\'s own', map(evs, (e) => [ e.type, e.src, e.d.n, e.d.times, e.d.drops ]), [ [ 'out_loss', 'lan1', 5, 1, 0 ] ]);
I.drops = 50;
O([ L(1, t - 5), L(2, t - 4) ], 0);
ow_tick(false);
eq('the helper lost some itself: proves nothing', [ length(evs), ow_out()[0].lost ], [ 1, 1 ]);
global.ISPT_SKIP = 700;
ow_tick(false);
eq('over after ten minutes', [ ow_out(), fs.stat(`${VARDIR}/tsmon.out.lan1.json`) ], [ null, null ]);
ow_tick(true);
eq('and as long as a change is tried', length(started), 2);

done('test_outwatch');
