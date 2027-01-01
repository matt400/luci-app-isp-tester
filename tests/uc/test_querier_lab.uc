'use strict';

/* a test that runs changes the bridge on purpose: said as a test, not as "a
 * network restart without the script". What it did not change is still a fault */

import { eq, done } from './t.uc';
import { now } from '../../root/usr/share/isp-tester/lib/common.uc';
import { q, querier_init, querier_out, by_test } from '../../root/usr/share/isp-tester/lib/querier.uc';
import { L, lab_changes } from '../../root/usr/share/isp-tester/lib/lab.uc';

querier_init({ cfg: { querier: { mode: 'backup', igmp_version: 2 } }, testing: lab_changes });
q.br = 'br0'; q.vlan = 20; q.up = 'eth1';

let codes = (diff) => {
	q.test = by_test(diff);
	q.diff = filter(diff, (d) => index(q.test, d) < 0);
	return map(querier_out().reasons, (r) => [ r.c, r.what ]);
};
let run = (...changes) => { L.run = { spec: { changes } }; };
let off = [ 'snooping', 'router_port' ];

eq('no test: a fault', codes(off), [ [ 'querier_diff', off ] ]);
run({ id: 'snooping', value: 0 });
eq('snooping off by a test', codes(off), [ [ 'querier_test', off ] ]);
eq('... the filter is gone as well: a fault of its own', codes([ ...off, 'filter' ]), [ [ 'querier_diff', [ 'filter' ] ], [ 'querier_test', off ] ]);
eq('... a turn without the change', codes([]), []);
run({ id: 'querier', value: 0 });
eq('the querier off by a test explains no snooping', codes([ 'snooping', 'querier' ]), [ [ 'querier_diff', [ 'snooping' ] ], [ 'querier_test', [ 'querier' ] ] ]);
run({ id: 'port_router', port: 'lan1', value: 1 });
eq('another port', codes([ 'router_port' ]), [ [ 'querier_diff', [ 'router_port' ] ] ]);
run({ id: 'port_router', port: 'eth1', value: 1 });
eq('the port towards the ISP', codes([ 'router_port' ]), [ [ 'querier_test', [ 'router_port' ] ] ]);

/* ---- over: what it has left is being taken back; not for ever */
L.run = null;
L.tests = [ { ts: 5, end: now() - 5, what: [ { id: 'snooping', value: 0 } ], wins: [] } ];
eq('just over', codes(off), [ [ 'querier_test', off ] ]);
L.tests[0].end = now() - 60;
eq('still off a minute later: a fault', codes(off), [ [ 'querier_diff', off ] ]);

done('test_querier_lab');
