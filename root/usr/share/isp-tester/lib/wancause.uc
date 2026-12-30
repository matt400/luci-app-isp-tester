'use strict';

/* luci-app-isp-tester: why the Internet is gone (see ../collector.uc).
 *
 * Pure: signals in, answer out. The collector gathers the signals, the texts
 * for the user are in the panel (outage.js). Everything that decides is in the
 * two tables below, LAYERS and RULES.
 *
 * A condition is [ signal, value ] (equal) or [ signal, op, value ] with
 *   '>=' '<=' numbers,  'in' one of the list,  'has' a list with one of these.
 * A condition of conditions ([ [..], [..] ]) holds when all of them do.
 * No data (null) never fulfils a condition and never excludes a rule. */

/* bad: any of them = does not work; ok: any of them = works (bad goes first);
 * unless: then the bad ones say nothing */
const LAYERS = [
	{ id: 'link', bad: [ [ 'link', false ], [ 'links_many', true ], [ 'crc', true ], [ 'half', true ], [ 'flap_near', true ], [ 'speed_from', '>=', 1 ] ],
		ok: [ [ 'link', true ] ] },
	{ id: 'port', bad: [ [ 'silent', 'all' ], [ 'cpu_rx_dead', true ], [ 'tx_timeout', true ], [ [ 'loop', 'lost' ], [ 'loop_ref', true ] ],
		[ 'blink_both', true ], [ 'tv_load', true ] ], ok: [ [ 'silent', 'in', [ 'none', 'wan', 'tv' ] ], [ 'wan_rx', true ], [ 'tv', true ] ] },
	{ id: 'vlan', bad: [ [ 'vlan_there', false ], [ 'silent', 'in', [ 'wan', 'tv' ] ], [ 'wan_rx', false ], [ 'tv', false ], [ 'stp_block', true ],
		[ 'port_ok', false ], [ 'filter_blocks', true ], [ [ 'ch_up', true ], [ 'ch_dec', false ] ] ], ok: [ [ 'silent', 'none' ], [ 'wan_rx', true ], [ 'vlan_there', true ] ] },
	{ id: 'gw', bad: [ [ 'gw_arp', false ], [ 'gw_ok', false ], [ 'gw_lan', true ], [ 'mac_dup', true ] ], ok: [ [ 'gw_arp', true ], [ 'gw_ok', true ] ] },
	{ id: 'session', bad: [ [ 'lease_ok', false ], [ 'renew', 'in', [ 'noreply', 'notry', 'nak' ] ], [ 'discover', 'noreply' ], [ 'ip_moves', true ],
		[ [ 'ip_odd', true ], [ 'web', false ] ], [ 'ppp', 'in', [ 'auth', 'noresp' ] ] ], ok: [ [ 'lease_ok', true ], [ 'renew', 'ok' ], [ 'discover', 'ok' ] ] },
	{ id: 'route', bad: [ [ 'stale_route', true ], [ [ 'v4', true ], [ 'v6', false ] ] ], ok: [ [ 'lost', 'in', [ 'none', 'one', 'some' ] ], [ 'v4', true ] ] },
	/* (all targets gone is the network beyond the gateway only when the gateway answers) */
	{ id: 'beyond', bad: [ [ [ 'lost', 'all' ], [ 'gw_ok', true ] ], [ 'lost', 'in', [ 'some', 'one' ] ], [ 'trace_end', 'in', [ 'isp', 'beyond' ] ], [ 'loss', true ],
		[ 'loss_hours', true ], [ 'mtu_bad', true ] ], ok: [ [ 'lost', 'none' ] ] },
	{ id: 'nat', bad: [ [ 'nat', false ], [ 'fw', false ], [ 'ct_full', true ] ], ok: [ [ 'nat', true ] ] },
	{ id: 'fwd', bad: [ [ 'old_stall', true ], [ 'offload_ab', '>=', 2 ], [ 'new_ok', false ], [ 'lan_fail', 'in', [ 'many', 'some' ] ] ],
		ok: [ [ 'lan_fail', 'in', [ 'no', 'one', 'wifi', 'behind' ] ], [ 'new_ok', true ] ] },
	{ id: 'dns', bad: [ [ 'by_name', false ], [ 'dnsmasq', false ], [ 'dns_srv', false ] ], ok: [ [ 'by_name', true ], [ 'dns_srv', true ] ], unless: [ 'by_name', true ] },
	{ id: 'lan', bad: [ [ 'rogue_dhcp', true ], [ 'pool_full', true ], [ 'lan_fail', 'in', [ 'wifi', 'behind' ] ] ], ok: [ [ 'lan_fail', 'in', [ 'no', 'one' ] ] ] },
	{ id: 'device', bad: [ [ 'lan_fail', 'one' ] ], ok: [ [ 'lan_fail', 'no' ] ] }
];

/* the ISP's port has a link and is silent, the home ports are not */
const QUIET = [ [ 'silent', 'all' ], [ 'link', true ], [ 'lan_rx', true ] ];
const NO_STRAY = [ 'stray', '>=', 1 ];
/* the loop test failed on a port where it worked before: the router's port */
const LOOP_DEAD = [ [ 'loop', 'lost' ], [ 'loop_ref', true ] ];
const T1 = [ [ 'gw_arp', false ], [ 'tv', true ], [ 'wan_rx', false ], [ 'lease_ok', true ] ];
/* the phases before it in which the ISP may have lost the session */
const AFTER = [ 'M1', 'M2', 'M3', 'M5', 'M9', 'M10' ];

/* need: all, any: at least one, not: none of them.
 *   over  the rules it says more exactly than (dropped, unless of a better grade)
 *   con   what would speak against it, when it is so
 *   want  what would make it more certain
 *   slow  no reason for a complete outage, of the router or of the devices
 *   wan_ok  the router itself has Internet then: no reason while it has none
 *   own   cannot be the result of a fault in an earlier layer: shown beside it
 *   after 'line' / 'net'  the result of a dead line / of any outage of the router
 *   up3   confirmed from the third time on
 *   cable the whole cable is bad then, and the TV comes by the same one: never
 *         the reason while the TV flows and loses nothing (it is shown beside it);
 *         with sure: one grade less until the TV is seen to suffer, too */
const RULES = [
	{ id: 'K1', layer: 'link', g: 'P', own: 1, need: [ [ 'link', false ], [ 'others_up', true ] ], not: [ [ 'links_many', true ] ] },
	/* crc: many damaged frames while it goes on, flap_near: it dropped just before
	 * the outage or in it (outage.uc). One bad frame in five minutes, or three
	 * flaps an hour ago, took the place of every other reason */
	{ id: 'K2', layer: 'link', g: 'PR', own: 1, cable: 1, need: [ [ 'flap_near', true ] ], not: [ [ 'links_many', true ] ], want: [ 'crc' ] },
	{ id: 'K3', layer: 'link', g: 'P', own: 1, cable: 1, sure: 1, need: [ [ 'crc', true ] ], not: [ [ 'link', false ] ] },
	{ id: 'K4', layer: 'link', g: 'PR', own: 1, cable: 1, slow: 1, need: [ [ 'speed_from', '>=', 1000 ], [ 'speed', '<=', 100 ] ], not: [ [ 'crc', true ], [ 'link', false ] ] },
	{ id: 'K5', layer: 'link', g: 'P', own: 1, cable: 1, need: [ [ 'half', true ], [ 'coll', true ] ], not: [ [ 'link', false ] ] },
	{ id: 'K6', layer: 'link', g: 'PR', own: 1, cable: 1, need: [ [ 'links_many', true ] ], not: [ [ 'rebooted', true ] ] },

	{ id: 'M1', layer: 'port', g: 'PR', need: [ [ 'stray', '>=', 1 ], ...QUIET ], not: [ LOOP_DEAD, [ 'pc', true ], [ 'outside', 'router' ] ],
		con: [ [ 'loop', 'lost' ] ], want: [ 'loop', 'pc', 'outside' ] },
	{ id: 'M2', layer: 'port', g: 'N', need: QUIET, not: [ NO_STRAY, [ 'outside', 'router' ] ], want: [ 'loop', 'pc', 'outside' ] },
	{ id: 'M3', layer: 'port', g: 'P', over: [ 'M2' ], need: [ [ 'loop', 'back' ], ...QUIET ], not: [ NO_STRAY, [ 'pc', true ], [ 'outside', 'router' ] ], want: [ 'outside' ] },
	{ id: 'M4', layer: 'port', g: 'P', over: [ 'M2' ], need: [ [ 'loop', 'lost' ], [ 'loop_ref', true ], ...QUIET ], not: [ NO_STRAY ], con: [ [ 'pc', false ] ], want: [ 'pc' ] },
	{ id: 'M5', layer: 'port', g: 'PR', over: [ 'M2' ], need: [ [ 'pc', false ], ...QUIET ], not: [ NO_STRAY, LOOP_DEAD, [ 'outside', 'router' ] ],
		con: [ [ 'loop', 'lost' ] ], want: [ 'loop', 'outside' ] },
	{ id: 'M6', layer: 'port', g: 'PR', over: [ 'M2' ], need: [ [ 'pc', true ], ...QUIET ], not: [ NO_STRAY, [ 'loop', 'back' ] ], want: [ 'loop' ] },
	{ id: 'M7', layer: 'port', g: 'PR', own: 1, need: [ [ 'cpu_rx_dead', true ], [ 'lan_rx', false ] ] },
	{ id: 'M8', layer: 'port', g: 'P', own: 1, need: [ [ 'tx_timeout', true ] ] },
	{ id: 'M9', layer: 'port', g: 'PR', own: 1, over: [ 'M1' ], need: [ [ 'outside', 'gw' ], ...QUIET ], any: [ [ 'stray', '>=', 1 ], [ 'loop', 'back' ] ],
		not: [ LOOP_DEAD, [ 'pc', true ] ], con: [ [ 'loop', 'lost' ] ], want: [ 'loop' ] },
	{ id: 'M10', layer: 'port', g: 'PR', own: 1, over: [ 'M1' ], need: [ [ 'outside', 'in', [ 'before', 'none' ] ], [ 'gw_out_usual', true ], ...QUIET ],
		any: [ [ 'stray', '>=', 1 ], [ 'loop', 'back' ] ], not: [ LOOP_DEAD, [ 'pc', true ] ], con: [ [ 'loop', 'lost' ] ], want: [ 'loop' ] },
	/* (last: seen after the return only, it adds to what was found) */
	{ id: 'M11', layer: 'gw', g: 'PR', own: 1, last: 1, slow: 1, need: [ [ 'isp_changed', 'has', [ 'gw_mac', 'dhcp', 'lldp' ] ] ] },

	/* (the gateway is the first layer that does not work here: it knows the lease, not us) */
	{ id: 'T1', layer: 'gw', g: 'PR', need: T1, want: [ 'renew', 'discover', 'outside' ] },
	{ id: 'T2', layer: 'gw', g: 'PR', up3: 1, over: [ 'T1', 'T3' ], need: [ [ 'fixed_by', 'wan_restart' ], ...T1 ] },
	{ id: 'T3', layer: 'gw', g: 'PR', over: [ 'T1' ], need: [ [ 'prev', 'in', AFTER ], ...T1 ], want: [ 'renew', 'discover' ] },
	{ id: 'T4', layer: 'vlan', g: 'PR', slow: 1, need: [ [ 'igmp_q', false ], [ 'tv', false ], [ 'wan_rx', true ] ], not: [ [ 'vlan_there', false ] ] },
	{ id: 'T5', layer: 'vlan', g: 'P', own: 1, slow: 1, need: [ [ 'ch_dec', false ], [ 'ch_up', true ], [ 'wan_rx', true ] ] },
	{ id: 'T6', layer: 'port', g: 'PR', slow: 1, need: [ [ 'tv_load', true ] ] },
	{ id: 'T7', layer: 'port', g: 'PR', slow: 1, need: [ [ 'blink_both', true ] ], not: [ [ 'silent', 'all' ] ], want: [ 'crc' ] },
	{ id: 'T8', layer: 'vlan', g: 'P', own: 1, need: [ [ 'vlan_there', false ] ] },

	{ id: 'L1', layer: 'session', g: 'P', own: 1, after: 'line', need: [ [ 'renew', 'noreply' ], [ 'discover', 'ok' ] ] },
	{ id: 'L2', layer: 'session', g: 'PR', own: 1, after: 'line', need: [ [ 'renew', 'notry' ] ], want: [ 'discover' ] },
	{ id: 'L3', layer: 'session', g: 'PR', after: 'line', need: [ [ 'discover', 'noreply' ], [ 'wan_rx', true ] ] },
	{ id: 'L4', layer: 'session', g: 'P', own: 1, slow: 1, any: [ [ 'renew', 'nak' ], [ 'ip_moves', true ] ] },
	{ id: 'L5', layer: 'route', g: 'P', own: 1, need: [ [ 'stale_route', true ] ] },
	{ id: 'L6', layer: 'session', g: 'PR', need: [ [ 'ip_odd', true ], [ 'web', false ] ] },
	{ id: 'L7', layer: 'session', g: 'P', own: 1, need: [ [ 'ppp', 'auth' ] ] },
	{ id: 'L8', layer: 'session', g: 'PR', after: 'line', need: [ [ 'ppp', 'noresp' ], [ 'wan_rx', true ] ] },
	{ id: 'L9', layer: 'gw', g: 'P', own: 1, need: [ [ 'gw_lan', true ] ] },
	{ id: 'L10', layer: 'gw', g: 'PR', own: 1, need: [ [ 'mac_dup', true ] ] },

	{ id: 'S1', layer: 'beyond', g: 'PR', need: [ [ 'trace_end', 'isp' ], [ 'gw_ok', true ], [ 'lost', 'all' ] ] },
	{ id: 'S2', layer: 'beyond', g: 'P', slow: 1, need: [ [ 'lost', 'one' ] ] },
	{ id: 'S3', layer: 'beyond', g: 'PR', need: [ [ 'trace_end', 'beyond' ], [ 'lost', 'in', [ 'all', 'some' ] ] ], not: [ [ 'gw_ok', false ] ] },
	{ id: 'S4', layer: 'beyond', g: 'PR', slow: 1, need: [ [ 'loss_hours', true ], [ 'line', 'idle' ] ] },
	{ id: 'S5', layer: 'beyond', g: 'P', slow: 1, need: [ [ 'line', 'full' ], [ 'loss', true ] ] },
	{ id: 'S6', layer: 'beyond', g: 'P', own: 1, wan_ok: 1, after: 'net', need: [ [ 'mtu_bad', true ] ] },
	{ id: 'S7', layer: 'route', g: 'P', wan_ok: 1, after: 'net', need: [ [ 'v6', false ], [ 'v4', true ] ] },

	{ id: 'R1', layer: 'nat', g: 'P', own: 1, wan_ok: 1, any: [ [ 'nat', false ], [ 'fw', false ] ] },
	{ id: 'R2', layer: 'fwd', g: 'PR', own: 1, wan_ok: 1, after: 'net', need: [ [ 'old_stall', true ], [ 'new_ok', true ] ], want: [ 'offload_ab' ] },
	{ id: 'R3', layer: 'fwd', g: 'P', own: 1, wan_ok: 1, after: 'net', over: [ 'R2' ], need: [ [ 'offload_ab', '>=', 2 ], [ 'old_stall', true ], [ 'new_ok', true ] ] },
	{ id: 'R4', layer: 'nat', g: 'P', own: 1, wan_ok: 1, need: [ [ 'ct_full', true ], [ 'new_ok', false ] ] },
	{ id: 'R5', layer: 'dns', g: 'P', own: 1, wan_ok: 1, after: 'net', need: [ [ 'dnsmasq', false ], [ 'by_name', false ], [ 'by_ip', true ] ] },
	{ id: 'R6', layer: 'dns', g: 'P', own: 1, wan_ok: 1, after: 'net', need: [ [ 'dns_srv', false ], [ 'by_name', false ], [ 'by_ip', true ], [ 'dnsmasq', true ] ] },
	/* (a wrong clock makes DNSSEC refuse every answer: the servers are not it) */
	{ id: 'R7', layer: 'dns', g: 'P', own: 1, wan_ok: 1, after: 'net', over: [ 'R6' ], need: [ [ 'clock_bad', true ], [ 'by_name', false ], [ 'web', false ] ] },
	{ id: 'R8', layer: 'device', g: 'PR', own: 1, wan_ok: 1, need: [ [ 'lan_fail', 'one' ] ] },
	{ id: 'R9', layer: 'lan', g: 'PR', own: 1, wan_ok: 1, need: [ [ 'lan_fail', 'wifi' ] ] },
	{ id: 'R10', layer: 'lan', g: 'PR', own: 1, wan_ok: 1, need: [ [ 'lan_fail', 'behind' ] ] },
	{ id: 'R11', layer: 'lan', g: 'P', own: 1, wan_ok: 1, need: [ [ 'rogue_dhcp', true ] ] },
	{ id: 'R12', layer: 'lan', g: 'P', own: 1, wan_ok: 1, need: [ [ 'pool_full', true ] ] },
	{ id: 'R13', layer: 'fwd', g: 'N', wan_ok: 1, need: [ [ 'lan_fail', 'in', [ 'many', 'some' ] ], [ 'wan_down', false ] ], want: [ 'offload_ab', 'nat', 'by_ip', 'by_name' ] }
];

/* additions, never a cause of their own. over: says more than these */
const NOTES = [
	{ id: 'Z1', sig: 'z_upgrade' }, { id: 'Z2', sig: 'z_change' }, { id: 'Z3', sig: 'z_back', over: [ 'Z1', 'Z2' ] },
	{ id: 'Z4', sig: 'z_lease' }, { id: 'Z5', sig: 'z_hour' }, { id: 'Z6', sig: 'rebooted_own' },
	{ id: 'Z7', sig: 'crc_few' }, { id: 'Z8', sig: 'flaps_old' }
];

const GRADE = { P: 0, PR: 1, N: 2 };
const LOWER = { P: 'PR', PR: 'N', N: 'N' };

/* only the setting of other signals: no evidence that needs an explanation */
const SETTING = { link: 1, lan_rx: 1, wan_down: 1, gw_ok: 1, by_ip: 1, others_up: 1, v4: 1, new_ok: 1, tv: 1, wan_rx: 1, line: 1, silent: 1, lost: 1 };

/* true / false, null = no data */
function hit(sig, c) {
	if (type(c[0]) == 'array') {
		let all = true;
		for (let x in c) {
			let r = hit(sig, x);
			if (r === false) return false;
			if (r == null) all = null;
		}
		return all;
	}
	let v = sig[c[0]];
	if (v == null) return null;
	if (length(c) == 2) return v === c[1];
	switch (c[1]) {
	case '>=': return v >= c[2];
	case '<=': return v <= c[2];
	case 'in': return index(c[2], v) >= 0;
	case 'has': return length(filter(v, (x) => index(c[2], x) >= 0)) > 0;
	}
	return null;
}

/* the signals a list of conditions looks at */
function names(list) {
	let out = [];
	for (let c in list ?? [])
		for (let n in (type(c[0]) == 'array') ? map(c, (x) => x[0]) : [ c[0] ])
			if (index(out, n) < 0) push(out, n);
	return out;
}

/* The tables by signal and value: only what can hold with the signals there
 * are is looked at. This runs on every reading of a router, and in the test
 * over half a million combinations. x.link.false = [ items ]; '*' = the value
 * has to be compared. Of a condition of conditions the first one counts. */
function put(to, c, item) {
	if (type(c[0]) == 'array') return put(to, c[0], item);
	let t = to[c[0]] ??= {};
	for (let v in (length(c) == 2) ? [ c[1] ] : (c[1] == 'in') ? c[2] : [ '*' ]) push(t[`${v}`] ??= [], item);
}

/* RULE_AT: by the first condition (the rarest one), NEED_AT: by all of them,
 * LAYER_AT: [ number of the layer, bad, the condition if it is no plain one, its signals ] */
const RULE_AT = {}, NEED_AT = {}, LAYER_AT = {}, ORDER = {}, RANK = {}, NEEDS = {}, ASK = {};
for (let i, l in LAYERS) {
	ORDER[l.id] = i;
	for (let k in [ 'bad', 'ok' ])
		for (let c in l[k]) put(LAYER_AT, c, [ i, k == 'bad', (type(c[0]) == 'array' || c[1] == '>=') ? c : null, names([ c ]) ]);
}
for (let i, r in RULES) {
	RANK[r.id] = i;
	NEEDS[r.id] = names([ ...(r.need ?? []), ...(r.any ?? []) ]);
	ASK[r.id] = uniq([ ...(r.want ?? []), ...names(r.not) ]);
	for (let c in r.need ? [ r.need[0] ] : r.any) put(RULE_AT, c, r);
	for (let c in r.need) put(NEED_AT, c, r);
}

/* what is filed in one of the tables above under a signal and its value */
function filed(at, n, v) {
	let t = at[n], a = t[`${v}`], b = t['*'];
	return (a && b) ? [ ...a, ...b ] : a ?? b;
}

function layers(sig) {
	let bad = [], ok = [], out = [];
	for (let n, v in sig) {
		if (v == null || !LAYER_AT[n]) continue;
		for (let x in filed(LAYER_AT, n, v)) {
			if (x[2] && !hit(sig, x[2])) continue;
			let to = x[1] ? bad : ok, i = x[0];
			if (to[i]) push(to[i], ...x[3]);
			else to[i] = x[2] ? [ ...x[3] ] : [ n ];
		}
	}
	for (let i, l in LAYERS) {
		let b = bad[i];
		if (b) {
			if (!l.unless || !hit(sig, l.unless)) {
				push(out, { id: l.id, st: 'bad', ev: b[1] ? uniq(b) : b });
				continue;
			}
		}
		let o = ok[i];
		push(out, o ? { id: l.id, st: 'ok', ev: o[1] ? uniq(o) : o } : { id: l.id, st: null, ev: [] });
	}
	return out;
}

function fits(sig, r) {
	for (let c in r.need) if ((length(c) == 2) ? sig[c[0]] !== c[1] : !hit(sig, c)) return false;
	for (let c in r.not) if (hit(sig, c)) return false;
	if (!r.any) return true;
	for (let c in r.any) if (hit(sig, c)) return true;
	return false;
}

function better(a, b) {
	return (GRADE[a.g] - GRADE[b.g]) || ((a.r.last ?? 0) - (b.r.last ?? 0)) || (ORDER[a.r.layer] - ORDER[b.r.layer]) ||
		(length(b.r.need ?? []) - length(a.r.need ?? [])) || (RANK[a.r.id] - RANK[b.r.id]);
}

function shown(x) {
	let o = { id: x.r.id, g: x.g, layer: x.r.layer };
	/* the advised step did not help: the panel offers the next one */
	if (x.low) o.low = 1;
	return o;
}

function cause(sig) {
	let ls = layers(sig), found = [], seen = {};
	let lan_bad = (sig.lan_fail != null && sig.lan_fail != 'no'), out = (sig.wan_down === true);
	let line = (sig.link === false || sig.silent == 'all');
	let trouble = out || lan_bad;
	/* the TV on the same cable: suffers as well, or loses nothing */
	let tv_hurt = sig.tv === false || sig.tv_bad === true || sig.tv_loss === true, tv_fine = sig.tv === true && !tv_hurt;
	for (let l in ls) if (l.st == 'bad') { trouble = true; break; }
	let res = { main: null, also: [], notes: [], unknown: false, layers: ls, pro: [], con: [], miss: [] };
	if (!trouble) return res;

	for (let n, v in sig) {
		if (v == null || !RULE_AT[n]) continue;
		for (let r in filed(RULE_AT, n, v)) {
			if (seen[r.id] || !fits(sig, r)) continue;
			seen[r.id] = true;
			/* what a dead line does to DHCP, DNS and IPv6 is no cause */
			if (r.after && (line || (r.after == 'net' && out))) continue;
			let g = r.g, low = ((sig.failed?.[r.id] ?? 0) >= 2);
			if (r.up3 && g == 'PR' && (sig.same_n ?? 0) >= 3) g = 'P';
			if (r.sure && !tv_hurt) g = LOWER[g];
			if (low) g = LOWER[g];
			push(found, { r, g, low });
		}
	}
	/* the more exact rule takes the place of the general one */
	let kept = found;
	for (let y in found)
		if (y.r.over) kept = filter(kept, (x) => index(y.r.over, x.r.id) < 0 || GRADE[y.g] > GRADE[x.g]);
	if (length(kept) > 1) sort(kept, better);

	let main = null;
	for (let x in kept) {
		if ((x.r.slow && (out || lan_bad)) || (x.r.wan_ok && out) || (x.r.cable && tv_fine)) continue;
		/* nothing beyond the port can be the reason while the port gets nothing */
		if (line && ORDER[x.r.layer] > ORDER.port) continue;
		main = x;
		break;
	}

	/* a second one only for evidence the first one does not explain */
	let used = main ? NEEDS[main.r.id] : [];
	for (let x in kept) {
		if (x === main || x.g == 'N' || length(res.also) >= 2) continue;
		/* (IPv6 gone with a bad cable: the cable's) */
		if (main && !x.r.own && (ORDER[main.r.layer] <= ORDER[x.r.layer])) continue;
		if (!length(filter(NEEDS[x.r.id], (n) => !SETTING[n] && index(used, n) < 0 && sig[n] != null))) continue;
		push(res.also, shown(x));
	}

	for (let n in NOTES)
		if (sig[n.sig]) push(res.notes, n.id);
	if (length(res.notes) > 1)
		for (let n in NOTES) if (n.over && index(res.notes, n.id) >= 0) res.notes = filter(res.notes, (id) => index(n.over, id) < 0);

	if (main) {
		let r = main.r;
		res.main = shown(main);
		res.pro = r.any ? names(filter([ ...(r.need ?? []), ...r.any ], (c) => hit(sig, c))) : [ ...NEEDS[r.id] ];
		if (r.con) res.con = names(filter(r.con, (c) => hit(sig, c)));
		for (let n in ASK[r.id]) if (sig[n] == null) push(res.miss, n);
		return res;
	}

	/* no rule fits: what is wrong, and what is missing for the rules that
	 * would fit if it were known */
	res.unknown = true;
	for (let l in ls) if (l.st == 'bad') for (let n in l.ev) if (index(res.pro, n) < 0) push(res.pro, n);
	let asked = {};
	for (let n, v in sig) {
		if (v == null || !NEED_AT[n]) continue;
		for (let r in filed(NEED_AT, n, v)) {
			if (asked[r.id]) continue;
			asked[r.id] = true;
			let gone = [];
			for (let c in r.need) {
				if (sig[c[0]] == null) push(gone, c[0]);
				else if (!hit(sig, c)) { gone = []; break; }
			}
			for (let x in gone) if (index(res.miss, x) < 0) push(res.miss, x);
		}
	}
	return res;
}

export { RULES, LAYERS, NOTES, cause, layers };
