'use strict';

/* the rpcd plugin sends the state and the newest events only when they
 * changed since what the page has (A5) */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';

let dir = `/tmp/ispt-rpcd-${time()}`;
fs.mkdir(dir);
global.ISPT_TEST = { rundir: dir, vardir: dir, pidfile: `${dir}/pid`, capout: `${dir}/out.pcap`, tsmon: `${dir}/mask`, www: `${dir}/www`, selfcheck: `${dir}/check` };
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
/* (a collector is running: this process) */
fs.writefile(`${dir}/pid`, `${fs.readlink('/proc/self')}\n`);
eq('cable test: another refusal waits for the collector', m.cable_test_status.call().state, 'reading');
for (let f in [ 'json', 'out', 'rc' ]) fs.unlink(`${dir}/cable_test.${f}`);
fs.unlink(`${dir}/cable_unsup.json`);

/* the test itself, with `timeout` and without it (OpenWrt 24.10's busybox) */
for (let tmo in [ '/usr/bin/timeout', null ]) {
	let ct = `${dir}/ct`, how = tmo ? 'with timeout' : 'no timeout command';
	fs.writefile(`${dir}/eth`, '#!/bin/sh\necho "$1 $2"\nexit 3\n');
	fs.chmod(`${dir}/eth`, 0755);
	system(global.ISPT_TEST.ct_command(`${dir}/eth`, 'lan1', tmo, ct));
	for (let i = 0; i < 100 && !length(fs.readfile(`${ct}.rc`)); i++) system('sleep 0.1');
	eq(`cable test, ${how}: ethtool's answer and exit code`,
		[ fs.readfile(`${ct}.out`), trim(fs.readfile(`${ct}.rc`) ?? '') ], [ '--cable-test lan1\n', '3' ]);
	for (let x in [ 'ct.out', 'ct.rc', 'eth' ]) fs.unlink(`${dir}/${x}`);
}

/* a note cut at its limit stays valid UTF-8 */
let long = '';
for (let i = 0; i < 199; i++) long += 'a';
m.mark.call({ args: { kind: 'freeze', note: long + 'ł' } });
let marks = null;
for (let f in fs.lsdir(dir)) {
	let s = fs.readfile(`${dir}/${f}`) ?? '';
	if (index(s, 'aaaa') >= 0) { marks = s; fs.unlink(`${dir}/${f}`); }
}
ok('the note: no half of a letter', json(marks ?? '{}').note == long);

/* the sends: which one the result is of, and one at a time */
let ps = m.push_status.call();
ok('push status: the router\'s clock and zone', ps.now > 0 && type(ps.tz) == 'object');
let pn = m.push_now.call();
ok('push now: when it was started', pn.result && pn.ts > 0);
/* (a process of that name: the number alone may be another one's by now) */
fs.writefile(`${dir}/push.sh`, 'sleep 5; :\n');
system(`sh ${dir}/push.sh >/dev/null 2>&1 & echo $! >${dir}/push.lock`);
system('sleep 0.2');
eq('one is running: said so', m.push_now.call(), { result: false, error: 'busy' });
fs.unlink(`${dir}/push.lock`);

/* LuCI saves the zone's name with spaces */
global.UCI_STUB = { system: [ { zonename: 'America/New York' } ] };
eq('the zone as the browser knows it', m.push_status.call().tz.name, 'America/New_York');
global.UCI_STUB = null;

for (let f in fs.lsdir(dir)) fs.unlink(`${dir}/${f}`);
fs.rmdir(dir);
/* switches written by hand as the init script reads them */
for (let v in [ 'on', 'true', 'yes', 'enabled', '1', '' ]) {
	global.UCI_GET = { 'isp_tester.general.enabled': v };
	eq(`enabled '${v}': on`, m.status.call({ args: { mt: 0 } }).enabled, true);
}
global.UCI_GET = { 'isp_tester.general.enabled': 'off', 'isp_tester.push.enabled': 'on', 'isp_tester.notify.enabled': 'true' };
eq('off is off', m.status.call({ args: { mt: 0 } }).enabled, false);
eq('push and notifications too', [ m.push_status.call().enabled, m.test_notify.call().enabled ], [ true, true ]);
/* (the tests above removed the folder; what asks the collector no longer makes it) */
fs.mkdir(dir);

/* monitoring is off: no request is left for a start days later */
fs.writefile(`${dir}/channels.json`, '{}');
fs.unlink(`${dir}/pid`);
eq('off: a report is refused', m.mark.call({ args: { kind: 'freeze' } }), { result: false, error: 'not_running' });
eq('off: maintenance, notification test, channel names: said so',
	[ m.maint.call({ args: { minutes: 30 } }).running, m.test_notify.call().running, m.channels_forget.call().running ], [ false, false, false ]);
eq('... and nothing written (the names are gone at once)', fs.lsdir(dir), []);
fs.writefile(`${dir}/pid`, `${fs.readlink('/proc/self')}\n`);
eq('on: maintenance is asked for', [ m.maint.call({ args: { minutes: 30 } }).running, fs.stat(`${dir}/maint.pending`) != null ], [ true, true ]);
for (let f in fs.lsdir(dir)) fs.unlink(`${dir}/${f}`);

/* the clock was set back during a test: not "running" for as long as the step */
fs.writefile(`${dir}/cable_test.json`, sprintf('%J', { state: 'running', ts: time() + 7200, dev: 'lan1' }));
eq('a cable test "from the future" is over', m.cable_test_status.call().state, 'failed');
fs.unlink(`${dir}/cable_test.json`);
fs.writefile(`${dir}/vlan_scan.json`, sprintf('%J', { state: 'running', ts: time() + 7200, dev: 'wan', seconds: 10 }));
eq('a scan too', m.vlan_scan_status.call().state, 'failed');
fs.unlink(`${dir}/vlan_scan.json`);

/* the port to scan: not the CPU's port to the switch */
let sys = `${dir}/sys`;
fs.mkdir(sys); fs.mkdir(`${dir}/dev0`);
let port = (d, cpu) => {
	fs.mkdir(`${sys}/${d}`);
	fs.symlink(`${dir}/dev0`, `${sys}/${d}/device`);
	if (cpu) { fs.mkdir(`${sys}/${d}/dsa`); fs.writefile(`${sys}/${d}/dsa/tagging`, 'dsa\n'); }
};
port('eth1', true); port('lan1'); port('wan');
global.ISPT_TEST.sysnet = sys;
let m2 = loadfile('root/usr/share/rpcd/ucode/luci.isp_tester')()['luci.isp_tester'];
global.UCI_GET = {};
eq('a DSA router: "wan", not eth1', m2.vlan_scan_status.call().default, 'wan');
global.UCI_GET = { 'network.wan.device': 'lan1.10' };
eq('the port the WAN is on', m2.vlan_scan_status.call().default, 'lan1');
system([ 'rm', '-rf', sys, `${dir}/dev0` ]);

/* "Clear logs" with monitoring off: done at once, no request left behind */
fs.writefile(`${dir}/events.json`, '[]'); fs.writefile(`${dir}/samples.csv`, 'time\n');
fs.writefile(`${dir}/pid`, `${fs.readlink('/proc/self')}\n`);
eq('clear: the collector is asked', [ m.clear.call(), fs.stat(`${dir}/clear`) != null, fs.stat(`${dir}/events.json`) != null ], [ { result: true }, true, true ]);
fs.unlink(`${dir}/pid`);
eq('clear: monitoring off', [ m.clear.call(), fs.stat(`${dir}/clear`), fs.stat(`${dir}/events.json`), fs.stat(`${dir}/samples.csv`) ],
	[ { result: true, done: true }, null, null, null ]);

/* C1, C2: a capture for a download, and what may be asked of the evidence */
{
	fs.mkdir(`${dir}/pcap`);
	fs.writefile(`${dir}/pcap/1700000000.pcap`, 'REAL');
	fs.writefile(`${dir}/mask`, '#!/bin/sh\necho "$*" > "$0.args"\nprintf masked > "$4"\n'); fs.chmod(`${dir}/mask`, 0755);
	let mk = (a) => m.capture_make.call({ args: { id: 1700000000, groups: false, raw: false, confirm: false, ...a } }), r = mk({ groups: true });
	eq('masked, with its sum', [ r.result, r.masked, fs.readfile(r.path), r.sha256, match(fs.readfile(`${dir}/mask.args`), / -G\n$/) != null ],
		[ true, true, 'masked', trim(split(fs.popen(`printf masked | sha256sum`, 'r').read('all'), ' ')[0]), true ]);
	eq('the original only when it was confirmed', [ mk({ raw: true }).error, fs.readfile(mk({ raw: true, confirm: true }).path) ], [ 'confirm', 'REAL' ]);
	eq('one that is gone, a name that is none', [ mk({ id: 5 }).error, mk({ id: '../x' }).error ], [ 'gone', 'gone' ]);
	eq('readable by root alone', fs.stat(r.path).mode & 0077, 0);
	fs.writefile(`${dir}/pid`, `${fs.readlink('/proc/self')}\n`);
	let act = (op, port) => m.proof_act.call({ args: { op, port, on: true } });
	eq('only what is known is passed on', [ act('rm', 'lan4').error, act('start', 'lan4; x').error, act('start', 'lan4').result ], [ 'bad_test', 'no_port', true ]);
	eq('... as a request', map(split(trim(fs.readfile(`${dir}/proof.req`)), '\n'), (l) => { let j = json(l); return [ j.op, j.port ]; }), [ [ 'start', 'lan4' ] ]);
	system(`rm -rf ${dir}/pcap ${dir}/mask ${dir}/mask.args ${dir}/proof.req ${dir}/out.pcap ${dir}/pid`);
}

/* F3: ping targets of how many operators? */
{
	global.ISPT_TEST.route = `${dir}/route`;
	fs.writefile(`${dir}/route`, 'Iface\tDestination\tGateway\nwan\t00000000\t017100CB\t0003\n');
	let ops = (h) => { global.UCI_ALL = { 'luci_statistics.collectd_ping': { enable: '1', Hosts: h } }; return m.deps.call().collectd?.ping_ops; };
	eq('operators of the ping targets', map([ [ '203.0.113.1', '1.1.1.1' ], [ '1.1.1.1', '1.0.0.1' ], [ '203.0.113.1', '1.1.1.1', '8.8.8.8' ], [ '192.168.1.1', '10.0.0.1' ], [ 'example.org', '1.1.1.1' ] ], ops), [ 1, 1, 2, 0, null ]);
	global.UCI_ALL = null;
	/* F7: of a secret only that it is there */
	global.UCI_GET = { 'isp_tester.notify.token': 'TOPSECRET1', 'isp_tester.peer.key': 'TOPSECRET2', 'isp_tester.notify.url': '' };
	let d = m.deps.call();
	eq('secrets: set or not', d.secrets, { notify_url: false, notify_token: true, peer_key: true, witness_url: false });
	ok('and never what they are', index(sprintf('%J', d), 'TOPSECRET') < 0);
	global.UCI_GET = null;
}

/* the self-check: its own process, one at a time, not while something is interrupted */
{
	let sc = (n) => m[n].call(), started = () => fs.stat(`${dir}/started`) != null;
	fs.mkdir(`${dir}/www`);
	fs.writefile(`${dir}/www/cases.js`, 'abc');
	eq('nothing yet; the sums of the installed files', [ sc('selfcheck_status').last, sc('selfcheck_status').sum.cases, sc('selfcheck_status').sum.diagnose ], [ null, trim(split(fs.popen('printf abc | sha256sum', 'r').read('all'), ' ')[0]), null ]);
	fs.writefile(`${dir}/lab.undo`, '');
	eq('not while a change is tried', [ sc('selfcheck_start'), sc('selfcheck_status').way ], [ { result: false, error: 'busy', what: 'change' }, 'change' ]);
	fs.unlink(`${dir}/lab.undo`);
	fs.writefile(`${dir}/tvfault.undo`, '');
	eq('nor in a simulated fault', sc('selfcheck_start').what, 'fault');
	fs.unlink(`${dir}/tvfault.undo`);
	fs.writefile(`${dir}/outage.undo`, '');
	eq('nor in a simulated outage', sc('selfcheck_start').what, 'outage');
	fs.unlink(`${dir}/outage.undo`);
	fs.writefile(`${dir}/pid`, `${fs.readlink('/proc/self')}\n`);
	fs.writefile(`${dir}/tvtest.json`, '{ "run": { "what": "active" } }');
	eq('nor in a test of the TV', sc('selfcheck_start').what, 'tv');
	fs.unlink(`${dir}/tvtest.json`); fs.unlink(`${dir}/pid`);
	/* (the collector does not run: it has to work all the same) */
	fs.writefile(`${dir}/check`, `#!/bin/sh\necho "$1" > ${dir}/started\n`); fs.chmod(`${dir}/check`, 0755);
	eq('started', sc('selfcheck_start').result, true);
	system(`for i in 1 2 3 4 5 6 7 8 9 10; do [ -s ${dir}/started ] && break; sleep 0.1; done`);
	eq('as "run"', trim(fs.readfile(`${dir}/started`) ?? ''), 'run');
	eq('with what is installed for the ping', type(json(fs.readfile(`${dir}/selfcheck.req`)).deps?.collectd), 'object');
	eq('and no second one', [ sc('selfcheck_status').last.state, sc('selfcheck_start').error, sc('selfcheck_start').what ], [ 'running', 'busy', null ]);
	fs.writefile(`${dir}/selfcheck.json`, sprintf('%J', { ts: time(), pid: 99999999, state: 'running', list: [] }));
	eq('its process is gone: over, not running for ever', sc('selfcheck_status').last.state, 'failed');
	fs.writefile(`${dir}/selfcheck.json`, '{ "ts"');
	eq('a damaged result', sc('selfcheck_status').last, null);
	system(`rm -rf ${dir}/www ${dir}/check ${dir}/started ${dir}/selfcheck.*`);
}

done('test_rpcd');
