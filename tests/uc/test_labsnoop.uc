'use strict';

/* "should IGMP snooping be on?" (lib/labsnoop.uc): both stages' rules, every row
 * of the answers, and how often chance alone gives one */

import { eq, ok, done } from './t.uc';
import { stop_who, tries_judge, snoop_answer, forecast, redo } from '../../root/usr/share/isp-tester/lib/labsnoop.uc';
import { spec_clean, spec_wall, spec_wash, spec_most, blind_to } from '../../root/usr/share/isp-tester/lib/labcase.uc';
import { fz_compare, fz_worth, plan_new, plan_next } from '../../root/usr/share/isp-tester/lib/lablong.uc';

/* ---- the spec: nothing in it is chosen by the page */
let sp = spec_clean({ v: 1, ask: 'snooping', changes: [ { id: 'offload', value: 0 } ], rollback_policy: { cpu_pct: 1 }, long: { by: 'clock', secs: 1 } }).spec;
eq('only the question is taken', [ sp.changes, sp.long, sp.target_scope.kind, sp.rollback_policy.cpu_pct ], [ [ { id: 'snooping', value: 0 } ], { by: 'watch', secs: 604800 }, 'vlan', 95 ]);
eq('the same when it is checked again', sprintf('%J', spec_clean(sp).spec), sprintf('%J', sp));
eq('another question', spec_clean({ v: 1, ask: 'querier' }).err, 'bad_spec');
eq('its times', [ spec_wall(sp), spec_wash(sp), spec_most(sp) ], [ 14 * 86400, 270, null ]);

/* ---- stage 1 */
let T = (...l) => map(l, (s) => type(s) == 'object' ? s : s == null ? { s } : { s, k: 'input', who: 'home' });
eq('the first one', tries_judge([], 0), { next: 'try' });
eq('nothing stopped: stage 2', tries_judge(T(null), 0), { next: 'long' });
eq('one stop is none yet', tries_judge(T(255), 0), { next: 'try' });
eq('a second one after the same time', tries_judge(T(255, 262), 0), { next: 'over', stop: 258, who: 'home' });
eq('... but it stops with snooping on, too', tries_judge(T(255, 262), 1), { next: 'over', once: true });
eq('at another time: a third trial', tries_judge(T(255, 700), 0), { next: 'try' });
eq('... that is like one of them', tries_judge(T(255, 700, 240), 0).stop, 247);
eq('... or not', tries_judge(T(255, 700, 400), 0), { next: 'over', once: true });
eq('two of different kinds confirm nothing', tries_judge(T({ s: 3, k: 'port', who: 'router' }, { s: 20, k: 'input', who: 'isp' }), 0), { next: 'try' });
eq('one stop and two without', tries_judge(T(255, null, null), 0), { next: 'over', once: true });
let F = { s: 5, k: 'full', port: 'lan1' };
eq('a port that fills up, twice', [ tries_judge([ F ], 0), tries_judge([ F, F ], 0) ], [ { next: 'try' }, { next: 'over', full: true } ]);
eq('who has to do something', [ stop_who('input', 260, 20), stop_who('input', 30, 20), stop_who('input', null, 20), stop_who('input', null, null), stop_who('port', 10, 10) ], [ 'home', 'isp', 'home', null, 'router' ]);

/* ---- every row of the answers */
let L = (o) => ({ n: { a: 0, b: 0 }, ta: 90000, tb: 90000, f: 'none', worth: { can: null, half_s: 7200 }, ...(o ?? {}) });
let A = (j, l) => { let a = snoop_answer({ judge: j, long: l }); return [ a.a, a.why ]; };
eq('leave it on: it stops without', snoop_answer({ judge: tries_judge(T(255, 262), 0) }), { a: 'on', why: 'stops', s: 258, who: 'home' });
eq('leave it on: the ports are too small', [ A(tries_judge([ F, F ], 0)), A({}, L({ harm: true, f: 'better' })) ], [ [ 'on', 'full' ], [ 'on', 'full' ] ]);
eq('better off', A({}, L({ f: 'better' })), [ 'off', 'fewer' ]);
eq('leave it on: more freezes without', A({}, L({ f: 'worse' })), [ 'on', 'worse' ]);
eq('no matter, and it would have shown', A({}, L({ f: 'same', worth: { can: 'half' } })), [ 'same', 'same' ]);
eq('no freeze at all in days', A({}, L({ ta: 200000, tb: 200000 })), [ 'same', 'quiet' ]);
eq('not known yet, and how much longer', snoop_answer({ judge: {}, long: L({ f: 'same' }) }), { a: 'unknown', why: 'little', more: 7200 });
eq('... without a freeze', snoop_answer({ judge: {}, long: L({ worth: {} }) }).more, 2 * (172800 - 90000));
eq('the turns ended by themselves', A({}, L({ stop: 'tv_stop' })), [ 'on', 'stops' ]);
eq('ended before anything was known', [ A({ next: 'try' }), A({ once: true }) ], [ [ 'unknown', 'early' ], [ 'unknown', 'once' ] ]);

/* ---- what is to be expected */
let C = (o) => forecast({ flood: 20, flood_max: 60, who: 'isp', reports: true, shared: [], ...(o ?? {}) });
eq('the operator asks, there is room', C(), { a: null, why: [ 'fits', 'isp_asks', 'reports' ] });
eq('the router asks: not while it is off', C({ who: 'router' }).a, 'on');
eq('no room', [ C({ flood: 80 }).a, C({ flood: 80 }).why[0] ], [ 'on', 'flood' ]);
eq('nothing known', C({ flood: null, who: null, reports: null, shared: [ 'wifi' ] }), { a: null, why: [ 'flood_unknown', 'wifi', 'who_unknown' ] });

/* ---- the setup it holds for */
let was = { querier: 'router', router: { up: 2, lan1: 1 }, decoders: 2, ports: { lan1: 1000 }, openwrt: '25.12.0' };
eq('nothing is different', redo(was, { ...was, router: { up: 2, lan1: 1 } }), []);
eq('what is', redo(was, { querier: 'backup', router: { up: 1, lan1: 1 }, decoders: 3, ports: { lan1: 100 }, openwrt: '25.12.1' }), [ 'querier', 'router', 'decoders', 'ports', 'openwrt' ]);
eq('not known is not different', redo(was, { querier: null }), []);

/* ---- without any effect: how often is there one? Turns of up to 3 h, each less
 * 270 s, freezes by chance, ended when there are enough to notice half as many */
let x = 20261230, rnd = () => { x = (x * 1103515245 + 12345) & 0x7fffffff; return (x >> 8) / 8388608.0; };
function whole(an_hour, effect) {
	let G = plan_new(int(rnd() * 1e9), { on: 10800, off: 10800 }), t = { a: 0.0, b: 0.0 }, n = { a: 0, b: 0 };
	while (t.a + t.b < 604800) {
		let p = plan_next(G), s = p.secs - 270, per = an_hour / 3600.0 * (p.side == 'b' ? effect : 1);
		if (s <= 0) continue;
		t[p.side] += s;
		/* (steps of 5 min: one episode in each at most) */
		for (let i = 0; i < s; i += 300) if (rnd() < per * 300) n[p.side]++;
		if (n.a + n.b > 0 && fz_worth(n.a, t.a, n.b, t.b).can == 'half') break;
	}
	let f = fz_compare(n.a, t.a, n.b, t.b);
	return snoop_answer({ judge: {}, long: { n, ta: t.a, tb: t.b, f, worth: fz_worth(n.a, t.a, n.b, t.b) } });
}
let N = 200, wrong = 0, said = {};
for (let r in [ 0.3, 1.0 ]) for (let i = 0; i < N; i++) {
	let a = whole(r, 1);
	said[a.a] = (said[a.a] ?? 0) + 1;
	if (a.a == 'on' || a.a == 'off') wrong++;
}
ok(`chance alone seldom gives an answer (${wrong} of ${2 * N}, ${sprintf('%J', said)})`, wrong <= 2 * N * 0.07);
let found = 0;
for (let i = 0; i < 40; i++) if (whole(1.0, 0.25).a == 'off') found++;
ok(`a quarter of the freezes is noticed (${found} of 40)`, found >= 36);

done('test_labsnoop');
