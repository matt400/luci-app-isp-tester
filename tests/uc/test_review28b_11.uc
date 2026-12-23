'use strict';

/* review 28, round 2: the state of the monitor as the page gets it */

import * as fs from 'fs';
import { eq, done } from './t.uc';

let dir = `/tmp/ispt-28b11-${time()}`;
fs.mkdir(dir);
fs.mkdir(`${dir}/stick`);
global.ISPT_TEST = { rundir: `${dir}/run`, vardir: dir, pidfile: `${dir}/pid` };
let m = loadfile('root/usr/share/rpcd/ucode/luci.isp_tester')()['luci.isp_tester'];
let st = () => m.status.call({ args: { mt: 0 } });

/* a word that is neither on nor off: the init script takes the default (on)
 * and runs the monitor, the page said "Monitoring is turned off" */
for (let x in [ [ 'tak', true ], [ 'off', false ], [ 'no', false ], [ '0', false ], [ 'disabled', false ], [ '1', true ] ]) {
	global.UCI_GET = { 'isp_tester.general.enabled': x[0] };
	eq(`enabled '${x[0]}'`, st().enabled, x[1]);
}
/* off by default: only a clear "on" is on (as the collector reads it) */
global.UCI_GET = { 'isp_tester.push.enabled': 'tak', 'isp_tester.general.enabled': '0' };
eq('sending the data: a word that is neither', m.push_status.call().enabled, false);

/* monitoring off after a reboot: no state.json, the data is on the stick */
fs.symlink(`${dir}/stick`, `${dir}/run`);
eq('the folder of the data', [ st().state, st().data_link ], [ null, `${dir}/stick` ]);
fs.unlink(`${dir}/run`);
fs.mkdir(`${dir}/run`);
eq('in RAM: none', st().data_link, null);

/* a folder set with monitoring off: the RAM timeline waits in <folder>/ram to
 * be joined at the next start. "Clear logs" left it: it all came back then */
fs.mkdir(`${dir}/run/ram`);
fs.writefile(`${dir}/run/events.json`, '[]');
fs.writefile(`${dir}/run/ram/events.json`, '[ {} ]');
eq('clear with monitoring off', [ m.clear.call().done, fs.lsdir(`${dir}/run`) ], [ true, [] ]);
system([ 'rm', '-rf', dir ]);

done('test_review28b_11');
