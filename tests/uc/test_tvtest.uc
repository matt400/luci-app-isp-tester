'use strict';

/* the TV test tab: the observation's table, the quick check, the judging of the
 * active tests, the causes, the test channel kept out of everything else */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { VARDIR } from '../../root/usr/share/isp-tester/lib/common.uc';
import { obs_init, obs_start, obs_stop, obs_entry, obs_step, obs_out, obs_save, obs_load, obs_on, obs_due } from '../../root/usr/share/isp-tester/lib/tvobs.uc';
import { quick_judge, quick_ready } from '../../root/usr/share/isp-tester/lib/tvquick.uc';
import { active_judge, TESTS } from '../../root/usr/share/isp-tester/lib/tvactive.uc';
import { causes } from '../../root/usr/share/isp-tester/lib/tvcause.uc';
import { iptv_init, tsq, igq, mem, vl, igmp, tsm_read, TSQ_STATE } from '../../root/usr/share/isp-tester/lib/iptv.uc';
import { tvtest_init, tvtest_mark, test_chan, tvtest_out, T, filter_text, record } from '../../root/usr/share/isp-tester/lib/tvtest.uc';
import { event_text } from '../../root/usr/share/isp-tester/lib/messages.uc';

fs.mkdir(VARDIR);
const A = '239.9.1.1', B = '239.9.1.2', X = '239.9.1.9';

/* ================================================ the observation */
let link = false, whole = true, seen = true, back_by = 'rep', held = {};
obs_init({ is_data: (g) => g == '239.9.9.9', label: (g) => (g == A) ? 'TV A' : null, link: () => link, whole: () => whole,
	seen: () => seen, held: (g) => !!held[g], by: () => back_by, limit: () => 130 });
let now0 = time() + 10, t = 0;
/* a second of the helper: { group: idle s } */
let step = (gs, more) => obs_step({ pid: 5, tsw: now0 + t, groups: map(keys(gs), (g) => ({ grp: g, idle: gs[g], kbps: 9000, gaps: 0, ...(more ?? {}) })) });
let run = (from, to, gs) => { for (t = from; t <= to; t++) step(type(gs) == 'function' ? gs(t) : gs); };
let say = (k, at, grp, h, mr) => obs_entry({ ts: now0 + at, k, grp, h, mr });
let begin = () => { obs_start(null); now0 += 1000; say('R', 0, A, '5:1'); say('R', 0, B, '5:2'); run(0, 5, { [A]: 0, [B]: 0 }); };
let table = () => map(obs_out().rows, (r) => [ r.src, r.watched, r.ans, r.n, r.stop ]);

/* a question nobody here caused, four times within a second, answered in time */
begin();
let ask = (at, ans, h, n) => { for (let i = 0; i < (n ?? 4); i++) say('Q', at + i * 0.3, A, null, 1.0); if (ans != null) say('R', at + ans, A, h ?? '5:1'); };
ask(10, 0.2);
run(6, 30, { [A]: 0, [B]: 0 });
eq('four repeats of one question are one, kept', table(), [ [ 'out', true, 'ok', 1, 0 ] ]);
eq('its repeats and the answer', [ obs_out().rows[0].rep, obs_out().rows[0].ms ], [ 4, 200 ]);

/* ... and the ISP stops it all the same, for 14 s */
let cut = (at, len) => run(t, at + len + 25, (s) => ({ [A]: (s > at + 2 && s < at + 2 + len) ? s - at - 2 : 0, [B]: 0 }));
for (let i = 0; i < 3; i++) { ask(100 + i * 100, 0.2, null, 4); cut(100 + i * 100, 14); }
let r = obs_out().rows[0];
eq('answered in time, stopped 3 times', [ table()[0], r.cut, r.by.rep, r.back >= 13 && r.back <= 15 ], [ [ 'out', true, 'ok', 4, 3 ], 2, 3, true ]);
eq('the evidence, without an address', map(obs_out().recent, (x) => [ x.ch, x.src, x.stop, x.dec ])[3], [ 'TV A', 'out', 1, 1 ]);

/* a leave from here, another decoder answers late */
begin();
say('R', 6, A, '5:2');
say('L', 10, A, '5:1'); say('Q', 10.02, A, null, 1.0); say('R', 11.3, A, '5:2');
run(6, 30, { [A]: 0, [B]: 0 });
eq('left here, answered late', table(), [ [ 'home', true, 'late', 1, 0 ] ]);
/* nobody answers the question; 8 s later the decoder asks for the stopped channel again */
begin(); ask(10, null, null, 1); say('R', 18, A, '5:1');
run(6, 40, (s) => ({ [A]: (s > 11 && s < 19) ? s - 11 : 0, [B]: 0 }));
eq('asked for again after the cut: no answer, not a late one', [ table(), obs_out().rows[0].ms ], [ [ [ 'out', true, 'none', 1, 1 ] ], null ]);
/* the last viewer leaves, another decoder chooses the channel a little later */
begin(); say('L', 10, A, '5:1'); say('Q', 10.02, A, null, 1.0); say('R', 18, A, '5:2');
run(6, 40, (s) => ({ [A]: (s > 11 && s < 19) ? s - 11 : 0, [B]: 0 }));
eq('who comes later did not watch it then', table(), [ [ 'home', false, 'none', 1, 1 ] ]);
begin(); say('L', 10, A, '5:1'); say('R', 13, A, '5:2');
run(6, 40, (s) => ({ [A]: (s > 11 && s < 14) ? s - 11 : 0, [B]: 0 }));
eq('... nor is it a stop without a question', obs_out().nq, { rep: 0, norep: 0, all: 0, link: 0 });
/* watched at the question, left before it is judged */
begin(); say('R', 6, A, '5:2'); say('L', 10, A, '5:1'); say('Q', 10.02, A, null, 1.0); say('L', 20, A, '5:2');
run(6, 40, { [A]: 0, [B]: 0 });
eq('who left later did watch it then', table(), [ [ 'home', true, 'none', 1, 0 ] ]);
/* the last viewer leaves: the stop is right, nothing was watched */
begin();
say('L', 10, A, '5:1'); say('Q', 10.02, A, null, 1.0);
run(6, 60, (s) => ({ [A]: s > 11 ? s - 11 : 0, [B]: 0 }));
eq('the last viewer left: as it should be', table(), [ [ 'home', false, 'none', 1, 1 ] ]);
eq('no silent stop either', obs_out().nq, { rep: 0, norep: 0, all: 0, link: 0 });
/* the one that left asks again itself: no answer of another viewer */
begin();
say('L', 10, A, '5:1'); say('Q', 10.02, A, null, 1.0); say('R', 10.5, A, '5:1');
run(6, 30, { [A]: 0, [B]: 0 });
eq('the same decoder again is no answer', table(), [ [ 'home', false, 'none', 1, 0 ] ]);
/* on the edge, no answer, not known */
begin(); ask(10, 0.95, null, 1); run(6, 30, { [A]: 0, [B]: 0 });
eq('at 95 % of the time', table(), [ [ 'out', true, 'edge', 1, 0 ] ]);
begin(); ask(10, null, null, 1); run(6, 30, { [A]: 0, [B]: 0 });
eq('nobody answered', table(), [ [ 'out', true, 'none', 1, 0 ] ]);
seen = false; begin(); ask(10, null, null, 1); run(6, 30, { [A]: 0, [B]: 0 }); seen = true;
eq('answers cannot be seen here: not known', table(), [ [ 'out', true, 'unk', 1, 0 ] ]);
/* a stop without any question */
begin(); say('R', 20, A, '5:1'); cut(30, 14);
eq('stopped without a question, reports went out', [ table(), obs_out().nq.rep ], [ [], 1 ]);
begin(); run(6, 60, (s) => ({ [A]: s > 11 ? s - 11 : 0, [B]: s > 11 ? s - 11 : 0 }));
eq('every channel at once is not one channel', [ obs_out().nq.rep, obs_out().nq.all ], [ 0, 2 ]);
link = true; begin(); ask(10, 0.2); cut(10, 14); link = false;
eq('the cable then: not the ISP', [ obs_out().rows[0].stop, obs_out().rows[0].link ], [ 0, 1 ]);
/* a channel asked about that nobody here watches */
begin(); say('Q', 10, X, null, 1.0); run(6, 30, { [A]: 0 });
eq('not our channel: only counted', [ table(), obs_out().idle ], [ [], 1 ]);
/* never back, or another channel chosen */
begin(); ask(10, 0.2); run(6, 340, (s) => ({ [B]: 0, ...(s < 40 ? { [A]: s > 12 ? s - 12 : 0 } : {}) }));
eq('did not come back within 5 min', obs_out().rows[0].by, { never: 1 });
begin(); ask(10, 0.2); say('L', 20, A, '5:1'); run(6, 60, (s) => ({ [B]: 0, ...(s < 40 ? { [A]: s > 12 ? s - 12 : 0 } : {}) }));
eq('the viewer gave up', obs_out().rows[0].by, { zap: 1 });
/* a short stop, seen only in the helper's pause counter */
begin(); ask(10, 0.2); run(6, 11, { [A]: 0, [B]: 0 }); t = 12;
obs_step({ pid: 5, tsw: now0 + 12, groups: [ { grp: A, idle: 0, gaps: 1, gap_last_ms: 1200 }, { grp: B, idle: 0, gaps: 0 } ] });
run(13, 30, (s) => ({ [A]: 0, [B]: 0 }));
eq('1.2 s between two readings', [ obs_out().rows[0].stop, obs_out().rows[0].back ], [ 1, 1.2 ]);
/* a restart of the collector: goes on, with a gap */
ask(40, 0.2, null, 1);
obs_save(true); obs_load();
eq('after a restart: on, one gap, the table is there', [ obs_on(), obs_out().gaps, table()[0][3] ], [ true, 1, 1 ]);
ok('until switched off', !obs_due(time() + 9e6));
eq('stopped', [ obs_stop('stopped'), obs_on(), obs_stop('x'), obs_out().why ], [ true, false, false, 'stopped' ]);

/* ================================================ the quick check */
let D0 = () => ({ secs: 70, mode: 'backup', who: 'isp', snooping: 1, gq: [ { ts: 100, mr: 10 } ], seen: true, whole: true, sw_up: false,
	up: [ { grp: A, ts: 101.5, k: 'R', h: '5:1' }, { grp: A, ts: 103, k: 'R', h: '5:2' } ],
	lan: { lan1: [ { grp: A, ts: 101.498 } ], lan2: [ { grp: A, ts: 102.997 } ] },
	chans: [ { grp: A, ch: 'TV A', ports: [ 'lan1', 'lan2' ], kbps: 9000 } ], fed: [], blind: {}, tx: { lan1: 9300, lan2: 9100 },
	ports: { eth1: { crc: 0, drop: 0, pause: 0, carrier: 0, speed: 1000, duplex: 'full', up: true, uplink: true } },
	q: { [A]: { cc: 0, lost: 0, tei: 0, gaps: 0, df: 20, pat: 0, pmt: 0, pcr: 0, secs: 70 } }, df_warn: 100, cpu: 30, sirq: 10, cpu_warn: 90, softnet: 0, tsdrop: 0 });
let Q = (o) => { let m = {}; for (let x in quick_judge({ ...D0(), ...o })) m[x.id] = x; return m; };
let rs = (m) => map(values(m), (x) => x.res);
eq('all well', rs(Q({})), [ 'ok', 'ok', 'ok', 'ok', 'ok', 'ok', 'ok', 'ok' ]);
eq('milliseconds', [ Q({}).general.ms, Q({}).uplink.ms ], [ 1500, 3 ]);
eq('nobody watches', rs(Q({ chans: [], up: [], lan: null, q: {}, tx: {} })), [ 'ok', 'na', 'na', 'na', 'na', 'ok', 'na', 'ok' ]);
eq('no query in 150 s', map([ 'querier', 'general', 'suppress' ], (k) => Q({ gq: [], secs: 150 })[k].why), [ 'no_query', 'no_query', 'no_query' ]);
eq('the filter drops the ISP\'s queries', [ Q({ filter: true }).querier.res, Q({ filter: true }).general.res ], [ 'problem', 'na' ]);
eq('no report went out', Q({ up: [] }).general.res, 'problem');
eq('... but none is ever seen here', Q({ up: [], seen: false }).general.res, 'unknown');
eq('... or the journal has a gap', Q({ up: [], whole: false }).general.res, 'unknown');
eq('another subscriber answered', Q({ up: [ { grp: A, ts: 101, k: 'r' } ] }).general.why, 'foreign');
eq('test 3: not on the LAN port, but on the uplink', [ Q({ lan: { lan1: [] } }).uplink.res, Q({ lan: { lan1: [] } }).uplink.why ], [ 'unknown', 'hardware' ]);
eq('on the LAN port only', Q({ up: [] }).uplink.res, 'problem');
eq('... not read yet', Q({ up: [], upto: 103 }).uplink.lost, 1);
eq('... through a switch chip', Q({ up: [], sw_up: true }).uplink.res, 'unknown');
eq('one decoder keeps quiet', [ Q({ lan: { lan1: [ { grp: A, ts: 101 } ], lan2: [] } }).suppress.res, Q({ lan: { lan1: [ { grp: A, ts: 101 } ], lan2: [] } }).suppress.ports ], [ 'problem', [ 'lan2' ] ]);
eq('... or nobody listened to its port', Q({ lan: { lan1: [ { grp: A, ts: 101 } ] } }).suppress.why, 'no_listen');
eq('... its port is always fed', Q({ lan: { lan1: [ { grp: A, ts: 101 } ], lan2: [] }, fed: [ 'lan2' ] }).suppress.res, 'ok');
eq('one decoder only', Q({ chans: [ { grp: A, ch: 'x', ports: [ 'lan1' ], kbps: 9000 } ] }).suppress.res, 'na');
eq('a port gets less than the uplink', [ Q({ tx: { lan1: 9300, lan2: 100 } }).ports.res, Q({ tx: { lan1: 9300, lan2: 100 } }).ports.ports ], [ 'problem', [ 'lan2' ] ]);
eq('a port without a counter', Q({ tx: { lan1: 9300 } }).ports.res, 'unknown');
eq('CRC on the uplink', [ Q({ ports: { eth1: { crc: 3, up: true, uplink: true } } }).links.res, Q({ ports: { eth1: { crc: 3, up: true, uplink: true } } }).links.uplink ], [ 'problem', true ]);
eq('the uplink lost its link and is still down', Q({ ports: { eth1: { crc: 0, carrier: 1, up: false, uplink: true } } }).links.res, 'problem');
eq('a decoder switched off', Q({ ports: { eth1: { crc: 0, up: true, uplink: true }, lan1: { crc: 0, carrier: 1, up: false } } }).links.res, 'ok');
eq('snooping not known', Q({ snooping: null }).querier.why, 'asks_only');
eq('no counters: not ok', Q({ ports: { eth1: { up: true } } }).links.res, 'unknown');
eq('packets lost', Q({ q: { [A]: { cc: 2, tei: 0, gaps: 0, secs: 70 } } }).quality.res, 'problem');
eq('... by this router', Q({ q: { [A]: { cc: 2, tei: 0, gaps: 0, secs: 70 } }, tsdrop: 5 }).quality.res, 'unknown');
eq('no data at all is never ok', rs(Q({ gq: [], up: [], lan: null, chans: [], ports: {}, q: {}, cpu: null, softnet: null, who: null })), [ 'unknown', 'na', 'na', 'na', 'na', 'unknown', 'na', 'unknown' ]);
eq('how long', [ quick_ready(20, null, 0), quick_ready(150, null, 0), quick_ready(60, { ts: 50, mr: 10 }, 61), quick_ready(60, { ts: 50, mr: 10 }, 63) ], [ null, 'no_query', null, 'done' ]);

/* ================================================ the active tests */
let keep = (n, cuts, q) => { let l = []; for (let i = 0; i < n; i++) push(l, { q: q ?? [ 12 ], mr: 1000, ans: q && !length(q) ? [] : [ 3 ], cut: i < cuts, gap_ms: i < cuts ? 900 : 20, cut_ms: i < cuts ? 1020 : null }); return { n, runs: l }; };
let J = (tests, more) => { let m = {}; for (let x in active_judge({ v: 1, state: 'done', tests, ...(more ?? {}) }, keys(tests))) m[x.id] = x; return m; };
let one = (tests, id) => { let x = J(tests)[id]; return [ x.res, x.why ]; };
eq('a1', one({ a1: { n: 2, runs: [ { first_ms: 40 }, { first_ms: 60 } ] } }, 'a1'), [ 'ok', 'came' ]);
eq('a1: one did not come', one({ a1: { n: 2, runs: [ { first_ms: 40 }, { first_ms: null } ] } }, 'a1'), [ 'problem', 'missing' ]);
eq('a2', one({ a2: { n: 1, runs: [ { q: [ 12 ], mr: 1000, last_ms: 1010, cut: true } ] } }, 'a2'), [ 'ok', 'asks' ]);
eq('a3 kept / cut', [ one({ a3: keep(3, 0) }, 'a3'), one({ a3: keep(3, 1) }, 'a3') ], [ [ 'ok', 'kept' ], [ 'problem', 'cut' ] ]);
eq('a3: cut without a question - the ISP may count viewers', one({ a3: keep(3, 3, []) }, 'a3'), [ 'unknown', 'no_ask_cut' ]);
let a4 = (l) => ({ a4: { n: length(l), runs: map(l, (x) => ({ delay: x[0], q: [ 12 ], mr: 1000, ans: [ x[0] ], cut: x[1], gap_ms: x[1] ? 700 : 30 })) } });
let lim = J(a4([ [ 200, false ], [ 500, false ], [ 900, false ], [ 1100, true ], [ 1500, true ] ])).a4;
eq('a4: the limit', [ lim.res, lim.why, lim.kept, lim.cut ], [ 'ok', 'limit', 900, 1100 ]);
eq('a4: cut although early', one(a4([ [ 200, false ], [ 500, true ] ]), 'a4'), [ 'problem', 'early' ]);
/* answered 100 ms after the cut: the pause is short, but there was one */
let late = a4([ [ 200, false ], [ 500, false ], [ 900, false ], [ 1100, false ], [ 1500, true ] ]);
late.a4.runs[3].gap_ms = 140;
lim = J(late).a4;
eq('a4: the short pause of an answer just too late', [ lim.why, lim.kept, lim.cut ], [ 'limit', 900, 1100 ]);
late.a4.runs[3].gap_ms = 40; late.a4.runs[4].cut = false; late.a4.runs[4].gap_ms = 35;
eq('a4: no pause at all', [ J(late).a4.why, J(late).a4.kept ], [ 'lenient', 1500 ]);
eq('a5: asks once', one({ a5: { n: 1, runs: [ { q: [ 12 ], cut: true } ] } }, 'a5'), [ 'na', 'one_question' ]);
eq('a5: the second one answered', one({ a5: { n: 1, runs: [ { q: [ 12, 500 ], cut: false } ] } }, 'a5'), [ 'ok', 'second' ]);
eq('a6: nothing to improve', one({ a6: keep(20, 0), a11: keep(20, 0) }, 'a6'), [ 'unknown', 'nothing' ]);
eq('a6: helps', one({ a6: keep(20, 1), a11: keep(20, 6) }, 'a6'), [ 'ok', 'helps' ]);
eq('a6: does not', one({ a6: keep(20, 6), a11: keep(20, 6) }, 'a6'), [ 'problem', 'no_help' ]);
eq('a6 alone', one({ a6: keep(20, 2) }, 'a6'), [ 'unknown', 'no_base' ]);
eq('a7', one({ a7: { n: 1, runs: [ { cut_ms: 1000, first_ms: 45 } ] } }, 'a7'), [ 'ok', 'back' ]);
eq('a8: no general query', one({ a8: { n: 1, runs: [ { gq: [], cut_ms: null, limit_ms: 360000 } ] } }, 'a8'), [ 'unknown', 'no_query' ]);
eq('a8: the ISP asked and was answered', one({ a8: { n: 1, runs: [ { gq: [ 5 ], cut_ms: null, limit_ms: 360000, foreign: 1 } ] } }, 'a8'), [ 'unknown', 'foreign' ]);
eq('a9: an order lost', one({ a9: { n: 2, runs: [ { away: 500, back: true }, { away: 1000, back: false } ] } }, 'a9'), [ 'problem', 'lost' ]);
eq('a10', [ one({ a10: { n: 1, runs: [ { first_ms: 50, kept: true } ] } }, 'a10'), one({ a10: { n: 1, runs: [ { first_ms: 50, kept: false } ] } }, 'a10') ], [ [ 'ok', 'both' ], [ 'problem', 'cut' ] ]);
eq('stopped in the middle is not ok', one({ a11: { n: 20, runs: keep(4, 0).runs } }, 'a11'), [ 'unknown', 'part' ]);
eq('the ISP does not send it', uniq(map(active_judge({ reason: 'no_stream', tests: { a1: { n: 5, runs: [ { first_ms: null } ] } } }, TESTS), (x) => x.res)), [ 'unknown' ]);
eq('nothing measured', uniq(map(active_judge(null, TESTS), (x) => x.res)), [ 'unknown' ]);

/* ================================================ the causes */
let row = (src, ans, n, stop, more) => ({ src, watched: true, ans, n, stop, link: 0, ...(more ?? {}) });
let O = (rows, more) => ({ from: 0, end: 90000, watch_s: 30000, gap_s: 0, nq: { rep: 0, link: 0 }, rows, ...(more ?? {}) });
let L24 = { h: 24, port_stall: 0, link: 0, loss: 0, load: 0 };
let V = (R) => { let m = {}; for (let x in causes(R).list) m[x.c] = x.v; return m; };
eq('nothing measured: nothing known', uniq(values(V({}))), [ 'unknown' ]);
eq('test 2: three times', V({ obs: O([ row('out', 'ok', 14, 3) ]) }).cut_out, 'confirmed');
eq('test 2: once', V({ obs: O([ row('out', 'ok', 14, 1) ]) }).cut_out, 'likely');
eq('never in 20', V({ obs: O([ row('out', 'ok', 20, 0) ]) }).cut_out, 'excluded');
let good = active_judge({ tests: { a3: keep(3, 0), a11: keep(20, 0) } }, [ 'a3', 'a11' ]), ill = active_judge({ tests: { a3: keep(3, 1), a11: keep(20, 5) } }, [ 'a3', 'a11' ]);
eq('good tests do not exclude the case from outside', [ V({ active: good }).cut_out, V({ active: good }).cut_home ], [ 'unknown', 'excluded' ]);
eq('5 of 20 cut', [ V({ active: ill }).cut_out, V({ active: ill }).cut_home ], [ 'unknown', 'confirmed' ]);
eq('late answers', V({ obs: O([ row('home', 'late', 3, 3) ]) }).no_answer, 'confirmed');
eq('gone without a question', [ V({ obs: O([], { nq: { rep: 3, link: 0 } }) }).silent_cut, V({ obs: O([]) }).silent_cut, V({ obs: O([], { end: 3600 }) }).silent_cut ], [ 'confirmed', 'excluded', 'unknown' ]);
let qk = quick_judge(D0());
eq('a clean quick check and a quiet day', map([ 'router_block', 'home_port', 'cable', 'loss', 'load' ], (k) => V({ quick: qk, log: L24 })[k]), [ 'excluded', 'excluded', 'excluded', 'excluded', 'excluded' ]);
eq('... a quiet hour says less', map([ 'home_port', 'cable', 'loss', 'load' ], (k) => V({ quick: qk, log: { ...L24, h: 1 } })[k]), [ 'unknown', 'unknown', 'unknown', 'unknown' ]);
eq('one bad quick check never confirms', filter(values(V({ quick: quick_judge({ ...D0(), up: [], tx: { lan1: 1, lan2: 1 }, cpu: 99 }), log: L24 })), (v) => v == 'confirmed'), []);
let H = (tests, obs) => causes({ active: active_judge({ tests }, keys(tests)), obs }).helper;
eq('a helper: not known without A6 / A7', [ H({}).prevent, H({}).shorten ], [ 'unknown', 'unknown' ]);
eq('a helper: measured', [ H({ a6: keep(20, 0), a11: keep(20, 6) }).prevent, H({ a7: { n: 1, runs: [ { cut_ms: 1000, first_ms: 45 } ] } }, O([ row('out', 'ok', 5, 3, { back: 14 }) ])).shorten ], [ 'yes', 'yes' ]);

/* ================================================ the test channel is nobody's */
let evs = [], NOW = time();
let CFG = { interval: 10, err_cooldown: 60, warn_window: 900, peer: { role: 'off' }, querier: { mode: 'backup' }, tvport: { ports: [] },
	iptv: { quality: true, names: true, dhcp: false, dec_labels: {}, channels: { [A]: 'TV A' }, min_kbps: 500, stall_after: 2, idle_after: 60, off_after: 15,
		dip_pct: 40, svc_kbps: 3000, igmp: true, igmp_query: true, vlan: 10, sample_interval: 1, q_warn: 1, q_fail: 30, q_gap: 500, q_repeat: 3, df_warn: 100 } };
let emit = (lvl, area, src, type, d, ts) => push(evs, { ts: ts ?? time(), lvl, area, src, type, d: d ?? {} }), heard = [];
iptv_init({ cfg: CFG, emit, recent_level: () => 'ok', events: () => evs, save_events: () => null, querier_none: () => false, querier_query: () => null, querier_router: () => false,
	test_chan, test_mac: () => 'aa:bb:cc:00:00:01', jrn_new: (e) => push(heard, e) });
tvtest_init({ cfg: CFG, emit, events: () => evs });
tsq.proc = { pid: () => 77 }; tsq.started = NOW - 9000; igq.pid = 77; igq.ans = { ok: 1, late: 0, miss: 0, other: 0 };
let jn = 0, rd = (cc, more) => {
	fs.writefile(TSQ_STATE, sprintf('%J', { pid: 77, ts: time(), up: 9000, drops: 0,
		groups: [ { grp: A, id: 1, age: 900, idle: 0, kbps: 9000, cc: 0, lost: 0, tei: 0, gaps: 0, av: 'video' },
			{ grp: X, id: 2, age: 900, idle: 0, kbps: 9000, cc, lost: cc, tei: 0, gaps: 0, av: 'video' } ],
		igmp: { gen: 0, gen_age: -1, ans: { ok: 1, late: 0, miss: cc ? 3 : 0, other: 0, miss_grp: X, miss_age: 1 } },
		members: [ { mac: 'aa:bb:cc:00:00:01', ip: '0.0.0.0', age: 1, ver: 2, groups: [ { grp: X, age: 1 } ] }, { mac: 'aa:bb:cc:00:00:02', ip: '192.0.2.7', age: 1, ver: 2, groups: [ { grp: A, age: 1 } ] } ],
		jrn: map([ [ 'R', X ], [ 'L', X ], [ 'Q', X ], [ 'R', A ] ], (e, i) => ({ s: jn + i + 1, w: NOW, k: e[0], grp: e[1], h: 1, ...(e[0] == 'Q' ? { mr: 10 } : {}) })), joins: [ { s: jn + 1, w: NOW, grp: X, ms: 9000 } ] }));
	jn += 4;
	tsm_read();
};
T.win = [ { grp: X, from: NOW - 100, to: null } ];
rd(0); rd(40);
eq('no loss, no stream, no decoder, no missed answer', [ evs, map(tsq.flow.groups, (g) => g.grp), keys(mem.hosts), length(igq.ans_wait) ], [ [], [ A ], [ 'aa:bb:cc:00:00:02' ], 0 ]);
eq('nor in the journal', [ uniq(map(tsq.jrn, (e) => e.grp)), uniq(map(heard, (e) => e.grp)), length(tsq.join_q) ], [ [ A ], [ A ], 0 ]);
/* a decoder switches to it: from now on a channel, without the errors of before */
T.win[0].to = NOW - 50;
rd(40);
eq('taken by a decoder: a stream again, no loss of before', [ filter(evs, (e) => e.type == 'ts_errors'), length(tsq.flow.groups) ], [ [], 2 ]);
rd(80);
eq('its losses count now', length(filter(evs, (e) => e.type == 'ts_errors')), 1);

/* a freeze while a test runs is noted as such */
let e1 = { area: 'iptv', type: 'stream_stall', d: {} }, e2 = { area: 'iptv', type: 'stream_stall', d: {} };
tvtest_mark(e1); T.run = { what: 'active' }; tvtest_mark(e2); T.run = null;
eq('a freeze during a test', [ e1.d.test, e2.d.test ], [ null, 1 ]);

/* the filter: the data of the test channel only, its entries end by themselves */
let ft = filter_text('isp_tester_t1', 'eth1', 10, false, [ X ], 60);
ok('the rule', match(ft, /iifname "eth1" ether type 8021q vlan id 10 ip daddr @g ip protocol udp counter drop/) && match(ft, /239\.9\.1\.9 timeout 60s/));

/* the results: the parts of one day are one, five are kept, no address in them */
T.recs = [];
record('quick', { ts: NOW, res: qk });
record('active', { ts: NOW, res: good });
eq('one result', map(T.recs, (x) => [ length(x.quick.res), length(x.active.res) ]), [ [ 8, 2 ] ]);
/* A8 by itself after that: A3 and A11 still count, a run without a stream changes nothing */
record('active', { ts: NOW + 5, res: active_judge({ tests: { a8: { n: 1, runs: [ { gq: [ 5 ], cut_ms: 200000, limit_ms: 360000 } ] } } }, [ 'a8' ]) });
record('active', { ts: NOW + 9, res: active_judge({ reason: 'no_stream', tests: {} }, [ 'a3' ]) });
let last = tvtest_out().active;
eq('the last result of each test', map(last.res, (x) => [ x.id, x.res, x.ts ]), [ [ 'a3', 'ok', NOW ], [ 'a8', 'ok', NOW + 5 ], [ 'a11', 'ok', NOW ] ]);
eq('the conclusion goes by them', filter(T.recs[length(T.recs) - 1].causes.list, (x) => x.c == 'cut_home')[0].v, 'excluded');
for (let i = 0; i < 7; i++) record('quick', { ts: NOW, res: qk });
eq('at most five', length(T.recs), 5);
let etc = getenv('ISP_TESTER_ETC') || '/etc/isp-tester', txt = fs.readfile(`${etc}/tvtest.json`) ?? '';
ok('written, no address in it', length(json(txt).list) == 5 && !match(txt, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|([0-9a-f]{2}:){5}/));

eq('texts', [ event_text({ type: 'iptv_test', d: { op: 'end', what: 'quick', ok: 6, problem: 1, unknown: 1 } }, 'en'), event_text({ type: 'iptv_test', d: { op: 'start', what: 'obs' } }, 'pl') ],
	[ 'IPTV test - quick check: finished, OK: 6, problem: 1, undetermined: 1', 'Test IPTV - obserwacja: start' ]);

done('test_tvtest');
