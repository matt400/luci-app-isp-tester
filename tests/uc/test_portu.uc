'use strict';

/* use of a port (lib/portu.uc): average, busiest second, multicast share */

import { eq, ok, done } from './t.uc';
import { pu, peak_set, peak_tick, peak_take, peak_wanted, port_use } from '../../root/usr/share/isp-tester/lib/portu.uc';

/* 100 Mbit/s decoder port: 40 Mbit/s on average */
let u = port_use(100, 1e6, 40e6, null, null);
eq('average in % of the link', u.avg, 40);
eq('no 1 s sampling: no peak (not 0)', u.peak, null);
ok('40 % is not full', !u.full);
u = port_use(100, 1e6, 40e6, 97e6, null);
ok('the busiest second at 97 % is full', u.full && u.peak == 97);
eq('a link without a speed: nothing', port_use(-1, 1, 1, null, null), null);
eq('more than the link speed (counter jump): capped', port_use(100, 0, 150e6, null, null).avg, 100);

/* multicast share from the chip's counters of the interval */
eq('multicast share', port_use(100, 0, 1e6, null, { uc_tx: 100, mc_tx: 880, bc_tx: 20 }).mc, 88);
eq('no counters: no share', port_use(100, 0, 1e6, null, { uc_tx: null, mc_tx: 880, bc_tx: 20 }).mc, null);
eq('nothing sent: no share', port_use(100, 0, 0, null, { uc_tx: 0, mc_tx: 0, bc_tx: 0 }).mc, null);

/* which ports get the 1 s peak */
ok('100 Mbit/s, right sysfs: sampled', peak_wanted(true, true, 100));
ok('1 Gbit/s: not', !peak_wanted(true, true, 1000));
ok('chip-only counters: not (would be an ethtool call a second)', !peak_wanted(false, true, 100));
ok('no link: not', !peak_wanted(true, false, 100));

/* the sampler keeps the busiest second and starts over after a take */
let B = { rx: 0, tx: 0 };
pu.rd = (dev, k) => (k == 'rx_bytes') ? B.rx : B.tx;
peak_set([ 'lan1' ]);
peak_tick();
pu.peak.lan1.m -= 1;
B.tx += 5000000;      /* 40 Mbit in 1 s */
peak_tick();
pu.peak.lan1.m -= 1;
B.tx += 1250000;      /* 10 Mbit */
peak_tick();
let pk = peak_take('lan1');
ok('busiest second (~40 Mbit/s)', pk > 39.5e6 && pk <= 40e6);
eq('taken: none until the next second', peak_take('lan1'), null);
peak_set([]);
eq('a port taken off the list is not sampled', peak_take('lan1'), null);

done('test_portu');
