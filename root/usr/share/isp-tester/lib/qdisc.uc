'use strict';

/*
 * luci-app-isp-tester: packets the router's own queues dropped (C4), from
 * `tc -s qdisc show dev <dev>` once per interval: dropped, overlimits and
 * the backlog of the root queue of the WAN device (and of its ifb4<dev>
 * twin, where SQM shapes the download). Drops there are packets the router
 * threw away itself - a full queue of a shaper (SQM, cake, fq_codel) or a
 * driver queue that overflowed - not losses of the line. A shaper drops by
 * design to keep the ping low, so this is information for the analysis
 * (loss on the router vs. loss at the ISP), not a fault by itself.
 * Only the root queue is read: mq / htb / cake roots already add up their
 * children's counters, adding the children too counted everything twice.
 */

import * as fs from 'fs';
import { SYSNET, find_bin, mono, valid_dev } from './common.uc';

const TC = find_bin('ISP_TESTER_TC', [ '/sbin/tc', '/usr/sbin/tc', '/usr/bin/tc' ]);

let qd = {
	run: (dev) => {
		if (!TC) return null;
		let f = fs.popen(`${TC} -s qdisc show dev ${dev} 2>/dev/null`, 'r');
		if (!f) return null;
		let out = f.read('all');
		f.close();
		return out;
	},
	exists: (dev) => fs.stat(`${SYSNET}/${dev}`) != null,
	/* dev -> last root counters */
	prev: {}
};

/*
 * The root queue of `tc -s qdisc show` (text: the same in tc-tiny and
 * tc-full, the JSON output is not in every build):
 *   qdisc cake 8001: root refcnt 2 bandwidth 90Mbit ...
 *    Sent 123 bytes 45 pkt (dropped 6, overlimits 7 requeues 0)
 *    backlog 0b 0p requeues 0
 * { kind, dropped, overlimits, requeues, backlog_b, backlog_p }, null =
 * no root queue or one that queues nothing (noqueue)
 */
function qdisc_parse(text) {
	let cur = null, root = null;
	for (let l in split(text ?? '', '\n')) {
		if (substr(l, 0, 6) == 'qdisc ') {
			let h = match(l, /^qdisc ([a-z_0-9]+) [0-9a-f]*: root( |$)/);
			cur = h ? { kind: h[1] } : null;
			if (cur && !root) root = cur;
			continue;
		}
		if (!cur) continue;
		let s = match(l, /Sent ([0-9]+) bytes ([0-9]+) pkt \(dropped ([0-9]+), overlimits ([0-9]+) requeues ([0-9]+)\)/);
		if (s) { cur.dropped = +s[3]; cur.overlimits = +s[4]; cur.requeues = +s[5]; continue; }
		let b = match(l, /backlog ([0-9]+)([KMG]?)b ([0-9]+)p/);
		if (b) {
			let mul = { '': 1, K: 1000, M: 1000000, G: 1000000000 }[b[2]] ?? 1;
			cur.backlog_b = +b[1] * mul;
			cur.backlog_p = +b[3];
		}
	}
	if (!root || root.kind == 'noqueue' || root.dropped == null) return null;
	return root;
}

/* the devices whose queues are read: the WAN device, its ifb twin (SQM) */
function qdisc_devs(wan) {
	let out = [];
	if (valid_dev(wan)) {
		push(out, wan);
		let ifb = substr(`ifb4${wan}`, 0, 15);
		if (qd.exists(ifb)) push(out, ifb);
	}
	return out;
}

/* what the queues of each device dropped since the last call:
 * [ { dev, kind, dropped, overlimits, backlog_p } ] (deltas, the backlog as
 * it is now); a device read for the first time gives no deltas */
function qdisc_tick(devs) {
	let out = [], seen = {};
	for (let dev in devs) {
		seen[dev] = true;
		let r = qdisc_parse(qd.run(dev));
		let p = qd.prev[dev];
		qd.prev[dev] = r;
		if (!r) continue;
		/* another queue was set up (SQM restarted): the counters start again */
		let d = (p && p.kind == r.kind && r.dropped >= p.dropped && r.overlimits >= p.overlimits)
			? { dropped: r.dropped - p.dropped, overlimits: r.overlimits - p.overlimits } : null;
		push(out, { dev, kind: r.kind, dropped: d?.dropped, overlimits: d?.overlimits,
			backlog_p: r.backlog_p, total: r.dropped, m: mono() });
	}
	for (let dev in keys(qd.prev)) if (!seen[dev]) delete qd.prev[dev];
	return out;
}

export { TC, qd, qdisc_parse, qdisc_devs, qdisc_tick };
