'use strict';

/* luci-app-isp-tester: "do not forward IGMP reports between the decoder
 * ports" (see ../igmpfix-gen.uc, which sets it). The collector sets nothing:
 * it reads the generator's outcome and how many reports the filter dropped.
 * init(ctx) gives it cfg */

import * as fs from 'fs';
import { VARDIR, NFT, mono, now } from './common.uc';

let C = null;

function igmpfix_init(ctx) { C = ctx; }

const STATUS = `${VARDIR}/igmpfix.json`;
const TABLE = 'igmpfix';
const RULE_TAG = 'isp-tester-igmpfix';

/* st = igmpfix-gen.uc's outcome, ok = the table with its rule is there,
 * drops = reports dropped since it was set, drop_ts = the last time the
 * counter went up */
let fx = { m: null, st: null, st_mtime: null, ok: false, drops: null, drop_ts: null, since: null };

function json_of(cmd) {
	let f = fs.popen(`${cmd} 2>/dev/null`, 'r');
	if (!f) return null;
	let out = f.read('all');
	f.close();
	try { return json(out || 'null'); } catch (e) { return null; }
}

/* packets dropped by the rule, null = no table (or no rule in it) */
function fx_read() {
	if (!NFT) return null;
	let j = json_of(`${NFT} -j list table bridge ${TABLE}`);
	if (type(j?.nftables) != 'array') return null;
	let n = null;
	for (let o in j.nftables) {
		let r = o?.rule;
		if (type(r) != 'object' || r.comment != RULE_TAG) continue;
		n ??= 0;
		for (let x in (r.expr ?? []))
			if (x?.counter) n += int(x.counter.packets ?? 0);
	}
	return n;
}

/* once a minute (and at once after a settings change: the status file is new) */
function igmpfix_tick(t) {
	let m = mono(), s = fs.stat(STATUS);
	let changed = (s?.mtime ?? null) != fx.st_mtime;
	if (fx.m != null && m - fx.m < 60 && !changed) return;
	let first = fx.m == null;
	fx.m = m;
	if (changed) {
		try { fx.st = json(fs.readfile(STATUS) || 'null'); } catch (e) { fx.st = null; }
		fx.st_mtime = s?.mtime ?? null;
	}
	/* off and nothing in place: looked at once, then only after a change
	 * (no nft call once a minute for nothing) */
	if (!C.cfg.igmpfix.enabled && !fx.ok && !first && !changed) return;
	let n = fx_read();
	fx.ok = n != null;
	if (!fx.ok) { fx.drops = null; fx.since = null; return; }
	fx.since ??= t;
	/* the counter starts again when the table is set again */
	if (fx.drops != null && n > fx.drops) fx.drop_ts = t;
	fx.drops = n;
}

/* for the overview: active = switched on and the filter is in place */
function igmpfix_out() {
	let F = C.cfg.igmpfix;
	if (!F.enabled && !fx.ok) return null;
	return { enabled: F.enabled, active: F.enabled && fx.ok, ok: fx.ok, drops: fx.drops, last: fx.drop_ts,
		ports: fx.st?.ports ?? F.ports, skipped: fx.st?.skipped ?? [], err: F.enabled ? (fx.st?.err ?? null) : null };
}

function igmpfix_shift(by) {
	for (let k in [ 'drop_ts', 'since' ]) if (fx[k] != null) fx[k] += by;
}

export { igmpfix_init, igmpfix_tick, igmpfix_out, igmpfix_shift, fx };
