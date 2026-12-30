'use strict';
'require baseclass';

/* The texts of the change lab (view/isp-tester/lab.js) and of its entries on
 * the timeline. Codes come from lib/labcase.uc and lib/lab.uc. */

/* a change: [ name, what it does and what it may do ] */
function change(id) {
	switch (id) {
	case 'snooping':    return [ _('IGMP snooping'), _('Off: every channel goes to every port of the TV network, also to those nobody watches it on. A slow port or Wi-Fi may be overloaded. It cannot cause a loop, but it makes an existing one worse.') ];
	case 'querier':     return [ _('The router asks the decoders (querier)'), _('Off: only the ISP asks. If it does not, the channels stop after about 4 minutes – longer than a short test shows.') ];
	case 'port_router': return [ _('Always feed TV to a port'), _('2: the port gets every channel. 1: automatic. 0: never – what the decoders there watch may stop.') ];
	case 'port_flood':  return [ _('Pass unknown multicast to a port'), _('Off: the port only gets what was asked for. IPv6 and the search for devices (mDNS) may suffer.') ];
	case 'fast_leave':  return [ _('Fast leave on a port'), _('On: a channel stops at once when a decoder leaves it. With several decoders behind the port the others lose it too.') ];
	case 'offload':     return [ _('Flow offloading'), _('Off: all Internet traffic goes through the processor. TV that is only bridged is affected by the load alone.') ];
	case 'sqm':         return [ _('SQM (traffic shaping)'), _('Off: no shaping of the Internet connection. Downloads may delay everything else.') ];
	case 'none':        return [ _('No change at all (check of the method)'), _('Nothing is switched. If a difference comes out all the same, it is the method\'s or the line\'s, not a setting\'s.') ];
	default:            return [ id, '' ];
	}
}

function value(id, v) {
	if (id === 'port_router') return v === 2 ? _('always (2)') : v === 1 ? _('automatic (1)') : _('never (0)');
	return v ? _('on') : _('off');
}
function changeText(c) { return c.id === 'none' ? change(c.id)[0] : change(c.id)[0] + (c.port ? ' (' + c.port + ')' : '') + ': ' + value(c.id, c.value); }

function risk(r) { return r === 'high' ? _('high risk') : r === 'mid' ? _('medium risk') : _('low risk'); }

/* where a change reaches further than its name says */
function hint(h) {
	switch (h) {
	case 'bridge_wide': return _('Snooping is not set per VLAN here: this changes the whole bridge, your home network too.');
	case 'port_wide':   return _('This holds for all VLANs of the port, not only for the TV.');
	case 'chip_table':  return _('The port towards the ISP belongs to the switch chip, which is not told about it: it may go on by its old table for up to 4 minutes, so “no difference” proves little. Use the check “Should IGMP snooping be on?” instead.');
	case 'wifi':        return _('A Wi-Fi network is in the same bridge: its speed is not known, so the overload is not checked beforehand.');
	case 'shared_port': return _('Several decoders are behind one port: fast leave will interrupt the others.');
	default:            return h;
	}
}

function verdict(v) {
	return v === 'PASS' ? _('No harm seen') : v === 'DEGRADED' ? _('Slightly worse') : v === 'REGRESS' ? _('It made things worse') : v === 'LITTLE' ? _('Too little data') : _('No result');
}

/* why, one sentence each. e: the end of the run (port, value) */
function why(c, e) {
	var p = (e && e.port) || '?';
	switch (c) {
	case 'same':        return _('No measured difference.');
	case 'better':      return _('Something got better, nothing got worse.');
	case 'tv_stop':     return _('The TV stopped arriving, and no decoder had left it.');
	case 'port_short':  return _('Port %s got less than its channels need.').format(p);
	case 'port_load':   return _('Port %s was nearly full (%d%%).').format(p, (e && e.v) || 0);
	case 'drops':       return _('Packets were lost at a full port.');
	case 'cpu':         return _('The processor was overloaded.');
	case 'cc': case 'gaps': return _('More errors in the picture as it came from the ISP. A change at home seldom causes that: repeat the test before you blame it.');
	case 'short_s':     return _('A port got less than its channels need for a moment.');
	case 'errors':      return _('More errors on a cable.');
	case 'links':       return _('A port lost its link.');
	case 'qdrops':      return _('The router\'s queues threw away more packets.');
	case 'softnet':     return _('The router could not take in all packets.');
	case 'sirq':        return _('The network took more of the processor.');
	case 'load':        return _('A port was much busier.');
	case 'not_same':    return _('Not everything is as before. Restart the router.');
	case 'no_undo':     return _('The setting could not be put back at once. The tester tries again every half minute; restarting the router puts it back too.');
	case 'no_return':   return _('The TV did not come back after everything was put back. Change the channel, or restart the router.');
	case 'stopped':     return _('Stopped by you.');
	case 'collector': case 'restart': return _('The monitor ended or was restarted.');
	case 'reboot':      return _('The router was restarted in the middle: this is the result until then. The test does not go on by itself.');
	case 'killed':      return _('The test was killed.');
	case 'viewer_left': return _('The decoders were switched off or changed the channel.');
	case 'no_tv':       return _('No channel arrived the whole time.');
	case 'no_data':     return _('Too little could be measured.');
	case 'aa_diff':     return _('A difference although nothing was changed: with this line, such a difference in another test proves nothing either.');
	case 'uplink_lost': return _('The link to the ISP dropped just then: that stops the TV with any setting. Repeat the test.');
	case 'no_ports':    return _('The TV ports could not be seen: none of them has counters that say whether its channel got through.');
	case 'cap':         return _('The tester itself was too slow for some packets, so picture errors from the ISP were not judged.');
	case 'apply':       return e && e.why === 'already' ? _('The setting had this value already.') : _('The router did not accept the change.');
	case 'fz_none':     return _('No freeze at all, neither with the change nor without it.');
	case 'fz_same':     return _('Freezes with and without the change: the difference may be chance.');
	case 'fz_better':   return _('Fewer freezes with the change than chance explains.');
	case 'fz_worse':    return _('More freezes with the change than chance explains.');
	case 'snoop_short': return _('No difference, but this test is too short to say so about snooping: when it matters, the TV stops only after about 4 minutes. Use the check “Should IGMP snooping be on?” instead.');
	case 'little_tv':   return _('Too little was watched: at least 10 minutes with and without the change are needed.');
	case 'overridden':  return _('Something else changed the setting back during the test (a script, or somebody in the settings).');
	default:            return c;
	}
}

/* why it does not start */
function errText(c) {
	switch (c) {
	case 'ap':            return _('only on the main router');
	case 'iptv_off':      return _('IPTV monitoring is off in the settings');
	case 'no_vlan':       return _('no IPTV VLAN is set (Settings → IPTV)');
	case 'no_uplink':     return _('the port towards the ISP is not known or has no link');
	case 'no_helper':     return _('isp-tester-tsmon is not running');
	case 'no_bridge':     return _('the package ip-bridge is missing');
	case 'not_running':   return _('monitoring is off');
	case 'nobody':        return _('nobody watches a channel – switch a decoder on');
	case 'maint':         return _('a maintenance is on');
	case 'busy':          return _('another test is running');
	case 'cleaning':      return _('something is still being put back – try again in a moment');
	case 'restart':       return _('the monitor was restarted');
	case 'few_receivers': return _('fewer TV ports are watching than you asked for');
	case 'already':       return _('the setting has this value already');
	case 'is_off':        return _('it is off already');
	case 'missing':       return _('not on this router');
	case 'unknown':       return _('it is not known whether snooping is set per VLAN – the package ip-full is needed');
	case 'flood':         return _('all channels together would fill the slowest TV port');
	case 'too_long':      return _('with snooping off 2 minutes at most');
	case 'too_short':     return _('this change shows only after about 4 minutes: measure for 5 minutes at least');
	case 'snoop_off':     return _('IGMP snooping is off now: switch it on first, the check compares with that');
	case 'no_filter':     return _('the router asks the decoders itself, and nothing keeps its queries from the ISP: choose a mode under Settings → IPTV → IGMP querier');
	case 'confirm':       return _('it was not confirmed');
	case 'bad_scope': case 'port_wide': case 'bridge_wide': case 'bad_change': case 'bad_time': case 'bad_policy': case 'bad_spec': return _('this choice is not possible here');
	default:              return _('it failed (%s)').format(c);
	}
}

function phase(p) {
	switch (p) {
	case 'baseline': return _('Measuring as it is');
	case 'settle':   return _('Change made, settling');
	case 'soak':     return _('Measuring with the change');
	case 'off':      return _('Measuring without the change');
	case 'on':       return _('Measuring with the change');
	case 'wait':     return _('Nobody is watching – waiting');
	case 'rollback': return _('Putting everything back');
	case 'recover':  return _('Checking that the TV is back');
	case 'try':      return _('Without IGMP snooping: does the TV stop?');
	case 'rest':     return _('With IGMP snooping again: does the TV go on?');
	default:         return _('Starting');
	}
}

function metric(id) {
	switch (id) {
	case 'cc':      return _('Picture errors from the ISP');
	case 'gaps':    return _('Interruptions from the ISP');
	case 'short_s': return _('Seconds a port got too little');
	case 'drops':   return _('Packets lost at a full port');
	case 'errors':  return _('Cable errors');
	case 'links':   return _('Lost links');
	case 'qdrops':  return _('Dropped by the router\'s queues');
	case 'softnet': return _('Dropped by the processor');
	case 'cpu':     return _('Processor, busiest core (%)');
	case 'sirq':    return _('... of it network (%)');
	case 'load':    return _('Busiest port (%)');
	default:        return id;
	}
}

/* what the result of a long test is worth (fz_worth in lib/lablong.uc). num, secs:
 * how numbers and durations are written */
function worth(w, num, secs) {
	if (!w || (w.lo == null && w.all_s == null)) return [];
	var times = function(v) {
		return v == null ? _('any number more') : v === 0 ? _('none at all') : v < 0.95 ? _('%s× fewer').format(num(1 / v, 1 / v < 10 ? 1 : 0)) : v <= 1.05 ? _('as many') : _('%s× more').format(num(v, v < 10 ? 1 : 0));
	}, out = [ _('Compared with the time without the change, the freezes may really be anything from “%s” to “%s” (95%% range).').format(times(w.lo), times(w.hi)) ];
	if (w.can === 'half') out.push(_('Enough was watched to notice a change that halves the freezes.'));
	else out.push((w.can === 'all' ? _('Enough was watched to notice that they stop altogether.') : _('To notice that they stop altogether: about %s more to watch.').format(secs(w.all_s))) + ' ' +
		_('To notice that they are halved: about %s more.').format(secs(w.half_s)));
	return out;
}

/* the two sides are not alike by themselves */
function mixed(k) {
	return k === 'channels' ? _('Many more different channels were watched on one side than on the other: that alone can make a difference.')
		: k === 'hours' ? _('The two sides were watched at different times of the day: that alone can make a difference.') : k;
}

/* what the router was like during the test */
function about(a, channels) {
	if (!a) return '';
	var v = a.ver || {}, on = function(x) { return x == null ? '?' : x ? _('on') : _('off'); };
	return [ 'OpenWrt ' + (v.o || '?'), _('kernel %s').format(v.k || '?'), _('tester %s').format(v.p || '?'), _('Flow offloading') + ': ' + on(a.offload), _('IGMP snooping') + ': ' + on(a.snooping),
		_('querier: %s').format(a.querier === 'unmanaged' ? _('not set by the tester') : a.querier === 'off' ? _('off') : a.querier === 'backup' ? _('the ISP, the router as a backup') : a.querier === 'router' ? _('the router') : '?'),
		_('decoders: %d').format(a.decoders || 0) ].concat(channels && channels[0] != null ? [ _('channels: %d without the change, %d with it').format(channels[0], channels[1]) ] : []).join(' · ');
}

/* ---- "should IGMP snooping be on?" (lib/labsnoop.uc) */

/* the answer in one sentence */
function answer(a) {
	return a.a === 'on' ? _('Leave IGMP snooping on') : a.a === 'off' ? _('Better off') : a.a === 'same' ? _('It makes no difference to the freezes') : _('Not known yet');
}
/* why, and what to do about it. secs: how durations are written */
function answerWhy(a, secs) {
	switch (a.why) {
	case 'stops': return (a.s != null ? _('Without it the TV stops after about %s.').format(secs(a.s)) : _('Without it the TV stops.')) + (a.who ? ' ' + stopWho(a.who) : '');
	case 'full':  return _('Without it a TV port fills up or loses packets: the ports cannot carry all channels at once.');
	case 'worse': return _('The picture froze more often without it than chance explains.');
	case 'fewer': return _('The picture froze less often without it than chance explains. The cause is most likely the list of who watches what: look at who asks (querier) and at the decoders\' answers before you switch it off for good.');
	case 'same':  return _('Enough was watched to notice half as many or twice as many freezes, and there was no such difference. Leave it on: that loads the ports less.');
	case 'quiet': return _('Not one freeze in days, with it or without it. Leave it on: that loads the ports less.');
	case 'once':  return _('The TV stopped, but not twice after about the same time, or it stopped with snooping on, too. That may be chance. Repeat the check.');
	case 'early': return _('The check ended before there was an answer.');
	case 'little': return _('No difference that could not be chance.') + (a.more ? ' ' + _('Keep watching for about %s more.').format(secs(a.more)) : '');
	default:      return a.why || '';
	}
}
/* whose turn it is when a channel has stopped */
function stopWho(w) {
	return w === 'home' ? _('No answer of a decoder had gone out to the ISP for minutes before that: at home nobody asked, or nobody answered.')
		: w === 'isp' ? _('The decoders\' answers had gone out to the ISP, and he stopped the channel all the same.')
		: w === 'router' ? _('The channel still came in from the ISP, but the router did not pass it on.') : '';
}
/* what is to be expected before anything is tried */
function cast(c) {
	switch (c) {
	case 'flood':         return _('All channels watched now do not fit on the slowest TV port.');
	case 'fits':          return _('All channels watched now fit on every TV port.');
	case 'flood_unknown': return _('It is not known whether all channels fit on every TV port.');
	case 'wifi':          return _('A Wi-Fi network is in the TV\'s bridge: it would get every channel.');
	case 'others':        return _('Ports without a decoder are in the TV\'s network: they would get every channel.');
	case 'router_asks':   return _('Only the router asks the decoders, and it does so only while snooping is on: the TV will most likely stop after about 4 minutes.');
	case 'isp_asks':      return _('The ISP asks the decoders: that goes on without snooping.');
	case 'nobody_asks':   return _('Nobody asks the decoders.');
	case 'who_unknown':   return _('It is not known who asks the decoders.');
	case 'reports':       return _('The decoders\' answers go out to the ISP.');
	case 'no_reports':    return _('No answer of a decoder was seen going out to the ISP.');
	default:              return c;
	}
}
/* what is different since the answer */
function redo(k) {
	return k === 'querier' ? _('who asks the decoders') : k === 'router' ? _('the ports that are always fed') : k === 'decoders' ? _('the number of decoders') : k === 'ports' ? _('the TV ports or their speed')
		: k === 'openwrt' ? _('the OpenWrt version') : k;
}

/* what else stopped the TV during a long test */
function cause(k) {
	return k === 'link' ? _('the link to the ISP dropped') : k === 'net' ? _('an Internet outage') : k === 'wan' ? _('the WAN was restarted')
		: k === 'repair' ? _('the automatic repair') : k === 'script' ? _('a script of yours that looks after the WAN') : k;
}

function res(r) {
	return r === 'bad' ? _('much worse') : r === 'worse' ? _('worse') : r === 'better' ? _('better') : r === 'same' ? _('same') : _('no data');
}

/* on the timeline (event change_test) */
function eventText(d) {
	if (d.op === 'start') return _('Trying a change: %s').format((d.list || []).map(changeText).join(', '));
	return _('Trying a change, over: %s').format(verdict(d.v)) + ((d.why || []).length ? ' · ' + why(d.why[0]) : '');
}

return baseclass.extend({ change: change, value: value, changeText: changeText, risk: risk, hint: hint, verdict: verdict, why: why, errText: errText,
	phase: phase, metric: metric, res: res, worth: worth, mixed: mixed, about: about, answer: answer, answerWhy: answerWhy, stopWho: stopWho, cast: cast, redo: redo, cause: cause, eventText: eventText });
