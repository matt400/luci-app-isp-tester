'use strict';

/* IPTV module: decoder DHCP (lib/iptv.uc) */

import { eq, ok, done } from './t.uc';
import { round, mono } from '../../root/usr/share/isp-tester/lib/common.uc';
import { tsm_gone, dhcp_ingest, dhcp_tick, nobody_subscribed, iptv_shift, from_isp, sample_iptv, dec_quiet_proof, link_bad, uplink_dev, dhcp_log_line, uplink_fields, hwp, port_hw, iptv_init, iptv_update, iptv, igmpq_ingest, igq, dhcp_seen, dhl, igmp, tsq, chn, chn_now, chn_learn, chn_kinds, chn_current, min_note, svc_stream, ZAP_MAX, mem, unwatched, stall_rep, igmpq_limit, blind, port_blind, uplink_state, sup, sup_uplink, pw, port_watch, vl, dec, home_held, igmpq_out, jrn_ingest, jrn_fresh, jrn_whole, jrn_slice, resume_by, late_run, iptv_flag_stall, jrn_zap, stall_ev, link_mark, uplink_trouble } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let log = [], evs = [], snoop_off = false, ap = [];
const CFG = { interval: 10, iptv: { dhcp: true, dec_labels: {}, channels: {}, min_kbps: 500, stall_after: 2, idle_after: 60,
	off_after: 15, dip_pct: 40, svc_kbps: 3000, igmp: false, vlan: null, sample_interval: 1 } };
iptv_init({
	cfg: CFG,
	emit: (lvl, area, src, type, d, ts) => { push(log, type); push(evs, { ts: ts ?? time(), lvl, area, src, type, d: d ?? {} }); },
	recent_level: () => 'ok', events: () => evs, save_events: () => null, querier_none: () => false, querier_query: () => null, querier_router: () => false, querier_off: () => snoop_off, ap_skips: (p) => index(ap, p) >= 0
});

const MAC = 'aa:bb:cc:dd:ee:01', T0 = 1700000000, LEASE = 3600;
function ack(t) { dhcp_seen({ t, type: 5, mac: MAC, ip: '10.0.0.5', lease: LEASE }, 'vlan'); }
function offer(t) { dhcp_seen({ t, type: 2, mac: MAC }, 'vlan'); }

/* first lease */
offer(T0); ack(T0 + 1);
eq('first lease logged', log, [ 'dhcp_lease' ]);

/* the decoder lets the lease run out and asks anew, on the hour: no restart */
for (let i = 1; i <= 3; i++) { offer(T0 + 1 + i * LEASE); ack(T0 + 2 + i * LEASE); }
eq('hourly DISCOVER at the lease end is a renewal, not dhcp_new', log, [ 'dhcp_lease' ]);
eq('counted as renewals', dhl.mac[MAC].renew, 3);
ok('no boot proof for it', dhl.mac[MAC].boot_t == T0);

/* a real restart in the middle of the lease */
let t = T0 + 2 + 3 * LEASE + 1200;
offer(t); ack(t + 1);
eq('a DISCOVER off the schedule is a start', log, [ 'dhcp_lease', 'dhcp_new' ]);
ok('with boot proof', dhl.mac[MAC].boot_t >= t && dhl.mac[MAC].boot_t <= t + 1);

/* ---- the decoders' nightly data fetch (~04:27): 1.5-2.4 Mbit/s with pauses */
function feed(seq) {
	let w0 = time() - 2000;
	for (let i = 0; i < length(seq); i++)
		iptv_update(seq[i], i + 1, w0 + i + 1, i, w0 + i);
}
let night = [];
for (let r = 0; r < 4; r++) {
	for (let i = 0; i < 25; i++) push(night, 1500 + (i % 5) * 200);
	for (let i = 0; i < 8; i++) push(night, 10);
}
log = [];
feed(night);
eq('data fetch: no freeze, logged as one start', filter(log, (x) => x != 'stream_dip'), [ 'stream_start' ]);
ok('data fetch: no dip warning', index(log, 'stream_dip') < 0);
ok('data fetch: never "stalled"', iptv.state != 'stalled');

/* a TV channel (11 Mbit/s) that stops is still a freeze */
iptv.state = 'idle'; iptv.svc_until = 0; iptv.svc_end = null;
let tv = [];
for (let i = 0; i < 40; i++) push(tv, 11400);
for (let i = 0; i < 8; i++) push(tv, 10);
for (let i = 0; i < 10; i++) push(tv, 11400);
log = [];
feed(tv);
eq('TV channel: freeze logged', log, [ 'stream_start', 'stream_stall', 'stream_resume' ]);

/* ---- the channel in events and the CSV (chn_now calls chn_current) */
igmp.groups = [ '239.1.1.1' ];
CFG.iptv.channels = { '239.1.1.1': 'Test TV' };
eq('the only joined group is the channel', chn_now(), 'Test TV (239.1.1.1)');
igmp.groups = [];
eq('nobody watches: no channel', chn_now(), null);


/* ---- channel changes (real export 26.11: zapping TVN -> CANAL+ -> ... -> FightBox) */
const A = '239.9.0.1', B = '239.9.0.2', S = '224.9.9.9', X = '239.9.0.3';
CFG.iptv.channels = { [A]: 'Food', [B]: 'HBO' };
CFG.iptv.igmp = true;

function reset() {
	iptv.state = 'idle'; iptv.svc_until = 0; iptv.svc_end = null; iptv.svc_t1 = null; iptv.svc_q = false;
	iptv.watch = null; iptv.zap = false; iptv.stall_zap = false; iptv.typ = null; iptv.sess_named = false; iptv.sess_av = false;
	iptv.svc = false; iptv.held = false; iptv.pend = false; iptv.low_m = iptv.low_w = null; iptv.dip = false;
	igmp.hist = []; igmp.groups = [ A, S ]; igmp.joined = { [A]: 0, [S]: 0 }; igmp.seen = true;
	tsq.flow = null; tsq.proc = null;
	mem.hosts = null; mem.ts = null; mem.rep = {};
	log = []; evs = [];
}
/* steps: [ kbps, fn(i, w) ] - fn changes IGMP / what flows before the step */
function run(steps) {
	let w0 = time() - 4000;
	for (let i = 0; i < length(steps); i++) {
		let w = w0 + i + 1;
		if (steps[i][1]) steps[i][1](i, w);
		iptv_update(steps[i][0], i + 1, w, i, w - 1);
	}
}
function flows(g, kbps) { tsq.flow = { ts: time(), groups: g ? [ { grp: g, kbps, idle: 0 } ] : [] }; }
function zap_to(to, from) {
	return (i, w) => {
		push(igmp.hist, { ts: w, before: igmp.groups, after: sort([ to, S ]) });
		igmp.groups = sort([ to, S ]); igmp.joined[to] = w; delete igmp.joined[from];
		flows(null);
	};
}

/* a channel change with 3 s of no data: no freeze at all */
reset();
let st = [];
for (let i = 0; i < 20; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
push(st, [ 10, zap_to(B, A) ]);
for (let i = 0; i < 2; i++) push(st, [ 10 ]);
for (let i = 0; i < 10; i++) push(st, [ 8000, i == 0 ? () => flows(B, 8000) : null ]);
run(st);
eq('zap: no stall, no resume', log, [ 'stream_start' ]);
eq('zap: still playing', iptv.state, 'playing');
eq('zap: the channel watched is the new one', iptv.watch, B);
eq('zap: the start names the channel', evs[0].d.ch, 'Food (' + A + ')');

/* the new channel does not start within ZAP_MAX: a stall, yellow, of the old channel */
reset();
st = [];
for (let i = 0; i < 20; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
push(st, [ 10, zap_to(X, A) ]);
for (let i = 0; i < ZAP_MAX + 3; i++) push(st, [ 10 ]);
for (let i = 0; i < 5; i++) push(st, [ 8000, i == 0 ? () => flows(X, 8000) : null ]);
run(st);
eq('slow zap: stall and resume', log, [ 'stream_start', 'stream_stall', 'stream_resume' ]);
let stall = filter(evs, (e) => e.type == 'stream_stall')[0];
eq('slow zap: a warning, not an error', stall?.lvl, 'warn');
ok('slow zap: marked as such', stall?.d.zap == 1);
eq('slow zap: the channel that stopped', stall?.d.grp, A);

/* the same stop without a channel change: an error, as before */
reset();
st = [];
for (let i = 0; i < 20; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
for (let i = 0; i < 8; i++) push(st, [ 10, i == 0 ? () => flows(null) : null ]);
for (let i = 0; i < 5; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
run(st);
eq('freeze: stall and resume', log, [ 'stream_start', 'stream_stall', 'stream_resume' ]);
eq('freeze: an error', filter(evs, (e) => e.type == 'stream_stall')[0]?.lvl, 'err');
eq('freeze: named after the channel that stopped', filter(evs, (e) => e.type == 'stream_stall')[0]?.d.ch, 'Food (' + A + ')');

/* a named channel is no data fetch, also at a low bitrate (ramp-up, SD) */
reset();
iptv.state = 'playing'; iptv.sess_avg = 2000; iptv.watch = X; iptv.sess_named = true;
ok('named stream: not a data fetch', !svc_stream());
iptv.sess_named = false;
ok('unnamed low stream: a data fetch', svc_stream());

/* the fetch's entry has its own length when a channel starts right after it */
reset();
igmp.groups = [ S ]; igmp.joined = { [S]: 0 };
let night2 = [];
for (let r = 0; r < 2; r++) {
	for (let i = 0; i < 25; i++) push(night2, [ 1500 + (i % 5) * 200 ]);
	for (let i = 0; i < 20; i++) push(night2, [ 10, i == 0 ? (i2, w) => { igmp.hist = []; igmp.groups = []; } : null ]);
}
push(night2, [ 9000, (i, w) => { igmp.groups = [ A, S ]; igmp.joined[A] = w; flows(A, 9000); } ]);
run(night2);
let off = filter(evs, (e) => e.type == 'stream_off');
eq('fetch, then a channel: one fetch entry and the start', map(filter(evs, (e) => e.type != 'stream_dip'), (e) => e.type), [ 'stream_start', 'stream_off', 'stream_start' ]);
ok('fetch entry: its length, not 1 s', off[0]?.d.dur >= 60);

/* the minimum counts only seconds the stream played */
reset();
iptv.state = 'idle'; iptv.low_m = null; iptv.tmin = null;
let a = { min: null };
min_note(a, 14);
eq('idle seconds are no minimum', a.min, null);
iptv.state = 'playing';
min_note(a, 3000);
eq('playing seconds are', a.min, 3000);
iptv.low_m = 5; min_note(a, 9);
eq('a stop not decided yet waits', a.min, 3000);

/* a name learned after the event (SDT 1-3 s after the switch) goes into it */
reset();
evs = [ { ts: time(), area: 'iptv', type: 'stream_resume', d: { grp: X, ch: X } } ];
chn_learn([ { grp: X, svc: { name: 'TVP Sport HD', sid: 1 } } ]);
eq('the event gets the name', evs[0].d.ch, 'TVP Sport HD (' + X + ')');

/* ---- what a group carries decides, not its address or bitrate (any operator) */
const U = '239.77.0.36', G = '224.77.2.2';
function flows2(list) { tsq.flow = { ts: time(), groups: map(list, (x) => ({ grp: x[0], kbps: x[1], idle: 0 })) }; }

/* the helper's PMT: video / none; not MPEG-TS at all */
chn.db = {};
chn_kinds({ groups: [ { grp: A, av: 'video' }, { grp: U, av: 'none' } ], nonts: [ { grp: G, idle: 1 } ] });
eq('PMT with video: a channel', chn.db[A]?.kind, 'tv');
eq('PMT without video or audio: data', chn.db[U]?.kind, 'data');
eq('not MPEG-TS: data', chn.db[G]?.kind, 'data');

/* a nightly update at TV bitrate (4 Mbit/s, unnamed), pausing on and off:
 * no start, no freeze, one fetch entry at the end */
reset();
igmp.groups = [ U, S ]; igmp.joined = { [U]: time() - 4000, [S]: 0 };
st = [];
for (let r = 0; r < 3; r++) {
	for (let i = 0; i < 20; i++) push(st, [ 4000, i == 0 ? () => flows(U, 4000) : null ]);
	for (let i = 0; i < 6; i++) push(st, [ 10, i == 0 ? () => flows(null) : null ]);
}
for (let i = 0; i < 40; i++) push(st, [ 10, i == 0 ? () => { igmp.groups = [ S ]; } : null ]);
run(st);
ok('data group at TV bitrate: no freeze', index(log, 'stream_stall') < 0 && index(log, 'stream_resume') < 0);
ok('data group: not logged as a channel start', index(log, 'stream_start') < 0);
ok('data group: no dip', index(log, 'stream_dip') < 0);

/* the kind learned only after the start: the start is marked as a fetch */
reset();
delete chn.db[U];
igmp.groups = [ U, S ]; igmp.joined = { [U]: time() - 4000, [S]: 0 };
st = [];
for (let i = 0; i < 5; i++) push(st, [ 4000, i == 0 ? () => flows(U, 4000) : null ]);
push(st, [ 4000, () => chn_kinds({ groups: [ { grp: U, av: 'none' } ] }) ]);
for (let i = 0; i < 6; i++) push(st, [ 10, i == 0 ? () => flows(null) : null ]);
run(st);
eq('late kind: only the start', log, [ 'stream_start' ]);
eq('late kind: the start marked as a data fetch', evs[0]?.d.svc, 1);

/* a channel stops while the guide keeps flowing (0.8 Mbit/s, above
 * min_kbps): a freeze of the channel, not hidden by the guide, and no
 * "resume" on the guide */
reset();
chn_kinds({ groups: [ { grp: A, av: 'video' } ], nonts: [ { grp: G, idle: 1 } ] });
igmp.groups = [ A, G ]; igmp.joined = { [A]: 0, [G]: 0 };
st = [];
for (let i = 0; i < 20; i++) push(st, [ 10800, i == 0 ? () => flows2([ [ A, 10000 ], [ G, 800 ] ]) : null ]);
for (let i = 0; i < 8; i++) push(st, [ 800, i == 0 ? () => flows2([ [ G, 800 ] ]) : null ]);
for (let i = 0; i < 5; i++) push(st, [ 10800, i == 0 ? () => flows2([ [ A, 10000 ], [ G, 800 ] ]) : null ]);
run(st);
eq('channel stops beside the guide: freeze, then back', log, [ 'stream_start', 'stream_stall', 'stream_resume' ]);
eq('the guide is not the channel', chn_current(), A);

/* ---- the decoder switched off while the bridge still lists its channel
 * (real export 30.11 15:20: the operator is the querier, the group stayed in
 * the bridge's table): the decoder's own leave decides. Was: err
 * stream_stall, stream_resume "channel change" on the guide, stream_off and
 * a stream_start of the guide - four entries for one switch-off */
const DMAC = 'aa:bb:cc:dd:ee:02';
function leaves(g) {
	return (i, w) => {
		flows(null);
		mem.hosts = { [DMAC]: { groups: { [S]: w - 60, [g]: w - 30 }, last: w, leave: w, leave_grp: g } };
		mem.ts = time();
	};
}
reset();
chn.db = {};
chn_kinds({ groups: [ { grp: A, av: 'video' } ] });
st = [];
for (let i = 0; i < 20; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
push(st, [ 10, leaves(A) ]);
for (let i = 0; i < 13; i++) push(st, [ 10 ]);
for (let i = 0; i < 30; i++) push(st, [ 947, i == 0 ? () => flows(S, 947) : null ]);
run(st);
eq('switch-off with the group still listed: one stream_off, nothing else', log, [ 'stream_start', 'stream_off' ]);
eq('switch-off: info, not an error', filter(evs, (e) => e.type == 'stream_off')[0]?.lvl, 'info');
ok('switch-off: the guide after it is no new stream', iptv.svc_q);

/* the guide comes back already while the switch-off is being decided */
reset();
st = [];
for (let i = 0; i < 20; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
push(st, [ 10, leaves(A) ]);
for (let i = 0; i < 3; i++) push(st, [ 10 ]);
for (let i = 0; i < 30; i++) push(st, [ 947, i == 0 ? () => flows(S, 947) : null ]);
run(st);
eq('guide right after the leave: one stream_off', log, [ 'stream_start', 'stream_off' ]);

/* a leave of the channel and the same channel back (the decoder retrying):
 * still a freeze */
reset();
st = [];
for (let i = 0; i < 20; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
push(st, [ 10, leaves(A) ]);
push(st, [ 10, (i, w) => { mem.hosts[DMAC].groups[A] = w; mem.ts = time(); } ]);
for (let i = 0; i < 6; i++) push(st, [ 10 ]);
for (let i = 0; i < 5; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
run(st);
eq('leave and the same channel joined again: a freeze', log, [ 'stream_start', 'stream_stall', 'stream_resume' ]);

/* a leave long before the stop (an earlier zap) says nothing about it */
reset();
st = [];
for (let i = 0; i < 20; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : (i == 5 ? (i2, w) => {
	mem.hosts = { [DMAC]: { groups: { [S]: w - 60 }, last: w, leave: w, leave_grp: A } }; mem.ts = time(); } : null) ]);
for (let i = 0; i < 8; i++) push(st, [ 10, i == 0 ? () => { flows(null); mem.ts = time(); } : null ]);
for (let i = 0; i < 5; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
run(st);
eq('old leave: the stop is still a freeze', log, [ 'stream_start', 'stream_stall', 'stream_resume' ]);


/* ---- a freeze, then the viewer switches away from the frozen channel
 * (real export 2.12 16:57: TVN HD stopped 26 s, back on Polsat HD) */
reset();
st = [];
for (let i = 0; i < 20; i++) push(st, [ 10000, i == 0 ? () => flows(A, 10000) : null ]);
for (let i = 0; i < 10; i++) push(st, [ 10, i == 0 ? () => flows(null) : null ]);
push(st, [ 10, zap_to(B, A) ]);
for (let i = 0; i < 5; i++) push(st, [ 8000, i == 0 ? () => flows(B, 8000) : null ]);
run(st);
let res = filter(evs, (e) => e.type == 'stream_resume')[0];
eq('switched away: freeze and resume', log, [ 'stream_start', 'stream_stall', 'stream_resume' ]);
eq('switched away: the resume is about the channel that stopped', res?.d.grp, A);
eq('switched away: and says where it came back', res?.d.to_grp, B);

/* ---- a stream already playing when the collector starts: no join seen yet,
 * the helper not read - the start had the list of all joined groups */
reset();
igmp.joined = {};
igmp.groups = [ S, A ];
st = [];
for (let i = 0; i < 6; i++) push(st, [ 10000, i == 3 ? () => flows(A, 10000) : null ]);
run(st);
eq('start at monitor start: one start', log, [ 'stream_start' ]);
eq('start at monitor start: its channel filled in once known', evs[0].d.grp, A);

/* ---- a stream that played for hours is not "unwatched" (counters blind) */
reset();
iptv.state = 'playing'; iptv.since = time() - 3 * 3600;
iptv.fw_seen = false; iptv.fw_n = 5; iptv.fw_up = 1000; iptv.fw_dn = 0;
CFG.iptv.vlan = 100;
ok('long stream: not unwatched', !unwatched());
iptv.since = time() - 60;
ok('a minute of a stream that reached no port: unwatched', unwatched());
CFG.iptv.vlan = null;

/* ---- answers to the operator's queries (tsmon -Q "ans") */
let ansq = (miss, extra) => ({ gen: 1, gen_age: 1, src: '192.0.2.1', ver: 2, max_resp: 100,
	ans: { ok: 3, late: 0, miss, other: 0, lat_ms: 900, lat_max_ms: 1200, miss_grp: '239.1.1.1', miss_age: 4, ...(extra ?? {}) } });
CFG.querier = { mode: 'backup' };
log = [];
igmpq_ingest(ansq(0), time(), 4242);
eq('first read: a baseline, nothing logged', log, []);
igmp.groups = [ '239.1.1.1' ];
CFG.iptv.igmp_query = true;
flows('239.1.1.1', 11000);
igmpq_ingest(ansq(1), time(), 4242);
eq('a new miss: not logged before the ISP\'s membership time passed', log, []);
/* the channel went on far longer than the ISP keeps it without a report:
 * the report got there unseen (real case: no freeze after the warning) */
igmpq_ingest(ansq(1), time() + 400, 4242);
eq('the channel outlived it: no event', log, []);
eq('counted apart, not as a miss', [ igmpq_out()?.ans?.miss, igmpq_out()?.ans?.unseen ], [ 0, 1 ]);
/* the next miss, and the channel stops (still wanted here): the event */
igmpq_ingest(ansq(2), time(), 4242);
flows(null);
igmpq_ingest(ansq(2), time() + 400, 4242);
eq('a miss and the channel stopped: logged', log, [ 'igmp_noanswer' ]);
eq('with its group', evs[length(evs) - 1].d.grp, '239.1.1.1');
ok('dated when the answer was due', evs[length(evs) - 1].ts <= time() - 3);
eq('a real miss stays one', igmpq_out()?.ans?.miss, 1);
/* the viewer left the channel meanwhile: nothing can be told */
igmpq_ingest(ansq(3), time(), 4242);
igmp.groups = [];
igmpq_ingest(ansq(3), time() + 400, 4242);
eq('left by the viewer: no event', length(log), 1);
igmp.groups = [ A, S ];
CFG.iptv.igmp_query = false;
igmpq_ingest(ansq(3), time(), 4242);
eq('the same count again: nothing new', length(log), 1);
igmpq_ingest(ansq(1), time(), 4343);
eq('a new helper starts a new baseline', length(log), 1);
CFG.querier = { mode: 'router' };
igmpq_ingest(ansq(5), time(), 4343);
eq('mode router: the ISP queries are dropped on purpose, no event', length(log), 1);
ok('the counters are still kept', igq.ans.miss == 5);

/* waiting to be judged: not "none" yet; left by the viewer meanwhile: never */
CFG.querier = { mode: 'backup' };
CFG.iptv.igmp_query = true;
igmp.groups = [ '239.1.1.1' ];
igmpq_ingest(ansq(2), time(), 4444);
igmpq_ingest(ansq(3), time(), 4444);
eq('a miss still being checked is not shown as one', [ igmpq_out().ans.miss, igmpq_out().ans.pend ], [ 0, 1 ]);
flows('239.1.1.9', 11000);
igmp.groups = [ '239.1.1.9' ];
log = [];
igmpq_ingest(ansq(3), time() + 400, 4444);
eq('the channel was changed meanwhile: not a miss', [ igmpq_out().ans.miss, igmpq_out().ans.pend, log ], [ 0, 0, [] ]);
/* IGMP snooping off (an access point): the reports pass in the switch chip */
snoop_off = true;
igmpq_ingest(ansq(7), time(), 4444);
igmpq_ingest(ansq(7), time() + 400, 4444);
eq('snooping off: nothing judged, nothing logged', [ igmpq_out().ans_judged, igmpq_out().ans_blind, igmpq_out().ans.miss, log ], [ false, 'snooping', 0, [] ]);
/* an access point: the main router answers the operator */
ap = [ 'wan', 'igmpq' ];
eq('access point: not judged, and that is the reason shown', [ igmpq_out().ans_judged, igmpq_out().ans_blind ], [ false, 'ap' ]);
snoop_off = false;
igmpq_ingest(ansq(8), time(), 4444);
igmpq_ingest(ansq(8), time() + 400, 4444);
eq('access point, snooping on: nothing judged, nothing logged', [ igmpq_out().ans_blind, igmpq_out().ans.miss, log ], [ 'ap', 0, [] ]);
CFG.querier = { mode: 'router' };
eq('queries dropped here on purpose: said first', igmpq_out().ans_blind, 'router');
CFG.querier = { mode: 'backup' };
/* unlocked by the user (ap_keep igmpq): judged, unless snooping is off */
ap = [ 'wan' ];
snoop_off = true;
eq('kept on an access point: snooping off still blinds it', igmpq_out().ans_blind, 'snooping');
snoop_off = false;
eq('kept on an access point: judged', [ igmpq_out().ans_judged, igmpq_out().ans_blind ], [ true, null ]);
ap = [];
igmpq_ingest(ansq(8), time(), 4444);
eq('on again: the misses of that time do not come back', [ igmpq_out().ans_judged, igmpq_out().ans.miss, igmpq_out().ans.pend ], [ true, 0, 0 ]);
CFG.iptv.igmp_query = false;
igmp.groups = [ A, S ];
CFG.querier = null;

/* ---- two decoders on the same channel: one port loses it (report
 * suppression) while the uplink and the other port keep it. The VLAN-wide
 * state stays "playing", so it needs an event of its own */
const P1 = 'p1', P2 = 'p2', CH = '239.55.0.1', CH2 = '239.55.0.2', D1 = 'aa:bb:cc:dd:ee:11', D2 = 'aa:bb:cc:dd:ee:12';
function mdb(list) { vl.mdb = map(list, (x) => ({ port: x[0], grp: x[1], ...(x[2] != null ? { timer: x[2] } : {}) })); }
function ports_reset() {
	reset();
	CFG.iptv.vlan = 999; CFG.iptv.svc_kbps = 3000;
	vl.upstream = 'up0'; vl.bridge = 'brt'; vl.ports = [ 'up0', P1, P2 ]; vl.error = null;
	chn.db = {}; chn_kinds({ groups: [ { grp: CH, av: 'video' }, { grp: CH2, av: 'video' } ] });
	pw.prev = null; pw.first = {}; pw.cand = {}; pw.tm = {}; vl.held = {}; vl.held_since = null;
	pw.router = () => false; pw.tx = () => null;
	dec.list = { [D1]: { port: P1 }, [D2]: { port: P2 } };
	mem.hosts = {}; mem.ts = time();
	igmp.groups = [ CH ];
}
function pstep(t, list, flowing) {
	mdb(list);
	flows(flowing === false ? null : CH, 11000);
	mem.ts = time();
	port_watch(t);
}
let PT = time() - 100;
const BOTH = [ [ P1, CH ], [ P2, CH ] ], ONLY1 = [ [ P1, CH ] ];

ports_reset();
pstep(PT, BOTH);
for (let i = 1; i <= 9; i++) pstep(PT + i, ONLY1);
eq('two decoders: nothing before it lasted', log, []);
for (let i = 10; i <= 15; i++) pstep(PT + i, ONLY1);
eq('two decoders: one event for the port that lost the channel', log, [ 'port_stall' ]);
eq('two decoders: the port', evs[0]?.d.port, P2);
eq('two decoders: who still gets it', evs[0]?.d.others, [ P1 ]);
eq('two decoders: dated to when it went', evs[0]?.ts, PT + 1);
pstep(PT + 75, BOTH);
eq('two decoders: and its end', log, [ 'port_stall', 'port_resume' ]);
eq('two decoders: how long', evs[1]?.d.dur, 74);

/* switched off / zapped away: the decoder's own leave */
ports_reset();
pstep(PT, BOTH);
mem.hosts = { [D2]: { groups: {}, leave: PT, leave_grp: CH } };
for (let i = 1; i <= 30; i++) pstep(PT + i, ONLY1);
eq('decoder left the channel: no port event', log, []);

/* a leave from the decoder on the OTHER port explains nothing */
ports_reset();
pstep(PT, BOTH);
mem.hosts = { [D1]: { groups: { [CH]: PT + 5 }, leave: PT, leave_grp: CH } };
for (let i = 1; i <= 15; i++) pstep(PT + i, ONLY1);
eq('leave from another port: still a port stall', log, [ 'port_stall' ]);

/* zap with the leave not seen: another channel appears on the port */
ports_reset();
pstep(PT, BOTH);
pstep(PT + 1, [ [ P1, CH ], [ P2, CH ], [ P2, CH2 ] ]);
for (let i = 3; i <= 30; i++) pstep(PT + i, [ [ P1, CH ], [ P2, CH2 ] ]);
eq('zap on the port: no port event', log, []);

/* the operator stopped the channel: not this router's doing */
ports_reset();
pstep(PT, BOTH);
for (let i = 1; i <= 30; i++) pstep(PT + i, ONLY1, false);
eq('channel gone on the uplink: no port event', log, []);

/* nobody else keeps it: the ordinary switch-off / freeze logic decides */
ports_reset();
pstep(PT, BOTH);
for (let i = 1; i <= 30; i++) pstep(PT + i, []);
eq('gone from all ports: no port event', log, []);

/* a service group */
ports_reset();
chn_kinds({ groups: [ { grp: CH, av: 'none' } ] });
pstep(PT, BOTH);
for (let i = 1; i <= 30; i++) pstep(PT + i, ONLY1);
eq('data group: no port event', log, []);

/* without the decoders' leaves a switch-off looks the same: nothing is said */
ports_reset();
mdb(BOTH); port_watch(PT);
for (let i = 1; i <= 30; i++) { mdb(ONLY1); flows(CH, 11000); mem.hosts = null; port_watch(PT + i); }
eq('no membership data: no port event', log, []);
CFG.iptv.vlan = null;

/* without the decoders' leaves (no tsmon -M): the bridge's own timer of the
 * entry. Ran out (counted down, no report refreshed it): no leave - the
 * router dropped the channel on the port (real log: router A did not report
 * the second decoder's port at all) */
ports_reset();
for (let i = 0; i <= 40; i++) {
	mdb([ [ P1, CH, 200 ], [ P2, CH, 41 - i ] ]); flows(CH, 11000); mem.hosts = null; port_watch(PT + i);
}
for (let i = 41; i <= 60; i++) { mdb([ [ P1, CH, 200 ] ]); flows(CH, 11000); mem.hosts = null; port_watch(PT + i); }
eq('entry ran out, no leaves known: the port event', log, [ 'port_stall' ]);
eq('entry ran out: said so', evs[0]?.d.expired, 1);
eq('entry ran out: dated to when it went', evs[0]?.ts, PT + 41);

/* a leave: the bridge cuts the timer at once, then drops the entry */
ports_reset();
for (let i = 0; i <= 5; i++) { mdb([ [ P1, CH, 200 ], [ P2, CH, 200 - i ] ]); flows(CH, 11000); mem.hosts = null; port_watch(PT + i); }
mdb([ [ P1, CH, 200 ], [ P2, CH, 2 ] ]); flows(CH, 11000); port_watch(PT + 6);
for (let i = 7; i <= 40; i++) { mdb([ [ P1, CH, 200 ] ]); flows(CH, 11000); mem.hosts = null; port_watch(PT + i); }
eq('leave seen in the timer (decoder switched off): no port event', log, []);

/* gone with a high timer (fast leave): a leave too */
ports_reset();
for (let i = 0; i <= 5; i++) { mdb([ [ P1, CH, 200 ], [ P2, CH, 150 ] ]); flows(CH, 11000); mem.hosts = null; port_watch(PT + i); }
for (let i = 6; i <= 40; i++) { mdb([ [ P1, CH, 200 ] ]); flows(CH, 11000); mem.hosts = null; port_watch(PT + i); }
eq('gone long before its time: a leave, no port event', log, []);

/* the decoder on that port is gone (power cut, no leave): its switch-off */
ports_reset();
dec.list[D2].present = false;
for (let i = 0; i <= 40; i++) { mdb([ [ P1, CH, 200 ], [ P2, CH, 41 - i ] ]); flows(CH, 11000); mem.hosts = null; port_watch(PT + i); }
for (let i = 41; i <= 60; i++) { mdb([ [ P1, CH, 200 ] ]); flows(CH, 11000); mem.hosts = null; port_watch(PT + i); }
eq('decoder on the port gone: no port event', log, []);

/* a permanent multicast router port (mcast_router 2, "always feed TV"):
 * its entry may run out, the channel still goes there - real log: "the
 * router stopped passing the channel to lan2" while lan2 sent 11 Mbit/s */
ports_reset();
pw.router = (p) => p == P2;
pstep(PT, BOTH);
for (let i = 1; i <= 30; i++) pstep(PT + i, ONLY1);
eq('router port: no port event', log, []);

/* the port's own transmit counter carried the channel all along */
ports_reset();
let txb = 0, txm = 0;
pw.tx = (p) => (p == P2) ? { b: txb, m: txm } : null;
pstep(PT, BOTH);
for (let i = 1; i <= 30; i++) { txb += 11000 * 1000 / 8; txm += 1; pstep(PT + i, ONLY1); }
eq('port kept sending the channel: no port event', log, []);

/* ...but a port that went quiet: the event */
ports_reset();
txb = 0; txm = 0;
pw.tx = (p) => (p == P2) ? { b: txb, m: txm } : null;
pstep(PT, BOTH);
for (let i = 1; i <= 30; i++) { txb += 200 * 1000 / 8; txm += 1; pstep(PT + i, ONLY1); }
eq('port went quiet (only other traffic): the port event', log, [ 'port_stall' ]);

/* the stop of a stream: did a home port still have the channel? */
ports_reset();
for (let i = 0; i <= 300; i++) { mdb(i < 200 ? ONLY1 : []); flows(CH, 11000); port_watch(PT - 300 + i); }
eq('no home entry for 101 s before the stop: said', home_held(CH, PT), 101);
eq('held up to the stop: nothing', home_held(CH, PT - 101), null);
ports_reset();
for (let i = 0; i <= 30; i++) { mdb([]); port_watch(PT - 30 + i); }
eq('watched too short to tell: nothing', home_held(CH, PT), null);
CFG.peer = { role: 'send' };
ports_reset();
for (let i = 0; i <= 300; i++) { mdb([]); port_watch(PT - 300 + i); }
eq('a second router: nothing', home_held(CH, PT), null);
CFG.peer = null;

/* a service group the decoder joins on its own is no zap */
ports_reset();
const SG = '224.55.0.9';
pstep(PT, BOTH);
pstep(PT + 1, [ [ P1, CH ], [ P2, SG ] ]);
for (let i = 2; i <= 15; i++) pstep(PT + i, [ [ P1, CH ], [ P2, SG ] ]);
eq('service group joined beside it: still the port event', log, [ 'port_stall' ]);
CFG.iptv.vlan = null;

/* ---- report suppression is told by what happens, not by two ports on one
 * channel (no fault by itself): a foreign report on a second router's uplink
 * is an event (the main router gets it like every event) */
ports_reset();
sup.up = null; sup.last = {};
CFG.peer = { role: 'receive' };
sup_uplink([ { grp: CH, frep_age: 5 } ], PT);
eq('suppression: a report from the ISP side of the main router is no sign', log, []);
CFG.peer = { role: 'send' };
sup_uplink([ { grp: CH, frep_age: -1 } ], PT);
eq('suppression: no incoming report', log, []);
sup_uplink([ { grp: CH, frep_age: 5 } ], PT);
eq('suppression: a report on the second router uplink is logged', log, [ 'igmp_foreign' ]);
eq('suppression: with its channel and when it came', [ evs[0]?.d.grp, evs[0]?.ts, evs[0]?.lvl ], [ CH, PT - 5, 'info' ]);
sup_uplink([ { grp: CH, frep_age: 2 } ], PT + 60);
eq('suppression: not again for every report', length(log), 1);
/* the same report read again: its time comes out a second earlier */
sup_uplink([ { grp: CH, frep_age: 6 } ], PT);
eq('suppression: one report read twice is one', length(log), 1);
sup_uplink([ { grp: CH, frep_age: 2 } ], PT + 1900);
eq('suppression: again after half an hour', length(log), 2);
chn_kinds({ groups: [ { grp: CH2, av: 'none' } ] });
sup_uplink([ { grp: CH2, frep_age: 2 } ], PT + 1900);
eq('suppression: not for a data group', length(log), 2);
CFG.peer = null; CFG.iptv.vlan = null; sup.up = null; sup.last = {};

/* ---- "the operator stopped sending" only when the channel is gone on the uplink */
reset();
CFG.iptv.vlan = 999; vl.upstream = 'up0'; vl.error = null; CFG.peer = null;
let UT = time() - 10;
tsq.flow = { ts: time(), groups: [ { grp: CH, kbps: 11000, idle: 0 } ] };
eq('uplink: the channel still arrives', uplink_state(CH, UT), 'flowing');
tsq.flow = { ts: time(), groups: [ { grp: CH, kbps: 0, idle: 9 } ] };
eq('uplink: the channel is idle', uplink_state(CH, UT), 'gone');
tsq.flow = { ts: time(), groups: [] };
eq('uplink: the channel is not there', uplink_state(CH, UT), 'gone');
tsq.flow = { ts: UT - 5, groups: [ { grp: CH, kbps: 11000, idle: 0 } ] };
eq('uplink: helper data from before the freeze, the counter decides', uplink_state(CH, UT), 'gone');
tsq.flow = null; vl.error = 'bridge_failed';
eq('uplink: nothing measured', uplink_state(CH, UT), 'unknown');
vl.error = null; vl.cnt_up = false;
eq('uplink: measured on another port than the uplink', uplink_state(CH, UT), 'unknown');
vl.cnt_up = true; vl.upstream = null;
eq('uplink: port towards the ISP not known', uplink_state(CH, UT), 'unknown');
vl.upstream = 'up0'; CFG.peer = { role: 'send' };
eq('uplink: a second router cannot tell', uplink_state(CH, UT), 'unknown');
CFG.peer = null; CFG.iptv.vlan = null; CFG.iptv.direction = 'tx';
eq('uplink: an outgoing device cannot tell', uplink_state(CH, UT), 'unknown');
CFG.iptv.direction = 'rx';
eq('uplink: an incoming device without the helper', uplink_state(CH, UT), 'gone');

/* ---- bursts on the service groups with no channel flowing (decoder off):
 * no stream, no freeze - they were a stall/resume loop with the list of
 * groups as the channel */
reset();
chn.db = {}; chn_kinds({ groups: [ { grp: A, av: 'video' } ] });
igmp.groups = sort([ S, X, U ]); igmp.joined = {}; iptv.unid = false;
st = [];
for (let n = 0; n < 8; n++)
	for (let i = 0; i < 16; i++)
		push(st, [ i < 5 ? 4500 : 20, () => flows(null) ]);
run(st);
eq('service bursts: nothing logged', log, []);
eq('service bursts: idle in between', iptv.state, 'idle');

/* a channel that shows up a few seconds into such traffic is logged, and its
 * freeze is still a freeze */
reset();
igmp.groups = sort([ S, X, U ]); igmp.joined = {}; iptv.unid = false;
st = [];
for (let i = 0; i < 3; i++) push(st, [ 4500, () => flows(null) ]);
for (let i = 0; i < 40; i++) push(st, [ 10000, () => { igmp.groups = sort([ S, X, U, A ]); flows(A, 10000); } ]);
run(st);
eq('channel after service traffic: its start', log, [ 'stream_start' ]);
eq('channel after service traffic: named by its group', evs[0]?.d.grp, A);
st = [];
for (let i = 0; i < 30; i++) push(st, [ 10, () => flows(null) ]);
run(st);
ok('channel after service traffic: its freeze is reported', index(log, 'stream_stall') >= 0);
eq('channel after service traffic: with its group', filter(evs, (e) => e.type == 'stream_stall')[0]?.d.grp, A);

/* ---- false freezes on the main router (real log): stalls whose channel was
 * the list of groups, in a stall/resume loop every ~10 s after a decoder was
 * switched off */

/* bursts while service groups joined after the start are listed (the newest
 * join was taken for the channel) */
reset();
let JW = time() - 4000;
igmp.groups = sort([ S, X, U ]); igmp.joined = { [S]: JW - 100, [X]: JW - 50, [U]: JW - 10 }; iptv.unid = false;
st = [];
for (let n = 0; n < 8; n++)
	for (let i = 0; i < 16; i++)
		push(st, [ i < 5 ? 4500 : 20, () => flows(null) ]);
run(st);
eq('service bursts, groups joined later: nothing logged', log, []);

/* the decoder switched off, its guide flows on (data, 0.8 Mbit/s) and the
 * helper is read every 10 s: no freeze, no resume, ever */
reset();
chn.db = {}; chn_kinds({ groups: [ { grp: A, av: 'video' } ], nonts: [ { grp: G, idle: 1 } ] });
igmp.groups = [ A, G ]; igmp.joined = { [A]: 0, [G]: 0 };
st = [];
for (let i = 0; i < 20; i++) push(st, [ 10800, i == 0 ? () => flows2([ [ A, 10000 ], [ G, 800 ] ]) : null ]);
push(st, [ 800, (i, w) => { flows2([ [ G, 800 ] ]); mem.hosts = { [DMAC]: { groups: { [G]: w - 60, [A]: w - 30 }, last: w, leave: w, leave_grp: A } };
	mem.ts = time(); igmp.groups = [ G ]; } ]);
for (let i = 0; i < 120; i++)
	push(st, [ (i % 10 < 7) ? 800 : 30, (i % 10 == 0) ? (i2, w) => { tsq.flow = { ts: time() - 2, groups: [ { grp: G, kbps: 800, idle: 0 } ] }; } : null ]);
run(st);
eq('decoder off, the guide flows on: one stream_off, no stall/resume loop', log, [ 'stream_start', 'stream_off' ]);

/* a freeze while the channel cannot be told: no list of groups as its name */
reset();
igmp.groups = sort([ S, X, U ]); igmp.joined = {};
iptv.state = 'playing'; iptv.watch = null; iptv.sess_av = true; iptv.since = time() - 600; iptv.avg = 9000;
st = [];
for (let i = 0; i < 8; i++) push(st, [ 10 ]);
run(st);
let stl = filter(evs, (e) => e.type == 'stream_stall')[0];
ok('unknown channel: the freeze is logged', stl != null);
eq('unknown channel: no channel name rather than the list of groups', [ stl?.d.ch, stl?.d.grp ], [ null, null ]);

/* ---- DSA port counters that do not see a hardware-forwarded stream */
reset();
dec.list = {};
chn.db = {}; chn_kinds({ groups: [ { grp: CH, av: 'video' } ] });
let io = (snoop, mdbl) => ({ state: 'playing', kbps: 11000, vlan: { upstream: 'up0', ports: [ 'up0', P1, P2 ] },
	bridge: { snooping: snoop, mdb: mdbl } });
let zero = { rx_bps: 0, tx_bps: 0 }, full = { rx_bps: 11200000, tx_bps: 11200000 };
blind.ports = {}; blind.dsa = () => true;
ok('dsa: one tick is no evidence', !port_blind(P2, true, zero, io('0', [])));
port_blind(P2, true, zero, io('0', []));
ok('dsa: snooping off, the stream must go out, counters say 0', port_blind(P2, true, zero, io('0', [])));
ok('dsa: stays while nothing plays', port_blind(P2, true, zero, { state: 'idle' }));
ok('dsa: counters that see the stream again', !port_blind(P2, true, full, io('0', [])));
blind.ports = {};
for (let i = 0; i < 5; i++) port_blind(P2, true, zero, io('1', [ { port: P1, grp: CH } ]));
ok('dsa: snooping on and no channel on the port: 0 is true', !blind.ports[P2].on);
for (let i = 0; i < 3; i++) port_blind(P1, true, zero, io('1', [ { port: P1, grp: CH } ]));
ok('dsa: a channel on the port and 0 in its counters', blind.ports[P1].on);
for (let i = 0; i < 3; i++) port_blind('up0', true, zero, io('1', []));
ok('dsa: the uplink carrying the stream with 0 rx', blind.ports.up0.on);
blind.ports = {}; blind.dsa = () => false;
for (let i = 0; i < 5; i++) port_blind(P2, true, zero, io('0', []));
ok('not a switch port: never', !blind.ports[P2].on);

/* the second router: snooping on, no channel listed for the decoder's port
 * (its reports pass the switch), but a decoder that is on is behind it */
blind.ports = {}; blind.dsa = () => true;
dec.list = { [D2]: { port: P2, present: true } };
for (let i = 0; i < 3; i++) port_blind(P2, true, zero, io('1', []));
ok('dsa: a decoder that is on behind the port and 0 in its counters', blind.ports[P2].on);
dec.list = { [D2]: { port: P2, present: false } };
blind.ports = {};
for (let i = 0; i < 5; i++) port_blind(P2, true, zero, io('1', []));
ok('dsa: the decoder is off: 0 can be true', !blind.ports[P2].on);
dec.list = {};

/* the switch chip's own counters (ethtool -S) where the driver has them */
let HW = { [P2]: { rx: 1000000, tx: 50000000 } };
hwp.ports = {}; hwp.sw = (d) => d != 'br0'; hwp.read = (d) => HW[d] ? { ...HW[d] } : null;
eq('hw counters: the first reading gives no rate', port_hw(P2), null);
HW[P2].tx += 14000000; HW[P2].rx += 120000;
hwp.ports[P2].m -= 10;
let hr = port_hw(P2);
ok('hw counters: the stream the chip forwards is seen (~11 Mbit/s out)', hr && hr.tx_bps > 10000000 && hr.tx_bps < 12000000);
eq('hw counters: none for a port without them', port_hw(P1), null);
ok('hw counters: not asked again at once', hwp.ports[P1].ok === false);
/* the reading is shared (portq): asked again before a new one is taken, the
 * same rate, not "no rate" and not a rate over 0 s */
let HWR = { rx: 5000, tx: 9000, m: 100.0 };
hwp.ports = {}; hwp.read = () => ({ ...HWR });
port_hw(P2);
HWR = { rx: 6000, tx: 9000 + 1250000, m: 110.0 };
let r1 = port_hw(P2);
eq('shared reading: rate over the readings\' own times', r1?.tx_bps, 1000000);
eq('the same reading asked again: the same rate', port_hw(P2), r1);
blind.dsa = () => false;

/* ---- "no IGMP report for it went to the ISP in X": X counts from when the
 * channel flowed, not from the helper's start days ago */
reset();
let RT = time();
igq.on = true; igq.ever = true; igq.since = RT - 6 * 86400; igq.expected = 125; igq.ivals = [];
tsq.flow = { ts: RT, groups: [] }; tsq.reps = {}; tsq.rep_ever = true;
tsq.first = {};
eq('no_rep: a channel never seen flowing: nothing claimed', stall_rep(CH, RT), {});
tsq.first = { [CH]: { from: RT - 60, last: RT } };
eq('no_rep: a channel that flows for a minute: nothing claimed', stall_rep(CH, RT), {});
let LIM = round(igmpq_limit(), 0);
tsq.first = { [CH]: { from: RT - 400, last: RT } };
eq('no_rep: stopped about when it would without reports: claimed', stall_rep(CH, RT), { rep_ago: 400, limit: LIM, no_rep: 1 });
/* the channel kept coming far longer than the ISP keeps one without a
 * report: the reports went out unseen (the switch passes them by itself) */
tsq.first = { [CH]: { from: RT - 900, last: RT } };
eq('no_rep: 15 min of a channel the ISP kept sending: nothing claimed', stall_rep(CH, RT), {});
tsq.first = { [CH]: { from: RT - 5 * 86400, last: RT } };
eq('no_rep: days: nothing claimed (was "5 d")', stall_rep(CH, RT), {});
tsq.reps = { [CH]: [ RT - 40 ] };
eq('no_rep: a report that was seen', stall_rep(CH, RT), { rep_ago: 40, limit: LIM });
tsq.reps = { [CH]: [ RT - 2 * 86400 ] };
eq('no_rep: the last report seen days ago in this session: nothing claimed', stall_rep(CH, RT), {});
tsq.first = { [CH]: { from: RT - 300, last: RT } };
eq('no_rep: a report from an earlier session does not count, this one had none', stall_rep(CH, RT), { rep_ago: 300, limit: LIM, no_rep: 1 });

/* ---- the IGMP journal: whose freeze it was (real case 20.12: TVN HD stopped,
 * the decoder behind the second router; was it a zap, the home side or the ISP?) */
const J = '239.9.1.1', K = '239.9.1.2';
let JT = time(), jp = 7000;
function jrn(list, joins) {
	tsq.jrn = []; tsq.jrn_gaps = [];
	jrn_ingest({ pid: ++jp, jrn: map(list, (e, i) => ({ s: i + 1, w: JT + e[0], k: e[1], grp: e[2] ?? '', h: e[3] ?? -1, ...(e[4] ? { mr: e[4] } : {}) })), joins: joins ?? [] });
}
tsq.reps = {}; tsq.rep_ever = true;
igq.on = false;
tsq.first = { [K]: { from: JT - 600, last: JT } };
const NO_REP = {};

jrn([ [ -100, 'G' ], [ -99, 'R', J ], [ -40, 'G' ], [ -39, 'R', J ] ]);
ok('journal: read', jrn_fresh());
tsq.flow = { ts: JT + 3, groups: [ { grp: K, kbps: 5000, idle: 0 } ] };
eq('ISP stopped one channel, reports went out, no leave: isp',
	stall_ev(J, JT, 'gone', NO_REP, null), { ev: { rep: 39, gq: 40, on: 1, off: 0 }, who: 'isp' });

tsq.flow = { ts: JT + 3, groups: [ { grp: K, kbps: 0, idle: 3 } ] };
eq('every channel stopped at once: isp_all',
	stall_ev(J, JT, 'gone', NO_REP, null).who, 'isp_all');

jrn([ [ -40, 'G' ], [ -39, 'R', J ], [ -0.5, 'L', J ], [ 0.2, 'R', K ] ]);
tsq.flow = { ts: JT + 3, groups: [] };
eq('a leave went out with the stop: left', stall_ev(J, JT, 'gone', NO_REP, null), { ev: { lv: -0.5, rep: 39, gq: 40, on: 0, off: 0 }, who: 'left' });
tsq.first = {};
iptv.watch = J;
ok('leave + join of a channel that did not flow: a zap seen on the wire', jrn_zap(J, JT, 1));
jrn([ [ -40, 'G' ], [ -39, 'R', J ], [ -0.5, 'L', J ], [ 0.3, 'R', J ] ]);
ok('left and joined the same channel again: retrying, no zap', !jrn_zap(J, JT, 1));

jrn([ [ -40, 'G' ], [ -39, 'R', J ], [ -1.5, 'Q', J ] ]);
eq('the ISP asked about the channel, nothing answered: q_noans', stall_ev(J, JT, 'gone', NO_REP, null).who, 'q_noans');
jrn([ [ -40, 'G' ], [ -39, 'R', J ], [ -1.5, 'Q', J ], [ -1.0, 'R', J ] ]);
eq('answered, how long the query waits not known (an older helper): undetermined', ((x) => [ x.who, x.miss ])(stall_ev(J, JT, 'gone', NO_REP, null)), [ 'q_unsure', 'lim' ]);
/* the freeze of 25.12 10:13:54: nobody here had left it, asked, answered after 0.7 s of 1 s */
let wm = (l) => { jrn(l); let x = stall_ev(J, JT, 'gone', NO_REP, null); return [ x.who, x.miss, x.ev.ans, x.ev.lim ]; };
const REP = [ -39, 'R', J, 1 ];
eq('the ISP asked, a report answered in time, it stopped anyway: isp_q', wm([ REP, [ -1.7, 'Q', J, -1, 10 ], [ -1.0, 'R', J, 1 ] ]), [ 'isp_q', null, 0.7, 1.0 ]);
eq('the times in the evidence', stall_ev(J, JT, 'gone', NO_REP, null).ev, { q: -1.7, rep: 1.0, on: 0, off: 0, ans: 0.7, lim: 1.0 });
eq('answered after the time was over', wm([ REP, [ -2.1, 'Q', J, -1, 10 ], [ -1.0, 'R', J, 1 ] ]), [ 'q_unsure', 'late', 1.1, 1.0 ]);
eq('answered at the very end of the time', wm([ REP, [ -2.0, 'Q', J, -1, 10 ], [ -1.05, 'R', J, 1 ] ]), [ 'q_unsure', 'edge', 0.95, 1.0 ]);
eq('asked 4 times within a second: measured from the last query before the answer',
	wm([ REP, [ -2.6, 'Q', J, -1, 10 ], [ -2.3, 'Q', J, -1, 10 ], [ -2.0, 'Q', J, -1, 10 ], [ -1.7, 'Q', J, -1, 10 ], [ -1.5, 'R', J, 1 ] ]), [ 'isp_q', null, 0.2, 1.0 ]);
eq('no answer: still q_noans', wm([ REP, [ -1.7, 'Q', J, -1, 10 ] ]), [ 'q_noans', null, null, null ]);
eq('no query, reports went out: still isp', wm([ REP ]), [ 'isp', null, null, null ]);
/* a decoder here zapped away, another one still watched */
eq('left by one, answered by another in time: zap_q', wm([ REP, [ -1.8, 'L', J, 1 ], [ -1.7, 'Q', J, -1, 10 ], [ -1.0, 'R', J, 2 ] ]), [ 'zap_q', null, 0.7, 1.0 ]);
eq('... the time of the query ends after the stop', wm([ REP, [ -1.1, 'L', J, 1 ], [ -1.0, 'Q', J, -1, 25 ], [ 1.05, 'R', J, 2 ] ])[0], 'zap_q');
eq('... too late: undetermined', wm([ REP, [ -2.2, 'L', J, 1 ], [ -2.1, 'Q', J, -1, 10 ], [ -1.0, 'R', J, 2 ] ]), [ 'q_unsure', 'late', 1.1, 1.0 ]);
eq('... only the one that left reported it: left', wm([ REP, [ -1.8, 'L', J, 1 ], [ -1.7, 'Q', J, -1, 10 ], [ -1.0, 'R', J, 1 ] ])[0], 'left');
eq('... nobody did: left', wm([ REP, [ -1.8, 'L', J, 1 ], [ -1.7, 'Q', J, -1, 10 ] ])[0], 'left');
eq('... which decoder it was is not known', slice(wm([ REP, [ -1.8, 'L', J, 1 ], [ -1.7, 'Q', J, -1, 10 ], [ -1.0, 'R', J ] ]), 0, 2), [ 'q_unsure', 'dec' ]);
eq('... no query seen', slice(wm([ REP, [ -1.8, 'L', J, 1 ], [ -1.0, 'R', J, 2 ] ]), 0, 2), [ 'q_unsure', 'noq' ]);
jrn([ REP, [ -1.7, 'Q', J, -1, 10 ], [ -1.0, 'R', J, 1 ] ]);
tsq.jrn_gaps = [ [ JT - 5, JT - 4 ] ];
eq('a gap in the journal: undetermined', ((x) => [ x.who, x.miss ])(stall_ev(J, JT, 'gone', NO_REP, null)), [ 'q_unsure', 'gap' ]);
tsq.jrn_gaps = [];
eq('the channel still arriving: nothing is said of the ISP', stall_ev(J, JT, 'flowing', NO_REP, null).who, null);
tsq.flow = { ts: JT + 3, groups: [ { grp: K, kbps: 0, idle: 3 } ] };
eq('every channel at once: isp_all, whatever was asked', stall_ev(J, JT, 'gone', NO_REP, null).who, 'isp_all');
tsq.flow = { ts: JT + 3, groups: [] };

/* the slice of the journal in the entry: decoders by number, never a MAC */
jrn([ [ -30, 'R', J, 5 ], [ -8, 'G', null, -1, 100 ], [ -7, 'R', K, 9 ], [ -1.8, 'L', J, 5 ], [ -1.7, 'Q', J, -1, 10 ], [ -1.0, 'R', J, 9 ], [ 5, 'R', J, 5 ] ]);
eq('journal slice', jrn_slice(J, JT), [ [ -8.0, 'G', null, null, 10.0 ], [ -7.0, 'R', K, 1, null ], [ -1.8, 'L', J, 2, null ], [ -1.7, 'Q', J, null, 1.0 ], [ -1.0, 'R', J, 1, null ] ]);
{
	let l = [ [ -9, 'L', J, 1 ] ];
	for (let i = 0; i < 30; i++) push(l, [ -8 + i * 0.3, 'R', K, 2 ]);
	jrn(l);
	let s = jrn_slice(J, JT);
	eq('at most 12, those of the channel kept', [ length(s), s[0][1] ], [ 12, 'L' ]);
}

/* the answer comes into the journal after the freeze was judged */
evs = [];
iptv.watch = J; iptv.low_w = JT; iptv.low_m = mono(); iptv.avg = 8000; iptv.acc = null; iptv.low_f = null;
vl.upstream = 'eth1'; vl.error = null; CFG.iptv.vlan = 20;
jrn([ REP, [ 0.4, 'Q', J, -1, 10 ] ]);
iptv_flag_stall(10);
eq('judged at once: no answer yet', evs[0].d.who, 'q_noans');
jrn([ REP, [ 0.4, 'Q', J, -1, 10 ], [ 1.1, 'R', J, 1 ] ]);
late_run(true);
eq('judged again a few seconds later', [ evs[0].d.who, evs[0].d.ev.ans, length(evs[0].d.jr) ], [ 'isp_q', 0.7, 2 ]);
CFG.iptv.vlan = null; vl.upstream = null; iptv.state = 'idle';

/* what came before the data did again */
let by = (l, to) => { jrn(l); return resume_by(J, to, JT - 60, JT); };
eq('back after the answer to the general query', by([ [ -60, 'R', J, 1 ], [ -9, 'G', null, -1, 100 ], [ -1, 'R', J, 1 ] ]), { by: 'gq', by_s: 1 });
eq('back after a report of its own', by([ [ -40, 'G', null, -1, 100 ], [ -1, 'L', J, 1 ], [ -0.4, 'R', J, 1 ] ])?.by, 'rep');
eq('back on another channel', by([ [ -1, 'L', J, 1 ], [ -0.4, 'R', K, 1 ] ], K), { by: 'join' });
eq('nothing seen: undetermined', by([ [ -30, 'R', J, 1 ] ]), { by: 'unk' });

/* the viewer zaps after the freeze: that leave, and the query it brings, hid
 * the ones from before the stop */
jrn([ [ -39, 'R', J ], [ -2, 'L', J ], [ 2, 'L', J ], [ 2.4, 'R', J ] ]);
eq('a leave before the stop, a retry after it: left', stall_ev(J, JT, 'gone', NO_REP, null).who, 'left');
jrn([ [ -39, 'R', J ], [ -3, 'Q', J ], [ 2, 'L', J ], [ 2.1, 'Q', J ], [ 2.4, 'R', J ] ]);
eq('a query before the stop unanswered, another after it: q_noans', stall_ev(J, JT, 'gone', NO_REP, null).who, 'q_noans');

/* is the journal whole? */
{
	let t = time(), pid = 9100, e = (s, w, k) => ({ s, w: t + w, k, grp: (k == 'G') ? '' : J, h: 1 });
	tsq.jrn = []; tsq.jrn_gaps = []; tsq.jrn_pid = null; tsq.jrn_t = null;
	jrn_ingest({ pid, up: 100, drops: 0, jrn: [ e(1, -50, 'R'), e(2, -40, 'L') ] });
	ok('whole since the helper started', jrn_whole(t - 90, t));
	ok('not before it did', !jrn_whole(t - 120, t));
	jrn_ingest({ pid, up: 100, drops: 0, jrn: [ e(2, -40, 'L'), e(3, -30, 'R') ] });
	ok('read on: whole', jrn_whole(t - 90, t));
	jrn_ingest({ pid, up: 100, drops: 0, jrn: [ e(7, -10, 'R') ] });
	ok('the ring ran over (3, then 7): not between them', !jrn_whole(t - 20, t - 15));
	ok('whole after it', jrn_whole(t - 9, t));
	tsq.jrn_t = t - 5;
	jrn_ingest({ pid, up: 100, drops: 4, jrn: [ e(8, -2, 'R') ] });
	ok('the socket dropped packets: a message may be among them', !jrn_whole(t - 3, t));
	tsq.jrn_gaps = []; tsq.jrn_t = t - 20;
	jrn_ingest({ pid: pid + 1, up: 8, drops: 0, jrn: [ e(1, -3, 'R') ] });
	eq('the helper restarted: what the one before it saw stays', map(tsq.jrn, (x) => x.k), [ 'R', 'L', 'R', 'R', 'R', 'R' ]);
	ok('not whole over the restart', !jrn_whole(t - 15, t));
	ok('whole after it', jrn_whole(t - 7, t));
}

/* the decoders' messages never seen on this port (passed in hardware) */
tsq.jrn_out = null;
jrn([ [ -40, 'G' ] ]);
eq('no decoder message seen: blind', stall_ev(J, JT, 'gone', NO_REP, null).who, 'blind');

/* a slow channel start: logged once its content is known */
evs = [];
tsq.jrn_out = null;
jrn([], [ { s: 1, w: JT - 30, grp: J, ms: 5200 }, { s: 2, w: JT - 30, grp: K, ms: 800 } ]);
CFG.iptv.channels = { [J]: 'Slow TV' };
chn.db[J] = { name: 'Slow TV', ts: JT };
for (let q in tsq.join_q) q.due = 0;
jrn_ingest({ pid: jp, jrn: [], joins: [] });
eq('slow join: one event, the late channel', map(filter(evs, (e) => e.type == 'join_slow'), (e) => [ e.d.ms, e.d.grp ]), [ [ 5200, J ] ]);

/* ---- the cable towards the ISP (real case 20.12 12:42: router moved, eth1
 * 7 CRC errors, freeze 3 s later, link dropped 7 s after the freeze) */
vl.upstream = 'eth1';
let LT = time();
evs = [ { ts: LT - 3, lvl: 'warn', area: 'iptv', src: 'eth1', type: 'errors', d: { dev: 'eth1', err: 0, crc: 7, from: LT - 12 } } ];
eq('CRC on the uplink just before the freeze: the cable', uplink_trouble(LT), 'eth1');
eq('nothing on the uplink an hour before: not the cable', uplink_trouble(LT + 3600), null);
eq('why: CRC', uplink_fields(LT), { link: 'eth1', link_why: 'crc' });
/* the chip's counters of the uplink (portq): overflow and pause the router sent */
evs = [ { ts: LT - 2, lvl: 'warn', area: 'iptv', src: 'eth1', type: 'drops', d: { dev: 'eth1', n: 60, buf: 60, up: 1 } } ];
eq('receive overflow on the uplink: the router, not the ISP', uplink_fields(LT), { link: 'eth1', link_why: 'overflow' });
evs = [ { ts: LT - 2, lvl: 'warn', area: 'iptv', src: 'eth1', type: 'drops', d: { dev: 'eth1', n: 60, room: 60, up: 1 } } ];
eq('drops for lack of room going out: not this heuristic', uplink_fields(LT), null);
evs = [ { ts: LT - 2, lvl: 'info', area: 'iptv', src: 'eth1', type: 'port_pause', d: { dev: 'eth1', rx: 0, tx: 12, up: 1 } } ];
eq('pause frames the router sent the ISP: the router', uplink_fields(LT), { link: 'eth1', link_why: 'pause' });
evs = [ { ts: LT - 2, lvl: 'info', area: 'iptv', src: 'eth1', type: 'port_pause', d: { dev: 'eth1', rx: 12, tx: 0, up: 1 } } ];
eq('pause frames from the ISP (upload held back): not counted', uplink_fields(LT), null);
ok('a cable test is no trouble', !link_bad({ type: 'link_down', d: { dev: 'eth1', ctest: 1 } }, 'eth1'));
/* (in the order they are stored: by time) */
evs = [
	{ ts: LT - 600, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: { up: 'gone', who: 'isp' } },
	{ ts: LT - 1, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', host: 'R2', d: { up: 'unknown', mw: 'isp' } },
	{ ts: LT, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: { up: 'gone', who: 'isp' } }
];
let flap = { ts: LT + 7, lvl: 'warn', area: 'iptv', src: 'eth1', type: 'link_flap', d: { dev: 'eth1', n: 1 } };
push(evs, flap);
/* the resume came later than the link event: judged when it is logged */
push(evs, { ts: LT + 25, lvl: 'warn', area: 'iptv', src: 'stream', type: 'stream_resume', d: { dur: 25 } });
link_mark(flap);
eq('link drop after the freeze: marked the cable', [ evs[2].d.who, evs[2].d.link ], [ 'link', 'eth1' ]);
eq('the second router\'s freeze too', evs[1].d.mw, 'link');
eq('a freeze 10 min before: untouched', evs[0].d.who, 'isp');
let lan = { ts: LT + 7, lvl: 'warn', area: 'ports', src: 'lan2', type: 'link_flap', d: { dev: 'lan2', n: 1 } };
evs[2].d.who = 'isp';
link_mark(lan);
eq('a home port dropping: not the cable towards the ISP', evs[2].d.who, 'isp');
vl.upstream = null;

/* ---- what came from the ISP: not the upload of a device at home, which the
 * VLAN's counter holds too (21.12: 1 Mbit/s for a second every 20 s) */
vl.up_rx = [];
for (let i = 0; i < 3; i++) from_isp(1250, 1500);
eq('an upload with the TV off: only what the ISP\'s port received', from_isp(125000, 1500), 4500);
vl.up_rx = [];
for (let i = 0; i < 3; i++) from_isp(1425000, 1450000);
eq('a channel: untouched', from_isp(1425000, 1450000), 1425000);
eq('a driver that updates its counters every other second: untouched', [ from_isp(1425000, 0), from_isp(1425000, 2900000), from_isp(1425000, 0) ],
	[ 1425000, 1425000, 1425000 ]);
eq('the ISP\'s port not known (a switch port): as counted', from_isp(125000, null), 125000);

/* ---- a channel change is no dip: the tick of the change holds both */
CFG.iptv.device = 'test0'; CFG.iptv.enabled = true; CFG.iptv.sample_interval = 0;
iptv.state = 'playing'; iptv.since = time() - 900; iptv.dip = false; iptv.held = iptv.pend = iptv.zap = iptv.svc_q = iptv.svc = iptv.unid = false;
iptv.avg = 11400; iptv.typ = 11400; iptv.sess_avg = 11400; iptv.avg_ch = '239.1.1.1'; iptv.watch = '239.1.1.1'; iptv.sess_named = true;
iptv.chan_m = null; iptv.low_m = null;
igmp.groups = [ '239.1.1.2' ]; igmp.joined = { '239.1.1.2': time() - 5 }; tsq.flow = null;
let tick = (kbps) => sample_iptv({ present: true, delta: { rx_bps: kbps * 1000, tx_bps: 0, rx_pps: 1000, tx_pps: 0 } });
log = [];
tick(10100); tick(3800); tick(3900);
eq('another channel at a third of the bitrate: no dip', filter(log, (x) => x == 'stream_dip'), []);
iptv.chan_m -= 60; iptv.avg = 11400;
tick(3800);
eq('the same channel at a third of it: still a dip', filter(log, (x) => x == 'stream_dip'), [ 'stream_dip' ]);

/* ---- a decoder silent since before the stream stopped: switched off, not restarted */
let DT = time() - 300, DM = 'aa:bb:cc:dd:ee:77';
evs = [ { ts: DT + 61, lvl: 'err', area: 'iptv', src: 'stream', type: 'stream_stall', d: {} } ];
ok('silent for 2 min, the stream gone for the last one: no restart', !dec_quiet_proof(DM, DT, DT + 119));
evs[0].ts = DT + 2;
ok('silent for as long as the stream was gone, longer than a query: a restart', dec_quiet_proof(DM, DT, DT + 200));

/* ---- the table is read every 5 s: an entry that runs out between two reads
 * had its last timer noted as if it was read a moment ago - "left" */
ports_reset();
{
	let m0 = clock(true)[0] + clock(true)[1] / 1e9;
	const TB = [ [ P1, CH, 200 ], [ P2, CH, 4.9 ] ];
	/* read 4.9 s before the entry went, looked at every second since */
	mdb(TB); vl.mdb_m = m0 - 5.2;
	for (let i = 0; i < 5; i++) { flows(CH, 11000); mem.ts = time(); port_watch(PT + i); }
	mdb([ [ P1, CH, 195 ] ]); vl.mdb_m = m0;
	for (let i = 5; i < 20; i++) { flows(CH, 11000); mem.ts = time(); port_watch(PT + i); }
	eq('an entry that ran out between two reads of the table: reported', [ log, evs[0]?.d.expired ], [ [ 'port_stall' ], 1 ]);
	vl.mdb_m = null;
}

/* ---- the channel that did not come back, not the guide that still flows */
reset(); CFG.iptv.vlan = null; CFG.iptv.igmp = true;
chn.db = {}; chn_kinds({ groups: [ { grp: A, av: 'video' }, { grp: S, av: 'none' } ] });
{
	let st = [ [ 8000, () => flows(A, 8000) ], [ 8000 ], [ 8000 ] ];
	for (let i = 0; i < 70; i++) push(st, [ 0, () => flows(S, 300) ]);
	run(st);
	let lost = filter(evs, (e) => e.type == 'stream_lost')[0];
	eq('stream lost: names the channel that stopped', lost?.d.grp, A);
}

/* ---- the leave a stop is judged by moves with the clock */
iptv.lv = 1000; iptv_shift(50); eq('clock step: the time of the leave', iptv.lv, 1050); iptv.lv = null;

/* ---- one failed reading of the chip is no 10 minutes without a bitrate */
{
	let n = 0, good = true;
	hwp.ports = {}; hwp.sw = () => true;
	hwp.read = () => { n++; return good ? { rx: 1000 * n, tx: 1000 * n, m: 10.0 * n } : null; };
	port_hw(P1);
	ok('hw counters: a rate', port_hw(P1) != null);
	good = false;
	eq('hw counters: a failed reading gives none', port_hw(P1), null);
	good = true;
	port_hw(P1);
	ok('hw counters: back with the next ones', port_hw(P1) != null);
}

/* ---- one port losing its channel while ANOTHER decoder on it is off since long ago */
{
	const D3 = 'aa:bb:cc:dd:ee:33';
	let run = (gone) => {
		CFG.iptv.vlan = 20;
		ports_reset();
		dec.list[D3] = { port: P2, present: false, off: true, gone_at: gone };
		pstep(PT, BOTH);
		for (let i = 1; i <= 15; i++) pstep(PT + i, ONLY1);
		CFG.iptv.vlan = null;
		return log;
	};
	eq('a decoder of the port off since yesterday: the loss is reported', run(PT - 40000), [ 'port_stall' ]);
	eq('one that went away just now: explained by it', run(PT - 200), []);
	dec.list = {};
}

/* ---- the helper ended by itself: its silence is not the operator's */
{
	let t = time();
	CFG.iptv.igmp = CFG.iptv.igmp_query = true;
	igmpq_ingest({ gen: 1, gen_age: 0, ver: 2, max_resp: 100 }, t - 400, 71);
	igmp.seen = true; igmp.groups = [];
	ok('no query for 400 s, the helper listening: not known who left', !nobody_subscribed());
	tsm_gone();
	ok('no helper for 400 s: a decoder switched off is switched off', nobody_subscribed());
	CFG.iptv.igmp = CFG.iptv.igmp_query = false;
}

/* ---- a renewal the helper missed while it restarted: the lease did not run out */
{
	let t = time(), M2 = 'aa:bb:cc:dd:ee:02';
	let ackr = (s, ts) => ({ pid: 0, dhcp: [ { seq: s, t: ts, type: 5, mac: M2, ip: '10.0.0.6', lease: 600, renew: true } ] });
	let run = (pid2) => {
		for (let k in keys(dhl.mac)) delete dhl.mac[k];
		dhl.pid = null;
		dec.list = { [M2]: { port: 'lan9', present: true } };
		tsq.started = t - 5000;
		dhcp_ingest({ ...ackr(1, t - 700), pid: 1 });
		if (pid2) { tsq.started = t - 300; dhcp_ingest({ pid: 2, dhcp: [] }); }
		log = [];
		dhcp_tick();
		return log;
	};
	eq('watched all the time: expired', run(false), [ 'dhcp_expired' ]);
	eq('the helper restarted meanwhile: nothing is claimed', run(true), []);
	dhcp_ingest({ pid: 2, dhcp: [ { seq: 1, t, type: 5, mac: M2, ip: '10.0.0.6', lease: 600, renew: true } ] });
	eq('nor "renewed too late"', log, []);
	dec.list = {};
}

/* ---- the channel switched to gets its name in the event too */
{
	let G1 = '239.7.0.1', G2 = '239.7.0.2';
	evs = [ { ts: time() - 2, area: 'iptv', type: 'stream_resume', d: { grp: G1, ch: 'One (239.7.0.1)', to_grp: G2, to_ch: G2 } } ];
	chn_learn([ { grp: G2, svc: { name: 'Two', sid: 1 } } ]);
	eq('to_ch named', evs[0].d.to_ch, `Two (${G2})`);
}

/* ---- dnsmasq with logdhcp: the transaction number comes first */
const MACX = 'aa:bb:cc:dd:ee:77';
CFG.iptv.dec_labels = { [MACX]: 'Salon' };
ok('a DHCPACK with its xid', dhcp_log_line({ ts: T0, msg: `3214567 DHCPACK(br-iptv) 192.0.2.50 ${MACX} box` }));
eq('taken for the decoder', dhl.mac[MACX]?.ip, '192.0.2.50');

/* ---- IPTV set by its device: that is the port towards the ISP */
let vu = vl.upstream;
vl.upstream = null; CFG.iptv.upstream = null; CFG.iptv.device = 'eth1.10'; CFG.iptv.direction = 'rx';
eq('the device itself', uplink_dev(), 'eth1.10');
ok('errors on the port under the VLAN device', link_bad({ type: 'errors', d: { dev: 'eth1', crc: 5 } }, uplink_dev()));
ok('not of another port', !link_bad({ type: 'errors', d: { dev: 'eth2', crc: 5 } }, uplink_dev()));
CFG.iptv.direction = 'tx';
eq('the way to the home is not the ISP\'s', uplink_dev(), null);
vl.upstream = vu; CFG.iptv.device = 'test0';

/* ---- a held stop of a stream that looked like a data fetch, and it goes on */
iptv.state = 'playing'; iptv.held = iptv.unw = iptv.svc = true; iptv.pend = iptv.zap = false;
iptv_update(11000, 5000, time(), 4999, time() - 1);
eq('no data fetch any more', [ iptv.held, iptv.unw, iptv.svc ], [ false, false, false ]);

/* ---- no readings for long: nothing decided about the old stream is left */
iptv.unw = iptv.svc = iptv.svc_q = iptv.unid = iptv.zap = iptv.stall_zap = true; iptv.state = 'playing'; iptv.tmin = 5;
CFG.iptv.sample_interval = 0; CFG.iptv.enabled = true;
iptv.nr_m = mono() - 1000;
sample_iptv({ present: false });
eq('idle, and none of the old marks', [ iptv.state, iptv.unw, iptv.svc, iptv.svc_q, iptv.unid, iptv.zap, iptv.stall_zap, iptv.tmin ],
	[ 'idle', false, false, false, false, false, false, null ]);

/* ---- a miss of the helper before the restart is not taken off the new one's count */
igq.ans_wait = [ { pid: 1, ts: T0, due: T0, d: { n: 3, grp: '239.1.1.1' } } ];
igq.ans_unseen = 0; igmp.groups = [ '239.1.1.1' ]; CFG.iptv.igmp_query = true; CFG.querier = { mode: 'backup' };
flows('239.1.1.1', 11000);
igmpq_ingest(ansq(0), time(), 5555);
eq('unseen misses of the old helper not subtracted', igq.ans_unseen, 0);

done('test_iptv');
