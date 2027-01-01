// Review round 25: faults that go on over a restart or began before the period,
// what is blamed on the ISP, texts, the settings' checks. Run: node --test tests/js/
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

const src = read('view/isp-tester/overview.js');
const fn = (n, s) => (s || src).match(new RegExp('^function ' + n + '\\([^]*?^}', 'm'))[0];
const codes = (e, ctx, a) => diagnose.analyze(e, a == null ? T0 : a, T0 + H, Object.assign({ wan_device: 'eth1' }, ctx)).findings.map((f) => f.code);
const wan = { src: 'eth1' };

test('the settings saved during an outage: one outage, whole', () => {
	const e = [ ev(-9 * H, 'system', 'monitor_start'), ev(100, 'wan', 'wan_down', {}, { lvl: 'err' }),
		ev(600, 'system', 'monitor_start', { prev: 'stopped' }), ev(2500, 'wan', 'wan_up', { dur: 2400 }) ];
	assert.match(report(e, 0, H)['Internet outages'], /^1, total 40 min/);
	const p = diagnose.periods([ ev(0, 'system', 'cpu_high'), ev(50, 'system', 'monitor_start'), ev(90, 'system', 'cpu_high_ok') ], [ 'cpu_high' ], T0 + H);
	assert.deepEqual(p.map((x) => [ x.from - T0, x.to - T0 ]), [ [ 0, 90 ] ]);
	/* the router itself restarted: over at the latest then */
	const r = diagnose.periods([ ev(0, 'system', 'cpu_high'), ev(50, 'system', 'router_reboot'), ev(900, 'system', 'cpu_high_ok') ], [ 'cpu_high' ], T0 + H);
	assert.equal(r[0].to - T0, 50);
});

test('what follows from the WAN cable is not the ISP\'s', () => {
	const e = [ ev(-9 * H, 'system', 'monitor_start'), ev(100, 'wan', 'link_down', {}, wan), ev(170, 'wan', 'wan_down', {}, { lvl: 'err' }),
		ev(175, 'wan', 'trace', { first_bad: 1, hops: [] }), ev(180, 'wan', 'target_fail', { host: '192.0.2.9', loss: 100 }, { src: '192.0.2.9', lvl: 'err' }),
		ev(220, 'wan', 'link_up', { dur: 120 }, wan), ev(260, 'wan', 'wan_up', { dur: 90 }) ];
	const c = codes(e);
	assert.ok(!c.includes('wan_down'), String(c));
	assert.ok(!c.some((x) => /trace|far/.test(x)), String(c));
	assert.ok(codes([ e[0], ev(1000, 'wan', 'wan_down', {}, { lvl: 'err' }), ev(1100, 'wan', 'wan_up', { dur: 100 }) ]).includes('wan_down'));
});

test('a short drop of the WAN link and a slower WAN port are found', () => {
	assert.ok(codes([ ev(100, 'wan', 'link_flap', { n: 1, down_s: 0.4 }, wan) ]).length > 0);
	assert.ok(codes([ ev(100, 'wan', 'speed_change', { from: 1000, to: 100 }, wan) ]).length > 0);
	assert.deepEqual(codes([ ev(100, 'wan', 'speed_change', { from: 100, to: 1000 }, wan) ]), []);
});

test('no IGMP queries since long before the period', () => {
	const e = [ ev(-9 * H, 'system', 'monitor_start'), ev(-5 * H, 'iptv', 'igmp_noquery', { silent: 260 }), ev(600, 'iptv', 'stream_stall', { dur: 5 }, { lvl: 'err' }) ];
	const has = (x) => codes(x).join(' ');
	assert.notEqual(has(e), has([ e[0], e[2] ]));
});

test('a second router silent during its maintenance is no finding', () => {
	const e = (d) => codes([ ev(100, 'system', 'peer_lost', d, { src: 'r2' }) ]);
	assert.ok(e({}).includes('peer_lost'));
	assert.ok(!e({ maint: 1 }).includes('peer_lost'));
});

test('report: a port that is gone, its state', () => {
	const st = FULL.ports.list;
	FULL.ports.list = [ { dev: 'lan1', present: false, totals: {} } ];
	const r = report([ ev(-9 * H, 'system', 'monitor_start') ], 0, H);
	FULL.ports.list = st;
	assert.match(r.lan1, /missing/);
});

test('a loss before the router was switched off is no red band until the morning', () => {
	const bands = new Function('medianStep', fn('bandsFor') + 'return bandsFor;')(() => 60);
	const v = [ 0, 0, 100, 0, 0 ], b = bands([ 0, 60, 120, 40000, 40060 ], (i) => v[i] > 50, 'red', 'x');
	assert.equal(b.length, 1);
	assert.ok(b[0].to <= 240, JSON.stringify(b));
});

test('texts: speed of the line, cable codes, a target that is gone', () => {
	const ls = new Function('_', 'fmtRate', fn('lineSpeed') + 'return lineSpeed;')(_, (v) => String(v / 1000));
	assert.equal(ls({ cap_rx: 300000, cap_tx: 50000, learned: true, learned_rx: false, learned_tx: true }).replace(/%s/g, ''), '↓ 300 (set) / ↑ 50 (highest seen)');
	assert.equal(ls({ cap_rx: 300000, cap_tx: 50000, learned: true }), '↓ 300 / ↑ 50 (highest seen)');
	const cc = new Function('_', fn('cableCode') + 'return cableCode;')((s) => '<' + s + '>');
	assert.equal(cc('Open Circuit'), '<open (cut or not connected)>');
	const V = load('view/isp-tester/overview.js', {}), o = Object.create(V);
	const text = (e, all) => {
		o.last = [ { state: FULL }, { events: [] } ];
		o.allEvents = all || [ e ];
		return o.renderTimeline({ from: T0 - 1, to: T0 + H, live: true }).text;
	};
	assert.match(text(ev(5, 'wan', 'target_ok', { host: '192.0.2.9', no_data: true }, { src: '192.0.2.9' })), /not measured any more/);
	assert.match(text(ev(5, 'ports', 'link_flap', { dev: 'lan1', n: 1, down: 1 })), /no link/);
	assert.match(text(ev(5, 'ports', 'errors', { dev: 'lan1', err: 3, crc: null })), /3 port errors(?!, of them)/);
	/* entries there are, only none of this kind */
	o.onlyProblems = true;
	assert.match(text(ev(5, 'system', 'cleared', {}, { lvl: 'info' })), /No such events in this period/);
	assert.match(text(null, []), /No events yet/);
});

test('settings: the folder for the data', () => {
	const f = new Function('_', fn('dataDirError', read('view/isp-tester/settings.js')) + 'return dataDirError;')(_);
	assert.deepEqual([ '', '/mnt/sda1', '/mnt/usb stick', '/tmpdata' ].map(f), [ null, null, null, null ]);
	for (const v of [ 'mnt/sda1', '/tmp', '/tmp/x', '/var/lib', '/mnt/../etc' ]) assert.ok(f(v), v);
});

test('Clear with monitoring off: done at once', async () => {
	const src2 = fn('confirmClear', src.replace(/^\tconfirmClear: function\(/m, '\nfunction confirmClear(').replace(/^\t},\n\n\t\/\* ---- assembly/m, '}\n/*'));
	let modal, note, redrawn = 0;
	const mk = (r) => new Function('_', 'E', 'ui', 'callClear', 'callStatus', 'callEvents', 'LAST_ST', 'LAST_EV', 'LAST_MT', src2 + 'return confirmClear;')(
		_, E, { showModal: (t, k) => { modal = new N('div', {}, k); }, hideModal() {}, addNotification: (a, n) => { note = n.text; } },
		() => Promise.resolve(r), () => Promise.resolve({}), () => Promise.resolve({ events: [] }));
	const click = async (r) => {
		const self = { redraw() { redrawn++; } };
		mk(r).call(self);
		await modal.all((n) => n.tag === 'button' && /negative/.test(n.attr.class || ''))[0].on.click();
		return note;
	};
	assert.match(await click({ result: true, done: true }), /^Logs cleared/);
	assert.equal(redrawn, 1);
	assert.match(await click({ result: true }), /within one interval/);
	assert.match(await click({ result: false }), /Could not clear/);
});

test('wizard: another WAN interface takes the old one\'s own settings with it', async () => {
	const run = async (iface) => {
		const cfg = { general: { wizard: '1' }, wan: { interface: 'wan', device: 'eth1', gateway: '192.0.2.1', interface6: 'wan6' } }, gone = [];
		let modal = null;
		const uci = { load: () => Promise.resolve(), save: () => Promise.resolve(), get: (c, s, o) => (cfg[s] || {})[o],
			sections: () => [], add: () => 'new', set() {}, unset: (c, s, o) => { gone.push(o); } };
		const W = load('isp_tester/wizard.js', { uci, rpc: { deps: () => Promise.resolve({ pm: 'opkg', tsmon: true, bridge: true, ports: [ 'lan1' ] }) },
			network: { getNetworks: () => Promise.resolve([ 'wan', 'wwan' ].map((n) => ({ getName: () => n, getProtocol: () => 'dhcp' }))) },
			ui: { showModal: (t, k) => { modal = new N('div', {}, k); }, hideModal() {}, changes: { apply() {} } } });
		await W.show();
		for (let i = 0; i < 3; i++) {
			modal.all((n) => n.tag === 'select' && n.options.some((o) => o.value === 'wwan')).forEach((n) => { n.value = iface; });
			await modal.all((n) => n.tag === 'button' && /action/.test(n.attr.class || ''))[0].on.click();
		}
		return gone;
	};
	const g = await run('wwan');
	assert.ok([ 'device', 'gateway', 'interface6', 'sfp_device' ].every((x) => g.includes(x)), String(g));
	assert.ok(!(await run('wan')).includes('gateway'));
});
