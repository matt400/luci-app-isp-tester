#!/usr/bin/ucode
'use strict';

/*
 * luci-app-isp-tester: what changes the router for a moment (round 32, D3,
 * D4), as a process of its own, so that it is taken back also when the
 * collector is gone:
 *   outage-run.uc offload SECS   no flow offload for SECS s, or until STOP
 *   outage-run.uc port DEV       the port down and up again
 *   outage-run.uc restore        take back what a run that was killed left
 *   outage-run.uc guard TAG SECS the same, SECS later
 *
 * Only the running firewall is changed, never UCI: what is taken out of the
 * chain is noted with its place first (UNDO) and put back there. When that is
 * not possible - somebody reloaded the firewall meanwhile - fw4 writes all of
 * it anew from the settings, which is the same state.
 */

import * as fs from 'fs';
import { VARDIR, PROC, NFT, IPCMD, BRIDGE, find_bin, mono, valid_dev, write_atomic, cmd_read, is_collector } from './lib/common.uc';

const UNDO = `${VARDIR}/outage.undo`, STOP = `${VARDIR}/outage.stop`;
const FW4 = find_bin('ISP_TESTER_FW4', [ '/sbin/fw4' ]);
const MAX = 600;

function getpid() { return int(split(fs.readfile('/proc/self/stat') ?? '0', ' ')[0]); }
function sh(args) { return system(join(' ', map(args, (a) => `'${replace(`${a}`, /'/g, '')}'`)) + ' >/dev/null 2>&1'); }
function nft(text) {
	let p = NFT ? fs.popen(`${NFT} -f - >/dev/null 2>&1`, 'w') : null;
	if (!p) return false;
	p.write(text);
	return p.close() == 0;
}
function out(o) { print(sprintf('%J\n', o)); }

/* the rules that hand connections to the offload: [ { chain, handle, text,
 * prev (the handle of the rule before it, null = it is the first) } ] */
function flow_rules() {
	let l = [], chain = null, prev = null;
	for (let x in split(cmd_read(`${NFT} -a list table inet fw4 2>/dev/null`) ?? '', '\n')) {
		let c = match(x, /^\tchain ([A-Za-z0-9_]+) \{/);
		if (c) { chain = c[1]; prev = null; continue; }
		if (match(x, /^\t\}/)) { chain = null; continue; }
		let r = chain ? match(x, /^\t\t(.*[^ ]) +# handle ([0-9]+)$/) : null;
		if (!r) continue;
		if (match(r[1], /(^| )flow add @[A-Za-z0-9_]+/)) push(l, { chain, handle: int(r[2]), text: r[1], prev });
		else prev = int(r[2]);
	}
	return l;
}

function undo_read() {
	let j;
	try { j = json(fs.readfile(UNDO) || 'null'); } catch (e) { j = null; }
	return type(j) == 'object' ? j : null;
}

function restore() {
	let j = undo_read();
	if (!j) { fs.unlink(UNDO); return true; }
	let ok = true;
	if (j.rules && !length(flow_rules())) {
		/* backwards: two rules after one another keep their order */
		let t = '';
		for (let i = length(j.rules) - 1; i >= 0; i--) {
			let r = j.rules[i];
			t += r.prev != null ? `add rule inet fw4 ${r.chain} handle ${int(r.prev)} ${r.text}\n` : `insert rule inet fw4 ${r.chain} ${r.text}\n`;
		}
		if (!nft(t) || length(flow_rules()) != length(j.rules)) ok = FW4 ? sh([ FW4, 'reload' ]) == 0 : false;
	}
	if (j.port && valid_dev(j.port)) sh([ IPCMD, 'link', 'set', 'dev', j.port, 'up' ]);
	fs.unlink(UNDO);
	return ok;
}

/* a second process that acts when this one cannot any more */
function guard(tag, secs) {
	let a = split(rtrim(fs.readfile('/proc/self/cmdline') ?? '', '\0'), '\0'), me = [];
	for (let x in a) { push(me, `'${replace(x, /'/g, '')}'`); if (match(x, /outage-run\.uc$/)) break; }
	system(`${join(' ', me)} guard ${tag} ${int(secs)} </dev/null >/dev/null 2>&1 &`);
}

function collector_there() {
	let p = int(ARGV[2] ?? 0);
	return !(p > 1) || is_collector(fs.readfile(`${PROC}/${p}/cmdline`));
}

switch (ARGV[0]) {
case 'offload': {
	let secs = int(ARGV[1] ?? 0), rules = NFT ? flow_rules() : [];
	if (!(secs >= 1)) exit(2);
	if (fs.stat(UNDO)) { out({ ok: false, why: 'busy' }); exit(4); }
	if (!length(rules)) { out({ ok: false, why: 'off' }); exit(0); }
	secs = min(secs, MAX);
	let tag = getpid();
	fs.unlink(STOP);
	if (!write_atomic(UNDO, sprintf('%J', { tag, rules }))) exit(3);
	guard(tag, secs + 20);
	let t = '';
	for (let r in rules) t += `delete rule inet fw4 ${r.chain} handle ${r.handle}\n`;
	if (!nft(t)) { restore(); out({ ok: false, why: 'nft' }); exit(1); }
	/* (the page and the collector see from the file that it is off now) */
	write_atomic(`${UNDO}.on`, `${tag}`);
	let stop = false;
	signal('SIGTERM', () => { stop = true; });
	signal('SIGINT', () => { stop = true; });
	for (let end = mono() + secs; mono() < end && !stop && !fs.stat(STOP) && collector_there();) sleep(500);
	let ok = restore();
	fs.unlink(`${UNDO}.on`);
	fs.unlink(STOP);
	out({ ok, back: ok });
	break;
}
case 'port': {
	let dev = ARGV[1];
	if (!valid_dev(dev) || !fs.stat(`/sys/class/net/${dev}`)) exit(2);
	if (fs.stat(UNDO)) { out({ ok: false, why: 'busy' }); exit(4); }
	let tag = getpid();
	if (!write_atomic(UNDO, sprintf('%J', { tag, port: dev }))) exit(3);
	guard(tag, 10);
	/* the setting that feeds the TV to a port goes with its link (querier-gen.uc,
	 * tvport-gen.uc put theirs back by themselves; one set by hand is lost) */
	let was = {};
	let look = () => { let o = {}; try { for (let e in json(cmd_read(`${BRIDGE} -j -d vlan show dev ${dev} 2>/dev/null`) || '[]')) for (let v in (e.vlans ?? [])) if (v.mcast_router != null) o[v.vlan ?? v.vid] = v.mcast_router; } catch (e) {} return o; };
	if (BRIDGE) was = look();
	sh([ IPCMD, 'link', 'set', 'dev', dev, 'down' ]);
	sleep(2000);
	let ok = restore(), fixed = 0;
	/* (whatever became of the note: never left down) */
	sh([ IPCMD, 'link', 'set', 'dev', dev, 'up' ]);
	for (let i = 0; i < 30 && trim(fs.readfile(`/sys/class/net/${dev}/carrier`) ?? '') != '1'; i++) sleep(500);
	if (BRIDGE && length(was)) {
		sleep(3000);
		let now = look();
		for (let vid, x in was) if (now[vid] != x) { fixed++; sh([ BRIDGE, 'vlan', 'set', 'vid', vid, 'dev', dev, 'mcast_router', x ]); }
	}
	out({ ok, link: trim(fs.readfile(`/sys/class/net/${dev}/carrier`) ?? '') == '1', fixed });
	break;
}
case 'restore':
	restore();
	fs.unlink(`${UNDO}.on`);
	break;
case 'guard':
	if (match(ARGV[1] ?? '', /^[0-9]+$/) && +ARGV[2] > 0) {
		for (let end = mono() + +ARGV[2]; mono() < end;) {
			let u = undo_read();
			if (`${u?.tag}` != ARGV[1]) exit(0);
			/* the run was killed: at once, not at the end of its time */
			/* (index: a regex stops at the first NUL between the words) */
			if (index(fs.readfile(`/proc/${ARGV[1]}/cmdline`) ?? '', 'outage-run') < 0) break;
			sleep(500);
		}
		if (`${undo_read()?.tag}` == ARGV[1]) { restore(); fs.unlink(`${UNDO}.on`); }
	}
	break;
default:
	warn('usage: outage-run.uc offload SECS [COLLECTOR_PID] | port DEV | restore | guard TAG SECS\n');
	exit(2);
}
