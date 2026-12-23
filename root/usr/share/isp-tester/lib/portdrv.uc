'use strict';

/*
 * luci-app-isp-tester: port counters per driver (see portq.uc for reading them).
 *
 * The kernel's /sys/class/net/<port>/statistics are right on a plain network
 * card, but on most switch chips (DSA) they only count what passes the CPU:
 * a driver without get_stats64 leaves the DSA core's own software counters
 * there, so rx_crc_errors is always 0 and a stream the chip forwards from
 * port to port is missing. The chip's own counters are in `ethtool -S`, under
 * names that differ per driver. This file maps those names to one set of
 * keys; a key a driver does not have is null ("no data"), never 0.
 *
 * Keys (all cumulative since the chip started counting):
 *   crc_rx     frames received with a bad FCS (CRC)
 *   err_rx     other receive errors (alignment, fragments, jabber...)
 *   err_tx     transmit errors (bad CRC sent, underrun)
 *   pause_rx   pause frames received (the other side asks this port to wait)
 *   pause_tx   pause frames sent (this port asks the other side to wait)
 *   dropb_tx   frames dropped for lack of room in the switch (egress)
 *   dropb_rx   frames dropped on receive for lack of room / FIFO overflow
 *   drop_rule  frames dropped by a rule: VLAN membership, ingress filter,
 *              address table (not a fault of the line)
 *   csum_rx    frames that came in whole (FCS right) with a bad IP / TCP /
 *              UDP checksum, found by the MAC's offload: what was sent, not
 *              the cable (not a fault of the line)
 *   coll       half-duplex symptoms: deferred, collisions, late collisions
 *   rx_bytes / tx_bytes   the chip's byte counters (bitrate, use of the port)
 *   uc_tx / mc_tx / bc_tx unicast / multicast / broadcast frames sent
 *   igmp_supp  IGMP reports the chip itself suppressed (rtl8365mb)
 *
 * Every entry is checked against the kernel source named in its comment;
 * the names are the same in v6.6 and v6.12 unless the comment says so.
 */

/* keys of the "half duplex" column: used only to find a duplex mismatch */
const KEYS = [ 'crc_rx', 'err_rx', 'err_tx', 'pause_rx', 'pause_tx', 'dropb_tx', 'dropb_rx', 'drop_rule', 'csum_rx',
	'coll', 'rx_bytes', 'tx_bytes', 'uc_tx', 'mc_tx', 'bc_tx', 'igmp_supp' ];

/* keys that matter for faults: shown as "missing" when a driver lacks them */
const FAULT_KEYS = [ 'crc_rx', 'pause_rx', 'pause_tx', 'dropb_tx', 'coll' ];

/*
 * sysfs: does /sys/class/net/<port>/statistics hold the chip's counters
 * (the driver has get_stats64)? false = only the DSA software counters:
 * errors, drops and the bytes of forwarded traffic must come from ethtool.
 * sysfs_from: the kernel version from which it does (mt7530: 6.16).
 */
const DRIVERS = {
	/* drivers/net/dsa/mt7530.c, mt7530_mib[] (v6.6, v6.12) - MT7530, MT7531,
	 * MT7621, MT7988, Filogic (MT7981/MT7986): ASUS TUF-AX6000, Xiaomi AX3000T.
	 * From v6.16 get_stats64 exists and the pause counters moved to the
	 * standard eth-ctrl group (MACControlFramesTransmitted/Received): read
	 * with ethtool-full, see std_map. RxFiltering = frames outside the port's
	 * VLANs (grows normally on an uplink): not an error, not read.
	 * TxDeferred / TxCollision / TxLateCollision > 0 only in half duplex.
	 * lerr: its get_stats64 fills rx_crc_errors, but never rx_errors */
	mt7530: {
		name: 'mt7530', dsa: true, sysfs: false, sysfs_from: [ 6, 16 ], lerr: true,
		map: {
			crc_rx: [ 'RxCrcErr' ],
			err_rx: [ 'RxAlignErr', 'RxFragErr', 'RxJabberErr' ],
			err_tx: [ 'TxCrcErr' ],
			pause_rx: [ 'RxPause' ], pause_tx: [ 'TxPause' ],
			dropb_tx: [ 'TxDrop' ], dropb_rx: [ 'RxDrop', 'RxCtrlDrop' ],
			drop_rule: [ 'RxIngressDrop', 'RxArlDrop' ],
			coll: [ 'TxDeferred', 'TxCollision', 'TxLateCollision' ],
			rx_bytes: [ 'RxBytes' ], tx_bytes: [ 'TxBytes' ],
			uc_tx: [ 'TxUnicast' ], mc_tx: [ 'TxMulticast' ], bc_tx: [ 'TxBroadcast' ]
		}
	},
	/* drivers/net/dsa/qca/qca8k-common.c, ar8327_mib[] (v6.6, v6.12) -
	 * QCA8337 on IPQ806x / QCA9563. Filtered = dropped by a rule, not an error.
	 * RxBadByte counts the bytes of bad frames, not frames: not summed with
	 * the frame counters (its frames are in RxFcsErr / RxAlignErr already) */
	qca8k: {
		name: 'qca8k', dsa: true, sysfs: false,
		map: {
			crc_rx: [ 'RxFcsErr' ],
			err_rx: [ 'RxAlignErr', 'RxRunt', 'RxFragment', 'RxTooLong' ],
			err_tx: [ 'TxUnderRun', 'TxOverSize' ],
			pause_rx: [ 'RxPause' ], pause_tx: [ 'TxPause' ],
			dropb_rx: [ 'RxOverFlow' ],
			coll: [ 'TxDefer', 'TxExcDefer', 'TxCollision', 'TxLateCol', 'TxAbortCol' ],
			rx_bytes: [ 'RxGoodByte' ], tx_bytes: [ 'TxByte' ],
			uc_tx: [ 'TXUnicast' ], mc_tx: [ 'TxMulti' ], bc_tx: [ 'TxBroad' ]
		}
	},
	/* drivers/net/dsa/b53/b53_common.c, b53_mibs[] (v6.6, v6.12) - Broadcom
	 * BCM53xx, Northstar. Four tables, not all with the same names (58xx:
	 * TxUnicastPKts, TxDeferredCollision, RxDiscard). RxDropPkts = no buffer;
	 * RxDiscard(ed) = good frames the forwarding process threw away (VLAN,
	 * port state): a rule, not an error */
	b53: {
		name: 'b53', dsa: true, sysfs: false,
		map: {
			crc_rx: [ 'RxFCSErrors' ],
			err_rx: [ 'RxAlignmentErrors', 'RxFragments', 'RxJabbers' ],
			pause_rx: [ 'RxPausePkts' ], pause_tx: [ 'TxPausePkts' ],
			dropb_tx: [ 'TxDropPkts' ], dropb_rx: [ 'RxDropPkts' ],
			drop_rule: [ 'RxDiscarded|RxDiscard' ],
			coll: [ 'TxDeferredTransmit|TxDeferredCollision', 'TxCollisions', 'TxLateCollision' ],
			rx_bytes: [ 'RxOctets|RxGoodOctets' ], tx_bytes: [ 'TxOctets' ],
			uc_tx: [ 'TxUnicastPkts|TxUnicastPKts' ], mc_tx: [ 'TxMulticastPkts' ], bc_tx: [ 'TxBroadcastPkts' ]
		}
	},
	/* drivers/net/dsa/mv88e6xxx/chip.c, mv88e6xxx_hw_stats[] (v6.6, v6.12) -
	 * Turris Omnia, Espressobin, WRT3200ACM. in_filtered / sw_in_filtered =
	 * a rule, not an error */
	mv88e6xxx: {
		name: 'mv88e6xxx', dsa: true, sysfs: false,
		map: {
			crc_rx: [ 'in_fcs_error' ],
			err_rx: [ 'in_fragments', 'in_jabber', 'in_undersize', 'in_oversize', 'in_rx_error' ],
			err_tx: [ 'out_fcs_error' ],
			pause_rx: [ 'in_pause' ], pause_tx: [ 'out_pause' ],
			dropb_rx: [ 'in_discards', 'sw_in_discards' ],
			coll: [ 'deferred', 'collisions', 'late', 'excessive' ],
			rx_bytes: [ 'in_good_octets' ], tx_bytes: [ 'out_octets' ],
			uc_tx: [ 'out_unicast' ], mc_tx: [ 'out_multicasts' ], bc_tx: [ 'out_broadcasts' ]
		}
	},
	/* drivers/net/dsa/realtek/rtl8365mb.c, rtl8365mb_mib_counters[] (v6.6,
	 * v6.12) - RTL8365MB / RTL8367S. Has get_stats64 (sysfs is right, but its
	 * tx_errors holds ifOutDiscards, the drops for lack of room: lerr).
	 * inReportSuppressionDrop: IGMP reports the chip swallowed */
	rtl8365mb: {
		name: 'rtl8365mb', dsa: true, sysfs: true, lerr: true,
		map: {
			crc_rx: [ 'dot3StatsFCSErrors' ],
			err_rx: [ 'etherStatsFragments', 'etherStatsJabbers' ],
			pause_rx: [ 'dot3InPauseFrames' ], pause_tx: [ 'dot3OutPauseFrames' ],
			dropb_tx: [ 'ifOutDiscards' ], dropb_rx: [ 'etherStatsDropEvents' ],
			drop_rule: [ 'dot1dTpPortInDiscards' ],
			coll: [ 'dot3StatsDeferredTransmissions', 'dot3StatsLateCollisions' ],
			rx_bytes: [ 'ifInOctets' ], tx_bytes: [ 'ifOutOctets' ],
			uc_tx: [ 'ifOutUcastPkts' ], mc_tx: [ 'ifOutMulticastPkts' ], bc_tx: [ 'ifOutBroadcastPkts' ],
			igmp_supp: [ 'inReportSuppressionDrop' ]
		}
	},
	/* OpenWrt target realtek, files-6.12/drivers/net/dsa/rtl83xx/dsa.c -
	 * RTL838x/839x/930x/931x switches. Has get_stats64; pause only as the
	 * standard pause statistics (ethtool -I -a, ethtool-full). The files-6.6
	 * of OpenWrt 24.10 have no get_stats64 (sysfs = the DSA software counters)
	 * and all counters, pause too, in ethtool -S (rtl83xx_mib[]) */
	rtl83xx: {
		name: 'rtl83xx', dsa: true, sysfs: false, sysfs_from: [ 6, 12 ], pause_std: true,
		map: {
			crc_rx: [ 'CRCAlignErrors' ],
			err_rx: [ 'Fragments', 'Jabbers' ],
			pause_rx: [ '.3InPauseFrames' ], pause_tx: [ '.3OutPauseFrames' ],
			dropb_rx: [ 'DropEvents', 'rx_MacDiscards' ], dropb_tx: [ 'ifOutDiscards' ],
			drop_rule: [ 'dot1dTpPortInDiscards' ],
			coll: [ '.3DeferredTransmissions', '.3SingleCollisionFrames', '.3MultipleCollisionFrames', '.3LateCollisions' ],
			rx_bytes: [ 'ifInOctets' ], tx_bytes: [ 'ifOutOctets' ],
			uc_tx: [ 'ifOutUcastPkts' ], mc_tx: [ 'ifOutMulticastPkts' ], bc_tx: [ 'ifOutBroadcastPkts' ]
		}
	},
	/* drivers/net/ethernet/mediatek/mtk_eth_soc.c, mtk_ethtool_stats[] (v6.6,
	 * v6.12) - the SoC's GMAC, e.g. the ISP port eth1 of a TUF-AX6000. sysfs
	 * holds the same bytes and rx_crc_errors = rx_fcs_errors, but its
	 * rx_errors is rx_checksum_errors alone (mtk_get_stats64): IP / TCP /
	 * UDP checksums the offload found bad in frames that came in whole -
	 * every one was logged as "port errors: 1, CRC 0" on a clean cable.
	 * lerr: the errors come from this map, not from sysfs. Pause only received */
	mtk_eth: {
		name: 'mtk_eth_soc', dsa: false, sysfs: true, lerr: true,
		map: {
			crc_rx: [ 'rx_fcs_errors' ],
			err_rx: [ 'rx_short_errors', 'rx_long_errors' ],
			csum_rx: [ 'rx_checksum_errors' ],
			pause_rx: [ 'rx_flow_control_packets' ],
			dropb_rx: [ 'rx_overflow' ], dropb_tx: [ 'tx_skip' ],
			coll: [ 'tx_collisions' ]
		}
	},
	/* drivers/net/ethernet/stmicro/stmmac/stmmac_ethtool.c (v6.6, v6.12) */
	stmmac: {
		name: 'stmmac', dsa: false, sysfs: true,
		map: {
			crc_rx: [ 'mmc_rx_crc_error' ],
			err_rx: [ 'mmc_rx_align_error', 'mmc_rx_jabber_error' ],
			pause_rx: [ 'mmc_rx_pause_frames' ], pause_tx: [ 'mmc_tx_pause_frame' ],
			dropb_rx: [ 'mmc_rx_fifo_overflow', 'rx_missed_cntr' ],
			coll: [ 'mmc_tx_deferred' ]
		}
	},
	/* drivers/net/ethernet/marvell/mvneta.c (v6.6, v6.12) - Armada 370/38x.
	 * bad_fc_received is a broken pause frame, not a pause.
	 * lcrc (mvpp2 and bgmac too): the driver never fills rx_crc_errors in
	 * sysfs, the CRC errors come from this map */
	mvneta: {
		name: 'mvneta', dsa: false, sysfs: true, lcrc: true,
		map: {
			crc_rx: [ 'bad_crc_event' ],
			err_rx: [ 'bad_frames_received' ],
			pause_rx: [ 'good_fc_received' ], pause_tx: [ 'fc_sent' ],
			dropb_rx: [ 'rx_overrun', 'rx_discard' ],
			coll: [ 'collision', 'late_collision', 'excessive_collision' ]
		}
	},
	/* drivers/net/ethernet/marvell/mvpp2/mvpp2_main.c (v6.6, v6.12) -
	 * Armada 7k/8k, CN913x */
	mvpp2: {
		name: 'mvpp2', dsa: false, sysfs: true, lcrc: true,
		map: {
			crc_rx: [ 'bad_crc_event' ],
			err_tx: [ 'crc_errors_sent' ],
			pause_rx: [ 'fc_received' ], pause_tx: [ 'fc_sent' ],
			dropb_rx: [ 'rx_fifo_overrun', 'rx_fifo_or_parser_overrun_drops' ],
			drop_rule: [ 'rx_classifier_drops' ],
			coll: [ 'collision', 'late_collision' ]
		}
	},
	/* drivers/net/ethernet/broadcom/bgmac.c (v6.6, v6.12). tx_defered is
	 * spelled so in the driver */
	bgmac: {
		name: 'bgmac', dsa: false, sysfs: true, lcrc: true,
		map: {
			crc_rx: [ 'rx_crc|rx_crc_align' ],
			err_rx: [ 'rx_align' ],
			pause_rx: [ 'rx_pause' ], pause_tx: [ 'tx_pause' ],
			dropb_rx: [ 'rx_missed' ],
			coll: [ 'tx_defered', 'tx_carrier_lost' ],
			rx_bytes: [ 'rx_good_octets' ], tx_bytes: [ 'tx_good_octets' ]
		}
	}
};

/*
 * The standard statistics of the kernel (net/ethtool/stats.c, v6.6+), read
 * with `ethtool -S <dev> --all-groups` (ethtool-full: netlink only), printed
 * as "<group>-<name>: <value>", and `ethtool -I -a <dev>` (pause statistics:
 * "tx_pause_frames", "rx_pause_frames"). The same names on every driver that
 * fills them; mt7530 does from 6.16.
 */
const STD_MAP = {
	crc_rx: [ 'eth-mac-FrameCheckSequenceErrors' ],
	err_rx: [ 'eth-mac-AlignmentErrors', 'rmon-etherStatsFragments', 'rmon-etherStatsJabbers' ],
	pause_rx: [ 'rx_pause_frames|eth-ctrl-MACControlFramesReceived' ],
	pause_tx: [ 'tx_pause_frames|eth-ctrl-MACControlFramesTransmitted' ],
	dropb_tx: [ 'eth-mac-FramesLostDueToIntMACXmitError' ],
	dropb_rx: [ 'eth-mac-FramesLostDueToIntMACRcvError' ],
	coll: [ 'eth-mac-FramesWithDeferredXmissions', 'eth-mac-SingleCollisionFrames',
		'eth-mac-MultipleCollisionFrames', 'eth-mac-LateCollisions' ],
	rx_bytes: [ 'eth-mac-OctetsReceivedOK' ], tx_bytes: [ 'eth-mac-OctetsTransmittedOK' ],
	mc_tx: [ 'eth-mac-MulticastFramesXmittedOK' ], bc_tx: [ 'eth-mac-BroadcastFramesXmittedOK' ],
	/* all frames sent; uc_tx = this - mc - bc */
	all_tx: [ 'eth-mac-FramesTransmittedOK' ]
};

/* "name: value" lines of `ethtool -S`, `ethtool -S --all-groups` and the
 * statistics part of `ethtool -I -a`. The first of a name wins: the DSA
 * core's software counters come first on a switch port, but under other
 * names (tx_bytes vs TxBytes); per-queue lines ("tx_queue_0_packets") are
 * kept as they are and not used */
function parse_stats(text) {
	let v = {}, n = 0;
	for (let l in split(text ?? '', '\n')) {
		let m = match(l, /^\s*([A-Za-z0-9_.-]+):\s*([0-9]+)\s*$/);
		if (m && v[m[1]] == null) { v[m[1]] = +m[2]; n++; }
	}
	return n ? v : null;
}

/* "a|b" = the first of them present, a list = the sum of those present */
function pick(raw, names) {
	let sum = null;
	for (let n in names) {
		let x = null;
		for (let alt in split(n, '|'))
			if (raw[alt] != null) { x = raw[alt]; break; }
		if (x != null) sum = (sum ?? 0) + x;
	}
	return sum;
}

function normalize(map, raw) {
	let c = {};
	for (let k in KEYS) c[k] = (map[k] && raw) ? pick(raw, map[k]) : null;
	return c;
}

/* driver -> its standard counters, null for those it does not fill */
function std_counters(raw) {
	if (!raw) return null;
	let c = normalize(STD_MAP, raw);
	let all = pick(raw, STD_MAP.all_tx);
	if (all != null && c.mc_tx != null && c.bc_tx != null) c.uc_tx = max(0, all - c.mc_tx - c.bc_tx);
	let n = 0;
	for (let k in KEYS) if (c[k] != null) n++;
	return n ? c : null;
}

/*
 * Which table a port's counters follow:
 *   info   - `ethtool -i` driver: "dsa" on every switch port (net/dsa/user.c),
 *            the MAC driver's name otherwise
 *   sw     - the switch's own driver (the port's /sys .../device/driver) or
 *            its devicetree "compatible"
 *   raw    - the names in `ethtool -S`, when the two above say nothing
 */
function driver_id(info, sw, raw) {
	info = lc(info ?? ''); sw = lc(sw ?? '');
	if (info == 'dsa' || sw != '') {
		if (match(sw, /mt753|mt7621|mt7988|an7581|mt7531|mt798/)) return 'mt7530';
		if (match(sw, /qca8k|qca83|qca,qca8/)) return 'qca8k';
		if (match(sw, /b53|brcm,bcm5|brcm,bcm63/)) return 'b53';
		if (match(sw, /mv88e6|marvell,mv88e6/)) return 'mv88e6xxx';
		if (match(sw, /rtl8365|rtl8367/)) return 'rtl8365mb';
		if (match(sw, /rtl83xx|rtl93xx|rtl838|rtl839|rtl930|rtl931/)) return 'rtl83xx';
	}
	if (info == 'mtk_soc_eth') return 'mtk_eth';
	if (match(info, /^st_(gmac|mac100|xgmac)$|^stmmac/)) return 'stmmac';
	if (info == 'mvneta') return 'mvneta';
	if (info == 'mvpp2') return 'mvpp2';
	if (match(info, /^bgmac/)) return 'bgmac';
	/* by the names in the statistics (a switch whose driver could not be read) */
	if (raw) {
		if (raw.RxCrcErr != null && raw.RxIngressDrop != null) return 'mt7530';
		if (raw.RxFcsErr != null && raw.RxGoodByte != null) return 'qca8k';
		if (raw.RxFCSErrors != null && raw.TxOctets != null) return 'b53';
		if (raw.in_fcs_error != null && raw.in_good_octets != null) return 'mv88e6xxx';
		if (raw.dot3StatsFCSErrors != null && raw.ifInOctets != null) return 'rtl8365mb';
		if (raw.rx_fcs_errors != null && raw.rx_flow_control_packets != null) return 'mtk_eth';
		if (raw.mmc_rx_crc_error != null) return 'stmmac';
	}
	return null;
}

/* "6.12.112" -> [ 6, 12 ] */
function kver(s) {
	let m = match(s ?? '', /^([0-9]+)\.([0-9]+)/);
	return m ? [ +m[1], +m[2] ] : null;
}

function kver_ge(v, w) {
	return v != null && (v[0] > w[0] || (v[0] == w[0] && v[1] >= w[1]));
}

/* does sysfs hold the chip's counters for this driver on this kernel */
function sysfs_hw(id, kv) {
	let d = DRIVERS[id];
	if (!d) return true;
	if (d.sysfs) return true;
	return d.sysfs_from ? kver_ge(kv, d.sysfs_from) : false;
}

/* for a driver nobody checked: counters whose name says what they are, for
 * the "raw counters" view only (no events) */
function raw_interesting(raw) {
	let out = {};
	for (let k, v in (raw ?? {}))
		if (match(k, /pause|fcs|crc|drop|discard|defer|late|collision/i) && !match(k, /^(tx|rx)_queue_/)) out[k] = v;
	return out;
}

/* counters of one reading: the driver's names, missing ones filled from the
 * standard ones (pause on mt7530 from 6.16, pause of rtl83xx) */
function counters(id, raw, std) {
	let d = DRIVERS[id];
	let c = d ? normalize(d.map, raw) : null;
	if (std) {
		c ??= {};
		for (let k in KEYS) if (c[k] == null && std[k] != null) c[k] = std[k];
	}
	return c;
}

/* fault keys a port has no counter for (UI: what cannot be seen) */
function missing(c) {
	return filter(FAULT_KEYS, (k) => c == null || c[k] == null);
}

export { KEYS, FAULT_KEYS, DRIVERS, STD_MAP, parse_stats, pick, normalize, std_counters, driver_id, kver, kver_ge, sysfs_hw, raw_interesting, counters, missing };
