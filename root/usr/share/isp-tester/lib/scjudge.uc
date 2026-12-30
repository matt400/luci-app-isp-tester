'use strict';

/* luci-app-isp-tester: the self-check, third question: does it judge rightly?
 * (see ../selfcheck.uc, scbase.uc) Cases whose answer is known go through the
 * code that is installed here, on this router's processor. The same ones as in
 * tests/cases and tests/uc/test_wancause.uc. The third part, whose fault it was,
 * is judged in the browser and is checked by the page (selftest.js). */

import * as fs from 'fs';
import { VARDIR } from './common.uc';
import { cause } from './wancause.uc';
import { res, read_json, cmd } from './scbase.uc';

const TSMON = getenv('ISP_TESTER_TSMON') || '/usr/sbin/isp-tester-tsmon';
const CASES = getenv('ISP_TESTER_CASES') || '/usr/share/isp-tester/cases';

/* the rule of tests/cases/run.py: were packets lost? null = no answer */
function heard(j) {
	if (type(j?.groups) != 'array') return null;
	return length(filter(j.groups, (g) => g.cc || g.rtp_lost)) || length(filter(j.loss ?? [], (e) => e.k == 'L' || e.k == 'S')) ? 'loss' : 'none';
}

/* bad: [ { name, truth, got } ], dunno: names of those that could not be tried */
function sum_up(id, n, bad, dunno) {
	if (length(bad)) return res(id, 'problem', 'wrong', { n, ok: n - length(bad) - length(dunno), bad: slice(bad, 0, 5) });
	if (length(dunno)) return res(id, 'unknown', 'not_tried', { n, ok: n - length(dunno), names: slice(dunno, 0, 5) });
	return res(id, 'ok', 'all', { n, ok: n });
}

/* one recording at a time in RAM, gone as soon as it was read */
function sc_loss(C) {
	if (!fs.stat(TSMON)) return [ res('loss', 'na', 'no_tsmon') ];
	let list = read_json(`${CASES}/captures.json`), bad = [], dunno = [], f = `${VARDIR}/selfcheck.${split(fs.readfile('/proc/self/stat') ?? '0', ' ')[0]}.pcap`;
	if (type(list) != 'array' || !length(list)) return [ res('loss', 'unknown', 'no_cases') ];
	for (let c in list) {
		/* (gunzip checks the sum of what it unpacks) */
		let z = system(`gunzip -c '${CASES}/${c.f}' >'${f}' 2>/dev/null`, 5000), got = null, r = null;
		if (z == 0) {
			r = cmd(`${TSMON} -r '${f}' -M -Q -g 0`, 8000);
			try { got = heard(json(r.out || 'null')); } catch (e) {}
		}
		fs.unlink(f);
		if (z != 0 || r.rc == null) push(dunno, c.name);
		else if (r.rc != 0 || got != (c.truth ?? 'none')) push(bad, { name: c.name, truth: c.truth ?? 'none', got: r.rc != 0 ? 'nothing' : got ?? 'nothing' });
	}
	return [ sum_up('loss', length(list), bad, dunno) ];
}

function sc_cause(C) {
	let list = read_json(`${C.dir}/cause-cases.json`), bad = [];
	if (type(list) != 'array' || !length(list)) return [ res('cause', 'unknown', 'no_cases') ];
	for (let c in list) {
		let got;
		try { let r = cause(c.sig); got = r.main ? r.main.id : r.unknown ? 'unknown' : 'none'; } catch (e) { got = 'nothing'; }
		if (got != c.rule) push(bad, { name: c.name, truth: c.rule, got });
	}
	return [ sum_up('cause', length(list), bad, []) ];
}

export { sc_loss, sc_cause, heard };
