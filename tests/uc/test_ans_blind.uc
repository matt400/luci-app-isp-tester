'use strict';

/* "Answers to the ISP": where they cannot be judged (lib/iptv.uc ans_blind) */

import { eq, done } from './t.uc';
import * as fs from 'fs';
import { now, SYSNET } from '../../root/usr/share/isp-tester/lib/common.uc';
import { iptv_init, igmpq_ingest, igmpq_out, igmp, tsq, vl } from '../../root/usr/share/isp-tester/lib/iptv.uc';

/* started again with a sysfs of its own (read once, when the module loads) */
if (!getenv('ANS_BLIND_SUB')) {
	let p = fs.popen('mktemp -d', 'r'), d = trim(p.read('all'));
	p.close();
	let ld = getenv('UCODE') || 'ucode';
	let rc = system(`ANS_BLIND_SUB=1 ISP_TESTER_SYSNET='${d}' ${ld} -L "$PWD/tests/uc/stub/*.uc" tests/uc/test_ans_blind.uc`);
	system(`rm -r '${d}'`);
	exit(rc);
}

const G = '239.1.1.1';
let off = null;
const CFG = { interval: 10, warn_window: 900, querier: { mode: 'backup' }, iptv: { enabled: true, vlan: 20, device: '', bridge: '', direction: 'rx',
	igmp: true, igmp_query: true, dec_labels: {}, channels: {}, min_kbps: 500 } };
iptv_init({ cfg: CFG, emit: () => null, recent_level: () => 'ok', events: () => [], save_events: () => null,
	querier_none: () => false, querier_query: () => null, querier_router: () => false, querier_off: () => off });
function snooping(br, v) {
	for (let d in [ br, `${br}/bridge` ]) fs.mkdir(`${SYSNET}/${d}`);
	fs.writefile(`${SYSNET}/${br}/bridge/multicast_snooping`, `${v}\n`);
}
let read = (pid, ok, late, miss) => {
	igmpq_ingest({ gen: 5, gen_age: 1, ver: 2, max_resp: 100, ans: { ok, late, miss, other: 0, miss_grp: G, miss_age: 1 } }, now(), pid);
	let o = igmpq_out();
	return [ o.ans_blind, o.ans.pend ];
};
igmp.groups = [ G ];
tsq.flow = { ts: now(), groups: [ { grp: G, idle: 0, kbps: 9000 } ] };

/* the bridge tool is not installed: querier.uc knows nothing */
vl.bridge = 'br-tv'; vl.upstream = 'lan1';
snooping('br-tv', 0);
read(1, 0, 0, 0);
eq('snooping off read from sysfs', read(1, 0, 0, 4), [ 'snooping', 0 ]);
snooping('br-tv', 1);
eq('on: judged, the old misses stay out', read(1, 0, 0, 4), [ null, 0 ]);
off = true;
eq('off in the VLAN only', read(1, 0, 0, 5), [ 'snooping', 0 ]);

/* ports bridged by the CPU: the reports are seen with snooping off too */
eq('a report seen leaving: judged', read(1, 0, 1, 5), [ null, 0 ]);
eq('... and so is a miss', read(1, 0, 1, 6), [ null, 1 ]);
read(2, 0, 0, 0);
eq('a new helper has seen none yet', read(2, 0, 0, 1), [ 'snooping', 0 ]);
read(2, 1, 0, 1);
off = false;
read(2, 1, 0, 1);
off = true;
eq('off again: what was seen before does not count', read(2, 1, 0, 2), [ 'snooping', 0 ]);

/* no VLAN: the ISP's port is not in the home bridge (IGMP proxy) */
off = true;
CFG.iptv.vlan = 0; CFG.iptv.device = 'eth9'; CFG.iptv.bridge = 'br-tv';
snooping('br-tv', 0);
fs.mkdir(`${SYSNET}/eth9`);
read(3, 0, 0, 0);
eq('routed: the home bridge does not matter', read(3, 0, 0, 1), [ null, 1 ]);
fs.mkdir(`${SYSNET}/eth9/brport`);
eq('a port of that bridge: it does', read(3, 0, 0, 2), [ 'snooping', 0 ]);

done('test_ans_blind');
