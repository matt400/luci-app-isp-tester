'use strict';
'require baseclass';
'require rpc';
'require ui';
'require dom';
'require isp_tester.tz as tz';
'require isp_tester.outage as outage';
'require isp_tester.diagnose as diagnose';
'require isp_tester.tvtext as tv';
'require isp_tester.sha256 as sha256';
'require isp_tester.cases as cases';

/*
 * The third part of the Tests tab: does the tester itself do what it should on
 * this router? selfcheck.uc looks and gives codes and numbers, here are the
 * sentences. One thing is checked by this page: whose fault it was is judged in
 * the browser (diagnose.js), so the cases for it are tried here.
 */

var E = outage.E;

var callStart = rpc.declare({ object: 'luci.isp_tester', method: 'selfcheck_start', expect: { '': {} } });
var callStatus = rpc.declare({ object: 'luci.isp_tester', method: 'selfcheck_status', expect: { '': {} } });
var callEvents = rpc.declare({ object: 'luci.isp_tester', method: 'events', params: [ 'limit' ], expect: { '': {} } });

var CSS = [
	'.ispt-sc-big{font-size:1.25em;font-weight:700;margin:.5em 0 .2em}',
	'.ispt-sc-row{border-top:1px solid rgba(128,128,128,.2);padding:.45em 0;overflow-wrap:anywhere}.ispt-sc-row:first-child{border-top:0}',
	'.ispt-sc-row .hd{display:flex;gap:.6em;align-items:center;justify-content:space-between;font-weight:600}'
].join('\n');

/* the checks in the order they are shown; g: which of the three questions */
var CHECKS = [
	[ 'run', 'service', _('The service') ],
	[ 'run', 'fresh', _('Its data is up to date') ],
	[ 'run', 'watchdog', _('The watchdog') ],
	[ 'run', 'tsmon', _('The helper isp-tester-tsmon') ],
	[ 'run', 'versions', _('Both packages have the same version') ],
	[ 'run', 'collectd', _('The source of the ping') ],
	[ 'run', 'files', _('Its files') ],
	[ 'run', 'folder', _('The data folder') ],
	[ 'run', 'clock', _('The clock') ],
	[ 'run', 'log', _('Program errors in the log') ],
	[ 'measure', 'ports', _('Link and speed of the ports') ],
	[ 'measure', 'rate', _('Traffic on the ports') ],
	[ 'measure', 'ping', _('Does the Internet answer') ],
	[ 'measure', 'wan', _('Internet interface and gateway') ],
	[ 'measure', 'vlan', _('Ports of the IPTV VLAN') ],
	[ 'measure', 'tvch', _('TV channels') ],
	[ 'measure', 'tvflow', _('Bitrate of the TV') ],
	[ 'measure', 'querier', _('IGMP querier setting') ],
	[ 'measure', 'tvport', _('“Always feed TV” setting') ],
	[ 'judge', 'loss', _('Lost packets in a stream') ],
	[ 'judge', 'cause', _('Why the Internet is gone') ],
	[ 'judge', 'who', _('Whose fault it was') ]
];
var GROUPS = [ [ 'run', _('Runs') ], [ 'measure', _('Measures') ], [ 'judge', _('Judges') ] ];

/* the cases with a known answer, as they are called there */
var NAMES = {
	'a clean stream': _('a clean stream'),
	'a clean stream, RTP': _('a clean stream, RTP'),
	'two datagrams change places': _('two datagrams change places'),
	'two datagrams change places, RTP': _('two datagrams change places, RTP'),
	'one comes three later': _('one comes three later'),
	'one comes twice': _('one comes twice'),
	'one comes twice, RTP': _('one comes twice, RTP'),
	'a channel left and chosen again': _('a channel left and chosen again'),
	'the same with another decoder watching on: a loss': _('the same with another decoder watching on: a loss'),
	'one datagram lost': _('one datagram lost'),
	'two lost, RTP': _('two lost, RTP'),
	'a loss beside a change of order': _('a loss beside a change of order'),
	'16 datagrams lost, the counters stand where they stood': _('16 datagrams lost, the counters stand where they stood'),
	'a clean stream with its clock': _('a clean stream with its clock'),
	'link: the ISP\'s cable is out': _('link: the ISP\'s cable is out'),
	'port: a dead line, the loop test came back': _('port: a dead line, the loop test came back'),
	'vlan: the VLAN is gone from the port': _('vlan: the VLAN is gone from the port'),
	'gateway: the TV goes on, the gateway does not answer': _('gateway: the TV goes on, the gateway does not answer'),
	'session: the renewal got no answer, a new request did': _('session: the renewal got no answer, a new request did'),
	'route: an old route was left': _('route: an old route was left'),
	'beyond the gateway: the way ends at the ISP': _('beyond the gateway: the way ends at the ISP'),
	'address translation: the firewall lets nothing out': _('address translation: the firewall lets nothing out'),
	'forwarding: old connections stop, new ones work': _('forwarding: old connections stop, new ones work'),
	'names: the ISP\'s DNS servers do not answer': _('names: the ISP\'s DNS servers do not answer'),
	'home network: a second DHCP server': _('home network: a second DHCP server'),
	'one device: only that one has no Internet': _('one device: only that one has no Internet'),
	'one CRC error does not hide the gateway': _('one CRC error does not hide the gateway'),
	'the gateway limits its answers to pings': _('the gateway limits its answers to pings'),
	'the line loses, all of it': _('the line loses, all of it'),
	'freezes with no trace of a reason': _('freezes with no trace of a reason'),
	'the ISP stops every channel although all are asked for': _('the ISP stops every channel although all are asked for'),
	'a channel change': _('a channel change'),
	'the only decoder is switched off': _('the only decoder is switched off'),
	'two decoders on one channel, the router feeds one port no more': _('two decoders on one channel, the router feeds one port no more'),
	'the plug on the ISP\'s port is loose': _('the plug on the ISP\'s port is loose'),
	'packets lost with CRC errors of the ISP\'s port': _('packets lost with CRC errors of the ISP\'s port'),
	'packets lost, the port had an error a minute before': _('packets lost, the port had an error a minute before'),
	'lost inside the router': _('lost inside the router'),
	'a port at home drops its link': _('a port at home drops its link')
};
var ANSWERS = { loss: _('packets lost'), none: _('nothing lost'), nothing: _('no answer'), unknown: _('not known'), isp: _('the ISP'), home: _('the home network'), edge: _('the line between them'), nobody: _('nobody') };
function answer(a) { return ANSWERS[a] || _('rule %s').format(a); }
function caseList(l) {
	return (l || []).map(function(b) { return _('%s – really: %s, the tester says: %s').format(NAMES[b.name] || b.name, answer(b.truth), answer(b.got)); }).join('; ');
}

function onoff(v) { return v ? _('on') : _('off'); }
var FILE_WHY = {
	broken: function() { return _('cannot be read'); },
	order: function() { return _('the entries are not in order'); },
	future: function() { return _('an entry is dated in the future'); },
	columns: function(b) { return _('%d rows have another number of columns than the header (the first is line %d)').format(b.n, b.line); }
};
var QUERIER = { filter: _('the filter of the queries'), snooping: _('IGMP snooping'), vlan_snooping: _('snooping per VLAN'), querier: _('the router\'s querier'), version: _('the IGMP version'), router_port: _('the port towards the ISP') };

var RESTART = _('Restart it: /etc/init.d/isp_tester restart. If that does not help, copy the result and report it.');
var REPORT = _('Copy the result and report it.');
var AGAIN = _('Repeat the check in a moment.');
var SAVE_AGAIN = _('Open the settings of the tester, save them again and repeat the check.');

/* the same for every check */
var ANY = {
	off:      function() { return [ _('Monitoring is switched off.') ]; },
	no_state: function() { return [ _('The tester has no current data to compare with.') ]; },
	failed:   function() { return [ _('The check itself broke off.'), REPORT ]; },
	time:     function() { return [ _('The check took too long and was ended.'), AGAIN ]; },
	busy:     function() { return [ _('A test was started meanwhile, so the comparison says nothing.'), AGAIN ]; },
	changing: function() { return [ _('Something was changing just then.'), AGAIN ]; },
	slow:     function(d) { return [ _('The measuring interval (%d s) is too long to see it change within a minute.').format(d.iv) ]; },
	iptv_off: function() { return [ _('IPTV is switched off in the settings.') ]; },
	wan_off:  function() { return [ _('Monitoring of the Internet is switched off in the settings.') ]; },
	ap:       function() { return [ _('This router is set up as an access point: the main router measures this.') ]; },
	nobody:   function() { return [ _('Nobody is watching. Switch the TV on and repeat the check.') ]; },
	no_tsmon: function() { return [ _('The package isp-tester-tsmon is not installed or gives no data.') ]; },
	no_cases: function() { return [ _('The cases with a known answer are not there.'), _('Install both packages in the same version.') ]; },
	wrong:    function(d) { return [ _('%d of %d recognized. Wrong: %s').format(d.ok, d.n, caseList(d.bad)), REPORT ]; },
	not_tried: function(d) { return [ _('%d of %d recognized. Could not be tried: %s').format(d.ok, d.n, (d.names || []).map(function(n) { return NAMES[n] || n; }).join('; ')), _('Install the package again.') ]; },
	all:      function(d) { return [ _('%d of %d recognized.').format(d.ok, d.n) ]; }
};

var TEXT = {
	service: {
		one:     function() { return [ _('It runs, exactly once.') ]; },
		none:    function() { return [ _('It is switched on but does not run.'), RESTART ]; },
		many:    function(d) { return [ _('It runs %d times at once: every event would be counted twice.').format(d.n), RESTART ]; },
		by_hand: function() { return [ _('It runs, but was not started by the system: nobody restarts it when it hangs.'), RESTART ]; }
	},
	fresh: {
		changes:  function(d) { return [ _('The data is written again every %d s.').format(d.s) ]; },
		no_state: function() { return [ _('The tester has not written any data.'), RESTART ]; },
		old:      function(d) { return [ _('The last data is %d s old.').format(d.age), RESTART ]; },
		stuck:    function(d) { return [ _('The data did not change for %d s: the tester hangs.').format(d.s), RESTART ]; }
	},
	watchdog: {
		fine:      function() { return [ _('The system accepts its reports. No restart after a hang or a crash in the last 24 h.') ]; },
		refused:   function() { return [ _('The system does not accept its reports: it would not be restarted if it hangs, or restarted for no reason.'), RESTART ]; },
		restarts:  function(d, t) { return [ _('Restarts after a hang or a crash in the last 24 h: %d, the last one %s.').format(d.n, t(d.last)), REPORT ]; },
		never:     function() { return [ _('It has not reported to the system yet.'), AGAIN ]; },
		no_events: function() { return [ _('The timeline could not be read.') ]; }
	},
	tsmon: {
		runs:       function() { return [ _('It runs and writes its data.') ]; },
		not_needed: function() { return [ _('No setting needs it.') ]; },
		missing:    function() { return [ _('Picture quality is switched on, but the package is not installed.'), _('Install isp-tester-tsmon or switch the picture quality off.') ]; },
		optional:   function() { return [ _('Not installed. It is optional: without it there are no picture quality and no channel names.') ]; },
		stopped:    function() { return [ _('It should run, but does not.'), RESTART ]; },
		silent:     function() { return [ _('It runs, but writes no data.'), RESTART ]; },
		no_port:    function() { return [ _('The port towards the ISP is not known, so it has nothing to listen on.'), _('Check the IPTV VLAN in the settings.') ]; }
	},
	versions: {
		same:   function(d) { return [ _('Both have version %s.').format(d.a) ]; },
		differ: function(d) { return [ _('luci-app-isp-tester has %s, isp-tester-tsmon has %s.').format(d.a, d.b), _('Install both from the same release.') ]; },
		no_pkg: function() { return [ _('The package manager does not know their versions.') ]; }
	},
	collectd: {
		fresh:     function(d) { return [ _('collectd answers: %d targets, the last value is %d s old.').format(d.n, d.age) ]; },
		rrd:       function() { return [ _('The ping comes from the files of the graphs, with a delay. With UnixSock it would be live.') ]; },
		no_deps:   function() { return [ _('The settings of collectd could not be read.') ]; },
		missing:   function() { return [ _('collectd or its Ping plugin is not installed: the Internet is not measured.'), _('Install luci-app-statistics and collectd-mod-ping.') ]; },
		ping_off:  function() { return [ _('The Ping plugin is off or has no targets: the Internet is not measured.'), _('Statistics → Setup → Network plugins → Ping: switch it on and add the ISP\'s gateway and 1.1.1.1.') ]; },
		no_module: function() { return [ _('The package ucode-mod-socket is missing.') ]; },
		no_answer: function() { return [ _('collectd does not answer on its socket.'), _('Restart it: /etc/init.d/collectd restart') ]; },
		no_values: function() { return [ _('collectd answers, but has no ping values.'), _('Restart it: /etc/init.d/collectd restart') ]; },
		old:       function(d) { return [ _('The last ping value is %d s old.').format(d.age), _('Restart it: /etc/init.d/collectd restart') ]; },
		no_socket: function() { return [ _('The tester gets no ping: there is neither a socket nor files with values.'), _('Statistics → Setup → Output plugins → UnixSock: switch it on.') ]; }
	},
	files: {
		fine:      function(d) { return [ _('%d files can be read, %d events in order.').format(d.n, d.ev) ]; },
		none:      function() { return [ _('Nothing has been written yet.') ]; },
		bad:       function(d) { return [ d.bad.map(function(b) { return b.f + ': ' + (FILE_WHY[b.why] || FILE_WHY.broken)(b); }).join('; ') + '.', _('Download what you need, then use “Clear logs” on the Overview.') ]; },
		not_read:  function(d) { return [ _('Could not be read to the end: %s.').format(d.f), AGAIN ]; },
		no_events: function() { return [ _('The timeline is not there although the tester has been running for a while.'), _('Check the data folder: is there space, can it be written?') ]; }
	},
	folder: {
		ram:         function(d) { return [ _('In RAM, writing works, %s MB free. A restart of the router deletes the data.').format(tv.num(d.mb, 1)) ]; },
		stick:       function(d) { return [ _('%s: mounted, writing works, %s MB free.').format(d.dir, tv.num(d.mb, 1)) ]; },
		gone:        function() { return [ _('The folder is not there: the data cannot be saved.'), _('Is the USB stick plugged in? Then restart the tester: /etc/init.d/isp_tester restart') ]; },
		not_used:    function(d) { return [ _('%s is set, but the data goes to RAM.').format(d.dir), _('Is the USB stick plugged in? Then restart the tester: /etc/init.d/isp_tester restart') ]; },
		not_mounted: function(d) { return [ _('Nothing is mounted at %s: the data goes to the internal flash.').format(d.dir), _('Is the USB stick plugged in? Then restart the tester: /etc/init.d/isp_tester restart') ]; },
		no_write:    function() { return [ _('Nothing can be written there.'), _('The storage may be full, damaged or read-only.') ]; },
		full:        function(d) { return [ _('Only %s MB free: too little for the data.').format(tv.num(d.mb, 1)), _('Free some space or keep the data for a shorter time.') ]; },
		no_df:       function() { return [ _('Writing works, but the free space is not known.') ]; }
	},
	clock: {
		synced:    function() { return [ _('Synchronized (NTP).') ]; },
		unsynced:  function() { return [ _('Not synchronized: the times in the log cannot be trusted.'), _('System → System → Time synchronization: check the servers.') ]; },
		no_client: function() { return [ _('No NTP client is running: the times in the log cannot be trusted.'), _('System → System → Time synchronization: switch it on.') ]; },
		not_heard: function() { return [ _('The NTP client has not reported since the start.'), AGAIN ]; }
	},
	log: {
		clean:  function(d) { return [ d.h >= 24 ? _('None in the last 24 h.') : d.h > 0 ? _('None. The log goes back only %d h.').format(d.h) : _('None. The log goes back less than an hour.') ]; },
		errors: function(d, t) { return [ _('%d in the last 24 h. The first, %s: %s').format(d.n, t(d.ts), d.msg), REPORT ]; },
		no_log: function() { return [ _('The system log could not be read.') ]; }
	},
	ports: {
		same:   function(d) { return [ _('The same as in the system on %d ports.').format(d.n) ]; },
		none:   function() { return [ _('No port is watched.') ]; },
		differ: function(d) { return [ d.bad.map(function(b) {
			return b.what === 'speed' ? _('%s: the tester says %d Mbit/s, the system %d').format(b.dev, b.a, b.b)
				: b.what === 'there' ? _('%s: the tester says %s, the system %s').format(b.dev, b.a ? _('there') : _('missing'), b.b ? _('there') : _('missing'))
				: _('%s: the tester says link %s, the system %s').format(b.dev, onoff(b.a), onoff(b.b));
		}).join('; ') + '.', REPORT ]; }
	},
	rate: {
		same:   function(d) { return [ _('The same as from the counters of the system on %d ports.').format(d.n) ]; },
		none:   function() { return [ _('No port is watched.') ]; },
		differ: function(d) { return [ d.bad.map(function(b) { return _('%s %s: the tester says %s Mbit/s, the counters %s').format(b.dev, b.k === 'rx' ? _('in') : _('out'), tv.num(b.a / 1000, 1), tv.num(b.b / 1000, 1)); }).join('; ') + '.', REPORT ]; },
		small:  function() { return [ _('Too little traffic to compare.'), _('Start a download or a film and repeat the check.') ]; },
		uneven: function() { return [ _('The traffic was too uneven to compare.'), AGAIN ]; },
		wrap:   function() { return [ _('A counter started again from zero meanwhile.'), AGAIN ]; },
		chip:   function() { return [ _('The switch chip passes this traffic on by itself, so the system\'s counters do not see it.') ]; }
	},
	ping: {
		agrees:     function(d) { return [ d.up < d.n ? _('%d of %d targets answer, and the tester says the same.').format(d.up, d.n) : _('All %d targets answer, and the tester says the same.').format(d.n) ]; },
		differ:     function(d) { return [ d.bad.map(function(b) { return b.a === 100 ? _('%s answers, but the tester says it does not').format(b.host) : _('%s does not answer, but the tester says it does').format(b.host); }).join('; ') + '.', _('Check the Ping plugin of collectd, then restart it: /etc/init.d/collectd restart') ]; },
		no_targets: function() { return [ _('The tester has no ping values to compare.') ]; },
		no_ping:    function() { return [ _('The ping command did not work.') ]; }
	},
	wan: {
		same:   function(d) { return [ _('%s and the gateway are the same as in the system.').format(d.dev) ]; },
		down:   function() { return [ _('The interface is down, and the tester says the same.') ]; },
		differ: function(d) { return [ d.bad.map(function(b) {
			return b.what === 'up' ? _('the tester says the interface is %s, the system %s').format(onoff(b.a), onoff(b.b))
				: b.what === 'dev' ? _('interface: the tester has %s, the system %s').format(b.a, b.b) : _('gateway: the tester has %s, the system %s').format(b.a, b.b);
		}).join('; ') + '.', _('Check the interface of the Internet in the settings.') ]; },
		no_gw:   function(d) { return [ _('%s is the same, but the system names no gateway.').format(d.dev) ]; },
		no_ubus: function() { return [ _('The system gives no status of this interface.'), _('Check the interface of the Internet in the settings.') ]; },
		no_wan:  function() { return [ _('The tester does not know the interface of the Internet.'), _('Check the interface of the Internet in the settings.') ]; }
	},
	vlan: {
		same:      function(d) { return [ _('The same %d ports as in the bridge.').format(d.n) ]; },
		nowhere:   function() { return [ _('The VLAN is on no port of the bridge, and the tester says the same.') ]; },
		no_vlan:   function() { return [ _('No IPTV VLAN is set.') ]; },
		no_bridge: function() { return [ _('The bridge could not be read.') ]; },
		differ:    function(d) { return [ _('The tester and the bridge do not agree on: %s.').format(d.ports), REPORT ]; }
	},
	tvch: {
		same:        function(d) { return [ _('The same %d channels as in the bridge\'s table.').format(d.n) ]; },
		empty:       function() { return [ _('The TV plays, but there is no channel in the bridge\'s table.') ]; },
		no_table:    function() { return [ _('There is no table of the bridge to compare with.') ]; },
		no_snooping: function() { return [ _('IGMP snooping is off, so the bridge has no table of channels.') ]; },
		differ:      function(d) { return [ [ d.more ? _('only the tester has: %s').format(d.more) : '', d.less ? _('only the bridge has: %s').format(d.less) : '' ].filter(Boolean).join('; ') + '.', REPORT ]; }
	},
	tvflow: {
		same:     function(d) { return [ _('%s Mbit/s in the channels, %s on the ISP\'s port.').format(tv.num(d.a / 1000, 1), tv.num(d.b / 1000, 1)) ]; },
		differ:   function(d) { return [ _('%s Mbit/s in the channels, but only %s on the ISP\'s port.').format(tv.num(d.a / 1000, 1), tv.num(d.b / 1000, 1)), REPORT ]; },
		other:    function(d) { return [ _('%s Mbit/s in the channels, %s on the ISP\'s port: there is other traffic, too.').format(tv.num(d.a / 1000, 1), tv.num(d.b / 1000, 1)) ]; },
		small:    function() { return [ _('Too little traffic to compare.'), AGAIN ]; },
		no_count: function() { return [ _('The port has no counter for this VLAN.') ]; },
		no_port:  function() { return [ _('The port towards the ISP is not known.') ]; },
		not_isp:  function() { return [ _('The outgoing traffic of a port is measured, not the ISP\'s.') ]; },
		chip:     function() { return [ _('The switch chip passes this traffic on by itself, so the system\'s counters do not see it.') ]; }
	},
	querier: {
		as_set:     function() { return [ _('In the system as chosen.') ]; },
		unmanaged:  function() { return [ _('Not managed by the tester.') ]; },
		differ:     function(d) { return [ _('Not as chosen: %s.').format(('' + d.what).split(', ').map(function(w) { return QUERIER[w] || w; }).join(', ')), SAVE_AGAIN ]; },
		script:     function(d) { return [ _('The setting could not be applied (%s).').format(d.err), SAVE_AGAIN ]; },
		unreadable: function() { return [ _('The bridge does not show this setting.') ]; }
	},
	tvport: {
		as_set:      function(d) { return [ _('In the system as chosen, on %d ports.').format(d.n) ]; },
		unused:      function() { return [ _('Not used.') ]; },
		differ:      function(d) { return [ _('Not set in the system: %s.').format(d.ports), SAVE_AGAIN ]; },
		no_snooping: function() { return [ _('It has no effect: the bridge does not snoop per VLAN.'), _('Choose “The ISP, the router as a backup” or “Only the router” under “IGMP querier”.') ]; },
		script:      function(d) { return [ _('The setting could not be applied (%s).').format(d.err), SAVE_AGAIN ]; },
		unreadable:  function() { return [ _('The bridge does not show this setting.') ]; }
	},
	loss: {},
	cause: {},
	who: {
		old_page: function() { return [ _('This page is not of the installed version, so it was not tried.'), _('Reload the page with Ctrl+F5.') ]; },
		no_sum:   function() { return [ _('It could not be found out whether this page is of the installed version.'), AGAIN ]; }
	}
};

/* [ sentence, what to do ] of one result; t(ts) = a time */
function sentence(r, t) {
	var f = (TEXT[r.id] || {})[r.c] || ANY[r.c];
	try { if (f) return f(r.d || {}, t); } catch (e) {}
	return [ r.c || '' ];
}

function chip(st) {
	return E('span', { 'class': 'ispt-chip ' + ({ ok: 'ok', problem: 'problem' }[st] || '') }, label(st));
}
function label(st) {
	return { ok: _('OK'), problem: _('problem'), unknown: _('undetermined'), na: _('not applicable') }[st] || _('waiting');
}

/* the results in the order of CHECKS, with the page's own one */
function ordered(list, who) {
	var by = {};
	(list || []).forEach(function(r) { by[r.id] = r; });
	return CHECKS.map(function(c) { return Object.assign({ st: null }, c[1] === 'who' ? who : by[c[1]], { id: c[1], g: c[0], name: c[2] }); });
}

/* one answer for all of them: [ state, text ] */
function overall(rows, off) {
	var n = function(st) { return rows.filter(function(r) { return r.st === st; }).length; };
	if (n('problem')) return [ 'problem', _('The tester does not work properly') ];
	if (off) return [ 'unknown', _('Monitoring is switched off: only a part could be checked') ];
	/* (nothing came: that is no "passed") */
	var open = rows.length - n('ok') - n('na');
	if (open || !n('ok')) return [ 'unknown', _('It works, but %d things could not be checked').format(open) ];
	return [ 'ok', _('All checks passed') ];
}

/* the text to pass on: from the results without addresses */
function copyText(last, who, t) {
	var rows = ordered(last.safe, who), v = last.ver || {}, out = [ 'ISP Tester – ' + _('Self-check') + ', ' + t(last.ts),
		'OpenWrt ' + (v.o || '?') + ', kernel ' + (v.k || '?') + ', luci-app-isp-tester ' + (v.p || '?') + ', isp-tester-tsmon ' + (v.t || '–'), overall(rows, last.off)[1] ];
	GROUPS.forEach(function(g) {
		out.push('', '== ' + g[1]);
		rows.filter(function(r) { return r.g === g[0]; }).forEach(function(r) { out.push('[' + label(r.st) + '] ' + r.name + ': ' + sentence(r, t)[0]); });
	});
	return out.join('\n') + '\n';
}

/* the cases of diagnose.js, in this browser */
function tryCases() {
	var l;
	try { l = cases.run(diagnose); } catch (e) { return { st: 'problem', c: 'wrong', d: { n: cases.names.length, ok: 0, bad: [ { name: e.message, truth: 'nobody', got: 'nothing' } ] } }; }
	var bad = l.filter(function(c) { return c[1] !== c[2]; }).map(function(c) { return { name: c[0], truth: c[1] || 'nobody', got: c[2] || 'nobody' }; });
	return { st: bad.length ? 'problem' : 'ok', c: bad.length ? 'wrong' : 'all', d: { n: l.length, ok: l.length - bad.length, bad: bad.slice(0, 5) } };
}

/* does this browser run the files that are installed? After an update it may go
 * on with those in its cache. Asked for with the address LuCI loaded them from and
 * taken from the same cache. true / false, null = cannot be told */
function sameFiles(sum) {
	var env = L.env || {}, names = Object.keys(sum || {});
	if (!names.length || names.some(function(n) { return !sum[n]; })) return Promise.resolve(null);
	return Promise.all(names.map(function(n) {
		return fetch((env.base_url || env.resource) + '/isp_tester/' + n + '.js' + (env.resource_version ? '?v=' + env.resource_version : ''), { cache: 'force-cache' }).then(function(r) {
			return r.ok ? r.arrayBuffer() : null;
		}).then(function(b) { return b && sha256.hex(b) === sum[n]; });
	})).then(function(l) { return l.every(Boolean); }, function() { return null; });
}

function copy(text) {
	var done = function(ok) { ui.addNotification(null, E('p', {}, ok ? _('Copied.') : _('The browser did not allow copying. Select the text below and copy it.')), ok ? 'info' : 'warning'); return ok; };
	/* (only over https) */
	if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(text).then(function() { return done(true); }, function() { return done(false); });
	var a = E('textarea', { 'style': 'position:fixed;top:0;left:-9999px' }), ok = false;
	a.value = text;
	document.body.appendChild(a);
	a.select();
	try { ok = document.execCommand('copy'); } catch (e) {}
	a.remove();
	return Promise.resolve(done(ok));
}

var WAY = { tv: _('the test of the TV'), fault: _('a simulated fault'), change: _('“Try a change”'), outage: _('a test of the Internet') };

return baseclass.extend({
	CSS: CSS, CHECKS: CHECKS, NAMES: NAMES, TEXT: TEXT, ANY: ANY, sentence: sentence, ordered: ordered, overall: overall, copyText: copyText, tryCases: tryCases, sameFiles: sameFiles,

	/* one of these per page: .node to show, .refresh() -> Promise(ms until the next) */
	create: function() {
		var P = { data: null, who: null, same: undefined, viewer: null, failed: null, open: {}, key: null, asked: null, prev: 0, shown: null, text: null };
		P.node = E('div', {}, E('p', { 'class': 'ispt-sub' }, _('Loading…')));
		var t = function(ts) { return tz.format(ts, P.data && P.data.tz, tv.LOCALE, { year: undefined, second: undefined }); };
		var may = !(typeof L !== 'undefined' && L.hasViewPermission && L.hasViewPermission() === false);

		var waits = function(l) { return !!P.asked && Date.now() - P.asked < 8000 && ((l && l.ts) || 0) === P.prev; };

		var start = function() {
			P.asked = Date.now();
			P.prev = (P.data.last || {}).ts || 0;
			P.text = null;
			show();
			return callStart().then(function(r) {
				if (r && r.result) return;
				P.asked = null;
				ui.addNotification(null, E('p', {}, r && r.what ? _('Not started: %s is running. Wait until it is over.').format(WAY[r.what] || r.what)
					: r && r.error === 'busy' ? _('The check is running already.') : _('The check could not be started.')), 'warning');
			}, function(e) {
				P.asked = null;
				ui.addNotification(null, E('p', {}, _('The check could not be started: %s').format(e.message)), 'error');
			}).then(function() { P.soon(); });
		};

		var row = function(r) {
			var s = r.st ? sentence(r, t) : [ '' ];
			return E('div', { 'class': 'ispt-sc-row' }, [ E('div', { 'class': 'hd' }, [ E('span', {}, r.name), chip(r.st) ]),
				s[0] ? E('div', {}, s[0]) : '', s[1] && r.st !== 'ok' && r.st !== 'na' ? E('div', { 'class': 'ispt-sub' }, s[1]) : '' ]);
		};
		var group = function(g, rows, over) {
			var mine = rows.filter(function(r) { return r.g === g[0]; }), has = function(st) { return mine.some(function(r) { return r.st === st; }); };
			var st = has('problem') ? 'problem' : !over && has(null) ? null : has('unknown') || has(null) ? 'unknown' : has('ok') ? 'ok' : 'na';
			/* (opened by itself only for a problem; after that as the user left it) */
			var open = P.open[g[0]] != null ? P.open[g[0]] : over && st === 'problem';
			return E('details', { 'class': 'ispt-fold', 'open': open ? '' : null, 'toggle': function(ev) { P.open[g[0]] = ev.target.open; } }, [
				E('summary', {}, [ E('span', {}, g[1]), chip(st) ]),
				E('div', {}, mine.map(row).concat(g[0] === 'measure' ? [ E('p', { 'class': 'ispt-sub' }, _('Both read the same counters of the system. This checks what the tester reads and calculates, not the counters themselves: a driver that counts wrongly is not found.')) ] : [])) ]);
		};

		var show = function() {
			var d = P.data, l = d && d.last;
			/* (asked for, and the router has not begun yet) */
			var runs = !!(l && l.state === 'running') || waits(l);
			var key = JSON.stringify([ d && [ d.last, d.way, d.enabled ], runs, P.failed, P.who, P.same, P.viewer, P.text ]);
			if (key === P.key) return;
			P.key = key;
			var out = [ E('p', {}, _('Does the tester itself work properly on this router? Takes up to a minute, changes nothing and interrupts nothing.')) ];
			if (P.failed) out.push(E('div', { 'class': 'alert-message warning' }, _('The router does not answer (%s). After an update, log out and in again; if that does not help, restart rpcd: /etc/init.d/rpcd restart').format(P.failed)));
			if (P.same === false) out.push(E('div', { 'class': 'alert-message warning' }, _('This page is from another version than the package on the router. Reload it with Ctrl+F5.')));
			if (d) {
				out.push(E('div', { 'class': 'ispt-actions' }, [
					E('button', { 'class': 'cbi-button cbi-button-action important', 'disabled': !may || runs || d.way ? '' : null, 'click': start }, _('Check the tester')),
					l && l.state === 'done' && !runs ? E('button', { 'class': 'cbi-button', 'click': function() {
						var text = copyText(l, P.who, t);
						copy(text).then(function(ok) { if (!ok) { P.text = text; show(); } });
					} }, _('Copy the result')) : '' ]));
				if (!may) out.push(E('p', { 'class': 'ispt-sub' }, _('This account may only read: it sees the result, but cannot start the check.')));
				else if (d.way && !runs) out.push(E('p', { 'class': 'ispt-warn-text' }, _('Not possible now: %s is running.').format(WAY[d.way] || d.way)));
				if (P.text) out.push(E('textarea', { 'readonly': '', 'rows': 8, 'style': 'width:100%' }, P.text));
			}
			if (runs) {
				var n = l && l.state === 'running' ? l.list.filter(function(r) { return r.st; }).length : 0, all = l && l.state === 'running' && l.list.length || CHECKS.length;
				out.push(E('div', { 'class': 'ispt-bar' }, E('div', { 'style': 'width:' + Math.max(2, Math.round(n * 100 / all)) + '%' })),
					E('p', { 'class': 'ispt-sub', 'role': 'status' }, _('Checking: %d of %d done…').format(n, all)));
			}
			else if (l && l.state === 'failed') out.push(E('div', { 'class': 'alert-message warning' }, _('The last check did not come to its end. Start it again; if that happens every time, report it.')));
			else if (l && l.state === 'done') {
				var o = overall(ordered(l.list, P.who), l.off);
				out.push(E('div', { 'class': 'ispt-sc-big', 'role': 'status' }, [ o[1], ' ', chip(o[0]) ]), E('div', { 'class': 'ispt-sub' }, t(l.ts)));
			}
			if (l && l.list && l.list.length && (runs ? l.state === 'running' : l.state === 'done')) {
				var rows = ordered(l.list, runs ? null : P.who);
				GROUPS.forEach(function(g) { out.push(group(g, rows, !runs)); });
			}
			if (P.viewer) out.push(E('p', {}, [ E('b', {}, _('What the viewers saw:')), ' ', P.viewer.n ? diagnose.viewerText(P.viewer) : _('no answers yet. When the picture freezes, press “TV froze now” on the Overview.') ]));
			out.push(E('p', { 'class': 'ispt-sub' }, _('Checks whether the tester works as it was meant to. It will not find a mistake nobody has thought of.')));
			dom.content(P.node, out);
		};

		P.soon = function() {};
		P.refresh = function() {
			return callStatus().then(function(d) {
				if (!d || !d.now) throw new Error(_('no answer'));
				P.failed = null;
				P.data = d;
				var l = d.last, over = l && l.state === 'done';
				if (over && P.shown !== l.ts) { P.shown = l.ts; P.asked = null; P.open = {}; P.viewer = null; P.who = null; }
				var jobs = [];
				if (P.same === undefined) jobs.push(sameFiles(d.sum).then(function(s) { P.same = s; }));
				if (over && !P.viewer) jobs.push(callEvents(0).then(function(e) { P.viewer = diagnose.viewerSum((e && e.events) || [], 0, d.now + 60); }, function() {}));
				return Promise.all(jobs).then(function() {
					if (over && !P.who) P.who = P.same === true ? tryCases() : { st: 'unknown', c: P.same === false ? 'old_page' : 'no_sum' };
					show();
					return (l && l.state === 'running') || waits(l) ? 1500 : 10000;
				});
			}).catch(function(e) {
				P.failed = e.message;
				show();
				return 5000;
			});
		};
		return P;
	}
});
