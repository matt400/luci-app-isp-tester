#!/usr/bin/ucode
'use strict';

/*
 * luci-app-isp-tester: what is in the archive push.sh sends.
 *   push-manifest.uc SUMS OUT
 * SUMS: lines "<sha256 or -> <name>", taken from the finished archive. OUT:
 * { v, made, tester, openwrt, kernel, from, to, files: [ { name, sha256 } ], note }
 * from / to: the time the timeline covers. A sum shows that a file was changed
 * later, not that what it says is true, nor when it was made.
 */

import * as fs from 'fs';
import { RUNDIR, now } from './lib/common.uc';
import { versions } from './lib/sysinfo.uc';

let files = [];
for (let l in split(fs.readfile(ARGV[0] ?? '') ?? '', '\n')) {
	let m = match(l, /^(-|[0-9a-f]{64}) (.+)$/);
	if (m) push(files, { name: m[2], sha256: m[1] == '-' ? null : m[1] });
}
let ev;
try { ev = json(fs.readfile(`${RUNDIR}/events.json`) || '[]'); } catch (e) { ev = []; }
if (type(ev) != 'array') ev = ev?.events ?? [];
let from = null, to = null;
for (let e in ev) if (type(e?.ts) == 'int') { from = min(from ?? e.ts, e.ts); to = max(to ?? e.ts, e.ts); }
let v = versions();
exit(fs.writefile(ARGV[1], sprintf('%.J\n', { v: 1, made: now(), tester: v.p, openwrt: v.o, kernel: v.k, from, to, files,
	note: 'The sums show whether a file was changed after this archive was made, not whether its content is true.' })) ? 0 : 1);
