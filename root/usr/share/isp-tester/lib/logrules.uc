'use strict';

/* luci-app-isp-tester: which messages of the system log become timeline
 * entries (see ../collector.uc read_log) */

import { absf } from './common.uc';

/*
 * Messages from other OpenWrt services that explain a fault. Each entry:
 * program regex, message regex, kind, level, area.
 */
const LOG_RULES = [
	[ /^pppd$/, /No response to [0-9]+ echo-requests|Serial link appears to be disconnected/, 'ppp_echo', 'warn', 'wan' ],
	[ /^pppd$/, /authentication failed/i, 'ppp_auth', 'err', 'wan' ],
	[ /^pppd$/, /Timeout waiting for PAD[OS]|Unable to complete PPPoE Discovery/, 'ppp_discovery', 'err', 'wan' ],
	[ /^pppd$/, /LCP terminated by peer|Modem hangup|Connection terminated/, 'ppp_down', 'warn', 'wan' ],
	[ /^udhcpc$/, /no lease, failing|lease lost/, 'dhcp_fail', 'warn', 'wan' ],
	[ /^odhcp6c$/, /Failed to send|timed out|[Nn]o (prefix|address)|NoPrefixAvail|NoAddrsAvail/, 'dhcp6_fail', 'warn', 'wan' ],
	[ /^(igmpproxy|mcproxy|omcproxy|improxy)$/, /(error|fail|cannot|unable|invalid)/i, 'proxy_log', 'warn', 'iptv' ],
	[ /^kernel$/, /NETDEV WATCHDOG|transmit queue [0-9]+ timed out|[Tt][Xx] timeout/, 'nic_timeout', 'err', 'system' ],
	[ /^kernel$/, /nf_conntrack: table full/, 'conntrack_drop', 'warn', 'system' ],
	[ /^kernel$/, /Out of memory|oom-kill|invoked oom-killer/, 'oom', 'err', 'system' ],
	[ /^dnsmasq$/, /Maximum number of concurrent DNS queries reached/, 'dns_limit', 'warn', 'system' ]
];

/* the rule a parsed line matches, or null. A DHCP client of another
 * interface (netifd names it, l.iface) says nothing about the line: ifs =
 * { v4: the WAN interface, v6: its IPv6 interfaces } */
function log_rule(l, ifs) {
	for (let r in LOG_RULES) {
		if (!match(l.prog, r[0]) || !match(l.msg, r[1])) continue;
		if (l.iface != null) {
			if (r[2] == 'dhcp_fail' && l.iface != ifs?.v4) return null;
			if (r[2] == 'dhcp6_fail' && index(ifs?.v6 ?? [], l.iface) < 0) return null;
		}
		return r;
	}
	return null;
}

/* one incident written in several lines ("X invoked oom-killer", "oom-kill:
 * ...", "Out of memory: Killed process ..."; "No response to 4
 * echo-requests", "Serial link appears to be disconnected"): st = what is
 * kept of the kind. The later lines of it say nothing new: each was counted
 * as one more, and written minutes later as a second entry */
const SAME_INCIDENT = { oom: 5, ppp_echo: 5, ppp_down: 10 };
function log_again(st, kind, l) {
	let s = SAME_INCIDENT[kind];
	if (s == null) return false;
	/* the shape of the message: without its numbers and names */
	let shape = (kind == 'oom') ? (match(l.msg, /invoked oom-killer/) ? 1 : match(l.msg, /oom-kill:/) ? 2 : 3)
		: replace(l.msg, /[0-9]+/g, '#');
	let again = st.inc_ts != null && l.ts - st.inc_ts <= s && l.ts >= st.inc_ts && index(st.shapes, shape) < 0;
	if (again) push(st.shapes, shape);
	else { st.inc_ts = l.ts; st.shapes = [ shape ]; }
	return again;
}

/* the time of a message read just after the clock was stepped by `by` s: one
 * written before the step carries the old clock. Told by which of the two is
 * nearer to now (all of them were written within the last tick) */
function log_restep(ts, by, t) {
	return (absf(ts + by - t) < absf(ts - t)) ? ts + by : ts;
}

export { LOG_RULES, log_rule, log_again, log_restep };
