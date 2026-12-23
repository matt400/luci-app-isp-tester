'use strict';

/* review round 28, third pass: the end of a freeze names the same cause as its start */

import { eq, done } from './t.uc';
import { iptv_init, vl, link_mark } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let T = time(), evs = [];
iptv_init({ cfg: { interval: 10, peer: {}, iptv: { enabled: true, vlan: 10 } }, emit: () => null, events: () => evs, save_events: () => null });
vl.upstream = 'eth1';

/* a freeze of 4 s is over before the port is read: its resume is on the
 * timeline already when the overflow is logged */
let mark = (e) => {
	evs = [
		{ ts: T, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: { up: 'gone', who: 'isp' } },
		{ ts: T + 4, lvl: 'warn', area: 'iptv', src: 'stream', type: 'stream_resume', d: { dur: 4, igmp: 'joined' } },
		{ ts: T + 6, lvl: 'warn', area: 'iptv', src: 'eth1', ...e }
	];
	link_mark(evs[2]);
	return [ evs[0].d.link_why, evs[1].d.link, evs[1].d.link_why ];
};
eq('buffer overflow: the router on both', mark({ type: 'drops', d: { dev: 'eth1', n: 60, buf: 60 } }), [ 'overflow', 'eth1', 'overflow' ]);
eq('pause sent: the router on both', mark({ type: 'port_pause', d: { dev: 'eth1', rx: 0, tx: 9 } }), [ 'pause', 'eth1', 'pause' ]);
eq('CRC errors: the cable on both', mark({ type: 'errors', d: { dev: 'eth1', err: 3, crc: 3, from: T } }), [ 'crc', 'eth1', 'crc' ]);
done('test_review28c_7');
