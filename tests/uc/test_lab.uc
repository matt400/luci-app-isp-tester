'use strict';

/* the change lab: what may be asked for, the limits, the verdict, rpcd */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { CHANGES, IDS, LIMITS, spec_clean, spec_secs, flood_pct, trip, compare, verdict } from '../../root/usr/share/isp-tester/lib/labcase.uc';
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
eq('the helper lost packets itself', V({}, { cc: 5000, gaps: 90, cap: 7 }), [ 'PASS', [ 'same' ] ]);
eq('not put back: never a clean PASS', [ V({}, {}, { same: false }), V({}, {}, { back: false }) ], [ [ 'DEGRADED', [ 'not_same' ] ], [ 'DEGRADED', [ 'no_return' ] ] ]);
eq('a counter that is not there', filter(compare(W({ drops: null }), W()), (m) => m.id == 'drops')[0].res, 'nodata');
eq('what a short PASS does not rule out', verdict({ A: W(), B: W(), same: true, back: true }).rule_out, 180.0);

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
eq('refused', [ ask(null), ask(S({ changes: [ { id: 'snooping', value: '0; reboot' } ] })), ask(S({ changes: [ { id: 'port_flood', port: '$(reboot)', value: 0 } ] })), ask(S({ target_scope: { kind: 'ports', ports: [ '../x' ] } })), ask(S({ rollback_policy: { cpu_pct: 'x' } })), ask(S(), { min_ports: 99 }) ],
	[ 'bad_spec', 'bad_spec', 'bad_spec', 'bad_spec', 'bad_spec', 'bad_spec' ]);
eq('every change can be asked for', filter(IDS, (id) => ask(S({ changes: [ { id, value: 0, port: 'lan1' } ] })) != 'ok'), []);
eq('every limit too', filter(keys(LIMITS), (k) => { fs.unlink(`${dir}/lab.req`); ask(S({ rollback_policy: { [k]: LIMITS[k][0] } })); return got()?.spec?.rollback_policy?.[k] != LIMITS[k][0]; }), []);
fs.writefile(`${dir}/lab.json`, sprintf('%J', { run: { phase: 'soak' } }));
eq('one at a time, stop', [ ask(S()), m.change_test_stop.call({ args: {} }).result, got() ], [ 'busy', true, { op: 'stop' } ]);
fs.writefile(`${dir}/lab/5.json`, '{"ts":5}');
let rep = (id) => { let r = m.change_test_report.call({ args: { id } }); return r.report ?? r.error; };
eq('a report', [ rep(5), rep(6), rep('../../etc/passwd') ], [ { ts: 5 }, 'gone', 'bad_id' ]);

system([ 'rm', '-rf', dir ]);
done('test_lab');
