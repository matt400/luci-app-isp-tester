// Review round 28, area 09: the lower half of overview.js (cards, charts, report, polling).
// Run: node --test tests/js/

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

const start = ev(-9 * H, 'system', 'monitor_start');

const view = (st, mods) => {
	const o = Object.create(load('view/isp-tester/overview.js', mods || {}));
	o.last = [ { state: st, now: st.ts, enabled: true, running: true }, { events: [] } ];
	return o;
};
const now = () => Math.floor(Date.now() / 1000);


test('a router that cannot be reached is said so, not "Everything works" for good', async () => {
	let up = true, fn = null;
	const st = Object.assign({}, FULL, { ts: now(), interval: 10, overall: 'ok' });
	const status = () => up ? Promise.resolve({ enabled: true, running: true, now: now(), state: st, mt: 1 }) : Promise.reject(new Error('XHR'));
	const o = view(st, { poll: { add: (f) => { fn = f; } }, rpc: { status, events: () => Promise.resolve({ events: [], ver: 1 }) },
		wizard: { banner: () => Promise.resolve(null) }, fs: { read_direct: () => Promise.reject(new Error('none')) } });
	o.render([ o.last[0], o.last[1], [], null ]);
	assert.match(o.root.text, /Everything works/);
	up = false;
	await fn(); await fn();
	assert.match(o.root.text, /Everything works/, 'one lost answer is nothing yet');
	await fn();
	assert.match(o.root.text, /No answer from the router/);
	assert.doesNotMatch(o.root.text, /Everything works/);
	up = true;
	await fn();
	assert.match(o.root.text, /Everything works/);
	/* a tooltip that stays open (a phone) holds the page for a minute at most */
	let n = 0;
	o.root.querySelector = () => ({});
	o.redraw = () => { n++; };
	for (let i = 0; i < 11; i++) await fn();
	assert.equal(n, 0);
	await fn();
	assert.equal(n, 1);
});

const iptvCard = (t) => view(FULL).renderIptv({ interval: 10, iptv: Object.assign({ level: 'ok', since: now(), device: 'eth1.10', direction: 'rx', kbps: 40, avg: 8000 }, t) });
const kpiOf = (n, label) => n.all((x) => /ispt-kpi /.test(x.attr.class) && x.kids[0].text === label)[0].attr.class;

test('what trickles on in standby is no low bitrate of a channel', () => {
	assert.match(kpiOf(iptvCard({ state: 'idle' }), 'Bitrate'), /l-ok/);
	assert.match(kpiOf(iptvCard({ state: 'playing' }), 'Bitrate'), /l-warn/);
});

test('per-server DNS statistics that are switched off are not waited for', () => {
	const card = (dns) => view(FULL).renderWan({ wan: { level: 'ok', device: 'eth1', targets: [], dns: Object.assign({ err: null, last: {}, servers: [], only: [ '192.0.2.1' ], only_src: 'isp' }, dns) } }).text;
	assert.match(card({ dump: 300 }), /no statistics yet/);
	assert.doesNotMatch(card({ dump: 0 }), /no statistics yet/);
	assert.match(card({ dump: 0 }), /no per-server statistics/);
	assert.match(card({ dump: 0, only: [] }), /the WAN has no DNS servers/);
});

test('the suggestion counts the ports that lost a channel, not the other decoder\'s reports', () => {
	const o = view(FULL);
	o.allEvents = [ ev(10, 'iptv', 'port_stall', { port: 'lan1', ch: 'A' }) ].concat([ 20, 30, 40 ].map((t) => ev(t, 'iptv', 'igmp_foreign', { ch: 'B' }, { host: 'r2' })));
	const t = o.renderSuggestions({ iptv: {} }, { from: T0, to: T0 + 100 }).text;
	assert.match(t, /1× a port lost a channel/);
	assert.match(t, /\(lan1; A\)/);
});

test('the charts of the first minute stay when the first 1-minute point comes', () => {
	const o = view(FULL), h = { t: [ T0, T0 + 10, T0 + 20 ], s: {} };
	o.range = 3600;
	o.minHist = { t: [ T0 ], s: {} };
	assert.equal(o.chartData({ history: h, interval: 10 }, { from: T0 - 3000, to: T0 + 60, live: true }).h, h);
	o.minHist = { t: [ T0, T0 + 60 ], s: {} };
	assert.equal(o.chartData({ history: h, interval: 10 }, { from: T0 - 3000, to: T0 + 60, live: true }).h, o.minHist);
});

test('a channel left just before the chosen hours is no freeze in the report either', () => {
	const h = new Date((T0 + 60) * 1000).getHours(), at = (d) => (60 - new Date(T0 * 1000).getMinutes()) * 60 - new Date(T0 * 1000).getSeconds() + d;
	const freeze = (who) => report([ start, ev(at(-20), 'iptv', 'stream_stall', { who }), ev(at(40), 'iptv', 'stream_resume', { dur: 60 }) ], 0, 4 * H,
		{ from: (h + 1) % 24, to: (h + 2) % 24 || 24 })['IPTV freezes'];
	assert.match(freeze('isp'), /^1,/);
	assert.match(freeze('left'), /^0,/);
});

test('a link up since before the monitor started is up for at least that long', () => {
	const st = Object.assign({}, FULL, { started: now() - 300, interval: 10 });
	const cell = (since) => { st.ports = { level: 'ok', list: [ { dev: 'lan1', up: true, speed: 1000, totals: {}, since } ] }; return view(st).renderPorts(st).text; };
	assert.match(cell(st.started + 1), /≥ 4 min|≥ 5 min/);
	assert.doesNotMatch(cell(st.started + 100), /≥/);
});
