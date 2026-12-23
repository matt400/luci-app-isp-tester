'use strict';

/* fixes of review round 28, second pass: restarts of the collector */

import { eq, ok, done } from './t.uc';
import { boot_init, su, run, own_restart, run_start, boot_resume } from '../../root/usr/share/isp-tester/lib/boot.uc';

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

done('test_review28b_04');
