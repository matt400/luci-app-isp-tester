'use strict';

/* fixes of review round 28, second pass: log times, clock step, the router's own address */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { parse_log_line, log_udp_line } from '../../root/usr/share/isp-tester/lib/parsers.uc';

/* ---- summer time: the text of the log has no offset (TZ is read once per
 * process, so each zone in its own) */
if (getenv('B03_TZ')) {
	for (let t in [ 1782900000, 1792888200, 1792891800, 1766480000 ])
		printf('%d ', parse_log_line(log_udp_line(`<30>Nov 23 09:05:07 [${t}.123] pppd[123]: x`)).ts - t);
	exit(0);
}

let f = fs.popen(`TZ=CET-1CEST,M3.5.0,M10.5.0/3 B03_TZ=1 ${getenv('UCODE') || 'ucode'} -L '${getenv('PWD')}/tests/uc/stub/*.uc' '${getenv('PWD')}/tests/uc/test_review28b_03.uc'`, 'r');
let off = split(trim(f.read('all')), ' ');
f.close();
eq('a message in summer, in winter: its own time', [ off[0], off[3] ], [ '0', '0' ]);
/* the hour that comes twice: the one nearer to now */
eq('the hour that comes twice: one of the two', [ off[1] in [ '0', '3600' ], off[2] in [ '0', '-3600' ] ], [ true, true ]);

/* ---- the clock was set by NTP two hours forward between two ticks */
import { log_restep } from '../../root/usr/share/isp-tester/lib/logrules.uc';
import { lm_note, lm_watch, lm_take, lm_shift } from '../../root/usr/share/isp-tester/lib/linkmon.uc';
import { now, mono } from '../../root/usr/share/isp-tester/lib/common.uc';
let T = now(), M = mono();
eq('a message from before the step moves, one from after it does not',
	[ log_restep(T - 7208, 7200, T), log_restep(T - 3, 7200, T), log_restep(T + 7192, -7200, T), log_restep(T - 3, -7200, T) ],
	[ T - 8, T - 3, T - 8, T - 3 ]);
lm_watch([ 'lan1' ]);
lm_note('lan1', false, T - 7208, M - 8);
lm_note('lan1', true, T - 4, M - 4);
lm_note('lan1', false, T - 2, M - 2);
lm_shift(7200);
eq('a link change announced after the step is not moved by it too', map(lm_take('lan1').downs, (x) => x.t), [ T - 8, T - 2 ]);

done('test_review28b_03');
