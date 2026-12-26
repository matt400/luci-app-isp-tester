'use strict';

/* failures brought about by hand: the limits, which two go together, the rules,
 * what counts as recognized; nothing of them in the conclusions */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { VARDIR } from '../../root/usr/share/isp-tester/lib/common.uc';
import { CASES, IDS, LEAVES_MAX, case_secs, case_leaves, case_clean, conflict, conflict_table, fault_nft, nft_counts, netem_args, ethtool_parse, judge, alike } from '../../root/usr/share/isp-tester/lib/tvfcase.uc';
import { obs_init, obs_start, obs_stop, obs_hold, obs_entry, obs_step, obs_out } from '../../root/usr/share/isp-tester/lib/tvobs.uc';
import { notify_init, notify_queue, notif } from '../../root/usr/share/isp-tester/lib/notify.uc';
import { event_text } from '../../root/usr/share/isp-tester/lib/messages.uc';

fs.mkdir(VARDIR);

/* ---- limits */
eq('21 cases', length(IDS), 21);
let leaves = 0, long = [];
for (let id, k in CASES)
	for (let p in (k.p ?? [ null ])) {
		let s = case_secs({ id, p }), lim = index([ 'k1', 'k2', 'k3', 'k5' ], id) >= 0 ? 360 : 60;
		if (!(s > 0 && s <= lim)) push(long, [ id, p, s ]);
	}
eq('none is longer than allowed', long, []);
for (let id, k in CASES) leaves += case_leaves({ id, p: k.p ? k.p[length(k.p) - 1] : null });
ok('all of them in one series stay under the limit of leaves', leaves <= LEAVES_MAX, leaves);
for (let c in [ { id: 's1', p: 31, port: 'lan1' }, { id: 's1', p: '5', port: 'lan1' }, { id: 'o2', p: 80 }, { id: 'o2' }, { id: 'zz' }, { id: 'k1', p: 60, mac: 'x' }, { id: 's1', p: 5 },
		{ id: 's1', p: 5, port: 'a;b' }, { id: 's1', p: 5, port: '$(reboot)' }, null, 'o1', { id: 'k2', p: 361 } ])
	eq(`refused: ${c}`, case_clean(c), null);
eq('only what is known is kept', case_clean({ id: 'k1', p: 60, mac: 'AA:BB:CC:00:00:01', port: 'x', more: 1 }), { id: 'k1', p: 60, mac: 'aa:bb:cc:00:00:01' });

/* ---- pairs */
let c = (id, port) => ({ id, port });
eq('a port that is down and one that gets nothing', [ conflict(c('h1', 'lan1'), c('s1', 'lan1')), conflict(c('h1', 'lan1'), c('s1', 'lan2')) ], [ 'port_down', null ]);
let bad = [];
for (let a in IDS) for (let b in IDS) for (let p in [ 'lan1', 'lan2' ]) if (conflict(c(a, 'lan1'), c(b, p)) != conflict(c(b, p), c(a, 'lan1'))) push(bad, [ a, b, p ]);
eq('whichever is chosen first', bad, []);
eq('without the line of the ISP', [ conflict(c('h2'), c('o1')), conflict(c('s1', 'lan1'), c('h2')), conflict(c('h2'), c('h4')) ], [ 'uplink_down', 'uplink_down', null ]);
eq('the table for the page says the same', [ conflict_table().same['s1+h1'], conflict_table().other['s1+h1'] ], [ 'port_down', null ]);

/* ---- rules */
let S = { up: 'wan', vid: 10, untagged: false, grps: [ '239.0.0.1' ], grp2: '239.0.0.2', kbps: 8000 };
let t = fault_nft(S, [ { id: 's1', p: 5, port: 'lan1' } ]);
ok('a set that times out, empty at first', match(t, /set s1 \{ type ifname; flags timeout; \}/) && !match(t, /elements/), t);
ok('no VLAN at a home port: the bridge has taken the tag off there', !match(t, /vlan/), t);
ok('towards the ISP only its VLAN', !!match(fault_nft(S, [ { id: 'k2', p: 60 } ]), /oifname "wan" vlan id 10 igmp type/));
ok('... none when it comes untagged', !match(fault_nft({ ...S, untagged: true }, [ { id: 'k2', p: 60 } ]), /vlan/));
eq('nothing to filter, no table', fault_nft(S, [ { id: 'h4', p: 10 } ]), null);
eq('the counters by name', nft_counts({ nftables: [ { rule: { comment: 'seen_s1', expr: [ { match: {} }, { counter: { packets: 7, bytes: 1 } } ] } }, { chain: {} } ] }), { seen_s1: 7 });
eq('netem', [ netem_args({ id: 's5', p: 100 }), netem_args({ id: 's6', p: 'o1' }), netem_args({ id: 's6', p: 'd10' }) ],
	[ 'limit 20000 delay 100ms 50ms rate 1gbit', 'limit 20000 delay 20ms reorder 0.1%', 'limit 20000 duplicate 1%' ]);
let eth = (modes, pause, auto) => `Settings for lan1:\n\tSupported link modes:   10baseT/Half\n\tAdvertised link modes:  ${modes}\n\tAdvertised pause frame use: ${pause}\n\tSpeed: 1000Mb/s\n\tDuplex: Full\n\tAuto-negotiation: ${auto}\n`;
eq('what a port offers', ethtool_parse(eth('100baseT/Full\n\t                        1000baseT/Full', 'Symmetric Receive-only', 'on')).adv, 0x6028);
eq('a mode that cannot be put back: hands off', ethtool_parse(eth('100baseT/Full 25000baseCR/Full', 'No', 'on')), null);
eq('no answer', [ ethtool_parse(''), ethtool_parse(null) ], [ null, null ]);

/* ---- recognized? */
let R = (o) => ({ cut: false, stalls: [], ports: [], links: [], speed: [], blind: false, noans: false, loss: false, load: false, fed: false, up: 'wan', ...o });
let j = (id, o, p) => { let x = judge({ id, p, port: 'lan1' }, R(o)); return `${x.v}:${x.why}`; };
eq('O3 at the ISP\'s port', j('o3', { cut: true, stalls: [ { who: 'q_noans', up: 'gone' } ] }), 'right:uplink');
eq('O3 put down to a port at home', j('o3', { cut: true, stalls: [ { who: 'left', up: 'flowing' } ] }), 'wrong:home');
eq('O3 not noticed', j('o3', { cut: true }), 'missed:stop');
eq('O1, nothing stopped', [ j('o1', {}), j('o1', { stalls: [ { who: 'isp', up: 'gone' } ] }) ], [ 'right:quiet', 'wrong:false_alarm' ]);
eq('O4: a late answer is not the ISP\'s fault', j('o4', { cut: true, late: true, stalls: [ { who: 'isp_q', up: 'gone' } ] }), 'wrong:isp');
eq('S1 at home', [ j('s1', { ports: [ 'lan1' ] }, 15), j('s1', {}, 15), j('s1', {}, 1), j('s1', { blind: true }, 15) ], [ 'right:port', 'missed:port', 'hidden:short', 'hidden:blind' ]);
eq('S3-S7 are behind the point of measuring', map([ 's3', 's4', 's5', 's6', 's7' ], (id) => j(id, {})), [ 'hidden:behind', 'hidden:behind', 'hidden:behind', 'hidden:behind', 'hidden:behind' ]);
eq('... and never the ISP\'s', map([ 's1', 's3', 's5', 'k1', 'h1' ], (id) => j(id, { cut: true, stalls: [ { who: 'isp', up: 'gone' } ] }, 15)), [ 'wrong:isp', 'wrong:isp', 'wrong:isp', 'wrong:isp', 'wrong:isp' ]);
eq('beside a cut by the ISP that is no mistake', j('s3', { cut: true, other: true, stalls: [ { who: 'isp', up: 'gone' } ] }), 'hidden:behind');
eq('hardware', [ j('h1', { links: [ 'lan1' ] }), j('h1', { links: [ 'lan2' ] }), j('h2', { links: [ 'wan' ] }), j('h3', { speed: [ 'lan1' ] }), j('h4', { load: true }) ],
	[ 'right:link', 'missed:link', 'right:link', 'right:speed', 'right:load' ]);
eq('the viewer has switched', j('o3', { zap: true, cut: true }), 'open:zap');
eq('like the last real one', [ alike({ q: 1.1, dur: 14, by: 'rep' }, { q: 1.3, dur: 60, by: 'rep' }), alike({ q: null, dur: null }, { q: 1 }), alike({ q: 1 }, null) ], [ { n: 3, same: 2 }, null, null ]);

/* ---- the observation looks away */
const A = '239.9.1.1';
obs_init({ is_data: () => false, label: () => 'TV A', link: () => false, whole: () => true, seen: () => true, held: () => true, by: () => 'rep', limit: () => 130 });
obs_start(null);
let n0 = time() + 5, step = (at, idle) => obs_step({ pid: 1, tsw: n0 + at, groups: [ { grp: A, idle, kbps: 9000, gaps: 0 } ] });
for (let i = 0; i < 5; i++) step(i, 0);
obs_hold(true);
obs_entry({ ts: n0 + 6, k: 'Q', grp: A, mr: 1.0 });
for (let i = 5; i < 30; i++) step(i, i > 8 && i < 14 ? i - 8 : 0);
obs_hold(false);
for (let i = 30; i < 60; i++) step(i, 0);
let o = obs_out();
eq('a gap, and no question, no stop', [ o.on, o.gaps, o.rows, o.nq ], [ true, 1, [], { rep: 0, norep: 0, all: 0, link: 0 } ]);
obs_stop('stopped');

/* ---- no notification, a text for the log */
notify_init({ cfg: { notify: { enabled: true, tests: true, min_level: 'warn', url: 'x', cooldown: 1 } } });
let q0 = length(notif.pending);
notify_queue({ ts: time(), lvl: 'info', area: 'iptv', src: 'test', type: 'iptv_test', d: { op: 'end', what: 'fault' } });
notify_queue({ ts: time(), lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', m: 1, d: { fault: 'o3' } });
eq('nothing is sent', length(notif.pending), q0);
notify_queue({ ts: time(), lvl: 'info', area: 'iptv', src: 'test', type: 'iptv_test', d: { op: 'end', what: 'quick', ok: 1, problem: 0, unknown: 0 } });
eq('another test is, when asked for', length(notif.pending), q0 + 1);
let e = { type: 'iptv_test', src: 'test', d: { op: 'end', what: 'fault', right: 1, wrong: 0, missed: 2 } };
eq('the text', [ event_text(e, 'pl'), event_text(e, 'en') ], [ 'Test IPTV - awaria wywołana ręcznie: koniec, rozpoznane poprawnie: 1, błędnie: 0, niezauważone: 2',
	'IPTV test - failure brought about by hand: finished, recognized: 1, wrongly: 0, missed: 2' ]);

done('test_tvfault');
