'use strict';

/* the nft rule of an active test for PORT VLAN GROUP, ending after 3 s (used by
 * test_igmp.py) */

import { filter_text } from '../../root/usr/share/isp-tester/lib/tvtest.uc';

print(filter_text('isp_tester_t1', ARGV[0], int(ARGV[1]), false, [ ARGV[2] ], 3));
