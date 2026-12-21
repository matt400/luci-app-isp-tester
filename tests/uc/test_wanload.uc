'use strict';

/* the WAN load in the seconds of a ping loss (lib/wan.uc, D1) */

import { eq, ok, done } from './t.uc';
import { wl, wl_tick, wan_load_at, wan_init, wan_shift, bloat, bloat_target, targets } from '../../root/usr/share/isp-tester/lib/wan.uc';

wan_init({ cfg: { interval: 10, wan: { down_mbit: 100, up_mbit: 20, bloat_load: 70, bloat: true } }, emit: () => null });

/* readings a second apart: an idle line, then a full download */
let T = 1700000000;
wl.ring = [];
for (let i = 0; i < 30; i++) push(wl.ring, [ T + i, 2e6, 0.5e6 ]);
for (let i = 30; i < 60; i++) push(wl.ring, [ T + i, 95e6, 3e6 ]);

let idle = wan_load_at(T, T + 29);
eq('idle line', [ idle.max, idle.idle, idle.full, idle.n ], [ 3, true, false, 30 ]);
let full = wan_load_at(T + 30, T + 59);
eq('full download', [ full.max, full.full, full.dir, full.rx_mbit ], [ 95, true, 'down', 95 ]);
let mixed = wan_load_at(T + 20, T + 40);
ok('a reading that covers both: the busiest second counts', mixed.full && mixed.avg < mixed.max);
eq('no readings in the window', wan_load_at(T + 1000, T + 1030), null);

/* upload direction */
wl.ring = [ [ T, 1e6, 19e6 ] ];
eq('a full upload', wan_load_at(T, T).dir, 'up');

/* the clock is set: the readings move with it */
wan_shift(3600);
eq('clock step: the load of those seconds is still found', wan_load_at(T + 3600, T + 3600)?.n, 1);
wan_shift(-3600);

/* a target that is this router's own address measures no buffer */
targets['192.0.2.1'] = { host: '192.0.2.1', active: true, own: true, fam: 4, res: { rtt: 0.1 } };
targets['198.51.100.1'] = { host: '198.51.100.1', active: true, fam: 4, res: { rtt: 9 } };
eq('bufferbloat is not judged on the own address', bloat_target()?.host, '198.51.100.1');

/* the speed not known (nothing set, nothing learned): Mbit/s only */
wan_init({ cfg: { interval: 10, wan: { down_mbit: 0, up_mbit: 0, bloat_load: 70 } }, emit: () => null });
bloat.peak_rx = 0; bloat.peak_tx = 0;
let u = wan_load_at(T, T);
eq('unknown line speed: no %, no verdict', [ u.max, u.idle, u.full, u.tx_mbit ], [ null, false, false, 19 ]);

/* the 1 s reader: rates from the counters */
let B = { rx: 0, tx: 0 };
wl.rd = (dev, k) => (k == 'rx_bytes') ? B.rx : B.tx;
wl.ring = []; wl.prev = null;
wl_tick('eth1');
wl.prev.m -= 1;
B.rx += 12500000;
wl_tick('eth1');
ok('one reading: ~100 Mbit/s down', length(wl.ring) == 1 && wl.ring[0][1] > 99e6 && wl.ring[0][1] <= 100e6);
wl_tick('pppoe-wan');
eq('another device: starts over, no jump', length(wl.ring), 1);

done('test_wanload');
