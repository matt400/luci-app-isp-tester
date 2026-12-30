'use strict';

/* when a traceroute is made: one when a loss begins, none while it goes on, not
 * more often than trace_cooldown (needs ISP_TESTER_TRACEROUTE, set by run.sh) */

import * as fs from 'fs';
import { eq, done } from './t.uc';
import { TRACEROUTE, MTR } from '../../root/usr/share/isp-tester/lib/common.uc';
import { wan_init, ping_judge, trace_file } from '../../root/usr/share/isp-tester/lib/wan.uc';

eq('a tool to call', !!(MTR || TRACEROUTE), true);

let evs = [], runs = [], cfg = { interval: 10, wan: { interface: 'wan', gateway: '192.0.2.1', loss_warn: 5, loss_fail: 50, rtt_warn: 80, jitter_warn: 0,
	trace: true, trace_cooldown: 600, ping_per_read: 30, ping_read_s: 30 }, dns: { warn_pct: 10 } };
wan_init({ cfg, emit: (lvl, area, src, type, d) => push(evs, { type, d }) });

/* it ends at once, with a path */
let left = null;
global.ULOOP_PROCESS = (bin, args, env, cb) => {
	push(runs, args[1]);
	fs.writefile(trace_file(), MTR ? '  1.|-- 192.0.2.1   0.0%    10    1.0   1.1   1.0   1.2   0.1\n' : ' 1  192.0.2.1  1.0 ms  1.1 ms  1.0 ms\n');
	left = cb;
	return { pid: () => 0 };
};
global.ISPT_SKIP = 0;
/* a reading every 30 s: the share of the pings lost to one of the two */
function read(loss) {
	global.ISPT_SKIP += 30;
	let ts = time() + global.ISPT_SKIP;
	ping_judge({ '1.1.1.1': { ts, ping: 8, ping_droprate: loss, ping_stddev: 0.3 }, '8.8.8.8': { ts, ping: 8, ping_droprate: 0, ping_stddev: 0.3 } });
	if (left) { let cb = left; left = null; cb(0); }
	return length(runs);
}

eq('no loss: none', [ read(0), read(0) ], [ 0, 0 ]);
eq('a loss begins: one', read(0.2), 1);
eq('... to the target that lost', match(runs[0], / 1\.1\.1\.1 /) != null, true);
eq('... with its path on the timeline', map(filter(evs, (e) => e.type == 'trace'), (e) => [ e.d.trig, length(e.d.hops) ]), [ [ 'target_degraded', 1 ] ]);
let n = 1;
for (let i = 0; i < 40; i++) n = read(0.2);
eq('it goes on for 20 min, longer than the cooldown: no other', n, 1);
for (let i = 0; i < 3; i++) read(0);
eq('another one begins later: one more', read(0.2), 2);
for (let i = 0; i < 3; i++) read(0);
eq('and one within the cooldown: none', read(0.2), 2);
for (let i = 0; i < 25; i++) read(0);
cfg.wan.trace = false;
eq('switched off: none', read(0.2), 2);

done('test_trace');
