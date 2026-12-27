'use strict';

/* what the page may ask of the outage part (rpcd) */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';

let dir = `/tmp/ispt-orpcd-${time()}`;
fs.mkdir(dir); fs.mkdir(`${dir}/snaps`);
global.ISPT_TEST = { rundir: dir, vardir: dir, etc: dir, pidfile: `${dir}/pid` };
let m = loadfile('root/usr/share/rpcd/ucode/luci.isp_tester')()['luci.isp_tester'];
let call = (n, args) => m[n].call({ args: args ?? {} });

eq('nothing yet', [ call('outage').list, call('outage').running ], [ [], false ]);
fs.writefile(`${dir}/outages.json`, '{ "out": [ { "id"');
eq('a damaged file is no error', call('outage').list, []);
eq('monitoring off: said so', call('net_problem').error, 'not_running');
fs.writefile(`${dir}/pid`, `${fs.readlink('/proc/self')}\n`);
fs.writefile(`${dir}/snaps/1700000000.txt`, 'text');
eq('a picture', call('outage_snap', { id: 1700000000 }).text, 'text');
for (let id in [ 0, -1, '../outages', 5 ]) ok(`no other file: ${id}`, call('outage_snap', { id }).text == null);
for (let a in [ { ip: 7, name: 0 }, { ip: 1, name: 'x' } ]) eq('a strange answer', call('net_problem_result', a).error, 'bad_answer');
eq('a strange place', call('outside_result', { what: 'x; reboot' }).error, 'bad_answer');
call('net_problem'); call('net_problem_result', { ip: 1, name: 0, ms: 5 }); call('outside_result', { what: 'gw' });
eq('left for the collector', map(split(trim(fs.readfile(`${dir}/outage.req`)), '\n'), (l) => { let r = json(l); delete r.ts; return r; }),
	[ { op: 'problem' }, { op: 'browser', ip: 1, name: 0 }, { op: 'outside', what: 'gw' } ]);
for (let x in [ [ '100.64.1.2', true ], [ '192.168.1.5', true ], [ '192.0.2.5', false ] ]) {
	fs.writefile(`${dir}/state.json`, sprintf('%J', { wan: { session: { ip: x[0] }, source: { gateway: '192.0.2.1' } } }));
	eq(`reachable from outside: ${x[0]}`, call('outside_info').cgnat, x[1]);
}
system([ 'rm', '-rf', dir ]);
done('outage, rpcd');
