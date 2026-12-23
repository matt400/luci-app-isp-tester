'use strict';

/* review 28: the monitor switched off on the overview stays known to procd */

import { eq, done } from './t.uc';

let cmds = [];
global.system = (c) => { push(cmds, c); return 0; };
global.ISPT_TEST = { rundir: '/nonexistent', vardir: '/nonexistent', pidfile: '/nonexistent/pid' };
global.UCI_SET = [];
let m = loadfile('root/usr/share/rpcd/ucode/luci.isp_tester')()['luci.isp_tester'];

/* "stop" deletes the service in procd together with its reload trigger on
 * the config: the settings saved afterwards (also "Enable monitoring" ticked
 * again) reached nobody. start_service does nothing when it is off, but the
 * trigger stays */
eq('switched off: the answer', m.set_enabled.call({ args: { enabled: false } }).enabled, false);
eq('... the flag is saved', global.UCI_SET, [ [ 'isp_tester', 'general', 'enabled', '0' ] ]);
eq('... and the service goes through the init script, not out of procd', length(filter(cmds, (c) => match(c, /isp_tester (restart|reload)/))), 1);
eq('... never a bare stop', length(filter(cmds, (c) => match(c, /isp_tester stop/))), 0);

done('test_review28_11');
