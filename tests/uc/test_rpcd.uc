'use strict';

/* the rpcd plugin sends the state and the newest events only when they
 * changed since what the page has (A5) */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';

let dir = `/tmp/ispt-rpcd-${time()}`;
fs.mkdir(dir);
global.ISPT_TEST = { rundir: dir, vardir: dir };
let plugin = loadfile('root/usr/share/rpcd/ucode/luci.isp_tester')();
let m = plugin['luci.isp_tester'];

fs.writefile(`${dir}/state.json`, sprintf('%J', { ts: 1000, overall: 'ok', history: { t: [ 1 ], s: {} } }));
let r = m.status.call({ args: { mt: 0 } });
ok('first ask: the state and its time', r.state?.ts == 1000 && r.mt > 0 && !r.same);
let r2 = m.status.call({ args: { mt: r.mt } });
ok('asked with that time: not read, not sent', r2.same && r2.state == null);
ok('the rest is sent as always', r2.now > 0 && r2.enabled === true);

fs.writefile(`${dir}/events.recent.json`, sprintf('%J', { total: 3, ver: 77, events: [ { ts: 1, area: 'wan', type: 'a' }, { ts: 2, area: 'wan', type: 'b' } ] }));
let e = m.events.call({ args: { limit: 200, area: '', ver: 0 } });
eq('events: newest first, with the version', [ map(e.events, (x) => x.type), e.ver, e.total ], [ [ 'b', 'a' ], 77, 3 ]);
let e2 = m.events.call({ args: { limit: 200, area: '', ver: 77 } });
eq('the same version: nothing', [ e2.same, e2.events ], [ true, null ]);
let e3 = m.events.call({ args: { limit: 200, area: '', ver: 76 } });
eq('another version: the events', length(e3.events), 2);

/* a port that cannot test its cable: told at once, without the collector */
fs.writefile(`${dir}/cable_test.json`, sprintf('%J', { state: 'running', ts: time(), dev: 'lan1' }));
eq('cable test: running', m.cable_test_status.call().state, 'running');
fs.writefile(`${dir}/cable_test.out`, 'netlink error: PHY driver does not support cable testing\nnetlink error: Operation not supported\n');
fs.writefile(`${dir}/cable_test.rc`, '1\n');
let c1 = m.cable_test_status.call();
eq('cable test: not supported', [ c1.state, c1.dev ], [ 'unsupported', 'lan1' ]);
eq('remembered for the port', json(fs.readfile(`${dir}/cable_unsup.json`)).devs, [ 'lan1' ]);
fs.writefile(`${dir}/cable_test.out`, 'netlink error: Network is down\n');
eq('cable test: another refusal waits for the collector', m.cable_test_status.call().state, 'reading');
for (let f in [ 'json', 'out', 'rc' ]) fs.unlink(`${dir}/cable_test.${f}`);
fs.unlink(`${dir}/cable_unsup.json`);

/* the test itself, with `timeout` and without it (OpenWrt 24.10's busybox) */
for (let tmo in [ '/usr/bin/timeout', null ]) {
	let ct = `${dir}/ct`, how = tmo ? 'with timeout' : 'no timeout command';
	fs.writefile(`${dir}/eth`, '#!/bin/sh\necho "$1 $2"\nexit 3\n');
	fs.chmod(`${dir}/eth`, 0755);
	system(global.ISPT_TEST.ct_command(`${dir}/eth`, 'lan1', tmo, ct));
	for (let i = 0; i < 30 && fs.stat(`${ct}.rc`) == null; i++) system('sleep 0.1');
	eq(`cable test, ${how}: ethtool's answer and exit code`,
		[ fs.readfile(`${ct}.out`), trim(fs.readfile(`${ct}.rc`) ?? '') ], [ '--cable-test lan1\n', '3' ]);
	for (let x in [ 'ct.out', 'ct.rc', 'eth' ]) fs.unlink(`${dir}/${x}`);
}

for (let f in [ 'state.json', 'events.recent.json' ]) fs.unlink(`${dir}/${f}`);
fs.rmdir(dir);
done('test_rpcd');
