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


/* ---- rtl83xx: OpenWrt 24.10 (files-6.6) has no get_stats64, 25.12 has */
ok('rtl83xx: sysfs is right from 6.12 only', !sysfs_hw('rtl83xx', kver('6.6.93')) && sysfs_hw('rtl83xx', kver('6.12.60')));
let r = counters('rtl83xx', parse_stats('     ifInOctets: 70\n     ifOutOctets: 90\n     CRCAlignErrors: 4\n     .3InPauseFrames: 5\n     .3OutPauseFrames: 6\n     Fragments: 1\n     DropEvents: 2\n     ifOutMulticastPkts: 8\n'), null);
eq('rtl83xx 24.10: errors, pause, bytes', [ r.crc_rx, r.err_rx, r.pause_rx, r.pause_tx, r.dropb_rx, r.rx_bytes, r.tx_bytes, r.mc_tx ], [ 4, 1, 5, 6, 2, 70, 90, 8 ]);


/* ---- whose sysfs rx_errors / tx_errors are not the line errors */
eq('errors from the chip: mt7530 from 6.16, rtl8365mb', [ DRIVERS.mt7530.lerr, DRIVERS.rtl8365mb.lerr ], [ true, true ]);


eq('CRC errors only in ethtool', [ DRIVERS.mvneta.lcrc, DRIVERS.mvpp2.lcrc, DRIVERS.bgmac.lcrc ], [ true, true, true ]);


/* ---- 6.16: packets by kind and pause frames only in the standard
 * statistics, read once a minute */
let ans = { '-i lan1': 'driver: dsa\n', '-S lan1': 'NIC statistics:\n     TxDrop: 0\n     RxCrcErr: 0\n' };
let std = (mc, uc, pause) => { ans['-S lan1 --all-groups'] = `Standard stats for lan1:\neth-mac-FramesTransmittedOK: ${mc + uc}\neth-mac-MulticastFramesXmittedOK: ${mc}\neth-mac-BroadcastFramesXmittedOK: 0\neth-ctrl-MACControlFramesReceived: ${pause}\n`; };
pq_init({ run: (a) => ans[a], iv: 10, kv: kver('6.16.2'), rd: () => '0', swdrv: () => 'mt7530-mdio', phys: () => true, dsa: () => true });
std(1000, 1000, 0);
let p0 = pq_read('lan1', true), p1 = pq_read('lan1', true), d1 = pq_delta(p1, p0);
eq('6.16: no share before the second minute', [ d1.mc_tx, d1.uc_tx ], [ null, null ]);
std(1900, 1100, 60);
pq.ports.lan1.std_m -= 60;
let p2 = pq_read('lan1', true), d2 = pq_delta(p2, p1);
eq('6.16: the minute: packets by kind, pause', [ d2.mc_tx, d2.uc_tx, d2.pause_rx ], [ 900, 100, 60 ]);
ok('6.16: these pause frames came in 60 s, not in this interval', p2.pause_dt >= 60);
let p3 = pq_read('lan1', true), d3 = pq_delta(p3, p2);
eq('6.16: the share holds until the next minute, the pause frames are not counted again', [ d3.mc_tx, d3.uc_tx, d3.pause_rx ], [ 900, 100, 0 ]);
eq('... and those are of this interval', p3.pause_dt, null);

done('test_review28b_06');
