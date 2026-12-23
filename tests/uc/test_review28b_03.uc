'use strict';

/* fixes of review round 28, second pass: log times, clock step, the router's own address */

import { eq, ok, done } from './t.uc';
import { parse_log_line, log_udp_line } from '../../root/usr/share/isp-tester/lib/parsers.uc';

/* ---- summer time: the text of the log has no offset (TZ is read once per
 * process, so each zone in its own) */
if (getenv('B03_TZ')) {
	for (let t in [ 1782900000, 1792888200, 1792891800, 1766480000 ])
		printf('%d ', parse_log_line(log_udp_line(`<30>Nov 23 09:05:07 [${t}.123] pppd[123]: x`)).ts - t);
	exit(0);
}
import * as fs from 'fs';
let f = fs.popen(`TZ=CET-1CEST,M3.5.0,M10.5.0/3 B03_TZ=1 ${getenv('UCODE') || 'ucode'} -L '${getenv('PWD')}/tests/uc/stub/*.uc' '${getenv('PWD')}/tests/uc/test_review28b_03.uc'`, 'r');
let off = split(trim(f.read('all')), ' ');
f.close();
eq('a message in summer, in winter: its own time', [ off[0], off[3] ], [ '0', '0' ]);
/* the hour that comes twice: the one nearer to now */
eq('the hour that comes twice: one of the two', [ off[1] in [ '0', '3600' ], off[2] in [ '0', '-3600' ] ], [ true, true ]);

done('test_review28b_03');
