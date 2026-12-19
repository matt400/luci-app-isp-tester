'use strict';

/* the settings that follow the interval (lib/config.uc): "keep measurements
 * for N hours" and the live charts' one hour */

import { eq, done } from './t.uc';
import * as fs from 'fs';

const DIR = '/tmp/isp-tester-test-config';
fs.mkdir(DIR);

function cfg(j) {
	let p = `${DIR}/config.json`;
	fs.writefile(p, sprintf('%J', j));
	let cmd = `ISP_TESTER_CONFIG=${p} ${getenv('UCODE') || 'ucode'} -L '${getenv('PWD')}/tests/uc/stub/*.uc' -e ` +
		`'import { load_config } from "${getenv('PWD')}/root/usr/share/isp-tester/lib/config.uc"; let c = load_config(); ` +
		`printf("%J", { max_samples: c.max_samples, history: c.history });'`;
	let h = fs.popen(cmd);
	let out = h?.read('all');
	h?.close();
	return json(out || 'null');
}

eq('defaults unchanged without keep_h', cfg({}), { max_samples: 8640, history: 360 });
eq('keep 24 h at 10 s', cfg({ keep_h: 24 }).max_samples, 8640);
eq('keep 24 h at 5 s', cfg({ keep_h: 24, interval: 5 }).max_samples, 17280);
eq('keep 48 h at 2 s capped', cfg({ keep_h: 48, interval: 2 }).max_samples, 86400);
eq('keep_h wins over rows', cfg({ keep_h: 6, max_samples: 100 }).max_samples, 2160);
eq('rows when keep_h not set', cfg({ max_samples: 1000 }).max_samples, 1000);
eq('charts: one hour at 5 s', cfg({ history_auto: true, interval: 5 }).history, 720);
eq('charts: one hour at 60 s, at least 60 points', cfg({ history_auto: true, interval: 60 }).history, 60);
eq('charts: set by hand', cfg({ history: 100, interval: 5 }).history, 100);

fs.unlink(`${DIR}/config.json`);
fs.rmdir(DIR);
done('test_config');
