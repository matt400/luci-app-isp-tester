'use strict';

/* review 28: a step of the clock is no helper that hangs (lib/iptv.uc, tsm_read) */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { iptv_init, tsq, tsm_read, TSQ_STATE } from '../../root/usr/share/isp-tester/lib/iptv.uc';

iptv_init({
	cfg: { interval: 10, warn_window: 900, err_cooldown: 300, iptv: { channels: {}, dec_labels: {}, min_kbps: 500, names: true } },
	emit: () => null, recent_level: () => 'ok', events: () => [], save_events: () => null,
	querier_none: () => false, querier_query: () => null, querier_router: () => false
});

const PID = 99999999;      /* no such process: tsm_stop() may signal it */
function state(ts) { fs.writefile(TSQ_STATE, sprintf('%J', { pid: PID, ts, up: 200, drops: 0, groups: [], nonts: [] })); }
function helper() {
	tsq.proc = { pid: () => PID };
	tsq.started = time() - 200;
	tsq.err = null;
}

/* the clock goes ahead by an hour: the file, written less than a second ago,
 * is dated an hour back */
helper();
state(time() - 3610);
tsq.started = time() - 3800;
tsq.r_ts = time() - 3620;      /* the read before the step */
tsm_read();
ok('a step of the clock does not stop the helper', tsq.proc != null);
eq('nor call it stalled', tsq.err, null);
state(time());
tsm_read();
ok('and it is read on', tsq.proc != null && tsq.err == null && tsq.flow != null);

/* a helper that really hangs: the same writing at every read */
helper();
state(time() - 45);
tsm_read(); tsm_read();
eq('no new writing for 45 s', tsq.err, 'helper_stalled');
ok('not stopped yet', tsq.proc != null);
state(time() - 120);
tsq.r_ts = time() - 120;
tsm_read();
ok('stopped after 90 s', tsq.proc == null);

done('review28_07');
