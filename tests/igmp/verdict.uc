'use strict';

/* isp-tester-igmp's status on stdin, the tests as argument: the results and the
 * causes the collector makes of them (used by test_igmp.py) */

import { stdin } from 'fs';
import { active_judge } from '../../root/usr/share/isp-tester/lib/tvactive.uc';
import { causes } from '../../root/usr/share/isp-tester/lib/tvcause.uc';

let res = active_judge(json(stdin.read('all')), split(ARGV[0], ','));
print(sprintf('%J', { res, causes: causes({ active: res }) }));
