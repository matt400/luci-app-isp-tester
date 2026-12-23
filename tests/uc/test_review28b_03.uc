'use strict';

/* fixes of review round 28, second pass: log times, clock step, the router's own address */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { parse_log_line, log_udp_line } from '../../root/usr/share/isp-tester/lib/parsers.uc';

/* (the kernel's address lists from files: /proc is chosen when the modules load) */
if (!getenv('ISP_TESTER_PROC'))
	exit(system(`ISP_TESTER_PROC='${getenv('ISP_TESTER_VARDIR') || '/tmp'}/proc-b03' ${getenv('UCODE') || 'ucode'} -L '${getenv('PWD')}/tests/uc/stub/*.uc' '${getenv('PWD')}/tests/uc/test_review28b_03.uc'`));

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

/* ---- the router's own LAN address among the ping targets */
import { wan_init, ping_judge, targets, wanst, wansess } from '../../root/usr/share/isp-tester/lib/wan.uc';
let P = getenv('ISP_TESTER_PROC'), evs = [];
fs.mkdir(P); fs.mkdir(`${P}/net`);
fs.writefile(`${P}/net/fib_trie`, `Main:
  +-- 0.0.0.0/0 3 0 5
     |-- 198.51.100.0
        /24 link UNICAST
     |-- 198.51.100.1
        /32 host LOCAL
     |-- 198.51.100.255
        /32 link BROADCAST
`);
fs.writefile(`${P}/net/if_inet6`, '20010db8000000000000000000000001 04 40 00 80   br-lan\n');
wan_init({ cfg: { interval: 10, wan: { ipv6: true, gateway: '192.0.2.1', loss_warn: 5, loss_fail: 50, rtt_warn: 80, jitter_warn: 0, trace: false,
	ping_per_read: 30, ping_read_s: 30, bloat_load: 70, down_mbit: 0, up_mbit: 0 } }, emit: (lvl, area, src, type, d) => push(evs, { src, type, d }) });
let v = (ts, loss) => ({ ts, ping: loss ? null : 1, ping_droprate: loss });
ping_judge({ '198.51.100.1': v(T, 0), '2001:db8::1': v(T, 0), '198.51.100.255': v(T, 1), '192.0.2.9': v(T, 1) });
eq('its own addresses are known, the others are not', map([ '198.51.100.1', '2001:db8::1', '198.51.100.255', '192.0.2.9' ], (h) => targets[h].own), [ true, true, false, false ]);
ok('and do not hide an outage', wanst.down != null && index(map(evs, (e) => e.type), 'wan_down') >= 0);
evs = [];
wansess.ip = '192.0.2.9';
ping_judge({ '198.51.100.1': v(T + 1, 0), '198.51.100.255': v(T + 1, 1), '192.0.2.9': v(T + 1, 0) });
eq('an address the router got meanwhile: its fault is ended', map(filter(evs, (e) => e.src == '192.0.2.9'), (e) => [ e.type, e.d.no_data ]), [ [ 'target_ok', true ] ]);

done('test_review28b_03');
