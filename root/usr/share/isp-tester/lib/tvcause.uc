'use strict';

/* luci-app-isp-tester: the TV test tab, part 4 - what the tests say together:
 * the possible causes of the TV freezes, each confirmed / likely / excluded /
 * unknown, with the numbers behind it. One case never confirms anything
 * (MIN_CASES). R = { obs: obs_out(), quick: [ results ], active: [ results ],
 * log: { h, port_stall, link, loss, load } } - log: entries of the timeline of
 * the last h hours. */

const MIN_CASES = 3;
const MANY = 20;            /* so many answered questions without a stop exclude a cause */
const LONG_S = 23 * 3600;   /* s an observation must have run to exclude what it did not see: one of
                             * 24 h less the short gaps of a restart */

function by_id(list) {
	let o = {};
	for (let x in (list ?? [])) o[x.id] = x;
	return o;
}

/* questions about channels watched here: { n, stop, back } of the rows that fit */
function rows(obs, src, ans) {
	let o = { n: 0, stop: 0 };
	for (let r in (obs?.rows ?? []))
		if (r.watched && (src == null || r.src == src) && index(ans, r.ans) >= 0) { o.n += r.n; o.stop += r.stop; }
	return o;
}

function verdict(cases, some, none) {
	return (cases >= MIN_CASES) ? 'confirmed' : (cases > 0 || some) ? 'likely' : none ? 'excluded' : 'unknown';
}

function causes(R) {
	let obs = R.obs, q = by_id(R.quick), a = by_id(R.active), log = R.log ?? {}, out = [];
	let add = (c, v, ev) => push(out, { c, v, ev: filter(ev, (x) => x != null) });
	let ran = obs ? ((obs.end ?? obs.now ?? 0) - obs.from - (obs.gap_s ?? 0)) : 0;
	let ev_row = (r) => r.n ? { k: 'obs', n: r.n, stop: r.stop } : null;
	let ev_t = (x) => x ? { k: 'test', id: x.id, res: x.res, why: x.why, n: x.n, cut: x.cut } : null;

	/* 1: after a question nobody here caused. Only the observation can tell */
	let ext = rows(obs, 'out', [ 'ok' ]);
	add('cut_out', verdict(ext.stop, false, ext.n >= MANY), [ ev_row(ext) ]);

	/* 2: after a leave from here */
	let hom = rows(obs, 'home', [ 'ok' ]), a3 = a.a3, a11 = a.a11;
	let tested = max(a11?.cut ?? 0, 0);
	add('cut_home', verdict(max(hom.stop, tested), (a3?.cut ?? 0) > 0, a11?.res == 'ok' && a11.n >= MANY - 2 && !hom.stop),
		[ ev_row(hom), ev_t(a3), ev_t(a11) ]);

	/* 3: the answer late or none */
	let bad = rows(obs, null, [ 'late', 'edge', 'none' ]), all = rows(obs, null, [ 'ok', 'late', 'edge', 'none' ]);
	add('no_answer', verdict(bad.stop, q.general?.res == 'problem' || q.suppress?.res == 'problem',
		all.n >= MANY && !bad.n && q.general?.res == 'ok'), [ all.n ? { k: 'answers', n: all.n, bad: bad.n, stop: bad.stop } : null, ev_t(q.general), ev_t(q.suppress) ]);

	/* 4: the router keeps the reports or the questions to itself */
	add('router_block', verdict(0, q.uplink?.res == 'problem' || q.querier?.why == 'filter', q.uplink?.res == 'ok' && q.querier?.res == 'ok'),
		[ ev_t(q.querier), ev_t(q.uplink) ]);

	/* 5: here, but not on the decoder's port */
	add('home_port', verdict(log.port_stall ?? 0, q.ports?.res == 'problem', q.ports?.res == 'ok' && log.port_stall === 0 && log.h >= 24),
		[ ev_t(q.ports), log.port_stall ? { k: 'log', n: log.port_stall, h: log.h } : null ]);

	/* 6: the cable or the port towards the ISP */
	let link = (log.link ?? 0) + (obs?.nq?.link ?? 0);
	for (let r in (obs?.rows ?? [])) link += r.link ?? 0;
	add('cable', verdict(link, q.links?.res == 'problem' && q.links.uplink, q.links?.res == 'ok' && link == 0 && log.link === 0 && log.h >= 24),
		[ ev_t(q.links), link ? { k: 'log', n: link, h: log.h } : null ]);

	/* 7: lost or uneven before the router */
	add('loss', verdict(log.loss ?? 0, q.quality?.res == 'problem', q.quality?.res == 'ok' && log.loss === 0 && log.h >= 24),
		[ ev_t(q.quality), log.loss ? { k: 'log', n: log.loss, h: log.h } : null ]);

	/* 8: gone without a question, though reports went out */
	let nq = obs?.nq?.rep ?? 0;
	add('silent_cut', verdict(nq, false, obs != null && nq == 0 && ran >= LONG_S && obs.watch_s >= 4 * 3600),
		[ obs ? { k: 'silent', n: nq, h: int(ran / 3600) } : null ]);

	/* 9: the router or the line has too much to do */
	add('load', verdict(log.load ?? 0, q.load?.res == 'problem', q.load?.res == 'ok' && log.load === 0 && log.h >= 24),
		[ ev_t(q.load), log.load ? { k: 'log', n: log.load, h: log.h } : null ]);

	/* would a helper that answers for the decoders do any good? Only what was measured */
	let back = [], longest = [];
	for (let r in (obs?.rows ?? [])) if (r.watched && r.ans == 'ok' && r.back != null) { push(back, r.back); push(longest, r.back_max ?? r.back); }
	let a6 = a.a6, a7 = a.a7;
	let helper = {
		prevent: (a6?.why == 'helps') ? 'yes' : (a6?.why == 'no_help') ? 'no' : 'unknown',
		cut: a6?.cut, n: a6?.n, base: a6?.base, base_n: a6?.base_n,
		/* a channel asked for again at once comes back sooner than it did by itself */
		shorten: (a7?.res == 'ok' && length(back)) ? ((max(...back) * 1000 > 2 * a7.ms) ? 'yes' : 'no') : (a7?.res == 'problem' ? 'no' : 'unknown'),
		ms: a7?.ms, back: length(longest) ? max(...longest) : null
	};
	return { list: out, helper };
}

export { causes, MIN_CASES };
