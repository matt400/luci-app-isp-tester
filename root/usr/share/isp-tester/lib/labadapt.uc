'use strict';

/*
 * luci-app-isp-tester: the change lab, part 2 - how each change is read, made
 * and taken back. Only lab-run.uc makes them; the collector reads.
 *
 *   bridge   per-VLAN options (iproute2 `bridge`), or the bridge's own ones in
 *            sysfs where snooping is not per VLAN
 *   sysfs    flags of a bridge port. The kernel hands them on to the switch
 *            driver, which `bridge link` would do the same way
 *   service  what a UCI setting has started: stopped and started again. UCI
 *            itself is never written: a power cut in the middle would leave the
 *            change on flash, and an uncommitted one shows up in LuCI as
 *            "unsaved changes" for anybody to save
 *
 * S = { br, vid, per_vlan, secs (a change is on at most), pid (the collector),
 * me: [ the interpreter's words ], dir: this package's folder with a / }
 */

import * as fs from 'fs';
import { VARDIR, SYSNET, BRIDGE, NFT, num, valid_dev, cmd_read } from './common.uc';

const SQM_RUN = getenv('ISP_TESTER_SQM') || '/usr/lib/sqm/run.sh';
const SQM_DIR = getenv('ISP_TESTER_SQM_STATE') || '/var/run/sqm';
const OFF_UNDO = `${VARDIR}/outage.undo`, OFF_STOP = `${VARDIR}/outage.stop`;

function quote(l) { return join(' ', map(l, (a) => `'${replace(`${a}`, /'/g, '')}'`)); }
function sh(l) { return system(`${quote(l)} >/dev/null 2>&1`); }

/* the command line of another script of this package */
function tool(S, name) { return [ ...S.me, `${S.dir}${name}` ]; }

function bridge_list(args) {
	if (!BRIDGE) return [];
	let j;
	try { j = json(cmd_read(`${quote([ BRIDGE, '-j', '-d', ...args ])} 2>/dev/null`) || '[]'); } catch (e) { j = null; }
	return (type(j) == 'array') ? j : [];
}
/* the options of one VLAN: of the bridge (dev = null) or of a port */
function vlan_opts(S, dev) {
	for (let e in bridge_list(dev ? [ 'vlan', 'show', 'dev', dev ] : [ 'vlan', 'global', 'show', 'dev', S.br ]))
		for (let v in (e?.vlans ?? [])) {
			let lo = int(v.vlan ?? v.vid), hi = int(v.vlanEnd ?? lo);
			if (S.vid >= lo && S.vid <= hi) return v;
		}
	return null;
}

function sys_read(path) {
	let t = fs.readfile(`${SYSNET}/${path}`);
	return t == null ? null : num(trim(t), null);
}
function sys_set(path, v) { return fs.writefile(`${SYSNET}/${path}`, `${v}`) != null; }

function global_opt(vlan_name, sys_name) {
	return {
		read: (S) => S.per_vlan ? vlan_opts(S)?.[vlan_name] : sys_read(`${S.br}/bridge/${sys_name}`),
		set: (S, c, v) => S.per_vlan ? sh([ BRIDGE, 'vlan', 'global', 'set', 'vid', S.vid, 'dev', S.br, vlan_name, v ]) == 0 : sys_set(`${S.br}/bridge/${sys_name}`, v)
	};
}
const ADAPT_SN = global_opt('mcast_snooping', 'multicast_snooping'), ADAPT_Q = global_opt('mcast_querier', 'multicast_querier');

/*
 * Snooping on again without a gap in the picture. The table is empty by then,
 * and with a querier of its own the bridge would send every channel nowhere until
 * the decoders have answered (up to 10 s). But when its querier is switched on it
 * asks at once and sends everything everywhere for as long as the answers may
 * take (br_multicast_set_querier: delay_timer), so that comes last. Without one it
 * does so by itself, until the operator has asked and been answered
 * (br_multicast_update_query_timer): then nothing is sent from here
 */
function snoop_on(S, querier) {
	let q = ADAPT_Q.read(S);
	if (q === 1 && querier === 1) ADAPT_Q.set(S, null, 0);
	let ok = ADAPT_SN.set(S, null, 1);
	if (querier != null && ADAPT_Q.read(S) !== querier) ADAPT_Q.set(S, null, querier);
	return ok;
}

function port_flag(name) {
	return { read: (S, c) => sys_read(`${c.port}/brport/${name}`), set: (S, c, v) => sys_set(`${c.port}/brport/${name}`, v) };
}

function wait(cond, tenths) {
	for (let i = 0; i < tenths && !cond(); i++) sleep(100);
	return !!cond();
}

/* SQM instances that run now */
function sqm_list() {
	return sort(map(filter(fs.lsdir(SQM_DIR) ?? [], (f) => match(f, /\.state$/)), (f) => replace(f, /\.state$/, '')));
}

/* no change at all (labcase.uc), remembered for as long as this process runs */
let none = 1;

const ADAPT = {
	none: { read: () => none, set: (S, c, v) => { none = v; return true; } },
	snooping: ADAPT_SN,
	querier: ADAPT_Q,
	port_router: {
		read: (S, c) => S.per_vlan ? vlan_opts(S, c.port)?.mcast_router : sys_read(`${c.port}/brport/multicast_router`),
		set: (S, c, v) => S.per_vlan ? sh([ BRIDGE, 'vlan', 'set', 'vid', S.vid, 'dev', c.port, 'mcast_router', v ]) == 0 : sys_set(`${c.port}/brport/multicast_router`, v)
	},
	port_flood: port_flag('multicast_flood'),
	fast_leave: port_flag('multicast_fast_leave'),
	/* outage-run.uc takes the rules out of the firewall that runs and puts them
	 * back at their place, with a guard of its own */
	offload: {
		read: () => {
			let t = NFT ? cmd_read(`${NFT} list table inet fw4 2>/dev/null`) : null;
			return t ? (match(t, /flow add @/) ? 1 : 0) : null;
		},
		set: (S, c, v) => {
			if (v) {
				if (!fs.stat(OFF_UNDO)) return true;
				fs.writefile(OFF_STOP, '1');
				return wait(() => !fs.stat(OFF_UNDO), 150) || sh([ ...tool(S, 'outage-run.uc'), 'restore' ]) == 0;
			}
			if (fs.stat(OFF_UNDO)) return false;
			system(`${quote([ ...tool(S, 'outage-run.uc'), 'offload', S.secs, S.pid ])} </dev/null >/dev/null 2>&1 &`);
			return wait(() => fs.stat(`${OFF_UNDO}.on`), 50);
		}
	},
	sqm: {
		read: () => fs.stat(SQM_RUN) ? (length(sqm_list()) ? 1 : 0) : null,
		set: (S, c, v) => { sh([ SQM_RUN, v ? 'start' : 'stop' ]); return wait(() => !!length(sqm_list()) == !!v, 50); }
	}
};

function lab_read(S, c) { return ADAPT[c.id].read(S, c); }

/* made, and looked at: a driver may say yes and do nothing */
function lab_set(S, c, v) {
	if (!ADAPT[c.id].set(S, c, v)) return false;
	return ADAPT[c.id].read(S, c) === v;
}

/* all that a change may touch, before and after. Names of ports only: no
 * address and no VLAN number, it goes into a report that is passed on */
function lab_snapshot(S, ports) {
	let o = {};
	for (let id in [ 'snooping', 'querier', 'offload' ]) o[id] = lab_read(S, { id });
	o.sqm = sqm_list();
	for (let p in ports) {
		if (!valid_dev(p)) continue;
		for (let id in [ 'port_router', 'port_flood', 'fast_leave' ]) o[`${id} ${p}`] = lab_read(S, { id, port: p });
		o[`up ${p}`] = (hex(replace(trim(fs.readfile(`${SYSNET}/${p}/flags`) ?? '0'), /^0x/, '')) & 1);
	}
	return o;
}

export { snoop_on, ADAPT, quote, tool, lab_read, lab_set, lab_snapshot };
