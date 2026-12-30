'use strict';

/* luci-app-isp-tester: the self-check, second question: is it true what the
 * tester measures? (see ../selfcheck.uc, scbase.uc)
 *
 * Everything here is read by code of its own, on purpose simple, and not by the
 * functions of the collector: with those a mistake would be in both numbers. The
 * same counter of the kernel read twice checks the reading and the arithmetic
 * of the tester, not the counter: a driver that counts wrongly is not found. */

import { VARDIR, mono, num, round, valid_dev, valid_host } from './common.uc';
import { res, read_json, rest, cmd, cmd_json, old_after, state_now, state_mark, state_next, sys_text, STATE } from './scbase.uc';

/* ------------------------------------------ the state, the ports, their traffic */

const STEP_S = 0.25;
/* The collector reads the counters at the beginning of a reading and writes the
 * state at its end, 0.05 to 2 s later: which moment it was is not known. So the
 * rate is worked out for every pair of moments up to LAG_S before the state was
 * written, and the tester's number has to lie between the lowest and the highest */
const LAG_S = 2.5;
/* Below that the few frames of a home port decide, and rounding does */
const LEAST_KBPS = 1000;
/* Measured with the collector itself on made-up counters (76 readings of 5 and
 * 10 s; steady, uneven and bursty traffic, readings up to 1 s long): one number
 * was outside, by 1.1 %. 15 % leaves room for a slow router; a mistake of a factor
 * of two, or bits for bytes, is far beyond it */
const TOL = 0.15;
/* the traffic was so uneven that a doubled number would fit as well */
const UNEVEN = 1.6;

function port_take(devs) {
	let out = {};
	for (let d in devs) {
		if (sys_text(d, 'ifindex') == null) continue;
		out[d] = { m: mono(), rx: num(sys_text(d, 'statistics/rx_bytes'), null), tx: num(sys_text(d, 'statistics/tx_bytes'), null),
			carrier: sys_text(d, 'carrier'), oper: sys_text(d, 'operstate'), speed: num(sys_text(d, 'speed'), null) };
	}
	return out;
}

/* the counter k of dev at the moment m, between two samples; null = not known */
function at(samples, dev, k, m) {
	for (let i = 1; i < length(samples); i++) {
		let a = samples[i - 1][dev], b = samples[i][dev];
		if (!a || !b || a[k] == null || b[k] == null || a.m > m || b.m < m) continue;
		return b.m > a.m ? a[k] + (b[k] - a[k]) * (m - a.m) / (b.m - a.m) : a[k];
	}
	return null;
}

/* samples: what port_take() gave; from, to: when the two states were seen;
 * kbps: what the tester says of the time between -> { r: ok | off | small | uneven
 * | wrap | none, lo, hi } */
function rate_judge(samples, dev, k, from, to, kbps) {
	let last = null, lo = null, hi = null;
	for (let s in samples) {
		let v = s[dev]?.[k];
		if (v == null) continue;
		if (last != null && v < last) return { r: 'wrap' };
		last = v;
	}
	for (let a = 0; a <= LAG_S; a += STEP_S)
		for (let b = 0; b <= LAG_S; b += STEP_S) {
			let x = at(samples, dev, k, from - a), y = at(samples, dev, k, to - b), dt = (to - b) - (from - a);
			if (x == null || y == null || dt < 1) continue;
			let v = (y - x) * 8 / dt / 1000;
			lo = min(lo ?? v, v);
			hi = max(hi ?? v, v);
		}
	if (lo == null || kbps == null) return { r: 'none' };
	let o = { lo: round(lo, 0), hi: round(hi, 0) };
	if (hi < LEAST_KBPS && kbps < LEAST_KBPS) return { r: 'small', ...o };
	if (kbps < lo * (1 - TOL) || kbps > hi * (1 + TOL)) return { r: 'off', ...o };
	return { r: hi > lo * UNEVEN ? 'uneven' : 'ok', ...o };
}

/* what the state says of the ports against the samples of the last LAG_S before it:
 * [ { dev, what, a: tester, b: router } ] */
function ports_judge(samples, to, list) {
	let bad = [];
	for (let p in list) {
		let near = [], gone = 0;
		for (let s in samples) {
			let any = null;
			for (let d, x in s) any ??= x.m;
			if (any == null || any < to - LAG_S - STEP_S || any > to + STEP_S) continue;
			if (s[p.dev]) push(near, s[p.dev]); else gone++;
		}
		if (!length(near) && !gone) continue;
		if (p.present === false) { if (!gone) push(bad, { dev: p.dev, what: 'there', a: 0, b: 1 }); continue; }
		if (!length(near)) { push(bad, { dev: p.dev, what: 'there', a: 1, b: 0 }); continue; }
		/* (carrier without "up": the kernel is not done with it, both are right) */
		let can = (up) => length(filter(near, (x) => up ? x.carrier == '1' : (x.carrier != '1' || (x.oper != 'up' && x.oper != 'unknown')))) > 0;
		if (!can(!!p.up)) push(bad, { dev: p.dev, what: 'link', a: p.up ? 1 : 0, b: p.up ? 0 : 1 });
		else if (p.up && p.speed > 0 && !length(filter(near, (x) => x.speed == p.speed || !(x.speed > 0))))
			push(bad, { dev: p.dev, what: 'speed', a: p.speed, b: near[length(near) - 1].speed });
	}
	return bad;
}

/* Looks at the counters until the collector has written its state twice, and a
 * third time when something did not agree */
function sc_watch(C) {
	let end = mono() + C.secs - 3, s0 = read_json(STATE);
	/* (just started, or cleared: it comes with the next reading) */
	if (type(s0?.ts) != 'int') s0 = state_next(min(20, num(C.cfg.interval, 10) + 5));
	let iv = num(s0?.interval, num(C.cfg.interval, 10));
	if (type(s0?.ts) != 'int')
		return [ res('fresh', 'problem', 'no_state'), res('ports', 'unknown', 'no_state'), res('rate', 'unknown', 'no_state') ];
	let list = () => type(s0?.ports?.list) == 'array' ? filter(s0.ports.list, (p) => valid_dev(p?.dev)) : [];
	let wdev = valid_dev(s0.wan?.device) ? s0.wan.device : null;
	let devs = uniq([ ...map(list(), (p) => p.dev), ...(wdev ? [ wdev ] : []) ]);
	let samples = [], seen = [], mark = state_mark(), m0 = mono(), bad = [], rates = [], wait = iv * 2 + 5;

	while (mono() < end) {
		push(samples, port_take(devs));
		let k = state_mark();
		if (k != mark) {
			mark = k;
			let s = state_now(), m = mono();
			if (s) {
				s0 = s;
				push(seen, m);
				/* (the samples begin with this check: the first state may be older) */
				if (m - m0 >= LAG_S) push(bad, ports_judge(samples, m, list()));
				if (length(seen) > 1 && seen[length(seen) - 2] - m0 >= LAG_S) {
					let one = [], add = (dev, k, kbps, no) => { let r = no ? { r: no } : rate_judge(samples, dev, k, seen[length(seen) - 2], m, kbps); push(one, { dev, k, kbps, ...r }); };
					for (let p in list()) {
						/* counted by the switch chip: what it passes on by itself is not in
						 * the counters of the kernel */
						let no = !p.up ? 'down' : p.nodata || p.hw || p.counters?.sysfs === false ? 'chip' : null;
						if (no == 'down') continue;
						add(p.dev, 'rx', p.rx_kbps, no); add(p.dev, 'tx', p.tx_kbps, no);
					}
					if (wdev && s.wan?.device == wdev) { add(wdev, 'rx', s.wan.rx_kbps); add(wdev, 'tx', s.wan.tx_kbps); }
					push(rates, one);
				}
				let again = length(rates) && length(bad[length(bad) - 1]) || length(rates) && length(filter(rates[length(rates) - 1], (r) => r.r == 'off'));
				if (length(rates) && !(again && length(rates) < 2)) break;
			}
		}
		else if (!length(seen) && mono() - m0 > wait) break;
		rest(STEP_S);
	}

	let out = [], age = time() - (read_json(STATE)?.ts ?? 0);
	/* ---- is it alive? (nothing for as long as two readings take) */
	if (length(seen)) push(out, res('fresh', 'ok', 'changes', { s: length(seen) > 1 ? round((seen[length(seen) - 1] - seen[0]) / (length(seen) - 1), 0) : iv }));
	else if (age > old_after(iv)) push(out, res('fresh', 'problem', 'old', { age }));
	else push(out, mono() - m0 > wait ? res('fresh', 'problem', 'stuck', { s: round(mono() - m0, 0) }) : res('fresh', 'unknown', 'slow', { iv }));

	/* ---- the ports: wrong twice in a row, on the same one */
	let n = length(list()), a = bad[length(bad) - 1], b = bad[length(bad) - 2];
	if (!n) push(out, res('ports', 'na', 'none'));
	else if (a == null) push(out, res('ports', 'unknown', length(seen) ? 'slow' : 'no_state', { iv }));
	else {
		let both = filter(a, (x) => length(filter(b ?? [], (y) => y.dev == x.dev && y.what == x.what)));
		push(out, length(both) ? res('ports', 'problem', 'differ', { bad: both }) : length(a) ? res('ports', 'unknown', 'changing') : res('ports', 'ok', 'same', { n }));
	}

	/* ---- the traffic: outside in two readings one after the other */
	let r1 = rates[length(rates) - 1], r0 = rates[length(rates) - 2];
	if (!length(devs)) push(out, res('rate', 'na', 'none'));
	else if (!r1) push(out, res('rate', 'unknown', length(seen) ? 'slow' : 'no_state', { iv }));
	else {
		let off = filter(r1, (x) => x.r == 'off' && length(filter(r0 ?? [], (y) => y.dev == x.dev && y.k == x.k && y.r == 'off')));
		let good = filter(r1, (x) => x.r == 'ok'), some = (w) => length(filter(r1, (x) => x.r == w)) > 0;
		push(out, length(off) ? res('rate', 'problem', 'differ', { bad: map(off, (x) => ({ dev: x.dev, k: x.k, a: x.kbps, b: round((x.lo + x.hi) / 2.0, 0) })) })
			: some('off') ? res('rate', 'unknown', 'changing')
			: length(good) ? res('rate', 'ok', 'same', { n: length(uniq(map(good, (x) => x.dev))) })
			: res('rate', 'unknown', some('wrap') ? 'wrap' : some('uneven') ? 'uneven' : some('small') ? 'small' : some('chip') ? 'chip' : 'no_state'));
	}
	return out;
}

/* ------------------------------------------------------------ the ping targets */

/* { host: does it answer? }, null = could not be asked. Side by side: 3 s for all */
function ask(hosts) {
	let out = {}, r = cmd(`sh -c '${join(' ', map(hosts, (h) => `{ ping -c 3 -W 1 ${h} >/dev/null 2>&1; echo ${h} $?; } &`))} wait'`, 9000);
	for (let l in split(r.out, '\n')) {
		let m = match(l, /^(\S+) ([0-9]+)$/);
		if (m) out[m[1]] = m[2] == '0' ? true : m[2] == '1' ? false : null;
	}
	return out;
}
/* only what cannot both be true: nothing came back / nothing was lost */
function against(t, answers) {
	return (t.loss == 100 && answers === true) || (t.loss == 0 && answers === false);
}
function sc_ping(C) {
	let id = 'ping', end = mono() + C.secs - 2, iv, s = state_now();
	if (!C.cfg.wan.enabled) return [ res(id, 'na', 'wan_off') ];
	if (!s) return [ res(id, 'unknown', 'no_state') ];
	let of = (s) => filter(type(s?.wan?.targets) == 'array' ? s.wan.targets : [], (t) => !t.own && t.loss != null && valid_host(t.host));
	let l = slice(of(s), 0, 6);
	if (!length(l)) return [ C.cfg.role == 'ap' ? res(id, 'na', 'ap') : res(id, 'unknown', 'no_targets') ];
	iv = num(s.interval, 10);
	let a = ask(map(l, (t) => t.host)), bad = filter(l, (t) => against(t, a[t.host]));
	if (length(bad)) {
		/* The tester's number is of collectd's last reading, up to read_s old: an
		 * outage that began or ended just now. Asked again when there is a new one */
		let wait = num(C.cfg.wan.ping_read_s, 30) + iv + 2;
		if (mono() + wait + 4 > end) return [ res(id, 'unknown', 'changing') ];
		rest(wait);
		let l2 = of(state_now()), b = ask(map(bad, (t) => t.host));
		bad = filter(map(bad, (t) => { let x = filter(l2, (y) => y.host == t.host)[0]; return x && against(t, a[t.host]) && x.loss == t.loss && against(x, b[t.host]) ? x : null; }), (x) => x);
		if (length(bad)) return [ res(id, 'problem', 'differ', { bad: map(bad, (t) => ({ host: t.host, a: t.loss })) }) ];
		return [ res(id, 'unknown', 'changing') ];
	}
	let asked = filter(l, (t) => a[t.host] != null);
	if (!length(asked)) return [ res(id, 'unknown', 'no_ping') ];
	return [ res(id, 'ok', 'agrees', { n: length(asked), up: length(filter(asked, (t) => a[t.host])) }) ];
}

/* ------------------------------------------------ WAN interface, gateway, VLAN */

/* what the router itself says: { up, dev, gws }, null = no answer */
function wan_own(iface) {
	if (!match(iface ?? '', /^[A-Za-z0-9_.-]{1,32}$/)) return null;
	let j = cmd_json(`ubus -t 3 -S call network.interface.${iface} status`);
	if (type(j) != 'object') return null;
	let dev = j.l3_device ?? j.device, gws = [];
	for (let r in j.route ?? []) if (r.target == '0.0.0.0' && r.mask == 0 && r.nexthop && r.nexthop != '0.0.0.0') push(gws, r.nexthop);
	for (let x in j['ipv4-address'] ?? []) if (x.ptpaddress) push(gws, x.ptpaddress);
	for (let l in split(cmd('ip -4 route show default').out, '\n')) {
		let m = match(l, /^default via ([0-9.]+) dev (\S+)/);
		if (m && m[2] == dev) push(gws, m[1]);
	}
	return { up: !!j.up, dev, gws: uniq(gws) };
}
function wan_judge(W, w, own) {
	if (!w?.session) return null;
	let bad = [];
	if (!!w.session.up != own.up) push(bad, { what: 'up', a: w.session.up ? 1 : 0, b: own.up ? 1 : 0 });
	/* (down: the tester keeps the last ones, on purpose) */
	if (!own.up) return bad;
	if (W.auto_device && w.device && own.dev && w.device != own.dev) push(bad, { what: 'dev', a: w.device, b: own.dev });
	/* (set by hand: that one is meant) */
	if (!W.gateway && w.source?.gateway && length(own.gws) && index(own.gws, w.source.gateway) < 0) push(bad, { what: 'gw', a: w.source.gateway, b: join(', ', own.gws) });
	return bad;
}
function sc_wan(C) {
	let id = 'wan', W = C.cfg.wan;
	if (!W.enabled) return [ res(id, 'na', 'wan_off') ];
	let s = state_now(), own = wan_own(W.interface);
	if (!s) return [ res(id, 'unknown', 'no_state') ];
	if (!own) return [ C.cfg.role == 'ap' ? res(id, 'na', 'ap') : res(id, 'unknown', 'no_ubus') ];
	let bad = wan_judge(W, s.wan, own);
	if (bad == null) return [ res(id, 'unknown', 'no_wan') ];
	if (length(bad)) {
		/* it may have changed just now */
		s = state_next(num(s.interval, 10) + 4);
		own = wan_own(W.interface);
		let again = s && own ? wan_judge(W, s.wan, own) : null;
		if (again == null || !length(again)) return [ res(id, 'unknown', 'changing') ];
		return [ res(id, 'problem', 'differ', { bad: again }) ];
	}
	if (own.up && !length(own.gws)) return [ res(id, 'unknown', 'no_gw', { dev: own.dev }) ];
	return [ own.up ? res(id, 'ok', 'same', { dev: own.dev }) : res(id, 'ok', 'down') ];
}

/* the ports of a VLAN as `bridge` lists them (ranges: vlan .. vlanEnd) */
function vlan_ports(j, vid) {
	let out = [];
	for (let e in j) for (let v in e?.vlans ?? []) if (vid >= int(v.vlan) && vid <= int(v.vlanEnd ?? v.vlan) && index(out, e.ifname) < 0) push(out, e.ifname);
	return out;
}
function sc_vlan(C) {
	let id = 'vlan', I = C.cfg.iptv;
	if (!I.enabled || !I.vlan) return [ res(id, 'na', I.enabled ? 'no_vlan' : 'iptv_off') ];
	for (let i = 0; i < 2; i++) {
		let s = i ? state_next(num(C.cfg.interval, 10) + 4) : state_now(), v = s?.iptv?.vlan;
		if (!v) return [ res(id, 'unknown', 'no_state') ];
		let j = cmd_json('bridge -j vlan show');
		if (type(j) != 'array') return [ res(id, 'unknown', 'no_bridge') ];
		let own = filter(vlan_ports(j, I.vlan), (p) => p != v.bridge), ports = v.ports ?? [];
		/* (the VLAN on no port: the setting or the network, and the tester says it) */
		let bad = sort(filter([ ...own, ...ports ], (p) => index(own, p) < 0 || index(ports, p) < 0));
		if (!length(bad) && v.upstream && length(own) && index(own, v.upstream) < 0) bad = [ v.upstream ];
		if (!length(bad)) return [ length(own) ? res(id, 'ok', 'same', { n: length(own) }) : res(id, 'ok', 'nowhere') ];
		if (i) return [ res(id, 'problem', 'differ', { ports: join(', ', uniq(bad)) }) ];
	}
}

/* -------------------------------------------------------------------- the TV */

function no_channel(g) { return !match(g ?? '', /^2[23][0-9]\./) || match(g, /^224\.0\.0\./) != null || g == '239.255.255.250' || g == '239.255.255.253'; }

function sc_tv(C) {
	let I = C.cfg.iptv, both = (st, c) => [ res('tvch', st, c), res('tvflow', st, c) ];
	if (!I.enabled || !(I.vlan || I.device)) return both('na', 'iptv_off');
	let s = state_now();
	if (!s?.iptv) return both('unknown', 'no_state');
	if (s.iptv.state != 'playing') return both('na', 'nobody');
	let out = [];

	/* ---- the channels: the bridge's own table */
	let t = s.iptv, br = t.vlan?.bridge;
	if (!I.vlan || !I.igmp) push(out, res('tvch', 'na', 'no_table'));
	else if (t.bridge?.snooping === '0') push(out, res('tvch', 'na', 'no_snooping'));
	else if (!valid_dev(br) || type(t.bridge?.mdb) != 'array') push(out, res('tvch', 'unknown', 'no_table'));
	else for (let i = 0; i < 2; i++) {
		if (i) s = state_next(num(s.interval, 10) + 4);
		/* asked right after the state was written, or a channel change is between them */
		let j = cmd_json(`bridge -j mdb show dev ${br}`), of = {}, mine = {};
		if (type(j) != 'array' || type(s?.iptv?.bridge?.mdb) != 'array') { push(out, res('tvch', 'unknown', 'no_table')); break; }
		for (let b in j) for (let e in b?.mdb ?? []) if (!no_channel(e?.grp) && (e.vid == null || e.vid == I.vlan)) of[e.grp] = true;
		for (let e in s.iptv.bridge.mdb) if (!no_channel(e?.grp)) mine[e.grp] = true;
		let more = filter(keys(mine), (g) => !of[g]), less = filter(keys(of), (g) => !mine[g]);
		if (!length(more) && !length(less)) { push(out, length(of) ? res('tvch', 'ok', 'same', { n: length(of) }) : res('tvch', 'unknown', 'empty')); break; }
		if (i) push(out, res('tvch', 'problem', 'differ', { more: join(', ', more), less: join(', ', less) }));
	}

	/* ---- the bitrate: the helper's sum against the counter of the ISP's port */
	let up = I.vlan ? t.vlan?.upstream : I.device;
	if (!I.quality && !I.names) return [ ...out, res('tvflow', 'na', 'no_tsmon') ];
	if (I.vlan == 0 && I.direction != 'rx') return [ ...out, res('tvflow', 'na', 'not_isp') ];
	if (!valid_dev(up)) return [ ...out, res('tvflow', 'unknown', 'no_port') ];
	/* (a port of a switch chip: what the chip passes on is not counted) */
	if (sys_text(up, 'phys_switch_id')) return [ ...out, res('tvflow', 'unknown', 'chip') ];
	let count = () => {
		if (!I.vlan) return num(sys_text(up, 'statistics/rx_bytes'), null);
		for (let e in cmd_json(`bridge -j -s vlan show dev ${up} vid ${I.vlan}`) ?? []) for (let v in e?.vlans ?? []) if (e.ifname == up && v.rx_bytes != null) return v.rx_bytes;
		return null;
	};
	let r;
	for (let i = 0; i < 2; i++) {
		let c0 = count(), m0 = mono(), last = null, sum = 0, n = 0;
		while (mono() - m0 < 6) {
			let j = read_json(`${VARDIR}/tsmon.json`);
			/* (its first number is of the second before) */
			if (type(j?.groups) == 'array' && j.ts != last) {
				if (last != null) { for (let g in j.groups) sum += g.idle < 2 ? num(g.kbps, 0) : 0; n++; }
				last = j.ts;
			}
			rest(0.3);
		}
		let c1 = count(), dt = mono() - m0;
		if (c0 == null || c1 == null || c1 < c0) { r = res('tvflow', 'unknown', 'no_count'); break; }
		if (n < 3) { r = res('tvflow', 'unknown', 'no_tsmon'); break; }
		let a = round(sum / n, 0), b = round((c1 - c0) * 8 / dt / 1000, 0);
		if (a < LEAST_KBPS && b < LEAST_KBPS) { r = res('tvflow', 'unknown', 'small'); break; }
		/* 25 %: one of the 6 seconds more or less, and the frames' headers. More on the
		 * port than in the channels can be something else (a film on demand) */
		if (a <= b * 1.25) { r = a >= b * 0.75 ? res('tvflow', 'ok', 'same', { a, b }) : res('tvflow', 'unknown', 'other', { a, b }); break; }
		r = res('tvflow', 'problem', 'differ', { a, b });
	}
	return [ ...out, r ];
}

/* --------------------------------------------- the settings, in the system? */

/* what the collector compares all the time (querier.uc, tvport.uc) */
function sc_set(C) {
	let s = state_now(), q = s?.iptv?.querier, p = s?.iptv?.tvport, out = [], mode = C.cfg.querier.mode, ports = C.cfg.tvport.ports;
	let iptv = C.cfg.iptv.enabled && C.cfg.iptv.vlan;
	if (!iptv || mode == 'unmanaged') push(out, res('querier', 'na', iptv ? 'unmanaged' : 'iptv_off'));
	else if (!q || q.mode != mode) push(out, res('querier', 'unknown', 'no_state'));
	else if (q.script?.err) push(out, res('querier', 'problem', 'script', { err: `${q.script.err}` }));
	else if (mode == 'off') push(out, res('querier', 'ok', 'as_set'));
	else if (q.diff == null || index(q.diff, 'unreadable') >= 0) push(out, res('querier', 'unknown', 'unreadable'));
	else push(out, length(q.diff) ? res('querier', 'problem', 'differ', { what: join(', ', q.diff) }) : res('querier', 'ok', 'as_set'));

	if (!iptv || !length(ports)) push(out, res('tvport', 'na', iptv ? 'unused' : 'iptv_off'));
	else if (!p) push(out, res('tvport', 'unknown', 'no_state'));
	else if (length(p.diff)) push(out, res('tvport', 'problem', 'differ', { ports: join(', ', p.diff) }));
	else if (p.err) push(out, res('tvport', 'problem', p.err == 'no_vlan_snooping' ? 'no_snooping' : 'script', { err: `${p.err}` }));
	else if (!length(p.active) || length(filter(p.ports, (x) => x.have == null))) push(out, res('tvport', 'unknown', 'unreadable'));
	else push(out, res('tvport', 'ok', 'as_set', { n: length(p.active) }));
	return out;
}

export { sc_watch, sc_ping, sc_wan, sc_vlan, sc_tv, sc_set, rate_judge, ports_judge, against, wan_judge, vlan_ports };
