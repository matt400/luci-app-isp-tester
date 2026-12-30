'use strict';

/* where packets are lost (lib/proof.uc): every row of the comparison, and what
 * keeps the port with the copy from being listened on */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { proof_init, proof_tick, proof_event, proof_out, copy_check, blocks, side_of, stop_of, copy_sum, cap_no, cap_arg } from '../../root/usr/share/isp-tester/lib/proof.uc';
import { SYSNET, PROC, VARDIR, mono, now } from '../../root/usr/share/isp-tester/lib/common.uc';

if (index(SYSNET, '/tmp/') != 0) { print('proof: skipped (tests/run.sh sets the folders)\n'); exit(0); }

/* ---- a loss at the router's input, and the same time on the copy */
let G = '239.1.1.1', e = (o) => ({ k: 'L', s: 1, grp: G, m: 100.0, ms: 20, n: 7, rtp: 0, sn: -1, ...o });
let X = (loss, o) => ({ mono: 200.0, tsw: 5200.0, drops: 0, groups: [ { grp: G, idle: 0 } ], loss, jrn: [], ...(o ?? {}) }), s = { m0: 50, bad: [], both: true };
eq('lost, and the same loss there', side_of(e({}), X([ e({ m: 99.9 }) ]), s), 'before');
eq('lost, and whole there', side_of(e({}), X([]), s), 'between');
eq('RTP: the same number', side_of(e({ sn: 700, rtp: 1 }), X([ e({ sn: 700, rtp: 1, m: 97.0 }) ]), s), 'before');
eq('RTP: another number at the same time is another loss', side_of(e({ sn: 700, rtp: 1 }), X([ e({ sn: 650, rtp: 1 }) ]), s), 'between');
eq('without RTP: at another time', side_of(e({}), X([ e({ m: 98.0 }) ]), s), 'between');
eq('another channel\'s loss', side_of(e({}), X([ e({ grp: '239.1.1.2' }) ]), s), 'between');
eq('a pause there, or nothing since then: it proves nothing', [ side_of(e({}), X([ e({ k: 'G' }) ]), s), side_of(e({}), X([], { groups: [ { grp: G, idle: 105 } ] }), s) ], [ 'unknown', 'unknown' ]);
let H = (m) => ({ ...s, hist: { [G]: [ [ 60, 'null 0' ], ...m ] } });
eq('it began anew there meanwhile', [ side_of(e({}), X([]), H([])), side_of(e({}), X([], { groups: [ { grp: G, idle: 0, restarts: 1 } ] }), H([])) ], [ 'between', 'unknown' ]);
eq('a copy that dropped frames then', side_of(e({}), X([]), { ...s, bad: [ [ 99, 101 ] ] }), 'unknown');
eq('... but the loss is on it all the same', side_of(e({}), X([ e({}) ]), { ...s, bad: [ [ 99, 101 ] ] }), 'before');
eq('no copy, before it began, the channel not on it', [ side_of(e({}), null, s), side_of(e({ m: 51 }), X([]), s), side_of(e({}), X([], { groups: [] }), s) ], [ 'unknown', 'unknown', 'unknown' ]);

/* ---- a channel that stops at m = 100 (5100 by the wall) */
s = { ...s, m0: -200 };
let R = (w, o) => X([], { groups: [ { grp: G, idle: 100 } ], jrn: [ { k: 'R', grp: G, w } ], ...(o ?? {}) });
eq('it goes on there', stop_of(G, 100, X([]), s), 'between');
eq('it stops there too, a report had gone out', stop_of(G, 100, R(5060), s), 'isp');
eq('... the last one long ago', stop_of(G, 100, R(4840), s), 'home');
eq('... none at all', stop_of(G, 100, R(5060, { jrn: [] }), s), 'home');
eq('it stopped there too, and came back: a short pause, a long one', [ stop_of(G, 100, R(5060, { groups: [ { grp: G, idle: 0 } ], loss: [ e({ k: 'G', ms: 4000 }) ] }), s), stop_of(G, 100, R(5060, { groups: [ { grp: G, idle: 0, restarts: 1 } ] }), H([])) ], [ 'isp', 'isp' ]);
eq('not listened for long enough to say "none"', stop_of(G, 100, R(5060, { jrn: [] }), { ...s, m0: 80 }), 'unknown');
eq('... one after it says nothing', stop_of(G, 100, R(5110), s), 'home');
eq('only one direction is copied', stop_of(G, 100, R(5060), { ...s, both: false }), 'unknown');

eq('what it comes to', [ copy_sum({}), copy_sum({ unknown: 9 }), copy_sum({ before: 9, between: 1 }), copy_sum({ before: 5, between: 5 }), copy_sum({ router: 2 }) ],
	[ null, null, { best: 'before', known: 10, few: null }, { best: 'mixed', known: 10, few: null }, { best: 'router', known: 2, few: 1 } ]);

/* ---- may this port be listened on? */
let cfg = { iptv: { vlan: 20, quality: true, capture: true }, wan: { device: 'eth1.10' } }, evs = [], in_state = null, jobs = [];
let C = { cfg, emit: (l, a, sr, t, d) => push(evs, { type: t, d }), in_state: () => in_state, helper: '/x/tsmon', up: () => 'eth1', chn_name: () => 'One', crc: () => 0, days: () => null,
	spawn: (bin, args, env, cb) => { push(jobs, { args, cb }); return { pid: () => 1 }; } };
proof_init(C);
let P = `${SYSNET}/lan4`, w = (f, v) => fs.writefile(f, `${v}\n`);
for (let d in [ P, `${P}/statistics`, `${SYSNET}/eth1`, `${PROC}/sys`, `${PROC}/sys/net`, `${PROC}/sys/net/ipv6`, `${PROC}/sys/net/ipv6/conf`, `${PROC}/sys/net/ipv6/conf/lan4` ]) fs.mkdir(d);
w(`${P}/carrier`, 1); w(`${P}/statistics/tx_packets`, 5); w(`${P}/speed`, 1000); w(`${PROC}/sys/net/ipv6/conf/lan4/disable_ipv6`, 1);
const NFT_OK = 'table netdev isp_mirror {\n\tchain out {\n\t\ttype filter hook egress device "lan4" priority filter; policy drop;\n\t}\n}\n', ADDR = '5: lan4: <BROADCAST,UP> mtu 1500\n    link/ether 02:00:00:00:00:01 brd ff:ff:ff:ff:ff:ff\n';
let world = { addr: ADDR, nft: NFT_OK, vlan: '[]', tc: '' };
let run = (c) => index(c, 'addr show') >= 0 ? world.addr : index(c, 'vlan show') >= 0 ? world.vlan : index(c, 'netdev') >= 0 ? world.nft : world.tc;
eq('all is well', copy_check('lan4', run), []);
let with_ = (o, f) => { let keep = { ...world }; for (let k in o) world[k] = o[k]; let r = (f ?? (() => copy_check('lan4', run)))(); for (let k in keep) world[k] = keep[k]; return r; };
eq('it has an address', [ with_({ addr: ADDR + '    inet 192.0.2.1/24 scope global lan4\n' }), with_({ addr: ADDR + '    inet6 fe80::1/64 scope link\n' }) ], [ [ 'has_address' ], [ 'has_address' ] ]);
eq('that cannot be read', with_({ addr: null }), [ 'unknown' ]);
eq('it is in a VLAN', with_({ vlan: '[{"ifname":"lan4","vlans":[{"vlan":1}]}]' }), [ 'has_vlan' ]);
eq('nothing keeps it from sending', [ with_({ nft: '' }), with_({ nft: replace(NFT_OK, 'lan4', 'lan3') }), with_({ nft: replace(NFT_OK, 'policy drop', 'policy accept') }), with_({ nft: replace(NFT_OK, 'policy drop;\n', 'policy drop;\n\t\tip protocol icmp accept\n') }) ],
	[ [ 'may_send' ], [ 'may_send' ], [ 'may_send' ], [ 'may_send' ] ]);
eq('rules that leave a gap', [ with_({ nft: replace(NFT_OK, 'chain out', 'flags dormant\n\tchain out') }), with_({ nft: replace(NFT_OK, 'policy drop;\n', 'policy drop;\n\t\tjump other\n') }), with_({ nft: '', tc: 'filter protocol ip pref 1 matchall chain 0\n\taction order 1: gact action drop\n' }),
	with_({ nft: '', tc: 'filter protocol all pref 1 matchall chain 0\n\taction order 1: gact action pass\nfilter protocol all pref 2 matchall chain 0\n\taction order 1: gact action drop\n' }) ], [ [ 'may_send' ], [ 'may_send' ], [ 'may_send' ], [ 'may_send' ] ]);
w(`${P}/address`, '02:00:00:00:00:01'); w(`${SYSNET}/eth1/address`, '02:00:00:00:00:01');
eq('the MAC of the port to the ISP', copy_check('lan4', run), [ 'same_mac' ]);
w(`${P}/address`, '02:00:00:00:00:02');
eq('tc does as well', with_({ nft: '', tc: 'filter protocol all pref 49152 matchall chain 0\n  not_in_hw\n\taction order 1: gact action drop\n' }), []);
w(`${PROC}/sys/net/ipv6/conf/lan4/disable_ipv6`, 0);
eq('IPv6 is on', copy_check('lan4', run), [ 'ipv6_on' ]);
w(`${PROC}/sys/net/ipv6/conf/lan4/disable_ipv6`, 1);
fs.symlink('../br-lan', `${P}/master`);
eq('it is in the bridge', copy_check('lan4', run), [ 'in_bridge' ]);
eq('the ISP\'s own port, one that is not there, a name that is none', [ index(copy_check('eth1', run), 'is_uplink') >= 0, copy_check('lan9', run), copy_check('x;y', run) ], [ true, [ 'no_port' ], [ 'no_port' ] ]);

/* asked for all the same: nothing is started */
let ask = (o) => { fs.writefile(`${VARDIR}/proof.req`, sprintf('%J\n', { ...o, ts: now() })); proof_tick(); };
ask({ op: 'start', port: 'lan4' });
eq('in the bridge: it does not begin', [ length(jobs), proof_out().err?.code, proof_out().copy.run ], [ 0, 'in_bridge', null ]);

/* ---- the switch in the line, step one */
ask({ op: 'switch', on: true });
ok('remembered', proof_out().copy.switch > 0 && json(fs.readfile(`${getenv('ISP_TESTER_ETC')}/proof.json`)).switch > 0);

/* ---- the captures */
eq('switched on: the helper gets its folder', [ cap_no(), !!cap_arg() ], [ null, true ]);
cfg.iptv.capture = false;
eq('off is the default', [ cap_no(), cap_arg() ], [ 'off', null ]);
cfg.iptv.capture = true;
fs.writefile(`${PROC}/meminfo`, 'MemTotal: 120000 kB\nMemAvailable: 30000 kB\n');
eq('too little memory', cap_no(), 'low_ram');
fs.mkdir(`${VARDIR}/pcap`);
fs.writefile(`${VARDIR}/pcap/1700000000.json`, '{"v":1,"id":1700000000,"ts":1700000000.5,"why":"L","grp":"239.1.1.1","before":10,"after":10,"n":5,"bytes":500,"drops":0,"cut":0}');
eq('listed, without the group\'s address', proof_out().capture.list, [ { id: 1700000000, ts: 1700000000, why: 'L', ch: 'One', before: 10, after: 10, n: 5, bytes: 500, drops: 0, cut: 0 } ]);

done('proof');
