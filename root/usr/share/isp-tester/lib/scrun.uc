'use strict';

/* luci-app-isp-tester: the self-check, first question: does the tester run?
 * (see ../selfcheck.uc, scbase.uc) */

import * as fs from 'fs';
import { RUNDIR, VARDIR, PROC, LOGREAD, is_collector, num, round } from './common.uc';
import { cd_unixsock, pkg_version } from './sysinfo.uc';
import { parse_log_line } from './parsers.uc';
import { mask_new, mask_line } from './mask.uc';
import { res, read_json, rest, cmd, state_now } from './scbase.uc';

const ETC = getenv('ISP_TESTER_ETC') || '/etc/isp-tester';
const PIDFILE = getenv('ISP_TESTER_PID') || '/var/run/isp_tester.pid';
const DAY = 86400;

/* the processes whose command line fits: [ pid ] */
function procs(fits) {
	let out = [];
	for (let d in (fs.lsdir(PROC) ?? []))
		if (match(d, /^[0-9]+$/) && fits(fs.readfile(`${PROC}/${d}/cmdline`) ?? '')) push(out, int(d));
	return out;
}

/* one collector, the one procd started: only that one has the watchdog */
function sc_service(C) {
	if (C.off) return [ res('service', 'na', 'off') ];
	let pids, ours;
	/* (being restarted right now: none, or two of them, for some seconds) */
	for (let i = 0; i < 4; i++) {
		if (i) rest(2);
		pids = procs(is_collector);
		ours = int(trim(fs.readfile(PIDFILE) ?? '') || 0);
		if (length(pids) == 1 && pids[0] == ours) return [ res('service', 'ok', 'one') ];
	}
	if (!length(pids)) return [ res('service', 'problem', 'none') ];
	if (length(pids) > 1) return [ res('service', 'problem', 'many', { n: length(pids) }) ];
	return [ res('service', 'problem', 'by_hand') ];
}

/* the events of this router's timeline, null = cannot be read */
function events() {
	let l = read_json(`${RUNDIR}/events.json`);
	return type(l) == 'array' ? filter(l, (e) => type(e) == 'object' && !e.host) : null;
}

function sc_watchdog(C) {
	let s = state_now(), w = s?.watchdog;
	if (!w) return [ res('watchdog', 'unknown', 'no_state') ];
	let ev = events(), t = time();
	if (ev == null) return [ res('watchdog', 'unknown', 'no_events') ];
	let hung = filter(ev, (e) => e.type == 'collector_restart' && e.ts > t - DAY && index([ 'hung', 'crash' ], e.d?.why) >= 0);
	if (w.err) return [ res('watchdog', 'problem', 'refused', { err: w.err }) ];
	if (length(hung)) return [ res('watchdog', 'problem', 'restarts', { n: length(hung), last: hung[length(hung) - 1].ts }) ];
	if (type(w.last) != 'int') return [ res('watchdog', 'unknown', 'never') ];
	return [ res('watchdog', 'ok', 'fine') ];
}

/* "0.2.40-r1" (apk, opkg), "0.2.40-1" (an older opkg): without the release, the
 * two packages are built apart */
function bare(v) { return replace(v ?? '', /-r?[0-9]+$/, ''); }

function sc_tsmon(C) {
	let I = C.cfg.iptv, out = [], bin = fs.stat(getenv('ISP_TESTER_TSMON') || '/usr/sbin/isp-tester-tsmon') != null;
	let on = I.enabled && (I.vlan || I.device), must = on && I.quality, may = on && (I.names || (I.dhcp && I.vlan) || I.igmp_query);
	/* the versions: also when nothing asks for the helper now */
	let a = pkg_version('luci-app-isp-tester'), b = pkg_version('isp-tester-tsmon');
	if (!bin) push(out, must ? res('versions', 'unknown', 'no_tsmon') : res('versions', 'na', 'no_tsmon'));
	else if (!a || !b) push(out, res('versions', 'unknown', 'no_pkg'));
	else push(out, bare(a) == bare(b) ? res('versions', 'ok', 'same', { a: bare(a) }) : res('versions', 'problem', 'differ', { a, b }));

	if (!must && !may) push(out, res('tsmon', 'na', on ? 'not_needed' : 'iptv_off'));
	/* (without it everything but the quality works: the package is optional) */
	else if (!bin) push(out, must ? res('tsmon', 'problem', 'missing') : res('tsmon', 'na', 'optional'));
	else if (C.off) push(out, res('tsmon', 'na', 'off'));
	else {
		let s = state_now();
		if (!s) push(out, res('tsmon', 'unknown', 'no_state'));
		else if (I.vlan && !s.iptv?.vlan?.upstream) push(out, res('tsmon', 'unknown', 'no_port'));
		else {
			let up = () => {
				let j = read_json(`${VARDIR}/tsmon.json`), t = time();
				if (!length(procs((c) => { let x = split(c, '\0'); return match(x[0], /isp-tester-tsmon$/) && index(x, `${VARDIR}/tsmon.json`) >= 0; }))) return 'stopped';
				/* (it writes once a second; the collector gives up on it after 30 s) */
				return type(j?.ts) == 'int' && t - j.ts <= 30 ? null : 'silent';
			};
			let bad = up();
			/* (it is started again after 10 s when it ends) */
			for (let i = 0; bad && i < 6; i++) { rest(2); bad = up(); }
			push(out, bad ? res('tsmon', 'problem', bad) : res('tsmon', 'ok', 'runs'));
		}
	}
	return out;
}

/* deps = what rpcd found (deps() in luci.isp_tester) */
function sc_collectd(C) {
	let W = C.cfg.wan, d = C.deps?.collectd, id = 'collectd';
	if (!W.enabled) return [ res(id, 'na', 'wan_off') ];
	if (type(d) != 'object') return [ res(id, 'unknown', 'no_deps') ];
	/* (an access point has no Internet of its own to measure) */
	if (C.cfg.role == 'ap' && !(d.ping_on && d.ping_hosts > 0)) return [ res(id, 'na', 'ap') ];
	if (!d.installed || !d.ping) return [ res(id, 'problem', 'missing') ];
	if (!d.ping_on || !(d.ping_hosts > 0)) return [ res(id, 'problem', 'ping_off') ];
	/* three readings missed: not a slow one any more */
	let lim = max(90, 3 * num(W.ping_read_s, 30));
	if (W.collectd_socket) {
		let r = cd_unixsock(W.collectd_socket);
		if (r.error == 'no_socket_module') return [ res(id, 'unknown', 'no_module') ];
		if (!r.hosts) return [ res(id, 'problem', 'no_answer') ];
		let age = null;
		for (let h, x in r.hosts) if (x.ts > 0) age = min(age ?? 1e9, time() - x.ts);
		if (age == null) return [ res(id, 'problem', 'no_values') ];
		return [ age > lim ? res(id, 'problem', 'old', { age }) : res(id, 'ok', 'fresh', { n: length(r.hosts), age: max(0, age) }) ];
	}
	/* without the socket the values come from the files of the graphs */
	if (C.off) return [ res(id, 'na', 'off') ];
	let s = state_now();
	if (!s) return [ res(id, 'unknown', 'no_state') ];
	return [ s.wan?.source?.type == 'rrd' ? res(id, 'ok', 'rrd') : res(id, 'problem', 'no_socket') ];
}

/* rows of another length than the header: { n: columns, bad, line, last }, null
 * = the file is empty or awk did not end */
function csv_look(path) {
	let r = cmd(`awk -F, 'NR==1{n=NF;next} NF!=n{b++;if(!f)f=NR} END{print n+0,b+0,f+0,NR}' '${path}'`, 10000);
	let m = match(r.out, /^([0-9]+) ([0-9]+) ([0-9]+) ([0-9]+)/);
	return r.rc === 0 && m && +m[1] ? { n: +m[1], bad: +m[2], line: +m[3], last: +m[4] } : null;
}

/* AHEAD_S: a second router's clock and this one's differ a little, and an entry can
 * be dated to the second it was written in */
const AHEAD_S = 60;
function sc_files(C) {
	let bad = [], seen = 0, n = null, dunno = [];
	let look = (dir, name, fn) => {
		if (fs.stat(`${dir}/${name}`) == null) return;
		seen++;
		let j = read_json(`${dir}/${name}`), why = (j == null) ? 'broken' : fn(j);
		if (why) push(bad, { f: name, why });
	};
	look(RUNDIR, 'events.json', (j) => {
		if (type(j) != 'array') return 'broken';
		let last = null, lim = time() + AHEAD_S;
		n = length(j);
		for (let e in j) {
			if (type(e?.ts) != 'int') return 'broken';
			if (last != null && e.ts < last) return 'order';
			if (e.ts > lim && !e.host) return 'future';
			last = e.ts;
		}
		return null;
	});
	look(RUNDIR, 'history.json', (j) => {
		if (type(j?.t) != 'array' || type(j?.s) != 'object') return 'broken';
		for (let k, a in j.s) if (type(a) != 'array' || length(a) != length(j.t)) return 'broken';
		return null;
	});
	look(RUNDIR, 'channels.json', (j) => type(j) == 'object' ? null : 'broken');
	look(ETC, 'outages.json', (j) => type(j) == 'object' && type(j.out ?? []) == 'array' ? null : 'broken');
	for (let f in [ 'samples.csv', 'samples.prev.csv' ]) {
		if (!(fs.stat(`${RUNDIR}/${f}`)?.size > 0)) continue;
		seen++;
		let r = csv_look(`${RUNDIR}/${f}`);
		/* (its last row may be half written at this moment) */
		if (r?.bad == 1 && r.line == r.last) { rest(1); r = csv_look(`${RUNDIR}/${f}`); }
		if (!r) push(dunno, f);
		else if (r.bad) push(bad, { f, why: 'columns', n: r.bad, line: r.line });
	}
	if (length(bad)) return [ res('files', 'problem', 'bad', { bad }) ];
	if (length(dunno)) return [ res('files', 'unknown', 'not_read', { f: join(', ', dunno) }) ];
	/* the collector writes the timeline as soon as it starts */
	let s = C.off ? null : state_now();
	if (n == null && s && time() - s.started > 120) return [ res('files', 'problem', 'no_events') ];
	return [ seen ? res('files', 'ok', 'fine', { n: seen, ev: n ?? 0 }) : res('files', 'na', 'none') ];
}

/* Can the data be written? The file is taken out of the folder before anything is
 * put into it: nothing stays there, whenever this is ended */
function try_write(dir) {
	let p = `${dir}/.selfcheck`, text = 'isp-tester self-check\n';
	let f = fs.open(p, 'w+');
	if (!f) return false;
	fs.unlink(p);
	/* (read back: what flush() says is the other way round on OpenWrt 24.10) */
	let done = f.write(text) && f.seek(0) && f.read('all') == text;
	f.close();
	return !!done;
}
function sc_folder(C) {
	let id = 'folder', want = getenv('ISP_TESTER_DATADIR') ?? require('uci').cursor().get('isp_tester', 'general', 'data_dir') ?? '', link = fs.readlink(RUNDIR);
	if (fs.stat(RUNDIR)?.type != 'directory') return C.off ? [ res(id, 'na', 'off') ] : [ res(id, 'problem', 'gone') ];
	if (want && !link) return [ res(id, 'problem', 'not_used', { dir: want }) ];
	if (want) {
		/* on a file system of its own, not the empty folder where it is missing */
		let r = cmd(`df -P '${replace(want, /'/g, '')}'`), at = split(trim(split(rtrim(r.out), '\n')[1] ?? ''), /\s+/)[5];
		if (r.rc !== 0 || !at) return [ res(id, 'unknown', 'no_df') ];
		if (index([ '/', '/overlay', '/rom', '/tmp' ], at) >= 0) return [ res(id, 'problem', 'not_mounted', { dir: want }) ];
	}
	if (!try_write(RUNDIR)) return [ res(id, 'problem', 'no_write', { dir: want || null }) ];
	let r = cmd(`df -Pk '${RUNDIR}/'`), free = +(split(trim(split(rtrim(r.out), '\n')[1] ?? ''), /\s+/)[3] ?? 'x');
	if (r.rc !== 0 || free != free) return [ res(id, 'unknown', 'no_df') ];
	/* the timeline and the history are written aside, then renamed: room for a
	 * second copy, and for an hour of samples (about 100 kB) */
	let need = 100;
	for (let f in [ 'events.json', 'history.json' ]) need += (fs.stat(`${RUNDIR}/${f}`)?.size ?? 0) / 1024;
	return [ res(id, free < need ? 'problem' : 'ok', free < need ? 'full' : want ? 'stick' : 'ram', { mb: round(free / 1024.0, 1), ...(want ? { dir: want } : {}) }) ];
}

function sc_clock(C) {
	let s = C.off ? null : state_now(), st = s?.ntp?.state;
	if (!st) {
		/* what the NTP client said last (hotplug.d/ntp) */
		let a = read_json(`${VARDIR}/ntp.last`);
		st = !a ? null : a.action == 'unsync' ? 'unsynced' : a.stratum > 0 && a.stratum < 16 ? 'synced' : null;
	}
	if (st == 'synced') return [ res('clock', 'ok', 'synced') ];
	return [ st == 'unsynced' ? res('clock', 'problem', 'unsynced') : st == 'off' ? res('clock', 'problem', 'no_client') : res('clock', 'unknown', 'not_heard') ];
}

/* mistakes in the program, as the log has them: those the collector caught and
 * wrote down itself, and those that ended a program (ucode prints the error, then
 * where it was). tests/consistency holds every catch of the package against this */
const CAUGHT = /^isp-tester: ([a-z: ]*(check|step|tick|sample|receive) failed|the port's stream|the evidence|the data from RAM could not be joined|the outage journal was not loaded|tv test): /;
const RAISED = /^((Syntax|Runtime|Type|Reference) error|Error): |^Unhandled ucode exception in /;
const OURS = /isp-tester\/|isp_tester/;
function log_errors(lines, from) {
	let out = [], open = {}, first = null;
	for (let l in lines) {
		let x = parse_log_line(l);
		if (!x) continue;
		first ??= x.ts;
		if (x.ts < from || index([ 'ucode', 'rpcd', 'isp_tester', 'isp-tester' ], x.prog) < 0) continue;
		if (match(x.msg, CAUGHT)) { push(out, { ts: x.ts, msg: x.msg }); continue; }
		let who = `${x.prog} ${x.pid}`, o = open[who], raised = match(x.msg, RAISED) != null;
		/* rpcd: "Unhandled ucode exception", the error in the next line, then where */
		if (o && !(raised && o.said)) {
			if (raised) { o.said = true; o.e.msg += ` ${x.msg}`; }
			if (match(x.msg, OURS)) { push(out, o.e); delete open[who]; }
			else if (++o.n > 12) delete open[who];
			continue;
		}
		if (!raised) continue;
		let e = { ts: x.ts, msg: x.msg };
		if (match(x.msg, OURS) && !match(x.msg, /^Unhandled/)) push(out, e);
		else open[who] = { e, n: 0, said: !match(x.msg, /^Unhandled/) };
	}
	return { list: out, first };
}
function sc_log(C) {
	if (!LOGREAD) return [ res('log', 'unknown', 'no_log') ];
	let r = cmd(LOGREAD, 8000), t = time();
	if (r.rc !== 0 || r.out == '') return [ res('log', 'unknown', 'no_log') ];
	let e = log_errors(split(r.out, '\n'), t - DAY);
	if (e.first == null) return [ res('log', 'unknown', 'no_log') ];
	if (length(e.list)) return [ res('log', 'problem', 'errors', { n: length(e.list), ts: e.list[0].ts, msg: substr(mask_line(mask_new(), e.list[0].msg), 0, 200) }) ];
	return [ res('log', 'ok', 'clean', { h: min(24, max(0, int((t - e.first) / 3600))) }) ];
}

export { sc_service, sc_watchdog, sc_tsmon, sc_collectd, sc_files, sc_folder, sc_clock, sc_log, log_errors, procs, CAUGHT };
