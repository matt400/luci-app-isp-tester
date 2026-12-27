'use strict';

/* luci-app-isp-tester: notifications (see ../collector.uc); init(ctx) gives it cfg and the host name */

import * as uloop from 'uloop';
import { FETCH, VARDIR, now, write_atomic } from './common.uc';
import { urlenc } from './parsers.uc';
import { tstamp, MSG, event_msg } from './messages.uc';
import * as fs from 'fs';

let C = null;
let notif = { pending: [], cut: 0, skipped: 0, last: 0, busy: false, force: false, last_ok: null, last_fail: null, last_err: null, open: {} };

function notify_init(ctx) { C = ctx; }

/* recoveries are sent too, so a "down" message is always followed by "back";
 * only when the fault itself was sent (same area + source), so e.g. a decoder
 * port coming up or a target recovering from an unsent warning stays quiet.
 * Each recovery lists the faults it ends: several faults share one source
 * (IPv6: the session, the prefix, the route and the ping; the SFP module:
 * no light, weak, alarm, gone), and one "open" flag per source let the end
 * of an unsent one ("IPv6 interface up again") take the place of the end of
 * the one that was sent ("IPv6 back"), which then never came. */
const RECOVERY = { wan_up: [ 'wan_down' ], stream_resume: [ 'stream_stall' ], port_resume: [ 'port_stall' ], stream_lost: [ 'stream_stall' ],
	stream_off: [ 'stream_stall' ], link_up: [ 'link_down' ], wan_if_up: [ 'wan_if_down' ], proxy_up: [ 'proxy_down' ],
	target_ok: [ 'target_fail', 'target_degraded' ], dev_present: [ 'dev_missing' ], peer_back: [ 'peer_lost' ],
	bufferbloat_ok: [ 'bufferbloat' ], v6_up: [ 'v6_down' ], v6_if_up: [ 'v6_if_down' ], v6_pd_back: [ 'v6_pd_lost' ],
	v6_route_back: [ 'v6_no_route' ], dns_ok: [ 'dns_fail' ], dns_server_ok: [ 'dns_server_bad' ],
	igmp_noquery_ok: [ 'igmp_noquery' ], igmp_no_querier_ok: [ 'igmp_no_querier' ], sfp_los_ok: [ 'sfp_los' ], sfp_rx_drop_ok: [ 'sfp_rx_drop' ],
	sfp_alarm_ok: [ 'sfp_alarm' ], sfp_gone_ok: [ 'sfp_gone' ], cpu_high_ok: [ 'cpu_high' ], mem_low_ok: [ 'mem_low' ],
	conntrack_full_ok: [ 'conntrack_full' ], /* settings saved during a freeze: the next run sees the stream start */
	stream_start: [ 'stream_stall' ], ntp_sync: [ 'ntp_unsync', 'ntp_off' ],
	uplink_silent_ok: [ 'uplink_silent' ], lan_noinet_ok: [ 'lan_noinet' ], path_mtu_ok: [ 'path_mtu' ] };

/* a fault the run before this one logged (and sent), found again after Save &
 * Apply: not sent again, but its end is - "back" never came after settings
 * were saved during an outage. e: the entry of that run - one logged during a
 * maintenance or the router's start was not sent, and "back" alone was */
function notify_known(e) {
	let n = C.cfg.notify;
	if (!n.enabled || e.host || e.m || RECOVERY[e.type]) return;
	if (e.lvl == 'err' || (e.lvl == 'warn' && n.min_level == 'warn'))
		notif.open[`|${e.area}|${e.src}|${e.type}`] = true;
}

function notify_queue(e) {
	let n = C.cfg.notify;
	if (!n.enabled) return;
	let key = `${e.host ?? ''}|${e.area}|${e.src}`;
	/* (decoders fetching data in standby are no channel that is back) */
	let ends = ((e.type == 'stream_start' || e.type == 'stream_off') && e.d?.svc) ? null : RECOVERY[e.type], want = false;
	if (ends) {
		for (let t in ends) {
			if (notif.open[`${key}|${t}`]) want = true;
			/* also during maintenance: the fault is over, so a later, unrelated
			 * recovery of the same source does not send a stray "back" */
			delete notif.open[`${key}|${t}`];
		}
	}
	/* during maintenance (the user works on the network): nothing is sent */
	if (e.m) return;
	if (!ends) {
		want = (e.lvl == 'err') || (e.lvl == 'warn' && n.min_level == 'warn');
		if (want) notif.open[`${key}|${e.type}`] = true;
		/* a TV test that ended (off by default); nothing has to follow it */
		if (e.type == 'iptv_test') want = !!n.tests && e.d?.op == 'end' && e.d.what != 'fault';
	}
	if (!want) return;
	/* the entry itself, written out when it is sent: its time (and what it
	 * says) may still be put right - the clock set after a reboot, a freeze
	 * found to be the cable. The message kept the wrong time of day */
	push(notif.pending, { e });
	if (length(notif.pending) > 25) {
		/* the oldest are dropped; counted, so a send in progress removes the right ones */
		let cut = length(notif.pending) - 25;
		notif.pending = slice(notif.pending, cut);
		notif.cut += cut;
		notif.skipped += cut;
	}
}

/* one waiting entry as a line of the message: its time, with the date when it is
 * not of today (an outage over midnight, sent when it was over) */
function notify_line(p) {
	if (p.txt) return p.txt;
	let t = tstamp(p.e.ts);
	return `${substr(t, (substr(t, 0, 10) == substr(tstamp(now()), 0, 10)) ? 11 : 0)} ${event_msg(p.e, C.cfg.notify.lang)}`;
}

/* what waits for its cooldown (or for the Internet) at the end of a run: the
 * next one sends it. Save & Apply during an outage threw away "Internet
 * down" and everything after it */
const PEND = `${VARDIR}/notify.pending`;

/* no Internet (the usual reason): retry in a minute (or after the cooldown,
 * when it is shorter; a time "in the future" would let the next tick send at
 * once) */
function retry_at() { return now() - max(0, C.cfg.notify.cooldown - 60); }

function notify_save() {
	/* also with nothing waiting: which faults were sent and still go on, or
	 * their "back" was never sent after a Save & Apply (a WAN session or a
	 * second router that is down is not logged again by the next run) */
	if (!C.cfg.notify.enabled || (!length(notif.pending) && !length(notif.open))) return;
	/* (one on its way is cut or not: sent again in a minute, as after a failure,
	 * not after the whole cooldown - during an outage one mostly is) */
	let last = notif.busy ? retry_at() : notif.last;
	write_atomic(PEND, sprintf('%J', { last, open: notif.open, skipped: notif.skipped,
		pending: filter(notif.pending, (p) => p.e != null) }));
}

/* events: the timeline; an entry still in it is used as it is there now */
function notify_load(events) {
	let j;
	try { j = json(fs.readfile(PEND) || 'null'); } catch (e) { j = null; }
	fs.unlink(PEND);
	if (!C.cfg.notify.enabled || type(j?.pending) != 'array') return;
	let old = [];
	for (let p in j.pending) {
		if (type(p?.e?.ts) != 'int' || type(p.e.type) != 'string') continue;
		let e = p.e;
		for (let x in (events ?? []))
			if (x.ts == e.ts && x.type == e.type && x.src == e.src && x.host == e.host) { e = x; break; }
		push(old, { e });
	}
	notif.pending = [ ...old, ...notif.pending ];
	notif.skipped += (type(j.skipped) == 'int') ? j.skipped : 0;
	if (type(j.last) == 'int') notif.last = j.last;
	if (type(j.open) == 'object') for (let k in j.open) notif.open[k] = true;
}

/* what the settings lack to send anything: 'no_token', 'no_chat', 'no_url',
 * or null */
function notify_need(n) {
	if (n.service == 'telegram') return !n.token ? 'no_token' : !n.chat_id ? 'no_chat' : null;
	return match(n.url ?? '', /^https?:\/\/[^ \t\n]+$/) ? null : 'no_url';
}

/*
 * The address holds the secret (the Telegram bot token, the ntfy topic):
 * given to uclient-fetch it stood in its command line, which every process
 * on the router can read (ps, /proc/<pid>/cmdline). With the uclient module
 * of ucode (ucode-mod-uclient) the request is made without another command,
 * so it appears nowhere. Without the module - or when it does not work (an
 * exception, a crash) - uclient-fetch is used as before, with the body in a
 * file (--post-file). Not when the server refuses the message: the first "too
 * many requests" put the secret in the command line for good, and uclient-fetch
 * is the same library, its request is no other one.
 */
const CA_FILE = '/etc/ssl/certs/ca-certificates.crt';
let ucl = { mod: null, off: !!getenv('ISP_TESTER_CONFIG') };

function ucl_mod() {
	if (ucl.off) return null;
	if (ucl.mod == null) {
		try { ucl.mod = require('uclient'); }
		catch (e) { ucl.off = true; return null; }
	}
	return ucl.mod;
}

/*
 * The request itself, in a process of its own (uloop.task): the module looks
 * the name up and connects before connect() returns - during an outage up to
 * 15 s and more, every minute, in which the collector measured nothing.
 * Returns [ ok, err ], or null: the module cannot do it.
 */
function ucl_send(U, url, body, ctype) {
	let status = null, res = [ false, 'timeout' ];
	uloop.init();
	try {
		let cl = null;
		let end = (ok, err) => { res = [ ok, err ]; uloop.end(); };
		cl = U.new(url, null, {
			header_done: () => { try { status = cl.status()?.status; } catch (e) {} },
			/* the answer is not needed, but it must be read */
			data_read: () => {
				try { for (let i = 0; i < 64; i++) if (!length(cl.read() ?? '')) break; }
				catch (e) {}
			},
			data_eof: () => end(status >= 200 && status < 300, status),
			/* the module passes the callback object first, then the value */
			error: (cb, code) => end(false, `uclient ${code}`)
		});
		if (!cl) return null;
		/* (uloop's handler only ends its loop: a TERM while connect() waits was
		 * without effect, and the next run of the collector waited 5 s for this
		 * one to be gone) */
		signal('TERM', 'default');
		if (substr(url, 0, 6) == 'https:' && !cl.ssl_init({ ca_files: [ CA_FILE ], verify: true })) return null;
		cl.set_timeout(15000);
		/* no Internet: uclient-fetch could not connect either, and would show
		 * the address (the secret) in its command line */
		if (!cl.connect()) return [ false, 'connect' ];
		if (!cl.request('POST', { headers: { 'Content-Type': ctype, 'User-Agent': 'uclient-fetch' }, post_data: body })) return null;
		let timer = uloop.timer(30000, () => uloop.end());
		uloop.run();
		timer.cancel();
	}
	catch (e) { return null; }
	return res;
}

/* POST over the uclient module; done(ok, err) once, unusable() instead
 * when the module cannot do it. false: not started */
function post_ucl(url, body, ctype, done, unusable) {
	let U = ucl_mod();
	if (!U) return false;
	let task = null, timer = null, over = false;
	let end = (r) => {
		if (over) return;
		over = true;
		timer?.cancel();
		if (type(r) == 'array') { done(r[0], r[1]); return; }
		ucl.off = true;
		unusable();
	};
	try { task = uloop.task(() => ({ r: ucl_send(U, url, body, ctype) }), (m) => end(m?.r)); }
	catch (e) { task = null; }
	if (!task) return false;
	/* 75 s: longer than the look-up, the connect and the answer together. A
	 * process that ended without an answer (a crash in the module) is noticed
	 * before that: nothing was sent for those 75 s, every time again */
	let left = 15;
	timer = uloop.timer(5000, () => {
		if (task.finished() !== false) { end(null); return; }
		if (--left > 0) { timer.set(5000); return; }
		task.kill();
		end([ false, 'timeout' ]);
	});
	return true;
}

/* POST with uclient-fetch; the body (chat id, messages) in a file, not in
 * the command line */
function post_fetch(url, body, ctype, done) {
	if (!FETCH) return false;
	let f = `${VARDIR}/notify.body`;
	if (fs.writefile(f, body) == null) return false;
	/* (only root may read it; chmod is missing in older ucode builds) */
	try { fs.chmod(f, 0600); } catch (e) {}
	let args = [ '-q', '-T', '15', '-O', '/dev/null', `--post-file=${f}`, url ];
	/* without it the receiver gets JSON as a form-encoded body */
	if (ctype != 'application/x-www-form-urlencoded') splice(args, 5, 0, `--header=Content-Type: ${ctype}`);
	let proc = uloop.process(FETCH, args, getenv(), (code) => {
		fs.unlink(f);
		done(code == 0, code);
	});
	if (!proc) { fs.unlink(f); return false; }
	return true;
}

/* bytes of one message: Telegram refuses a text over 4096 characters (400),
 * ntfy makes a file of one over 4096 bytes. A long outage queued more than
 * that, and the same too long message was refused every minute for good */
const TEXT_MAX = 3800;

/* how many of the waiting lines go into one message (at least one) */
function notify_fit(lines, room) {
	let n = 0, size = 0;
	for (let l in lines) {
		size += length(l) + 1;
		if (n && size > room) break;
		n++;
	}
	return n;
}

/*
 * A fault still waiting (for the cooldown, for the Internet) that was found to
 * be none meanwhile - the second router's freeze was the decoder switched off,
 * the port that went down was the second router restarting: its level is
 * information now, and neither it nor its end is sent. One that was sent
 * already keeps its end.
 */
function notify_unneeded() {
	let gone = {}, kept = {};
	notif.pending = filter(notif.pending, (p) => {
		if (!p.e) return true;
		let key = `${p.e.host ?? ''}|${p.e.area}|${p.e.src}`, ends = RECOVERY[p.e.type];
		if (!ends) {
			let none = p.e.lvl == 'info' && p.e.type != 'iptv_test';
			(none ? gone : kept)[`${key}|${p.e.type}`] = true;
			return !none;
		}
		let of_gone = false, of_kept = false;
		for (let t in ends) {
			if (gone[`${key}|${t}`]) of_gone = true;
			if (kept[`${key}|${t}`]) of_kept = true;
			delete gone[`${key}|${t}`];
			delete kept[`${key}|${t}`];
		}
		return !of_gone || of_kept;
	});
	/* (its end still to come) */
	for (let k in gone) if (!kept[k]) delete notif.open[k];
}

function notify_flush(force) {
	let n = C.cfg.notify;
	/* a test asked for while another message was on its way: sent as soon
	 * as that one is done, not after the whole cooldown (5 min by default,
	 * while the settings page said "within one interval") */
	force = force || notif.force;
	if (!n.enabled || notif.busy || !length(notif.pending) || (!FETCH && !ucl_mod()) || notify_need(n)) return;
	if (!force && now() - notif.last < n.cooldown && now() >= notif.last) return;

	notify_unneeded();
	if (!length(notif.pending)) return;

	/* more than 25 entries waited: said, not only left out */
	let skipped = notif.skipped;
	let head = `ISP Tester (${C.hostname})\n` + (skipped ? ((n.lang == 'pl')
		? `(pominięte starsze wpisy: ${skipped} - są na osi czasu)\n` : `(older entries left out: ${skipped} - see the timeline)\n`) : '');
	let all = map(notif.pending, notify_line);
	let count = (n.service == 'webhook') ? length(all) : notify_fit(all, TEXT_MAX - length(head));
	let lines = slice(all, 0, count), more = count < length(all);
	let text = head + join('\n', lines);
	let url, body, ctype = 'application/x-www-form-urlencoded';

	if (n.service == 'telegram') {
		url = `https://api.telegram.org/bot${n.token}/sendMessage`;
		body = `chat_id=${urlenc(n.chat_id)}&text=${urlenc(text)}`;
	}
	else if (n.service == 'webhook') {
		url = n.url;
		body = sprintf('%J', { text, host: C.hostname, events: lines });
		ctype = 'application/json';
	}
	else {
		/* ntfy takes the body as the message, whatever its type: the form
		 * type uclient-fetch sends anyway, so no --header is needed */
		url = n.url;
		body = text;
	}
	notif.busy = true;
	notif.force = false;
	notif.last = now();
	let cut0 = notif.cut, via = null;
	let done = (ok, err) => {
		notif.busy = false;
		if (ok) {
			/* (what was cut from the queue meanwhile was in this message: sent,
			 * not left out) */
			let cut = min(count, notif.cut - cut0);
			notif.pending = slice(notif.pending, count - cut);
			notif.skipped = max(0, notif.skipped - skipped - cut);
			notif.last_ok = now();
			/* the rest of a long list: on the next tick, not after the cooldown */
			if (more) notif.force = true;
			notif.via = via;
		}
		else {
			notif.last_fail = now();
			notif.last_err = err;
			notif.last = retry_at();
		}
	};
	let fetch = () => {
		via = 'fetch';
		if (!post_fetch(url, body, ctype, done)) notif.busy = false;
	};
	via = 'uclient';
	if (!post_ucl(url, body, ctype, done, fetch)) fetch();
}

/* request from the web UI: send a test message */
function notify_test() {
	let f = `${VARDIR}/notify_test`;
	if (!fs.stat(f)) return;
	fs.unlink(f);
	/* notifications off: do not leave a test message queued for later */
	if (!C.cfg.notify.enabled) return;
	push(notif.pending, { txt: (MSG[C.cfg.notify.lang] ?? MSG.en).test });
	notif.force = true;
	notify_flush(true);
}

/* for state.json */
function notify_status() {
	let n = C.cfg.notify;
	return n.enabled ? { service: n.service, pending: length(notif.pending),
		last_ok: notif.last_ok, last_fail: notif.last_fail, last_err: notif.last_err, via: notif.via, need: notify_need(n),
		fetch: FETCH != null || ucl_mod() != null } : null;
}

export { notify_line, notify_save, notify_load, notify_need, RECOVERY, notif, notify_known, notify_fit, TEXT_MAX, notify_init, notify_queue, notify_flush, notify_test, notify_status };
