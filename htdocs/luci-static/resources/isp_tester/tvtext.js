'use strict';
'require baseclass';

/*
 * The texts of the TV test tab (iptvtest.js), also used by the report and the
 * analysis on the overview: what each test does, what its result means, the
 * causes. The router sends codes and numbers only (lib/tvquick.uc,
 * tvactive.uc, tvcause.uc) - never an address, a MAC or a VLAN.
 */

/* numbers in the LuCI language (System → Language) */
var LOCALE = (function() {
	var l = (document.documentElement.getAttribute('lang') || '').replace(/_/g, '-');
	if (!l || l === 'auto') return undefined;
	try { Intl.DateTimeFormat.supportedLocalesOf([ l ]); return l; } catch (e) { return undefined; }
})();

function num(v, dec) {
	return Number(v).toLocaleString(LOCALE, { minimumFractionDigits: 0, maximumFractionDigits: dec || 0 });
}

/* a time in ms, in seconds from 1 s on */
function ms(v) {
	if (v == null) return '–';
	return v >= 1000 ? _('%s s').format(num(v / 1000, 1)) : _('%s ms').format(num(v, v < 10 ? 1 : 0));
}

function secs(s) {
	if (s == null) return '–';
	if (s >= 3600) return _('%s h').format(num(s / 3600, 1));
	if (s >= 120) return _('%s min').format(num(s / 60));
	return _('%s s').format(num(s, s < 10 ? 1 : 0));
}

function mbit(kbps) {
	return _('%s Mbit/s').format(num(kbps / 1000, 1));
}

function resText(res) {
	switch (res) {
	case 'ok':      return _('OK');
	case 'problem': return _('problem');
	case 'na':      return _('not applicable');
	default:        return _('undetermined');
	}
}

/* what a test is: [ title, one sentence ] */
function title(id) {
	switch (id) {
	case 'querier':  return _('Does the ISP ask who is watching');
	case 'general':  return _('Do the decoders answer the ISP');
	case 'uplink':   return _('Does the router pass the answers on');
	case 'suppress': return _('Does every decoder answer for itself');
	case 'ports':    return _('Does the channel reach every decoder');
	case 'links':    return _('Cables and ports');
	case 'quality':  return _('Quality of the stream');
	case 'load':     return _('Load of the router');
	case 'a1':  return _('Asking for a channel');
	case 'a2':  return _('Leaving it, nobody answers');
	case 'a3':  return _('One viewer leaves, another answers');
	case 'a4':  return _('How late an answer may come');
	case 'a5':  return _('Answering only the second question');
	case 'a6':  return _('Answer sent three times');
	case 'a7':  return _('Asking again right after a cut');
	case 'a8':  return _('No answer to the general queries');
	case 'a9':  return _('Leaving and coming back');
	case 'a10': return _('A second channel at once');
	case 'a11': return _('One leaves, another answers – series');
	default:    return id;
	}
}

function descr(id) {
	switch (id) {
	case 'a1':  return _('How long the ISP takes to send a channel.');
	case 'a2':  return _('Whether and how often the ISP asks, and when it stops the channel.');
	case 'a3':  return _('Whether the channel stays when somebody still watches – it should.');
	case 'a4':  return _('Answers after 0.2 to 1.5 s: the ISP\'s real time limit.');
	case 'a5':  return _('Whether the ISP gives a second chance.');
	case 'a6':  return _('Whether repeating the answer makes cuts rarer than in A11.');
	case 'a7':  return _('How fast the channel comes back when asked for at once.');
	case 'a8':  return _('How long the ISP keeps a channel nobody confirms (up to 6 min).');
	case 'a9':  return _('Whether an order placed 0.5 to 5 s after leaving gets lost.');
	case 'a10': return _('Whether the order for one channel breaks the other (double bitrate for 10 s).');
	case 'a11': return _('How often the ISP cuts the channel in spite of a correct answer.');
	default:    return '';
	}
}

/* x = { id, res, why, ...numbers }: one sentence with the numbers */
function why(x) {
	var list = function(l) { return (l || []).join(', '); };
	if (x.why === 'no_channel') return _('Nobody was watching a channel – switch a decoder on and repeat.');
	if (x.why === 'no_stream' && x.id.charAt(0) === 'a') return _('The ISP did not send the test channel. It may be outside the subscription, or the ISP does not accept requests without an address (0.0.0.0).');
	if (x.why === 'not_run') return _('Not carried out.');
	if (x.why === 'part') return _('Broken off after %d of %d attempts; no problem until then.').format(x.part[0], x.part[1]);
	if (x.why === 'no_ask') return x.id === 'a2'
		? _('The ISP stopped the channel without asking, %s after the leave.').format(ms(x.ms))
		: _('The ISP did not ask, so there was nothing to answer.');
	if (x.why === 'never_cut') return _('The ISP did not stop the channel within the time of the test.');
	switch (x.id + ':' + x.why) {
	case 'querier:asks':     return _('The ISP asks about every %s, and the router sends a channel only to the ports that watch it.').format(secs(x.every));
	case 'querier:asks_only': return _('The ISP asks about every %s. Whether the router sends a channel only to the ports that watch it could not be read.').format(secs(x.every));
	case 'querier:no_snooping': return _('The ISP asks about every %s. The router sends every channel to every port.').format(secs(x.every));
	case 'querier:filter':   return _('The setting “Only the router” drops the ISP\'s queries: nobody can answer when it asks about a channel.');
	case 'querier:nobody':   return _('Nobody asks in the IPTV VLAN: the subscriptions will expire.');
	case 'querier:no_query': return _('No general query came within %s.').format(secs(x.secs));
	case 'general:filter':   return _('The ISP\'s queries are dropped on this router, the decoders do not hear them.');
	case 'general:no_query': return _('No general query came within %s – nothing to answer.').format(secs(x.secs));
	case 'general:answered': return _('A report went out for each of the %d channels watched, at the latest after %s.').format(x.n, ms(x.ms));
	case 'general:missing':  return _('No report went out for: %s.').format(list(x.miss));
	case 'general:gap':      return _('A report was not seen, but some messages were not recorded.');
	case 'general:blind':    return _('The decoders\' reports cannot be seen on the ISP port (the switch chip passes them by itself).');
	case 'general:foreign':  return _('Another subscriber answered first, so a decoder here may rightly have kept quiet.');
	case 'uplink:no_listen': return _('It was not possible to listen on the decoder ports.');
	case 'uplink:hardware':  return _('The reports reach the ISP port but are not visible on the decoder ports (or the other way round): the switch chip passes them by itself. No fault of the router can be concluded.');
	case 'uplink:none':      return _('No decoder sent a report during the check.');
	case 'uplink:gap':       return _('A report was not seen on the ISP port, but some messages were not recorded.');
	case 'uplink:lost':      return _('%d of %d reports from the decoders did not get to the ISP port.').format(x.lost, x.heard);
	case 'uplink:passed':    return _('All %d reports from the decoders got to the ISP port, at most %s later.').format(x.heard, ms(x.ms));
	case 'suppress:one_decoder': return _('Needs the same channel on two decoders at different ports.');
	case 'suppress:no_query': return _('No general query came, so no decoder had to answer.');
	case 'suppress:no_listen': return _('It was not possible to listen on the decoder ports.');
	case 'suppress:hardware': return _('No report is visible on the decoder ports: the switch chip passes them by itself.');
	case 'suppress:all':     return _('Each decoder answered for itself.');
	case 'suppress:fed':     return _('The decoder at %s kept quiet after hearing another one, but “Always feed TV to these ports” makes up for it.').format(list(x.quiet));
	case 'suppress:silent':  return _('The decoder at %s kept quiet after hearing another one, and the port is not set to “Always feed TV to these ports”: it may lose the channel.').format(list(x.ports));
	case 'ports:short':      return _('Port %s got less than what came from the ISP: %s.').format(list(x.ports), rates(x));
	case 'ports:blind':      return _('The counters of the port do not show what the switch chip passes on by itself.');
	case 'ports:no_rate':    return _('The bitrate of the channel is not known.');
	case 'ports:fed':        return _('Every decoder port got the whole channel: %s.').format(rates(x)) + (x.peer != null ? ' ' + _('The second router receives %s.').format(mbit(x.peer)) : '');
	case 'links:errors':     return _('New errors during the check: %s.').format((x.list || []).filter(function(p) { return (p.bad || []).length; }).map(function(p) { return p.dev + ' – ' + p.bad.map(function(b) { return linkBad(b, p); }).join(', '); }).join('; '));
	case 'links:no_counters': return _('The ports give no error counters.');
	case 'links:clean':      return _('No new errors, drops or link losses on %d ports.').format((x.list || []).length);
	case 'quality:no_stream': return _('The stream could not be followed long enough.');
	case 'quality:own_drops': return _('Packets were missing, but this router dropped some itself: the ISP cannot be judged.');
	case 'quality:loss':     return _('%d packets lost in %s.').format(x.lost + x.tei, secs(x.secs));
	case 'quality:pause':    return _('The stream paused %d times without losing packets.').format(x.gaps);
	case 'quality:tables':   return _('Data the decoder needs to start the picture was missing (%d×).').format(x.pat + x.pmt);
	case 'quality:jitter':   return _('Uneven delivery: the decoder needed up to %s of buffer.').format(ms(x.df));
	case 'quality:clean':    return _('No packet lost in %s, at most %s of buffer needed.').format(secs(x.secs), ms(x.df));
	case 'load:no_data':     return _('The load could not be read.');
	case 'load:drops':       return _('The router dropped packets because it could not keep up (%d).').format((x.softnet || 0) + (x.tsdrop || 0));
	case 'load:busy':        return _('The busiest core was at %d%%.').format(x.cpu);
	case 'load:idle':        return _('Nothing dropped, the busiest core at %d%%.').format(x.cpu || 0);

	case 'a1:came':     return _('The channel came %d of %d times, usually after %s (at most %s).').format(x.ok, x.n, ms(x.ms), ms(x.max));
	case 'a1:slow':     return _('The channel came late: usually after %s, at most %s.').format(ms(x.ms), ms(x.max));
	case 'a1:missing':  return _('The channel came only %d of %d times.').format(x.ok, x.n);
	case 'a2:asks':     return _('The ISP asks %d× (first after %s, waits %s) and stops the channel %s after the leave.').format(x.q, ms(x.q_ms), ms(x.lim), ms(x.ms));
	case 'a3:kept': case 'a11:kept': return _('The channel stayed in all %d attempts; the answer went out %s after the question.').format(x.n, ms(x.ans));
	case 'a3:cut': case 'a11:cut':   return _('The ISP cut the channel in %d of %d attempts although the answer went out in time (%s after the question).').format(x.cut, x.n, ms(x.ans));
	case 'a3:late': case 'a6:late': case 'a11:late': return _('The answers did not go out in time – this router was too slow.');
	case 'a3:no_ask_cut': case 'a6:no_ask_cut': case 'a11:no_ask_cut': return _('The ISP stopped the channel without asking. It probably counts the viewers by address, and both test viewers share one: this test proves nothing here.');
	case 'a4:limit':    return _('An answer after %s was enough, one after %s was not (the question allows %s).').format(ms(x.kept), ms(x.cut), ms(x.lim));
	case 'a4:lenient':  return _('Even an answer after %s was enough (the question allows %s).').format(ms(x.kept), ms(x.lim));
	case 'a4:early':    return _('An answer after %s was not enough although the question allows %s.').format(ms(x.cut), ms(x.lim));
	case 'a5:one_question': return _('The ISP asks only once: it gives no second chance.');
	case 'a5:second':   return _('Answering the second question was enough.');
	case 'a5:cut':      return _('The ISP asks again, but cut the channel although the second question was answered.');
	case 'a6:no_base':  return _('Needs the result of A11 to compare with.');
	case 'a6:nothing':  return _('There was no cut in A11, so there is nothing to improve.');
	case 'a6:helps':    return _('Repeating helps: %d cuts in %d attempts instead of %d in %d.').format(x.cut, x.n, x.base, x.base_n);
	case 'a6:no_help':  return _('Repeating does not help: %d cuts in %d attempts, %d in %d without it.').format(x.cut, x.n, x.base, x.base_n);
	case 'a6:unclear':  return _('Too small a difference: %d cuts in %d attempts, %d in %d without repeating.').format(x.cut, x.n, x.base, x.base_n);
	case 'a7:back':     return _('Asked for again right after the cut, the channel is back after %s (at most %s).').format(ms(x.ms), ms(x.max));
	case 'a7:slow':     return _('Asked for again right after the cut, the channel came back late: after %s.').format(ms(x.max));
	case 'a7:missing':  return _('Asked for again right after the cut, the channel came back only %d of %d times.').format(x.ok, x.n);
	case 'a8:no_query': return _('No general query came during the test.');
	case 'a8:foreign':  return _('The ISP asked about the test channel meanwhile and got an answer, so the time could not be measured. Repeat the test.');
	case 'a8:cut':      return _('Without answers the ISP stopped the channel after %s.').format(secs(x.s));
	case 'a8:kept':     return _('The ISP kept sending for %s without a single answer.').format(secs(x.lim));
	case 'a9:back':     return _('The channel came back in all %d attempts.').format(x.n);
	case 'a9:lost':     return _('The order got lost when coming back after %s.').format((x.list || []).filter(function(a) { return !a.back; }).map(function(a) { return ms(a.away); }).join(', '));
	case 'a10:both':    return _('Both channels came at the same time.');
	case 'a10:no_second': return _('The second channel did not come; the first one stayed.');
	case 'a10:cut':     return _('Asking for the second channel stopped the first one.');
	default:            return resText(x.res);
	}
}

function rates(x) {
	return (x.list || []).map(function(p) { return p.port + ' ' + (p.tx != null ? mbit(p.tx) : '?') + ' / ' + mbit(p.up); }).join(', ');
}

function linkBad(b, p) {
	switch (b) {
	case 'crc':     return _('%d damaged packets').format(p.crc);
	case 'drop':    return _('%d dropped packets').format(p.drop);
	case 'carrier': return _('the link was lost %d×').format(p.carrier);
	default:        return _('half duplex');
	}
}

/* the last result of each active test, measured with the versions ver: A8 done by
 * itself after the full set leaves the others standing, and a run that got
 * nowhere does not take the place of a good one (as newest_active, tvtest.uc).
 * ts: of an older run */
function lastActive(list, ver) {
	var key = function(v) { v = v || {}; return [ v.o, v.k, v.p ].join('|'); };
	var weak = function(x) { return x.res === 'unknown' && [ 'not_run', 'no_stream', 'part' ].indexOf(x.why) >= 0; };
	var by = {}, top = null;
	for (var i = list.length - 1; i >= 0; i--) {
		var a = list[i].active;
		if (!a || key(list[i].ver) !== key(ver)) continue;
		top = top || a;
		(a.res || []).forEach(function(x) {
			if (!by[x.id] || (weak(by[x.id]) && !weak(x))) by[x.id] = a === top ? x : Object.assign({}, x, { ts: a.ts });
		});
	}
	return top && Object.assign({}, top, { res: Object.keys(by).sort(function(p, q) { return +p.slice(1) - +q.slice(1); }).map(function(id) { return by[id]; }) });
}

/* the newest part (quick, obs) measured with the versions ver */
function lastPart(list, what, ver) {
	var key = function(v) { v = v || {}; return [ v.o, v.k, v.p ].join('|'); };
	for (var i = list.length - 1; i >= 0; i--) if (list[i][what] && key(list[i].ver) === key(ver)) return list[i][what];
	return null;
}

/* ---- the observation */
function srcText(s) {
	switch (s) {
	case 'out':  return _('probably from outside your home');
	case 'home': return _('after a leave at home');
	default:     return _('no question seen');
	}
}

function ansText(a) {
	switch (a) {
	case 'ok':   return _('answered in time');
	case 'edge': return _('answered at the last moment');
	case 'late': return _('answered too late');
	case 'none': return _('no answer');
	case 'rep':  return _('reports went out before');
	case 'norep': return _('no report went out for long');
	default:     return _('not known');
	}
}

function backText(by) {
	switch (by) {
	case 'rep':   return _('a decoder asked again');
	case 'gq':    return _('the answer to the general query');
	case 'join':  return _('another channel was chosen');
	case 'zap':   return _('the viewer gave up');
	case 'never': return _('not back within 5 min');
	default:      return _('not known');
	}
}

/* watched questions of one kind: { n, stop } */
function obsSum(o, src, ans) {
	var r = { n: 0, stop: 0 };
	((o && o.rows) || []).forEach(function(x) {
		if (x.watched && (!src || x.src === src) && ans.indexOf(x.ans) >= 0) { r.n += x.n; r.stop += x.stop; }
	});
	return r;
}

/* ---- the causes */
function causeText(c) {
	switch (c) {
	case 'cut_out':      return _('The ISP cuts the channel in spite of an answer in time, after a question caused outside your home');
	case 'cut_home':     return _('The ISP cuts the channel in spite of an answer in time, after somebody at home left it');
	case 'no_answer':    return _('The answer comes too late or not at all (decoder, second router, decoders silencing each other)');
	case 'router_block': return _('The router does not pass the messages on, or its filter drops them');
	case 'home_port':    return _('A port at home does not get the channel although it arrives');
	case 'cable':        return _('Cable or port towards the ISP (errors, lost link)');
	case 'loss':         return _('Loss or uneven delivery before the router');
	case 'silent_cut':   return _('The channel vanishes without any question although reports went out');
	case 'load':         return _('The router or the line is overloaded');
	default:             return c;
	}
}

function verdictText(v) {
	switch (v) {
	case 'confirmed': return _('confirmed');
	case 'likely':    return _('probable');
	case 'excluded':  return _('ruled out');
	default:          return _('undetermined');
	}
}

/* plain: without the number of the test (A11) */
function evText(e, plain) {
	switch (e.k) {
	case 'obs':     return _('observation: %d of %d cut in spite of the answer').format(e.stop, e.n);
	case 'answers': return _('observation: %d of %d questions not answered in time, %d stops after them').format(e.bad, e.n, e.stop);
	case 'silent':  return _('observation: %d stops without a question in %d h').format(e.n, e.h);
	case 'log':     return _('timeline: %d× in %d h').format(e.n, e.h);
	case 'test':    return (/^a\d/.test(e.id) && !plain ? e.id.toUpperCase() : title(e.id)) + ': ' + (e.cut != null && e.n ? _('%d of %d cut').format(e.cut, e.n) : resText(e.res));
	default:        return '';
	}
}

/* would answering for the decoders help? [ sentence, ... ] */
function helperText(h) {
	if (!h) return [];
	var out = [];
	out.push(h.prevent === 'yes' ? _('Repeated answers would prevent part of the freezes: %d cuts in %d attempts instead of %d in %d (A6).').format(h.cut, h.n, h.base, h.base_n)
		: h.prevent === 'no' ? _('Repeated answers would not prevent the freezes (A6).')
		: _('Whether repeated answers would prevent the freezes is undetermined: that takes cuts in A11 and the test A6.'));
	out.push(h.shorten === 'yes' ? _('Asking for the channel again at once would shorten them: back after %s (A7) instead of up to %s.').format(ms(h.ms), secs(h.back))
		: h.shorten === 'no' ? _('Asking for the channel again at once would not shorten them noticeably (A7).')
		: _('Whether asking again at once would shorten them is undetermined: that takes the test A7 and a cut seen by the observation.'));
	return out;
}

/* a freeze put beside the observation: '' = says nothing about this one */
function stallNote(d, t) {
	var src = d && (d.who === 'isp_q' ? 'out' : d.who === 'zap_q' ? 'home' : null), o = t && t.obs;
	if (!src || !o) return '';
	var s = obsSum(o, src, [ 'ok' ]);
	return s.stop ? _('fits the observation: %d of %d cut in spite of the answer').format(s.stop, s.n) : '';
}

function versions(v) {
	return v ? _('OpenWrt %s, kernel %s, package %s').format(v.o || '?', v.k || '?', v.p || '?') : '–';
}

/* the end or start of a test on the timeline (event iptv_test) */
function eventText(d) {
	if (d.what === 'fault') return faultEvent(d);
	var w = d.what === 'obs' ? _('observation') : d.what === 'quick' ? _('quick check') : _('active tests');
	var t;
	if (d.op === 'start') t = _('started');
	else if (d.stopped) t = _('stopped by the user');
	else if (d.what === 'obs') t = _('finished: %d questions of the ISP about channels watched here, the channel stopped %d×').format(d.n || 0, d.stop || 0);
	else if (d.ok != null) t = _('finished: OK %d, problem %d, undetermined %d').format(d.ok, d.problem, d.unknown);
	else t = _('broken off');
	return _('IPTV test – %s: %s').format(w, t) + (d.why && !d.stopped ? ' (' + errText(d.why) + ')' : '');
}

/* why a test did not start or ended early */
function errText(c, x) {
	switch (c) {
	case 'ap':         return _('only on the main router');
	case 'iptv_off':   return _('IPTV monitoring is off in the settings');
	case 'no_vlan':    return _('no IPTV VLAN is set (Settings → IPTV)');
	case 'no_uplink':  return _('the port towards the ISP is not known or has no link');
	case 'no_tool':    return _('the package isp-tester-tsmon is missing or too old');
	case 'no_nft': case 'filter': return _('the filter that keeps the test channel out of your home could not be set – the package kmod-nft-bridge is needed');
	case 'no_helper':  return _('isp-tester-tsmon is not running');
	case 'not_running': return _('monitoring is off');
	case 'watched': case 'flowing': return _('somebody watches this channel, or it is arriving already – choose another one');
	case 'decoder':    return _('a decoder chose the test channel; it goes on watching');
	case 'bad_channel': return _('the channel is not on the list of known channels');
	case 'switch':     return _('the port towards the ISP belongs to the switch chip – confirm that the test channel may reach other ports');
	case 'no_src':     return _('no decoder with a known address is on');
	case 'cooldown':   return _('the full set may run once in 30 min') + (x && x.wait ? ' (' + _('wait %s').format(secs(x.wait)) + ')' : '');
	case 'leave_limit': return _('the limit of 80 leaves was reached');
	case 'busy':       return _('another test is running');
	case 'stopped':    return _('stopped by the user');
	case 'restart':    return _('the monitor was restarted');
	case 'too_long':   return _('took too long');
	case 'no_stream':  return _('the ISP did not send the test channel');
	case 'link':       return _('the link towards the ISP was lost');
	case 'send':       return _('the messages could not be sent');
	case 'nobody':     return _('nobody watches a channel – switch a decoder on');
	case 'cleaning':   return _('something is still being put back – try again in a moment');
	case 'conflict':   return _('these two do not go together');
	case 'bad_case': case 'bad_port': return _('this choice is not possible here');
	case 'wan_ok':     return _('the Internet goes too – that has to be confirmed');
	case 'panel_port': return _('this page comes through that port, or it is not known through which one – that has to be confirmed');
	case 'no_pkg':     return _('a package is missing');
	case 'no_return':  return _('the TV did not come back within 5 min');
	case 'not_same':   return _('a setting could not be put back exactly – restart the router');
	case 'confirm':    return _('it was not confirmed');
	case 'snoop_off':  return _('the router sends every channel to every port, so there is nothing to change');
	case 'no_channel': return _('no other known channel that nobody watches');
	case 'no_peer':    return _('the second router is not known (Settings → Second router)');
	case 'no_chan':    return _('no port at home gets a channel now');
	case 'no_port':    return _('no other port has a link');
	case 'no_dec':     return _('no decoder is seen');
	default:           return _('it failed (%s)').format(c);
	}
}

/* ---- one answer on top, three rows below it */

/* what belongs to whom: the causes and the checks behind each row */
var SIDES = {
	isp:    { c: [ 'cut_out', 'cut_home', 'silent_cut', 'loss' ], t: [ 'quality' ] },
	router: { c: [ 'router_block', 'cable', 'load' ], t: [ 'querier', 'uplink', 'links', 'load' ] },
	home:   { c: [ 'no_answer', 'home_port' ], t: [ 'general', 'suppress', 'ports' ] }
};

function sideText(s) {
	return s === 'isp' ? _('ISP') : s === 'router' ? _('Router and cables') : _('Decoders');
}

/* a row: { res: ok | problem | unknown, causes, tests }. ok only when every
 * cause of it is ruled out - nothing measured is never OK */
function side(s, causes, quick) {
	var cs = ((causes && causes.list) || []).filter(function(x) { return SIDES[s].c.indexOf(x.c) >= 0; });
	var ts = (quick || []).filter(function(x) { return SIDES[s].t.indexOf(x.id) >= 0; });
	var bad = cs.some(function(x) { return x.v === 'confirmed' || x.v === 'likely'; }) || ts.some(function(x) { return x.res === 'problem'; });
	var out = cs.filter(function(x) { return x.v === 'excluded'; }).length;
	return { res: bad ? 'problem' : cs.length === SIDES[s].c.length && out === cs.length ? 'ok' : 'unknown', causes: cs, tests: ts, out: out, all: SIDES[s].c.length };
}

/* the text of its chip: how far it got, rather than only "not known yet" */
function sideChip(d) {
	if (d.res !== 'unknown') return resText(d.res);
	return d.out ? _('%d of %d ruled out').format(d.out, d.all) : d.causes.length || d.tests.length ? _('not known yet') : _('not checked yet');
}

/* what to do about a cause, one sentence */
function todoText(c) {
	switch (c) {
	case 'cut_out': case 'cut_home': case 'silent_cut': return _('Send the report below to your ISP.');
	case 'loss':         return _('Check the cable from the ISP first. If it goes on, send the report to your ISP.');
	case 'no_answer':    return _('Turn on “Always feed TV to these ports” for the ports of the decoders (Settings → IPTV), and restart the decoder.');
	case 'router_block': return _('Check who asks in the settings (Settings → IPTV): the ISP\'s questions must reach the decoders.');
	case 'home_port':    return _('Turn on “Always feed TV to these ports” for this port (Settings → IPTV), then check the cable to the decoder.');
	case 'cable':        return _('Replace the cable to the ISP\'s device or plug it in again.');
	case 'load':         return _('See what loads the router at that time.');
	default:             return '';
	}
}

/* what to do about a check that found something */
function checkTodo(x) {
	switch (x.id) {
	case 'querier':  return x.why === 'filter' ? todoText('router_block') : '';
	case 'suppress': return todoText('no_answer');
	case 'ports':    return todoText('home_port');
	case 'quality':  return todoText('loss');
	case 'links':    return _('Check the cables of the ports named here.');
	case 'load':     return todoText('load');
	default:         return '';
	}
}

/* the one result: { who: isp | router | home | none | unknown, sure, head, num,
 * todo }. The strongest cause, the one with more cases first. found: only the
 * check just now shows something, not yet that the TV freezes because of it */
function summary(causes, quick) {
	var rank = { confirmed: 2, likely: 1 }, list = ((causes && causes.list) || []), best = null, weight = function(x) {
		return (rank[x.v] || 0) * 1000 + (x.ev || []).reduce(function(n, e) { return Math.max(n, e.stop || e.cut || e.n || 0); }, 0);
	};
	list.forEach(function(x) { if (rank[x.v] && (!best || weight(x) > weight(best))) best = x; });
	if (best) {
		var who = Object.keys(SIDES).filter(function(s) { return SIDES[s].c.indexOf(best.c) >= 0; })[0];
		var ev = (best.ev || []).filter(function(e) { return e.k !== 'test' || e.res === 'problem' || e.cut; }).map(function(e) {
			return e.k === 'obs' ? _('%d of %d times the channel stopped although the answer came in time.').format(e.stop, e.n) : evText(e, true); }).filter(function(t) { return t; });
		return { who: who, sure: best.v === 'confirmed', cause: best.c, num: ev[0] || '', todo: todoText(best.c),
			head: who === 'isp' ? _('Probably the ISP') : who === 'router' ? _('Probably the router or a cable') : _('Probably the decoder or a cable at home'),
			text: causeText(best.c) };
	}
	var bad = (quick || []).filter(function(x) { return x.res === 'problem'; });
	if (bad.length) {
		var of = function(x) { return Object.keys(SIDES).filter(function(s) { return SIDES[s].t.indexOf(x.id) >= 0; })[0]; };
		var sides = bad.map(of).filter(function(s, i, l) { return l.indexOf(s) === i; });
		return { who: sides[0], found: true, head: _('Problem found: %s').format(sides.map(sideText).join(', ')), num: title(bad[0].id) + ': ' + why(bad[0]),
			text: _('It is not known yet whether the TV freezes because of it'),
			todo: checkTodo(bad[0]) || _('Leave the observation running and look here again after the next freeze.') };
	}
	if (list.length && list.every(function(x) { return x.v === 'excluded'; }))
		return { who: 'none', head: _('No cause found'), num: _('All %d possible causes are ruled out for now.').format(list.length), text: '', todo: _('If the TV freezes again, press “Check the TV” right after it.') };
	return { who: 'unknown', head: _('Not known yet'), num: list.length ? _('%d of %d possible causes are ruled out.').format(list.filter(function(x) { return x.v === 'excluded'; }).length, list.length) : '', text: '',
		todo: list.length ? _('Leave the observation running for a day; it catches the next freeze.') : _('Switch a channel on and press “Check the TV”.') };
}

/* ---- failures brought about by hand (lib/tvfcase.uc) */

var FAULTS = [
	[ _('From the ISP'), [ 'o1', 'o2', 'o3', 'o4', 'o5' ] ],
	[ _('Messages at home'), [ 'k1', 'k2', 'k3', 'k4', 'k5' ] ],
	[ _('Picture and network at home'), [ 's1', 's2', 's3', 's4', 's5', 's6', 's7' ] ],
	[ _('Hardware'), [ 'h1', 'h2', 'h3', 'h4' ] ]
];

/* [ name, what is done ] */
function faultCase(id) {
	switch (id) {
	case 'o1': return [ _('The ISP checks whether anybody watches'), _('The router says “not watching any more” once; the decoder should answer by itself.') ];
	case 'o2': return [ _('The ISP checks many times in a row'), _('The same again and again, at least 2 s apart.') ];
	case 'o3': return [ _('The ISP switches the channel off'), _('The ISP asks and nobody answers; then the channel is asked for again.') ];
	case 'o4': return [ _('The answer to the ISP comes late'), _('The decoder\'s answer is kept back, the router answers later.') ];
	case 'o5': return [ _('A second channel on the line'), _('A second channel is asked for beside the one watched.') ];
	case 'k1': return [ _('A decoder does not answer the ISP'), _('What this decoder reports is not passed on to the ISP.') ];
	case 'k2': return [ _('No answer gets to the ISP'), _('The reports of all decoders are kept back.') ];
	case 'k3': return [ _('The ISP\'s questions do not reach the decoders'), _('They are kept back in the router.') ];
	case 'k4': return [ _('The router stops sending the channel to a decoder'), _('It forgets once that this port watches the channel.') ];
	case 'k5': return [ _('Every channel goes to every port'), _('The router stops sorting the channels for a while.') ];
	case 's1': return [ _('The channel does not reach a port'), _('It is kept back on its way to this port.') ];
	case 's2': return [ _('The channel does not reach the second router'), _('It is kept back on its way there.') ];
	case 's3': return [ _('Part of the channel\'s data gets lost'), _('Some packets of the channel are thrown away for 30 s.') ];
	case 's4': return [ _('Short gaps in the channel'), _('The channel is kept back for a moment every 10 s, for 30 s.') ];
	case 's5': return [ _('The picture arrives with delays'), _('Everything to this port is delayed, now more, now less, for 30 s.') ];
	case 's6': return [ _('Data in the wrong order or doubled'), _('Everything to this port, for 30 s.') ];
	case 's7': return [ _('Port too slow for the channel'), _('Less of the channel gets through than it needs, for 30 s.') ];
	case 'h1': return [ _('A decoder or the second router loses the network'), _('The port is switched off for a moment; everything behind it is offline.') ];
	case 'h2': return [ _('The ISP\'s line goes down (the Internet too)'), _('The port to the ISP is switched off: the Internet goes too, and may need a minute to come back.') ];
	case 'h3': return [ _('The port slows down to 100 Mbit/s'), _('The link drops for some seconds at the start and at the end.') ];
	case 'h4': return [ _('The router is overloaded'), _('All cores are kept busy.') ];
	default:   return [ id, '' ];
	}
}

/* s it lasts, as case_secs in lib/tvfcase.uc */
function faultSecs(c) {
	switch (c.id) {
	case 'o1': case 'o4': case 'o5': return 14;
	case 'o2': return Math.min(Math.floor(c.p * 2.2) + 13, 60);
	case 'o3': return c.p + 8;
	case 'k4': return 60;
	case 's3': case 's4': case 's5': case 's6': case 's7': return 30;
	default:   return c.p;
	}
}

/* what to look for on the TV */
function faultSee(id) {
	switch (id) {
	case 'o1': case 'o2': return _('Nothing should change. If the picture stops, the ISP cut the channel although somebody watches.');
	case 'o3': case 's1': case 's2': return _('The picture stops and comes back by itself. A very short break may pass unnoticed.');
	case 'o4': return _('The picture stops if the ISP does not wait that long.');
	case 'o5': return _('Nothing should change, unless the ISP limits the number of channels.');
	case 'k1': case 'k2': case 'k3': return _('Nothing at first. The picture stops if the ISP gets no answer for too long.');
	case 'k4': return _('The picture may stop until the decoder asks for the channel again.');
	case 'k5': return _('Usually nothing.');
	case 's5': case 'h4': return _('The picture may stutter.');
	case 'h1': case 'h2': return _('The picture stops and comes back by itself.');
	case 'h3': return _('The picture stops twice for some seconds, at the start and at the end.');
	default:   return _('Squares, a torn picture or short stops.');
	}
}

/* the Internet meanwhile, the worst of the cases */
function faultNet(cases) {
	var any = function(l) { return cases.some(function(c) { return l.indexOf(c.id) >= 0; }); };
	return any([ 'h2' ]) ? _('goes off in the whole home and may need a minute to come back')
		: any([ 'h1', 'h3' ]) ? _('goes off for the devices behind this port')
		: any([ 's5', 's6' ]) ? _('works worse for the devices behind this port')
		: any([ 'h4', 'k5' ]) ? _('works, may be slower') : _('works as usual');
}

/* what one wants to check -> the cases for it, the plainest first; all of them
 * are under Advanced */
var GOALS = [
	{ id: 'stop', name: _('The picture stops for a few seconds'), cases: [ 's1', 's2', 'o3' ] },
	{ id: 'squares', name: _('The picture breaks up or shows squares'), cases: [ 's3', 's4', 's6' ] },
	{ id: 'net', name: _('A decoder loses the network'), cases: [ 'h1' ] },
	{ id: 'isp', name: _('Whether the ISP cuts a channel somebody watches'), cases: [ 'o1', 'o2', 'o4' ] }
];

function faultParam(id, p) {
	if (p == null) return '';
	switch (id) {
	case 'o2': return _('%d questions').format(p);
	case 'o4': case 's4': case 's5': return ms(p);
	case 's3': return _('%s%%').format(num(p / 10, 1));
	case 's6': return (String(p).charAt(0) === 'o' ? _('wrong order, %s%%') : _('doubled, %s%%')).format(num(String(p).slice(1) / 10, 1));
	case 's7': return _('%d%% of what it needs').format(p);
	default:   return secs(p);
	}
}

/* why two cannot be done at once */
function conflictText(w) {
	switch (w) {
	case 'igmp':        return _('both send messages to the ISP');
	case 'uplink_down': return _('without the ISP\'s line there is nothing to disturb');
	case 'no_table':    return _('there is nothing to forget then');
	case 'covers':      return _('one of them includes the other');
	case 'port_down':   return _('nothing passes a port that is switched off');
	case 'queue':       return _('both need the queue of the port');
	default:            return _('the same one twice');
	}
}

/* what the tester made of it: [ chip class, chip text, sentence ] */
function faultVerdict(c) {
	if (!c.ok) return [ 'na', _('did not happen'), _('The fault could not be simulated: %s.').format(faultWhyNot(c.why)) ];
	var say = {
		'right:uplink': _('It saw that the channel stopped coming from the ISP.'), 'right:quiet': _('Nothing stopped, and it reported nothing.'),
		'right:no_answer': _('It saw that the answer from home was missing.'), 'right:port': _('It saw that the port did not get the channel.'),
		'right:link': _('It saw the lost link.'), 'right:speed': _('It saw the slower port.'), 'right:load': _('It saw the overload.'),
		'wrong:false_alarm': _('It reported a freeze although the channel went on.'), 'wrong:home': _('It looked for the fault at home, but the channel had stopped at the ISP.'),
		'wrong:isp': _('It blamed the ISP, but the fault was at home.'),
		'hidden:blind': _('The switch chip does not show what this port gets.'), 'hidden:short': _('Too short to be seen from the router.'),
		'hidden:behind': _('It happens behind the point where the router measures: only the TV shows it.'),
		'open:zap': _('The channel was changed meanwhile, so it cannot be judged.')
	}[c.v + ':' + c.vw];
	switch (c.v) {
	case 'right':  return [ 'ok', c.vw === 'quiet' ? _('rightly silent') : _('recognized it'), say ];
	case 'wrong':  return [ 'problem', _('was wrong'), say ];
	case 'missed': return [ 'likely', _('noticed nothing'), _('It noticed nothing.') ];
	case 'hidden': return [ 'na', _('visible only on the TV'), say ];
	default:       return [ 'na', _('undetermined'), say || '' ];
	}
}

/* the channel, when no stop was seen: that it went on is said only when the
 * router can know it */
function faultWent(c) {
	return c.vw === 'quiet' || c.vw === 'false_alarm' ? _('It went on without a break.') : _('The router saw no stop.');
}

function faultWhyNot(w) {
	switch (w) {
	case 'bypass':     return _('the channel goes through the switch chip and past the router\'s rules');
	case 'no_msg':     return _('no such message came in this time');
	case 'no_ask':     return _('the ISP did not ask');
	case 'queue_used': return _('the port has a queue of its own (SQM), which is left alone');
	case 'no_netem':   return _('the queue could not be set');
	case 'driver':     return _('the driver of the port does not do it');
	case 'viewer_left': return _('the channel was switched off or changed');
	case 'not_flowing': return _('the channel was not coming');
	case 'no_nft':     return _('the rules could not be set');
	default:           return errText(w);
	}
}

/* the start or end on the timeline */
function faultEvent(d) {
	var names = (d.cases || []).map(function(l) { return String(l).split('+').map(function(id) { return faultCase(id)[0]; }).join(' + '); }).join(', ');
	var t = d.op === 'start' ? _('Simulated fault: %s').format(names) : _('Simulated fault, over: %s').format(names || '–');
	if (d.op === 'end' && d.right != null) t += ' · ' + _('recognized %d, wrongly judged %d, missed %d').format(d.right, d.wrong, d.missed) +
		(d.hidden ? ' · ' + _('visible only on the TV: %d').format(d.hidden) : '') + (d.open ? ' · ' + _('undetermined: %d').format(d.open) : '') +
		(d.none ? ' · ' + _('not done: %d').format(d.none) : '');
	return t + (d.why ? ' (' + errText(d.why) + ')' : '');
}

return baseclass.extend({
	SIDES: SIDES, sideText: sideText, side: side, sideChip: sideChip, summary: summary, FAULTS: FAULTS, GOALS: GOALS, faultCase: faultCase, faultSecs: faultSecs, faultSee: faultSee, faultNet: faultNet, faultParam: faultParam, conflictText: conflictText,
	faultVerdict: faultVerdict, faultWent: faultWent, faultWhyNot: faultWhyNot,
	LOCALE: LOCALE, num: num, ms: ms, secs: secs, resText: resText, title: title, descr: descr, why: why, lastActive: lastActive, lastPart: lastPart,
	srcText: srcText, ansText: ansText, backText: backText, obsSum: obsSum, causeText: causeText, verdictText: verdictText,
	evText: evText, helperText: helperText, stallNote: stallNote, versions: versions, eventText: eventText, errText: errText
});
