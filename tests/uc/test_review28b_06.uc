'use strict';

/* fixes of review round 28 (second pass), area 06: counter names checked
 * against the kernel sources (v6.6, v6.12, v6.16) */

import { eq, ok, done } from './t.uc';
import { DRIVERS, parse_stats, driver_id, kver, sysfs_hw, counters } from '../../root/usr/share/isp-tester/lib/portdrv.uc';
import { pq, pq_init, pq_read, pq_delta, pq_forget } from '../../root/usr/share/isp-tester/lib/portq.uc';

/* ---- b53: the 58xx table (b53_mibs_58xx) has names of its own */
let b = counters('b53', { TxUnicastPKts: 10, TxMulticastPkts: 30, TxDeferredCollision: 4, TxCollisions: 1, RxDropPkts: 2, RxDiscard: 700 }, null);
eq('b53 58xx: unicast sent, half-duplex symptoms', [ b.uc_tx, b.coll ], [ 10, 5 ]);
eq('b53 58xx: discarded by the forwarding process is no lack of room', [ b.dropb_rx, b.drop_rule ], [ 2, 700 ]);
eq('b53: RxDiscarded in the other tables', counters('b53', { RxDiscarded: 9 }, null).drop_rule, 9);


/* ---- mvneta: pause frames received */
eq('mvneta: good_fc_received', counters('mvneta', { good_fc_received: 3, bad_fc_received: 8, fc_sent: 1 }, null).pause_rx, 3);

done('test_review28b_06');
