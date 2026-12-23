'use strict';

/* fixes of review round 28, area 06 */

import { eq, done } from './t.uc';
import { tvport_init, tvport_tick, tvport_out, tv } from '../../root/usr/share/isp-tester/lib/tvport.uc';

/* ---- "always feed TV" sets the per-VLAN value: a bridge that snoops for
 * all VLANs together does not look at it */
tvport_init({ cfg: { iptv: { vlan: 0 }, tvport: { ports: [ 'lan1', 'lan2' ] } } });
let at = (conf) => {
	tvport_tick({ upstream: 'wan' }, conf);
	tv.ports = [ { port: 'lan1', have: 2 }, { port: 'lan2', have: 2 } ];
	let o = tvport_out();
	return [ o.active, o.err ];
};
eq('per-VLAN snooping: in effect', at({ snooping: 1, per_vlan: true }), [ [ 'lan1', 'lan2' ], null ]);
eq('snooping of the whole bridge only: not in effect, said why', at({ snooping: 1, per_vlan: false }), [ [], 'no_vlan_snooping' ]);
eq('no snooping at all: every port is flooded, nothing to say', at({ snooping: 0, per_vlan: false }), [ [ 'lan1', 'lan2' ], null ]);
eq('not known: as before', at(null), [ [ 'lan1', 'lan2' ], null ]);

done('test_review28_06');
