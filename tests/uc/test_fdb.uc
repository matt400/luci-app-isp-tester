'use strict';

/* the bridge MAC table through ucode-mod-rtnl (lib/iptv.uc fdb_rtnl, A1a) */

import { eq, ok, done } from './t.uc';
import { fdbr, fdb_rtnl, iptv_init, vl, dec_fdb } from '../../root/usr/share/isp-tester/lib/iptv.uc';

const CFG = { interval: 10, iptv: { vlan: 20, dec_labels: {}, channels: {}, igmp: false } };
iptv_init({ cfg: CFG, emit: () => null, recent_level: () => 'ok', events: () => [], save_events: () => null,
	querier_none: () => false, querier_query: () => null, querier_router: () => false });

/* what the kernel's dump gives (family AF_BRIDGE, NDA_MASTER = the bridge) */
let calls = [];
let DUMP = [
	{ family: 7, dev: 'lan2', master: 'br-lan', lladdr: 'aa:bb:cc:00:00:01', vlan: 20, state: 2, flags: 2 | 0, cacheinfo: { used: 100, updated: 1250 } },
	{ family: 7, dev: 'lan2', master: 'br-lan', lladdr: 'aa:bb:cc:00:00:02', vlan: 10, state: 2, flags: 0, cacheinfo: { used: 100, updated: 300 } },
	{ family: 7, dev: 'wan', master: 'br-lan', lladdr: 'aa:bb:cc:00:00:03', vlan: 20, state: 2, flags: 0, cacheinfo: { updated: 0 } },
	{ family: 7, dev: 'lan3', master: 'br-lan', lladdr: 'aa:bb:cc:00:00:04', vlan: 20, state: 0x80, flags: 0, cacheinfo: { updated: 0 } },
	{ family: 7, dev: 'lan3', master: 'br-lan', lladdr: 'aa:bb:cc:00:00:05', vlan: 20, state: 2, flags: 0, cacheinfo: { updated: 4200 } },
	{ family: 7, dev: 'lan3', lladdr: '33:33:00:00:00:01', state: 0x80, flags: 2 }
];
fdbr.rt = { const: { RTM_GETNEIGH: 30, NLM_F_DUMP: 0x300, AF_BRIDGE: 7 },
	request: (cmd, fl, msg) => { push(calls, msg); return DUMP; } };

let l = fdb_rtnl('br-lan');
eq('one dump, filtered by the kernel to the bridge', calls, [ { family: 7, master: 'br-lan' } ]);
eq('in the shape of bridge -j -s fdb show', l[0], { mac: 'aa:bb:cc:00:00:01', ifname: 'lan2', master: 'br-lan', vlan: 20, state: '', flags: [ 'self' ], updated: 12 });
eq('permanent', l[3].state, 'permanent');
fdb_rtnl('br-lan');
eq('asked again in the same second: no second dump', length(calls), 1);

/* the decoders of the IPTV VLAN from it */
vl.bridge = 'br-lan'; vl.upstream = 'wan'; vl.ports = [ 'wan', 'lan2', 'lan3' ];
DUMP[0].flags = 0;
fdbr.m = null;
eq('decoders: the IPTV VLAN, not the uplink, not permanent / multicast', dec_fdb(),
	{ 'aa:bb:cc:00:00:01': { port: 'lan2', age: 12 }, 'aa:bb:cc:00:00:05': { port: 'lan3', age: 42 } });

/* the dump failed (no permission, old kernel): bridge is used */
fdbr.rt.request = () => null;
fdbr.m = null;
eq('dump failed: null (the bridge tool takes over)', fdb_rtnl('br-lan'), null);

done('test_fdb');
