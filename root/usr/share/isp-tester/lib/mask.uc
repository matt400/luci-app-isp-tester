'use strict';

/* luci-app-isp-tester: takes the addresses out of a text (round 32, A5): what
 * is saved during an outage may be sent to the ISP or put into a report. The
 * same address gets the same name (IP1, IP2, MAC1...) all through one text, so
 * it still shows that the gateway of the route is the one in the ARP table. */

function mask_new() { return { n: {}, k: {} }; }

function token(m, kind, v) {
	let key = `${kind}|${lc(v)}`;
	return m.k[key] ??= `${kind}${m.n[kind] = (m.n[kind] ?? 0) + 1}`;
}

/* loopback, "any" and netmasks name nobody */
function plain4(ip) {
	return match(ip, /^(0\.0\.0\.0|127\.|255\.)/) != null || ip == '224.0.0.1';
}

/* every match of re in s replaced by fn(match): ucode's replace() takes a
 * function too, but not every version gives it the captures */
function each_match(s, re, fn) {
	let out = '';
	for (;;) {
		let m = match(s, re);
		if (!m) return out + s;
		let i = index(s, m[0]);
		out += substr(s, 0, i) + fn(m);
		s = substr(s, i + length(m[0]));
	}
}

function mask_line(m, l) {
	l = each_match(l, /[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){5}/, (x) => match(x[0], /^(00.){5}00$|^(ff.){5}ff$/i) ? x[0] : token(m, 'MAC', replace(x[0], /-/g, ':')));
	/* IPv6: at least two colons, and not a time of day (12:30:15) */
	l = each_match(l, /[0-9A-Fa-f]*:[0-9A-Fa-f:]*:[0-9A-Fa-f:.]*/, (x) => {
		if (match(x[0], /^[0-9]{1,2}:[0-9]{2}:[0-9]{2}$/) || !match(x[0], /[0-9A-Fa-f]/) || match(x[0], /MAC/) || x[0] == '::1') return x[0];
		return iptoarr(x[0]) ? token(m, 'IPv6-', x[0]) : x[0];
	});
	l = each_match(l, /[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/, (x) => plain4(x[0]) ? x[0] : token(m, 'IP', x[0]));
	/* VLAN numbers: "vlan 10", "vid 10", "VID: 10", "vlan":10 and lan1.10 */
	l = each_match(l, /(^|[^A-Za-z])(vlan|vlan_id|VID|vid|vlan id|vlanEnd|VLAN)("?[ :=]+)([0-9]{1,4})/, (x) => `${x[1]}${x[2]}${x[3]}${token(m, 'V', x[4])}`);
	l = each_match(l, /([a-z][a-z0-9_-]*)\.([0-9]{1,4})($|[^0-9.A-Za-z])/, (x) => `${x[1]}.${token(m, 'V', x[2])}${x[3]}`);
	/* names: the router's own domain, the PPPoE login */
	l = replace(l, /(user|username|login|password|hostname)("?[ :=]+"?)[^ ",]+/gi, '$1$2***');
	return l;
}

function mask_text(m, s) {
	return join('\n', map(split(s ?? '', '\n'), (l) => mask_line(m, l)));
}

export { mask_new, mask_line, mask_text };
