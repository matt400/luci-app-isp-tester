'use strict';
'require view';
'require form';
'require tools.widgets as widgets';
'require rpc';
'require ui';
'require dom';
'require fs';
'require uci';
'require isp_tester.wizard as wizard';
'require isp_tester.tz as tz';
'require isp_tester.style as style';

var callTestNotify = rpc.declare({
	object: 'luci.isp_tester',
	method: 'test_notify',
	expect: { '': {} }
});

var callStatus = rpc.declare({
	object: 'luci.isp_tester',
	method: 'status',
	expect: { '': {} }
});

var callLabStatus = rpc.declare({
	object: 'luci.isp_tester',
	method: 'change_test_status',
	expect: { '': {} }
});

var callChannels = rpc.declare({
	object: 'luci.isp_tester',
	method: 'channels',
	expect: { channels: {} }
});

var callChannelsForget = rpc.declare({
	object: 'luci.isp_tester',
	method: 'channels_forget',
	expect: { '': {} }
});

/* sort "239.1.1.10" after "239.1.1.9" */
function ipKey(g) {
	return (g || '').split('.').map(function(x) { return ('00' + x).slice(-3); }).join('.');
}

/* a button whose request got no answer: said so (it did nothing, without a word) */
function noAnswer(e) {
	ui.addNotification(null, E('p', {}, [ _('The router did not answer the request.') + (e && e.message ? ' (' + e.message + ')' : '') ]), 'danger');
}

/* table of the names learned from the streams, with a button to forget them */
function renderLearned(db) {
	var groups = Object.keys(db || {}).sort(function(a, b) { return ipKey(a) < ipKey(b) ? -1 : 1; });
	var box = E('div', {});
	if (!groups.length) {
		box.appendChild(E('em', {}, _('No names found yet. They appear after a channel has been watched for a few seconds.')));
		return box;
	}
	var rows = groups.map(function(g) {
		var e = db[g];
		return E('tr', { 'class': 'tr' }, [
			/* name and provider come from the stream itself: text nodes, a
			 * plain string child would be put in as HTML */
			E('td', { 'class': 'td', 'style': 'font-family:monospace' }, [ g ]),
			E('td', { 'class': 'td' }, e.name ? [ e.name ] : E('em', {},
				e.why === 'no_sdt' ? _('no name in the stream') : _('not found'))),
			E('td', { 'class': 'td' }, [ e.provider || '' ]),
			E('td', { 'class': 'td' }, e.sid != null ? String(e.sid) : '')
		]);
	});
	box.appendChild(E('table', { 'class': 'table' }, [
		E('tr', { 'class': 'tr table-titles' }, [
			E('th', { 'class': 'th' }, _('Group')), E('th', { 'class': 'th' }, _('Name')),
			E('th', { 'class': 'th' }, _('Provider')), E('th', { 'class': 'th' }, _('Service ID'))
		])
	].concat(rows)));
	box.appendChild(E('button', { 'class': 'cbi-button cbi-button-reset', 'click': ui.createHandlerFn(null, function() {
		return callChannelsForget().then(function(r) {
			ui.addNotification(null, E('p', r && r.running
				? _('Learned names will be forgotten within one interval and read again from the streams.')
				: _('Learned names forgotten.')), 'info');
		}).catch(noAnswer);
	}) }, _('Forget learned names')));
	return box;
}

var callPushStatus = rpc.declare({
	object: 'luci.isp_tester',
	method: 'push_status',
	expect: { '': {} }
});

var callPushPubkey = rpc.declare({
	object: 'luci.isp_tester',
	method: 'push_pubkey',
	expect: { '': {} }
});

var callPushTest = rpc.declare({
	object: 'luci.isp_tester',
	method: 'push_test',
	expect: { '': {} }
});

var callPushNow = rpc.declare({
	object: 'luci.isp_tester',
	method: 'push_now',
	expect: { '': {} }
});

var PUSH_ERR = {
	no_target: _('Set the address and the user first, then Save & Apply.'),
	bad_host: _('The address is not valid.'),
	bad_user: _('The user name is not valid.'),
	bad_port: _('The port is not valid.'),
	bad_dir: _('The folder is not valid (letters, digits and . _ / ~ - only, no “..”).'),
	bad_key: _('The key path is not valid.'),
	no_dbclient: _('dbclient (package dropbear) is not installed.'),
	no_dropbearkey: _('dropbearkey (package dropbear) is not installed.'),
	keygen: _('The key could not be made.'),
	no_pubkey: _('The public key could not be read.'),
	login: _('Login failed. Add the public key to ~/.ssh/authorized_keys of that user on the other device.'),
	timeout: _('No answer from the other device – check the address, the port and that its SSH server is running.'),
	rpc: _('The router did not answer the request.'),
	send: _('Sending failed.'),
	busy: _('A transfer is running already.'),
	no_data: _('There is no data to send yet.'),
	tar: _('The files could not be packed.')
};

function pushError(r) {
	var t = (r && PUSH_ERR[r.error]) || _('Failed: %s').format((r && (r.error || r.out)) || '?');
	return (r && r.out && r.error !== 'script') ? t + ' (' + r.out + ')' : t;
}

function pushStatusText(st) {
	var l = st && st.last;
	if (!l) return _('Nothing sent yet.');
	var when = tz.format(l.done || l.ts, st.tz, LOCALE);
	/* on the router's clock, the one the times are of */
	var now = st.now || Date.now() / 1000;
	/* a send that was killed (reboot, dbclient's own 300 s limit) leaves
	 * "running" behind: the collector counts it as failed after 15 min, and
	 * so does this page instead of showing "Sending…" for good */
	if (l.state === 'running')
		return (now - (l.ts || 0) > 900) ? _('The last try was interrupted (%s).').format(when) : _('Sending…');
	if (l.ok)
		return _('Last sent: %s – %s (%d kB) to %s.').format(when, l.name, Math.round((l.size || 0) / 1024), l.host || '?');
	return _('Last try failed (%s): %s').format(when, pushError({ error: l.err, out: l.out }));
}

/* the language set in LuCI (System → Language), for dates and numbers */
var LOCALE = (function() {
	var l = (document.documentElement.getAttribute('lang') || '').replace(/_/g, '-');
	if (!l || l === 'auto') return undefined;
	try { Intl.DateTimeFormat.supportedLocalesOf([ l ]); return l; } catch (e) { return undefined; }
})();

/* ask push_status every 2 s until done() says so or the time is up */
function waitPush(done, secs) {
	var until = Date.now() + secs * 1000;
	return new Promise(function(resolve) {
		var step = function() {
			callPushStatus().then(function(st) {
				if (done(st) || Date.now() > until) resolve(st);
				else window.setTimeout(step, 2000);
			}, function() {
				if (Date.now() > until) resolve(null);
				else window.setTimeout(step, 2000);
			});
		};
		window.setTimeout(step, 1500);
	});
}

/* public key, test and "send now"; they use the saved settings */
function renderPush() {
	var status = E('div', { 'style': 'margin:.4em 0' }, _('Loading…'));
	/* the result of "Test the login" stays here, not only in a notification */
	var test = E('div', { 'style': 'margin:.4em 0;font-weight:bold' });
	var key = E('textarea', { 'readonly': 'readonly', 'rows': 3, 'style': 'width:100%;font-family:monospace;display:none' });
	var refresh = function() {
		return callPushStatus().then(function(st) { status.textContent = pushStatusText(st); },
			function() { status.textContent = _('No answer from the router.'); });
	};
	/* the text may hold what the other device's SSH answered: a text node */
	var note = function(text, cls) { ui.addNotification(null, E('p', {}, [ text ]), cls); };

	refresh();

	return E('div', { 'class': 'cbi-value' }, [
		E('label', { 'class': 'cbi-value-title' }, _('Key and transfer')),
		E('div', { 'class': 'cbi-value-field' }, [
			E('div', { 'class': 'cbi-value-description' }, _('Save & Apply the settings first, then add the public key to <code>~/.ssh/authorized_keys</code> of the user on the other device. The first login also trusts that device\'s host key; a changed one is refused.')),
			E('div', { 'style': 'display:flex;gap:.5em;flex-wrap:wrap;margin:.4em 0' }, [
				E('button', { 'class': 'cbi-button', 'click': ui.createHandlerFn(null, function() {
					return callPushPubkey().then(function(r) {
						if (r && r.result) { key.value = r.pubkey; key.style.display = ''; key.select(); }
						else note(pushError(r), 'danger');
					}, function(e) { note(pushError({ error: 'rpc', out: e && e.message }), 'danger'); });
				}) }, _('Show the public key')),
				E('button', { 'class': 'cbi-button cbi-button-action', 'click': ui.createHandlerFn(null, function() {
					test.textContent = _('Logging in to the other device…');
					test.style.color = '';
					return callPushTest().then(function(r) {
						if (!r || !r.result) { test.textContent = ''; note(pushError(r), 'danger'); return; }
						var t0 = r.ts || 0;
						return waitPush(function(st) {
							return st && st.test && st.test.ts >= t0 && st.test.state !== 'running';
						}, 40).then(function(st) {
							var res = st && st.test && st.test.ts >= t0 && st.test.state !== 'running' ? st.test : { result: false, error: 'timeout' };
							test.textContent = res.result ? _('Login works.') : pushError(res);
							test.style.color = res.result ? 'var(--ispt-ok-text)' : 'var(--ispt-fail-text)';
							note(test.textContent, res.result ? 'info' : 'danger');
						});
					}, function(e) {
						test.textContent = '';
						note(pushError({ error: 'rpc', out: e && e.message }), 'danger');
					});
				}) }, _('Test the login')),
				E('button', { 'class': 'cbi-button cbi-button-apply', 'click': ui.createHandlerFn(null, function() {
					return callPushNow().then(function(r) {
						if (!r || !r.result) { note(pushError(r), 'danger'); return; }
						var t0 = r.ts || 0;
						status.textContent = _('Sending…');
						/* the result of this send: asked before push.sh had noted its
						 * start, the one before it was shown as the result */
						return waitPush(function(st) { return st && st.last && st.last.ts >= t0 && st.last.state !== 'running'; }, 300).then(function(st) {
							status.textContent = st ? pushStatusText(st) : _('No answer from the router.');
						});
					}, function(e) { note(pushError({ error: 'rpc', out: e && e.message }), 'danger'); });
				}) }, _('Send now'))
			]),
			test,
			key,
			status
		])
	]);
}

/* the querier script's errors (querier-gen.uc) */
function querierErr(e) {
	switch (e) {
	case 'no_vlan':        return _('the IPTV VLAN is not set');
	case 'no_bridge':      return _('the bridge of the IPTV VLAN was not found');
	case 'no_upstream':    return _('the port towards the ISP was not found – set it under IPTV (advanced options)');
	case 'no_bridge_tool': return _('the bridge command is missing: install ip-bridge');
	case 'write_failed':   return _('the file cannot be written');
	case 'backup_failed':  return _('your script cannot be backed up, so it was not replaced');
	case 'no_ip_full':     return _('the ip command of busybox knows no bridge options: install ip-full');
	case 'no_vlan_snooping': return _('the kernel or ip-full is too old for per-VLAN IGMP snooping (OpenWrt 23.05 or newer needed)');
	case 'apply_failed':   return _('the script did not work when it was run (see the system log, tag iptv-querier)');
	default:               return e;
	}
}

/* the steps of the script that failed (querier-gen.uc: st.failed) */
function querierFailed(list) {
	var t = { vlan_snooping: _('per-VLAN snooping'), querier: _('the router\'s querier'), router_port: _('the port towards the ISP as a router port'),
		others: _('snooping off in the other VLANs'), filter: _('the IGMP query filter (kmod-nft-bridge installed?)') };
	return (list || []).map(function(x) { return t[x] || x; }).join(', ');
}

/* tvport-gen.uc's errors */
function tvportErr(e) {
	switch (e) {
	case 'no_ports':       return _('only the port towards the ISP was chosen, and it is never set');
	case 'no_vlan':        return _('the IPTV VLAN is not set (IPTV tab)');
	case 'no_bridge_tool': return _('the bridge command is missing (package ip-bridge)');
	case 'no_bridge':      return _('the bridge of the IPTV VLAN was not found');
	case 'not_ours':       return _('a script of the same name that ISP Tester did not write is in the way: /etc/hotplug.d/iface/98-iptv-tvport');
	case 'write_failed':   return _('the file cannot be written');
	case 'no_vlan_snooping': return _('the bridge has no per-VLAN IGMP snooping, so it does not look at this setting: choose “The ISP, the router as a backup” or “Only the router” under “IGMP querier” (they switch per-VLAN snooping on)');
	case 'apply_failed':   return _('the value could not be set (port not in the IPTV VLAN? see the system log, tag iptv-tvport)');
	default:               return e;
	}
}

/*
 * "Always feed TV to these ports": can it be chosen on this router? Only
 * with IGMP snooping on in the IPTV VLAN - without it every port gets all of
 * the VLAN's multicast anyway. 'on', 'off', or 'unknown' (no IPTV VLAN,
 * monitoring off). st = the collector's state
 */
function tvportMode(st) {
	var t = st && st.iptv, s = null;
	if (t && t.querier && t.querier.conf) s = t.querier.conf.snooping;
	if (s == null && t && t.tvport) s = t.tvport.snooping;
	if (s === 1 || s === '1') return 'on';
	if (s === 0 || s === '0') return 'off';
	return 'unknown';
}

/* may this port be chosen? Never the port towards the ISP (nor, while that is
 * not known, a "wan" port) and never the bridge; only a port of the IPTV VLAN
 * when its ports are known */
function tvportAllowed(st, dev) {
	var v = st && st.iptv && st.iptv.vlan;
	var up = v && v.upstream;
	if (!dev) return false;
	if (up ? dev === up : /^wan/.test(dev)) return false;
	if (v && v.bridge && dev === v.bridge) return false;
	if (v && Array.isArray(v.ports) && v.ports.length) return v.ports.indexOf(dev) >= 0;
	return true;
}

/* the list as it may be saved: null = fine, else { c: why, dev: the port }.
 * Without snooping on (mode not 'on') ports can only be taken off the list
 * (saved: the ports chosen before) */
function tvportCheck(st, mode, saved, list) {
	var up = st && st.iptv && st.iptv.vlan && st.iptv.vlan.upstream;
	for (var i = 0; i < list.length; i++) {
		var d = list[i];
		/* never, not even when it was saved before */
		if (up ? d === up : /^wan/.test(d)) return { c: 'uplink', dev: d };
		if (saved.indexOf(d) >= 0) continue;
		if (mode !== 'on') return { c: 'snooping', dev: d };
		if (!tvportAllowed(st, d)) return { c: 'port', dev: d };
	}
	return null;
}

/* what of the bridge differs from the chosen mode */
function diffText(d) {
	switch (d) {
	case 'vlan_snooping': return _('no per-VLAN snooping');
	case 'snooping':      return _('IGMP snooping off in the IPTV VLAN');
	case 'querier':       return _('the router\'s querier off');
	case 'version':       return _('another IGMP version');
	case 'router_port':   return _('the port towards the ISP is not a multicast router port');
	case 'filter':        return _('the IGMP query filter is missing (kmod-nft-bridge installed?)');
	case 'unreadable':    return _('cannot be read');
	default:              return d;
	}
}

/* -------------------------------------------- main router / access point */

/* what is not needed on an access point: [ section, option that switches it ].
 * The names are the ones kept in the uci list general.ap_keep */
var AP_PARTS = {
	wan:     [ 'wan', 'enabled' ],
	dns:     [ 'dns', 'enabled' ],
	igmpq:   [ 'iptv', 'igmp_query' ],
	querier: [ 'querier', 'mode' ],
	tvport:  [ 'tvport', 'ports' ]
};

/* the role is chosen by hand; anything but "ap" is the main router */
function roleNow(choice) {
	return choice === 'ap' ? 'ap' : 'main';
}

/* is this part switched on, with this value of its option? */
function apActive(part, value) {
	if (part === 'querier') return value === 'backup' || value === 'router';
	if (part === 'tvport') return (Array.isArray(value) ? value : String(value == null ? '' : value).split(/\s+/)).filter(Boolean).length > 0;
	return value === '1';
}

/* the value that switches it off */
function apOff(part) {
	return part === 'querier' ? 'off' : part === 'tvport' ? [] : '0';
}

/* general.ap_keep with this part put in or taken out */
function apKeep(list, part, on) {
	var out = list.filter(function(x, i) { return x !== part && list.indexOf(x) === i; });
	return on ? out.concat(part) : out;
}

/*
 * How a part is shown: null = as always (main router), else
 *   grey  not usable
 *   note  'on' = still switched on; 'pending' = switched off on this page, not
 *         saved yet; null = nothing to say (off, or unlocked by the user)
 * now, saved: the option's value on the page and in the config; open: shown
 * because a value in it stops the page from being saved
 */
function apView(role, keep, part, now, saved, open) {
	if (role !== 'ap') return null;
	if (keep.indexOf(part) >= 0) return { kept: true, grey: false, note: null };
	return { kept: false, grey: !open,
		note: apActive(part, now) ? 'on' : apActive(part, saved) ? 'pending' : null };
}

function apWhy(part) {
	switch (part) {
	case 'wan':     return _('Not needed on an access point: the main router has the Internet connection and watches it.');
	case 'dns':     return _('Not needed on an access point: the main router handles DNS and watches it.');
	case 'igmpq':   return _('Not needed on an access point: the main router watches the operator\'s queries.');
	case 'querier': return _('Not needed on an access point: the main router takes care of the queries. A second querier in the network can break TV.');
	default:        return _('Not needed on an access point: the main router is the place to set this.');
	}
}

/* the fields of a part: what is greyed. Of a section all of them, but not its
 * description; of the single option only the widget */
function apBody(map, part) {
	var p = AP_PARTS[part];
	return part === 'igmpq' ? map.findElement('id', 'cbid.isp_tester.' + p.join('.')) : map.findElement('id', 'cbi-isp_tester-' + p[0]);
}

function apInvalid(body) {
	return Array.prototype.some.call(body.querySelectorAll('.cbi-input-invalid, .cbi-value-error'), function(n) { return !n.closest('.hidden'); });
}

/*
 * Lock or unlock the parts, from the page as it is now. Called after every
 * drawing of the map (also after a save) and every change of a value, so
 * nothing has to be remembered but map.apOpen. The widgets are not disabled:
 * LuCI reads and saves them as always, a locked value is saved unchanged.
 */
function apApply(map) {
	var sel = map.lookupOption('role', 'general');
	var role = roleNow(sel && sel[0].formvalue('general'));
	var keep = L.toArray(uci.get('isp_tester', 'general', 'ap_keep'));
	var focus = document.activeElement && document.activeElement.id;

	Object.keys(AP_PARTS).forEach(function(part) {
		var body = apBody(map, part);
		if (!body) return;
		var p = AP_PARTS[part], opt = map.lookupOption(p[1], p[0]);
		var saved = uci.get('isp_tester', p[0], p[1]);
		var v = apView(role, keep, part, opt && opt[0].formvalue(p[0]),
			saved != null ? saved : opt && opt[0].default, map.apOpen[part]);
		var old = map.root.querySelector('.ispt-ap[data-part="' + part + '"]');
		if (old) old.parentNode.removeChild(old);

		var grey = !!(v && v.grey);
		body.classList.toggle('ispt-locked', grey);
		body.toggleAttribute('inert', grey);
		/* a click on the option's title would still switch it */
		if (part === 'igmpq') body.parentNode.parentNode.classList.toggle('ispt-locked-title', grey);
		if (!v) return;

		var box = E('input', { 'type': 'checkbox', 'id': 'ispt-ap-' + part, 'disabled': map.readonly || null, 'change': function(ev) {
			var list = apKeep(L.toArray(uci.get('isp_tester', 'general', 'ap_keep')), part, ev.target.checked);
			if (list.length) uci.set('isp_tester', 'general', 'ap_keep', list);
			else uci.unset('isp_tester', 'general', 'ap_keep');
			apApply(map);
		} });
		box.checked = v.kept;
		var rows = [
			E('div', {}, apWhy(part)),
			E('label', {}, [ box, ' ', _('Enable anyway (at your own risk)') ])
		];
		if (v.note === 'on')
			rows.push(E('div', {}, [
				_('It is still on: it was left as it was. Switching it off takes effect after Save & Apply.'), ' ',
				E('button', { 'class': 'cbi-button cbi-button-neutral', 'disabled': map.readonly || null, 'click': function(ev) {
					ev.preventDefault();
					var el = opt[0].getUIElement(p[0]);
					el.setValue(apOff(part));
					/* setValue tells nobody: fields that depend on it, and this note */
					el.node.dispatchEvent(new CustomEvent('widget-change', { bubbles: true }));
				} }, _('Turn off'))
			]));
		else if (v.note === 'pending')
			rows.push(E('div', {}, _('It will be switched off after Save & Apply.')));
		if (map.apOpen[part] && apInvalid(body))
			rows.push(E('strong', {}, _('A value here is not valid: correct it, or the page cannot be saved.')));
		body.parentNode.insertBefore(E('div', { 'class': 'ispt-ap', 'data-part': part }, rows), body);
		/* drawn anew: the keyboard stays where it was */
		if (focus === box.id) box.focus();
	});
}

/* a value in a locked part stops the save: opened, so it can be corrected */
function apReveal(map) {
	Object.keys(AP_PARTS).forEach(function(part) {
		var body = apBody(map, part);
		if (body && body.classList.contains('ispt-locked') && apInvalid(body)) map.apOpen[part] = true;
	});
	apApply(map);
}

/* ------------------------------------------------- simple / advanced view */

/* fine-tuning that most users never need: hidden until "Show advanced
 * options" is ticked (kept per browser). The values still work when hidden */
var ADV_KEY = 'isp-tester.settings.advanced';

function advShown() {
	try { return window.localStorage.getItem(ADV_KEY) === '1'; } catch (e) { return false; }
}

function advSet(on) {
	try { window.localStorage.setItem(ADV_KEY, on ? '1' : '0'); } catch (e) {}
	document.querySelectorAll('.ispt-settings').forEach(function(n) { n.classList.toggle('ispt-simple', !on); });
}

function adv(o) {
	var render = o.render;
	o.render = function() {
		return Promise.resolve(render.apply(this, arguments)).then(function(node) {
			if (node && node.classList) node.classList.add('ispt-adv');
			return node;
		});
	};
	return o;
}

/* a value that does not pass its check is shown even in the simple view,
 * or Save would fail for a reason the user cannot see */
function advReveal() {
	if (document.querySelector('.ispt-adv .cbi-input-invalid, .ispt-adv .cbi-value-error'))
		advSet(true);
}

var CSS = '.ispt-simple .ispt-adv{display:none!important}' +
	'.ispt-advbar{display:flex;gap:1em;align-items:center;flex-wrap:wrap;margin:.5em 0 1em}' +
	'.ispt-need{display:block;margin-top:.3em;color:var(--ispt-warn-text)}' +
	'.ispt-need code{white-space:normal}' +
	'.ispt-reset{margin:1em 0 .5em;text-align:right}' +
	/* pointer-events: for browsers that do not know the inert attribute */
	'.ispt-locked{opacity:.45;pointer-events:none}' +
	'.ispt-locked-title>.cbi-value-title{pointer-events:none}' +
	'.ispt-ap{margin:.5em 0 .8em;padding:.5em .8em;border-left:3px solid var(--ispt-warn-line)}' +
	'.ispt-ap>*{margin:.2em 0}' +
	'.ispt-ap>label{display:block}';

/* a folder for the data the init script would refuse, null = fine */
function dataDirError(v) {
	v = (v || '').trim();
	if (!v) return null;
	if (v.charAt(0) !== '/') return _('A full path, beginning with “/”.');
	if (/\.\./.test(v)) return _('A path without “..”.');
	if (/^\/(tmp|var)(\/|$)/.test(v)) return _('This folder is in RAM: leave the field empty for that.');
	return null;
}

/* ----------------------------------------------------- missing packages */

/* what the deps call (rpcd) said; null = not known (an older backend) */
var DEPS = null;

/* a note under the option when what it needs is not installed */
function need(o, ok, pkgs, text) {
	if (!DEPS || ok) return o;
	o.description = (o.description ? o.description : '') + '<span class="ispt-need"><span class="ispt-i warn"></span>' +
		(text || _('Not installed – this part does not work without it:')) + ' <code>' +
		wizard.installCmd(DEPS, pkgs) + '</code></span>';
	return o;
}

/* collectd ping: the whole Internet part rests on it */
function collectdNote() {
	var c = DEPS && DEPS.collectd;
	if (!c) return '';
	var t = null;
	if (!c.installed || !c.ping)
		t = _('collectd with the Ping plugin is not installed – Internet loss and ping are not measured:') + ' <code>' +
			wizard.installCmd(DEPS, [ 'luci-app-statistics', 'collectd-mod-ping', 'collectd-mod-unixsock' ]) + '</code>';
	else if (!c.ping_on || !c.ping_hosts)
		t = _('The collectd Ping plugin is off or has no hosts: Statistics → Setup → Network plugins → Ping – enable it and add the ISP gateway and 1–2 far hosts (e.g. 1.1.1.1).');
	else if (c.ping_ops != null && c.ping_ops < 2)
		t = _('Fewer than two far ping targets of different operators: one server that is down itself looks like an Internet outage then. Add the ISP gateway and two servers, e.g. 1.1.1.1 and 8.8.8.8 (Statistics → Setup → Network plugins → Ping).');
	else if (!c.unixsock)
		t = _('Optional: enable the UnixSock plugin of collectd (package collectd-mod-unixsock) for live ping values.');
	return t ? '<span class="ispt-need"><span class="ispt-i warn"></span>' + t + '</span>' : '';
}

/* ------------------------------------------------------- restore defaults */

/*
 * "Restore defaults" of a tab: every option of these sections is removed
 * (so also the config-only fine-tuning) and the shipped values set again.
 * Kept: what identifies this router's setup (interfaces, VLAN, ports,
 * addresses, keys, tokens), what is switched on or off (a part the user had
 * switched off came back on), and the upgrade markers.
 */
var RESET = {
	general: [
		{ sid: 'general', set: { interval: '10', keep_h: '24' },
		  keep: [ 'enabled', 'role', 'ap_keep', 'logread', 'data_dir', 'wizard' ] },
		{ sid: 'system', set: { cpu_warn: '90', mem_warn: '10', conntrack_warn: '90' }, keep: [ 'enabled' ] }
	],
	wan: [
		{ sid: 'wan', set: { loss_warn: '5', loss_fail: '50', rtt_warn: '80', jitter_warn: '0', trace_cooldown: '600',
			bloat_ms: '30', bloat_load: '70', ra_after: '60', sfp_interval: '30', sfp_drop_db: '3' },
		  keep: [ 'enabled', 'trace', 'bloat', 'ipv6', 'sfp', 'interface', 'interface6', 'gateway', 'device', 'collectd_socket', 'rrd_dir', 'sfp_device', 'down_mbit', 'up_mbit', 'loss_warn_v2' ] },
		{ sid: 'dns', set: { warn_pct: '10', min_queries: '5', dump: '300' }, keep: [ 'enabled' ] }
	],
	iptv: [
		{ sid: 'iptv', set: { dec_silence: '40', dec_off: '600', min_kbps: '500', sample_interval: '1',
			stall_after: '2', idle_after: '60', off_after: '15', dip_pct: '40', svc_kbps: '3000',
			q_warn: '1', q_fail: '30', q_gap: '500', q_repeat: '3', df_warn: '100', out_check: '1', capture: '0' },
		  keep: [ 'enabled', 'vlan', 'upstream', 'device', 'direction', 'bridge', 'igmp_device', 'quality',
			'decoders', 'dhcp', 'igmp', 'igmp_query', 'names' ] }
	],
	ports: [
		{ sid: 'portq', set: { interval: '0', pause_warn: '0' }, keep: [] }
	],
	notify: [
		{ sid: 'notify', set: { min_level: 'err', cooldown: '300', lang: 'auto' },
		  keep: [ 'enabled', 'service', 'url', 'token', 'chat_id', 'lang_auto', 'tests' ] }
	]
};

function resetTab(tab, title) {
	var list = RESET[tab];
	ui.showModal(_('Restore defaults: %s').format(title), [
		E('p', {}, _('All thresholds and times of this tab, also the ones only set in the config file, go back to the defaults. Kept: interfaces, VLAN, ports, addresses, keys and what is switched on.')),
		E('p', {}, _('Changes not saved yet on this page are lost. The defaults are then waiting as unsaved changes: check them and press “Save & Apply”.')),
		E('div', { 'class': 'right' }, [
			E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Cancel')), ' ',
			E('button', { 'class': 'cbi-button cbi-button-negative', 'click': ui.createHandlerFn(null, function() {
				list.forEach(function(r) {
					var cur = uci.get('isp_tester', r.sid) || {};
					Object.keys(cur).forEach(function(k) {
						if (k.charAt(0) !== '.' && r.keep.indexOf(k) < 0 && !(k in r.set))
							uci.unset('isp_tester', r.sid, k);
					});
					Object.keys(r.set).forEach(function(k) { uci.set('isp_tester', r.sid, k, r.set[k]); });
				});
				return uci.save().then(function() { window.location.reload(); });
			}) }, _('Restore defaults'))
		])
	]);
}

/* the simple/advanced switch above the tabs; the map is drawn again after
 * a save, so it is put back each time */
function decorate(node) {
	node.classList.add('ispt-settings');
	node.classList.toggle('ispt-simple', !advShown());
	var box = E('input', { 'type': 'checkbox', 'id': 'ispt-adv', 'change': function(ev) { advSet(ev.target.checked); } });
	box.checked = advShown();
	var bar = E('div', { 'class': 'ispt-advbar' }, [
		E('label', { 'for': 'ispt-adv', 'style': 'display:flex;gap:.4em;align-items:center' }, [ box, _('Show advanced options') ]),
		E('span', { 'class': 'cbi-value-description', 'style': 'margin:0' },
			_('Thresholds and special cases. The defaults suit most connections.'))
	]);
	var tabs = node.querySelector('.cbi-map-tabbed');
	node.insertBefore(E('style', {}, style.CSS + CSS), node.firstChild);
	/* LuCI puts the tab menu right before the panes and, on a click, takes
	 * menu.nextElementSibling as the panes: the bar must go above the menu,
	 * never between the menu and the panes, or no tab can be opened */
	var menu = tabs && tabs.previousElementSibling;
	var anchor = (menu && menu.classList.contains('cbi-tabmenu')) ? menu : tabs;
	if (anchor) anchor.parentNode.insertBefore(bar, anchor);
	else node.appendChild(bar);
	return node;
}

/* switched on, the notifications need an address (or a token and a chat):
 * saved without one, nothing was ever sent and nothing said so */
function notifyNeeds(sid, value) {
	if (this.section.formvalue(sid, 'enabled') !== '1') return true;
	if (!value) return _('Needed to send notifications.');
	return (this.option === 'url' && !/^https?:\/\/[^ \t\n]+$/.test(value)) ? _('An address that begins with http:// or https://.') : true;
}

/* tabs of the settings page, in this order; sections are put into them by place() */
var TABS = [
	[ 'general',  _('General') ],
	[ 'wan',      _('Internet (WAN)') ],
	[ 'iptv',     _('IPTV') ],
	[ 'ports',    _('Ports') ],
	[ 'notify',   _('Notifications') ],
	[ 'more',     _('Integrations') ]
];

/* put a section into a tab; the tab name replaces the section title unless keepTitle */
function place(s, tab, keepTitle) {
	s.isptab = tab;
	if (!keepTitle) s.hidetitle = true;
	return s;
}

/*
 * Map that groups its sections into tabs (by s.isptab). The panes are built
 * here, before LuCI initialises the tab groups, so the last open tab is kept
 * after Save & Apply. A tab listed in RESET gets a "Restore defaults" button.
 */
var TabbedMap = form.Map.extend({
	/* ap_keep has no widget: "Reset" puts back what was loaded */
	load: function() {
		return this.super('load', arguments).then(L.bind(function(r) {
			this.apSaved = L.toArray(uci.get('isp_tester', 'general', 'ap_keep'));
			return r;
		}, this));
	},

	reset: function() {
		if (L.toArray(uci.get('isp_tester', 'general', 'ap_keep')).join(' ') !== this.apSaved.join(' ')) {
			if (this.apSaved.length) uci.set('isp_tester', 'general', 'ap_keep', this.apSaved);
			else uci.unset('isp_tester', 'general', 'ap_keep');
		}
		return this.super('reset', arguments);
	},

	renderContents: function() {
		return this.super('renderContents', arguments).then(decorate).then(L.bind(function(node) {
			/* the root node stays when the map is drawn again */
			if (!this.apOpen) node.addEventListener('widget-change', L.bind(function() { apApply(this); }, this));
			this.apOpen = {};
			apApply(this);
			return node;
		}, this));
	},

	renderChildren: function(tab_name) {
		return this.super('renderChildren', arguments).then(L.bind(function(nodes) {
			if (tab_name != null) return nodes;

			var kids = this.children.filter(function(c) { return !c.disable; });
			var panes = {};

			nodes.forEach(function(node, i) {
				var t = (kids[i] && kids[i].isptab) || TABS[0][0];
				(panes[t] = panes[t] || []).push(node);
			});

			return [ E('div', { 'class': 'cbi-map-tabbed' }, TABS.filter(function(t) {
				return panes[t[0]];
			}).map(function(t) {
				var pane = panes[t[0]].slice();
				if (RESET[t[0]])
					pane.push(E('div', { 'class': 'ispt-reset' }, E('button', { 'class': 'cbi-button cbi-button-reset',
						'click': function(ev) { ev.preventDefault(); resetTab(t[0], t[1]); } }, _('Restore defaults'))));
				return E('div', { 'data-tab': t[0], 'data-tab-title': t[1] }, pane);
			})) ];
		}, this));
	}
});

return view.extend({
	load: function() {
		return Promise.all([
			callChannels().catch(function() { return {}; }),
			callStatus().catch(function() { return {}; }),
			uci.load('isp_tester').catch(function() { return null; }),
			wizard.callDeps().catch(function() { return null; })
		]);
	},

	/* "Save & Apply" starts the monitor anew, and that is the end of a change
	 * that is being tried: said before, not after a day of measuring */
	handleSaveApply: function(ev, mode) {
		var self = this, go = function() { return self.super('handleSaveApply', [ ev, mode ]); };
		return callLabStatus().catch(function() { return {}; }).then(function(r) {
			if (!r || !r.running || !r.state || !r.state.run) return go();
			return new Promise(function(done) {
				ui.showModal(_('A change is being tried now'), [
					E('p', {}, _('Saving restarts the monitor. That ends the test: everything is put back, and the result is the one so far.')),
					E('div', { 'class': 'right' }, [
						E('button', { 'class': 'btn', 'click': function() { ui.hideModal(); done(); } }, _('Cancel')), ' ',
						E('button', { 'class': 'btn cbi-button-negative', 'click': function() { ui.hideModal(); done(go()); } }, _('Save and end the test'))
					])
				]);
			});
		});
	},

	/* a hidden advanced value that fails its check is shown, see advReveal */
	handleSave: function(ev) {
		var map = this.apMap;
		return this.super('handleSave', [ ev ]).catch(function(e) { advReveal(); apReveal(map); throw e; });
	},

	/* for an account that may only read */
	renderReadOnly: function(deps) {
		var set = (deps && deps.secrets) || {}, names = [
			[ 'notify_url', _('Address for notifications') ], [ 'notify_token', _('Bot token') ],
			[ 'peer_key', _('Shared key of the two routers') ], [ 'witness_url', _('Address of the outside witness') ]
		];
		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, _('ISP Tester – Settings')),
			E('div', { 'class': 'alert-message notice' }, _('This account may only look. The settings hold passwords and keys, so they are shown only to an account that may change them.')),
			E('ul', {}, names.map(function(n) { return E('li', {}, n[1] + ': ' + (set[n[0]] ? _('set') : _('not set'))); }))
		]);
	},

	render: function(data) {
		var m, s, o;
		if (typeof L !== 'undefined' && L.hasViewPermission && L.hasViewPermission() === false) {
			this.handleSave = this.handleSaveApply = this.handleReset = null;
			return this.renderReadOnly(data[3]);
		}
		var learned = data[0];
		var state = (data[1] && data[1].state) || {};
		DEPS = (data[3] && data[3].pm) ? data[3] : null;

		m = new TabbedMap('isp_tester', _('ISP Tester – Settings'),
			_('Changes are applied immediately after “Save & Apply”; the collector restarts, keeping the timeline and the charts.'));

		this.apMap = m;

		/* ---- general */
		s = m.section(form.NamedSection, 'general', 'general', _('General'));
		place(s, 'general');

		o = s.option(form.Flag, 'enabled', _('Enable monitoring'),
			_('Turns the whole package on or off, including start at boot. Can also be switched on the overview page.'));
		o.default = '1';
		o.rmempty = false;

		/* a change locks and unlocks the parts at once: apApply, called for
		 * every change on the page */
		o = s.option(form.ListValue, 'role', _('Router role'),
			_('On an access point (a second router behind the main one) the settings that only the main router needs are greyed out. Nothing is switched off by this.'));
		o.value('main', _('Main router'));
		o.value('ap', _('Access point (second router)'));
		o.default = 'main';
		o.rmempty = false;

		o = s.option(form.Value, 'interval', _('Sampling interval'), _('Seconds between measurements.'));
		/* whole seconds: the init script needs an integer for the watchdog */
		o.datatype = 'and(uinteger,range(2,300))';
		/* "08" as 8 */
		o.write = function(section_id, value) {
			return form.Value.prototype.write.call(this, section_id, String(+value));
		};
		o.placeholder = '10';
		adv(o);

		o = s.option(form.ListValue, 'keep_h', _('Keep measurements for'),
			_('How far back the measurements (CSV) and the report reach. Kept in RAM unless a folder is set below; 24 h at a 10 s interval is about 2 MB.'));
		o.value('6', _('6 hours'));
		o.value('12', _('12 hours'));
		o.value('24', _('24 hours'));
		o.value('48', _('48 hours'));
		/* another time set in the config file: offered too. Not in the list, the
		 * browser showed the first one, and saving anything on this page cut
		 * the measurements to 6 hours */
		var keepH = uci.get('isp_tester', 'general', 'keep_h');
		if (+keepH > 0 && [ '6', '12', '24', '48' ].indexOf(keepH) < 0) o.value(keepH, _('%d h').format(+keepH));
		o.default = '24';
		/* set before as a number of rows: shown in hours */
		o.cfgvalue = function(section_id) {
			var h = uci.get('isp_tester', section_id, 'keep_h');
			if (h != null) return h;
			var rows = +uci.get('isp_tester', section_id, 'max_samples'), iv = +(uci.get('isp_tester', section_id, 'interval') || 10);
			if (!(rows > 0)) return '24';
			var hh = rows * iv / 3600;
			return [ 6, 12, 24, 48 ].reduce(function(a, b) { return Math.abs(b - hh) < Math.abs(a - hh) ? b : a; }).toString();
		};
		o.write = function(section_id, value) {
			uci.unset('isp_tester', section_id, 'max_samples');
			return form.ListValue.prototype.write.apply(this, arguments);
		};

		o = s.option(form.Value, 'data_dir', _('Keep data on'),
			_('Optional folder on a USB stick (e.g. <code>/mnt/sda1</code>, mounted via System → Mount Points). <code>/tmp/isp-tester</code> becomes a link to it, so the timeline, history and CSV survive a reboot. Written: every event, the history once a minute, one CSV line per interval. Do not use the internal flash. Empty = RAM.'));
		o.placeholder = '/mnt/sda1';
		o.optional = true;
		/* what the init script does not take: it kept the data in RAM and said
		 * so only in the system log */
		o.validate = function(section_id, value) {
			return dataDirError(value) || true;
		};
		/* a space pasted with it: a folder that does not exist, the data stayed
		 * in RAM */
		o.write = function(section_id, value) {
			return form.Value.prototype.write.call(this, section_id, value.trim());
		};

		o = s.option(form.Flag, 'logread', _('Read the system log'),
			_('Turns messages of other services into timeline events: pppd (LCP echo timeouts, authentication, PPPoE discovery), udhcpc (lease lost), igmpproxy/mcproxy errors, kernel (network driver hang, connection table full, out of memory), dnsmasq (query limit).'));
		o.default = '1';
		o.rmempty = false;
		adv(o);

		o = s.option(form.DummyValue, '_wizard', _('Setup wizard'));
		o.render = function() {
			return E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Setup wizard')),
				E('div', { 'class': 'cbi-value-field' }, [
					E('button', { 'class': 'cbi-button cbi-button-action', 'click': function(ev) {
						ev.preventDefault();
						wizard.show();
					} }, _('Start')),
					E('div', { 'class': 'cbi-value-description' },
						_('Internet connection, IPTV VLAN and ports in three steps. Saves and applies at the end; changes not saved yet on this page are lost.'))
				])
			]);
		};

		/* ---- router load */
		s = m.section(form.NamedSection, 'system', 'system', _('Router load'),
			_('An overloaded router drops packets too. Only read from /proc to explain problems in the timeline; for graphs use Status → Realtime Graphs or luci-app-statistics.'));
		place(s, 'general', true);

		o = s.option(form.Flag, 'enabled', _('Watch router load'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'cpu_warn', _('CPU busy (%)'),
			_('Busiest core, two intervals in a row. Routing often saturates a single core. 0 disables.'));
		o.datatype = 'range(0,100)';
		o.placeholder = '90';
		adv(o);

		o = s.option(form.Value, 'mem_warn', _('Free RAM below (%)'), _('0 disables.'));
		o.datatype = 'range(0,100)';
		o.placeholder = '10';
		adv(o);

		o = s.option(form.Value, 'conntrack_warn', _('Connection table full (%)'),
			_('When the table is full, new connections fail. 0 disables.'));
		o.datatype = 'range(0,100)';
		o.placeholder = '90';
		adv(o);

		/* ---- WAN */
		s = m.section(form.NamedSection, 'wan', 'wan', _('Internet (WAN)'),
			_('Ping is not measured here but taken from collectd: install <code>luci-app-statistics</code> and <code>collectd-mod-ping</code>, enable the Ping plugin and add the ISP gateway and one or two far hosts (e.g. 1.1.1.1, 8.8.8.8). Enable the UnixSock plugin (<code>collectd-mod-unixsock</code>) for live values; without it the values are read from the RRD files and lag behind by the cache time.') + collectdNote());
		place(s, 'wan');

		o = s.option(form.Flag, 'enabled', _('Monitor Internet'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(widgets.NetworkSelect, 'interface', _('WAN interface'),
			_('Used to find the WAN device and the ISP gateway.'));
		o.nocreate = true;
		o.default = 'wan';

		o = s.option(form.Value, 'gateway', _('ISP gateway host'),
			_('Which of the collectd ping hosts is the ISP gateway. Empty = the gateway netifd reports for the WAN interface. Loss to the gateway points at the line / ISP access network; loss only to far hosts points at the ISP backbone.'));
		o.datatype = 'host';
		o.optional = true;
		adv(o);

		o = s.option(form.Value, 'loss_warn', _('Loss for warning (%)'));
		o.datatype = 'range(1,100)';
		o.placeholder = '5';
		adv(o);

		o = s.option(form.Value, 'loss_fail', _('Loss for fault (%)'));
		o.datatype = 'range(1,100)';
		o.placeholder = '50';
		adv(o);

		o = s.option(form.Value, 'rtt_warn', _('High latency (ms)'), _('0 disables the latency warning.'));
		o.datatype = 'uinteger';
		o.placeholder = '80';
		adv(o);

		o = s.option(form.Flag, 'ipv6', _('Watch IPv6'),
			_('Often IPv4 works and only IPv6 breaks – then pages hang for a while, because the browser tries IPv6 first. Logged from what odhcp6c reports to netifd: the DHCPv6 session, the delegated prefix (lost or changed) and the default route from the ISP\'s router advertisement. For the ping over IPv6 add one or two IPv6 hosts (e.g. <code>2606:4700:4700::1111</code>, <code>2001:4860:4860::8888</code>) to the collectd Ping plugin: when all of them fail while IPv4 targets answer, “IPv6 down” is logged.'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(widgets.NetworkSelect, 'interface6', _('IPv6 interface'),
			_('The DHCPv6 interface. Empty = <code>wan6</code>, or <code>wan_6</code> when IPv6 is set to automatic on the WAN interface.'));
		o.nocreate = true;
		o.optional = true;
		o.depends('ipv6', '1');
		adv(o);

		o = s.option(form.Flag, 'trace', _('Path snapshot at a loss'),
			_('When a loss starts (or the connection is down), one traceroute is run to a far target – <code>mtr</code> when installed (10 rounds, more precise), otherwise the busybox <code>traceroute</code>. The timeline then shows at which hop the loss starts and carries on to the destination: concrete proof for the ISP. Takes a few seconds, at most once every 10 minutes.'));
		o.default = '1';
		o.rmempty = false;
		need(o, !DEPS || DEPS.mtr || DEPS.traceroute, [ 'mtr-json' ]);

		o = s.option(form.Flag, 'bloat', _('Detect bufferbloat'),
			_('Compares the ping from collectd with the WAN traffic of the same interval: when the ping goes up only while the link is full, the lag is your own traffic filling a buffer (modem, ISP) – not an outage, and SQM fixes it. No speed test is run: the line speed is the highest rate seen, or the values below.'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Flag, 'sfp', _('Optical signal (SFP / ONT)'),
			_('When the WAN goes through an SFP module or an ONT in an SFP cage, read its RX / TX power and temperature (ethtool -m). A fall of the received power is a hard proof of a fault in the line. Shown only when the module answers; needs the ethtool package.'));
		o.default = '1';
		o.rmempty = false;
		need(o, DEPS && DEPS.ethtool !== false, [ 'ethtool' ]);

		o = s.option(form.Value, 'down_mbit', _('Download speed (Mbit/s)'), _('Of your plan. Empty = the highest rate seen.'));
		o.datatype = 'ufloat';
		o.optional = true;
		o.depends('bloat', '1');
		adv(o);

		o = s.option(form.Value, 'up_mbit', _('Upload speed (Mbit/s)'), _('Of your plan. Empty = the highest rate seen.'));
		o.datatype = 'ufloat';
		o.optional = true;
		o.depends('bloat', '1');
		adv(o);

		/* ---- why the Internet is gone */
		s = m.section(form.NamedSection, 'outage', 'outage', _('Cause of an outage'),
			_('When the Internet stops, the router checks layer by layer where it breaks: cable, port, VLAN, gateway, address, route, the ISP\'s network, firewall, DNS, home network. Unless “Repair by itself” is on, it only looks, and sends a few pings and one traceroute once something is wrong. The last 50 outages and changes are kept over a restart.'));
		place(s, 'wan', true);

		o = s.option(form.Flag, 'enabled', _('Find the cause of an outage'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Flag, 'repair', _('Repair by itself'),
			_('After 2 minutes without Internet the router tries, from the mildest step on, and waits up to a minute each time to see whether it helped:') +
			'<ol><li>' + _('ask for the ISP\'s gateway again (ARP),') + '</li><li>' + _('ask to keep the address (DHCP renewal),') + '</li><li>' +
			_('put back a missing VLAN or route, or restart the firewall when its rules are gone,') + '</li><li>' + _('restart the WAN interface (open connections break),') + '</li><li>' +
			_('only when nothing at all arrives from the ISP: switch its port off and on. <strong>This also interrupts TV</strong>, at most 6 times a day.') + '</li></ol>' +
			_('One round in 10 minutes at most. In a complete silence it first tests the port, if that test was tried before on a good line (Internet and TV off for about 15 s). Your settings are not changed. It does nothing during maintenance, or while a “wan-watchdog” script is in the scheduled tasks.'));
		o.default = '0';
		o.rmempty = false;
		o.depends('enabled', '1');

		o = s.option(form.Flag, 'witness', _('Witness from outside'),
			_('During a silence nothing can be seen from inside. A script on a machine of your own somewhere else (docs/witness in the source) checks your router and the ISP\'s gateway once a minute; its answers are fetched after the outage. <strong>That machine, and whoever runs it, learns the public address of your router.</strong> It makes no sense behind CGNAT, or when neither the router nor the gateway answers pings from the Internet.'));
		o.default = '0';
		o.rmempty = false;
		o.depends('enabled', '1');
		adv(o);

		o = s.option(form.Value, 'witness_url', _('Address of its answers'),
			_('Where the file written by the script can be fetched. Use a name that nobody can guess.'));
		o.placeholder = 'https://example.org/secret/witness.json';
		o.depends('witness', '1');
		o.rmempty = false;
		/* (the same check as the router's, so a value it ignores is refused here) */
		o.validate = function(id, v) {
			return /^https?:\/\/[A-Za-z0-9._~:/?&=%-]+$/.test(v || '') ? true : _('Enter an address that begins with http:// or https://');
		};
		adv(o);

		/* ---- DNS */
		s = m.section(form.NamedSection, 'dns', 'dns', _('DNS'),
			_('Pages that do not open while ping works are often DNS. No own test: dnsmasq\'s statistics are read – over ubus every interval (queries sent upstream, answered from the cache, unanswered), and per upstream server from the statistics dnsmasq writes to the system log on SIGUSR1 (queries sent, retried = no answer in time, failed = SERVFAIL/REFUSED, average latency). Only the WAN\'s servers are judged: the ones entered on the WAN interface (Network → Interfaces → wan → Advanced → Use custom DNS servers), or, when none are entered, the ones the ISP gives it.'));
		place(s, 'wan', true);

		o = s.option(form.Flag, 'enabled', _('Watch DNS'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'warn_pct', _('Unanswered for a warning (%)'),
			_('Share of the queries sent upstream within a minute that get no answer, and of retried/failed queries per server.'));
		o.datatype = 'range(1,100)';
		o.placeholder = '10';
		o.depends('enabled', '1');
		adv(o);

		/* ---- IPTV */
		s = m.section(form.NamedSection, 'iptv', 'iptv', _('IPTV'),
			_('Usually it is enough to enter the IPTV VLAN of your ISP. The bridge, the port towards the ISP and the decoder ports are then found automatically.'));
		place(s, 'iptv');

		o = s.option(form.Flag, 'enabled', _('Monitor IPTV'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'vlan', _('IPTV VLAN'),
			_('VLAN number of the IPTV service (e.g. <code>387</code>). For a VLAN that is only bridged to the decoders – no <code>eth1.387</code> or <code>br-lan.387</code> device on the router – the bitrate is read from the bridge\'s per-VLAN counters (they are switched on automatically) and the channels from the bridge\'s multicast table, separately for each decoder port. Leave empty to choose a device instead (advanced options).'));
		o.datatype = 'range(1,4094)';
		o.placeholder = '387';
		o.optional = true;

		o = s.option(widgets.DeviceSelect, 'upstream', _('Port towards the ISP'),
			_('VLAN mode only. Empty = detected (the bridge port of the VLAN that is not a switch or Wi-Fi port, e.g. <code>eth1</code>).'));
		o.noaliases = true;
		o.optional = true;
		adv(o);

		o = s.option(widgets.DeviceSelect, 'device', _('IPTV device'),
			_('Only when no VLAN is set: a device that carries only IPTV traffic (e.g. <code>eth1.387</code>) or the port the decoder is connected to. Watch TV and check that the bitrate on the overview matches.'));
		o.noaliases = true;
		o.optional = true;
		o.depends('vlan', '');
		adv(o);

		o = s.option(form.ListValue, 'direction', _('Measure'));
		o.value('rx', _('Incoming traffic (VLAN from the ISP)'));
		o.value('tx', _('Outgoing traffic (port towards the decoder)'));
		o.default = 'rx';
		o.depends('vlan', '');
		adv(o);

		o = s.option(widgets.DeviceSelect, 'bridge', _('Bridge for IGMP status'),
			_('Shows whether IGMP snooping and the querier are active on this bridge. In VLAN mode it is detected automatically.'));
		o.noaliases = true;
		o.optional = true;
		o.depends('vlan', '');
		adv(o);

		o = s.option(form.Value, 'min_kbps', _('Stream threshold (kbit/s)'),
			_('Below this the stream counts as stopped. An HD channel usually uses 4000–12000 kbit/s.'));
		o.datatype = 'range(1,100000)';
		o.placeholder = '500';
		adv(o);

		o = s.option(form.Value, 'stall_after', _('Freeze after (s)'),
			_('How long the bitrate must stay below the threshold to log a freeze. 2 s ignores single short gaps the decoder buffer hides.'));
		o.datatype = 'range(0,60)';
		o.placeholder = '2';
		adv(o);

		o = s.option(form.Flag, 'quality', _('Picture quality'),
			_('Counts lost packets (MPEG-TS continuity errors) in the IPTV stream – what a viewer sees as pixelation – continuously, every packet of the channel being watched. Needs the isp-tester-tsmon package.'));
		o.default = '0';
		o.rmempty = false;
		need(o, DEPS && DEPS.tsmon, [ 'isp-tester-tsmon' ]);

		o = s.option(form.Value, 'q_warn', _('Warn from (errors per minute)'),
			_('Lost-packet gaps within one minute that are logged. They turn the status yellow when more than one or two packets are lost, or when it happens again.'));
		o.datatype = 'min(1)';
		o.placeholder = '1';
		o.depends({ quality: '1' });
		adv(o);

		o = s.option(form.Value, 'q_fail', _('Fault from (errors per minute)'),
			_('Lost-packet gaps within one minute that are logged as a fault.'));
		o.datatype = 'min(1)';
		o.placeholder = '30';
		o.depends({ quality: '1' });
		adv(o);

		o = s.option(form.Value, 'q_repeat', _('Warn when repeated (gaps in 15 min)'),
			_('A single gap of one or two packets is only noted in the timeline. This many of them within 15 minutes turn the status yellow. 1 = each one.'));
		o.datatype = 'range(1,1000)';
		o.placeholder = '3';
		o.depends({ quality: '1' });
		adv(o);

		o = s.option(form.Value, 'df_warn', _('Delivery jitter from (ms)'),
			_('Delay Factor (MDI, RFC 4445): how late and bunched the IPTV packets arrive against the stream\'s own rate. This many milliseconds in at least two seconds of an interval, with no packet lost, is logged as delivery jitter. 0 = not judged.'));
		o.datatype = 'or(\'0\',range(20,5000))';
		o.placeholder = '100';
		o.depends({ quality: '1' });
		adv(o);

		o = s.option(form.Flag, 'out_check', _('After a freeze, also check what goes out to the decoders'),
			_('For 10 minutes after a freeze or a loss, and while a change is tried, the picture is counted at the decoders\' ports too. That tells a loss inside the router from one before it.'));
		o.default = '1';
		o.rmempty = false;
		o.depends({ quality: '1' });
		adv(o);

		o = s.option(form.Flag, 'capture', _('Keep the packets around a freeze'),
			_('Saves the headers of the 10 seconds before and after a loss as a PCAP file, without picture and sound (Tests → TV → “Where are the packets lost?”). Takes about 3 MB of memory, and up to 8 MB for 5 files.'));
		o.default = '0';
		o.rmempty = false;
		o.depends({ quality: '1' });
		adv(o);

		o = s.option(form.Flag, 'igmp', _('Watch IGMP'),
			_('Tracks which multicast groups (channels) are joined and whether the multicast proxy (igmpproxy, mcproxy) is running. This tells a channel change from a freeze, and an IGMP timeout from the ISP not sending.'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Flag, 'igmp_query', _('Watch the operator\'s IGMP queries'),
			_('Shows how long ago the operator sent its last IGMP general query and warns when they stop: without them the memberships expire after about two intervals and the stream freezes. Works on the port facing the ISP (incoming traffic). Needs the isp-tester-tsmon package.'));
		o.default = '1';
		o.rmempty = false;
		o.depends('igmp', '1');
		need(o, DEPS && DEPS.tsmon, [ 'isp-tester-tsmon' ]);

		o = s.option(form.Flag, 'names', _('Identify channel names'),
			_('Reads the name of each channel from the stream itself (DVB service table, sent in the clear also on encrypted channels), by the same helper as the picture quality. Names are shown on the status page, in the timeline, the CSV and notifications. Needs the isp-tester-tsmon package.'));
		o.default = '1';
		o.rmempty = false;
		need(o, DEPS && DEPS.tsmon, [ 'isp-tester-tsmon' ]);

		o = s.option(widgets.DeviceSelect, 'igmp_device', _('IGMP upstream device'),
			_('Where the proxy joins the groups (its upstream, usually the IPTV VLAN). Empty = the IPTV device when measuring incoming traffic.'));
		o.noaliases = true;
		o.optional = true;
		o.depends({ igmp: '1', vlan: '' });
		adv(o);

		/* ---- decoders */

		s = m.section(form.NamedSection, 'iptv', 'iptv', _('Decoders'),
			_('Tells “the decoder restarted” from “the stream vanished”. In a bridged IPTV VLAN the decoders get their address from the ISP, so the router has no neighbour entry for them; it uses the bridge\'s MAC table instead: every device in the IPTV VLAN on a port other than the one to the ISP is a decoder. A restart is seen when the port\'s link goes down (decoder directly on the port), when it vanishes from the MAC table and comes back, or when it is silent while the stream stops. Behind a switch the port stays up – install the package on the router the decoder is plugged into and let it send its events here. Needs the IPTV VLAN set above and the <code>ip-bridge</code> package.'));
		place(s, 'iptv', true);

		o = s.option(form.Flag, 'decoders', _('Detect decoder restarts'));
		o.default = '1';
		o.rmempty = false;
		need(o, DEPS && DEPS.bridge, [ 'ip-bridge' ]);

		o = s.option(form.Flag, 'dhcp', _('DHCP of the decoders'),
			_('Lease renewals and address changes from the operator. In a bridged IPTV VLAN the lease is not in the router, so the measuring helper (isp-tester-tsmon) also notes the operator\'s DHCP replies on that VLAN; when the router gives the decoders their address, dnsmasq\'s messages in the system log are used for the decoders named below.'));
		o.default = '1';
		o.rmempty = false;
		adv(o);

		o = s.option(form.Value, 'dec_off', _('Switched off after (s)'),
			_('A decoder away longer than this was switched off or unplugged; back sooner, it restarted. The shorter times the heuristics use (silence, end of stream) are set in the config file only.'));
		o.datatype = 'range(60,86400)';
		o.placeholder = '600';
		o.depends('decoders', '1');

		s = m.section(form.GridSection, 'decoder', _('Decoder names'),
			_('Optional: a name per decoder MAC address, shown instead of the address. The decoders found now are offered in the list.'));
		place(s, 'iptv', true);
		s.addremove = true;
		s.anonymous = true;

		o = s.option(form.Value, 'mac', _('MAC address'));
		o.datatype = 'macaddr';
		o.rmempty = false;
		((state.iptv && state.iptv.decoders) || []).forEach(function(d) {
			o.value(d.mac, '%s (%s)'.format(d.mac, d.port));
		});

		o = s.option(form.Value, 'label', _('Name'));
		o.placeholder = _('e.g. Living room');

		/* ---- channel names */
		s = m.section(form.GridSection, 'channel', _('IPTV channel names'),
			_('Names set here win over the names read from the stream. Use them when the operator sends no names or a different one is wanted.'));
		place(s, 'iptv', true);
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;

		o = s.option(form.Value, 'group', _('Multicast group'));
		o.datatype = 'ip4addr("nomask")';
		o.placeholder = '239.1.1.1';
		o.rmempty = false;
		o.validate = function(id, v) {
			if (v && !/^2(2[4-9]|3[0-9])\./.test(v)) return _('Expecting a multicast address (224.0.0.0 – 239.255.255.255)');
			return true;
		};

		o = s.option(form.Value, 'name', _('Name'));
		o.placeholder = _('e.g. TVP 1 HD');
		o.rmempty = false;

		s = m.section(form.NamedSection, 'iptv', 'iptv', _('Names read from the streams'));
		place(s, 'iptv', true);
		o = s.option(form.DummyValue, '_learned');
		o.render = function() {
			return E('div', { 'class': 'cbi-section-node' }, renderLearned(learned));
		};

		/* ---- IGMP querier of the IPTV VLAN */
		s = m.section(form.NamedSection, 'querier', 'querier', _('IGMP querier'),
			_('Somebody has to send IGMP queries on the IPTV VLAN, or the decoders\' channels expire: the ISP, or this router. Of several queriers the bridge elects one and stays silent while it asks; when the ISP stops, the router takes over only after 255 s – by then the ISP may have dropped the channel, and the picture stops although the decoder still watches. The overview shows who asks right now, and every hand-over is logged. Works with the IPTV VLAN set above (bridged VLAN).'));
		place(s, 'iptv', true);

		o = s.option(form.DummyValue, '_querier_now', _('Now'));
		o.rawhtml = true;
		o.cfgvalue = function() {
			var q = state.iptv && state.iptv.querier, out = [];
			var esc = function(x) { return String(x == null ? '' : x).replace(/[&<>"]/g, function(c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); };
			if (!q) return '<em>' + _('unknown – the IPTV VLAN is not set or monitoring is off') + '</em>';
			var who = {
				isp: _('the ISP') + (q.addr ? ' (' + esc(q.addr) + (q.port ? ', ' + esc(q.port) : '') + ')' : ''),
				other: _('another device') + ' (' + esc(q.addr || '?') + (q.port ? ', ' + esc(q.port) : '') + ')',
				router: _('this router'),
				wire: _('an unelected querier') + ' (' + esc(q.addr || '0.0.0.0') + ')',
				none: _('nobody – the channels will expire'),
				off: _('nobody needed – IGMP snooping is off')
			}[q.who] || _('unknown');
			out.push(_('Asks now: %s').format(who));
			var sc = q.script;
			if (sc) {
				if (!sc.exists) out.push(_('Script %s: none').format('<code>' + esc(sc.path) + '</code>'));
				else out.push(_('Script %s: %s').format('<code>' + esc(sc.path) + '</code>',
					sc.ours ? _('written by ISP Tester, mode %s').format('<code>' + esc(sc.file_mode || '?') + '</code>') : _('your own (not written by ISP Tester)')) +
					(sc.sysupgrade ? ' · ' + _('kept over a firmware upgrade') : ''));
				if (sc.backup) out.push(_('Your previous script was kept as %s').format('<code>' + esc(sc.backup) + '</code>'));
				if (sc.err && sc.mode !== 'unmanaged') out.push('<strong>' + ([ 'no_ip_full', 'no_vlan_snooping', 'apply_failed' ].indexOf(sc.err) >= 0
					? _('The script does not work: %s') : _('Cannot write the script: %s')).format(esc(querierErr(sc.err)) +
					(sc.failed && sc.failed.length ? ' – ' + esc(_('failed: %s').format(querierFailed(sc.failed))) : '')) + '</strong>' +
					(sc.err === 'apply_failed' && sc.detail ? '<br><small>' + esc(sc.detail) + '</small>' : ''));
			}
			if (q.diff && q.diff.length) out.push('<strong>' + _('The bridge differs from the setting: %s').format(q.diff.map(diffText).join(', ')) + '</strong>');
			if (q.test && q.test.length) out.push(_('a test is running, changed for now: %s').format(q.test.map(diffText).join(', ')));
			if (q.nft && q.nft.ok) out.push(_('ISP queries dropped so far: %d').format(q.nft.drops || 0));
			if (q.nft && q.nft.out_ok && q.nft.out != null) out.push(_('The router\'s own queries kept from the ISP so far: %d').format(q.nft.out));
			return out.join('<br>');
		};

		o = s.option(form.ListValue, 'mode', _('Who asks'),
			_('Written into the system script <code>/etc/hotplug.d/iface/99-iptv-querier</code>, which is not part of the package: it stays when ISP Tester is removed, and it is listed in <code>/etc/sysupgrade.conf</code>, so it stays over a firmware upgrade. ISP Tester itself sets nothing, it only shows whether the bridge matches.') +
			'<ul style="margin:.4em 0 0 1.2em;list-style:disc">' +
			'<li>' + _('<strong>Do not manage</strong> – the script is left as it is: yours, or none.') + '</li>' +
			'<li>' + _('<strong>The ISP alone</strong> – the router does not ask. The script stays, switched off, so you can switch it on again later, also without ISP Tester (<code>MODE=\'backup\'</code> in the file). If the ISP stops asking, the channels expire.') + '</li>' +
			'<li>' + _('<strong>The ISP, the router as a backup</strong> – the router\'s querier is on, but asks only when the ISP has not asked for 255 s. The ISP may let the channel expire in that time: a freeze around each hand-over. The router\'s own queries are not sent to the ISP (they come from 0.0.0.0 and could make the ISP\'s router stop asking; nftables table <code>bridge isp_tester</code>, needs <code>kmod-nft-bridge</code>).') + '</li>' +
			'<li>' + _('<strong>Only the router</strong> – the ISP\'s queries arriving on the port towards the ISP are dropped (nftables table <code>bridge isp_tester</code>, needs <code>kmod-nft-bridge</code>), so the router asks every 125 s with no hand-overs. The router\'s own queries are not sent to the ISP either: towards the ISP go only the decoders\' answers, as before. For an ISP that asks irregularly. The ISP\'s queries are still counted under “IGMP queries from the ISP”.') + '</li>' +
			'</ul>' +
			_('A script of the same name that ISP Tester did not write is kept as <code>/etc/isp-tester/99-iptv-querier.orig</code> before it is replaced.'));
		o.value('unmanaged', _('Do not manage (leave the script as it is)'));
		o.value('off', _('The ISP alone (script kept, switched off)'));
		o.value('backup', _('The ISP, the router as a backup'));
		o.value('router', _('Only the router (the ISP\'s queries are dropped)'));
		o.default = 'unmanaged';
		o.rmempty = false;
		if (DEPS && (!DEPS.bridge || !DEPS.ip_full))
			need(o, false, [ 'ip-bridge', 'ip-full' ], _('Needed by every mode except “Do not manage”:'));
		if (DEPS && !DEPS.nft_bridge)
			need(o, false, [ 'kmod-nft-bridge' ], _('Needed by “Only the router” and to keep the router\'s queries from the ISP:'));

		o = s.option(form.ListValue, 'igmp_version', _('IGMP version'),
			_('Of the router\'s queries. Version 2 unless the ISP asks with version 3.'));
		o.value('2', 'IGMPv2');
		o.value('3', 'IGMPv3');
		o.default = '2';
		o.depends('mode', 'backup');
		o.depends('mode', 'router');
		adv(o);

		o = s.option(form.Flag, 'others_off', _('Snooping only in the IPTV VLAN'),
			_('Switches IGMP snooping off in the bridge\'s other VLANs: they have no querier, and with snooping on their multicast (e.g. device discovery) could time out.'));
		o.default = '1';
		o.rmempty = false;
		o.depends('mode', 'backup');
		o.depends('mode', 'router');
		adv(o);

		/* ---- "always feed TV to these ports" (tvport-gen.uc) */
		var tvMode = tvportMode(state);
		var tvSaved = L.toArray(uci.get('isp_tester', 'tvport', 'ports'));
		s = m.section(form.NamedSection, 'tvport', 'tvport', _('Always feed TV to these ports'),
			_('When it helps: several decoders speaking IGMPv2 watch the same channel, and one of them freezes while another one plays. Such decoders hear each other\'s reports and stop sending their own; the switch chip passes these reports from port to port by itself, so the router sees no report from the silent decoder\'s port and stops the channel there. A chosen port gets every channel watched at home, whatever reports came from it.'));
		place(s, 'iptv', true);

		o = s.option(form.DummyValue, '_tvport_now', _('Now'));
		o.rawhtml = true;
		o.cfgvalue = function() {
			var tv = state.iptv && state.iptv.tvport, out = [];
			var esc = function(x) { return String(x == null ? '' : x).replace(/[&<>"]/g, function(c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); };
			if (tvMode === 'off') out.push('<em>' + _('Not needed – IGMP snooping is off in the IPTV VLAN on this router: every port gets all of its channels anyway.') + '</em>');
			else if (tvMode === 'unknown') out.push('<em>' + _('Cannot tell yet whether IGMP snooping is on in the IPTV VLAN (the IPTV VLAN is not set, or monitoring is off); the option is shown once it is known.') + '</em>');
			if (!tv) return out.length ? out.join('<br>') : '<em>' + _('off') + '</em>';
			(tv.ports || []).forEach(function(x) {
				if (x.have === x.want && tv.err === 'no_vlan_snooping') return;
				if (x.have === x.want) out.push(_('%s: in effect').format('<code>' + esc(x.port) + '</code>'));
				else if (x.have == null) out.push(_('%s: cannot be read (port down or not in the IPTV VLAN)').format('<code>' + esc(x.port) + '</code>'));
				else out.push('<strong>' + _('%s: not in effect – the port has mcast_router %d, %d was set. It is set again when the port or an interface comes up, or now with Save & Apply.').format('<code>' + esc(x.port) + '</code>', x.have, x.want) + '</strong>');
			});
			if (tv.err) out.push('<strong>' + _('Not in effect: %s').format(esc(tvportErr(tv.err)) + (tv.failed && tv.failed.length ? ' (' + esc(tv.failed.join(', ')) + ')' : '')) + '</strong>');
			if (tv.skipped && tv.skipped.length) out.push(_('Left out (the port towards the ISP): %s').format(esc(tv.skipped.join(', '))));
			return out.join('<br>');
		};

		/* with snooping off (or unknown) only a list chosen before is shown,
		 * so it can be cleared; nothing can be added to it */
		if (tvMode === 'on' || tvSaved.length) {
			o = s.option(widgets.DeviceSelect, 'ports', _('Always feed TV to this port'),
				_('Cost: the port gets all channels watched at home at the same time – usually some tens of Mbit/s.') + ' ' +
				'<strong>' + _('Do not choose a port with a switch behind it that has no IGMP snooping and other devices on it: they would all be flooded with the TV traffic.') + '</strong> ' +
				_('The port towards the ISP cannot be chosen. On the main router this may be the port towards the second router, when the decoder that freezes is behind it.') + ' ' +
				_('Sets the port as a permanent multicast router port of the IPTV VLAN only (<code>bridge vlan set vid … dev … mcast_router 2</code>); other VLANs and the port itself stay as they are. Written into the system script <code>/etc/hotplug.d/iface/98-iptv-tvport</code> (kept after removing ISP Tester, listed in <code>/etc/sysupgrade.conf</code>), set again when an interface comes up and when a chosen port\'s link comes up (needs <code>ip-full</code>). A port taken off the list gets <code>mcast_router 1</code> back.'));
			need(o, !DEPS || (DEPS.bridge && DEPS.ip_full), [ 'ip-bridge', 'ip-full' ]);
			o.multiple = true;
			o.noaliases = true;
			o.nobridges = true;
			o.nocreate = true;
			o.optional = true;
			o.filter = function(section_id, dev) {
				return tvMode === 'on' ? tvportAllowed(state, dev) : tvSaved.indexOf(dev) >= 0;
			};
			o.validate = function(section_id, value) {
				var list = L.toArray(value);
				var bad = tvportCheck(state, tvMode, tvSaved, list);
				if (!bad) return true;
				if (bad.c === 'uplink') return _('%s is the port towards the ISP: it cannot be chosen').format(bad.dev);
				if (bad.c === 'snooping') return _('%s cannot be added: IGMP snooping is not on in the IPTV VLAN').format(bad.dev);
				return _('%s is not a port of the IPTV VLAN').format(bad.dev);
			};
		}

		/* ---- ports */
		s = m.section(form.GridSection, 'port', _('Ports'),
			_('Physical ports (or any devices) to watch for link drops, speed changes and errors.'));
		place(s, 'ports');
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;

		o = s.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;
		o.rmempty = false;

		o = s.option(widgets.DeviceSelect, 'device', _('Device'));
		o.noaliases = true;
		o.rmempty = false;

		o = s.option(form.Value, 'label', _('Name'));
		o.placeholder = _('e.g. TV switch');

		o = s.option(form.Flag, 'expect_up', _('Must be up'),
			_('Link down counts as a fault (not just information).'));
		o.default = '1';
		o.editable = true;
		o.rmempty = false;

		o = s.option(form.ListValue, 'expect_speed', _('Expected speed'),
			_('A link that comes up slower is logged as a warning (a damaged pair in the cable often gives 100 Mbit/s instead of 1 Gbit/s).'));
		o.value('', _('any'));
		o.value('100', '100 Mbit/s');
		o.value('1000', '1 Gbit/s');
		o.value('2500', '2.5 Gbit/s');
		o.value('10000', '10 Gbit/s');
		o.optional = true;
		o.modalonly = true;
		adv(o);

		/* ---- port quality: the chip's own counters (all advanced) */
		s = m.section(form.NamedSection, 'portq', 'portq', _('Port counters'),
			_('Errors, pause frames and drops of every watched port are read from the switch or network chip itself (ethtool), because the kernel\'s interface counters of many switch ports see only what passes the router\'s CPU.'));
		place(s, 'ports', true);
		s.addremove = false;

		o = s.option(form.Value, 'interval', _('Read the chip counters every'),
			_('Seconds between two reads of a port\'s chip counters (one ethtool call per port). Empty or 0 = every sampling interval. A longer time loads the router less; errors are still all counted, only later.'));
		o.datatype = 'or(\'0\',and(uinteger,range(2,300)))';
		o.placeholder = '0';
		o.optional = true;
		need(o, DEPS && DEPS.ethtool !== false, [ 'ethtool' ], _('ethtool is not installed – the switch ports\' errors, pause frames and the bitrate of hardware-forwarded traffic cannot be read:'));
		adv(o);

		o = s.option(form.Value, 'pause_warn', _('Pause frames for a warning'),
			_('Pause frames (flow control) of a port are logged as information, and the analysis looks for them at the moment of an IPTV freeze. This many in one interval make a warning. 0 = never a warning.'));
		o.datatype = 'uinteger';
		o.placeholder = '0';
		o.optional = true;
		adv(o);

		/* ---- notifications */
		s = m.section(form.NamedSection, 'notify', 'notify', _('Notifications'),
			_('Push a message to your phone when something breaks. Messages that cannot be sent during an outage are sent when the Internet is back.'));
		place(s, 'notify');

		o = s.option(form.Flag, 'enabled', _('Send notifications'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.ListValue, 'service', _('Service'));
		o.value('ntfy', _('ntfy (app ntfy.sh)'));
		o.value('telegram', _('Telegram bot'));
		o.value('webhook', _('Webhook (JSON POST)'));
		o.default = 'ntfy';

		o = s.option(form.Value, 'url', _('URL'),
			_('ntfy: topic URL, e.g. <code>https://ntfy.sh/my-secret-topic-123</code> (anyone who knows the name can read it, so make it hard to guess). Webhook: URL that receives <code>{"text": …}</code>.'));
		o.datatype = 'string';
		o.depends('service', 'ntfy');
		o.depends('service', 'webhook');
		o.validate = notifyNeeds;

		o = s.option(form.Value, 'token', _('Bot token'), _('From @BotFather.'));
		o.password = true;
		o.depends('service', 'telegram');
		o.validate = notifyNeeds;

		o = s.option(form.Value, 'chat_id', _('Chat ID'));
		o.depends('service', 'telegram');
		o.validate = notifyNeeds;

		o = s.option(form.ListValue, 'min_level', _('Send'));
		o.value('err', _('Faults only (and when they end)'));
		o.value('warn', _('Faults and warnings'));
		o.default = 'err';

		o = s.option(form.Flag, 'tests', _('Ended IPTV tests'), _('Also send a message when a test started on the “Tests” tab has ended.'));
		o.default = '0';
		adv(o);

		o = s.option(form.Value, 'cooldown', _('At most one message every (s)'),
			_('Events in between are collected into one message.'));
		o.datatype = 'range(30,86400)';
		o.placeholder = '300';
		adv(o);

		o = s.option(form.ListValue, 'lang', _('Message language'));
		o.value('auto', _('As in LuCI (System → Language)'));
		o.value('en', 'English');
		o.value('pl', 'Polski');
		o.default = 'auto';
		adv(o);

		o = s.option(form.Button, '_test', _('Test'));
		o.inputtitle = _('Send test message');
		o.inputstyle = 'action';
		o.onclick = function() {
			return callTestNotify().then(function(r) {
				/* (an older backend does not say: taken as on) */
				var off = r && r.enabled === false;
				ui.addNotification(null, E('p', !(r && r.running) ? _('Monitoring is not running, nothing can be sent.')
					: off ? _('Notifications are switched off in the saved settings: tick “Send notifications”, Save & Apply, then test.')
					: _('The test message will be sent within one interval. Save & Apply changed settings first.')),
					r && r.running && !off ? 'info' : 'warning');
			}).catch(noAnswer);
		};

		/* ---- second router */
		s = m.section(form.NamedSection, 'peer', 'peer', _('Second router'),
			_('Two routers, one timeline: a router behind this one (e.g. an access point with a decoder, a phone or the TV behind it) sends every event it logs to the main router, which shows them on its timeline marked with the sender\'s name and uses them in the analysis. Install the package on both, choose “Send” on the second one and “Receive” on the main one, with the same key. Over UDP, signed with the key (HMAC-SHA256); events that cannot be delivered are sent again.'));
		place(s, 'more', true);

		o = s.option(form.ListValue, 'role', _('This router'));
		o.value('off', _('Works alone'));
		o.value('send', _('Sends its events to the main router'));
		o.value('receive', _('Receives the events of a second router'));
		o.default = 'off';

		o = s.option(form.Value, 'host', _('Address of the main router'),
			_('IPv4 address of the router that receives, e.g. <code>192.168.1.1</code>.'));
		o.datatype = 'ip4addr("nomask")';
		o.depends('role', 'send');

		o = s.option(form.Value, 'port', _('UDP port'),
			_('The same on both routers. The receiver listens on it; the LAN zone of the firewall accepts it by default (input ACCEPT).'));
		o.datatype = 'port';
		o.placeholder = '51477';
		o.depends('role', 'send');
		o.depends('role', 'receive');
		adv(o);

		o = s.option(form.Value, 'key', _('Key'),
			_('The same secret on both routers, at least 8 characters. Messages signed with another key are ignored.'));
		o.password = true;
		o.datatype = 'minlength(8)';
		o.depends('role', 'send');
		o.depends('role', 'receive');

		/* ---- data push */
		s = m.section(form.NamedSection, 'push', 'push', _('Send data to another device'),
			_('Sends the timeline, history, CSV, recorded outages and test results as one .tar.gz over SSH (dropbear\'s own client, no extra package) to another device in your network, e.g. a PC or a NAS with an SSH server. That device keeps the files, so the long history lives there and not on this router. Also sent after an outage or a long test, at most once an hour. The settings, keys and tokens are never in it.'));
		place(s, 'more', true);

		o = s.option(form.Flag, 'enabled', _('Send regularly'));
		o.default = '0';
		o.rmempty = false;
		need(o, DEPS && DEPS.dbclient, [ 'dropbear' ]);

		o = s.option(form.Value, 'host', _('Address'),
			_('IP address or name of the other device.'));
		o.datatype = 'or(ipaddr("nomask"),hostname)';
		o.placeholder = '192.168.1.10';

		o = s.option(form.Value, 'port', _('SSH port'));
		o.datatype = 'port';
		o.placeholder = '22';
		adv(o);

		/* the same checks as push.sh, so a value it refuses is refused here
		 * already, not only on the first send */
		o = s.option(form.Value, 'user', _('User'));
		o.validate = function(id, v) {
			return (!v || /^[A-Za-z0-9._][A-Za-z0-9._-]{0,31}$/.test(v)) ? true : _('Letters, digits and . _ - only, at most 32, not starting with -');
		};

		o = s.option(form.Value, 'dir', _('Folder on that device'),
			_('A relative path is in the user\'s home. It is created when missing.'));
		o.placeholder = 'isp-tester';
		o.validate = function(id, v) {
			return (!v || (/^[A-Za-z0-9._/~][A-Za-z0-9._/~-]{0,119}$/.test(v) && v.indexOf('..') < 0))
				? true : _('The folder is not valid (letters, digits and . _ / ~ - only, no “..”).');
		};
		adv(o);

		o = s.option(form.ListValue, 'interval_h', _('Send every'),
			_('A failed try is repeated after 30 minutes.'));
		o.value('1', _('hour'));
		o.value('6', _('6 hours'));
		o.value('24', _('day'));
		o.value('168', _('week'));
		o.default = '24';

		o = s.option(form.Value, 'key', _('Private key'),
			_('Made on first use. Empty = <code>/etc/dropbear/isp_tester_push_key</code> (kept over a firmware upgrade).'));
		o.placeholder = '/etc/dropbear/isp_tester_push_key';
		o.optional = true;
		o.validate = function(id, v) {
			return (!v || /^\/[A-Za-z0-9._/-]{1,120}$/.test(v)) ? true : _('The key path is not valid.');
		};
		adv(o);

		o = s.option(form.DummyValue, '_push');
		o.rawhtml = true;
		o.cfgvalue = function() { return null; };
		o.render = function() { return renderPush(); };

		return m.render();
	}
});
