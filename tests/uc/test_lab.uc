'use strict';

/* the change lab: what may be asked for, the limits, the verdict, rpcd */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { CHANGES, IDS, LIMITS, spec_clean, spec_secs, spec_most, flood_pct, trip, compare, verdict } from '../../root/usr/share/isp-tester/lib/labcase.uc';
import { fz_new, fz_look, fz_list, fz_why, OFF_MIN, turns, plan_new, plan_next, fz_compare, fz_worth, mixed, verdict_long } from '../../root/usr/share/isp-tester/lib/lablong.uc';
import { event_text } from '../../root/usr/share/isp-tester/lib/messages.uc';

/* ---- the spec */
let S = (o) => ({ v: 1, baseline_sec: 60, soak_sec: 60, target_scope: { kind: 'vlan', ports: [] }, changes: [ { id: 'snooping', value: 0 } ], ...(o ?? {}) });
let err = (o) => spec_clean(S(o)).err;
eq('the defaults are filled in', spec_clean(S()).spec.rollback_policy, { tv_stop_s: 5, port_short_s: 5, cpu_pct: 95, port_load_pct: 85, drops_s: 50 });
eq('only what is known is kept', keys(spec_clean(S({ cmd: 'reboot', changes: [ { id: 'snooping', value: 0, port: 'x', cmd: 'y' } ] })).spec), [ 'v', 'baseline_sec', 'soak_sec', 'target_scope', 'changes', 'rollback_policy' ]);
eq('... of a change', spec_clean(S({ changes: [ { id: 'snooping', value: 0, port: 'x', cmd: 'y' } ] })).spec.changes, [ { id: 'snooping', value: 0 } ]);
eq('refused', [ err({ v: 2 }), err({ baseline_sec: 5 }), err({ soak_sec: 901 }), err({ soak_sec: '60' }), err({ target_scope: null }), err({ target_scope: { kind: 'all' } }), err({ target_scope: { kind: 'ports', ports: [] } }),
	err({ target_scope: { kind: 'ports', ports: [ 'a;b' ] } }), err({ changes: [] }), err({ changes: [ { id: 'x', value: 0 } ] }), err({ changes: [ { id: 'snooping', value: 2 } ] }), err({ changes: [ { id: 'snooping', value: '0' } ] }),
	err({ changes: [ { id: 'port_flood', value: 0 } ] }), err({ changes: [ { id: 'snooping', value: 0 }, { id: 'snooping', value: 1 } ] }), spec_clean(null).err ],
	[ 'bad_spec', 'bad_time', 'bad_time', 'bad_time', 'bad_scope', 'bad_scope', 'bad_scope', 'bad_scope', 'bad_change', 'bad_change', 'bad_change', 'bad_change', 'bad_change', 'bad_change', 'bad_spec' ]);
eq('snooping is off for 120 s at most, on for longer', [ err({ soak_sec: 121 }), err({ soak_sec: 300, changes: [ { id: 'snooping', value: 1 } ] }) ], [ 'too_long', null ]);
{
	/* what acts only when an entry of the bridge runs out (260 s) */
	let q = (id, value, soak, more) => err({ soak_sec: soak, changes: [ { id, value, ...(id == 'port_router' ? { port: 'lan1' } : {}) } ], ...(more ?? {}) });
	eq('too short to show anything', [ q('querier', 0, 299), q('querier', 1, 299), q('port_router', 0, 120), q('port_router', 1, 120), q('querier', 0, 300), q('port_router', 2, 30), q('fast_leave', 0, 30, { changes: [ { id: 'fast_leave', port: 'lan1', value: 0 } ] }) ],
		[ 'too_short', 'too_short', 'too_short', 'too_short', null, null, null ]);
	eq('... a long test has turns of its own', [ q('querier', 0, 30, { long: { by: 'clock', secs: 86400 } }), err({ long: { by: 'clock', secs: 86400 }, changes: [ { id: 'snooping', value: 0 }, { id: 'querier', value: 0 } ] }) ], [ null, 'too_short' ]);
}
eq('no limit can be switched off', [ err({ rollback_policy: { tv_stop_s: 0 } }), err({ rollback_policy: { cpu_pct: 100 } }), err({ rollback_policy: { tv_stop_s: 2 } }) ], [ 'bad_policy', 'bad_policy', null ]);
eq('a port outside of the scope', err({ target_scope: { kind: 'ports', ports: [ 'lan1' ] }, changes: [ { id: 'port_flood', port: 'lan2', value: 0 } ] }), 'bad_scope');
eq('how long it takes', spec_secs(spec_clean(S()).spec), 150);
eq('two channels on a 100 Mbit/s port', [ flood_pct(24000, { lan1: 1000, lan2: 100 }), flood_pct(24000, { lan1: -1 }), flood_pct(0, { lan1: 100 }) ], [ 24, null, null ]);

/* ---- the limits, second by second */
let P = spec_clean(S()).spec.rollback_policy;
let after = (x, n, st) => { let r = null; st ??= {}; for (let i = 0; i < n && !r; i++) r = trip(P, st, { ports: [ 'lan1', 'lan2' ], ...x }, 1); return r; };
eq('no channel: 5 s', [ after({ tv: 0 }, 4), after({ tv: 0 }, 5) ], [ null, { code: 'tv_stop' } ]);
eq('left by the viewers', after({ tv: 0, left: true }, 5), { code: 'viewer_left' });
eq('one port of two', [ after({ tv: 2, short: [ 'lan2' ] }, 4), after({ tv: 2, short: [ 'lan2' ] }, 5) ], [ null, { code: 'port_short', port: 'lan2' } ]);
{
	let st = {}, r = null;
	for (let i = 0; i < 20; i++) r ??= trip(P, st, { ports: [ 'lan1' ], tv: 1, short: (i % 4 == 0) ? [] : [ 'lan1' ] }, 1);
	eq('it comes back in between', r, null);
	st = {};
	for (let i = 0; i < 4; i++) trip(P, st, { tv: 0 }, 1);
	trip(P, st, { tv: null }, 1);
	eq('not known neither counts nor clears', trip(P, st, { tv: 0 }, 1), { code: 'tv_stop' });
}
eq('a full port, drops, the processor', [ after({ load: { lan1: 90 } }, 5), after({ drops: { lan1: 60 } }, 3), after({ cpu: 97 }, 9), after({ cpu: 97 }, 10) ],
	[ { code: 'port_load', port: 'lan1', v: 90 }, { code: 'drops', port: 'lan1', v: 60 }, null, { code: 'cpu', v: 97 } ]);

/* ---- the verdict */
let W = (o) => ({ secs: 60, blind_s: 0, watch_s: 60, cc: 0, gaps: 0, cap: 0, short_s: 0, drops: 0, errors: 0, links: 0, qdrops: 0, softnet: 0, cpu: 10, sirq: 5, load: 10, ...(o ?? {}) });
let V = (a, b, more) => { let r = verdict({ A: W(a), B: W(b), same: true, back: true, ...(more ?? {}) }); return [ r.v, r.why ]; };
eq('nothing happens', V(), [ 'PASS', [ 'same' ] ]);
eq('better', V({ drops: 100 }, { drops: 2 }), [ 'PASS', [ 'better' ] ]);
eq('errors that come from the ISP', V({}, { cc: 5000 }), [ 'DEGRADED', [ 'cc' ] ]);
eq('a port that got too little', [ V({}, { short_s: 2 }), V({}, { short_s: 4 }) ], [ [ 'DEGRADED', [ 'short_s' ] ], [ 'REGRESS', [ 'short_s' ] ] ]);
eq('as bad as before is no worse', V({ cc: 100 }, { cc: 120 }), [ 'PASS', [ 'same' ] ]);
eq('one error more is chance', V({ cc: 0 }, { cc: 1 }), [ 'PASS', [ 'same' ] ]);
eq('windows of different length', V({ secs: 600, watch_s: 600, cc: 100 }, { cc: 10 }), [ 'PASS', [ 'same' ] ]);
eq('a limit was passed', V({}, null, { end: { code: 'tv_stop' } }), [ 'REGRESS', [ 'tv_stop' ] ]);
eq('ended for another reason', [ V({}, {}, { end: { code: 'stopped' } }), V({}, {}, { end: { code: 'viewer_left' } }) ], [ [ 'ABORTED', [ 'stopped' ] ], [ 'ABORTED', [ 'viewer_left' ] ] ]);
eq('nothing seen is never a PASS', [ V({}, { blind_s: 20 }), V({ watch_s: 0 }, {}), verdict({ A: null, B: null }).v ], [ [ 'ABORTED', [ 'no_data' ] ], [ 'ABORTED', [ 'no_tv' ] ], 'ABORTED' ]);
eq('the helper lost packets itself', V({}, { cc: 5000, gaps: 90, cap: 7 }), [ 'PASS', [ 'same', 'cap' ] ]);
{
	/* the ports without counters, the channel comes in all the same */
	let N = { short_s: null, drops: null, errors: null, load: null }, P2 = (a, b) => ({ ports: { lan1: { had: true, short_s: a }, lan2: { had: true, short_s: b } } });
	let sqm = { changes: [ { id: 'sqm', value: 0 } ] };
	eq('no port could be judged: no PASS', [ V(N, N), V(N, { ...N, cap: 4 }), V({ ...N, ...P2(null, null) }, { ...N, ...P2(null, null) }), V({}, N) ],
		[ [ 'ABORTED', [ 'no_ports' ] ], [ 'ABORTED', [ 'no_ports' ] ], [ 'ABORTED', [ 'no_ports' ] ], [ 'ABORTED', [ 'no_ports' ] ] ]);
	eq('... a fault that was seen counts all the same, and SQM acts elsewhere', [ V(N, { ...N, softnet: 900 }), V(N, N, sqm) ], [ [ 'DEGRADED', [ 'softnet' ] ], [ 'PASS', [ 'same' ] ] ]);
	let r = verdict({ A: W(P2(0, null)), B: W(P2(0, null)), same: true, back: true });
	eq('one port of two: the result stays, the other one is named', [ r.v, r.why, r.unseen ], [ 'PASS', [ 'same' ], [ 'lan2' ] ]);
}
eq('not put back: never a clean PASS', [ V({}, {}, { same: false }), V({}, {}, { back: false }) ], [ [ 'DEGRADED', [ 'not_same' ] ], [ 'DEGRADED', [ 'no_return' ] ] ]);
eq('snooping: "no difference" of two minutes says nothing, a fault does', [ V({}, {}, { changes: [ { id: 'snooping', value: 0 } ] }), V({}, { short_s: 9 }, { changes: [ { id: 'snooping', value: 0 } ] }), V({}, {}, { changes: [ { id: 'snooping', value: 1 } ] }), V({}, {}, { changes: [ { id: 'snooping', value: 1 } ], chip: true }) ],
	[ [ 'LITTLE', [ 'snoop_short' ] ], [ 'REGRESS', [ 'short_s' ] ], [ 'PASS', [ 'same' ] ], [ 'LITTLE', [ 'snoop_short' ] ] ]);
eq('a counter that is not there', filter(compare(W({ drops: null }), W()), (m) => m.id == 'drops')[0].res, 'nodata');
eq('what a short PASS does not rule out', verdict({ A: W(), B: W(), same: true, back: true }).rule_out, 180.0);

/* ---- the long test */
eq('how long it may be', [ err({ long: { by: 'clock', secs: 86400 } }), err({ long: { by: 'watch', secs: 10800 } }), err({ long: { by: 'x', secs: 86400 } }), err({ long: { by: 'clock', secs: 1e9 } }), err({ long: 5 }) ], [ null, null, 'bad_time', 'bad_time', 'bad_time' ]);
eq('the turns', [ turns(86400, 120), turns(86400, null), turns(10800, null), turns(86400, 540) ], [ { on: 120, off: 135 }, { on: 3600, off: 3600 }, { on: 1350, off: 1350 }, { on: 540, off: 540 } ]);
eq('the shortest limit of two', [ spec_most({ changes: [ { id: 'snooping', value: 0 }, { id: 'offload', value: 0 } ] }), spec_most({ changes: [ { id: 'snooping', value: 1 } ] }) ], [ 120, null ]);
eq('chance or not', [ fz_compare(0, 9, 0, 9), fz_compare(4, 9, 1, 9), fz_compare(5, 9, 0, 9), fz_compare(6, 9, 0, 9), fz_compare(0, 9, 6, 9), fz_compare(1, 9, 3, 9), fz_compare(900, 9, 300, 9), fz_compare(2, 30, 4, 3) ],
	[ 'none', 'same', 'same', 'better', 'worse', 'same', 'better', 'worse' ]);
{
	/* one look a second. ev: { s: [ journal ] }, on(s) = does the channel flow, short(s) */
	let play5 = (secs, o) => {
		let D = fz_new(), last = 0, exp = o.exp ?? { lan1: [ 'g' ], lan2: [ 'g' ] }, n = 0;
		for (let s = 1; s <= secs; s++) {
			if (!o.on || o.on(s)) last = s;
			let j = map(o.ev?.[`${s}`] ?? [], (e) => ({ s: ++n, w: s, grp: 'g', ...e }));
			fz_look(D, { t: s, groups: { g: s - last, ...(o.more?.(s) ?? {}) }, jrn: j, exp, short: o.short?.(s) ?? [], side: (t) => t < 50 ? 'a' : 'b' });
		}
		return [ D.f.a, D.f.b, map(fz_list(D, 0, 0), (x) => x.dur), D.n.a, D.n.b ];
	};
	let play = (secs, o) => slice(play5(secs, o), 0, 3);
	let hole = (a, b) => ((s) => s < a || s >= b);
	let L = (h) => ({ k: 'L', h }), RR = (h) => ({ k: 'R', h });
	eq('it plays', play(100, {}), [ 0, 0, [] ]);
	eq('it stops and goes on', [ play(100, { on: hole(20, 30) }), play(100, { on: hole(60, 64) }) ], [ [ 1, 0, [ 11 ] ], [ 0, 1, [ 5 ] ] ]);
	eq('both decoders leave', play(300, { on: hole(20, 999), ev: { '19': [ L(1), L(2) ] } }), [ 0, 0, [] ]);
	eq('... the helper says so a second late', play(300, { on: hole(20, 999), ev: { '21': [ L(1), L(2) ] } }), [ 0, 0, [] ]);
	eq('one of two leaves, and it goes on', play(300, { ev: { '19': [ L(1) ] } }), [ 0, 0, [] ]);
	eq('one of two leaves, the other one asks on', play(300, { on: hole(20, 999), ev: { '19': [ L(1) ], '40': [ RR(2) ] } }), [ 1, 0, [ null ] ]);
	eq('the channel is changed because it stands still', play(300, { on: hole(20, 999), ev: { '27': [ L(1) ] } }), [ 1, 0, [ null ] ]);
	eq('switched off without a word', play(400, { on: hole(20, 999) }), [ 0, 0, [] ]);
	eq('reports of other subscribers and of the tester itself say nothing', play(400, { on: hole(20, 999), ev: { '30': [ { k: 'r', h: -1 }, { k: 'R', h: 1, o: 1 } ] } }), [ 0, 0, [] ]);
	eq('all channels at once: one freeze', play(100, { on: hole(20, 30), more: (s) => ({ h: s < 20 ? 0 : s < 30 ? s - 19 : 0 }) }), [ 1, 0, [ 11 ] ]);
	eq('one port gets too little', play(100, { short: (s) => s >= 60 && s < 70 ? [ 'lan2' ] : [] }), [ 0, 1, [ 10 ] ]);
	eq('the port\'s counter lags behind the channel: one freeze', play(100, { on: hole(20, 30), short: (s) => s >= 30 && s < 35 ? [ 'lan1' ] : [] }), [ 1, 0, [ 11 ] ]);
	eq('three in a row over the switch are one episode of the side it began on', play5(400, { on: (s) => index([ 41, 42, 43, 44, 81, 82, 83, 84, 141, 142, 143, 144, 300, 301, 302, 303 ], s) < 0 }), [ 3, 1, [ 5, 5, 5, 5 ], 1, 1 ]);
	eq('a second of it, and for good', [ play(100, { short: (s) => s == 60 ? [ 'lan2' ] : [] }), play(400, { short: (s) => s >= 60 ? [ 'lan2' ] : [] }) ], [ [ 0, 0, [] ], [ 0, 0, [] ] ]);
}
{
	/* what had another cause: seen, counted for neither side, on any of them */
	let none = { changes: [ { id: 'none', value: 0 } ] }, LL = (na, nb) => { let x = W({ secs: 9000, watch_s: 9000 }), r = verdict_long({ A: x, B: x, n: { a: na, b: nb }, same: true, ...none }, compare(x, x)); return [ r.v, r.why ]; };
	eq('nothing was changed: a difference is the method\'s', [ V({}, {}, none), V({}, { short_s: 9 }, none), LL(0, 0), LL(9, 0), LL(0, 9) ],
		[ [ 'PASS', [ 'same' ] ], [ 'DEGRADED', [ 'aa_diff', 'short_s' ] ], [ 'PASS', [ 'fz_none' ] ], [ 'DEGRADED', [ 'aa_diff', 'fz_better' ] ], [ 'DEGRADED', [ 'aa_diff', 'fz_worse' ] ] ]);
	eq('... and not beside a change', [ err({ changes: [ { id: 'none', value: 0 } ] }), err({ changes: [ { id: 'none', value: 0 }, { id: 'sqm', value: 0 } ] }) ], [ null, 'bad_change' ]);
	let D = fz_new(), one = (t) => { for (let s = t - 9; s <= t + 6; s++) fz_look(D, { t: s, groups: { g: (s > t && s < t + 4) ? s - t : 0 }, jrn: [], exp: { lan1: [ 'g' ] }, short: [], side: (t) => t < 5000 ? 'a' : 'b' }); };
	for (let t in [ 1000, 2000, 6000, 7000 ]) one(t);
	eq('without another cause', [ D.n, D.f.other ], [ { a: 2, b: 2, swap: 0, other: 0 }, 0 ]);
	fz_why(D, [ { a: 2012, b: 2030, k: 'link' }, { a: 5900, b: 5985, k: 'repair' }, { a: 7100, b: null, k: 'net' } ]);
	eq('... found out later', [ D.n, D.f, map(fz_list(D, 0, 0), (x) => x.why) ], [ { a: 1, b: 2, swap: 0, other: 1 }, { a: 1, b: 2, swap: 0, other: 1 }, [ null, 'link', null, null ] ]);
	fz_why(D, [ { a: 990, b: 1005, k: 'link' }, { a: 5995, b: null, k: 'net' } ]);
	eq('... on both sides alike', D.n, { a: 1, b: 0, swap: 0, other: 3 });
}
{
	let VL = (na, nb, a, b, more) => { let A = W({ secs: 9000, watch_s: 9000, ...(a ?? {}) }), B = W({ secs: 9000, watch_s: 9000, ...(b ?? {}) }); let r = verdict_long({ A, B, n: { a: na, b: nb }, same: true, ...(more ?? {}) }, compare(A, B)); return [ r.v, r.why, r.rule_out ]; };
	eq('the long verdict', [ VL(0, 0), VL(6, 0), VL(1, 3), VL(0, 6) ], [ [ 'PASS', [ 'fz_none' ], 1.2 ], [ 'PASS', [ 'fz_better' ], 1.2 ], [ 'LITTLE', [ 'fz_same' ], null ], [ 'REGRESS', [ 'fz_worse' ], null ] ]);
	eq('stopped: what there is counts', [ VL(6, 0, {}, {}, { end: { code: 'stopped' } }), VL(0, 0, {}, { watch_s: 30 }, { end: { code: 'stopped' } }) ], [ [ 'PASS', [ 'stopped', 'fz_better' ], 1.2 ], [ 'ABORTED', [ 'stopped', 'little_tv' ], 360.0 ] ]);
	eq('... "may be chance" is a PASS only when half as many would have shown', [ VL(5, 4)[0], VL(60, 52)[0], VL(0, 0, { watch_s: 3600 })[0], VL(5, 4, {}, { short_s: 900 })[0] ], [ 'LITTLE', 'PASS', 'LITTLE', 'DEGRADED' ]);
	let w = (a, b, ta, tb) => { let r = fz_worth(a, ta ?? 36000, b, tb ?? 36000); return [ r.lo, r.hi, r.can, r.all_s, r.half_s ]; };
	eq('what a result is worth', [ w(4, 2), w(10, 0), w(0, 0), w(8, 8, 36000, 18000) ],
		[ [ 0.05, 3.49, null, 72000, 828000 ], [ 0.0, 0.45, 'all', 0, 288000 ], [ null, null, null, null, null ], [ 0.65, 6.11, null, 18000, 396000 ] ]);
	let N = { short_s: null, drops: null, errors: null, load: null };
	eq('no port could be judged: no PASS, but a REGRESS stays one', [ VL(0, 0, N, N), VL(9, 0, N, { ...N, cap: 3 }), VL(0, 9, N, N) ], [ [ 'ABORTED', [ 'no_ports' ], 1.2 ], [ 'ABORTED', [ 'no_ports' ], 1.2 ], [ 'REGRESS', [ 'fz_worse' ], null ] ]);
	eq('ended by a limit, not put back', [ VL(0, 3, {}, {}, { end: { code: 'port_load' } })[0], VL(0, 0, {}, {}, { same: false })[0], VL(0, 0, {}, {}, { end: { code: 'overridden' } })[0] ], [ 'REGRESS', 'DEGRADED', 'ABORTED' ]);
}

/* ---- no effect at all, 12 events in a test: how often is one found? The same
 * numbers every time (a generator of its own) */
{
	let seed = 4711, rnd = () => { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return (seed >> 8) * 1.0 / (0x7fffffff >> 8); };
	let trial = (each) => {
		let D = fz_new(), at = [], t = 0, side = (x) => (int(x / 1350) % 2) ? 'b' : 'a';
		for (let i = 0; i < 12; i++) push(at, rnd() * 86400);
		at = sort(at, (x, y) => x - y);
		/* (each one a stop of 4 s, looked at only around it) */
		for (let e in at) for (let k = 0; k < each; k++) {
			let t0 = int(e) + k * 40;
			if (t0 <= t + 10) continue;
			for (let s = t0 - 9; s <= t0 + 6; s++) fz_look(D, { t: s, groups: { g: (s > t0 && s < t0 + 4) ? s - t0 : 0 }, jrn: [], exp: { lan1: [ 'g' ] }, short: [], side });
			t = t0;
		}
		return index([ 'better', 'worse' ], fz_compare(D.n.a, 43200, D.n.b, 43200)) >= 0;
	};
	for (let each in [ 1, 3 ]) {
		let n = 0;
		for (let i = 0; i < 400; i++) if (trial(each)) n++;
		ok(`no effect, freezes by ${each}: found in ${n / 4.0} %`, n <= 24);
	}
}

eq('the same evening, the same channels?', [ mixed({ channels: 3, hours: [ 0, 0, 100, 900 ] }, { channels: 4, hours: [ 0, 0, 200, 900 ] }), mixed({ channels: 2, hours: [ 0, 0, 0, 900 ] }, { channels: 9, hours: [ 0, 400, 400, 100 ] }), mixed(null, null) ],
	[ [], [ 'channels', 'hours' ], [] ]);

/* ---- the order of the turns: by chance, within the limits, for any seed */
{
	let bad = 0, first = {}, ab = 0, n = 0, order = (seed, t) => { let G = plan_new(seed, t), l = []; for (let i = 0; i < 40; i++) push(l, plan_next(G)); return l; };
	for (let seed = 1; seed <= 1000; seed++) {
		let most = [ 120, 540, null ][seed % 3], t = turns(86400, most), l = order(seed * 7919, t), gap = 0;
		for (let x in l) {
			if (x.side == 'a') { gap += x.secs; if (x.secs < 135) bad++; }
			else { if (x.secs > (most ?? 3600) || x.secs < min(t.on, 300) * 0.8 || gap < OFF_MIN) bad++; gap = 0; ab++; }
			n++;
		}
		first[sprintf('%J', slice(l, 0, 8))] = 1;
	}
	eq('1000 seeds: never longer than allowed, never less than 135 s in between', [ bad, OFF_MIN ], [ 0, 135 ]);
	ok(`... and not always the same order (${length(first)} of them)`, length(first) >= 800 && ab > n / 4);
	eq('the same seed, the same order', sprintf('%J', order(5, turns(86400, null))), sprintf('%J', order(5, turns(86400, null))));
}

/* ---- texts */
let ev = (d, l) => event_text({ type: 'change_test', d }, l);
eq('in the notifications', [ ev({ op: 'start', list: [ { id: 'snooping', value: 0 }, { id: 'port_flood', port: 'lan1', value: 0 } ] }, 'en'), ev({ op: 'end', v: 'PASS' }, 'pl') ],
	[ 'Trying a change: snooping = 0, port_flood lan1 = 0', 'Próba zmiany: koniec, wynik PASS' ]);

/* ---- rpcd: what is let through */
let dir = `/tmp/ispt-lab-${time()}`;
fs.mkdir(dir);
fs.mkdir(`${dir}/lab`);
global.ISPT_TEST = { rundir: dir, vardir: dir, etc: dir, sysnet: `${dir}/net`, pidfile: `${dir}/pid` };
global.UCI_GET = {};
let m = loadfile('root/usr/share/rpcd/ucode/luci.isp_tester')()['luci.isp_tester'];
let ask = (spec, more) => { let r = m.change_test_start.call({ args: { spec, min_ports: 0, confirm: true, ...(more ?? {}) } }); return r.result ? 'ok' : r.error; };
let got = () => { let t = fs.readfile(`${dir}/lab.req`); fs.unlink(`${dir}/lab.req`); if (!t) return null; let q = json(trim(t)); delete q.ts; return q; };
eq('monitoring off', ask(S()), 'not_running');
fs.writefile(`${dir}/pid`, `${fs.readlink('/proc/self')}\n`);
eq('not confirmed, an access point', [ ask(S(), { confirm: false }), (() => { global.UCI_GET['isp_tester.general.role'] = 'ap'; let r = ask(S()); delete global.UCI_GET['isp_tester.general.role']; return r; })() ], [ 'confirm', 'ap' ]);
eq('passed on, known fields only', [ ask(S({ br: 'br-lan; reboot', changes: [ { id: 'port_flood', port: 'lan1', value: 0, cmd: 'x' } ], rollback_policy: { cpu_pct: 80, x: 1 } }), { min_ports: 2 }), got() ],
	[ 'ok', { op: 'start', spec: { v: 1, baseline_sec: 60, soak_sec: 60, target_scope: { kind: 'vlan', ports: [] }, changes: [ { id: 'port_flood', value: 0, port: 'lan1' } ], rollback_policy: { cpu_pct: 80 } }, min_ports: 2 } ]);
fs.unlink(`${dir}/lab.req`);
eq('the long test', [ ask(S({ long: { by: 'clock', secs: 86400, x: 1 } })), got().spec.long, ask(S({ long: { by: '; reboot', secs: 86400 } })), ask(S({ long: { by: 'clock', secs: 'x' } })) ], [ 'ok', { by: 'clock', secs: 86400 }, 'bad_spec', 'bad_spec' ]);
eq('refused', [ ask(null), ask(S({ changes: [ { id: 'snooping', value: '0; reboot' } ] })), ask(S({ changes: [ { id: 'port_flood', port: '$(reboot)', value: 0 } ] })), ask(S({ target_scope: { kind: 'ports', ports: [ '../x' ] } })), ask(S({ rollback_policy: { cpu_pct: 'x' } })), ask(S(), { min_ports: 99 }) ],
	[ 'bad_spec', 'bad_spec', 'bad_spec', 'bad_spec', 'bad_spec', 'bad_spec' ]);
eq('too short is refused here already, as in labcase.uc', filter(IDS, (id) => length(filter(CHANGES[id].vals, (v) => {
	let least = CHANGES[id].least, short = least && index(least.vals, v) >= 0, at = (s) => ask(S({ soak_sec: s, changes: [ { id, value: v, port: 'lan1' } ] }));
	return at((least?.s ?? 300) - 1) != (short ? 'too_short' : 'ok') || at(300) != 'ok';
}))), []);
eq('every change can be asked for', filter(IDS, (id) => ask(S({ soak_sec: 300, changes: [ { id, value: 0, port: 'lan1' } ] })) != 'ok'), []);
eq('every limit too', filter(keys(LIMITS), (k) => { fs.unlink(`${dir}/lab.req`); ask(S({ rollback_policy: { [k]: LIMITS[k][0] } })); return got()?.spec?.rollback_policy?.[k] != LIMITS[k][0]; }), []);
fs.writefile(`${dir}/lab.json`, sprintf('%J', { run: { phase: 'soak' } }));
eq('one at a time, stop', [ ask(S()), m.change_test_stop.call({ args: {} }).result, got() ], [ 'busy', true, { op: 'stop' } ]);
fs.writefile(`${dir}/lab/5.json`, '{"ts":5}');
let rep = (id) => { let r = m.change_test_report.call({ args: { id } }); return r.report ?? r.error; };
eq('a report', [ rep(5), rep(6), rep('../../etc/passwd') ], [ { ts: 5 }, 'gone', 'bad_id' ]);

system([ 'rm', '-rf', dir ]);
done('test_lab');
