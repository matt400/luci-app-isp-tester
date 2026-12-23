'use strict';

/* review round 28, second pass: notifications and their texts */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { eq, ok, done } from './t.uc';
import { VARDIR } from '../../root/usr/share/isp-tester/lib/common.uc';
import { event_msg } from '../../root/usr/share/isp-tester/lib/messages.uc';
import { notif, notify_init, notify_queue, notify_flush, notify_save, notify_load, notify_line } from '../../root/usr/share/isp-tester/lib/notify.uc';
import { peer_init, peer_explain } from '../../root/usr/share/isp-tester/lib/peer.uc';

let T = time();
let ev = (lvl, area, src, type, d, more) => ({ ts: T, lvl, area, src, type, d: d ?? {}, ...(more ?? {}) });
let reset = () => { notif.pending = []; notif.open = {}; notif.cut = notif.skipped = notif.last = 0; notif.busy = notif.force = false; notif.via = null; };

/* a stand-in for ucode-mod-uclient: what it does is in the file "how" - an
 * HTTP status or "hang" (needs the real uloop) */
let F = (n) => `${VARDIR}/uclb.${n}`;
fs.writefile(`${VARDIR}/uclient.uc`, `let fs = require('fs'), how = () => trim(fs.readfile('${F('how')}'));
return { new: (url, auth, cb) => ({ ssl_init: () => true, set_timeout: () => true,
	connect: () => {
		fs.writefile('${F('pid')}', fs.readlink('/proc/self'));
		if (how() == 'hang') for (let i = 0; i < 200; i++) sleep(100);
		return true;
	},
	free: () => null, status: () => ({ status: +how() }), read: () => null,
	request: (m, o) => { global.ucl_t = require('uloop').timer(20, () => { cb.header_done(); cb.data_eof(); }); return true; } }) };`);
push(REQUIRE_SEARCH_PATH, `${VARDIR}/*.uc`);
let N = { enabled: true, service: 'webhook', url: 'http://127.0.0.1:9/secret', min_level: 'warn', cooldown: 300, lang: 'en' };
notify_init({ cfg: { notify: N }, hostname: 'r' });
let wait = (ms, until) => {
	let n = 0, t;
	t = uloop.timer(20, () => { n += 20; if (n < ms && !until()) t.set(20); else uloop.end(); });
	uloop.run();
	return n;
};
let send = (how) => {
	reset();
	fs.unlink(F('pid'));
	fs.writefile(F('how'), how);
	notify_queue(ev('err', 'wan', 'wan', 'wan_down'));
	notify_flush(true);
};
if (type(uloop.task) == 'function' && !getenv('ISP_TESTER_CONFIG')) {
	uloop.init();
	/* "too many requests" on the first try: not again with uclient-fetch, whose
	 * command line shows the token or the topic */
	send('429');
	wait(5000, () => !notif.busy);
	eq('refused by the server: waits for the next try', [ notif.last_err, length(notif.pending) ], [ 429, 1 ]);
	send('200');
	wait(5000, () => !notif.busy);
	eq('... with the module', [ notif.via, length(notif.pending) ], [ 'uclient', 0 ]);

	/* settings saved while a message waits for its connection (an outage) */
	send('hang');
	wait(5000, () => fs.stat(F('pid')) != null);
	notify_save();
	let pid = fs.readfile(F('pid')), t0 = time();
	notif.last = 0;
	notify_load([]);
	ok('the next run sends it within a minute, not after the cooldown', notif.last <= T - 240 + 5 && notif.last > T - 260);
	system(`kill ${pid}`);
	ok('the process ends at once when told to', wait(2500, () => fs.stat(`/proc/${pid}`) == null) < 2000);
	/* ... without an answer: noticed, not after 75 s */
	ok('no answer: the queue goes on', wait(12000, () => !notif.busy) < 12000);
	eq('nothing is lost', notif.pending[0]?.e?.type, 'wan_down');
}

/* ---- texts: right for every number, and as much as the web UI says */
let pl = (type, d) => event_msg(ev('warn', 'ports', 'lan2', type, { dev: 'lan2', ...d }), 'pl');
eq('numbers', [ pl('drops', { n: 1 }), pl('drops', { n: 22, room: 2 }), pl('port_pause', { rx: 5, tx: 1 }), pl('qdisc_drops', { kind: 'fq_codel', n: 3 }) ],
	[ 'lan2: odrzucone pakiety: 1', 'lan2: odrzucone pakiety: 22 (w tym z braku miejsca w przełączniku: 2)',
	'lan2: ramki pause - odebrane: 5, wysłane: 1 (sterowanie przepływem: jedna strona nie nadąża)',
	'lan2: własna kolejka routera (fq_codel) odrzuciła pakiety: 3' ]);
ok('collisions', index(pl('duplex_mismatch', { n: 2 }), 'lan2: kolizje na łączu full duplex: 2 - ') == 0);
for (let x in [ [ 'en', 'this host, not the line' ], [ 'pl', 'to ten host, nie łącze' ] ]) {
	ok(`only this target (${x[0]})`, index(event_msg(ev('warn', 'wan', '1.1.1.1', 'target_fail', { loss: 100, others_ok: 2 }), x[0]), x[1]) > 0);
	ok(`every target (${x[0]})`, index(event_msg(ev('err', 'wan', '1.1.1.1', 'target_fail', { loss: 100 }), x[0]), x[1]) < 0);
}
ok('an entry of today: the time', match(notify_line({ e: ev('err', 'wan', 'wan', 'wan_down') }), /^[0-9]{2}:[0-9]{2}:[0-9]{2} INTERNET/));
ok('of another day: the date too', match(notify_line({ e: { ...ev('err', 'wan', 'wan', 'wan_down'), ts: T - 86400 } }), /^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} INTERNET/));

/* ---- a freeze both routers saw, this one's port overflowing: the same reason on both */
let mine = ev('err', 'iptv', 'stream', 'stream_stall', { who: 'link', link: 'wan', link_why: 'overflow' });
peer_init({ cfg: { peer: { role: 'receive' } }, hostname: 'r', events: () => [ mine ], save_events: () => null });
let its = ev('err', 'iptv', 'stream', 'stream_stall', {}, { host: 'r2' });
peer_explain(its);
eq('the port and what it was', [ its.d.mw, its.d.mlink, its.d.mlink_why ], [ 'link', 'wan', 'overflow' ]);
ok('not "cable or plug"', index(event_msg(its, 'en'), 'cable') < 0);

done('test_review28b_05');
