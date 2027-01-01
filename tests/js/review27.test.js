// Review round 27: faults that outlast the router's start or a maintenance,
// their length in the report, ends that are not known. Run: node --test tests/js/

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

const start = ev(-9 * H, 'system', 'monitor_start');

test('an outage that outlasts the start counts from there, not twice and not as nothing', () => {
	const r = report([ start, ev(0, 'wan', 'wan_down', { boot: 1 }, { lvl: 'info' }), ev(300, 'wan', 'wan_down', { still: 1 }, { lvl: 'err' }),
		ev(1500, 'wan', 'wan_up', { dur: 1500 }) ], 0, H);
	assert.match(r['Internet outages'], /^1\b/);
	assert.match(r['Internet outages'], /20/, 'the 20 min after the start');
	assert.doesNotMatch(r['Internet outages'], /25/);
});

test('the timeline says why it is there twice, and that an end is not known', () => {
	const text = new Function('_', 'E', 'rpc', 'diagnose', 'tz', src.replace(/^'require .*$/gm, '').replace(/^return view\.extend\([^]*$/m, 'return eventText;'))(_, E,
		{ declare: () => () => Promise.resolve({}) }, diagnose, tz);
	assert.match(text(ev(0, 'wan', 'wan_down', { still: 1 })), /still down after/);
	assert.match(text(ev(0, 'wan', 'v6_up', { dur: 5, no_data: true })), /not measured any more/);
	assert.match(text(ev(0, 'iptv', 'stream_lost', { dur: 5, no_data: true })), /no readings any more/);
	const q = (to) => text(ev(0, 'iptv', 'igmp_querier', { from: 'router', to, blocked: 1, vlan: 10 }));
	assert.match(q('isp'), /should be blocked/);
	assert.doesNotMatch(q('other'), /should be blocked/);
});
