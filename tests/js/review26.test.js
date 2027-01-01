// Review round 26: a WAN on a VLAN or PPPoE, the report's hours, labels, the
// IPTV card's colours. Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const RES = path.join(__dirname, '../../htdocs/luci-static/resources');
const read = (f) => fs.readFileSync(path.join(RES, f), 'utf8');

String.prototype.format = function() {
	let i = 0; const a = arguments;
	return this.replace(/%(0?\d*)(\.\d+)?([dsf%])/g, (m, w, p, c) => c === '%' ? '%' : String(a[i++]).padStart(+w || 0, '0'));
};

/* a page element: enough of the DOM for these views */
class N {
	constructor(tag, attr, kids) {
		this.tag = tag; this.attr = attr || {}; this.style = {}; this.on = {};
		this.classList = { contains: (c) => String(this.attr.class || '').split(' ').includes(c), add() {}, toggle() {} };
		for (const k of [ 'value', 'type', 'id' ]) if (this.attr[k] != null) this[k] = this.attr[k];
		if (typeof this.attr.click === 'function') this.on.click = this.attr.click;
		this.kids = [].concat(kids == null ? [] : kids).filter((x) => x != null);
		if (tag === 'select') this.kids.forEach((o) => { if (this.value == null || o.selected || (o.attr && o.attr.selected === '')) this.value = o.value; });
		this.nodeType = 1;
	}
	get options() { return this.kids; }
	get text() { return this.textContent != null ? this.textContent : this.kids.map((k) => k instanceof N ? k.text : String(k)).join(''); }
	appendChild(k) { this.kids.push(k); if (this.tag === 'select' && this.value == null) this.value = k.value; }
	insertBefore(k) { this.kids.unshift(k); }
	replaceChildren(...k) { this.kids = k; }
	addEventListener(t, f) { this.on[t] = f; }
	setAttribute(k, v) { this.attr[k] = v; }
	querySelector() { return null; }
	all(f, out = []) { if (f(this)) out.push(this); this.kids.forEach((k) => k instanceof N && k.all(f, out)); return out; }
}
const E = (tag, attr, kids) => (attr instanceof N || typeof attr !== 'object' || Array.isArray(attr) || attr == null) && kids === undefined
	? new N(tag, {}, attr) : new N(tag, attr, kids);
global.Node = N;
global.window = { E, setTimeout: () => 0, addEventListener() {} };
global.document = { documentElement: { getAttribute: () => 'en' } };
const _ = (s) => s;
const ext = { extend: (o) => o };
const diagnose = new Function('baseclass', '_', read('isp_tester/diagnose.js'))(ext, _);
const tz = new Function('baseclass', read('isp_tester/tz.js'))(ext);

/* a LuCI module as a function of its 'require's and what the test replaces */
function load(file, mods) {
	const src = read(file), names = [], vals = [];
	src.replace(/^'require (\S+?)(?: as (\w+))?';$/gm, (m, mod, as) => { names.push(as || mod.split('.').pop()); });
	const dflt = { view: ext, baseclass: ext, diagnose, tz, outage: require('./outage-mod.js'), style: { CSS: '' }, rpc: { declare: (o) => (mods.rpc && mods.rpc[o.method]) || (() => Promise.resolve({})) },
		dom: { content: (n, k) => { n.kids = [].concat(k).filter((x) => x != null && x !== ''); } },
		ui: { createHandlerFn: (t, f, ...a) => () => (typeof f === 'string' ? t[f] : f).apply(t, a) }, poll: {}, fs: {}, uci: {}, network: {}, form: {}, widgets: {}, wizard: {} };
	names.forEach((n) => vals.push(mods[n] && n !== 'rpc' ? Object.assign({}, dflt[n], mods[n]) : dflt[n]));
	return new Function(...names, '_', 'E', 'L', src)(...vals, _, E, { toArray: (x) => [].concat(x || []), bind: (f, t, ...a) => f.bind(t, ...a), url: (...a) => '/' + a.join('/') });
}

const T0 = 1764000000, H = 3600;
const ev = (dt, area, type, d, more) => Object.assign({ ts: T0 + dt, lvl: 'warn', area, src: '', type, d: d || {} }, more || {});
const FULL = { host: 'r1', ts: T0 + 10 * H, started: T0, wan: { interface: 'wan', device: 'eth1', targets: [] },
	ports: { list: [ { dev: 'lan1', up: true, speed: 1000, totals: {} } ] } };

/* the report's summary: { row: value } */
function report(events, from, to, hours) {
	const V = load('view/isp-tester/overview.js', {});
	const o = Object.create(V);
	o.last = [ { state: FULL, now: T0 + 10 * H }, { events: [] } ];
	o.allEvents = events;
	let html = '';
	o.writeReport({ from: T0 + from, to: T0 + to }, { document: { open() {}, write(h) { html = h; }, close() {} } }, hours || null);
	const rows = {};
	html.replace(/<tr><th>([^<]*)<\/th><td>([^<]*)<\/td><\/tr>/g, (m, k, v) => { rows[k] = v; });
	return rows;
}

const src = read('view/isp-tester/overview.js');
const fn = (n, s) => (s || src).match(new RegExp('^function ' + n + '\\([^]*?^}', 'm'))[0];
const codes = (e, ctx, a) => diagnose.analyze(e, a == null ? T0 : a, T0 + H, Object.assign({ wan_device: 'eth1' }, ctx)).findings.map((f) => f.code);
const wan = { src: 'eth1' };


const start = ev(-9 * H, 'system', 'monitor_start');

test('the devices the Internet connection hangs on', () => {
	const w = (wan, vlan) => diagnose.wanPorts({ wan, iptv: { vlan } });
	assert.deepEqual(w({ device: 'eth1' }), [ 'eth1' ]);
	assert.deepEqual(w({ device: 'eth1.10' }), [ 'eth1.10', 'eth1' ]);
	assert.deepEqual(w({ device: 'pppoe-wan', phys: 'eth1' }), [ 'pppoe-wan', 'eth1' ]);
	assert.deepEqual(w({ device: 'br-lan.10' }, { bridge: 'br-lan', upstream: 'eth1' }), [ 'br-lan.10', 'br-lan', 'eth1' ]);
	assert.deepEqual(w({ device: 'eth0' }, { bridge: 'br-lan', upstream: 'eth1' }), [ 'eth0' ]);
	assert.deepEqual(diagnose.wanPorts({}), []);
});

test('the cable out under PPPoE or a VLAN is no outage of the ISP', () => {
	const e = [ start, ev(100, 'ports', 'link_down', {}, { src: 'eth1', lvl: 'err' }), ev(170, 'wan', 'wan_down', {}, { lvl: 'err' }),
		ev(220, 'ports', 'link_up', { dur: 120 }, { src: 'eth1' }), ev(260, 'wan', 'wan_up', { dur: 90 }) ];
	const c = codes(e, { wan_device: 'pppoe-wan', wan_ports: [ 'pppoe-wan', 'eth1' ] });
	assert.ok(!c.includes('wan_down'), String(c));
	assert.ok(c.includes('wan_link'), String(c));
	/* another port of the router: still the ISP */
	assert.ok(codes(e, { wan_device: 'pppoe-wan', wan_ports: [ 'pppoe-wan', 'eth2' ] }).includes('wan_down'));
});

test('one pull of the cable told by the port and its VLAN counts once', () => {
	const l = [ ev(100, 'wan', 'link_down', {}, { src: 'eth1.10' }), ev(101, 'ports', 'link_down', {}, { src: 'eth1' }), ev(900, 'wan', 'link_down', {}, { src: 'eth1.10' }) ];
	assert.deepEqual(diagnose.onePull(l).map((e) => [ e.ts - T0, e.src ]), [ [ 101, 'eth1' ], [ 900, 'eth1.10' ] ]);
	const w = FULL.wan;
	FULL.wan = { interface: 'wan', device: 'eth1.10', phys: 'eth1', targets: [] };
	const r = report([ start ].concat(l), 0, H);
	FULL.wan = w;
	assert.match(r['WAN port link drops'], /^2/);
});

test('time not measured: only what falls into the chosen hours', () => {
	const e = [ start, ev(0, 'system', 'data_gap', { from: T0, to: T0 + 3000, len: 3000 }) ];
	const f = (clip) => diagnose.analyze(e, T0, T0 + H, { wan_device: 'eth1', clip }).findings.find((x) => x.code === 'not_measured');
	assert.equal(f(null).args.len, 3000);
	const h = f((a, b) => Math.max(0, Math.min(b, T0 + 2000) - Math.max(a, T0 + 1000)));
	assert.equal(h.args.len, 1000);
	assert.equal(f(() => 0), undefined);
});

test('a port named as its device is not written twice', () => {
	const l = FULL.ports.list;
	FULL.ports.list = [ { dev: 'lan1', label: 'lan1', up: true, speed: 1000, totals: {} }, { dev: 'lan2', label: 'TV', up: true, speed: 1000, totals: {} } ];
	const r = report([ start ], 0, H);
	FULL.ports.list = l;
	assert.ok('lan1' in r && 'TV (lan2)' in r, Object.keys(r).join());
	assert.doesNotMatch(read('isp_tester/wizard.js'), /'label', c\.value/);
});

/* the IPTV card, as { label: element after it } */
function iptvCard(more) {
	const V = load('view/isp-tester/overview.js', {});
	const o = Object.create(V);
	const st = { iptv: Object.assign({ device: 'eth1.387', direction: 'rx', state: 'playing', level: 'ok', kbps: 5000, avg: 5000, reasons: [] }, more) };
	o.last = [ { state: st, now: T0 }, { events: [] } ];
	o.allEvents = [];
	return o.renderIptv(st);
}
const classes = (n) => n.all((x) => x.attr.class).map((x) => x.attr.class).join(' ');

test('a channel that did not start after a change is yellow in the numbers too', () => {
	const kpi = (level) => iptvCard({ state: 'stalled', level }).all((x) => /ispt-kpi(?!s)/.test(x.attr.class || '')).find((x) => /STOPPED/.test(x.text));
	const w = classes(kpi('warn')), f = classes(kpi('fail'));
	assert.notEqual(w, f);
	assert.match(w, /warn/);
	assert.match(f, /fail/);
});

test('the operator silent while the router asks itself is not red', () => {
	const q = { gen: 5, silent: true, age: 400, expected: 125 };
	const a = iptvCard({ igmpq: q }).text, b = iptvCard({ igmpq: Object.assign({ router: true }, q) }).text;
	assert.match(a, /SILENT, memberships can expire/);
	assert.doesNotMatch(b, /SILENT/);
	assert.match(b, /the router asks the decoders itself/);
});

test('restarts in the report: only those of the chosen hours', () => {
	const at = new Date(T0 * 1000).getHours(), e = [ start, ev(60, 'system', 'router_reboot', { boot: T0 + 60 }), ev(5 * H, 'system', 'router_reboot', { boot: T0 + 5 * H }) ];
	assert.match(report(e, 0, 9 * H)['Router restarts'], /^2/);
	assert.match(report(e, 0, 9 * H, { from: at, to: (at + 1) % 24 || 24 })['Router restarts'], /^1/);
});

test('defaults of the Internet settings keep where collectd is read from', () => {
	const keep = read('view/isp-tester/settings.js').match(/keep: \[[^\]]*'gateway'[^\]]*\]/)[0];
	assert.match(keep, /'collectd_socket'/);
	assert.match(keep, /'rrd_dir'/);
});

test('the WAN network card gone is not the ISP; the device of a session is no card', () => {
	const e = (src) => [ start, ev(100, 'wan', 'dev_missing', {}, { src, lvl: 'err' }), ev(105, 'wan', 'wan_if_down', {}, { src: 'netifd', lvl: 'err' }),
		ev(160, 'wan', 'wan_down', {}, { lvl: 'err' }), ev(400, 'wan', 'dev_present', {}, { src }), ev(430, 'wan', 'wan_up', { dur: 270 }) ];
	const a = codes(e('eth1')), b = codes(e('pppoe-wan'), { wan_device: 'pppoe-wan', wan_ports: [ 'pppoe-wan', 'eth1' ] });
	assert.ok(a.includes('dev_missing') && !a.includes('wan_down') && !a.includes('wan_session'), String(a));
	assert.ok(b.includes('wan_session') && b.includes('wan_down') && !b.includes('dev_missing'), String(b));
});
