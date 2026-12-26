'use strict';

/* the requests of the TV test tab: what the page may ask for, and what not */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { IDS } from '../../root/usr/share/isp-tester/lib/tvfcase.uc';

let dir = `/tmp/ispt-rpcd-tv-${time()}`;
fs.mkdir(dir);
fs.mkdir(`${dir}/net`); fs.mkdir(`${dir}/net/eth1`);
global.ISPT_TEST = { rundir: dir, vardir: dir, etc: dir, sysnet: `${dir}/net`, pidfile: `${dir}/pid`, igmp: `${dir}/igmp`, procnet: `${dir}/proc`, bridge: `${dir}/bridge` };
global.UCI_GET = { 'isp_tester.iptv.vlan': '10', 'isp_tester.iptv.upstream': 'eth1' };
global.UCI_STUB = { isp_tester: [ { group: '239.9.1.2', name: 'TV B' } ] };
let m = loadfile('root/usr/share/rpcd/ucode/luci.isp_tester')()['luci.isp_tester'];
const DEF = { what: '', hours: 24, tests: [], group: '', group2: '', own_src: false, flood_ok: false, confirm: false };
let start = (a) => { let r = m.iptv_test_start.call({ args: { ...DEF, ...a } }); return r.result ? 'ok' : r.error; };
let asked = () => { let t = fs.readfile(`${dir}/tvtest.req`); fs.unlink(`${dir}/tvtest.req`); return t ? map(split(trim(t), '\n'), (l) => { let q = json(l); delete q.ts; return q; }) : []; };
fs.writefile(`${dir}/channels.json`, sprintf('%J', { '239.9.1.1': { name: 'TV A' }, '239.9.9.9': { name: 'EPG', kind: 'data' }, '224.0.0.5': { name: 'x' } }));
let act = { what: 'active', tests: [ 'a1' ], group: '239.9.1.1', confirm: true };

eq('monitoring off: nothing starts', start({ what: 'quick' }), 'not_running');
fs.writefile(`${dir}/pid`, `${fs.readlink('/proc/self')}\n`);
eq('without the helper', start(act), 'no_tool');
fs.writefile(`${dir}/igmp`, '');
eq('the channels to choose from', m.iptv_test_status.call().channels, { '239.9.1.1': 'TV A', '239.9.1.2': 'TV B' });
eq('fine', [ start({ what: 'quick' }), start({ what: 'obs', hours: 1 }), start(act) ], [ 'ok', 'ok', 'ok' ]);
eq('what was asked', asked(), [ { op: 'quick' }, { op: 'obs', hours: 1 }, { op: 'active', tests: [ 'a1' ], grp: '239.9.1.1', own_src: false, flood_ok: false } ]);
eq('test 7: refused', [ start({ ...act, confirm: false }), start({ ...act, group: '239.9.1.3' }), start({ ...act, group: '224.0.0.5' }), start({ ...act, group: '239.9.1.1; reboot' }), start({ ...act, group: '192.0.2.1' }),
	start({ ...act, tests: [ 'a12' ] }), start({ ...act, tests: [] }), start({ ...act, tests: [ 'a1', 'a1 -L' ] }), start({ ...act, tests: [ 'a10' ] }), start({ ...act, tests: [ 'a10' ], group2: '239.9.1.1' }), start({ what: 'obs', hours: 500 }), start({ what: 'x' }) ],
	[ 'confirm', 'bad_channel', 'bad_channel', 'bad_channel', 'bad_channel', 'bad_test', 'bad_test', 'bad_test', 'bad_channel', 'bad_channel', 'bad_hours', 'bad_test' ]);
eq('two channels for A10', start({ ...act, tests: [ 'a10' ], group2: '239.9.1.2' }), 'ok');
asked();
let with_uci = (k, v) => { let o = global.UCI_GET[k]; global.UCI_GET[k] = v; let r = start(act); global.UCI_GET[k] = o; return r; };
eq('the VLAN and the port of the settings', [ with_uci('isp_tester.iptv.vlan', '0'), with_uci('isp_tester.iptv.vlan', '4095'), with_uci('isp_tester.iptv.vlan', '10; x'), with_uci('isp_tester.iptv.upstream', 'eth9'), with_uci('isp_tester.iptv.upstream', 'eth1; x'), with_uci('isp_tester.general.role', 'ap') ],
	[ 'no_vlan', 'no_vlan', 'no_vlan', 'no_uplink', 'no_uplink', 'ap' ]);
eq('nothing of it was passed on', asked(), []);
fs.writefile(`${dir}/tvtest.json`, sprintf('%J', { run: { what: 'quick' }, obs: { on: true } }));
eq('one at a time', [ start(act), start({ what: 'quick' }), start({ what: 'obs' }) ], [ 'busy', 'busy', 'busy' ]);
eq('stop', [ m.iptv_test_stop.call({ args: { what: 'run' } }).result, m.iptv_test_stop.call({ args: { what: 'x' } }).error, asked() ], [ true, 'bad_test', [ { op: 'stop' } ] ]);
eq('status', [ m.iptv_test_status.call().state.run.what, m.iptv_test_status.call().role, m.iptv_test_status.call().tool ], [ 'quick', 'main', true ]);

/* failures brought about by hand */
fs.unlink(`${dir}/tvtest.json`);
let hand = (cases, more) => start({ what: 'fault', mode: 'one', cases, confirm: true, ...(more ?? {}) });
eq('a failure', [ hand([ { id: 's1', p: 5, port: 'lan1', more: 1 } ]), asked() ], [ 'ok', [ { op: 'fault', mode: 'one', cases: [ { id: 's1', p: 5, port: 'lan1', mac: null } ], own: false, wan_ok: false } ] ]);
eq('refused', [ hand([ { id: 'o1' } ], { confirm: false }), hand([]), hand([ { id: 'x' } ]), hand([ { id: 'o1' }, { id: 'o1' } ], { mode: 'series' }), hand([ { id: 's1', p: 5, port: 'a;b' } ]), hand([ 'o1' ]), hand([ { id: 'o1' } ], { mode: 'all' }), hand([ { id: 'h2', p: 3 } ]) ],
	[ 'confirm', 'bad_case', 'bad_case', 'bad_case', 'bad_case', 'bad_case', 'bad_case', 'wan_ok' ]);
eq('the Internet too, when confirmed', hand([ { id: 'h2', p: 3 } ], { wan_ok: true }), 'ok');
asked();
/* the port this page comes through: 192.0.2.7, connected to port 80 */
fs.mkdir(`${dir}/proc`);
let h1 = (port, more) => hand([ { id: 'h1', p: 3, port } ], more);
eq('not known: has to be confirmed', [ h1('lan1'), h1('lan1', { panel_ok: true }) ], [ 'panel_port', 'ok' ]);
global.UCI_STUB.uhttpd = [ { listen_http: [ '0.0.0.0:80', '[::]:80' ], listen_https: [ '0.0.0.0:443' ] } ];
let tcp = (l) => fs.writefile(`${dir}/proc/tcp`, `  sl  local_address rem_address   st\n   0: 010200C0:0050 ${l} 01 0\n   1: 010200C0:0016 630200C0:C000 01 0\n`);
tcp('070200C0:D431');
fs.writefile(`${dir}/proc/arp`, 'IP address HW type Flags HW address Mask Device\n192.0.2.7 0x1 0x2 aa:bb:cc:00:00:07 * br-lan\n');
fs.writefile(`${dir}/bridge`, '#!/bin/sh\necho \'[{"mac":"aa:bb:cc:00:00:07","ifname":"lan3"},{"mac":"aa:bb:cc:00:00:08","ifname":"lan1"}]\'\n');
fs.chmod(`${dir}/bridge`, 0755);
eq('known', [ m.iptv_test_status.call().panel, h1('lan3'), h1('lan3', { panel_ok: true }), h1('lan1') ], [ [ 'lan3' ], 'panel_port', 'ok', 'ok' ]);
tcp('090200C0:D431');
eq('its device is not known', [ m.iptv_test_status.call().panel, h1('lan1') ], [ null, 'panel_port' ]);
asked();
let ans = (ts, step, answer) => { let r = m.iptv_fault_answer.call({ args: { ts, step, answer } }); return r.result ? 'ok' : r.error; };
eq('did it freeze?', [ ans(5, 0, 'yes'), ans(5, -1, 'yes'), ans(5, 0, 'x'), asked() ], [ 'ok', 'bad_answer', 'bad_answer', [ { op: 'answer', id: 5, i: 0, a: 'yes' } ] ]);
/* the list here is the one of the collector */
eq('every case can be asked for', filter(IDS, (id) => hand([ { id } ], { wan_ok: true, panel_ok: true }) != 'ok'), []);

system([ 'rm', '-rf', dir ]);
done('test_tvtest_rpcd');
