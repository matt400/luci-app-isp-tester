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
	case 'querier':  return _('Who asks');
	case 'general':  return _('Answers to the ISP\'s query');
	case 'uplink':   return _('Reports passed on to the ISP');
	case 'suppress': return _('Decoders silencing each other');
	case 'ports':    return _('Channel on the decoder ports');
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
	case 'querier:asks':     return _('The ISP asks about every %s; IGMP snooping is on.').format(secs(x.every));
	case 'querier:asks_only': return _('The ISP asks about every %s; whether IGMP snooping is on could not be read.').format(secs(x.every));
	case 'querier:no_snooping': return _('The ISP asks about every %s. IGMP snooping is off: every port gets every channel.').format(secs(x.every));
	case 'querier:filter':   return _('The setting “Only the router” drops the ISP\'s queries: nobody can answer when it asks about a channel.');
	case 'querier:nobody':   return _('Nobody asks in the IPTV VLAN: the subscriptions will expire.');
	case 'querier:no_query': return _('No general query came within %s.').format(secs(x.secs));
	case 'general:filter':   return _('The ISP\'s queries are dropped on this router, the decoders do not hear them.');
	case 'general:no_query': return _('No general query came within %s – nothing to answer.').format(secs(x.secs));
	case 'general:answered': return _('A report went out for each of the %d channels watched, at the latest after %s.').format(x.n, ms(x.ms));
	case 'general:missing':  return _('No report went out for: %s.').format(list(x.miss));
	case 'general:gap':      return _('A report was not seen, but the IGMP journal has a gap.');
	case 'general:blind':    return _('The decoders\' reports cannot be seen on the ISP port (the switch chip passes them by itself).');
	case 'general:foreign':  return _('Another subscriber answered first, so a decoder here may rightly have kept quiet.');
	case 'uplink:no_listen': return _('It was not possible to listen on the decoder ports.');
	case 'uplink:hardware':  return _('The reports reach the ISP port but are not visible on the decoder ports (or the other way round): the switch chip passes them by itself. No fault of the router can be concluded.');
	case 'uplink:none':      return _('No decoder sent a report during the check.');
	case 'uplink:gap':       return _('A report was not seen on the ISP port, but the IGMP journal has a gap.');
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
	case 'quality:tables':   return _('Tables the decoder needs were missing (PAT %d×, PMT %d×).').format(x.pat, x.pmt);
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
	case 'crc':     return _('%d CRC errors').format(p.crc);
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

function evText(e) {
	switch (e.k) {
	case 'obs':     return _('observation: %d of %d cut in spite of the answer').format(e.stop, e.n);
	case 'answers': return _('observation: %d of %d questions not answered in time, %d stops after them').format(e.bad, e.n, e.stop);
	case 'silent':  return _('observation: %d stops without a question in %d h').format(e.n, e.h);
	case 'log':     return _('timeline: %d× in %d h').format(e.n, e.h);
	case 'test':    return (/^a\d/.test(e.id) ? e.id.toUpperCase() : title(e.id)) + ': ' + (e.cut != null && e.n ? _('%d of %d cut').format(e.cut, e.n) : resText(e.res));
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
	default:           return _('it failed (%s)').format(c);
	}
}

return baseclass.extend({
	LOCALE: LOCALE, num: num, ms: ms, secs: secs, resText: resText, title: title, descr: descr, why: why, lastActive: lastActive, lastPart: lastPart,
	srcText: srcText, ansText: ansText, backText: backText, obsSum: obsSum, causeText: causeText, verdictText: verdictText,
	evText: evText, helperText: helperText, stallNote: stallNote, versions: versions, eventText: eventText, errText: errText
});
