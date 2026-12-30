'use strict';

/* what the viewer says: a frozen picture, and whether a measured freeze was one */

import { eq, ok, done } from './t.uc';
import { now, mono } from '../../root/usr/share/isp-tester/lib/common.uc';
import { um_init, um_take, um_tick } from '../../root/usr/share/isp-tester/lib/usermark.uc';

let t = now(), evs = [], saved = 0, asked = [];
let ev = (dt, type, d, lvl) => ({ ts: t + dt, lvl: lvl ?? 'err', area: 'iptv', src: 'x', type, d: d ?? {} });
um_init({ events: () => evs, save_events: () => { saved++; }, emit: (lvl, area, src, type, d, ts) => push(evs, { ts, lvl, area, src, type, d }),
	measured: (a, b) => { push(asked, [ a - t, b - t ]); return { min: [ 7000 ] }; } });

/* the answer to a freeze that was measured */
evs = [ ev(-500, 'stream_stall'), ev(-300, 'stream_stall'), ev(-300, 'stream_stall', {}), ev(-200, 'stream_resume') ];
evs[2].host = 'router2';
um_take({ ref: t - 300, seen: 'no' }, t);
eq('noted on that freeze, this router\'s', map(evs, (e) => e.d.seen), [ null, 'no', null, null ]);
um_take({ ref: t - 500, seen: '; reboot' }, t);
um_take({ ref: 'x', seen: 'yes' }, t);
um_take('x', t);
eq('nothing else is let through', [ evs[0].d.seen, saved ], [ null, 1 ]);

/* a report with nothing measured, and one with a freeze just before it */
evs = [ ev(-900, 'stream_stall') ];
um_take({ ts: t - 30, what: 'tv_freeze', note: "a\nb" }, t);
eq('logged at once', map(evs, (e) => [ e.type, e.ts - t, e.d.note, e.d.found ]), [ [ 'stream_stall', -900, null, null ], [ 'user_mark', -30, 'a b', null ] ]);
um_tick(false);
eq('looked at when its minute is over', asked, []);
global.ISPT_SKIP = 40;
um_tick(false);
eq('nothing there: not visible on the router, with what was measured', [ evs[1].d.found, evs[1].d.cut, asked[0] ], [ 0, { min: [ 7000 ] }, [ -90, 30 ] ]);
global.ISPT_SKIP = 0;
evs = [ ev(-100, 'stream_stall'), ev(-20, 'ts_errors', {}, 'info') ];
um_take({ ts: t, what: 'tv_pixel' }, t);
um_take({ ts: t, what: 'net_down' }, t);
um_tick(true);
eq('one that was measured; the Internet is none of it', map(filter(evs, (e) => e.type == 'user_mark'), (e) => e.d.found), [ 1, null ]);
um_take({ ts: t + 9999, what: 'tv_freeze' }, t);
eq('a time to come is now', evs[length(evs) - 1].ts, t);

done('test_usermark');
