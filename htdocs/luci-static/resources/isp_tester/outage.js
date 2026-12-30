'use strict';
'require baseclass';
'require rpc';
'require ui';

/*
 * Why the Internet is gone, in words: the card under the banner, its dialogs
 * and the part of the report. The router sends codes only (lib/wancause.uc:
 * number of the rule, grade, layers, signals) - never an address or a MAC.
 */

/* (no child is markup: names of changed files and packages come from outside.
 * A list in the list of children is laid flat: LuCI writes it out as the text
 * "[object HTMLElement]") */
var E = (function(E0) {
	var flat = function(l) { return l.reduce(function(a, c) { return a.concat(Array.isArray(c) ? flat(c) : c == null || c === '' ? [] : [ c ]); }, []); };
	var txt = function(c) { return (typeof c === 'string' || typeof c === 'number') ? [ '' + c ] : Array.isArray(c) ? flat(c) : c; };
	return function(type, attr, data) {
		if (arguments.length < 3 && (attr == null || typeof attr !== 'object' || Array.isArray(attr) || attr instanceof Node))
			return E0(type, txt(attr));
		return E0(type, attr, txt(data));
	};
})(window.E);

var callOutage = rpc.declare({
	object: 'luci.isp_tester',
	method: 'outage',
	expect: { '': {} }
});

var callSnap = rpc.declare({
	object: 'luci.isp_tester',
	method: 'outage_snap',
	params: [ 'id' ],
	expect: { '': {} }
});

var callNetProblem = rpc.declare({
	object: 'luci.isp_tester',
	method: 'net_problem',
	expect: { '': {} }
});

var callNetResult = rpc.declare({
	object: 'luci.isp_tester',
	method: 'net_problem_result',
	params: [ 'ip', 'name', 'ms' ],
	expect: { '': {} }
});

var callOutsideInfo = rpc.declare({
	object: 'luci.isp_tester',
	method: 'outside_info',
	expect: { '': {} }
});

var callOutsideResult = rpc.declare({
	object: 'luci.isp_tester',
	method: 'outside_result',
	params: [ 'what' ],
	expect: { '': {} }
});

var callAct = rpc.declare({
	object: 'luci.isp_tester',
	method: 'outage_act',
	params: [ 'op', 'confirm', 'res', 'kind' ],
	expect: { '': {} }
});

var CSS = [
	/* the icons and notes of the overview and the tests */
	'.ispt-dot{display:inline-block;width:.8em;height:.8em;border-radius:50%;vertical-align:middle;margin-right:.35em;flex:none}',
	'.ispt-dot.big{width:2em;height:2em;margin:0}',
	'.ispt-ok{background:#2e9d4f}.ispt-warn{background:#e0a100}.ispt-fail{background:#d64541}.ispt-unknown{background:#999}',
	'.ispt-dot.ispt-ok{background:url(data:image/svg+xml,%3Csvg%20xmlns=%22http://www.w3.org/2000/svg%22%20viewBox=%220%200%2024%2024%22%3E%3Cpath%20d=%22M4%2012.5l5%205L20%206.5%22%20fill=%22none%22%20stroke=%22%232e9d4f%22%20stroke-width=%223.5%22%20stroke-linecap=%22round%22%20stroke-linejoin=%22round%22/%3E%3C/svg%3E) center/contain no-repeat;border-radius:0}',
	'.ispt-dot.ispt-fail{background:url(data:image/svg+xml,%3Csvg%20xmlns=%22http://www.w3.org/2000/svg%22%20viewBox=%220%200%2024%2024%22%3E%3Cpath%20d=%22M6%206l12%2012M18%206L6%2018%22%20fill=%22none%22%20stroke=%22%23d64541%22%20stroke-width=%223.5%22%20stroke-linecap=%22round%22/%3E%3C/svg%3E) center/contain no-repeat;border-radius:0}',
	'.ispt-dot.ispt-warn{background:url(data:image/svg+xml,%3Csvg%20xmlns=%22http://www.w3.org/2000/svg%22%20viewBox=%220%200%2024%2024%22%3E%3Cpath%20d=%22M12%202.8L22.6%2021H1.4Z%22%20fill=%22%23e0a100%22%20stroke=%22%23e0a100%22%20stroke-width=%221.5%22%20stroke-linejoin=%22round%22/%3E%3Cpath%20d=%22M12%209.2v5.6%22%20stroke=%22%23fff%22%20stroke-width=%222.6%22%20stroke-linecap=%22round%22/%3E%3Ccircle%20cx=%2212%22%20cy=%2217.9%22%20r=%221.5%22%20fill=%22%23fff%22/%3E%3C/svg%3E) center/contain no-repeat;border-radius:0}',
	'.ispt-note{display:flex;gap:.65em;align-items:flex-start;margin:.7em 0;padding:.6em .8em;border-radius:6px;border:1px solid;border-left-width:5px;font-size:.92em;line-height:1.5}',
	'.ispt-note.warn{background:rgba(224,161,0,.10);border-color:rgba(224,161,0,.6)}',
	'.ispt-note.fail{background:rgba(214,69,65,.08);border-color:rgba(214,69,65,.55)}',
	'.ispt-note.info{background:rgba(59,130,196,.08);border-color:rgba(59,130,196,.5)}',
	'.ispt-note .ispt-dot{margin-top:.2em;width:1.1em;height:1.1em}',
	'.ispt-note .t{display:block;font-weight:600}',
	'.ispt-note .fix{display:block;margin-top:.3em}',
	'.ispt-out{border:1px solid rgba(128,128,128,.25);border-left:6px solid #999;border-radius:8px;padding:.8em 1em;margin-bottom:1em;line-height:1.45}',
	'.ispt-out.l-ok{border-left-color:#2e9d4f}.ispt-out.l-warn{border-left-color:#e0a100}.ispt-out.l-fail{border-left-color:#d64541}',
	'.ispt-out h3{margin:0 0 .3em 0;padding:0;border:0;font-size:1.15em;display:flex;flex-wrap:wrap;align-items:center;gap:.4em}',
	'.ispt-out h3 .t{flex:1 1 60%;min-width:0}.ispt-out h3 .ispt-ograde{margin-left:auto}',
	'.ispt-ograde{font-size:.75em;font-weight:normal;padding:.15em .7em;border-radius:1em;border:1px solid rgba(128,128,128,.5);white-space:nowrap}',
	'.ispt-out p{margin:.35em 0}.ispt-out .why{font-size:1.05em}',
	'.ispt-out .do{border-left:4px solid #3b82c4;background:rgba(59,130,196,.08);border-radius:4px;padding:.5em .8em;margin:.6em 0}',
	/* the layers in four groups: side by side, two by two on a phone */
	'.ispt-groups{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:.6em;margin:.8em 0 .4em 0}',
	'.ispt-group{border:1px solid rgba(128,128,128,.25);border-radius:8px;padding:.5em .35em .35em}',
	'.ispt-group>b{display:block;font-size:.85em;opacity:.75;padding:0 .4em .2em}',
	'.ispt-group button{font:inherit;font-size:.95em;line-height:1.3;color:inherit;display:flex;gap:.45em;align-items:center;width:100%;height:auto;min-height:2.2em;margin:0;padding:.25em .4em;border:0;border-radius:5px;background:none;text-align:left;cursor:pointer;overflow-wrap:anywhere}',
	'.ispt-group button:hover{background:rgba(128,128,128,.12)}',
	'.ispt-group button i{flex:none;width:1.35em;height:1.35em;line-height:1.35em;border-radius:50%;text-align:center;font-style:normal;font-weight:700;font-size:.8em;background:rgba(128,128,128,.25)}',
	'.ispt-group button.ok i{background:#1e7d3c;color:#fff}.ispt-group button.bad i{background:#b3261e;color:#fff}',
	'.ispt-group button.bad{font-weight:600;background:rgba(214,69,65,.12)}',
	'.ispt-group button.none span{opacity:.7}',
	'.ispt-group button.sel{outline:2px solid currentColor}',
	'.ispt-hero{display:flex;gap:.8em;align-items:center}.ispt-hero>div{min-width:0;flex:1}',
	'.ispt-hero .big{font-size:1.35em;font-weight:700;line-height:1.25}',
	'.ispt-hero .ispt-dot{width:2.2em;height:2.2em;margin:0}',
	'.ispt-muted{opacity:.75}.ispt-more{margin-top:.6em}.ispt-more>summary{cursor:pointer;font-size:.9em;opacity:.8;padding:.2em 0}',
	'.ispt-lay{font-size:.92em;border-radius:4px;background:rgba(128,128,128,.08);padding:.4em .7em;margin:.3em 0}',
	'.ispt-out ul{margin:.2em 0 .6em 0;padding-left:1.3em}.ispt-out li{margin:.15em 0}',
	'.ispt-out .btns{display:flex;flex-wrap:wrap;gap:.5em;margin:.6em 0 .2em 0}',
	'.ispt-out .btns .cbi-button{white-space:normal;height:auto;line-height:1.5}',
	'.ispt-out .hist{overflow-x:auto;margin-bottom:.6em}.ispt-out .hist td:nth-child(-n+2){white-space:nowrap}',
	'.ispt-snap{max-height:60vh;overflow:auto;white-space:pre;font-size:.8em}',
	'@media (max-width:760px){.ispt-groups{grid-template-columns:repeat(2,minmax(0,1fr))}.ispt-out .hist table,.ispt-out .hist tbody,.ispt-out .hist tr,.ispt-out .hist td{display:block}.ispt-out .hist thead{display:none}.ispt-out .hist tr{padding:.4em 0;border-bottom:1px solid rgba(128,128,128,.2)}.ispt-out .hist td{border:0;padding:.05em 0}.ispt-out .hist td:first-child{font-weight:600}.ispt-out .hist td[data-l]:before{content:attr(data-l) ": ";opacity:.75}.ispt-out .btns .cbi-button{flex:1 1 100%;padding-top:.5em;padding-bottom:.5em}}'
].join('\n');

/* ------------------------------------------------------------- the rules */

/* [ what is wrong and where, what to do ] */
function rule(id) {
	switch (id) {
	case 'K1': return [ _('The router has no connection to the ISP\'s device: the cable is out, or that device has no power.'),
		_('Check that the ISP\'s device has power, plug the cable in again at both ends, then try another cable.') ];
	case 'K2': return [ _('The connection to the ISP\'s device keeps dropping and coming back: the cable, a plug or the power supply of that device.'),
		_('Replace the cable. If it goes on, report it to the ISP with the times from this page.') ];
	case 'K3': return [ _('Data arrives damaged on the cable to the ISP\'s device: a bad cable or plug.'),
		_('Replace the cable. If that does not help, use another port of the ISP\'s device or of the router.') ];
	case 'K4': return [ _('The cable to the ISP\'s device now runs at a tenth of its speed: most likely one pair in it is broken.'),
		_('Replace the cable.') ];
	case 'K5': return [ _('The router\'s port and the ISP\'s device do not agree on how to talk (half duplex, collisions).'),
		_('Switch autonegotiation back on for the port towards the ISP.') ];
	case 'K6': return [ _('Several ports of the router lost their connection at the same moment, without a restart: the router itself, its power supply or its switch.'),
		_('Check the router\'s power supply, then restart the router. If it happens again, look at the kernel log.') ];

	case 'M1': return [ _('The cable is fine, but nothing arrives from the ISP, neither Internet nor TV. Single frames did come in, so the router\'s port was receiving: it breaks beyond the router\'s port.'),
		_('Report it to the ISP with the times. If TV comes back and the Internet does not, restart the WAN interface.') ];
	case 'M2': return [ _('The cable is fine, but nothing at all arrives from the ISP. Whether the ISP stopped sending or the router\'s port stopped receiving cannot be told yet.'),
		_('Find out which, with a test below: of the router\'s port, or with a computer on the ISP\'s cable.') ];
	case 'M3': return [ _('Nothing arrives from the ISP, and the test shows that the router\'s port works: it breaks beyond the router\'s port.'),
		_('Report it to the ISP together with the result of the test.') ];
	case 'M4': return [ _('The router\'s port towards the ISP does not work: it failed a test that it passed when the line was fine.'),
		_('Switch the port off and on, then restart the router. If it comes back again and again, try an older version of OpenWrt.') ];
	case 'M5': return [ _('Nothing arrives from the ISP, and a computer on the same cable got no connection either: most likely the ISP\'s side.'),
		_('Report it to the ISP. (Some ISPs do not let a new device in, so this alone is no proof.)') ];
	case 'M6': return [ _('Nothing arrives at the router, but a computer on the same cable works: most likely the router.'),
		_('Switch the port off and on, restart the router, and report it to OpenWrt with the snapshot.') ];
	case 'M7': return [ _('The router stopped receiving on all its ports: its network driver most likely hangs.'),
		_('Restart the router. Switching the port off and on may not be enough.') ];
	case 'M8': return [ _('The router\'s network chip stopped sending; the system log says so.'),
		_('Restart the router, and report it to OpenWrt with the snapshot.') ];
	case 'M9': return [ _('The ISP\'s gateway answers from outside, but nothing reaches the router: it breaks between that gateway and your home.'),
		_('Report it to the ISP and name this segment: between their gateway and your home.') ];
	case 'M10': return [ _('The ISP\'s gateway does not answer from outside either, although it usually does: it breaks at the gateway or close to it.'),
		_('Report it to the ISP. Nothing you repair at home will help.') ];
	case 'M11': return [ _('After the outage a different device answers on the ISP\'s side: something was replaced or switched over there.'),
		_('Nothing to do. It is in the report for the ISP.') ];

	case 'T1': return [ _('TV works, but the ISP\'s gateway does not answer the router although its address is still valid: the ISP has most likely lost your Internet session.'),
		_('Ask for the address again (DHCP renewal); if that does not help, restart the WAN interface.') ];
	case 'T2': return [ _('TV worked, the Internet did not, and only a restart of the WAN interface brought it back: the ISP no longer recognised the old session.'),
		_('Switch on the automatic repair (Settings → Internet (WAN)) or restart the WAN interface at once next time, and report it to the ISP.') ];
	case 'T3': return [ _('After a silence on the whole line TV came back, but not the Internet: the ISP most likely lost your Internet session in its own fault.'),
		_('Ask for the address again (DHCP renewal); if that does not help, restart the WAN interface.') ];
	case 'T4': return [ _('The Internet works, but nothing arrives for TV: most likely the ISP\'s TV service.'),
		_('Report it to the ISP as a TV fault.') ];
	case 'T5': return [ _('The TV channel reaches the router, but the router does not pass it to the decoder.'),
		_('Check the IGMP settings: which port is a multicast router port, and who asks for the channels (Settings → IPTV).') ];
	case 'T6': return [ _('TV freezes only during a big download: the line or a port is full.'),
		_('Set up SQM on the router, limit the download, or use a 1 Gbit/s port.') ];
	case 'T7': return [ _('TV and Internet pause in the same second: something both of them pass, the router\'s port towards the ISP or the line before it.'),
		_('Replace the cable to the ISP\'s device; if it goes on, report it to the ISP with the times.') ];
	case 'T8': return [ _('A VLAN that is set in the router\'s configuration is missing on the port towards the ISP: the router.'),
		_('Restart the network service (/etc/init.d/network restart).') ];

	case 'L1': return [ _('The ISP ignores the router when it asks to keep its address, but gives one when asked anew.'),
		_('Restart the WAN interface before the address runs out; report it to the ISP.') ];
	case 'L2': return [ _('The router did not ask in time to keep its address: most likely its own DHCP client.'),
		_('Restart the WAN interface. If it happens again, report it to OpenWrt.') ];
	case 'L3': return [ _('The line works, but the ISP gives the router no address: its DHCP server, or your device is blocked.'),
		_('Report it to the ISP, and ask whether the device has to be registered.') ];
	case 'L4': return [ _('The ISP keeps giving the router a different address.'),
		_('Usually nothing to do. If you use a DynDNS name, make sure that it is updated.') ];
	case 'L5': return [ _('The router got a new address, but an old route stayed: the router.'),
		_('Restart the WAN interface.') ];
	case 'L6': return [ _('The router got a different kind of address than usual and pages do not open: most likely the ISP\'s login page or a substitute network.'),
		_('Open the ISP\'s page in a browser and sign the device in, or call the ISP.') ];
	case 'L7': return [ _('The ISP refused the PPPoE user name or password, or the account is blocked.'),
		_('Check the login data on the WAN interface, then call the ISP.') ];
	case 'L8': return [ _('The line works, but the ISP\'s PPPoE server does not answer.'),
		_('Report it to the ISP.') ];
	case 'L9': return [ _('The ISP\'s gateway shows up on a home port: a loop, or a cable in the wrong socket.'),
		_('Unplug the cable that was connected last.') ];
	case 'L10': return [ _('Two devices use the same hardware address as the router\'s WAN port.'),
		_('Disconnect the old router or device, or set another MAC address on the WAN interface.') ];

	case 'S1': return [ _('The ISP\'s gateway answers, but nothing beyond it, and the path ends inside the ISP\'s network.'),
		_('Report it to the ISP with the path from the timeline.') ];
	case 'S2': return [ _('Only one of the servers used for the test does not answer; the Internet works.'),
		_('Nothing to do.') ];
	case 'S3': return [ _('The path ends beyond the ISP\'s network: another operator or the service itself.'),
		_('Wait; nothing can be repaired at home.') ];
	case 'S4': return [ _('Data is lost only at certain hours while your line is almost idle: most likely the ISP\'s network is overloaded then.'),
		_('Report it to the ISP with the chart of those hours.') ];
	case 'S5': return [ _('Data is lost only while your line is full: your own traffic waits in a queue.'),
		_('Set up SQM on the router, a bit below the speed of the line.') ];
	case 'S6': return [ _('Small packets get through, large ones do not: the packet size (MTU) is set too high for this line.'),
		_('Set the MTU of the WAN interface to the value found by the test (it is in the timeline).') ];
	case 'S7': return [ _('IPv4 works, IPv6 does not: some pages may open slowly or not at all.'),
		_('Restart the wan6 interface. If it happens again, switch IPv6 off until it is repaired.') ];

	case 'R1': return [ _('The router has Internet, but the firewall rule that lets the home network out is missing.'),
		_('Restart the firewall (/etc/init.d/firewall restart) and look for its error in the system log.') ];
	case 'R2': return [ _('New connections work, long ones stop once the router speeds them up (offloading): most likely offloading.'),
		_('Switch offloading off for a while (Network → Firewall) and see whether it helps.') ];
	case 'R3': return [ _('Connections work without offloading and stop with it, tested twice: offloading on this router.'),
		_('Leave offloading off, and report it to OpenWrt.') ];
	case 'R4': return [ _('The router\'s table of connections is full, so no new connection gets through.'),
		_('Find the device with the most connections (Status → Realtime Graphs → Connections), and raise the limit.') ];
	case 'R5': return [ _('Addresses work, names do not: the router\'s DNS service (dnsmasq) is not running.'),
		_('Start it again: /etc/init.d/dnsmasq restart.') ];
	case 'R6': return [ _('Addresses work, names do not: the DNS servers the router asks do not answer.'),
		_('Set other DNS servers on the WAN interface.') ];
	case 'R7': return [ _('The router\'s clock is wrong, so names and secure pages fail.'),
		_('Repair the time synchronisation (System → System → Time Synchronization).') ];
	case 'R8': return [ _('Only one device has no Internet, the others do: most likely that device.'),
		_('Connect it again, then check its address and its DNS settings.') ];
	case 'R9': return [ _('Only devices on Wi-Fi have no Internet, those on a cable do: most likely the Wi-Fi.'),
		_('Check the signal and the channel, then restart the Wi-Fi.') ];
	case 'R10': return [ _('Only what is behind the second router has no Internet: most likely the connection between the routers.'),
		_('Check the cable between them, the port and its VLANs.') ];
	case 'R11': return [ _('Another device at home gives out addresses too: a second router or server.'),
		_('Switch the DHCP server off in that device.') ];
	case 'R12': return [ _('The router has no free addresses left for the devices at home.'),
		_('Make the DHCP range of the LAN larger (Network → Interfaces → LAN → DHCP Server).') ];
	case 'R13': return [ _('The router has Internet, but many devices at home get no answer. Why cannot be told yet.'),
		_('Switch offloading off for a while (Network → Firewall), then restart the firewall, and see which of them helps.') ];
	default: return [ _('Something is wrong, but the signs do not fit any known cause.'),
		_('Look at the first red layer below. Save the snapshot: with it the cause can be found later.') ];
	}
}

function answer(m) { return rule(m ? m.id : null)[0]; }

/* the advised step did not help twice: another one, by where the fault is */
function advice(m, side) {
	var t = rule(m ? m.id : null)[1];
	if (!m || !m.low) return t;
	return _('This did not help the last times: %s').format(t) + ' ' + (side === 'isp'
		? _('Next step: call the ISP with the report from this page.')
		: _('Next step: restart the router, and save the snapshot. If nothing helps, call the ISP with the report from this page.'));
}

function gradeText(g) {
	switch (g) {
	case 'P':  return _('confirmed');
	case 'PR': return _('probable');
	default:   return _('undetermined');
	}
}

function noteText(id, sig) {
	switch (id) {
	case 'Z1': return _('It began after an OpenWrt upgrade. A hint, no proof: try the previous version and compare (mind its known security holes).');
	case 'Z2': return typeof (sig || {}).z_change === 'string'
		? _('It began after a change: %s. A hint, no proof: put it back and compare.').format(sig.z_change)
		: _('It began after a change of a setting or a package. A hint, no proof: put it back and compare.');
	case 'Z3': return _('It was gone with the old version and came back with the new one: that change is the cause. Stay with the old one, and report it with this evidence.');
	case 'Z4': return _('It repeats in step with the DHCP lease: look at how the address is renewed.');
	case 'Z5': return _('It repeats at the same time of day: look at scheduled tasks on the router, and ask the ISP about its works.');
	case 'Z7': return (sig || {}).crc_ppm == null ? _('A few damaged frames were counted on the port towards the ISP (%d). Too few to be the reason.').format((sig || {}).crc_n || 0) : _('A few damaged frames were counted on the port towards the ISP (%d, %d in a million). Too few to be the reason.').format((sig || {}).crc_n || 0, (sig || {}).crc_ppm || 0);
	case 'Z8': return _('The link dropped %d× in the hour before, but not when this began.').format((sig || {}).flaps_h || 0);
	case 'Z6': return _('The router restarted by itself just before: check its power supply, temperature and memory.');
	default:   return id;
	}
}

/* o = where it comes from: a return too early for the step, or when outages end
 * by themselves anyway, is no proof (fix_sure in outage.uc) */
function fixedText(f, o) {
	if (o && (o.fix_sure === 0 || o.maybe))
		return _('possibly %s, not proven: outages end by themselves then too').format(fixedText(f));
	switch (f) {
	case 'wan_restart': return _('a restart of the WAN interface');
	case 'renew': return _('a renewed address (DHCP)');
	case 'arp':   return _('asking for the gateway again (ARP)');
	case 'vlan': case 'state': return _('putting the router\'s settings back');
	case 'port':  return _('switching the port off and on');
	case 'self':  return _('it came back by itself');
	default:      return _('not known');
	}
}

/* ------------------------------------------------------------ the layers */

function layerName(id) {
	switch (id) {
	case 'link':    return _('Cable');
	case 'port':    return _('Port');
	case 'vlan':    return _('VLAN');
	case 'gw':      return _('Gateway');
	case 'session': return _('Address');
	case 'route':   return _('Route');
	case 'beyond':  return _('ISP network');
	case 'nat':     return _('Firewall');
	case 'fwd':     return _('Passing on');
	case 'dns':     return _('Names (DNS)');
	case 'lan':     return _('Home network');
	case 'device':  return _('Device');
	default:        return id;
	}
}

function layerHelp(id) {
	switch (id) {
	case 'link':    return _('the cable between the router and the ISP\'s device');
	case 'port':    return _('does the router\'s port towards the ISP receive anything');
	case 'vlan':    return _('do Internet and TV arrive, each in its own part of the line');
	case 'gw':      return _('does the ISP\'s first router answer');
	case 'session': return _('the address and the login the ISP gives the router');
	case 'route':   return _('does the router know the way into the Internet');
	case 'beyond':  return _('what lies behind the ISP\'s first router');
	case 'nat':     return _('the rules that let the home network out');
	case 'fwd':     return _('does the router pass the traffic of the devices on');
	case 'dns':     return _('are names turned into addresses');
	case 'lan':     return _('Wi-Fi, cables and addresses at home');
	case 'device':  return _('a single device at home');
	default:        return '';
	}
}

function stText(s) { return s === 'ok' ? _('works') : s === 'bad' ? _('does not work') : _('no data'); }

/* ----------------------------------------------------------- the signals */

/* what was seen, with the value it had */
function sigText(n, s) {
	var v = (s || {})[n];
	switch (n) {
	case 'link':       return v === false ? _('no link on the port towards the ISP') : _('the link to the ISP\'s device is up');
	case 'others_up':  return v === false ? _('no other port has a link either') : _('other ports of the router have a link');
	case 'links_many': return v === false ? _('only this port lost its link') : _('several ports lost their link at once');
	case 'rebooted':   return v === false ? _('the router did not restart') : _('the router had just restarted');
	case 'flaps_h':    return _('the link dropped %d× in the last hour').format(v || 0);
	case 'flap_near':  return v === false ? _('the link did not drop then') : _('the link dropped just before it or while it lasted');
	case 'crc':        return v === false ? _('no damaged frames, or too few to matter') : (s && s.crc_ppm != null ? _('many damaged frames (CRC errors) while it lasts: %d in a million').format(s.crc_ppm) : _('many damaged frames (CRC errors) while it lasts: %d').format((s && s.crc_n) || 0));
	case 'speed_from': case 'speed': return s && s.speed_from ? _('the link fell from %d to %d Mbit/s').format(s.speed_from, s.speed) : _('the link runs at %d Mbit/s').format(v || 0);
	case 'half':       return v === false ? _('the link runs in full duplex') : _('the link runs in half duplex');
	case 'coll':       return v === false ? _('no collisions') : _('collisions are being counted');
	case 'silent':     return v === 'all' ? _('nothing arrives from the ISP on any part of the line') : v === 'wan' ? _('nothing arrives on the Internet part of the line')
		: v === 'tv' ? _('nothing arrives on the TV part of the line') : _('data arrives from the ISP');
	case 'lan_rx':     return v === false ? _('the home ports receive nothing either') : _('the home ports do receive');
	case 'stray':      return v > 0 ? _('%d single frames came in during the silence: the port was receiving').format(v) : _('not a single frame came in');
	case 'loop':       return v === 'back' ? _('loop test: the frame came back') : _('loop test: the frame did not come back');
	case 'loop_ref':   return v === false ? _('the loop test was never passed on this port') : _('the loop test was passed when the line was fine');
	case 'pc':         return v === false ? _('a computer on the ISP\'s cable got no connection') : _('a computer on the ISP\'s cable works');
	case 'cpu_rx_dead': return _('the router\'s processor gets no data from any port');
	case 'tx_timeout': return v === false ? _('no message about a hanging network chip') : _('the kernel reports “transmit queue timed out”');
	case 'outside':    return v === 'router' ? _('from outside: the router answers') : v === 'gw' ? _('from outside: only the ISP\'s gateway answers')
		: v === 'before' ? _('from outside: the ISP\'s gateway is silent, the hop before it answers') : _('from outside: not even the way into the ISP\'s network answers');
	case 'gw_out_usual': return v === false ? _('the gateway never answered from outside, so that proves nothing') : _('the gateway usually answers from outside');
	case 'isp_changed': return _('changed at the ISP: %s').format(changedText(v));
	case 'tv':         return v === false ? _('nothing arrives for TV') : _('TV data arrives');
	case 'wan_rx':     return v === false ? _('nothing arrives on the Internet part of the line') : _('data arrives on the Internet part of the line');
	case 'lease_ok':   return v === false ? _('the address from the ISP has run out') : _('the address from the ISP is still valid');
	case 'gw_arp':     return v === false ? _('the ISP\'s gateway does not answer on the line (ARP)') : _('the ISP\'s gateway answers on the line (ARP)');
	case 'fixed_by':   return _('what brought it back: %s').format(fixedText(v));
	case 'prev':       return _('just before, the whole line was silent');
	case 'igmp_q':     return v === false ? _('the ISP does not ask about TV channels') : _('the ISP asks about TV channels');
	case 'ch_up':      return v === false ? _('the TV channel does not reach the router') : _('the TV channel reaches the router');
	case 'ch_dec':     return v === false ? _('the TV channel does not reach the decoder\'s port') : _('the TV channel reaches the decoder\'s port');
	case 'tv_bad':     return _('TV freezes');
	case 'tv_load':    return _('TV freezes only during a big download');
	case 'blink_both': return _('TV and Internet pause in the same second');
	case 'vlan_there': return v === false ? _('the VLAN is missing on the port towards the ISP') : _('the VLAN is on the port towards the ISP');
	case 'renew':      return v === 'ok' ? _('the address was renewed') : v === 'noreply' ? _('the ISP does not answer the request to keep the address')
		: v === 'notry' ? _('the router did not ask in time to keep the address') : _('the ISP refused to renew the address');
	case 'discover':   return v === 'ok' ? _('the ISP gives an address when asked anew') : _('the ISP gives no address when asked anew either');
	case 'ip_moves':   return _('a different address with every renewal');
	case 'stale_route': return _('a route of the old address is still there');
	case 'ip_odd':     return _('a different kind of address than usual');
	case 'web':        return v === false ? _('pages do not open from the router') : _('pages open from the router');
	case 'ppp':        return v === 'auth' ? _('PPPoE: login refused') : _('PPPoE: no answer from the server');
	case 'gw_lan':     return _('the ISP\'s gateway is seen on a home port');
	case 'mac_dup':    return _('two devices with the hardware address of the WAN port');
	case 'gw_ok':      return v === false ? _('the ISP\'s gateway does not answer') : _('the ISP\'s gateway answers');
	case 'lost':       return v === 'all' ? _('no server on the Internet answers') : v === 'one' ? _('one server does not answer, the others do')
		: v === 'some' ? _('some servers do not answer') : _('all servers used for the test answer');
	case 'trace_end':  return v === 'isp' ? _('the path ends inside the ISP\'s network') : _('the path ends beyond the ISP\'s network');
	case 'loss':       return v === false ? _('no data is lost') : _('data is lost on the way');
	case 'loss_hours': return _('it is lost at the same hours');
	case 'line':       return v === 'full' ? _('your line is full') : v === 'idle' ? _('your line is almost idle') : _('your line is partly used');
	case 'mtu_bad':    return v === false ? _('large packets get through') : _('large packets do not get through, small ones do');
	case 'v4':         return v === false ? _('IPv4 does not work') : _('IPv4 works');
	case 'v6':         return v === false ? _('IPv6 does not work') : _('IPv6 works');
	case 'wan_down':   return v === false ? _('the router itself has Internet') : _('the router itself has no Internet');
	case 'lan_fail':   return v === 'no' ? _('the devices at home have Internet') : v === 'one' ? _('one device has no Internet') : v === 'wifi' ? _('devices on Wi-Fi have no Internet')
		: v === 'behind' ? _('devices behind the second router have no Internet') : _('many devices at home have no Internet');
	case 'nat':        return v === false ? _('the rule that lets the home network out is missing') : _('the rule that lets the home network out is there');
	case 'fw':         return v === false ? _('the firewall\'s table is missing') : _('the firewall is loaded');
	case 'fw_err':     return _('the firewall reported an error');
	case 'old_stall':  return v === false ? _('long connections go on') : _('long connections stop after a while');
	case 'offload_ab': return _('works without offloading, not with it (%d×)').format(v || 0);
	case 'ct_full':    return v === false ? _('there is room in the table of connections') : _('the table of connections is full');
	case 'new_ok':     return v === false ? _('new connections fail') : _('new connections work');
	case 'by_ip':      return v === false ? _('a server cannot be reached by its address') : _('a server can be reached by its address');
	case 'by_name':    return v === false ? _('names are not found') : _('names are found');
	case 'dnsmasq':    return v === false ? _('the router\'s DNS service (dnsmasq) is not running') : _('the router\'s DNS service (dnsmasq) runs');
	case 'dns_srv':    return v === false ? _('the DNS servers do not answer') : _('the DNS servers answer');
	case 'clock_bad':  return v === false ? _('the clock is right') : _('the router\'s clock is wrong');
	case 'rogue_dhcp': return v === false ? _('no other device gives out addresses') : _('another device at home gives out addresses');
	case 'pool_full':  return v === false ? _('there are free addresses for the devices') : _('there are no free addresses for the devices');
	case 'stp_block':  return _('the port is blocked by the bridge (STP)');
	case 'port_ok':    return v === false ? _('the port is not set as in the configuration') : _('the port is set as in the configuration');
	case 'filter_blocks': return _('a filter blocks the traffic on this port');
	default:           return n;
	}
}

/* what is missing, and how to get it: '' = nothing the user could do */
function missText(n) {
	switch (n) {
	case 'loop':       return _('A test of the router\'s port: does a frame sent out come back? It tells the port from the line (it stops Internet and TV for about 15 s). It needs the isp-tester-tsmon package and a port that can do it.');
	case 'pc':         return _('A test with a computer: plug the ISP\'s cable into it and see whether it gets a connection. The ISP may want a new device to be registered, and a VLAN may have to be set on the computer.');
	case 'outside': case 'gw_out_usual': return _('A look from outside: does the ISP\'s gateway answer from the Internet? Use “Check from your phone over LTE”.');
	case 'stray':      return _('Whether single frames came in during the silence. This needs the isp-tester-tsmon package.');
	case 'renew': case 'discover': return _('Whether the ISP answers the router\'s request for an address. This needs the system log to be read (Settings).');
	case 'offload_ab': return _('A comparison with and without offloading. “Test the offloading” does it when a second router reports to this one; by hand: switch it off, watch for 10 minutes, switch it on again, twice.');
	case 'by_ip': case 'by_name': case 'web': return _('Whether addresses and names work: use the button “I have no Internet”.');
	case 'crc':        return _('The counter of damaged frames. This port or its driver does not give it.');
	case 'trace_end':  return _('Where the path ends. This needs mtr or traceroute on the router.');
	default:           return '';
	}
}

function changedText(list) {
	return (list || []).map(function(w) {
		switch (w) {
		case 'gw_mac': return _('the device that answers as the gateway');
		case 'dhcp':   return _('the server that gives the address');
		case 'igmp':   return _('the device that asks about TV channels');
		case 'lldp':   return _('the name the ISP\'s device gives itself');
		case 'lp':     return _('what the port on the other side can do');
		case 'ttl':    return _('the distance to the TV source');
		case 'hops':   return _('the path into the Internet');
		case 'ip':     return _('the kind of address');
		default:       return w;
		}
	}).join(', ') || '–';
}

/* ---------------------------------------------------------------- events */

function silentText(vl, all) {
	if (all || (vl || []).length > 1) return _('neither Internet nor TV');
	return (vl || [])[0] === 'tv' ? _('no TV, the Internet does arrive') : (vl || [])[0] === 'wan' ? _('no Internet, TV does arrive') : _('no Internet');
}

function cfgText(x) {
	var name;
	switch (x.k) {
	case 'openwrt': name = 'OpenWrt'; break;
	case 'kernel':  name = _('kernel'); break;
	case 'tester':  name = 'ISP Tester'; break;
	case 'pkgs':    name = _('package'); break;
	case 'offload': name = _('offloading'); break;
	default:        name = _('file');
	}
	return name + (x.n ? ' ' + x.n : '') + (x.own ? ' (' + _('by the tester itself') + ')' : '') + (x.from != null && x.to != null ? ' ' + x.from + ' → ' + x.to : '');
}

/* the events of an outage on the timeline; f = the view's formatters */
function eventText(e, f) {
	var d = e.d || {};
	switch (e.type) {
	case 'uplink_silent': return _('NOTHING ARRIVES FROM THE ISP on %s although the link is up: %s').format(d.dev || e.src, silentText(d.vl, d.all));
	case 'uplink_silent_ok': return _('Data arrives from the ISP on %s again after %s').format(d.dev || e.src, f.dur(d.dur)) +
		((d.back || []).length === 1 && (d.still || []).length ? ' · ' + (d.back[0] === 'tv' ? _('TV only, the Internet is still missing') : _('Internet only, TV is still missing')) : '') +
		(d.stray == null ? '' : d.stray > 0 ? ' · ' + _('%d single frames came in during the silence').format(d.stray) + ((d.stray_ts || []).length ? ' (' + d.stray_ts.slice(0, 5).map(f.time).join(', ') + (d.stray_ts.length > 5 ? ' …' : '') + ')' : '')
			: ' · ' + _('not a single frame came in during the silence'));
	case 'uplink_gap':    return _('Nothing arrived from the ISP on %s for %s, in the middle of steady traffic').format(d.dev || e.src, f.dur(d.secs)) + (d.n > 1 ? ' (' + _('%d×').format(d.n) + ')' : '');
	case 'wan_dhcp':      return (d.why === 'ip' ? _('The ISP gave the router a different address') : d.why === 'nak' ? _('The ISP REFUSED to renew the router\'s address (DHCP)')
		: d.why === 'notry' ? _('The time to renew the router\'s address passed and the router did not ask (DHCP)')
		: d.why === 'lost' ? _('The router\'s address ran out without a renewal (DHCP)') : _('The ISP does not answer the request to renew the router\'s address (DHCP)')) +
		(d.last ? ' · ' + _('last renewed %s').format(f.time(d.last)) : '');
	case 'wan_restarted': return d.who === 'user' ? _('The WAN interface was restarted by hand') : d.who === 'cron' ? _('The WAN interface was restarted by a scheduled task (cron)')
		: d.who === 'script' ? _('The WAN interface was restarted by a script') : d.who === 'tester' ? _('The WAN interface was restarted by ISP Tester')
		: d.who === 'netifd' ? _('The router restarted the WAN interface by itself') : _('The WAN interface was restarted');
	case 'outage_cause':  return (d.end ? _('Cause of the outage: %s') : _('What the router found: %s')).format(answer(d.unknown ? null : { id: d.id })) + ' (' + gradeText(d.unknown ? 'N' : d.g) + ')' +
		((d.also || []).length ? ' · ' + _('also: %s').format(d.also.map(function(i) { return rule(i)[0]; }).join(' ')) : '') +
		(d.end && d.fixed_by ? ' · ' + _('what brought it back: %s').format(fixedText(d.fixed_by, d)) : '');
	case 'lan_noinet':    return (d.who === 'wifi' ? _('THE ROUTER HAS INTERNET, DEVICES ON WI-FI DO NOT') : d.who === 'behind' ? _('THE ROUTER HAS INTERNET, DEVICES BEHIND THE SECOND ROUTER DO NOT')
		: _('THE ROUTER HAS INTERNET, DEVICES AT HOME DO NOT')) + ' · ' + _('%d attempts to %d servers without an answer').format(d.tries || 0, d.hosts || 0) + (d.dns ? ' · ' + _('names do not work either') : '');
	case 'lan_noinet_ok': return d.all_down ? _('Now the router has no Internet either (after %s): see the Internet outage').format(f.dur(d.dur)) : _('The devices at home have Internet again after %s').format(f.dur(d.dur));
	case 'isp_changed':   return _('Something changed on the ISP\'s side: %s').format(changedText(d.what));
	case 'cfg_changed':   return _('Changed on the router: %s').format((d.list || []).map(cfgText).join(', ') || '–');
	case 'path_mtu':      return _('Large packets do not get through; the largest that does has %s bytes – some pages may hang').format(d.mtu != null ? d.mtu : '?') +
		(d.mss != null ? ' · ' + _('set MTU %s, MSS %s').format(d.mtu != null ? d.mtu : '?', d.mss) : '');
	case 'path_mtu_ok':   return _('Large packets get through again');
	case 'offload_stall': return _('Long connections stop after the router speeds them up (offloading): %d').format(d.n || 0);
	case 'rogue_dhcp':    return _('Another device on port %s gives out addresses too – devices at home may lose the Internet').format(d.port || e.src);
	case 'dhcp_pool':     return _('No free addresses left for the devices at home');
	case 'wan_fix':       return _('Automatic repair: %s').format(fixStep(d.step)) + ' · ' + (d.ok == null ? _('result not known') : d.ok ? (d.maybe ? _('the Internet came back, but perhaps not because of it') : _('it helped')) + (d.s != null ? ' (' + _('after %d s').format(d.s) + ')' : '') : _('it did not help'));
	case 'loop_test':     return _('Loop test of %s: %s').format(d.dev || e.src, d.res === 'back' ? _('the frame came back, the port works') : d.res === 'lost' ? _('the frame did not come back')
		: d.res === 'unsup' ? _('this port cannot do it') : _('it could not be done')) + (d.healthy ? ' · ' + _('on a line that works, for comparison') : '');
	case 'net_sim':       return d.op === 'end' ? _('Simulated Internet outage, over: %s').format(simVerdict(d)[1]) + ' · ' + simVerdict(d)[2]
		: _('Simulated Internet outage: %s').format(d.kind === 'port' ? _('the port towards the ISP is off') : _('nothing gets in from the Internet'));
	case 'offload_test':  return _('Offloading test: %s').format(d.res === 'offload' ? _('works without it, not with it') : d.res === 'same' ? _('no difference') : _('it could not be done')) + (d.n ? ' (' + _('%d×').format(d.n) + ')' : '');
	default:              return e.type;
	}
}

function fixStep(s) {
	switch (s) {
	case 'arp':     return _('asked for the gateway again');
	case 'renew':   return _('asked for the address again');
	case 'state':   return _('put the router\'s settings back');
	case 'restart': return _('restarted the WAN interface');
	case 'port':    return _('switched the port towards the ISP off and on');
	default:        return _('not known');
	}
}

/* -------------------------------------------------------------- the card */

function firstBad(layers) {
	return (layers || []).filter(function(l) { return l.st === 'bad'; })[0] || null;
}

function headText(o) {
	switch (o.kind) {
	case 'lan':     return _('The router has Internet, the devices at home do not');
	case 'partial': return _('The Internet works only in part');
	case 'silent':  return _('No TV from the ISP');
	default:        return _('No Internet');
	}
}

/* the layers, from the ISP's cable to the device */
function groups() {
	return [ [ _('Line to the ISP'), [ 'link', 'port', 'vlan', 'gw' ] ], [ _('Internet'), [ 'session', 'route', 'beyond' ] ],
		[ _('Router'), [ 'nat', 'fwd', 'dns' ] ], [ _('Home'), [ 'lan', 'device' ] ] ];
}

/* the 12 layers; one touched shows its evidence below. ui.layer is kept over
 * the page's refresh every 5 s */
function strip(o, sig, keep, redraw) {
	var sel = (o.layers || []).filter(function(l) { return l.id === keep.layer; })[0];
	return E('div', {}, [
		E('div', { 'class': 'ispt-groups' }, groups().map(function(g) {
			var ls = (o.layers || []).filter(function(l) { return g[1].indexOf(l.id) >= 0; });
			return !ls.length ? '' : E('div', { 'class': 'ispt-group' }, [ E('b', {}, g[0]) ].concat(ls.map(function(l) {
				return E('button', { 'type': 'button', 'class': (l.st || 'none') + (sel === l ? ' sel' : ''), 'title': layerHelp(l.id), 'aria-pressed': sel === l ? 'true' : 'false',
					'aria-label': layerName(l.id) + ': ' + stText(l.st), 'click': function() { keep.layer = (keep.layer === l.id) ? null : l.id; redraw(); } },
				[ E('i', {}, l.st === 'ok' ? '✓' : l.st === 'bad' ? '✕' : '–'), E('span', {}, layerName(l.id)) ]);
			})));
		})),
		sel ? E('div', { 'class': 'ispt-lay', 'role': 'status' }, [
			E('strong', {}, layerName(sel.id) + ': ' + stText(sel.st)), ' – ' + layerHelp(sel.id) + '. ',
			sel.ev && sel.ev.length ? _('Evidence: %s.').format(sel.ev.filter(function(n) { return (sig || {})[n] != null; }).map(function(n) { return sigText(n, sig); }).filter(once).join('; ') || '–') : _('Nothing is known about it.')
		]) : E('div', { 'class': 'ispt-muted', 'style': 'font-size:.85em' }, _('✓ works · ✕ does not work · – no data. Touch one to see the evidence.'))
	]);
}

function once(v, i, a) { return a.indexOf(v) === i; }

function bullets(title, list) {
	return list.length ? E('div', {}, [ E('strong', {}, title), E('ul', {}, list.map(function(t) { return E('li', {}, t); })) ]) : '';
}

/* a folded part that stays open over the refresh */
function fold(keep, key, title, kids) {
	return E('details', { 'class': 'ispt-more', 'open': keep[key] ? '' : null, 'toggle': function(ev) { keep[key] = ev.target.open; } }, [ E('summary', {}, title) ].concat(kids));
}

function phaseList(list, f, now) {
	return (list || []).map(function(p) {
		return f.time(p.from) + ' – ' + (p.to ? f.time(p.to) : _('now')) + ' (' + f.dur((p.to || now) - p.from) + '): ' + answer(p.main) + (p.main ? ' (' + gradeText(p.main.g) + ')' : '');
	});
}

/* for, against, what is missing and how to get it */
function evidence(o, f, now, rep) {
	/* (a value that is not there any more is not guessed) */
	var sig = o.sig || {}, say = function(n) { return sig[n] == null ? null : sigText(n, sig); };
	var is = function(t, i, a) { return t && once(t, i, a); };
	/* (not a test that is not offered: the port was seen receiving, or gives no
	 * frame back even on a good line) */
	var miss = (o.miss || []).filter(function(n) {
		return !((n === 'loop' || n === 'pc') && (o.stray > 0 || sig.stray > 0)) && !(n === 'loop' && rep && rep.loop_ref === 0);
	}).map(missText).filter(function(t) { return t; }).filter(once);
	return [
		bullets(_('What speaks for it'), (o.pro || []).map(say).filter(is)),
		bullets(_('What speaks against it'), (o.con || []).map(say).filter(is)),
		o.main && o.main.g === 'P' ? '' : bullets(_('What is missing to be certain, and how to get it'), miss),
		o.stray > 0 && (o.stray_ts || []).length ? E('p', {}, _('Single frames came in at: %s').format(o.stray_ts.map(f.time).join(', '))) : '',
		(o.isp_changed || []).length ? E('p', {}, _('Changed at the ISP: %s').format(changedText(o.isp_changed))) : '',
		(o.phases || []).length > 1 ? bullets(_('Phases'), phaseList(o.phases, f, now)) : ''
	];
}

function patternText(p) {
	switch (p.k) {
	case 'hour':   return _('at the same time of day, about %s (%d×)').format(p.v, p.n);
	case 'every':  return _('at a steady distance of about %s h (%d×)').format(Math.round(p.v / 6) / 10, p.n);
	case 'renew':  return _('just after the address was renewed (%d×)').format(p.n);
	case 'change': return _('within a day after something was changed on the router (%d×)').format(p.n);
	case 'load':   return _('while the line was full (%d×)').format(p.n);
	case 'tv':     return _('together with a TV freeze (%d×)').format(p.n);
	default:       return p.k;
	}
}

function compareNode(c, f) {
	if (!c) return '';
	var per = function(s, k) { return s.days > 0 ? f.num(s[k] / s.days, 2) : '–'; };
	return E('div', {}, [
		E('strong', {}, _('Before and after the change: %s').format(cfgText({ k: c.k, n: c.n }))),
		E('p', {}, !c.enough
			? _('Too little data: at least 3 days are needed on both sides (now %s before, %s after).').format(f.num(c.before.days, 1), f.num(c.after.days, 1))
			: _('Outages a day: %s before, %s after. TV freezes a day: %s before, %s after. The same time is a hint, no proof.').format(
				per(c.before, 'outages'), per(c.after, 'outages'), per(c.before, 'freezes'), per(c.after, 'freezes')))
	]);
}

function showSnap(id, f) {
	return callSnap(id).then(function(r) {
		ui.showModal(_('Snapshot of the router, %s').format(f.time(id)), [
			E('p', {}, _('Addresses, MACs and VLAN numbers are masked. It can be attached to a report.')),
			E('pre', { 'class': 'ispt-snap' }, r && r.text ? r.text : _('This snapshot is no longer there.')),
			E('div', { 'class': 'right' }, [
				r && r.text ? E('button', { 'class': 'cbi-button cbi-button-action', 'click': function() { f.save('isp-tester-snapshot-' + id + '.txt', r.text); } }, _('Download')) : '', ' ',
				E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Close'))
			])
		]);
	});
}

function history(data, keep, f) {
	if (!data) return '';
	var list = (data.list || []).slice().reverse(), ch = (data.changes || []).slice().reverse(), pat = data.patterns || [], snaps = (data.snaps || []).slice().reverse();
	if (!list.length && !ch.length && !snaps.length) return '';
	return fold(keep, 'hist', _('History: %d outages, %d changes on the router').format(list.length, ch.length), [
		list.length ? E('div', { 'class': 'hist' }, E('table', { 'class': 'ispt-mini' }, [
			E('thead', {}, E('tr', {}, [ _('When'), _('How long'), _('Cause'), _('What brought it back') ].map(function(h) { return E('th', {}, h); }))),
			E('tbody', {}, list.slice(0, keep.all ? 50 : 10).map(function(o) {
				return E('tr', {}, [
					E('td', {}, f.time(o.from)),
					E('td', { 'data-l': _('How long') }, o.dur != null ? f.dur(o.dur) : o.to == null && data.running && o === list[0] ? _('still going on') : _('not known')),
					E('td', { 'data-l': _('Cause') }, answer(o.main) + ' (' + gradeText(o.main ? o.main.g : 'N') + ')' + ((o.phases || []).length > 1 ? ' · ' + _('%d phases').format(o.phases.length) : '')),
					E('td', { 'data-l': _('What brought it back') }, o.to != null ? fixedText(o.fixed_by, o) : '–')
				]);
			}))
		])) : E('p', {}, _('No outage so far.')),
		pat.length ? bullets(_('What the outages have in common (a hint, no proof)'), pat.map(patternText)) : '',
		compareNode(data.compare, f),
		ch.length ? bullets(_('Changes on the router'), ch.slice(0, 10).map(function(c) { return f.time(c.ts) + ' – ' + cfgText(c); })) : '',
		snaps.length ? E('div', {}, [ E('strong', {}, _('Snapshots')), E('div', { 'class': 'btns' }, snaps.map(function(s) {
			return E('button', { 'type': 'button', 'class': 'cbi-button', 'click': function() { return showSnap(s.id, f); } }, f.time(s.ts));
		})) ]) : ''
	]);
}

/* ------------------------------------------- the tests and the repair */

function actErr(e) {
	switch (e) {
	case 'ap':          return _('Not on an access point.');
	case 'tv_test':     return _('An IPTV test is running. Try again when it is over.');
	case 'busy':        return _('Another test or repair is running.');
	case 'no_tool':     return _('The isp-tester-tsmon package is missing.');
	case 'no_port':     return _('The port towards the ISP is not known.');
	case 'not_silent':  return _('Data arrives from the ISP, so there is nothing to test on the port.');
	case 'no_target':   return _('No server on the Internet is set for the ping.');
	case 'off':         return _('Offloading is switched off already.');
	case 'no_peer':     return _('No second router reports, or it gave no answer.');
	case 'not_running': return _('Monitoring is not running.');
	case 'no_net':      return _('The Internet does not work now.');
	case 'nft':         return _('The firewall did not take the rule.');
	default:            return _('It could not be done.');
	}
}

function act(op, confirm, res, kind) {
	return callAct(op, !!confirm, !!res, kind || '').then(function(r) {
		if (!r || !r.result) throw new Error(actErr(r && r.error));
	});
}

/* what is interrupted is said before anything starts */
function confirmAct(op, title, texts, go, kind, then) {
	var said = E('p', { 'class': 'ispt-warn-text' });
	ui.showModal(title, texts.map(function(t) { return E('p', {}, t); }).concat([ said, E('div', { 'class': 'right' }, [
		E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Cancel')), ' ',
		E('button', { 'class': 'cbi-button cbi-button-action', 'click': function() {
			return act(op, true, false, kind).then(function() { ui.hideModal(); if (then) then(); }, function(e) { said.textContent = e.message; });
		} }, go)
	]) ]));
}

function loopDialog(healthy, then) {
	confirmAct('loop', _('Test the port'), [
		healthy ? _('The router sends itself a few frames through its port towards the ISP. When they come back now, while the line works, the same test can later tell a fault of the port from a fault of the line.')
			: _('The router sends itself a few frames through its port towards the ISP. When they come back, the port works and the fault is beyond it.'),
		_('This interrupts the Internet AND TV for about 15 seconds. It ends by itself and cannot be stopped.') +
			(healthy ? ' ' + _('Do not start it while somebody watches TV or is in a call.') : '')
	], _('Start, interrupt Internet and TV'), null, then);
}

function offloadDialog(then) {
	confirmAct('offload', _('Test the offloading'), [
		_('The second router opens a long connection through this one, with offloading and without it, each twice. When it stops only with offloading, that is the cause.'),
		_('It takes up to 10 minutes. Meanwhile pages and downloads may be slower at times; Internet and TV go on. Your settings are not changed: offloading comes back by itself, also when the test is stopped or fails.')
	], _('Start'), null, then);
}

/* hw: open connections go on in the chip and never pass the rule */
function simDialog(kind, r, hw, then) {
	confirmAct('sim', _('Simulate an outage'), [
		kind === 'port' ? _('The router switches its port towards the ISP off. The whole home has no Internet AND no TV.')
			: _('The router lets nothing in from the Internet. The whole home is offline; TV goes on.'),
		_('It ends as soon as the tester has said what it thinks is wrong, usually after one or two minutes, at most after 3. Everything comes back by itself, also when this page is closed or the router restarts.'),
		kind !== 'port' && hw ? _('Offloading in hardware is on: connections that are open already may go on. New ones do not open.') : '',
		r && r.watchdog ? _('Your own script “wan-watchdog” may take it for a real outage and restart the WAN meanwhile.') : '',
		_('It is marked as simulated in the timeline and counts in no statistics and no report. No message is sent.')
	].filter(function(t) { return t; }), kind === 'port' ? _('Start, interrupt Internet and TV') : _('Start, interrupt the Internet'), kind, then);
}

function pcDialog() {
	var said = E('p', {});
	var pick = function(res, label) {
		return E('button', { 'type': 'button', 'class': 'cbi-button', 'style': 'white-space:normal;height:auto', 'click': function() {
			return act('pc', false, res).then(function() { said.textContent = _('Noted. The card shows what follows from it in a moment.'); }, function(e) { said.textContent = e.message; });
		} }, label);
	};
	ui.showModal(_('Test with a computer'), [
		E('p', {}, _('When a computer gets a connection on the same cable, the router is most likely at fault. While the cable is out of the router, Internet and TV do not work at all.')),
		E('ol', {}, [
			E('li', {}, _('Switch the firewall of the computer on and its Wi-Fi off.')),
			E('li', {}, _('Unplug the ISP\'s cable from the router and plug it into the computer.')),
			E('li', {}, _('If the Internet comes in a VLAN here (see the WAN interface), set the same VLAN on the computer\'s network card. Without it the computer gets nothing even on a good line.')),
			E('li', {}, _('Wait a minute: does a web page open?')),
			E('li', {}, _('Plug the cable back into the router, and choose here what you saw.'))
		]),
		E('p', { 'class': 'ispt-muted' }, _('Some ISPs let only a registered device in. So “no connection” makes a fault at the ISP probable, but does not prove it.')),
		E('div', { 'class': 'ispt-choices' }, [ pick(true, _('The computer got a connection')), pick(false, _('The computer got no connection')) ]),
		said,
		E('div', { 'class': 'right' }, E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Close')))
	]);
}

function loopText(l, ref) {
	if (l.res === 'unsup') return _('Test of the port: this port cannot do it. Nothing was changed.');
	if (l.res === 'failed') return l.why === 'refused' ? _('Test of the port: the port did not switch to the test mode, so nothing was interrupted. The test does not work on this port.')
		: l.why === 'no_link' ? _('Test of the port: there is no link on it. Check the cable first.') : _('Test of the port: it could not be done.');
	if (l.healthy) return l.res === 'back'
		? _('Test of the port: it works on this router. In a later silence its result will mean something.')
		: _('Test of the port: the frames do not come back even on a good line, so this test says nothing on this router.');
	if (l.res === 'back') return _('Test of the port: the frames came back. The router\'s port works, the fault is beyond it.');
	return ref === 1 ? _('Test of the port: the frames did not come back, although they did on a good line. The router\'s port does not work.')
		: _('Test of the port: the frames did not come back. That proves nothing, because the test was never tried here on a good line.');
}

/* [ chip, its text, what was seen ]: did the monitor see what was done? The port
 * switched off is the cable's layer, a line that lets nothing in any one between
 * the port and the ISP's network */
function simVerdict(x) {
	var back = x.back != null ? ' ' + _('Back %d s after the end.').format(x.back) : x.why ? '' : ' ' + _('The Internet did not come back within 5 minutes: look at the card above.');
	if (x.why && x.why !== 'stopped') return [ 'unknown', _('not done'), actErr(x.why) ];
	if (x.seen == null) return x.why === 'stopped' ? [ 'unknown', _('stopped'), _('It was stopped before the tester could notice.') ]
		: [ 'problem', _('not noticed'), _('The tester did not notice the outage.') + back ];
	var seen = _('Noticed after %d s.').format(x.seen) + ' ';
	if (!x.main) return [ 'likely', _('noticed, no cause'), seen + (x.layer ? _('It breaks at: %s.').format(layerName(x.layer)) : _('The cause was not found.')) + back ];
	var right = (x.kind === 'port' ? [ 'link' ] : [ 'port', 'vlan', 'gw', 'session', 'route', 'beyond' ]).indexOf(x.main.layer) >= 0;
	return [ right ? 'ok' : 'likely', right ? _('recognized') : _('wrong cause'), seen + _('Its answer: %s').format(answer(x.main)) + back ];
}

function abText(a) {
	if (a.why) return _('Test of the offloading: no result. %s').format(actErr(a.why));
	if ((a.res || []).length < 4 || a.res.some(function(r) { return r !== 'ok' && r !== 'stall'; })) return _('Test of the offloading: no result, the test connection could not be opened every time.');
	return a.n >= 2 ? _('Test of the offloading: the connection stopped with it and went on without it, twice. Offloading is the cause.')
		: a.n === 1 ? _('Test of the offloading: it made a difference only once out of twice. That is not enough to blame it.')
		: _('Test of the offloading: no difference with and without it. It is not the cause.');
}

/* which of the tests would tell something now */
function offers(o, f) {
	var r = o.repair, n = o.now, s = (n ? n.sig : o.sig) || {}, no = { loop: false, ref: false, pc: false, offload: false };
	if (!r || r.run) return no;
	/* (single frames came in: the port receives, there is nothing left to ask) */
	var silent = !!n && n.kind === 'down' && s.silent === 'all' && !(n.stray > 0 || s.stray > 0);
	return {
		loop: silent && !!r.loop_tool && r.loop_ref !== 0,
		pc: silent,
		ref: !n && !!r.loop_tool && r.loop_ref == null && s.wan_down === false && s.link === true,
		offload: !!n && !!f.peer && (o.offload === 'sw' || o.offload === 'hw') && (s.old_stall === true || (!!n.main && /^R(2|13)$/.test(n.main.id)))
	};
}

function button(label, fn, main) {
	return E('button', { 'type': 'button', 'class': 'cbi-button' + (main ? ' cbi-button-action' : ''), 'click': fn }, label);
}

function stepsText(done) {
	return done.map(function(d) { return fixStep(d.step) + ' – ' + (d.ok ? _('it helped') : _('it did not help')); }).join('; ');
}

/* what runs, what came out, what stands in the way */
function repairNodes(o, f) {
	var r = o.repair, out = [], n = o.now, now = f.now();
	if (!r) return out;
	var since = n ? n.since : now - 3600, done = r.done || [];
	var line = function(t) { out.push(E('p', {}, t)); };
	var stop = function() { return act('stop').catch(function(e) { ui.addNotification(null, E('p', {}, e.message), 'error'); }); };
	if (r.on && r.watchdog)
		out.push(E('div', { 'class': 'ispt-note warn' }, E('div', {}, [
			E('span', { 'class': 't' }, _('Automatic repair is waiting: another script already restarts the WAN')),
			_('Two of them get in each other\'s way. Remove the line with “wan-watchdog” in System → Scheduled Tasks (/etc/crontabs/root). Until then automatic repair does nothing.')
		])));
	if (r.run === 'sim' && !f.tests) out.push(E('p', {}, [ E('strong', {}, _('A simulated outage is going on.')), ' ', button(_('Stop'), stop) ]));
	/* (on the tests tab the test itself says so) */
	else if (r.run === 'loop' && !f.tests) line(_('The port is being tested. Internet and TV are interrupted for about 15 seconds.'));
	else if (r.run === 'offload' && !f.tests) out.push(E('p', {}, [ _('The offloading is being tested: %d of 4 connections done.').format(r.ab_n || 0) + ' ', button(_('Stop'), stop) ]));
	else if (r.run === 'repair') out.push(E('p', {}, [ E('strong', {}, _('Automatic repair is running.')), ' ' + (r.step ? _('Now: %s.').format(fixStep(r.step)) + ' ' : '') + (done.length ? _('Before: %s.').format(stepsText(done)) + ' ' : ''), button(_('Stop'), stop) ]));
	/* (the list stays from the round before: only when it belongs here) */
	if (r.run !== 'repair' && done.length && r.done_ts >= since) line(_('Automatic repair: %s.').format(stepsText(done)));
	if (done.some(function(d) { return d.step === 'port'; }) && (r.run === 'repair' || r.done_ts >= since) || r.step === 'port')
		line(_('Switching the port off and on also resets the ISP\'s side of the cable. That it helped does not prove whose fault it was.') + ' ' +
			_('It can be done %d more times today.').format(r.port_left || 0));
	if (f.tests) return out;
	if (r.loop && r.loop.ts >= since && r.run !== 'loop') {
		line(loopText(r.loop, r.loop_ref));
		if (r.loop.link === -1) out.push(E('p', { 'class': 'ispt-warn-text' }, _('After the test the link did not come back. Unplug the ISP\'s cable and plug it in again; if that does not help, restart the router.')));
	}
	if (r.ab && r.ab.ts >= since && r.run !== 'offload') line(abText(r.ab));
	if (r.said && r.said.err && now - r.said.ts < 600) out.push(E('p', { 'class': 'ispt-warn-text' }, _('Not started: %s').format(actErr(r.said.err))));
	return out;
}

/*
 * o = state.outage, data = the answer of the ubus call "outage" (or null),
 * keep = what is open, kept by the page; f = { time, dur, num, save, now(),
 * side(id), peer (a second router reports), tests (the tests are below the card:
 * no buttons on it) }; redraw() draws the page again
 */
function renderCard(o, data, keep, f, redraw) {
	if (!o) return '';
	var now = f.now(), n = o.now, l = o.last, known = (o.layers || []).some(function(x) { return x.st; });
	var can = offers(o, f);
	var btns = f.tests ? '' : E('div', { 'class': 'btns' }, [
		E('button', { 'type': 'button', 'class': 'cbi-button cbi-button-action', 'click': function() { noInternet(); } }, _('I have no Internet')),
		n && n.kind === 'down' ? E('button', { 'type': 'button', 'class': 'cbi-button', 'click': function() { return lteDialog(); } }, _('Check from your phone over LTE')) : '',
		can.loop ? button(_('Test the port'), function() { loopDialog(false); }) : '',
		can.pc ? button(_('Test with a computer'), pcDialog) : '',
		can.offload ? button(_('Test the offloading'), offloadDialog) : ''
	]);

	if (n) {
		/* (a cause says itself where: "beyond the router's port" is not "at the port") */
		var bad = n.main ? null : firstBad(o.layers), side = f.side(n.main && n.main.id);
		var found = n.main || n.unknown;
		return E('div', { 'class': 'ispt-out l-' + (n.kind === 'partial' ? 'warn' : 'fail') }, [
			E('h3', {}, [ E('span', { 'class': 'ispt-dot ispt-' + (n.kind === 'partial' ? 'warn' : 'fail') }), E('span', { 'class': 't' }, headText(n)),
				n.sim ? E('span', { 'class': 'ispt-ograde' }, _('simulated')) : found ? E('span', { 'class': 'ispt-ograde' }, gradeText(n.main ? n.main.g : 'N')) : '' ]),
			E('p', {}, _('Since %s (%s).').format(f.time(n.since), f.dur(now - n.since)) + (bad ? ' ' + _('It breaks at: %s.').format(layerName(bad.id)) : '')),
			E('p', { 'class': 'why' }, found ? answer(n.main) : _('The router is still checking what is wrong.')),
			(n.also || []).map(function(a) { return E('p', {}, _('Also: %s').format(answer(a)) + ' (' + gradeText(a.g) + ') ' + rule(a.id)[1]); }),
			(n.notes || []).map(function(z) { return E('p', {}, noteText(z, n.sig)); }),
			found && !n.sim ? E('div', { 'class': 'do' }, [ E('strong', {}, _('What to do:')), ' ' + advice(n.main, side) ]) : '',
			repairNodes(o, f),
			strip(o, n.sig, keep, redraw),
			btns,
			fold(keep, 'ev', _('Evidence and details'), evidence(n, f, now, o.repair)),
			history(data, keep, f)
		]);
	}

	var recent = l && l.to && now - l.to < 86400, ill = firstBad(o.layers);
	/* (a restart of the monitor forgets the last one, the journal does not) */
	var past = ((data && data.list) || []).filter(function(x) { return x.kind !== 'partial' && x.to != null; }).pop();
	var last = l && l.to ? l : past ? { since: past.from, to: past.to, dur: past.dur } : null, st = !known ? 'unknown' : ill ? 'warn' : 'ok';
	return E('div', { 'class': 'ispt-out l-' + st }, [
		E('div', { 'class': 'ispt-hero' }, [ E('span', { 'class': 'ispt-dot ispt-' + st }), E('div', {}, [
			E('div', { 'class': 'big' }, !known ? _('Internet: no data yet') : ill ? _('Internet works, but one layer reports a problem: %s').format(layerName(ill.id)) : _('Internet works')),
			known && !recent ? E('div', { 'class': 'ispt-muted' }, last ? _('Last outage: %s, %s.').format(f.time(last.since), f.dur(last.dur != null ? last.dur : last.to - last.since)) : data ? _('No outage recorded.') : '') : ''
		]) ]),
		recent ? E('div', {}, [
			E('p', {}, _('Last outage: %s – %s, %s.').format(f.time(l.since), f.time(l.to), f.dur(l.dur != null ? l.dur : l.to - l.since)) + ' ' + _('What brought it back: %s.').format(fixedText(l.fixed_by, l)) +
				(l.back_first === 'tv' ? ' ' + _('TV came back first.') : l.back_first === 'wan' ? ' ' + _('The Internet came back first.') : '')),
			E('p', { 'class': 'why' }, [ answer(l.main) + ' ', E('span', { 'class': 'ispt-ograde' }, gradeText(l.main ? l.main.g : 'N')) ]),
			(l.phases || []).length > 1 ? bullets(_('Phases'), phaseList(l.phases, f, now)) : '',
			E('div', { 'class': 'do' }, [ E('strong', {}, _('If it happens again:')), ' ' + advice(l.main, f.side(l.main && l.main.id)) ])
		]) : '',
		repairNodes(o, f),
		strip(o, o.sig || {}, keep, redraw),
		btns,
		recent ? fold(keep, 'ev', _('Evidence and details'), evidence(Object.assign({}, l, { phases: [] }), f, now, o.repair).concat((l.notes || []).map(function(z) { return E('p', {}, noteText(z, l.sig)); }))) : '',
		history(data, keep, f)
	]);
}

/* ------------------------------------------------------- "I have no Internet" */

/* one address: 1 reached, 0 not, -1 the page itself may not try (its
 * Content-Security-Policy). The answer cannot be read (no-cors), that there is
 * one is enough. */
function reach(urls, ms) {
	return new Promise(function(done) {
		var left = urls.length, barred = false, over = false;
		var end = function(v) {
			if (over) return;
			over = true;
			clearTimeout(timer);
			document.removeEventListener('securitypolicyviolation', onCsp);
			done(v);
		};
		var onCsp = function() { barred = true; };
		var timer = setTimeout(function() { end(barred ? -1 : 0); }, ms);
		document.addEventListener('securitypolicyviolation', onCsp);
		urls.forEach(function(u) {
			fetch(u + '?' + Date.now(), { mode: 'no-cors', cache: 'no-store', credentials: 'omit', referrerPolicy: 'no-referrer' }).then(function() { end(1); }, function() {
				/* (the event of the policy comes just after the refusal) */
				if (!--left) setTimeout(function() { end(barred ? -1 : 0); }, 50);
			});
		});
	});
}

function browserText(ip, name) {
	if (ip < 0 || name < 0) return _('This page is not allowed to try it from your browser. Please try it by hand:');
	if (ip && name) return _('From this device both addresses and names work. If only one page or program fails, the fault is there.');
	if (ip) return _('From this device addresses work, but names do not: DNS.');
	if (name) return _('From this device names work. The test address did not answer, but the Internet does.');
	return _('From this device nothing on the Internet answers.');
}

function noInternet(then) {
	var out = E('div', {}, E('p', { 'class': 'spinning' }, _('Checking…')));
	var show = function(kids) {
		while (out.firstChild) out.removeChild(out.firstChild);
		kids.forEach(function(k) { if (k) out.appendChild(k); });
	};
	var t0 = Date.now(), res = { ip: -1, name: -1 };
	var tell = function() { return callNetResult(res.ip, res.name, Date.now() - t0); };
	/* typed in after the commands were run by hand */
	var ask = function(cmd, key) {
		var b = function(v, label) {
			return E('button', { 'type': 'button', 'class': 'cbi-button', 'click': function(ev) {
				res[key] = v;
				Array.prototype.forEach.call(ev.target.parentNode.querySelectorAll('button'), function(x) { x.style.outline = x === ev.target ? '2px solid currentColor' : ''; });
				return tell();
			} }, label);
		};
		return E('p', {}, [ E('code', {}, cmd), ' ', b(1, _('It answers')), ' ', b(0, _('It does not')) ]);
	};
	var byHand = function() {
		return E('div', {}, [ E('p', {}, _('On a computer open a command line, type these two commands, and choose what you saw:')), ask('ping 1.1.1.1', 'ip'), ask('nslookup openwrt.org', 'name') ]);
	};

	ui.showModal(_('I have no Internet'), [
		E('p', {}, _('The router takes a snapshot and checks its own connection. This page meanwhile tries from your device to reach 1.1.1.1, 8.8.8.8 and openwrt.org.')),
		out,
		E('div', { 'class': 'right' }, E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Close')))
	]);

	return callNetProblem().then(function(r) {
		var on = !!(r && r.result);
		if (then && on) then();
		return Promise.all([ reach([ 'https://1.1.1.1/', 'https://8.8.8.8/' ], 6000), reach([ 'https://openwrt.org/favicon.ico' ], 6000) ]).then(function(a) {
			res.ip = a[0]; res.name = a[1];
			return (on ? tell() : Promise.resolve()).then(function() {
				show([
					E('p', {}, browserText(res.ip, res.name)),
					on ? E('p', {}, _('The router now looks for the reason. The result appears at the top of the “Tests” tab within about a minute.'))
						: E('p', { 'class': 'ispt-warn-text' }, _('The router could not start its check: monitoring is not running.')),
					res.ip === 1 && res.name === 1 ? null : byHand()
				]);
			});
		});
	}).catch(function(e) {
		show([ E('p', { 'class': 'ispt-warn-text' }, _('The router did not answer: %s').format(e.message)), byHand() ]);
	});
}

/* -------------------------------------------------- the view from outside */

function lteDialog() {
	return callOutsideInfo().then(function(i) {
		i = i || {};
		var said = E('p', {});
		var pick = function(what, label) {
			return E('button', { 'type': 'button', 'class': 'cbi-button', 'style': 'white-space:normal;height:auto', 'click': function() {
				return callOutsideResult(what).then(function(r) {
					said.textContent = r && r.result ? _('Noted. The card shows what follows from it in a moment.') : _('Could not save it: monitoring is not running.');
				}, function(e) { said.textContent = _('The router did not answer: %s').format(e.message); });
			} }, label);
		};
		ui.showModal(_('Check from your phone over LTE'), [
			E('p', {}, _('From inside, a silent line always looks the same. From outside you can see how far the way to your home still works.')),
			E('ol', {}, [
				E('li', {}, [ _('Write these addresses down:'), ' ', i.cgnat || !i.ip ? '' : E('span', {}, [ _('your router'), ' ', E('code', {}, i.ip), ', ' ]), _('the ISP\'s gateway'), ' ', E('code', {}, i.gw || '–') ]),
				E('li', {}, _('Switch Wi-Fi off on the phone, so that it uses mobile data.')),
				E('li', {}, [ _('Open this page and ping both addresses, then run a traceroute to the gateway:'), ' ', E('a', { 'href': 'https://globalping.io', 'target': '_blank', 'rel': 'noopener noreferrer' }, 'globalping.io') ]),
				E('li', {}, _('Switch Wi-Fi on again, come back here and choose what answered.'))
			]),
			i.cgnat ? E('p', {}, _('Your router has no public address of its own (CGNAT), so it cannot be reached from outside: only the gateway counts.')) : '',
			E('p', { 'class': 'ispt-muted' }, _('That service learns the addresses you type in. Many routers do not answer pings from outside: a silent router alone means nothing, and neither does a gateway that never answers.')),
			E('div', { 'class': 'ispt-choices' }, [
				i.cgnat ? '' : pick('router', _('The router answers')),
				pick('gw', _('Only the gateway answers')),
				pick('before', _('The gateway is silent, the hop before it answers')),
				pick('none', _('Not even the way into the ISP\'s network answers'))
			]),
			said,
			E('div', { 'class': 'right' }, E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Close')))
		]);
	}).catch(function(e) {
		ui.addNotification(null, E('p', {}, _('The router did not answer: %s').format(e.message)), 'error');
	});
}

/* ------------------------------------------------------------ the report */

/* what was measured, without a judgement; '' = only the assessment */
function fact(id) {
	switch (id) {
	case 'M1': case 'M9': case 'M10': return _('The link was up. Nothing but single frames arrived from the ISP in any VLAN, while the home ports of the router worked.');
	case 'M2': case 'M5': return _('The link was up. Nothing arrived from the ISP in any VLAN, while the home ports of the router worked.');
	case 'M3': return _('The link was up. Nothing arrived from the ISP in any VLAN. A loop test of the router\'s port was passed at that time.');
	case 'T1': case 'T2': case 'T3': return _('TV data arrived, nothing arrived in the Internet VLAN. The DHCP lease was valid, the gateway did not answer ARP.');
	case 'T4': return _('Internet data arrived, nothing arrived in the TV VLAN, and there were no IGMP queries.');
	case 'L1': return _('DHCP renewals got no answer, a new request got an address.');
	case 'L3': return _('Data arrived in the VLAN, but neither a renewal nor a new DHCP request got an answer.');
	case 'L8': return _('Data arrived in the VLAN, but no PPPoE server answered.');
	case 'S1': return _('The gateway answered, no address beyond it did, and the traceroute ended inside the ISP\'s network.');
	default: return '';
	}
}

/* data = the answer of "outage"; x, row = the report's own helpers */
function report(data, from, to, x, row, f) {
	var list = ((data && data.list) || []).filter(function(o) { return o.kind !== 'partial' && o.from <= to && (o.to == null || o.to >= from); });
	if (!list.length) return '';
	var html = '<h2>' + x(_('Internet outages, one by one')) + '</h2>', hours = [];
	list.forEach(function(o) {
		var isp = f.side(o.main && o.main.id) === 'isp' || !o.main || o.main.g === 'N';
		var span = f.time(o.from) + ' – ' + (o.to != null ? f.time(o.to) : _('end not known'));
		if (o.kind !== 'lan' && isp) hours.push(span);
		var ph = (o.phases || []).length ? o.phases : [ { from: o.from, to: o.to, main: o.main } ];
		html += '<h3>' + x(span + (o.dur != null ? ' (' + f.dur(o.dur) + ')' : '')) + '</h3><table>' +
			ph.map(function(p) {
				var t = p.main ? fact(p.main.id) : '';
				return row(f.time(p.from) + ' – ' + (p.to != null ? f.time(p.to) : '?'), (t ? t + ' ' : '') + _('Assessment (%s): %s').format(gradeText(p.main ? p.main.g : 'N'), answer(p.main)));
			}).join('') +
			(o.stray > 0 ? row(_('Single frames received during the silence'), _('%d×').format(o.stray) + ((o.stray_ts || []).length ? ' · ' + o.stray_ts.map(f.time).join(', ') : '')) : '') +
			row(_('What brought it back'), o.to != null ? fixedText(o.fixed_by, o) : '–') +
			((o.isp_changed || []).length ? row(_('Different after the outage'), changedText(o.isp_changed)) : '') + '</table>';
	});
	html += '<p>' + x(_('What cannot be told from the router: whether it was a loss of power, a configuration or a device on the ISP\'s side. From inside, all of them look like silence.')) + '</p>';
	if (hours.length)
		html += '<p><b>' + x(_('Question to the ISP: what does your log show for the segment between your gateway and this customer\'s port at these times: %s?').format(hours.join('; '))) + '</b></p>';
	return html;
}

return baseclass.extend({
	CSS: CSS, load: callOutage, rule: rule, answer: answer, advice: advice, gradeText: gradeText, noteText: noteText, fixedText: fixedText, layerName: layerName, layerHelp: layerHelp,
	sigText: sigText, missText: missText, eventText: eventText, patternText: patternText, renderCard: renderCard, noInternet: noInternet, reach: reach,
	browserText: browserText, lteDialog: lteDialog, offers: offers, loopText: loopText, abText: abText, simVerdict: simVerdict, simDialog: simDialog, act: act, E: E, actErr: actErr, loopDialog: loopDialog, pcDialog: pcDialog, offloadDialog: offloadDialog, fact: fact, report: report
});
