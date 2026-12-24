'use strict';

/* review round 28: notifications, the second router, the texts sent */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { eq, ok, done } from './t.uc';
import { VARDIR } from '../../root/usr/share/isp-tester/lib/common.uc';
import { event_msg } from '../../root/usr/share/isp-tester/lib/messages.uc';
import { boot_init, run_start, restated } from '../../root/usr/share/isp-tester/lib/boot.uc';
import { notif, notify_init, notify_queue, notify_known, notify_flush } from '../../root/usr/share/isp-tester/lib/notify.uc';
import { peer, peer_init, peer_out_save, peer_out_load, peer_hb, peer_event, peer_reboot_mark, peer_save, peer_load, peer_tick } from '../../root/usr/share/isp-tester/lib/peer.uc';

let T = time(), evs = [];
let ev = (lvl, area, src, type, d, more) => ({ ts: T, lvl, area, src, type, d: d ?? {}, ...(more ?? {}) });
let sent = () => map(notif.pending, (p) => p.e.type);
let reset = () => { notif.pending = []; notif.open = {}; notif.cut = notif.skipped = notif.last = 0; notif.busy = notif.force = false; };

/* ---- the request is made by a process of its own: its connect() waits for the
 * name and the connection, and the collector measured nothing meanwhile.
 * (a stand-in for ucode-mod-uclient; needs the real uloop. The address is
 * this machine: when uclient-fetch / wget is taken instead, nothing leaves it) */
let F = (n) => `${VARDIR}/ucl.${n}`;
fs.writefile(`${VARDIR}/uclient.uc`, `let fs = require('fs');
return { new: (url, auth, cb) => ({ ssl_init: () => true, set_timeout: () => true,
	connect: () => { fs.writefile('${F('pid')}', fs.readlink('/proc/self')); return fs.stat('${F('down')}') == null; },
	free: () => null, status: () => ({ status: 200 }), read: () => null,
	request: (m, o) => { fs.writefile('${F('body')}', o.post_data); global.ucl_t = require('uloop').timer(20, () => { cb.header_done(); cb.data_eof(); }); return true; } }) };`);
push(REQUIRE_SEARCH_PATH, `${VARDIR}/*.uc`);
let N = { enabled: true, service: 'webhook', url: 'http://127.0.0.1:9/', min_level: 'warn', cooldown: 30, lang: 'en' };
notify_init({ cfg: { notify: N }, hostname: 'r' });
let me = fs.readlink('/proc/self'), real = type(uloop.task) == 'function' && !getenv('ISP_TESTER_CONFIG');
let wait = () => {
	let n = 0, t;
	t = uloop.timer(20, () => { if (notif.busy && ++n < 250) t.set(20); else uloop.end(); });
	uloop.run();
};
if (real) {
	uloop.init();
	notify_queue(ev('err', 'wan', 'wan', 'wan_down'));
	notify_flush(true);
	ok('the collector goes on at once', notif.busy);
	wait();
	ok('another process connects', fs.readfile(F('pid')) != null && fs.readfile(F('pid')) != me);
	eq('sent', [ notif.busy, length(notif.pending), notif.via ], [ false, 0, 'uclient' ]);
	/* no connection: not tried with uclient-fetch, whose command line shows the token */
	fs.writefile(F('down'), '1');
	notify_queue(ev('err', 'wan', 'wan', 'wan_down'));
	notify_flush(true);
	wait();
	eq('no Internet: waits', [ notif.last_err, length(notif.pending), notif.busy ], [ 'connect', 1, false ]);
	fs.unlink(F('down'));

	/* ---- 25 waiting, more come in while they are sent: those were not left out */
	reset();
	for (let i = 0; i < 25; i++) notify_queue(ev('err', 'wan', `s${i}`, 'target_fail'));
	notify_flush(true);
	for (let i = 0; i < 3; i++) notify_queue(ev('err', 'wan', `n${i}`, 'target_fail'));
	wait();
	eq('sent, and the three new ones wait', [ map(notif.pending, (p) => p.e.src), notif.skipped ], [ [ 'n0', 'n1', 'n2' ], 0 ]);

	/* ---- a fault that turned out to be none while it waited */
	reset();
	let st = ev('err', 'iptv', 'stream', 'stream_stall', { up: 'unknown' }, { host: 'r2' });
	notify_queue(st);
	notify_queue(ev('err', 'ports', 'lan2', 'link_down', { dev: 'lan2' }));
	st.lvl = 'info'; st.d.main = 'svc';
	notify_flush(true);
	wait();
	let body = fs.readfile(F('body')) ?? '';
	ok('the freeze that was a standby fetch is not sent, the rest is', index(body, 'STREAM') < 0 && index(body, 'lan2') > 0);
	notify_queue(ev('info', 'iptv', 'stream', 'stream_lost', { dur: 60, main: 'svc' }, { host: 'r2' }));
	eq('nor its end', sent(), []);

	reset();
	let dn = ev('err', 'ports', 'lan2', 'link_down', { dev: 'lan2' });
	notify_queue(dn);
	notify_queue(ev('warn', 'ports', 'lan2', 'link_up', { dev: 'lan2', dur: 40 }));
	dn.lvl = 'info'; dn.d.peer = 'r2';
	notify_queue(ev('err', 'ports', 'lan2', 'link_down', { dev: 'lan2' }));
	fs.writefile(F('down'), '1');
	notify_flush(true);
	wait();
	eq('the pair is dropped, a later fault of the port stays', sent(), [ 'link_down' ]);
	notify_queue(ev('warn', 'ports', 'lan2', 'link_up', { dev: 'lan2', dur: 40 }));
	eq('... and so does its end', sent(), [ 'link_down', 'link_up' ]);
}
for (let w in [ 'off', 'svc', 'zap', 'reboot' ]) for (let l in [ 'en', 'pl' ])
	ok(`explained by the main router (${w}, ${l})`, match(event_msg(ev('info', 'iptv', 'stream', 'stream_lost', { dur: 60, main: w }), l), /not an outage|nie awaria/));

/* ---- decoders fetching data in standby are no end of a freeze */
reset();
notify_queue(ev('err', 'iptv', 'stream', 'stream_stall'));
notif.pending = [];
notify_queue(ev('info', 'iptv', 'stream', 'stream_off', { svc: 1, dur: 300 }));
eq('a standby fetch over: not "the stream is back"', sent(), []);
notify_queue(ev('info', 'iptv', 'stream', 'stream_start'));
eq('the stream is', sent(), [ 'stream_start' ]);

/* ---- settings saved during a maintenance: its fault was not sent, so neither is the end */
boot_init({ cfg: {}, events: () => evs, uptime_s: () => 90000, ntp: () => ({}), targets: () => ({}), wansess: () => ({}) });
run_start({ started: T - 600, why: 'stopped' });
for (let x in [ [ 'in a maintenance', { m: 1 }, 0 ], [ 'at the router\'s start', { lvl: 'info' }, 0 ], [ 'an ordinary fault', {}, 1 ] ]) {
	reset();
	evs = [ { ...ev('err', 'iptv', 'proxy', 'proxy_down', { name: 'igmpproxy' }), ts: T - 60, ...x[1] } ];
	notify_known(restated(ev('err', 'iptv', 'proxy', 'proxy_down', { name: 'igmpproxy' })));
	notify_queue(ev('warn', 'iptv', 'proxy', 'proxy_up', { name: 'igmpproxy', dur: 60 }));
	eq(`logged ${x[0]}: its end`, length(notif.pending), x[2]);
}

/* ---- texts: the same as in the web UI */
let gw = (type, d, l) => event_msg(ev('err', 'wan', 'gateway', type, { host: '192.0.2.1', ...d }), l);
eq('the gateway by its name', [ gw('target_fail', { loss: 100 }, 'en'), gw('target_fail', { loss: 100 }, 'pl') ],
	[ 'ISP gateway (192.0.2.1): not responding (100% loss)', 'Brama operatora (192.0.2.1): nie odpowiada (100% strat)' ]);
eq('one bad reading: how long is not known', gw('target_ok', { dur: 30, read_s: 30 }, 'en'), 'ISP gateway (192.0.2.1): OK again at the next reading');
eq('else how long', gw('target_ok', { dur: 300 }, 'en'), 'ISP gateway (192.0.2.1): OK again after 5m00s');

/* ---- the sending router: what waits is the timeline's own entry */
let P = { interval: 10, warn_window: 900, peer: { role: 'send', port: 1, host: '192.0.2.1' } }, out = [];
peer_init({ cfg: P, hostname: 'r2', started: () => T - 3600, events: () => evs, save_events: () => null, store_event: () => null,
	emit: (lvl, area, src, type, d) => push(out, { lvl, type }), maint_on: () => true, maint_until: () => T + 600, isp_side: (dev, area) => area == 'wan' || dev == 'wan' });
evs = [ { ...ev('warn', 'system', 'router', 'router_reboot', { boot: T - 5000 }), ts: T - 5000, _fix: [ 'ts', 'd.boot' ] } ];
peer.out = [ { q: 1, e: evs[0] } ];
peer_out_save();
peer.out = [];
peer_out_load();
evs[0].ts += 7000;
eq('the clock set after a restart of the monitor: sent with the right time', peer.out[0]?.e?.ts, T + 2000);

/* ---- its status is never too long for the main router */
let long = 'Dekoder w sypialni na piętrze (drugi telewizor)';
let ports = [], decs = [];
for (let i = 1; i <= 8; i++) push(ports, { dev: `lan${i}`, label: long, up: true, speed: 1000, level: 'ok' });
for (let i = 1; i <= 4; i++) push(decs, { label: long, port: `lan${i}`, present: false, off: true });
let hb = peer_hb('warn', { state: 'playing', kbps: 12345, level: 'ok', decoders: decs }, ports);
ok('at most 1200 bytes', length(sprintf('%J', hb)) <= 1200);
ok('with the decoders and most ports', length(hb.iptv.dec) == 4 && length(hb.ports) >= 6);

/* ---- the main router */
P.peer.role = 'receive';
evs = [ { ...ev('err', 'wan', 'wan', 'link_down', { dev: 'wan' }), ts: T - 100 }, { ...ev('err', 'ports', 'lan2', 'link_down', { dev: 'lan2' }), ts: T - 100 },
	{ ...ev('warn', 'ports', 'lan2', 'link_up', { dev: 'lan2' }), ts: T - 50 }, { ...ev('warn', 'wan', 'wan', 'link_up', { dev: 'wan' }), ts: T - 40 } ];
peer_reboot_mark('r2', { ts: T - 55, d: { last: T - 105 } }, null);
eq('a power cut: the line lost its link too, that is no restart of r2', map(evs, (x) => x.d.peer), [ null, 'r2', 'r2', null ]);

peer.sk = { send: () => 1 };
peer.peers = { r2: { name: 'r2', ep: 5, last: 3, seen: T - 300, online: true, iv: 10, hb: { lvl: 'ok', maint: T + 600 } } };
eq('silent in its maintenance', peer_tick(null).level, 'ok');
peer.peers = {};
peer_load();
eq('... also after a restart here', peer_tick(null).level, 'ok');

done('test_review28_05');
