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

for (let f in [ 'state.json', 'events.recent.json' ]) fs.unlink(`${dir}/${f}`);
fs.rmdir(dir);
done('test_rpcd');
