'use strict';

/* link changes announced by the kernel between two readings (lib/linkmon.uc) */

import { eq, ok, done } from './t.uc';
import { lm, lm_note, lm_watch, lm_start, lm_take, lm_shift } from '../../root/usr/share/isp-tester/lib/linkmon.uc';

lm_watch([ 'lan1', 'wan' ]);
eq('nothing announced', lm_take('lan1'), null);

/* down just before the first NTP sync, read after it */
lm_note('lan1', false, 1000, 10.0);
lm_shift(7200);
eq('the clock was set meanwhile: the time moves with it', lm_take('lan1').first_down, 8200);
lm_note('lan1', true, 8210, 20.0);
lm_take('lan1');

/* a 300 ms blink between two readings */
lm_note('lan1', false, 1000, 50.0);
lm_note('lan1', false, 1000, 50.1);     /* another NEWLINK (MTU, flags): no change */
lm_note('lan1', true, 1000, 50.3);
let r = lm_take('lan1');
eq('one blink, its length', [ r.n, r.downs[0].dur, r.first_down ], [ 1, 0.3, 1000 ]);
eq('taken', lm_take('lan1'), null);

/* down at the reading: reported once, its length comes later */
lm_note('lan1', false, 2000, 60.0);
r = lm_take('lan1');
eq('still down: no length yet', [ r.n, r.downs[0].dur ], [ 1, null ]);
lm_note('lan1', true, 2005, 65.5);
r = lm_take('lan1');
eq('back: the same down is not counted again, its length is known', [ r.n, r.downs[0].cont, r.downs[0].dur ], [ 0, true, 5.5 ]);

/* ports not watched are not kept */
lm_note('lan9', false, 3000, 70.0);
eq('a port not watched', lm_take('lan9'), null);
lm_watch([ 'wan' ]);
lm_note('lan1', false, 3000, 70.0);
eq('a port taken off the list', lm_take('lan1'), null);

/* no ucode-mod-rtnl: false, nothing breaks */
ok('no rtnl module', !lm_start((n) => { die('no module'); }));

/* the listener's callback never lets an exception out (it would end uloop) */
let cb = null;
let fake = { const: { RTM_NEWLINK: 16, RTNLGRP_LINK: 1 }, listener: (f, cmds, grps) => { cb = f; return {}; } };
ok('listener started', lm_start(() => fake));
lm_watch([ 'wan' ]);
cb({ cmd: 16, msg: { ifname: 'wan', carrier: false } });
cb(null);
cb({ msg: { ifname: 7 } });
eq('the announcement reached the port', lm_take('wan').n, 1);

done('test_linkmon');
