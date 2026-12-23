'use strict';

/* luci-app-isp-tester: "always feed TV to these ports" (see ../tvport-gen.uc,
 * which sets it). The collector sets nothing: it reads the generator's
 * outcome and what each chosen port really has in the IPTV VLAN
 * (`bridge -d vlan show`: mcast_router), and says so when it differs.
 * init(ctx) gives it cfg */

import * as fs from 'fs';
import { VARDIR, BRIDGE, mono, valid_dev } from './common.uc';
import { bridge_json } from './sysinfo.uc';

let C = null;

function tvport_init(ctx) { C = ctx; }

const STATUS = `${VARDIR}/tvport.json`;
/* the value the generator sets */
const WANT = 2;

/* st = tvport-gen.uc's outcome; ports = [ { port, have } ], have = the
 * port's mcast_router in the IPTV VLAN now (null = cannot be read: not in
 * the VLAN, no such port); snoop = IGMP snooping in the IPTV VLAN
 * (1 / 0 / null = unknown), from the querier module; whole = the bridge snoops
 * for all VLANs together: it does not look at the per-VLAN value then */
let tv = { m: null, st: null, st_mtime: null, ports: [], vlan: null, up: null, snoop: null, whole: false };

/* the per-VLAN options of one port (iproute2 >= 5.15 prints them with -d;
 * ranges of VLANs with the same options come as vlan..vlanEnd) */
function have_of(port, vid) {
	for (let e in (bridge_json(`-d vlan show dev ${port}`) ?? [])) {
		if (e?.ifname != port) continue;
		for (let v in (e.vlans ?? [])) {
			let lo = int(v.vlan ?? v.vid), hi = int(v.vlanEnd ?? lo);
			if (vid >= lo && vid <= hi) return (v.mcast_router != null) ? int(v.mcast_router) : null;
		}
	}
	return null;
}

/* once a minute (and at once after a settings change: the status file is
 * new). vl = the IPTV module's VLAN (upstream port), conf = the querier
 * module's view of the VLAN (snooping) */
function tvport_tick(vl, conf) {
	let m = mono(), s = fs.stat(STATUS);
	let changed = (s?.mtime ?? null) != tv.st_mtime;
	tv.snoop = conf?.snooping ?? null;
	tv.whole = conf?.per_vlan === false && conf.snooping === 1;
	tv.up = vl?.upstream ?? null;
	if (tv.m != null && m - tv.m < 60 && !changed) return;
	tv.m = m;
	if (changed) {
		try { tv.st = json(fs.readfile(STATUS) || 'null'); } catch (e) { tv.st = null; }
		tv.st_mtime = s?.mtime ?? null;
	}
	let vid = C.cfg.iptv.vlan || 0;
	tv.vlan = vid || null;
	tv.ports = [];
	if (!vid || !BRIDGE) return;
	for (let p in C.cfg.tvport.ports) {
		/* never set on the port towards the ISP: not compared either */
		if (!valid_dev(p) || p == tv.up) continue;
		push(tv.ports, { port: p, have: have_of(p, vid) });
	}
}

/* for the overview and the settings page: null = not in use */
function tvport_out() {
	let P = C.cfg.tvport.ports;
	if (!length(P)) return null;
	let ports = map(tv.ports, (x) => ({ port: x.port, want: WANT, have: x.have }));
	/* differs: read, and not what was set (a port that cannot be read is
	 * shown as such, not warned about: it may be down or not in the VLAN) */
	let diff = map(filter(ports, (x) => x.have != null && x.have != WANT), (x) => x.port);
	return { ports, diff, active: tv.whole ? [] : map(filter(ports, (x) => x.have == WANT), (x) => x.port),
		vlan: tv.vlan, upstream: tv.up, snooping: tv.snoop,
		skipped: tv.st?.skipped ?? [], err: tv.st?.err ?? (tv.whole ? 'no_vlan_snooping' : null), failed: tv.st?.failed ?? null,
		script: tv.st ? { path: tv.st.path, exists: tv.st.exists, ours: tv.st.ours, sysupgrade: tv.st.sysupgrade } : null };
}

export { tvport_init, tvport_tick, tvport_out, have_of, tv };
