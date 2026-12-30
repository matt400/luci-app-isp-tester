'use strict';

/* luci-app-isp-tester: what the parts of the self-check share (see
 * ../selfcheck.uc). A check gives { id, st, c, d }: st = ok | problem | unknown |
 * na, c = which sentence of the page (selftest.js), d = its numbers. No data is
 * "unknown", never "ok". */

import * as fs from 'fs';
import { VARDIR, SYSNET, mono, num } from './common.uc';

const STATE = `${VARDIR}/state.json`;

function res(id, st, c, d) { return { id, st, c, ...(d ? { d } : {}) }; }

function read_json(path) {
	try { return json(fs.readfile(path) || 'null'); } catch (e) { return null; }
}

function rest(s) { if (s > 0) sleep(int(s * 1000)); }

/* what a command prints and how it ended: { rc, out }; rc null = it did not end
 * within ms and was killed. (exec: the command itself is what is killed) */
let cmd_n = 0;
function cmd(line, ms) {
	let f = `${VARDIR}/selfcheck.${split(fs.readfile('/proc/self/stat') ?? '0', ' ')[0]}.${++cmd_n}.cmd`;
	let rc = system(`PATH="$PATH:/usr/sbin:/sbin"; exec ${line} </dev/null >${f} 2>/dev/null`, ms ?? 4000);
	let out = fs.readfile(f) ?? '';
	fs.unlink(f);
	return { rc: rc < 0 ? null : rc, out };
}
function cmd_json(line, ms) {
	let r = cmd(line, ms);
	if (r.rc !== 0) return null;
	try { return json(r.out || 'null'); } catch (e) { return null; }
}

/* how old the state may be: the same limit as on the overview */
function old_after(iv) { return max(iv * 3, 30); }

/* the collector's state, null = none, or it is not up to date */
function state_now() {
	let s = read_json(STATE);
	if (type(s?.ts) != 'int') return null;
	return time() - s.ts > old_after(num(s.interval, 10)) ? null : s;
}
/* changes whenever the collector has written the state (a new file each time) */
function state_mark() {
	let s = fs.stat(STATE);
	return s ? `${s.inode} ${s.mtime} ${s.size}` : null;
}
/* waits for the next state; null = none came */
function state_next(secs) {
	let was = state_mark();
	for (let end = mono() + secs; mono() < end;) {
		rest(0.25);
		if (state_mark() != was) return state_now();
	}
	return null;
}

/* one file below /sys/class/net/<dev>, as text; null = cannot be read */
function sys_text(dev, f) {
	let v = fs.readfile(`${SYSNET}/${dev}/${f}`);
	return v == null ? null : trim(v);
}

export { res, read_json, rest, cmd, cmd_json, old_after, state_now, state_mark, state_next, sys_text, STATE };
