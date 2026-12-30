'use strict';

/* the change lab: when a change was on. One list for the entries left out, the
 * timeline and the report; a step of the clock, a restart of the monitor */

import * as fs from 'fs';
import { eq, done } from './t.uc';
import { VARDIR, mono, now } from '../../root/usr/share/isp-tester/lib/common.uc';
import { clk } from '../../root/usr/share/isp-tester/lib/clock.uc';
import { L, lab_event, lab_log, lab_init, lab_boot, lab_poll, lab_at, lab_on, lab_shift } from '../../root/usr/share/isp-tester/lib/lab.uc';

let log = [];
lab_init({ emit: (l, a, s, t, d, ts) => push(log, { d, ts }), watched: () => ({}) });
let st = (o) => fs.writefile(`${VARDIR}/lab.run`, sprintf('%J', { v: 1, tag: '5', id: 5, tv: true, what: [ { id: 'querier', value: 0 } ], long: {}, ...o }));
let file = () => json(fs.readfile(`${getenv('ISP_TESTER_RUNDIR')}/lab.wins.json`)).list;
let run = (spec) => { L.run = { ts: 5, tag: '5', spec: { changes: [ { id: 'querier', value: 0 } ], ...spec }, proc: null }; };
let t = now(), m = mono();
let near = (a, b) => a != null && b != null && a - b <= 1 && b - a <= 1;

/* ---- on, off, on: a window each, TV only */
run({ changes: [ { id: 'port_flood', port: 'lan1', value: 0 } ], long: { by: 'clock', secs: 86400 } });
st({ on_m: m - 500, off_m: null, turn: 1 }); lab_poll();
eq('on: the TV is left out, the Internet is not', [ lab_at(t, 'iptv'), lab_at(t, 'wan'), lab_on() ], [ 'lab', null, false ]);
st({ on_m: m - 500, off_m: m - 300, turn: 1 }); lab_poll();
eq('off again', [ lab_at(t, 'iptv'), lab_at(t - 400, 'iptv'), lab_at(t - 290, 'iptv'), lab_at(t - 200, 'iptv') ], [ null, 'lab', 'lab', null ]);
st({ on_m: m - 100, off_m: null, turn: 2 }); lab_poll(); lab_poll();
eq('two windows, one entry in the log', [ map(file()[0].wins, (w) => [ near(w[0], t - (w[1] ? 500 : 100)), w[1] ? near(w[1], t - 300) : null ]), length(log), log[0].d.op ], [ [ [ true, true ], [ true, null ] ], 1, 'start' ]);

/* ---- the clock is set an hour back: a trusted one leaves the log as it is */
lab_shift(-3600);
let w = L.tests[0].wins;
eq('what is over stays, what is on goes on by the new clock', [ near(w[0][0], t - 500), near(w[1][0], t - 100 - 3600), w[1][1] ], [ true, true, null ]);
lab_poll();
eq('... and is not taken for another one', length(L.tests[0].wins), 2);
lab_shift(3600);
clk.on = true;
lab_shift(3600);
eq('not trusted yet: the log of this boot moves, the windows with it', near(L.tests[0].wins[0][0], t - 500 + 3600), true);
lab_shift(-3600);
clk.on = false;

/* ---- a querier's change may show for 270 s after it is back */
L.tests = [];
run({ long: { by: 'clock', secs: 86400 } });
st({ on_m: m - 500, off_m: null, turn: 1 }); lab_poll();
st({ on_m: m - 500, off_m: m - 100, turn: 1 }); lab_poll();
eq('its traces are left out as long', [ lab_at(t, 'iptv'), lab_at(t + 160, 'iptv'), lab_at(t + 180, 'iptv') ], [ 'lab', 'lab', null ]);

/* ---- what else stops the TV meanwhile: handed to the runner */
L.run.why = null;
for (let e in [ { type: 'wan_down', ts: t - 40 }, { type: 'wan_down', ts: t - 30, host: 'B' }, { type: 'wan_up', ts: t - 10 }, { type: 'wan_fix', ts: t - 5 }, { type: 'stream_stall', ts: t } ]) lab_event(e);
lab_log({ prog: 'wan-watchdog.sh', msg: 'no Internet, eth1 reset', ts: t });
lab_log({ prog: 'crond', msg: 'USER root cmd /root/wan-watchdog.sh', ts: t });
eq('an outage, a repair, a script of the user', map(L.run.why, (c) => [ c.k, near(c.a, m - (c.k == 'net' ? 100 : c.k == 'repair' ? 5 : 0)), c.b != null ]), [ [ 'net', true, true ], [ 'repair', true, true ], [ 'script', true, true ] ]);

/* ---- the monitor is started again */
let boot = (o, wins) => {
	L.run = null; L.tests = [ { ts: 5, tv: true, what: [], wins } ]; log = [];
	if (o) st(o); else fs.unlink(`${VARDIR}/lab.run`);
	lab_boot();
	fs.unlink(`${VARDIR}/lab.run`);
	return L.tests[0].wins;
};
eq('in a turn without the change: nothing is left out from now on', [ map(boot({ on_m: m - 500, off_m: m - 300, turn: 1 }, [ [ t - 500, t - 300 ] ]), (x) => near(x[1], t - 300)), lab_at(t + 3, 'iptv'), lab_at(t + 3, 'wan') ], [ [ true ], null, null ]);
eq('in one with it: until it is taken back, and the TV only', [ length(boot({ on_m: m - 100, off_m: null, turn: 1 }, [ [ t - 100, null ] ])), lab_at(t + 3, 'iptv'), lab_at(t + 3, 'wan'), lab_at(t + 90, 'iptv') ], [ 1, 'lab', null, null ]);
eq('... begun after the last look', length(boot({ on_m: m - 2, off_m: null, turn: 2 }, [ [ t - 900, t - 700 ] ])), 2);
eq('before the first change', [ boot({ on_m: null, turn: null }, []), lab_at(t + 3, 'iptv') ], [ [], null ]);
let up = +split(fs.readfile('/proc/uptime'), ' ')[0];
eq('the router was restarted: over by then', [ near(boot(null, [ [ t - int(up) - 900, null ] ])[0][1], t - int(up)), lab_at(t, 'iptv') ], [ true, null ]);

/* ---- what is left of a long test after a restart of the router */
{
	fs.mkdir(getenv('ISP_TESTER_ETC'));
	let f = `${getenv('ISP_TESTER_ETC')}/lab.part.json`, part = { v: 1, ts: t - 9000, upto: t - 600, secs: 8400, spec: { changes: [ { id: 'querier', value: 0 } ], long: {} }, verdict: 'LITTLE', why: [ 'fz_same' ], compare: [], long: { a: {}, b: {} } };
	let again = (text) => { L.run = null; L.res = []; log = []; fs.unlink(`${VARDIR}/lab.run`); fs.writefile(f, text); lab_boot(); return map(L.res, (r) => [ r.verdict, r.why, r.upto == t - 600 ]); };
	eq('the result until then', [ again(sprintf('%J', part)), map(log, (e) => e.d.why), fs.stat(f) ], [ [ [ 'LITTLE', [ 'reboot', 'fz_same' ], true ] ], [ [ 'reboot' ] ], null ]);
	eq('a file cut in the middle, or something else in it', [ again(substr(sprintf('%J', part), 0, 90)), again('{"ts":5}'), again(''), fs.stat(f) ], [ [], [], [], null ]);
}

done('test_labwins');
