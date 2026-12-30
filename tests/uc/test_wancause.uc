'use strict';

/* why the Internet is gone (lib/wancause.uc): every rule, the choice between
 * them, and every combination of the 12 layers */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { RULES, LAYERS, cause } from '../../root/usr/share/isp-tester/lib/wancause.uc';

const RULE = {}, LAYER_NO = {};
for (let r in RULES) RULE[r.id] = r;
for (let i = 0; i < length(LAYERS); i++) LAYER_NO[LAYERS[i].id] = i;

function mix(...list) {
	let o = {};
	for (let x in list) for (let k in x) o[k] = x[k];
	return o;
}
function id(sig) { let c = cause(sig); return c.main ? `${c.main.id} ${c.main.g}` : c.unknown ? 'unknown' : 'fine'; }
function also(sig) { return map(cause(sig).also, (x) => x.id); }
function st(c, l) { return filter(c.layers, (x) => x.id == l)[0].st; }

/* ---- every rule */
const DOWN = { wan_down: true, link: true };
const M = mix(DOWN, { silent: 'all', lan_rx: true, wan_rx: false, tv: false });
const M2 = mix(M, { stray: 0 });
const S = mix(DOWN, { silent: 'wan', tv: true, wan_rx: false, lease_ok: true, gw_arp: false });
const UP = { wan_down: false, link: true, silent: 'none', wan_rx: true, gw_ok: true, lost: 'none', v4: true };
const LAN = mix(UP, { lan_fail: 'many' });
/* (one of every layer is what the self-check of the router tries, too: kept
 * there, with the grade here) */
const SHARED = json(fs.readfile('root/usr/share/isp-tester/cause-cases.json'));
function shared(rule) { return filter(SHARED, (c) => c.rule == rule)[0].sig; }
const EACH = {
	K1: [ 'P', shared('K1') ],
	K2: [ 'PR', mix(DOWN, { flap_near: true }) ],
	K3: [ 'PR', mix(DOWN, { crc: true }) ],
	K4: [ 'PR', mix(UP, { speed_from: 1000, speed: 100, crc: false }) ],
	K5: [ 'P', mix(UP, { half: true, coll: true }) ],
	K6: [ 'PR', { wan_down: true, link: false, links_many: true, rebooted: false } ],
	M1: [ 'PR', mix(M, { stray: 20 }) ],
	M2: [ 'N', M2 ],
	M3: [ 'P', shared('M3') ],
	M4: [ 'P', mix(M2, { loop: 'lost', loop_ref: true }) ],
	M5: [ 'PR', mix(M2, { pc: false }) ],
	M6: [ 'PR', mix(M2, { pc: true }) ],
	M7: [ 'PR', mix(M, { lan_rx: false, cpu_rx_dead: true }) ],
	M8: [ 'P', mix(DOWN, { tx_timeout: true }) ],
	M9: [ 'PR', mix(M, { stray: 3, outside: 'gw' }) ],
	M10: [ 'PR', mix(M, { stray: 3, outside: 'before', gw_out_usual: true }) ],
	T1: [ 'PR', shared('T1') ],
	T2: [ 'PR', mix(S, { fixed_by: 'wan_restart' }) ],
	T3: [ 'PR', mix(S, { prev: 'M2' }) ],
	T4: [ 'PR', mix(UP, { silent: 'tv', tv: false, igmp_q: false }) ],
	T5: [ 'P', mix(UP, { ch_up: true, ch_dec: false }) ],
	T6: [ 'PR', mix(UP, { tv_bad: true, tv_load: true }) ],
	T7: [ 'PR', mix(UP, { blink_both: true }) ],
	T8: [ 'P', shared('T8') ],
	L1: [ 'P', shared('L1') ],
	L2: [ 'PR', mix(DOWN, { renew: 'notry' }) ],
	L3: [ 'PR', mix(DOWN, { renew: 'noreply', discover: 'noreply', wan_rx: true }) ],
	L4: [ 'P', mix(UP, { ip_moves: true }) ],
	L5: [ 'P', shared('L5') ],
	L6: [ 'PR', mix(DOWN, { ip_odd: true, web: false }) ],
	L7: [ 'P', mix(DOWN, { ppp: 'auth' }) ],
	L8: [ 'PR', mix(DOWN, { ppp: 'noresp', wan_rx: true }) ],
	L9: [ 'P', mix(DOWN, { gw_lan: true }) ],
	L10: [ 'PR', mix(DOWN, { mac_dup: true }) ],
	S1: [ 'PR', shared('S1') ],
	S2: [ 'P', mix(UP, { lost: 'one' }) ],
	S3: [ 'PR', mix(DOWN, { gw_ok: true, lost: 'all', trace_end: 'beyond' }) ],
	S4: [ 'PR', mix(UP, { loss: true, loss_hours: true, line: 'idle' }) ],
	S5: [ 'P', mix(UP, { loss: true, line: 'full' }) ],
	S6: [ 'P', mix(UP, { mtu_bad: true }) ],
	S7: [ 'P', mix(UP, { v6: false }) ],
	R1: [ 'P', shared('R1') ],
	R2: [ 'PR', shared('R2') ],
	R3: [ 'P', mix(LAN, { old_stall: true, new_ok: true, offload_ab: 2 }) ],
	R4: [ 'P', mix(LAN, { new_ok: false, ct_full: true }) ],
	R5: [ 'P', mix(LAN, { by_ip: true, by_name: false, dnsmasq: false }) ],
	R6: [ 'P', shared('R6') ],
	R7: [ 'P', mix(LAN, { by_ip: true, by_name: false, dnsmasq: true, dns_srv: false, web: false, clock_bad: true }) ],
	R8: [ 'PR', shared('R8') ],
	R9: [ 'PR', mix(LAN, { lan_fail: 'wifi' }) ],
	R10: [ 'PR', mix(LAN, { lan_fail: 'behind' }) ],
	R11: [ 'P', shared('R11') ],
	R12: [ 'P', mix(LAN, { pool_full: true }) ],
	R13: [ 'N', LAN ]
};
/* (M11 only adds to what was found: below) */
eq('a case for every rule', filter(map(RULES, (r) => r.id), (x) => !EACH[x]), [ 'M11' ]);
for (let c in SHARED) eq(c.name, cause(c.sig).main?.id, c.rule);
{
	let l = {};
	for (let c in SHARED) l[RULE[c.rule].layer] = true;
	eq('one of every layer', filter(map(LAYERS, (x) => x.id), (x) => !l[x]), []);
}
for (let k in EACH) {
	let c = cause(EACH[k][1]);
	eq(`${k}`, c.main ? [ c.main.id, c.main.g, c.unknown ] : null, [ k, EACH[k][0], false ]);
	ok(`${k}: its layer does not work`, st(c, c.main?.layer) == 'bad');
	ok(`${k}: evidence`, length(c.pro) > 0);
	/* without any one of its conditions it is not found: no data fulfils nothing */
	for (let n in RULE[k].need ?? []) {
		let less = mix(EACH[k][1]);
		delete less[n[0]];
		ok(`${k} without ${n[0]}`, cause(less).main?.id != k);
	}
}
for (let n in [ [ 'Z1', 'z_upgrade' ], [ 'Z2', 'z_change' ], [ 'Z4', 'z_lease' ], [ 'Z5', 'z_hour' ], [ 'Z6', 'rebooted_own' ] ]) {
	let x = {}; x[n[1]] = (n[0] == 'Z2') ? 'network' : true;
	eq(`${n[0]} beside a cause`, [ cause(mix(S, x)).notes, cause(mix(S, x)).main.id ], [ [ n[0] ], 'T1' ]);
	eq(`${n[0]} is never a cause`, id(mix(UP, x)), 'fine');
}
eq('Z3 says more than Z1 and Z2', cause(mix(S, { z_back: true, z_upgrade: true, z_change: 'x' })).notes, [ 'Z3' ]);

/* ---- the outage of 27.12 */
let c = cause(mix(M, { stray: 20, lease_ok: true, by_name: false, dns_srv: false, v6: false }));
eq('phase 1: beyond the router\'s port, probable', c.main, { id: 'M1', g: 'PR', layer: 'port' });
ok('the single frames are the evidence', index(c.pro, 'stray') >= 0);
eq('no DNS, no IPv6 beside it', c.also, []);
eq('what would make it certain', slice(c.miss, 0, 3), [ 'loop', 'pc', 'outside' ]);
c = cause(mix(M2, { lease_ok: true }));
eq('phase 1 without the frames: undetermined', c.main, { id: 'M2', g: 'N', layer: 'port' });
eq('the loop test is asked for first', c.miss[0], 'loop');
c = cause(M);
eq('nobody listened for frames: the same, and it is said', [ c.main.id, index(c.miss, 'stray') >= 0 ], [ 'M2', true ]);
eq('phase 2, seen alone', id(S), 'T1 PR');
eq('phase 2 after phase 1', id(mix(S, { prev: 'M1' })), 'T3 PR');
eq('ended by the restart of the WAN', id(mix(S, { prev: 'M1', fixed_by: 'wan_restart' })), 'T2 PR');
eq('the third time', id(mix(S, { fixed_by: 'wan_restart', same_n: 3 })), 'T2 P');
eq('what changed at the ISP is added', also(mix(S, { fixed_by: 'wan_restart', isp_changed: [ 'gw_mac' ] })), [ 'M11' ]);
eq('nothing changed', also(mix(S, { fixed_by: 'wan_restart', isp_changed: [] })), []);

/* ---- the choice */
eq('confirmed before probable', id(mix(DOWN, { crc: true, tv: false, flap_near: true })), 'K3 P');

/* ---- F1, F2: what the cable is not the reason for */
{
	let line = [ mix(S, { crc: true }), mix(M, { stray: 20, crc: true }), mix(DOWN, { renew: 'noreply', discover: 'ok', crc: true, tv: true }) ];
	eq('damaged frames, and the TV on the same cable loses nothing: beside it', map([ line[0], line[2] ], (x) => [ id(x), also(x) ]), [ [ 'T1 PR', [ 'K3' ] ], [ 'L1 P', [ 'K3' ] ] ]);
	eq('... both suffer: the cable', [ id(line[1]), id(mix(S, { crc: true, tv_loss: true })) ], [ 'K3 P', 'K3 P' ]);
	/* (its signals: the self-check has the first of the three) */
	let few = { crc: false, crc_few: true, crc_n: 1, flaps_h: 3, flap_near: false, flaps_old: true };
	eq('one damaged frame, three flaps an hour ago: notes', map([ mix(S, few), mix(M, { stray: 20 }, few), mix(DOWN, { renew: 'noreply', discover: 'ok' }, few) ], (x) => [ id(x), cause(x).notes ]),
		[ [ 'T1 PR', [ 'Z7', 'Z8' ] ], [ 'M1 PR', [ 'Z7', 'Z8' ] ], [ 'L1 P', [ 'Z7', 'Z8' ] ] ]);
	eq('a flap just before, and nothing else is known', id(mix(DOWN, { flap_near: true, flaps_h: 1 })), 'K2 PR');
	eq('... the TV is back without a loss: the session is the reason, the flap beside it', [ id(mix(S, { flap_near: true })), also(mix(S, { flap_near: true })) ], [ 'T1 PR', [ 'K2' ] ]);
}
eq('the same grade: the lower layer', id(mix(DOWN, { gw_lan: true, ppp: 'auth' })), 'L9 P');
c = cause(mix(LAN, { crc: true, tv: false, by_ip: true, by_name: false, dnsmasq: true, dns_srv: false }));
eq('two independent faults are two', [ c.main.id, map(c.also, (x) => x.id) ], [ 'K3', [ 'R6' ] ]);
c = cause({ wan_down: true, link: false, others_up: true, by_ip: true, by_name: false, dnsmasq: true, dns_srv: false, v4: true, v6: false,
	renew: 'noreply', discover: 'ok', trace_end: 'isp', gw_ok: true, lost: 'all' });
eq('what a pulled cable does is no second cause', [ c.main.id, c.also ], [ 'K1', [] ]);
eq('nor is it one alone', id({ wan_down: true, link: false, renew: 'noreply', discover: 'ok', stale_route: true }), 'unknown');
eq('M9 beside a confirmed M3', also(mix(M2, { loop: 'back', outside: 'gw' })), [ 'M9' ]);
eq('a gateway that never answers from outside proves nothing', id(mix(M, { stray: 3, outside: 'before', gw_out_usual: false })), 'M1 PR');
eq('the loop failed, but was never seen to work here', id(mix(M2, { loop: 'lost', loop_ref: false })), 'M2 N');
eq('frames came in, yet the port fails its test: not guessed', id(mix(M, { stray: 3, loop: 'lost', loop_ref: true })), 'unknown');
eq('frames came in, yet a computer works there: not guessed', id(mix(M, { stray: 3, pc: true })), 'unknown');
eq('the tests contradict each other: undetermined', id(mix(M2, { loop: 'back', pc: true })), 'M2 N');
eq('one target is no reason for an outage', id(mix(DOWN, { lost: 'one' })), 'unknown');
eq('nor a slow link for devices without Internet', id(mix(LAN, { speed_from: 1000, speed: 100 })), 'R13 N');
eq('nor the address that changes', id(mix(DOWN, { renew: 'nak' })), 'unknown');
eq('the router has no Internet: not the firewall at home', id(mix(DOWN, { nat: false })), 'unknown');

/* ---- it did not help */
eq('once: as before', cause(mix(S, { failed: { T1: 1 } })).main, { id: 'T1', g: 'PR', layer: 'gw' });
eq('twice: one grade less', cause(mix(S, { failed: { T1: 2 } })).main, { id: 'T1', g: 'N', layer: 'gw', low: 1 });
eq('twice, a confirmed one', cause({ link: false, others_up: true, failed: { K1: 3 } }).main, { id: 'K1', g: 'PR', layer: 'link', low: 1 });
eq('then another one of that grade comes first', id(mix(DOWN, { crc: true, tv: false, flap_near: true, failed: { K2: 2 } })), 'K3 P');

/* ---- nothing known, nothing wrong */
eq('no signals', id({}), 'fine');
ok('no signals: every layer without data', !length(filter(cause({}).layers, (l) => l.st != null)));
eq('all fine', id(mix(UP, { lan_fail: 'no', by_name: true })), 'fine');
c = cause({ wan_down: true });
eq('an outage and nothing else known', [ c.main, c.unknown ], [ null, true ]);
c = cause(mix(DOWN, { discover: 'noreply' }));
eq('unknown: what is wrong, and what is missing', [ c.unknown, c.pro, index(c.miss, 'wan_rx') >= 0 ], [ true, [ 'discover' ], true ]);

/* ---- every combination of the 12 layers: works / does not / no data */
const GOOD = {
	link: { link: true }, port: { silent: 'none' }, vlan: { wan_rx: true, vlan_there: true }, gw: { gw_arp: true, gw_ok: true },
	session: { lease_ok: true, renew: 'ok' }, route: { v4: true, v6: true }, beyond: { lost: 'none' }, nat: { nat: true, fw: true },
	fwd: { new_ok: true }, dns: { by_name: true, by_ip: true }, lan: { rogue_dhcp: false, pool_full: false }, device: { lan_fail: 'no' } };
const BAD = {
	link: { link: false, others_up: true }, port: { silent: 'all', lan_rx: true }, vlan: { wan_rx: false, tv: true }, gw: { gw_arp: false, gw_ok: false },
	session: { renew: 'noreply', discover: 'ok' }, route: { stale_route: true }, beyond: { lost: 'all', trace_end: 'isp' }, nat: { nat: false, fw: true },
	fwd: { old_stall: true, new_ok: true }, dns: { by_name: false, by_ip: true, dnsmasq: false }, lan: { rogue_dhcp: true }, device: { lan_fail: 'one' } };
let ids = map(LAYERS, (l) => l.id), n = 0, wrong = {}, seen = {}, t0 = clock();
function miss(what, sig) { wrong[what] ??= sprintf('%J', sig); }

function walk(i, sig, bad) {
	if (i < 12) {
		walk(i + 1, sig, bad);
		walk(i + 1, { ...sig, ...GOOD[ids[i]] }, bad);
		walk(i + 1, { ...sig, ...BAD[ids[i]] }, true);
		return;
	}
	n++;
	/* the first eight layers are the router's own way out */
	sig.wan_down = (sig.link === false || sig.silent == 'all' || sig.wan_rx === false || sig.gw_arp === false || sig.lost == 'all');
	let c = cause(sig), m = c.main;
	if (m && c.unknown) miss('a cause and "unknown"', sig);
	if (bad != !!(m || c.unknown)) miss(bad ? '"fine" with a fault' : 'a fault with everything fine', sig);
	if (!m) { seen.unknown = true; return; }
	seen[m.id] = true;
	if (st(c, m.layer) != 'bad') miss(`${m.id}: its layer works`, sig);
	/* the cable, with signs of a bad one, while the TV comes through it whole */
	if (sig.tv === true && sig.link !== false) {
		let k = cause({ ...sig, crc: true, flap_near: true, half: true, coll: true, tv_bad: false }).main;
		if (k && k.layer == 'link') miss('the cable, though the TV on it loses nothing', sig);
	}
	for (let x in c.also) if (x.id == m.id || st(c, x.layer) != 'bad') miss('the second cause', sig);
	/* the evidence is there, and nothing dead lies before it */
	for (let s in c.pro) if (sig[s] == null) miss('evidence without data', sig);
	if ((sig.link === false || sig.silent == 'all') && LAYER_NO[m.layer] > 1) miss('a later layer than the dead line', sig);
	if (sig.wan_down && RULE[m.id].wan_ok) miss('blames the home while the router has no Internet', sig);
}
/* one state of the cable and of the port each, side by side: two minutes one
 * after the other */
const PART = getenv('WANCAUSE_PART');
if (PART != null) {
	let a = int(PART / 3), b = PART % 3, of = (i, x) => x == 0 ? {} : x == 1 ? GOOD[ids[i]] : BAD[ids[i]];
	walk(2, { ...of(0, a), ...of(1, b) }, a == 2 || b == 2);
	print(sprintf('%J', { n, wrong, seen }));
	exit(0);
}
let me = join(' ', map(filter(split(fs.readfile('/proc/self/cmdline'), '\0'), (x) => length(x)), (x) => `'${x}'`));
let parts = map([ 0, 1, 2, 3, 4, 5, 6, 7, 8 ], (i) => fs.popen(`WANCAUSE_PART=${i} ${me}`, 'r'));
for (let p in parts) {
	let j = json(p.read('all') || '{}');
	p.close();
	n += j.n ?? 0;
	for (let k in j.wrong) wrong[k] ??= j.wrong[k];
	for (let k in j.seen) seen[k] = true;
}
eq('all 3^12 combinations', n, 531441);
eq('nothing wrong in any of them', wrong, {});
ok('several different answers', length(keys(seen)) > 6);
let t1 = clock();
warn(sprintf('  %d combinations in %d s: %s\n', n, t1[0] - t0[0], join(' ', keys(seen))));

done('test_wancause');
