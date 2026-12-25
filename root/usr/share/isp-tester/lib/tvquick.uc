'use strict';

/* luci-app-isp-tester: the TV test tab, part 2 - the quick check. It sends
 * nothing. It waits for one general query of the ISP and the time its answers
 * may take, and meanwhile notes what passes: the decoders' reports on the home
 * ports and on the port towards the ISP, the channels' bitrate on both sides,
 * the counters of the ports, the stream's quality, the router's load.
 *
 * quick_judge(D) works on what was noted only (tests/uc/test_tvtest.uc).
 * Every result: { id, res: ok | problem | unknown | na, why, ...numbers };
 * nothing noted is never "ok". */

import { round } from './common.uc';

const QUICK_MAX = 150;      /* s without a general query: given up */
const ANSWER_S = 10;        /* s for the answers when the query does not say */

/* D = {
 *   upto: the uplink's messages are known until then,
 *   secs, mode (querier setting), who (elected querier), snooping (1/0/null),
 *   filter: true = the router drops the ISP's queries,
 *   gq: [ { ts, mr } ], seen: the decoders' messages are visible at the uplink,
 *   whole: no gap in the journal, sw_up: the uplink is a port of the switch chip,
 *   up: [ { grp, ts, k, h } ] reports on the uplink (k: R ours, r another subscriber's),
 *   lan: { port: [ { grp, ts } ] } | null (reports heard on the home ports),
 *   chans: [ { grp, ch, ports, kbps } ] channels watched, decs: decoders on,
 *   fed: [ ports always fed ], blind: { port: true } (no usable counter),
 *   tx: { port: kbit/s }, peer: { kbps, state } | null, peer_port,
 *   ports: { dev: { crc, drop, pause, carrier, speed, duplex, up, uplink } } (increments, null = no data),
 *   q: { grp: { cc, lost, tei, gaps, df, pat, pmt, pcr, secs } }, df_warn, min_kbps,
 *   cpu, sirq, cpu_warn, softnet, tsdrop } */

function q_querier(D) {
	let o = { id: 'querier', who: D.who, mode: D.mode, every: D.every };
	/* asked about one channel, the decoders never hear it: nobody answers */
	if (D.filter) return { ...o, res: 'problem', why: 'filter' };
	if (length(D.gq)) return { ...o, res: 'ok', why: D.snooping === 0 ? 'no_snooping' : D.snooping == null ? 'asks_only' : 'asks' };
	if (D.who == 'none') return { ...o, res: 'problem', why: 'nobody' };
	return { ...o, res: 'unknown', why: 'no_query', secs: D.secs };
}

/* the first report about grp in the time the query left for it */
function first_after(list, grp, a, b) {
	let t = null;
	for (let x in list) if (x.grp == grp && x.ts >= a && x.ts <= b && (t == null || x.ts < t)) t = x.ts;
	return t;
}

function q_general(D) {
	let o = { id: 'general' };
	if (!length(D.chans)) return { ...o, res: 'na', why: 'no_channel' };
	if (D.filter) return { ...o, res: 'na', why: 'filter' };
	let g = D.gq[0];
	if (!g) return { ...o, res: 'unknown', why: 'no_query', secs: D.secs };
	let end = g.ts + (g.mr ?? ANSWER_S) + 1, ms = [], miss = [], other = [];
	let ours = filter(D.up, (x) => x.k == 'R'), foreign = filter(D.up, (x) => x.k == 'r');
	for (let c in D.chans) {
		let t = first_after(ours, c.grp, g.ts, end);
		if (t != null) push(ms, round((t - g.ts) * 1000, 0));
		/* another subscriber answered first: a decoder may stay quiet then */
		else if (first_after(foreign, c.grp, g.ts, end) != null) push(other, c.ch);
		else push(miss, c.ch);
	}
	o = { ...o, n: length(D.chans), ok: length(ms), ms: length(ms) ? max(...ms) : null, lim: g.mr, miss };
	if (length(miss)) return D.seen && D.whole ? { ...o, res: 'problem', why: 'missing' } : { ...o, res: 'unknown', why: D.seen ? 'gap' : 'blind' };
	if (length(other)) return { ...o, res: 'unknown', why: 'foreign' };
	return { ...o, res: 'ok', why: 'answered' };
}

const PASS_S = 1.0;         /* s from the home port to the port towards the ISP */
function q_uplink(D) {
	let o = { id: 'uplink' };
	if (!length(D.chans)) return { ...o, res: 'na', why: 'no_channel' };
	if (D.lan == null) return { ...o, res: 'unknown', why: 'no_listen' };
	let ours = filter(D.up, (x) => x.k == 'R'), ms = [], lost = 0, heard = 0;
	for (let p, l in D.lan)
		for (let x in l) {
			if (!length(filter(D.chans, (c) => c.grp == x.grp))) continue;
			/* (the uplink's messages are read a moment later: not here yet, not lost) */
			if (D.upto != null && x.ts > D.upto - PASS_S) continue;
			heard++;
			let t = first_after(ours, x.grp, x.ts - 0.02, x.ts + PASS_S);
			if (t != null) push(ms, max(0, round((t - x.ts) * 1000, 1)));
			else lost++;
		}
	o = { ...o, heard, ok: length(ms), lost, ms: length(ms) ? max(...ms) : null, up: length(ours) };
	/* the switch chip passes them by itself: not seen here is not lost */
	if (!heard) return { ...o, res: 'unknown', why: length(ours) ? 'hardware' : 'none' };
	if (lost && (D.sw_up || !D.whole)) return { ...o, res: 'unknown', why: D.sw_up ? 'hardware' : 'gap' };
	if (lost) return { ...o, res: 'problem', why: 'lost' };
	return { ...o, res: 'ok', why: 'passed' };
}

function q_suppress(D) {
	let o = { id: 'suppress' };
	if (!length(D.chans)) return { ...o, res: 'na', why: 'no_channel' };
	let same = filter(D.chans, (c) => length(c.ports) >= 2)[0];
	if (!same) return { ...o, res: 'na', why: 'one_decoder' };
	let g = D.gq[0];
	if (!g) return { ...o, res: 'unknown', why: 'no_query' };
	if (D.lan == null) return { ...o, res: 'unknown', why: 'no_listen' };
	let end = g.ts + (g.mr ?? ANSWER_S) + 1, spoke = [], quiet = [];
	/* (a port nobody listened to is not a quiet one) */
	let heard = filter(same.ports, (p) => D.lan[p] != null);
	if (length(heard) < 2) return { ...o, res: 'unknown', why: 'no_listen' };
	for (let p in heard) push(first_after(D.lan[p], same.grp, g.ts, end) != null ? spoke : quiet, p);
	o = { ...o, ch: same.ch, spoke, quiet };
	if (!length(spoke)) return { ...o, res: 'unknown', why: 'hardware' };
	if (!length(quiet)) return { ...o, res: 'ok', why: 'all' };
	/* the quiet port loses the channel when its entry runs out - unless it is always fed */
	let bare = filter(quiet, (p) => index(D.fed ?? [], p) < 0);
	return length(bare) ? { ...o, res: 'problem', why: 'silent', ports: bare } : { ...o, res: 'ok', why: 'fed' };
}

function q_ports(D) {
	let o = { id: 'ports' };
	if (!length(D.chans)) return { ...o, res: 'na', why: 'no_channel' };
	let want = {}, list = [], bad = [], blind = [];
	for (let c in D.chans) for (let p in c.ports) want[p] = (want[p] ?? 0) + c.kbps;
	for (let p, k in want) {
		if (!(k > 0)) continue;
		let tx = D.blind?.[p] ? null : D.tx?.[p];
		push(list, { port: p, up: round(k, 0), tx: tx != null ? round(tx, 0) : null });
		if (tx == null) push(blind, p);
		else if (tx < k * 0.8) push(bad, p);
	}
	o = { ...o, list };
	if (D.peer?.kbps != null && D.peer.state == 'playing') o.peer = D.peer.kbps;
	if (length(bad)) return { ...o, res: 'problem', why: 'short', ports: bad };
	if (!length(list) || length(blind) == length(list)) return { ...o, res: 'unknown', why: length(list) ? 'blind' : 'no_rate' };
	if (length(blind)) return { ...o, res: 'unknown', why: 'blind', ports: blind };
	return { ...o, res: 'ok', why: 'fed' };
}

function q_links(D) {
	let o = { id: 'links', list: [] }, bad = [], known = 0;
	for (let dev, p in (D.ports ?? {})) {
		let why = [];
		/* (a port at home without a link is a device switched off; the one towards
		 * the ISP that lost it during the check is the fault looked for) */
		if (p.up === false && !(p.uplink && p.carrier > 0)) continue;
		if (p.crc > 0) push(why, 'crc');
		if (p.drop > 0) push(why, 'drop');
		if (p.carrier > 0) push(why, 'carrier');
		if (p.duplex == 'half') push(why, 'half');
		if (p.crc != null || p.drop != null) known++;
		if (length(why)) push(bad, dev);
		push(o.list, { dev, uplink: p.uplink ? 1 : 0, crc: p.crc, drop: p.drop, pause: p.pause, carrier: p.carrier, speed: p.speed, duplex: p.duplex, bad: why });
	}
	if (length(bad)) return { ...o, res: 'problem', why: 'errors', ports: bad,
		uplink: length(filter(o.list, (x) => x.uplink && length(x.bad))) > 0 };
	if (!known) return { ...o, res: 'unknown', why: 'no_counters' };
	return { ...o, res: 'ok', why: 'clean' };
}

function q_quality(D) {
	let o = { id: 'quality' };
	if (!length(D.chans)) return { ...o, res: 'na', why: 'no_channel' };
	let s = { cc: 0, lost: 0, tei: 0, gaps: 0, df: 0, pat: 0, pmt: 0, pcr: 0, secs: 0 }, n = 0;
	for (let c in D.chans) {
		let q = D.q?.[c.grp];
		if (!q || !(q.secs >= 10)) continue;
		n++;
		for (let k in [ 'cc', 'lost', 'tei', 'gaps', 'pat', 'pmt', 'pcr' ]) s[k] += q[k] ?? 0;
		s.df = max(s.df, q.df ?? 0);
		s.secs = max(s.secs, q.secs);
	}
	if (!n) return { ...o, res: 'unknown', why: 'no_stream' };
	o = { ...o, ...s, secs: round(s.secs, 0) };
	/* lost here, in this router: says nothing of the ISP's stream */
	if (s.cc + s.tei > 0 && D.tsdrop > 0) return { ...o, res: 'unknown', why: 'own_drops' };
	if (s.cc + s.tei > 0) return { ...o, res: 'problem', why: 'loss' };
	if (s.gaps > 0) return { ...o, res: 'problem', why: 'pause' };
	if (s.pat + s.pmt > 0) return { ...o, res: 'problem', why: 'tables' };
	if (D.df_warn > 0 && s.df >= D.df_warn) return { ...o, res: 'problem', why: 'jitter' };
	return { ...o, res: 'ok', why: 'clean' };
}

function q_load(D) {
	let o = { id: 'load', cpu: D.cpu, sirq: D.sirq, softnet: D.softnet, tsdrop: D.tsdrop };
	if (D.cpu == null && D.softnet == null) return { ...o, res: 'unknown', why: 'no_data' };
	if (D.softnet > 0 || D.tsdrop > 0) return { ...o, res: 'problem', why: 'drops' };
	if (D.cpu != null && D.cpu >= (D.cpu_warn > 0 ? D.cpu_warn : 90)) return { ...o, res: 'problem', why: 'busy' };
	return { ...o, res: 'ok', why: 'idle' };
}

function quick_judge(D) {
	return map([ q_querier, q_general, q_uplink, q_suppress, q_ports, q_links, q_quality, q_load ], (f) => f(D));
}

/* is there enough? s = seconds running, gq = the first general query, t = now.
 * null = go on, else 'done' / 'no_query' */
function quick_ready(s, gq, t) {
	if (gq) return (t >= gq.ts + (gq.mr ?? ANSWER_S) + 2 && s >= 15) ? 'done' : null;
	return (s >= QUICK_MAX) ? 'no_query' : null;
}

export { quick_judge, quick_ready, QUICK_MAX };
