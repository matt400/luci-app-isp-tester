'use strict';
'require baseclass';
'require ui';
'require uci';
'require rpc';
'require network';

/*
 * Setup wizard: the three things a new user has to set – the Internet
 * interface, the IPTV VLAN and the ports to watch – one step at a time.
 * Offered on the overview until it is run or skipped (general.wizard = 1),
 * and from Settings → General at any time.
 */

var callDeps = rpc.declare({
	object: 'luci.isp_tester',
	method: 'deps',
	expect: { '': {} }
});

/* the command that installs the packages, for the router's package manager */
function installCmd(deps, pkgs) {
	return (deps && deps.pm === 'apk')
		? 'apk update &amp;&amp; apk add ' + pkgs.join(' ')
		: 'opkg update &amp;&amp; opkg install ' + pkgs.join(' ');
}

/* the same as plain text (for a text node) */
function installText(deps, pkgs) {
	return installCmd(deps, pkgs).replace(/&amp;/g, '&');
}

function note(text) {
	return E('p', { 'style': 'color:var(--ispt-warn-text);margin:.4em 0' }, [ E('span', { 'class': 'ispt-i warn', 'aria-hidden': 'true' }), text ]);
}

function cmd(deps, pkgs) {
	return E('code', { 'style': 'display:block;margin:.2em 0 .6em;white-space:normal' }, [ installText(deps, pkgs) ]);
}

/* mark the wizard as done (run or skipped), save and apply */
function finish() {
	uci.set('isp_tester', 'general', 'wizard', '1');
	return uci.save().then(function() {
		ui.hideModal();
		return ui.changes.apply(true);
	});
}

return baseclass.extend({
	callDeps: callDeps,
	installCmd: installCmd,

	/* the box on the overview while the wizard was neither run nor skipped;
	 * null when it is not needed */
	banner: function() {
		var self = this;
		/* an account that may only read cannot set anything up, and is not given
		 * the settings (they hold keys and tokens) */
		if (typeof L !== 'undefined' && L.hasViewPermission && L.hasViewPermission() === false) return Promise.resolve(null);
		return uci.load('isp_tester').then(function() {
			if (uci.get('isp_tester', 'general', 'wizard') === '1') return null;
			return E('div', { 'class': 'alert-message notice', 'style': 'display:flex;gap:1em;align-items:center;flex-wrap:wrap' }, [
				E('div', { 'style': 'flex:1 1 20em' }, [
					E('strong', {}, _('ISP Tester is not set up yet.')), ' ',
					_('Three steps: the Internet connection, the IPTV VLAN if you have IPTV, and the ports to watch.')
				]),
				E('button', { 'class': 'cbi-button cbi-button-action', 'click': function() { self.show(); } }, _('Start the setup wizard')),
				E('button', { 'class': 'cbi-button', 'click': ui.createHandlerFn(null, function() {
					uci.set('isp_tester', 'general', 'wizard', '1');
					return uci.save().then(function() { return ui.changes.apply(true); });
				}) }, _('Set up by hand'))
			]);
		}).catch(function() { return null; });
	},

	show: function() {
		return Promise.all([
			uci.load('isp_tester'),
			callDeps().catch(function() { return null; }),
			network.getNetworks().catch(function() { return []; })
		]).then(function(r) {
			var deps = (r[1] && r[1].pm) ? r[1] : null;
			var nets = (r[2] || []).filter(function(n) {
				var nm = n.getName();
				return nm !== 'loopback' && nm.charAt(0) !== '.' && n.getProtocol() !== 'dhcpv6';
			});

			/* ---- step 1: Internet */
			var wanNow = uci.get('isp_tester', 'wan', 'interface') || 'wan';
			var wanSel = E('select', { 'class': 'cbi-input-select' }, nets.map(function(n) {
				var o = E('option', { 'value': n.getName() }, [ n.getName() + ' (' + (n.getProtocol() || '?') + ')' ]);
				if (n.getName() === wanNow) o.selected = true;
				return o;
			}));
			/* the saved one does not exist here (e.g. "wan" on a router whose
			 * uplink is "wwan"): the first of the list was chosen without a word,
			 * usually "lan" */
			if (nets.length && !nets.some(function(n) { return n.getName() === wanNow; })) {
				var guess = nets.filter(function(n) { return /wan/i.test(n.getName()); })[0] ||
					nets.filter(function(n) { return n.getName() !== 'lan'; })[0];
				if (guess) wanSel.value = guess.getName();
			}
			if (!nets.length) wanSel.appendChild(E('option', { 'value': wanNow }, [ wanNow ]));
			var cd = deps && deps.collectd, step1 = [
				E('p', {}, _('Which network interface is your Internet connection? Usually “wan”.')),
				wanSel
			];
			if (cd && (!cd.installed || !cd.ping)) {
				step1.push(note(_('Ping and packet loss are measured by collectd, which is not installed. Install it (System → Software, or in a shell):')));
				step1.push(cmd(deps, [ 'luci-app-statistics', 'collectd-mod-ping', 'collectd-mod-unixsock' ]));
				step1.push(E('p', {}, _('Then in Statistics → Setup enable the Ping plugin and add the ISP gateway and 1–2 far hosts (e.g. 1.1.1.1, 8.8.8.8), and enable the UnixSock plugin.')));
			}
			else if (cd && (!cd.ping_on || !cd.ping_hosts)) {
				step1.push(note(_('The collectd Ping plugin is off or has no hosts: in Statistics → Setup enable it and add the ISP gateway and 1–2 far hosts (e.g. 1.1.1.1, 8.8.8.8).')));
			}

			/* ---- step 2: IPTV */
			var vlanNow = uci.get('isp_tester', 'iptv', 'vlan') || '';
			var hasTv = E('input', { 'type': 'checkbox', 'id': 'ispt-wz-tv' });
			hasTv.checked = !!vlanNow || uci.get('isp_tester', 'iptv', 'enabled') !== '0';
			var vlan = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'inputmode': 'numeric', 'placeholder': _('e.g. 387'), 'value': vlanNow });
			var quality = E('input', { 'type': 'checkbox', 'id': 'ispt-wz-q' });
			/* offered on when the helper is there - at the first setup only: run
			 * again, it switched on what the user had switched off */
			quality.checked = uci.get('isp_tester', 'iptv', 'quality') === '1' ||
				(!!(deps && deps.tsmon) && uci.get('isp_tester', 'general', 'wizard') !== '1');
			var quality0 = quality.checked;
			var tvBox = E('div', {}, [
				E('p', {}, _('The VLAN number your ISP uses for IPTV. Do not know it? The tab “VLANs from the ISP” shows the VLANs that arrive on the port towards the ISP.')),
				vlan,
				E('p', {}, E('label', { 'for': 'ispt-wz-q' }, [ quality, ' ', _('Picture quality and channel names (lost packets of the channel being watched)') ]))
			]);
			if (deps && !deps.tsmon) {
				tvBox.appendChild(note(_('Picture quality, channel names and the operator\'s IGMP queries need the helper:')));
				tvBox.appendChild(cmd(deps, [ 'isp-tester-tsmon' ]));
			}
			if (deps && !deps.bridge) {
				tvBox.appendChild(note(_('Decoders and channels per port are read from the bridge, which needs:')));
				tvBox.appendChild(cmd(deps, [ 'ip-bridge' ]));
			}
			var tvToggle = function() { tvBox.style.display = hasTv.checked ? '' : 'none'; };
			hasTv.addEventListener('change', tvToggle);
			tvToggle();
			var step2 = [
				E('p', {}, E('label', { 'for': 'ispt-wz-tv' }, [ hasTv, ' ', _('I have IPTV from my ISP (a decoder / set-top box)') ])),
				tvBox
			];

			/* ---- step 3: ports */
			var have = {}, off = {};
			uci.sections('isp_tester', 'port').forEach(function(p) {
				/* (one switched off in the settings is not watched) */
				if (!p.device) return;
				if ([ '0', 'off', 'false', 'no' ].indexOf(p.enabled) >= 0) off[p.device] = off[p.device] || p['.name'];
				else have[p.device] = true;
			});
			var ports = ((deps && deps.ports) || []).map(function(d) {
				var c = E('input', { 'type': 'checkbox', 'value': d, 'id': 'ispt-wz-p-' + d });
				c.checked = !!have[d];
				c.disabled = !!have[d];
				return c;
			});
			var step3 = [
				E('p', {}, _('Ports to watch for link drops, speed changes and errors: the ones towards the decoder, a switch or the second router. A port that goes down is logged as information (e.g. a decoder switched off); make it a fault later in Settings → Ports.')),
				ports.length ? E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:.4em 1.2em' }, ports.map(function(c) {
					return E('label', { 'for': c.id }, [ c, ' ', c.value, c.disabled ? ' (' + _('watched already') + ')' : '' ]);
				})) : E('em', {}, _('No ports found – add them later in Settings → Ports.'))
			];

			var steps = [ [ _('Internet'), step1 ], [ 'IPTV', step2 ], [ _('Ports'), step3 ] ];
			var i = 0, body = E('div'), err = E('p', { 'style': 'color:var(--ispt-fail-text)' });
			var back = E('button', { 'class': 'cbi-button' }, _('Back'));
			var next = E('button', { 'class': 'cbi-button cbi-button-action' });
			var head = E('h4', {});

			var save = function() {
				uci.set('isp_tester', 'general', 'enabled', '1');
				uci.set('isp_tester', 'wan', 'enabled', '1');
				/* another connection: the device, gateway and IPv6 interface set by
				 * hand (advanced settings) are the old one's, and stayed watched */
				if (wanSel.value !== wanNow)
					[ 'device', 'gateway', 'interface6', 'sfp_device' ].forEach(function(o) { uci.unset('isp_tester', 'wan', o); });
				uci.set('isp_tester', 'wan', 'interface', wanSel.value);
				if (hasTv.checked) {
					uci.set('isp_tester', 'iptv', 'enabled', '1');
					uci.set('isp_tester', 'iptv', 'vlan', vlan.value.trim());
					uci.set('isp_tester', 'iptv', 'quality', quality.checked ? '1' : '0');
					/* left as it was: the names alone may be on */
					if (quality.checked || quality0) uci.set('isp_tester', 'iptv', 'names', quality.checked ? '1' : '0');
				}
				else {
					uci.set('isp_tester', 'iptv', 'enabled', '0');
				}
				ports.forEach(function(c) {
					if (!c.checked || c.disabled) return;
					if (off[c.value]) { uci.set('isp_tester', off[c.value], 'enabled', '1'); return; }
					var sid = uci.add('isp_tester', 'port');
					uci.set('isp_tester', sid, 'device', c.value);
					uci.set('isp_tester', sid, 'expect_up', '0');
				});
				return finish();
			};

			var draw = function() {
				head.textContent = _('Step %d of %d: %s').format(i + 1, steps.length, steps[i][0]);
				body.replaceChildren.apply(body, steps[i][1]);
				err.textContent = '';
				back.disabled = i === 0;
				next.textContent = (i === steps.length - 1) ? _('Save & Apply') : _('Next');
			};

			back.addEventListener('click', function() { if (i > 0) { i--; draw(); } });
			next.addEventListener('click', ui.createHandlerFn(null, function() {
				if (i === 1 && hasTv.checked) {
					var v = vlan.value.trim();
					if (v !== '' && !(/^\d+$/.test(v) && +v >= 1 && +v <= 4094)) {
						err.textContent = _('The VLAN number is 1–4094, or empty to set the IPTV device by hand later.');
						return;
					}
				}
				if (i < steps.length - 1) { i++; draw(); return; }
				return save();
			}));

			draw();
			ui.showModal(_('ISP Tester – setup'), [
				head, body, err,
				E('div', { 'class': 'right', 'style': 'margin-top:1em;display:flex;gap:.5em;justify-content:flex-end;flex-wrap:wrap' }, [
					E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Cancel')),
					E('button', { 'class': 'cbi-button', 'click': ui.createHandlerFn(null, finish),
						'title': _('Do not offer the wizard again') }, _('Skip')),
					back, next
				])
			]);
		});
	}
});
