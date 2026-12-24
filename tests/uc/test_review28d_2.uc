'use strict';

/* fixes of review round 28, fourth pass: a DNS server that is still bad after
 * the settings were saved is known only from the second dump on (5 min later) */

import { eq, done } from './t.uc';
import { wan_init, dns, dns_log_line, dns_judge_servers } from '../../root/usr/share/isp-tester/lib/wan.uc';

const T = time(), S = '192.0.2.53';
let out = [], open = { ts: T - 900, type: 'dns_server_bad', src: S, d: { server: S } };
wan_init({ cfg: { interval: 10, wan: { interface: 'wan' }, dns: { enabled: true, warn_pct: 10, min_queries: 5, dump: 300 } },
	emit: (l, a, s, t, d) => { push(out, t); open = null; }, left_open: (t, e, s) => (t == 'dns_server_bad' && s == S) ? open : null });
let dump = (n, sent, retried) => {
	dns_log_line({ prog: 'dnsmasq', pid: 7, ts: T + n * 300, msg: `server ${S}#53: queries sent ${sent}, retried ${retried}, failed 0` });
	dns_judge_servers();
};
dump(0, 100, 50);
dump(1, 200, 110);
eq('still bad: known, not logged (and sent) a second time', [ out, dns.srv_bad[S] ], [ [], true ]);
dump(2, 300, 110);
eq('good again: its end, once', out, [ 'dns_server_ok' ]);
dump(3, 400, 170);
eq('bad again: a new one', out, [ 'dns_server_ok', 'dns_server_bad' ]);

done('test_review28d_2');
