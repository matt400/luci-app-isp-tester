'use strict';

/* the bridge multicast table read on change notices, not every second (A1b) */

import { eq, ok, done } from './t.uc';
import { mdbw, mdb_read, MDB_TIMERS, MDB_RESYNC, iptv_init } from '../../root/usr/share/isp-tester/lib/iptv.uc';

iptv_init({ cfg: { interval: 10, iptv: { vlan: 20, igmp: true } }, emit: () => null, events: () => [] });

let cb = null, reads = 0;
let MDB = [ { grp: '239.1.1.1', port: 'lan2', vid: 20, state: 'temp', timer: 250 } ];
mdbw.rt = { const: { RTNLGRP_MDB: 26, RTM_NEWMDB: 84, RTM_DELMDB: 85 }, listener: (f) => { cb = f; return {}; } };
mdbw.read = () => { reads++; return map(MDB, (e) => ({ ...e })); };

eq('first read', length(mdb_read('br-lan', 20)), 1);
ok('listener on RTNLGRP_MDB', mdbw.on && cb != null);
for (let i = 0; i < 4; i++) mdb_read('br-lan', 20);
eq('every second asked: read once, not five times', reads, 1);

/* a channel change: the notice makes the next sample read */
MDB = [ { grp: '239.1.1.2', port: 'lan2', vid: 20, state: 'temp', timer: 260 } ];
cb({ cmd: 84 });
eq('after a notice: read at once', mdb_read('br-lan', 20)[0].grp, '239.1.1.2');
eq('reads', reads, 2);

/* the timers: read again after MDB_TIMERS s while a channel is listed */
mdbw.m -= MDB_TIMERS;
mdb_read('br-lan', 20);
eq('timers refreshed', reads, 3);

/* nothing listed: only every MDB_RESYNC s */
MDB = [];
cb({ cmd: 85 });
mdb_read('br-lan', 20);
mdbw.m -= MDB_TIMERS;
mdb_read('br-lan', 20);
eq('empty table: not re-read for the timers', reads, 4);
mdbw.m -= MDB_RESYNC;
mdb_read('br-lan', 20);
eq('the resync', reads, 5);

/* changes found without notices (an older ucode): back to every second */
for (let i = 0; i < 2; i++) {
	MDB = [ { grp: `239.1.2.${i}`, port: 'lan3', vid: 20, state: 'temp', timer: 200 } ];
	mdbw.m -= MDB_RESYNC;
	mdb_read('br-lan', 20);
}
ok('no notices: polling again', !mdbw.on);
let r0 = reads;
mdb_read('br-lan', 20);
eq('every call reads again', reads, r0 + 1);

/* other VLANs are left out */
MDB = [ { grp: '239.1.1.9', port: 'lan2', vid: 10, state: 'temp' }, { grp: '239.1.1.8', port: 'lan2', state: 'temp' } ];
eq('only the IPTV VLAN (and entries without a VLAN)', map(mdb_read('br-lan', 20), (e) => e.grp), [ '239.1.1.8' ]);

done('test_mdbw');
