'use strict';

/* the router's own queues (lib/qdisc.uc): tc -s qdisc of the WAN device */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { qd, qdisc_parse, qdisc_devs, qdisc_tick } from '../../root/usr/share/isp-tester/lib/qdisc.uc';

const FX = 'tests/fixtures/tc';
function fx(n) { return fs.readfile(`${FX}/${n}`); }

let c = qdisc_parse(fx('cake-wan.txt'));
eq('cake root (SQM upload): drops, overlimits, backlog', [ c.kind, c.dropped, c.overlimits, c.backlog_p, c.backlog_b ], [ 'cake', 1234, 55012, 2, 3028 ]);
let m = qdisc_parse(fx('mq-fq_codel.txt'));
eq('mq root: its own counters, the children are not added again', [ m.kind, m.dropped ], [ 'mq', 12 ]);
eq('noqueue (a DSA port): nothing', qdisc_parse(fx('noqueue.txt')), null);
eq('no tc output', qdisc_parse(null), null);
eq('backlog in kilobytes', qdisc_parse('qdisc fq_codel 0: root\n Sent 1 bytes 1 pkt (dropped 0, overlimits 0 requeues 0)\n backlog 15Kb 10p requeues 0\n').backlog_b, 15000);

/* deltas between ticks */
let OUT = { eth1: fx('cake-wan.txt') };
qd.run = (dev) => OUT[dev];
qd.exists = (dev) => dev == 'ifb4eth1';
eq('the WAN device and its SQM ifb twin', qdisc_devs('eth1'), [ 'eth1', 'ifb4eth1' ]);
let r = qdisc_tick([ 'eth1' ]);
eq('first reading: no deltas', r[0].dropped, null);
OUT.eth1 = replace(OUT.eth1, 'dropped 1234, overlimits 55012', 'dropped 1300, overlimits 56000');
r = qdisc_tick([ 'eth1' ]);
eq('drops of the interval', [ r[0].dropped, r[0].overlimits ], [ 66, 988 ]);
/* SQM restarted: another queue, counters from 0 */
OUT.eth1 = replace(replace(OUT.eth1, 'dropped 1300', 'dropped 3'), 'cake 8007', 'cake 8008');
r = qdisc_tick([ 'eth1' ]);
eq('counters started again: no negative jump', r[0].dropped, null);

done('test_qdisc');
