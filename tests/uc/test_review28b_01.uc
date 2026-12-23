'use strict';

/* fixes of review round 28, second pass: IPTV module, first half (lib/iptv.uc) */

import { eq, ok, done } from './t.uc';
import * as fs from 'fs';
import { now, mono } from '../../root/usr/share/isp-tester/lib/common.uc';
import { iptv_init, iptv, igmp, tsq, chn_kinds, igmp_classify, nobody_subscribed, tsm_read, igq, TSQ_STATE } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let T = now(), out = [];
const CFG = { interval: 60, err_cooldown: 300, warn_window: 900, iptv: { enabled: true, vlan: 0, device: 'px1', direction: 'tx', igmp: true, igmp_dev: 'upx0.20',
	igmp_query: true, decoders: false, dhcp: false, names: false, quality: true, dec_labels: {}, channels: {}, q_warn: 1, q_fail: 100, q_gap: 0, df_warn: 0,
	min_kbps: 500, stall_after: 2, off_after: 15, sample_interval: 1, dec_silence: 40, dec_off: 600 } };
iptv_init({ cfg: CFG, emit: (lvl, area, src, type, d, ts) => push(out, { ts: ts ?? now(), lvl, area, src, type, d: d ?? {} }),
	recent_level: () => 'ok', events: () => out, save_events: () => null,
	querier_none: () => false, querier_query: () => null, querier_router: () => false });

const A = '239.1.1.1', B = '239.1.1.2', G = '224.1.1.1', G2 = '224.1.1.2';
chn_kinds({ groups: [ { grp: A, av: 'video' }, { grp: B, av: 'video' }, { grp: G, av: 'none' }, { grp: G2, av: 'none' } ] });

/* ---- a guide came with the stop, the viewer switched away from the frozen
 * picture seconds later: the freeze is no channel change */
function classify(hist) {
	iptv.watch = A;
	igmp.hist = map(hist, (h) => ({ ts: T - 60 + h[0], before: h[1], after: h[2] }));
	igmp.groups = hist[length(hist) - 1][2];
	return igmp_classify(T - 60);
}
eq('switched away 8 s after the stop', classify([ [ 8, [ A ], [ B ] ] ]), 'joined');
eq('the same, a guide joined with the stop', classify([ [ 1, [ A ], [ G, A ] ], [ 8, [ G, A ], [ G, B ] ] ]), 'joined');
eq('the same, another decoder switched off with the stop', classify([ [ 1, [ A, B ], [ A ] ], [ 4, [ A ], [ G2 ] ] ]), 'joined');
eq('a channel change, the old group listed for 2 s, stays one', classify([ [ 0, [ A ], [ A, B ] ], [ 3, [ A, B ], [ B ] ] ]), 'zap');

/* ---- routed IPTV: an empty list because the proxy or its device is gone */
let sub = (o) => { for (let k, v in { seen: true, found: true, groups: [], proxy_seen: true, proxy: 'igmpproxy', ...o }) igmp[k] = v; return nobody_subscribed(); };
iptv.low_w = T; iptv.stall_since = null; tsq.flow = null;
ok('the decoder left its channel: nobody subscribed', sub({}));
ok('the same with no proxy ever seen', sub({ proxy_seen: false, proxy: null }));
ok('the device is not in the IGMP table: not known', !sub({ found: false }));
ok('the proxy stopped: no decoder was switched off', !sub({ proxy: null }));
CFG.iptv.vlan = 20;
ok('bridged VLAN: a stopped proxy says nothing', sub({ proxy: null }));
CFG.iptv.vlan = 0;

/* ---- interval 60 s, read once a tick: a query nobody answered, the channel
 * stopped after it */
const PID = 99999999;
let query = { gen: 5, gen_age: 1, src: '192.0.2.1', max_resp: 100, qqic: 125, ans: { ok: 3, miss: 1 } };
let state = (o) => fs.writefile(TSQ_STATE, sprintf('%J', { pid: PID, ts: time(), up: 900, drops: 0, groups: [], nonts: [], igmp: query, ...o }));
tsq.proc = { pid: () => PID }; tsq.started = time() - 900;
igq.pid = PID; igq.on = igq.ever = true; igq.gen = 5; igq.last_ts = time() - 1; igq.since = time() - 900;
igq.ans = { ok: 3, miss: 1 };
igmp.groups = [ A ];
let miss = (g) => {
	out = [];
	tsq.flow = { ts: time() - 60, groups: [ { grp: A, kbps: 9000, idle: 0 } ] };
	igq.ans_wait = [ { pid: PID, ts: time() - 300, due: time() - 1, d: { n: 1, grp: A } } ];
	state({ groups: g });
	tsm_read();
	return map(out, (e) => e.type);
};
eq('the channel stopped: logged', miss([]), [ 'igmp_noanswer' ]);
eq('it plays on: not', miss([ { grp: A, id: 1, kbps: 9000, idle: 0, age: 800 } ]), []);

/* ---- errors found by two reads in the same second */
out = [];
state({ groups: [ { grp: A, id: 1, kbps: 9000, idle: 0, age: 800, cc: 3, lost: 9 } ] });
tsq.read_t = time();
igmp.hist = [];
tsm_read();
eq('errors within a second, not "in 0 s"', map(filter(out, (e) => e.type == 'ts_errors'), (e) => [ e.d.lost, e.d.win >= 1 ]), [ [ 9, true ] ]);

done('test_review28b_01');
