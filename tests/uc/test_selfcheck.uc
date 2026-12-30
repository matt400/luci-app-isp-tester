'use strict';

/* the self-check's judging, without a router: numbers and texts in, answer out */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { log_errors, CAUGHT } from '../../root/usr/share/isp-tester/lib/scrun.uc';
import { rate_judge, ports_judge, against, wan_judge, vlan_ports } from '../../root/usr/share/isp-tester/lib/scmeas.uc';
import { heard } from '../../root/usr/share/isp-tester/lib/scjudge.uc';

/* ---- the traffic of a port: 20 s, four samples a second */
function flow(rate) {
	let out = [], rx = 1e9;
	for (let i = 0; i <= 80; i++) { push(out, { lan1: { m: i / 4.0, rx: int(rx) } }); rx += rate(i / 4.0) * 1000 / 8 / 4; }
	return out;
}
let even = flow((t) => 20000), r = (s, kbps) => rate_judge(s, 'lan1', 'rx', 5, 15, kbps).r;
eq('the same', r(even, 20000), 'ok');
eq('a little off', r(even, 21500), 'ok');
eq('twice as much, half as much, bits for bytes', [ r(even, 40000), r(even, 10000), r(even, 2500) ], [ 'off', 'off', 'off' ]);
eq('nothing', r(even, 0), 'off');
eq('little traffic', r(flow((t) => 200), 90), 'small');
eq('... that the tester makes a lot of', r(flow((t) => 200), 90000), 'off');
let wrap = flow((t) => 20000);
wrap[40].lan1.rx = 100;
eq('a counter that began again', r(wrap, 20000), 'wrap');
/* a burst at the border of the two readings: in one or in the other */
let burst = flow((t) => (t > 13 && t < 15) ? 200000 : 2000);
eq('a burst at the border: cannot be told', map([ 2000, 40000 ], (x) => r(burst, x)), [ 'uneven', 'uneven' ]);
eq('... but it is not ten times that', r(burst, 500000), 'off');
eq('no counter, no number', [ r([ { lan1: { m: 1, rx: null } } ], 5), r(even, null), rate_judge(even, 'lan9', 'rx', 5, 15, 5).r ], [ 'none', 'none', 'none' ]);

/* ---- link and speed */
let port = (m, o) => ({ lan1: { m, carrier: '1', oper: 'up', speed: 1000, ...(o ?? {}) }, lan2: { m, carrier: '0', oper: 'down', speed: -1 } });
let near = [ port(8), port(9), port(10) ], P = (o) => [ { dev: 'lan1', present: true, up: true, speed: 1000, ...(o ?? {}) }, { dev: 'lan2', present: true, up: false, speed: -1 } ];
let what = (l) => map(l, (x) => [ x.dev, x.what ]);
eq('as they are', ports_judge(near, 10, P()), []);
eq('another speed, no link', [ what(ports_judge(near, 10, P({ speed: 100 }))), what(ports_judge(near, 10, P({ up: false }))) ], [ [ [ 'lan1', 'speed' ] ], [ [ 'lan1', 'link' ] ] ]);
eq('the two mixed up', what(ports_judge(near, 10, [ { dev: 'lan1', up: false }, { dev: 'lan2', up: true, speed: 1000 } ])), [ [ 'lan1', 'link' ], [ 'lan2', 'link' ] ]);
eq('it changed just then: either is right', map([ true, false ], (up) => ports_judge([ port(8), port(9, { carrier: '0', oper: 'down' }) ], 10, P({ up }))), [ [], [] ]);
eq('said to be missing, and it is there', what(ports_judge(near, 10, P({ present: false }))), [ [ 'lan1', 'there' ] ]);
eq('said to be there, and it is missing', what(ports_judge([ {  lan2: near[0].lan2 } ], 10, P())), [ [ 'lan1', 'there' ] ]);

/* ---- the ping: only what cannot both be true */
eq('all lost and it answers, nothing lost and it does not', [ against({ loss: 100 }, true), against({ loss: 0.0 }, false) ], [ true, true ]);
eq('no contradiction', map([ [ 100, false ], [ 0, true ], [ 40, true ], [ 40, false ], [ 100, null ], [ 0, null ] ], (x) => against({ loss: x[0] }, x[1])), [ false, false, false, false, false, false ]);

/* ---- the WAN */
let W = { auto_device: true, gateway: '' }, w = (o) => ({ device: 'eth1.10', session: { up: true }, source: { gateway: '192.0.2.1' }, ...(o ?? {}) }), own = { up: true, dev: 'eth1.10', gws: [ '192.0.2.1' ] };
let wj = (W, w, own) => map(wan_judge(W, w, own) ?? [ { what: null } ], (x) => x.what);
eq('the same', wj(W, w(), own), []);
eq('each of the three', [ wj(W, w({ device: 'eth0' }), own), wj(W, w({ source: { gateway: '192.0.2.9' } }), own), wj(W, w({ session: { up: false } }), own) ], [ [ 'dev' ], [ 'gw' ], [ 'up' ] ]);
eq('down: the last gateway stays on purpose', wj(W, w({ session: { up: false }, source: { gateway: '192.0.2.9' } }), { up: false, dev: null, gws: [] }), []);
eq('set by hand', wj({ auto_device: false, gateway: '192.0.2.9' }, w({ device: 'x', source: { gateway: '192.0.2.9' } }), own), []);
eq('not known', wj(W, w({ session: null }), own), [ null ]);

eq('ports of a VLAN, in a range too', vlan_ports([ { ifname: 'a', vlans: [ { vlan: 1 }, { vlan: 20, vlanEnd: 40 } ] }, { ifname: 'b', vlans: [ { vlan: 41 } ] }, { ifname: 'c', vlans: [ { vlan: 30 } ] } ], 30), [ 'a', 'c' ]);

/* ---- the log */
let L = (prog, msg) => `Wed Dec 30 10:00:00 2026 daemon.err ${prog}: ${msg}`, n = (l) => length(log_errors(l, 0).list);
eq('what the collector caught', n([ L('ucode[7]', 'isp-tester: tick failed: left-hand side is not a function'), L('ucode[7]', 'In tick(), file /usr/share/isp-tester/collector.uc, line 9, byte 4:') ]), 1);
eq('what ended it', n([ L('ucode[7]', 'Type error: left-hand side is not a function'), L('ucode[7]', 'In [anonymous function](), file /usr/share/isp-tester/lib/wan.uc, line 9, byte 4:') ]), 1);
let rp = log_errors([ L('rpcd[3]', "Unhandled ucode exception in 'status' method!"), L('rpcd[3]', 'Reference error: access to undeclared variable x'), L('rpcd[3]', 'In [anonymous function](), file /usr/share/rpcd/ucode/luci.isp_tester, line 9, byte 4:') ], 0).list;
eq('a method of rpcd: once, with the error', [ length(rp), match(rp[0]?.msg ?? '', /undeclared variable x$/) != null ], [ 1, true ]);
eq('another program\'s', n([ L('rpcd[3]', "Unhandled ucode exception in 'get' method!"), L('rpcd[3]', 'Type error: x'), L('rpcd[3]', 'In get(), file /usr/share/rpcd/ucode/luci, line 9, byte 4:'), L('ucode[8]', 'Type error: x'), L('ucode[8]', 'In x(), file /usr/share/other/x.uc, line 1, byte 1:') ]), 0);
eq('two at once are told apart', n([ L('ucode[8]', 'Type error: x'), L('ucode[7]', 'Type error: y'), L('ucode[8]', 'In x(), file /usr/share/other/x.uc'), L('ucode[7]', 'In y(), file /usr/share/isp-tester/collector.uc') ]), 1);
eq('no errors of the program', n([ L('ucode[7]', 'isp-tester: /usr/sbin/isp-tester-tsmon ended (exit 1), starting again in 10 s'), L('ucode[7]', 'isp-tester: ending an older collector (pid 5)'), L('isp-tester', 'data_dir /mnt is not available, keeping data in RAM') ]), 0);
eq('older ones do not count', length(log_errors([ L('ucode[7]', 'isp-tester: tick failed: x') ], time() + 1e6).list), 0);

/* every mistake the collector catches and writes down is one of those looked for */
{
	let missed = [], seen = 0, dir = 'root/usr/share/isp-tester';
	for (let f in [ 'collector.uc', ...map(fs.lsdir(`${dir}/lib`), (x) => `lib/${x}`) ])
		for (let l in split(fs.readfile(`${dir}/${f}`), '\n')) {
			let m = match(l, /catch \(e\).*warn\(`(isp-tester: [^`]*\$\{e\})/) ?? match(l, /^\t+warn\(`(isp-tester: [^`]*\$\{e\})/);
			if (!m) continue;
			seen++;
			if (!match(m[1], CAUGHT)) push(missed, m[1]);
		}
	ok('found them', seen >= 12);
	eq('all of them', missed, []);
}

eq('losses, as run.py counts them', map([ { groups: [ { cc: 0 } ], loss: [] }, { groups: [ { cc: 1 } ] }, { groups: [ { cc: 0, rtp_lost: 2 } ] }, { groups: [], loss: [ { k: 'S' } ] }, { groups: [], loss: [ { k: 'G' } ] }, {}, null ], heard),
	[ 'none', 'loss', 'loss', 'loss', 'none', null, null ]);

done('test_selfcheck');
