'use strict';

/* fixes of review round 28: the clock set after a start */

import { eq, done } from './t.uc';
import { clk_tail } from '../../root/usr/share/isp-tester/lib/clock.uc';

/* the boot before (right clock) left 100 .. 900, this one began again at 200 */
const TS = [ 100, 210, 220, 900, 205, 215, 225 ];
eq('only what this boot noted', clk_tail(TS, 200, 230), 3);
eq('nothing noted yet: nothing', clk_tail(slice(TS, 0, 4), 200, 230), 0);
eq('the clock ahead of the boot before', clk_tail([ 100, 110, 200, 210 ], 200, 230), 2);
eq('a list of its own', clk_tail([ 200, 200, 210 ], 200, 230), 3);
eq('empty', clk_tail([], 200, 230), 0);

done('test_review28_04');
