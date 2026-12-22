'use strict';

/* ping values from collectd's RRD files (lib/sysinfo.uc cd_rrd) */

import * as fs from 'fs';
import { eq, done } from './t.uc';

/* the stand-in rrdtool prints the file itself: "<time>: <value>" */
let d = `/tmp/ispt-rrd-${time()}`;
fs.mkdir(d);
fs.writefile(`${d}/rrdtool`, '#!/bin/sh\ncat "$2"\n');
fs.chmod(`${d}/rrdtool`, 0755);
fs.mkdir(`${d}/rrd`);

let put = (host, file, line) => {
	fs.mkdir(`${d}/rrd/${host}`);
	fs.mkdir(`${d}/rrd/${host}/ping`);
	fs.writefile(`${d}/rrd/${host}/ping/${file}-1.1.1.1.rrd`, line + '\n');
};
/* a router renamed twice: whatever the order of the folders, the live one counts */
const NOW = time();
for (let h in [ 'aa-old', 'zz-old' ]) { put(h, 'ping', `${NOW - 9000}: 99`); put(h, 'ping_droprate', `${NOW - 9000}: 1`); }
put('mm-now', 'ping', `${NOW - 30}: 7`);
put('mm-now', 'ping_droprate', `${NOW - 30}: 0`);

let p = fs.popen(`ISP_TESTER_RRDTOOL=${d}/rrdtool ${getenv('UCODE') || 'ucode'} -L '${getenv('PWD')}/tests/uc/stub/*.uc' -e 'import { cd_rrd } from "${getenv('PWD')}/root/usr/share/isp-tester/lib/sysinfo.uc"; printf("%J", cd_rrd("${d}/rrd").hosts);'`);
eq('values of the folder written last', json(p.read('all')), { '1.1.1.1': { ts: NOW - 30, ping: 7, ping_droprate: 0 } });
p.close();
system([ 'rm', '-rf', d ]);

done('test_rrd');
