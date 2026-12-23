'use strict';

/* fixes of review round 28, second pass: restarts of the collector */

import { eq, ok, done } from './t.uc';
import { boot_init, su, run, own_restart, run_start, boot_resume, full_dur, boot_step } from '../../root/usr/share/isp-tester/lib/boot.uc';

let UP = 400, evs = [];
boot_init({ cfg: { wan: { enabled: true } }, events: () => evs, uptime_s: () => UP, ntp: () => ({}), targets: () => ({}), wansess: () => ({}) });
const T = time();

/* ---- settings saved 6 min after the router's start: it is still known */
su.on = false; su.boot = su.end = su.last = null;
run_start({ ts: T - 5, started: T - 395, su: T - 400, su_on: null, su_end: T - 330, su_last: T - 500 });
boot_resume(0);
eq('the start of the run before', [ su.boot, su.end, su.last ], [ T - 400, T - 330, T - 500 ]);
ok('the second router lost the stream while this one restarted', own_restart(T - 450));
ok('... and at the first query after it', own_restart(T - 100));
ok('... not now', !own_restart(T));
su.on = false; su.boot = su.end = su.last = null;
run_start({ ts: T - 5 - 7200, started: T - 395 - 7200, su: T - 400 - 7200, su_on: null, su_end: T - 330 - 7200, su_last: T - 500 });
boot_resume(7200);
eq('the clock was set between the two runs', [ su.boot, su.end, su.last ], [ T - 400, T - 330, T - 500 ]);

/* ---- a fault of the run before, the clock set (2 h back or forward) while it
 * goes on: how long it lasted. The entries keep the old time */
UP = 5 * 3600;
let end = (src) => full_dur({ ts: T, type: 'wan_up', src, d: { dur: 60 } });
for (let by in [ 7200, -7200, 86400 ]) {
	const O = T - by;      /* this moment in the old clock */
	evs = [ { ts: O - 9000, type: 'wan_down', src: 'a', d: {} }, { ts: O - 8000, type: 'wan_up', src: 'a', d: {} },
		{ ts: O - 3600, type: 'wan_down', src: 'wan', d: {} } ];
	run_start({ ts: O - 100, started: O - 4000 });
	boot_step(by);
	eq(`outage of an hour, clock set by ${by} s`, end('wan'), 3600);
	eq('... one that had ended', end('a'), null);
	/* one of this run after it: counted right by itself */
	push(evs, { ts: T, type: 'wan_up', src: 'wan', d: {} }, { ts: T, type: 'wan_down', src: 'wan', d: {} });
	sort(evs, (x, y) => x.ts - y.ts);
	eq('... the next one', end('wan'), null);
}

done('test_review28b_04');
