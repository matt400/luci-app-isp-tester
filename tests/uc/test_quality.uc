'use strict';

/* MDI, TR 101 290 and channel change times from the helper (B1-B3) */

import { eq, ok, done } from './t.uc';
import { quality_more, tsq_recent_reason, JIT_SETTLE, zap_stats, pct, tsq, iptv, iptv_init } from '../../root/usr/share/isp-tester/lib/iptv.uc';

let evs = [];
iptv_init({ cfg: { interval: 10, warn_window: 900, iptv: { df_warn: 100, channels: {}, dec_labels: {} } },
	emit: (lvl, area, src, type, d) => push(evs, { lvl, type, d }), events: () => [] });
iptv.state = 'playing';
const T = 1800000000, G = '239.1.1.1';
let z0 = { pat: 0, pmt: 0, pcr_gap: 0 };

quality_more({ grp: G, kbps: 8000, df: [ 12, 15, 9, 14, 11 ], mlr: [ 0, 0, 0, 0, 0 ] }, z0, T);
eq('an even stream: nothing', evs, []);
quality_more({ grp: G, kbps: 8000, df: [ 12, 260, 9, 310, 11 ], mlr: [ 0, 0, 0, 0, 0 ] }, z0, T);
eq('two seconds of DF over 100 ms, no loss: delivery jitter', map(evs, (e) => [ e.type, e.d.df, e.d.secs ]), [ [ 'stream_jitter', 310, 2 ] ]);
evs = [];
quality_more({ grp: G, kbps: 8000, df: [ 400, 400 ], mlr: [ 0, 0 ] }, z0, T + 60);
eq('at most every 10 min per channel', evs, []);
quality_more({ grp: '239.1.1.2', kbps: 8000, df: [ 400, 400 ], mlr: [ 3, 0 ] }, z0, T);
eq('with lost packets it is a loss (ts_errors), not jitter', evs, []);
quality_more({ grp: '239.1.1.3', kbps: 8000, df: [ 400 ], mlr: [ 0 ] }, z0, T);
eq('one second is not enough', evs, []);
quality_more({ grp: '239.1.1.10', age: JIT_SETTLE - 20, kbps: 8000, df: [ 470, 130 ], mlr: [ 0, 0 ] }, z0, T);
eq('a channel just zapped to (its start burst) is not jitter', evs, []);
quality_more({ grp: '239.1.1.10', age: JIT_SETTLE + 5, kbps: 8000, df: [ 470, 130 ], mlr: [ 0, 0 ] }, z0, T);
eq('the same channel watched for a while is', map(evs, (e) => e.type), [ 'stream_jitter' ]);
evs = [];
tsq.q_recent = { stream_jitter: time() };
eq('reason after a jitter with nothing lost: no "picture errors"', tsq_recent_reason(), 'ts_jitter');
tsq.q_recent.ts_errors = time();
eq('lost packets come first', tsq_recent_reason(), 'ts_errors');
tsq.q_recent = { ts_errors: time() - 3600 };
eq('an old one (or one read back from the log) is told apart', tsq_recent_reason(), 'ts_quality');
tsq.q_recent = null;
iptv.state = 'stalled';
quality_more({ grp: '239.1.1.4', kbps: 8000, df: [ 400, 400 ], mlr: [ 0, 0 ] }, z0, T);
eq('not while the stream is stopped (a freeze is logged as one)', evs, []);
iptv.state = 'playing';

quality_more({ grp: '239.1.1.5', kbps: 8000, df: [], mlr: [] }, { pat: 1, pmt: 0, pcr_gap: 0 }, T);
eq('PAT missing: TR 101 290 priority 1', map(evs, (e) => [ e.type, e.d.prio, e.d.pat ]), [ [ 'tr290', 1, 1 ] ]);
evs = [];
quality_more({ grp: '239.1.1.6', kbps: 8000, df: [], mlr: [] }, { pat: 0, pmt: 0, pcr_gap: 4 }, T);
eq('PCR gaps: priority 2', map(evs, (e) => [ e.type, e.d.prio ]), [ [ 'tr290', 2 ] ]);
evs = [];
let ac = { pat: 0, pmt: 0, pcr_gap: 0, pcr_ac: 2886 };
quality_more({ grp: '239.1.1.7', kbps: 8000, df: [], mlr: [], tr: { pcr_mode: 'vbr', pcr_ac: 2886 } }, ac, T);
quality_more({ grp: '239.1.1.8', kbps: 8000, df: [], mlr: [], tr: { pcr_ac: 2886 } }, ac, T);
eq('PCR accuracy of a variable-rate stream (or not known): not applicable, no event', evs, []);
quality_more({ grp: '239.1.1.9', kbps: 8000, df: [], mlr: [], tr: { pcr_mode: 'cbr', pcr_ac: 5 } }, { pat: 0, pmt: 0, pcr_gap: 0, pcr_ac: 5 }, T);
eq('PCR accuracy of a constant-rate stream: priority 2', map(evs, (e) => [ e.type, e.d.prio, e.d.pcr_ac ]), [ [ 'tr290', 2, 5 ] ]);

/* channel changes */
eq('median, p95', [ pct([ 100, 300, 200, 900, 400 ], 0.5), pct([ 100, 300, 200, 900, 400 ], 0.95) ], [ 300, 900 ]);
tsq.zaps = [ { ts: T, ms: 400, pmt: 700 }, { ts: T, ms: 500, pmt: null }, { ts: T, ms: 300, pmt: 650 } ];
eq('zap times', zap_stats(null), { n: 3, med: 400, p95: 500, pmt_n: 2, pmt_med: 700, pmt_p95: 700 });
eq('no channel changes', zap_stats(T + 10), null);

/* ---- the clock set back: the next jitter is not held back until it caught up */
evs = [];
quality_more({ grp: '239.1.1.20', kbps: 8000, df: [ 400, 400 ], mlr: [ 0, 0 ] }, z0, T + 90000);
quality_more({ grp: '239.1.1.20', kbps: 8000, df: [ 400, 400 ], mlr: [ 0, 0 ] }, z0, T);
eq('logged after a step back', length(evs), 2);

done('test_quality');
