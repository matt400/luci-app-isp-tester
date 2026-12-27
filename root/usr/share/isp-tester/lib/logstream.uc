'use strict';

/*
 * luci-app-isp-tester: the system log as a stream (A2). One `logread -f`
 * runs all the time under uloop and sends every message as one UDP datagram
 * to a socket of the collector on 127.0.0.1 (logread's own remote mode: -r
 * 127.0.0.1 <port> -u, with -t for the exact time); the collector reads it
 * without blocking on every readable event and keeps the lines until the
 * next tick, in the same text logread prints (log_udp_line), so the rest is
 * unchanged. Before, every tick started `logread -l 300` and searched the
 * 300 lines for where the last read ended.
 * The process is started again when it ends (logd restarted), with a
 * growing pause; its first lines (-l REPLAY: the end of the log before it)
 * are marked as a replay, so the reader can skip what it saw already.
 * Without the socket module the reader falls back to logread -l.
 */

import * as uloop from 'uloop';
import { LOGREAD, mono, kill_pids } from './common.uc';
import { log_udp_line } from './parsers.uc';

const REPLAY = 50;         /* lines logread repeats at its start */
const QMAX = 2000;         /* lines kept between two ticks at most */
const REPLAY_S = 2;        /* s after a start in which lines are the replay */

let ls = { on: false, sk: null, h: null, proc: null, pid: null, q: [], rq: [], replay_until: 0,
	starts: 0, back: 5, next: 0, lost: 0, err: null, sock: null, port: null };

function ls_close() {
	if (ls.h) { try { ls.h.delete(); } catch (e) {} ls.h = null; }
	if (ls.sk) { try { ls.sk.close(); } catch (e) {} ls.sk = null; }
	if (ls.pid) kill_pids('TERM', [ ls.pid ]);
	ls.proc = null; ls.pid = null;
	ls.on = false;
}

/* the process ended or the socket broke: started again after a pause */
function ls_dead(why) {
	ls_close();
	ls.err = why;
	ls.next = mono() + ls.back;
	ls.back = min(ls.back * 2, 300);
}

/* one datagram = one message (logread -r ... -u) */
function ls_line(dgram) {
	let l = log_udp_line(dgram);
	if (l == null) return;
	/* after a restart from its first line on, not from the start: it is
	 * started within a tick, and one that then waited 2 s for collectd or
	 * the SFP module read the whole replay as new messages */
	ls.replay_until ??= mono() + REPLAY_S;
	push((mono() < ls.replay_until) ? ls.rq : ls.q, l);
	if (length(ls.q) > QMAX) { ls.lost += length(ls.q) - QMAX; ls.q = slice(ls.q, -QMAX); }
	if (length(ls.rq) > QMAX) ls.rq = slice(ls.rq, -QMAX);
}

function ls_read() {
	for (let i = 0; i < 256 && ls.sk; i++) {
		let d = ls.sk.recv(4096, ls.sock.MSG_DONTWAIT);
		/* null: nothing more now (EAGAIN) */
		if (d == null || d == '') break;
		ls_line(d);
	}
}

/* start `logread -f`; false = this ucode cannot (no socket module) */
function ls_start() {
	if (ls.on) return true;
	if (!LOGREAD) return false;
	let socket;
	try { socket = require('socket'); } catch (e) { return false; }
	ls.sock = socket;
	let sk = socket.create(socket.AF_INET, socket.SOCK_DGRAM);
	if (!sk) return false;
	/* a port of its own on the loopback only: nobody else can send here */
	if (!sk.bind({ family: socket.AF_INET, address: '127.0.0.1', port: 0 })) { sk.close(); return false; }
	let port = sk.sockname()?.port;
	if (!(port > 0)) { sk.close(); return false; }
	try { sk.setopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 262144); } catch (e) {}
	ls.proc = uloop.process(LOGREAD, [ '-f', '-l', `${REPLAY}`, '-t', '-u', '-r', '127.0.0.1', `${port}` ], getenv(), (code) => {
		ls.proc = null; ls.pid = null;
		if (ls.on) ls_dead(`exit ${code}`);
	});
	if (!ls.proc) { sk.close(); return false; }
	ls.pid = int(ls.proc.pid());
	ls.sk = sk;
	ls.port = port;
	ls.replay_until = ls.starts ? null : mono() + REPLAY_S;
	ls.h = uloop.handle(sk, () => { try { ls_read(); } catch (e) { ls_dead('read'); } }, uloop.ULOOP_READ);
	if (!ls.h) { ls_close(); return false; }
	ls.on = true;
	ls.starts++;
	ls.err = null;
	return true;
}

/* once a tick: start it again when it is due */
function ls_tick() {
	if (!ls.on && ls.starts > 0 && mono() >= ls.next) {
		if (!ls_start()) ls.next = mono() + ls.back;
	}
	/* running a minute without trouble: the next restart is quick again */
	if (ls.on && ls.back > 5 && mono() - ls.next > 60) ls.back = 5;
}

/* the lines since the last call: { replay: lines repeated by a (re)start,
 * lines: new ones } */
function ls_take() {
	let out = { replay: ls.rq, lines: ls.q, lost: ls.lost };
	ls.rq = []; ls.q = []; ls.lost = 0;
	return out;
}

function ls_stop() {
	ls_close();
	ls.starts = 0;
}

export { ls, ls_start, ls_tick, ls_take, ls_stop, ls_line, REPLAY };
