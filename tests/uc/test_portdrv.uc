'use strict';

/* port counters per driver (lib/portdrv.uc, lib/portq.uc) on real ethtool output */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { parse_stats, std_counters, driver_id, kver, sysfs_hw, counters, missing, raw_interesting } from '../../root/usr/share/isp-tester/lib/portdrv.uc';
import { pq, pq_init, pq_read, pq_delta, pq_sum, pq_forget, link_news, link_parse } from '../../root/usr/share/isp-tester/lib/portq.uc';

const FX = 'tests/fixtures/ethtool';
function fx(n) { return fs.readfile(`${FX}/${n}`); }

/* ---- mt7531, OpenWrt 25.12 (6.12): software DSA block first, then the MIB */
let raw = parse_stats(fx('mt7531-6.12-lan-decoder.txt'));
eq('the software tx_bytes is kept apart', raw.tx_bytes, 0);
eq('the chip\'s TxBytes', raw.TxBytes, 100734221946);
eq('mt7530 by the switch driver', driver_id('dsa', 'mt7530-mdio mediatek,mt7531', raw), 'mt7530');
eq('mt7530 by compatible only', driver_id('dsa', 'mediatek,mt7988-switch', null), 'mt7530');
eq('mt7530 by its counter names', driver_id('dsa', '', raw), 'mt7530');
let c = counters('mt7530', raw, null);
eq('bitrate from TxBytes, never the software tx_bytes', c.tx_bytes, 100734221946);
eq('multicast share counters', [ c.uc_tx, c.mc_tx, c.bc_tx ], [ 120334, 73411902, 5210 ]);
eq('no IGMP suppression counter on mt7530', c.igmp_supp, null);
eq('nothing missing on mt7530 6.12', missing(c), []);

let c2 = counters('mt7530', parse_stats(fx('mt7531-6.12-lan-decoder-2.txt')), null);
eq('CRC', c2.crc_rx - c.crc_rx, 2);
eq('other rx errors = align + frag + jabber', c2.err_rx - c.err_rx, 1);
eq('pause received', c2.pause_rx - c.pause_rx, 3);
eq('TxDrop = no room in the switch', c2.dropb_tx - c.dropb_tx, 5);
eq('ingress / ARL drops are a rule, apart', c2.drop_rule - c.drop_rule, 7);
ok('RxFiltering is no error and no drop', c2.err_rx == 1 && c2.dropb_rx == 0);

let up = counters('mt7530', parse_stats(fx('mt7531-6.12-wan.txt')), null);
eq('uplink: millions of RxFiltering count nowhere', [ up.crc_rx, up.err_rx, up.dropb_rx, up.drop_rule ], [ 0, 0, 0, 0 ]);

let cl = counters('mt7530', parse_stats(fx('mt7531-6.12-lan-collisions.txt')), null);
eq('half-duplex symptoms: deferred + collision + late', cl.coll, 25);

/* sysfs of mt7530 is right only from 6.16 */
ok('6.6: sysfs is the software counters', !sysfs_hw('mt7530', kver('6.6.73')));
ok('6.12: still', !sysfs_hw('mt7530', kver('6.12.112')));
ok('6.16: get_stats64', sysfs_hw('mt7530', kver('6.16.1')));
ok('qca8k / b53 / mv88e6xxx: no', !sysfs_hw('qca8k', kver('6.12.1')) && !sysfs_hw('b53', kver('6.12.1')) && !sysfs_hw('mv88e6xxx', kver('6.12.1')));
ok('rtl8365mb, mtk_eth_soc: yes', sysfs_hw('rtl8365mb', kver('6.6.1')) && sysfs_hw('mtk_eth', kver('6.6.1')));

/* ---- 6.16: pause only in the standard eth-ctrl group */
let r16 = parse_stats(fx('mt7531-6.16-lan.txt'));
let c16 = counters('mt7530', r16, null);
eq('6.16 without ethtool-full: pause is no data', [ c16.pause_rx, c16.pause_tx ], [ null, null ]);
eq('6.16: missing named', missing(c16), [ 'pause_rx', 'pause_tx' ]);
let std = std_counters(parse_stats(fx('mt7531-6.16-lan-std.txt')));
eq('standard stats: pause from eth-ctrl', [ std.pause_rx, std.pause_tx ], [ 6, 11 ]);
eq('standard stats: FCS', std.crc_rx, 4);
eq('standard stats: unicast = all - mc - bc', std.uc_tx, 73537446 - 73411902 - 5210);
c16 = counters('mt7530', r16, std);
eq('6.16 with ethtool-full: pause filled in', [ c16.pause_rx, c16.pause_tx ], [ 6, 11 ]);
eq('the driver\'s own CRC wins over the standard one', c16.crc_rx, 0);
let pa = std_counters(parse_stats(fx('pause-I-a.txt')));
eq('ethtool -I -a', [ pa.pause_rx, pa.pause_tx ], [ 4, 21 ]);

/* ---- mtk_eth_soc (eth1, ISP port) */
let e1 = parse_stats(fx('mtk-eth1.txt'));
eq('mtk_eth_soc by ethtool -i', driver_id('mtk_soc_eth', null, null), 'mtk_eth');
let ce = counters('mtk_eth', e1, null);
eq('eth1: old FCS errors are there (counted since boot)', ce.crc_rx, 7);
eq('eth1: pause only received', [ ce.pause_rx, ce.pause_tx ], [ 0, null ]);
eq('eth1: overflow', ce.dropb_rx, 0);
let e1c = { ...e1, rx_checksum_errors: 7 };
let cc = counters('mtk_eth', e1c, null);
eq('eth1: bad IP/UDP checksums (sysfs rx_errors) are no line error', [ cc.err_rx, cc.csum_rx ], [ 0, 7 ]);

/* ---- other switches */
let q = counters('qca8k', parse_stats(fx('qca8k.txt')), null);
eq('qca8k', [ q.crc_rx, q.err_rx, q.dropb_rx, q.rx_bytes, q.tx_bytes, q.mc_tx ], [ 3, 1, 2, 500000, 90000000, 40000 ]);
eq('qca8k: Filtered is no drop', q.drop_rule, null);
let b = counters('b53', parse_stats(fx('b53.txt')), null);
eq('b53', [ b.crc_rx, b.pause_tx, b.dropb_tx, b.rx_bytes, b.tx_bytes ], [ 5, 2, 1, 120000, 800000 ]);
let mv = counters('mv88e6xxx', parse_stats(fx('mv88e6xxx.txt')), null);
eq('mv88e6xxx', [ mv.crc_rx, mv.pause_tx, mv.rx_bytes, mv.tx_bytes, mv.mc_tx ], [ 6, 1, 777, 99999, 88 ]);
eq('mv88e6xxx: in_filtered is no drop', mv.dropb_rx, 0);
let rt = counters('rtl8365mb', parse_stats(fx('rtl8365mb.txt')), null);
eq('rtl8365mb', [ rt.crc_rx, rt.igmp_supp, rt.mc_tx ], [ 1, 3, 40 ]);
eq('rtl8365mb by compatible', driver_id('dsa', 'realtek-mdio realtek,rtl8365mb', null), 'rtl8365mb');

/* ---- a driver nobody checked */
let un = parse_stats(fx('unknown-driver.txt'));
eq('unknown driver', driver_id('xyz_eth', null, un), null);
eq('unknown: the names worth showing', raw_interesting(un), { port_rx_crc: 4, tx_pause_ctrl: 1 });

/* ---- portq: the source per port, one ethtool call per read */
let calls = [], files = {}, sys = {};
function run(args) {
	push(calls, args);
	let m = match(args, /^(-i|-S|-I -a) ([a-z0-9]+)( --all-groups)?$/);
	return m ? files[`${m[1]}|${m[2]}${m[3] ? '|std' : ''}`] : null;
}
pq_init({ run, iv: 10, kv: kver('6.12.112'), rd: (dev, f) => sys[`${dev}/${f}`], swdrv: () => 'mt7530-mdio mediatek,mt7531',
	phys: (dev) => dev != 'pppoe', dsa: (dev) => match(dev, /^lan/) != null });
files['-i|lan2'] = fx('ethtool-i-dsa.txt');
files['-S|lan2'] = fx('mt7531-6.12-lan-decoder.txt');
files['-i|eth1'] = fx('ethtool-i-mtk.txt');
files['-S|eth1'] = fx('mtk-eth1.txt');
sys['lan2/statistics/rx_crc_errors'] = '0';
sys['lan2/statistics/tx_bytes'] = '0';
sys['eth1/statistics/rx_crc_errors'] = '7';
sys['eth1/statistics/rx_bytes'] = '412339980112';
sys['eth1/statistics/tx_bytes'] = '1203311990';

let r = pq_read('lan2');
eq('lan2: ethtool, mt7530, sysfs not trusted', [ r.src, r.id, r.sysfs ], [ 'ethtool', 'mt7530', false ]);
eq('lan2: bytes from the chip', r.c.tx_bytes, 100734221946);
calls = [];
let r_again = pq_read('lan2');
eq('a second ask within the interval: no ethtool call', calls, []);
ok('the same reading', r_again === r);
files['-S|lan2'] = fx('mt7531-6.12-lan-decoder-2.txt');
let r2 = pq_read('lan2', true);
eq('one ethtool -S per read', calls, [ '-S lan2' ]);
let d = pq_delta(r2, r);
eq('deltas', [ d.crc_rx, d.err_rx, d.pause_rx, d.dropb_tx, d.drop_rule ], [ 2, 1, 3, 5, 7 ]);
eq('error sum', pq_sum(d, [ 'crc_rx', 'err_rx', 'err_tx' ]), 3);
eq('no data stays no data in a sum', pq_sum({ a: null }, [ 'a' ]), null);

/* the counters started again (driver reloaded): 0, not a negative jump */
files['-S|lan2'] = fx('mt7531-6.12-lan-decoder.txt');
let r3 = pq_read('lan2', true);
eq('counter reset: 0', pq_delta(r3, r2).crc_rx, 0);

/* the driver failed once: no counters, not the software ones */
files['-S|lan2'] = null;
let r4 = pq_read('lan2', true);
eq('failed read: no data', [ r4.c.crc_rx, r4.c.tx_bytes ], [ null, null ]);
eq('delta over a failed read: no data', pq_delta(r4, r3).crc_rx, null);

let e = pq_read('eth1');
eq('eth1: mtk_eth_soc, sysfs right', [ e.src, e.id, e.sysfs ], [ 'ethtool', 'mtk_eth', true ]);
eq('eth1: errors from the driver, not sysfs rx_errors', e.lerr, true);
eq('eth1: bytes from sysfs (the driver has no own)', e.c.rx_bytes, 412339980112);

/* a virtual device (pppoe-wan): sysfs, no probe */
calls = [];
sys['pppoe/statistics/rx_crc_errors'] = '0';
let pp = pq_read('pppoe');
eq('virtual device: no ethtool call', calls, []);
eq('virtual device: sysfs', [ pp.src, pp.unknown ], [ 'sysfs', false ]);

/* ethtool-full on 6.16: pause from the standard group, once a minute */
pq_forget('lan2');
pq_init({ kv: kver('6.16.2') });
files['-S|lan2'] = fx('mt7531-6.16-lan.txt');
files['-S|lan2|std'] = fx('mt7531-6.16-lan-std.txt');
sys['lan2/statistics/tx_bytes'] = '100734221946';
r = pq_read('lan2', true);
eq('6.16 + ethtool-full: pause filled from eth-ctrl', [ r.c.pause_rx, r.c.pause_tx, r.std, r.sysfs ], [ 6, 11, true, true ]);
calls = [];
pq_read('lan2', true);
eq('the standard group is not read on every tick', calls, [ '-S lan2' ]);

/* 6.16 with plain ethtool: pause missing, the hint names ethtool-full */
pq_forget('lan2');
files['-S|lan2|std'] = null;
r = pq_read('lan2', true);
eq('6.16 + plain ethtool: pause no data, needs ethtool-full', [ r.c.pause_rx, r.need ], [ null, 'ethtool-full' ]);
eq('missing keys for the UI', r.missing, [ 'pause_rx', 'pause_tx' ]);

/* ---- autonegotiation (ethtool <dev>) */
let lk = `Settings for lan3:
	Supported ports: [ TP MII ]
	Supported link modes:   10baseT/Half 10baseT/Full
	                        100baseT/Half 100baseT/Full
	Advertised link modes:  Not reported
	Link partner advertised link modes:  100baseT/Full
	Link partner advertised auto-negotiation: No
	Speed: 100Mb/s
	Duplex: Full
	Port: MII
	Auto-negotiation: off
	Link detected: yes
`;
eq('autonegotiation off on both sides', link_parse(lk), { autoneg: false, lp_autoneg: false });
eq('no ethtool output', link_parse(null), null);
eq('only autoneg', link_parse('Settings for x:\n\tAuto-negotiation: on\n'), { autoneg: true, lp_autoneg: null });

/* ---- the mode of a link is news once, also when its autonegotiation could
 * be read only later (ethtool timed out at first) */
{
	let st = {};
	eq('new link', link_news(st, 100, 'full', null), { mode: true, an: false });
	eq('autonegotiation read later: the speed is no news', link_news(st, 100, 'full', true), { mode: false, an: false });
	eq('one failed read in between', [ link_news(st, 100, 'full', null), link_news(st, 100, 'full', true) ],
		[ { mode: false, an: false }, { mode: false, an: false } ]);
	eq('another speed is', link_news(st, 1000, 'full', true), { mode: true, an: false });
	eq('autonegotiation found off, once', [ link_news(st, 1000, 'full', false), link_news(st, 1000, 'full', false) ],
		[ { mode: false, an: true }, { mode: false, an: false } ]);
}

/* ---- ethtool gave nothing once: what was counted meanwhile is not lost */
pq_forget('lan2');
pq_init({ kv: kver('6.12.112') });
files['-S|lan2'] = fx('mt7531-6.12-lan-decoder.txt');
let k1 = pq_read('lan2', true);
files['-S|lan2'] = null;
let k2 = pq_read('lan2', true);
files['-S|lan2'] = fx('mt7531-6.12-lan-decoder-2.txt');
let k3 = pq_read('lan2', true), kd = pq_delta(k3, k2);
eq('errors and drops over the failed read counted', [ kd.crc_rx, kd.err_rx, kd.pause_rx, kd.dropb_tx, kd.drop_rule ], [ 2, 1, 3, 5, 7 ]);
eq('the bytes are a rate: not over two intervals', kd.tx_bytes, null);

done('test_portdrv.uc');
