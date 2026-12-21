'use strict';

/* the bridge's per-VLAN counters from the helper, not a bridge process (A1c) */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { vsr, vs_read, vs_want, tsm_args, tsq, vl, iptv_init } from '../../root/usr/share/isp-tester/lib/iptv.uc';

const CFG = { interval: 10, iptv: { enabled: true, vlan: 20, q_gap: 500, quality: false, names: false, dhcp: false,
	igmp: true, igmp_query: false, decoders: false, dec_labels: {}, channels: {} } };
iptv_init({ cfg: CFG, emit: () => null, events: () => [] });
vl.upstream = 'wan'; vl.untagged = false;

let a = split(tsm_args({ dev: 'wan', vid: 20, dir: 'in' }), ' ');
ok('the helper is asked for the counters', index(a, '-B') >= 0);
ok('nothing else to capture: only the counters (-I without -Q / -M)', index(a, '-I') >= 0 && index(a, '-Q') < 0 && index(a, '-M') < 0);
tsq.no_b = true;
ok('an old helper without -B: not asked', !vs_want() && index(split(tsm_args({ dev: 'wan', vid: 20, dir: 'in' }), ' '), '-B') < 0);
tsq.no_b = false;

let f = '/tmp/ispt-test-vlan.' + time();
vsr.path = f;
tsq.proc = { pid: () => 4242 };
fs.writefile(f, `ts ${time()}\nbr-lan 4113220019 3001234 88123 1102\nwan 4113220019 3001234 0 0\nlan2 0 0 4100000000 2990000\n`);
let j = vs_read(20);
eq('in the shape of bridge -j -s vlan show', j[1], { ifname: 'wan', vlans: [ { vid: 20, rx_bytes: 4113220019, rx_packets: 3001234, tx_bytes: 0, tx_packets: 0 } ] });
eq('every device that carries the VLAN', map(j, (x) => x.ifname), [ 'br-lan', 'wan', 'lan2' ]);
let same1 = vsr.same;
vs_read(20);
eq('the same writing read again is told', [ same1, vsr.same ], [ false, true ]);
fs.writefile(f, `ts ${time() - 10}\nwan 1 1 1 1\n`);
eq('older than 3 s: not used (bridge runs instead)', vs_read(20), null);
tsq.proc = null;
fs.writefile(f, `ts ${time()}\nwan 1 1 1 1\n`);
eq('no helper running: not used', vs_read(20), null);
fs.unlink(f);

done('test_vstats');
