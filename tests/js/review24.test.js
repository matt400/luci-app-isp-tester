// Review round 24: the whole view files evaluated with stand-ins for LuCI's
// modules - the ISP report, the timeline, the VLAN scan, the wizard and the
// settings page. Run: node --test tests/js/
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
function report(events, from, to) {
	const V = load('view/isp-tester/overview.js', {});
	const o = Object.create(V);
	o.last = [ { state: FULL, now: T0 + 10 * H }, { events: [] } ];
	o.allEvents = events;
	let html = '';
	o.writeReport({ from: T0 + from, to: T0 + to }, { document: { open() {}, write(h) { html = h; }, close() {} } }, null);
	const rows = {};
	html.replace(/<tr><th>([^<]*)<\/th><td>([^<]*)<\/td><\/tr>/g, (m, k, v) => { rows[k] = v; });
	return rows;
}

test('report: an outage that began before the period is counted, its time in the period', () => {
	const r = report([ ev(-9 * H, 'system', 'monitor_start'), ev(-H, 'wan', 'wan_down'), ev(H / 2, 'wan', 'wan_up', { dur: 1.5 * H }) ], 0, 5 * H);
	assert.equal(r['Internet outages'], '1, total 30 min 0 s, longest 1 h 30 min');
	const n = report([ ev(-9 * H, 'system', 'monitor_start'), ev(-2 * H, 'wan', 'wan_down'), ev(-H, 'wan', 'wan_up', { dur: H }) ], 0, 5 * H);
	assert.match(n['Internet outages'], /^0, /);
});

test('report: the router\'s own start, a cable test and the second router\'s restart are no faults', () => {
	const src = { src: 'eth1' };
	const r = report([ ev(-H, 'system', 'monitor_start'),
		ev(10, 'wan', 'link_down', { dev: 'eth1', boot: 1 }, src), ev(20, 'wan', 'wan_if_down', { boot: 1 }),
		ev(30, 'wan', 'link_down', { dev: 'eth1', ctest: 1 }, src), ev(50, 'wan', 'link_flap', { dev: 'eth1' }, src),
		ev(60, 'ports', 'link_down', { dev: 'lan1', peer: 'r2' }, { src: 'lan1' }), ev(70, 'ports', 'link_down', { dev: 'lan1' }, { src: 'lan1' }) ], 0, H);
	assert.equal(r['WAN port link drops'], '1×');          /* the blink */
	assert.equal(r['WAN session drops (PPPoE/DHCP)'], '0×');
	assert.match(r.lan1, /link drops 1×/);
});

test('maintenance cut by a restart ends at its planned end', () => {
	const src = read('view/isp-tester/overview.js');
	const maintIn = new Function(src.match(/^function maintIn\([^]*?^}/m)[0] + 'return maintIn;')();
	const m = (ts, until, extend) => ({ ts, type: 'maint_start', d: { until, note: '', ...(extend ? { extend: true } : {}) } });
	const e = (ts) => ({ ts, type: 'maint_end', d: {} });
	const p = (l) => l.map((x) => [ x.from, x.to ]);
	assert.deepEqual(p(maintIn([ m(100, 1900), m(90000, 91800), e(90500) ], 0, 1e6, 1e6)), [ [ 100, 1900 ], [ 90000, 90500 ] ]);
	assert.deepEqual(p(maintIn([ m(100, 1900), m(1000, 4000, true), e(3000) ], 0, 1e6, 1e6)), [ [ 100, 3000 ] ]);
});

test('ping under load, slow channel start, ports without counters', () => {
	const src = read('view/isp-tester/overview.js');
	const fn = (n) => src.match(new RegExp('^function ' + n + '\\([^]*?^}', 'm'))[0];
	const bloatText = new Function('_', 'fmtMs', fn('bloatText') + 'return bloatText;')(_, (v) => v + ' ms');
	assert.match(bloatText({ idle_avg: 10, base: 10, load_avg: 8, load_n: 3, bloat_n: 0 }), /\(-2 ms\)/);
	assert.match(bloatText({ idle_avg: 10, base: 10, load_avg: 50, load_n: 3, bloat_n: 3 }), /\(\+40 ms\)/);

	const V = load('view/isp-tester/overview.js', {}), o = Object.create(V);
	o.details = () => null; o.reasons = () => null;
	const kp = (tot) => {
		const card = o.renderPorts({ ports: { level: 'ok', list: [ { dev: 'lan1', level: 'ok', totals: tot } ] } });
		return card.all((n) => /ispt-kpi\b/.test(n.attr.class || '')).map((n) => n.text);
	};
	const none = kp({}).join('|'), zero = kp({ rx_errors: 0, rx_dropped: 0, carrier_changes: 0 }).join('|');
	assert.equal((none.match(/–/g) || []).length, 3, none);
	assert.equal((zero.match(/–/g) || []).length, 0, zero);
});

test('the timeline says when it is cut', () => {
	const V = load('view/isp-tester/overview.js', {}), o = Object.create(V);
	const list = (n) => {
		o.last = [ { state: FULL }, { events: [] } ];
		o.allEvents = Array.from({ length: n }, (x, i) => ev(i, 'wan', 'wan_down', {}, { src: 's' + i }));
		return o.renderTimeline({ from: T0 - 1, to: T0 + H, live: true }).text;
	};
	assert.match(list(201), /Only the newest 200 of 201 entries/);
	assert.doesNotMatch(list(200), /Only the newest/);
});

test('analysis: a channel changed during overload is no problem; a cable test on the WAN port no lost link', () => {
	const codes = (e) => diagnose.analyze(e, T0, T0 + H, { wan_device: 'eth1' }).findings.map((f) => f.code);
	const zap = [ ev(10, 'system', 'cpu_high'), ev(20, 'iptv', 'stream_stall', { who: 'left' }), ev(60, 'system', 'cpu_high_ok') ];
	assert.ok(!codes(zap).includes('router_busy'));
	const real = [ ev(10, 'system', 'cpu_high'), ev(20, 'iptv', 'stream_stall', {}, { lvl: 'err' }), ev(60, 'system', 'cpu_high_ok') ];
	assert.ok(codes(real).includes('router_busy'));
	assert.deepEqual(codes([ ev(10, 'wan', 'link_down', { dev: 'eth1', ctest: 1 }, { src: 'eth1', lvl: 'info' }) ]), []);
});

test('VLAN scan: one that runs already is waited for', async () => {
	let polls = 0;
	const timers = [];
	window.setTimeout = (f) => { timers.push(f); return 0; };
	const run = { state: 'running', dev: 'wan', seconds: 10, ports: [ 'wan' ] };
	const V = load('view/isp-tester/vlans.js', { rpc: { vlan_scan: () => Promise.resolve({ result: false, error: 'busy' }), vlan_scan_status: () => { polls++; return Promise.resolve(run); } } });
	const o = Object.create(V);
	o.renderVlans();
	await new Promise((r) => setImmediate(r));
	assert.equal(timers.length, 1, 'found running when the page was opened');
	await o.vlanScan();
	await new Promise((r) => setImmediate(r));
	assert.equal(polls, 2, 'busy: asked for its state');
	assert.match(o.vsBody.text, /Listening on wan/);
	window.setTimeout = () => 0;
});

/* the wizard, clicked through to the end: what it saved */
async function wizard(cfg, nets, change) {
	const set = {}, ports = cfg.port || [];
	let modal = null;
	const uci = {
		load: () => Promise.resolve(), save: () => Promise.resolve(), get: (c, s, o) => (cfg[s] || {})[o],
		sections: () => ports, add: () => { set.added = (set.added || 0) + 1; return 'new' + set.added; }, set: (c, s, o, v) => { set[s + '.' + o] = v; }, unset: (c, s, o) => { delete set[s + '.' + o]; }
	};
	const W = load('isp_tester/wizard.js', { uci, rpc: { deps: () => Promise.resolve({ pm: 'opkg', tsmon: true, bridge: true, ports: [ 'lan1', 'lan2' ] }) },
		network: { getNetworks: () => Promise.resolve(nets.map((n) => ({ getName: () => n, getProtocol: () => 'dhcp' }))) },
		ui: { showModal: (t, k) => { modal = new N('div', {}, k); }, hideModal() {}, changes: { apply() {} } } });
	await W.show();
	const all = () => modal.all((n) => n.tag === 'input' || n.tag === 'select');
	for (let i = 0; i < 3; i++) {
		if (change) all().forEach(change);
		const b = modal.all((n) => n.tag === 'button' && /action/.test(n.attr.class || ''))[0];
		await b.on.click();
	}
	return set;
}

test('wizard: what the user switched off stays off', async () => {
	const s = await wizard({ general: { wizard: '1' }, wan: { interface: 'wan' }, iptv: { vlan: '20', quality: '0', names: '1' } }, [ 'lan', 'wan' ]);
	assert.equal(s['iptv.quality'], '0');
	assert.equal(s['iptv.names'], undefined, 'channel names left as they were');
	const first = await wizard({ iptv: { quality: '0' } }, [ 'lan', 'wan' ]);
	assert.deepEqual([ first['iptv.quality'], first['iptv.names'] ], [ '1', '1' ]);
});

test('wizard: an interface that does not exist is not replaced by "lan"', async () => {
	assert.equal((await wizard({}, [ 'lan', 'guest', 'wwan' ]))['wan.interface'], 'wwan');
	assert.equal((await wizard({ wan: { interface: 'isp' } }, [ 'lan', 'isp' ]))['wan.interface'], 'isp');
});

test('wizard: a port switched off in the settings can be watched again', async () => {
	const s = await wizard({ port: [ { '.name': 'p0', device: 'lan1', enabled: '0' }, { '.name': 'p1', device: 'lan2' } ] }, [ 'wan' ],
		(n) => { if (n.value === 'lan1') { assert.ok(!n.disabled); n.checked = true; } });
	assert.equal(s['p0.enabled'], '1');
	assert.equal(s.added, undefined, 'no second section for it');
});

test('settings: a time not in the list is offered, "08" saved as 8', async () => {
	const opts = {}, saved = {};
	const mk = (type) => ({ section: () => mk(), option(t, n) {
		const o = { t, vals: [], value(v) { this.vals.push(v); }, depends() {}, render: () => new N('div') };
		if (!opts[n]) opts[n] = o;
		return o;
	}, render: () => null });
	class V0 {}
	V0.prototype.write = function(id, v) { saved[id] = v; };
	const Lst = class extends V0 {};
	const S = load('view/isp-tester/settings.js', {
		form: { Map: { extend: () => function() { return mk(); } }, Value: V0, ListValue: Lst, Flag: V0, DummyValue: V0, Button: V0 },
		uci: { get: (c, s, o) => o === 'keep_h' ? '72' : null, load: () => Promise.resolve() } });
	S.render([ {}, {}, null, null ]);
	assert.ok(opts.keep_h.vals.includes('72'), String(opts.keep_h.vals));
	opts.interval.write('general', '08');
	assert.equal(saved.general, '8');
});
