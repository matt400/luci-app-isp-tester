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
		`printf("%J", { max_samples: c.max_samples, history: c.history, role: c.role, ap_keep: c.ap_keep, ports: c.tvport.ports, witness: c.outage.witness });'`;
	let h = fs.popen(cmd);
	let out = h?.read('all');
	h?.close();
	return json(out || 'null');
}

function sizes(c) { return { max_samples: c.max_samples, history: c.history }; }
eq('defaults unchanged without keep_h', sizes(cfg({})), { max_samples: 8640, history: 360 });
eq('keep 24 h at 10 s', cfg({ keep_h: 24 }).max_samples, 8640);
eq('keep 24 h at 5 s', cfg({ keep_h: 24, interval: 5 }).max_samples, 17280);
eq('keep 48 h at 2 s capped', cfg({ keep_h: 48, interval: 2 }).max_samples, 86400);
eq('keep_h wins over rows', cfg({ keep_h: 6, max_samples: 100 }).max_samples, 2160);
eq('rows when keep_h not set', cfg({ max_samples: 1000 }).max_samples, 1000);
eq('charts: one hour at 5 s', cfg({ history_auto: true, interval: 5 }).history, 720);
eq('charts: one hour at 60 s, at least 60 points', cfg({ history_auto: true, interval: 60 }).history, 60);
eq('charts: set by hand', cfg({ history: 100, interval: 5 }).history, 100);

/* main router or access point (general.role) */
function role(j) { let c = cfg(j); return [ c.role, c.ap_keep ]; }
eq('role: the main router unless set', role({}), [ 'main', [] ]);
eq('role: set by hand, parts kept', role({ role: 'ap', ap_keep: [ 'igmpq', 'dns' ] }), [ 'ap', [ 'igmpq', 'dns' ] ]);
eq('role: unknown value and unknown parts', role({ role: 'bridge', ap_keep: [ 'x', 'wan', 'wan' ] }), [ 'main', [ 'wan' ] ]);
eq('role: parts as one string', role({ role: 'main', ap_keep: 'querier  tvport' }), [ 'main', [ 'querier', 'tvport' ] ]);

/* the same from UCI. load_config() takes the module with require(), which
 * cannot load the stub (a module with exports): one of its own */
fs.writefile(`${DIR}/uci.uc`, 'return { cursor: () => ({ get: () => null, foreach: () => true, get_all: (c, s) => global.UCI_ALL[c + "." + s] }) };');
function uci_cfg(general, tvport) {
	let cmd = `${getenv('UCODE') || 'ucode'} -L '${DIR}/*.uc' -e ` +
		`'import { load_config } from "${getenv('PWD')}/root/usr/share/isp-tester/lib/config.uc"; ` +
		`global.UCI_ALL = ${sprintf('%J', { 'isp_tester.general': general, 'isp_tester.tvport': tvport ?? {} })}; ` +
		`let c = load_config(); printf("%J", [ c.role, c.ap_keep, c.tvport.ports ]);'`;
	let h = fs.popen(cmd), out = h?.read('all');
	h?.close();
	return json(out || 'null');
}
eq('uci: nothing set', uci_cfg({}), [ 'main', [], [] ]);
eq('uci: lists', uci_cfg({ role: 'ap', ap_keep: [ 'wan', 'nope' ] }, { ports: [ 'lan1' ] }), [ 'ap', [ 'wan' ], [ 'lan1' ] ]);
eq('uci: lists written as one option', uci_cfg({ role: 'x', ap_keep: 'dns igmpq' }, { ports: 'lan1 lan2' }), [ 'main', [ 'dns', 'igmpq' ], [ 'lan1', 'lan2' ] ]);

eq('the view from outside: off unless switched on', map([ {}, { outage: { witness: true } } ], (j) => cfg(j).witness), [ false, true ]);

fs.unlink(`${DIR}/uci.uc`);
fs.unlink(`${DIR}/config.json`);
fs.rmdir(DIR);
done('test_config');
