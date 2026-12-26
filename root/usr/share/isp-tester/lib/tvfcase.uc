'use strict';

/* luci-app-isp-tester: the TV test tab, part 5 - failures brought about by
 * hand: which there are, their limits, which two do not go together, the
 * nft rules, and what counts as recognized. Nothing here touches the router:
 * tvfault-run.uc does, tvfault.uc (in the collector) starts it and judges.
 *
 * o* the ISP's side (real IGMP, isp-tester-igmp -F), k* the messages at home,
 * s* the picture on its way to a port, h* the hardware. */

import { valid_dev, valid_group } from './common.uc';

const TAB = 'isp_tester_f';

/* p: the values allowed (null = none), at: what has to be chosen */
const CASES = {
	o1: {}, o2: { p: [ 2, 5, 10, 20 ] }, o3: { p: [ 5, 15, 30 ] }, o4: { p: [ 500, 900, 1100, 1500, 3000 ] }, o5: {},
	k1: { p: [ 60, 180, 360 ], at: 'dec' }, k2: { p: [ 60, 180, 360 ] }, k3: { p: [ 60, 180, 360 ] }, k4: { at: 'chan' }, k5: { p: [ 60, 180, 360 ] },
	s1: { p: [ 1, 5, 15, 30 ], at: 'chan' }, s2: { p: [ 1, 5, 15, 30 ], at: 'peer' },
	/* per mille; ms without data every 10 s; ms; order / doubled, per mille; % of the channel's rate */
	s3: { p: [ 1, 10, 50 ], at: 'chan' }, s4: { p: [ 200, 500, 1000 ], at: 'chan' }, s5: { p: [ 20, 100, 300 ], at: 'chan' },
	s6: { p: [ 'o1', 'o10', 'd1', 'd10' ], at: 'chan' }, s7: { p: [ 80, 50 ], at: 'chan' },
	h1: { p: [ 3, 10 ], at: 'port' }, h2: { p: [ 3, 10 ] }, h3: { p: [ 15, 30 ], at: 'port' }, h4: { p: [ 10, 30 ] }
};
const IDS = keys(CASES);
const LIMIT_S = 60, LIMIT_LONG = 360;     /* s one case may last; k1-k3 and k5 */
const LEAVES_MAX = 80;                    /* in one start, whatever is chosen */

function long_case(id) { return index([ 'k1', 'k2', 'k3', 'k5' ], id) >= 0; }

/* s a case is held up (with what is measured in it), never over the limit */
function case_secs(c) {
	let s;
	switch (c.id) {
	case 'o1': case 'o4': case 'o5': s = 14; break;
	case 'o2': s = int(c.p * 2.2) + 13; break;
	case 'o3': s = c.p + 8; break;
	case 'k4': s = 60; break;
	case 's3': case 's4': case 's5': case 's6': case 's7': s = 30; break;
	default: s = c.p;
	}
	return min(s, long_case(c.id) ? LIMIT_LONG : LIMIT_S);
}
function case_leaves(c) { return (c.id == 'o2') ? c.p : (substr(c.id, 0, 1) == 'o') ? 1 : 0; }

function valid_mac(m) { return type(m) == 'string' && match(m, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/) != null; }

/* a case as asked for -> only what is known, null = not allowed */
function case_clean(c) {
	let k = (type(c?.id) == 'string') ? CASES[c.id] : null;
	if (!k) return null;
	let o = { id: c.id };
	if (k.p) {
		if (index(k.p, c.p) < 0) return null;
		o.p = c.p;
	}
	if (k.at == 'dec') {
		let m = lc(`${c.mac ?? ''}`);
		if (!valid_mac(m)) return null;
		o.mac = m;
	}
	else if (k.at) {
		if (!valid_dev(c.port) || length(c.port) > 15) return null;
		o.port = c.port;
	}
	return o;
}

/* why two cases cannot go together, null = they can */
function conflict(a, b) {
	let x = a.id, y = b.id, has = (l) => index(l, x) >= 0 && index(l, y) >= 0, k = (c) => substr(c, 0, 1);
	let one = (id, l) => (x == id && index(l, y) >= 0) || (y == id && index(l, x) >= 0);
	let same = a.port != null && a.port == b.port;
	if (x == y) return 'same';
	if (k(x) == 'o' && k(y) == 'o') return 'igmp';
	/* without the ISP's line there is no channel to disturb, nor a question */
	if ((x == 'h2' || y == 'h2') && !one('h2', [ 'h1', 'h3', 'h4', 'k5' ])) return 'uplink_down';
	if (one('k5', [ 'k4' ])) return 'no_table';
	/* one of them keeps back all that the other one would */
	if (one('k2', [ 'k1', 'o3', 'o4' ]) || one('k1', [ 'o3', 'o4' ])) return 'covers';
	if (same) {
		if (x == 'h1' || y == 'h1') return 'port_down';
		if (has([ 's5', 's6' ])) return 'queue';
		if (x == 's1' || x == 's2' || y == 's1' || y == 's2') return (k(x) == 's' && k(y) == 's') ? 'covers' : null;
	}
	return null;
}

/* all of that as a table for the page: { "h1+s1": why }, on the same port (same)
 * and on two ports (other) */
function conflict_table() {
	let out = { same: {}, other: {} };
	for (let i, x in IDS)
		for (let y in slice(IDS, i)) {
			let on = (id, p) => ({ id, port: CASES[id].at && CASES[id].at != 'dec' ? p : null });
			let s = conflict(on(x, 'a'), on(y, 'a')), o = conflict(on(x, 'a'), on(y, 'b'));
			if (s) out.same[`${x}+${y}`] = s;
			if (o) out.other[`${x}+${y}`] = o;
		}
	return out;
}

/* what a case needs of the router: nft, tc (netem), ethtool, igmp, bridge */
function needs(id) {
	switch (id) {
	case 'o1': case 'o2': return [ 'igmp' ];
	case 'o3': case 'o4': case 'o5': return [ 'igmp', 'nft' ];
	case 'k4': return [ 'bridge' ];
	case 'k5': return [ 'bridge' ];
	case 's5': case 's6': return [ 'nft', 'tc', 'netem' ];
	case 'h1': case 'h2': return [ 'ip' ];
	case 'h3': return [ 'ethtool' ];
	case 'h4': return [];
	default: return [ 'nft' ];
	}
}

/*
 * The nft table of a start. The rules look into sets that are empty at
 * first: until a case is switched on they only count ("seen"), which shows
 * whether the traffic passes here at all or goes through the switch chip. An
 * entry of a set times out by itself, so even with every process killed
 * nothing stays blocked.
 * S = { up, vid, untagged, grps, grp2, kbps }. The channel is matched by its
 * address and the port only: at a port without a tag the bridge has taken the
 * VLAN off before "forward".
 */
function fault_nft(S, cases) {
	let sets = '', fwd = '', pre = '';
	let up = `oifname "${S.up}"${S.untagged ? '' : ` vlan id ${int(S.vid)}`}`, rep = 'igmp type { 0x12, 0x16, 0x22 }';
	let set = (name, t) => { sets += `\tset ${name} { type ${t}; flags timeout; }\n`; };
	let tv = `ip daddr { ${join(', ', filter(S.grps, valid_group))} } ip protocol udp`;
	let rule = (c, m, on, act) => {
		fwd += `\t\t${m} counter comment "seen_${c}"\n`;
		fwd += `\t\t${m} ${on} counter ${act ?? 'drop'} comment "hit_${c}"\n`;
	};
	for (let c in cases) {
		let id = c.id, port = c.port ? `oifname "${c.port}" ` : '';
		switch (id) {
		case 'o3': case 'o4': case 'k2':
			set(id, 'ifname');
			rule(id, `${up} ${rep}`, `oifname @${id}`);
			break;
		case 'k1':
			set(id, 'ether_addr');
			rule(id, `ether saddr ${c.mac} ${up} ${rep}`, `ether saddr @${id}`);
			break;
		case 'k3':
			set(id, 'ifname');
			rule(id, `iifname "${S.up}" igmp type 0x11`, `iifname @${id}`);
			break;
		case 'o5':
			/* the second channel must not flood the home (as in tvtest.uc) */
			set(id, 'ipv4_addr');
			pre += `\t\tiifname "${S.up}" ether type 8021q vlan id ${int(S.vid)} ip daddr @${id} ip protocol udp counter drop comment "hit_${id}"\n`;
			if (S.untagged) pre += `\t\tiifname "${S.up}" ether type ip ip daddr @${id} ip protocol udp counter drop\n`;
			break;
		case 's1': case 's2': case 's4':
			set(id, 'ifname');
			rule(id, port + tv, `oifname @${id}`);
			break;
		case 's3':
			set(id, 'ifname');
			rule(id, port + tv, `oifname @${id} numgen random mod 1000 < ${int(c.p)}`);
			break;
		case 's7':
			set(id, 'ifname');
			rule(id, port + tv, `oifname @${id} limit rate over ${max(8, int(S.kbps * c.p / 800))} kbytes/second burst 32 kbytes`);
			break;
		case 's5': case 's6':
			fwd += `\t\t${port}${tv} counter comment "seen_${id}"\n`;
			break;
		}
	}
	if (fwd == '' && pre == '') return null;
	return `table bridge ${TAB} {\n${sets}` +
		(pre != '' ? `\tchain uplink {\n\t\ttype filter hook prerouting priority -300; policy accept;\n${pre}\t}\n` : '') +
		(fwd != '' ? `\tchain home {\n\t\ttype filter hook forward priority -300; policy accept;\n${fwd}\t}\n` : '') + '}\n';
}

/* the packets of each rule: { seen_s1: n, hit_s1: n } of `nft -j list table` */
function nft_counts(j) {
	let out = {};
	for (let o in (j?.nftables ?? [])) {
		let n = null;
		for (let e in (o.rule?.expr ?? [])) n ??= e.counter?.packets;
		if (o.rule?.comment != null && n != null) out[o.rule.comment] = n;
	}
	return out;
}

/* the arguments of netem. With a rate the packets keep their order in spite of
 * the varying delay; the queue is long enough for 0.3 s of a busy port */
function netem_args(c) {
	if (c.id == 's5') return `limit 20000 delay ${int(c.p)}ms ${int(c.p / 2)}ms rate 1gbit`;
	let m = match(`${c.p}`, /^([od])([0-9]+)$/), pct = +m[2] / 10.0;
	return (m[1] == 'o') ? `limit 20000 delay 20ms reorder ${pct}%` : `limit 20000 duplicate ${pct}%`;
}

/* `ethtool PORT`: { auto, speed, duplex, adv (mask), text }, null = what the port
 * offers cannot be put back exactly, so it is not touched. text: for the
 * comparison before / after */
const LINK_MODES = { '10baseT/Half': 0x1, '10baseT/Full': 0x2, '100baseT/Half': 0x4, '100baseT/Full': 0x8, '1000baseT/Half': 0x10,
	'1000baseT/Full': 0x20, '10000baseT/Full': 0x1000, '2500baseT/Full': 0x800000000000, '5000baseT/Full': 0x1000000000000 };
function num_of(s) { let m = match(s, /^([0-9]+)/); return m ? +m[1] : null; }
function ethtool_parse(txt) {
	let o = { auto: null, speed: null, duplex: null, adv: 0 }, on = false, names = [];
	for (let l in split(txt ?? '', '\n')) {
		let m = match(l, /^\t([A-Z][^:]*): *(.*)$/);
		if (m) {
			on = m[1] == 'Advertised link modes';
			if (m[1] == 'Speed') o.speed = num_of(m[2]);
			else if (m[1] == 'Duplex') o.duplex = lc(m[2]);
			else if (m[1] == 'Auto-negotiation') o.auto = m[2] == 'on';
			else if (m[1] == 'Advertised pause frame use') {
				if (match(m[2], /Symmetric/)) o.adv |= 0x2000;
				if (match(m[2], /Receive-only|Transmit-only/)) o.adv |= 0x4000;
				push(names, m[2]);
			}
			if (!on) continue;
			l = m[2];
		}
		if (!on) continue;
		for (let n in split(trim(l), /[ \t]+/)) {
			if (n == '' || n == 'Not' || n == 'reported') continue;
			if (LINK_MODES[n] == null) return null;
			o.adv |= LINK_MODES[n];
			push(names, n);
		}
	}
	if (o.auto == null || (o.auto ? !(o.adv & 0x8) : !(o.speed > 0))) return null;
	o.text = sprintf('%J', [ o.auto, sort(names), o.auto ? null : [ o.speed, o.duplex ] ]);
	return o;
}

/* ----------------------------------------------- what the tester made of it */

const ISP = [ 'isp', 'isp_q', 'zap_q', 'isp_all' ];

/*
 * R = { cut: the channel stopped at the ISP's port (null = not measured), late:
 *   o4: the answer came after the time allowed, stalls: [ { who, up } ] the
 *   freezes logged, ports: [ ports that did not get the channel ], blind: true =
 *   no counter shows what the port gets, noans: a question without an answer was
 *   logged, links: [ ports with a lost link ], speed: [ ports ], loss: losses
 *   noted at the ISP's port, load: an overload was noted, fed: the port gets
 *   every channel anyway, up: the port towards the ISP, zap: the channel was
 *   changed meanwhile, other: the second case may stop the channel at the ISP's port }
 * -> { v: right | wrong | missed | hidden | open, why }
 * hidden: this cannot be seen from the router; open: cannot be judged
 */
function judge(c, R) {
	let g = substr(c.id, 0, 1), isp = filter(R.stalls, (s) => index(ISP, s.who) >= 0), gone = filter(R.stalls, (s) => s.up == 'gone' || s.who == 'link');
	let v = (x, why) => ({ v: x, why });
	if (R.zap) return v('open', 'zap');
	let here = c.port != null && index(R.ports, c.port) >= 0;
	/* behind the point where the ISP's stream is measured: never its fault */
	let blamed = !R.other && (length(isp) > 0 || R.loss);
	if (g == 'o') {
		if (!R.cut) return length(R.stalls) ? v('wrong', 'false_alarm') : v('right', 'quiet');
		if (!length(R.stalls)) return v('missed', 'stop');
		if (!length(gone)) return v('wrong', 'home');
		if (c.id == 'o4' && R.late && length(isp)) return v('wrong', 'isp');
		if (c.id != 'o4' && c.id != 'o3' && !length(filter(gone, (s) => s.who != 'left'))) return v('wrong', 'home');
		return v('right', 'uplink');
	}
	if (g == 'k' && c.id != 'k4') {
		if (blamed) return v('wrong', 'isp');
		if (R.noans || length(R.stalls)) return v('right', 'no_answer');
		if (!R.cut) return v('right', 'quiet');
		return v('missed', 'stop');
	}
	if (c.id == 'k4' || c.id == 's1' || c.id == 's2') {
		if (here) return v('right', 'port');
		if (blamed) return v('wrong', 'isp');
		if (c.id == 'k4' && R.fed) return v('right', 'quiet');
		return R.blind ? v('hidden', 'blind') : (c.id != 'k4' && c.p < 5) ? v('hidden', 'short') : v('missed', 'port');
	}
	if (g == 's') return here ? v('right', 'port') : blamed ? v('wrong', 'isp') : v('hidden', 'behind');
	if (c.id == 'h1') return index(R.links, c.port) >= 0 ? v('right', 'link') : blamed ? v('wrong', 'isp') : v('missed', 'link');
	if (c.id == 'h2') return (index(R.links, R.up) >= 0 || length(filter(R.stalls, (s) => s.who == 'link'))) ? v('right', 'link') : length(isp) ? v('wrong', 'isp') : v('missed', 'link');
	if (c.id == 'h3') return index(R.speed, c.port) >= 0 ? v('right', 'speed') : blamed ? v('wrong', 'isp') : v('missed', 'speed');
	return R.load ? v('right', 'load') : blamed ? v('wrong', 'isp') : v('missed', 'load');
}

/* how much like the last real freeze: a = the one brought about, b = the real
 * one, { q: s from the question to the stop, dur, by: how it came back }.
 * { n: compared, same: alike }, null = nothing to compare. A hint, no proof */
function alike(a, b) {
	if (!a || !b) return null;
	let n = 0, same = 0, near = (x, y, lo) => (x > y ? x - y : y - x) <= max(lo, (x > y ? x : y) / 2.0);
	if (a.q != null && b.q != null) { n++; if (near(a.q, b.q, 1)) same++; }
	if (a.dur != null && b.dur != null) { n++; if (near(a.dur, b.dur, 2)) same++; }
	if (a.by != null && b.by != null && a.by != 'unk' && b.by != 'unk') { n++; if (a.by == b.by) same++; }
	return n ? { n, same } : null;
}

export { TAB, CASES, IDS, LIMIT_S, LIMIT_LONG, LEAVES_MAX, case_secs, case_leaves, case_clean, conflict, conflict_table, needs, fault_nft, nft_counts, netem_args, ethtool_parse, judge, alike };
