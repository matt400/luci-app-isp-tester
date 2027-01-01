// Review round 28, third pass over overview.js.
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

const view = (st, mods) => {
	const o = Object.create(load('view/isp-tester/overview.js', mods || {}));
	o.last = [ { state: st, now: st.ts, enabled: true, running: true }, { events: [] } ];
	return o;
};

const fail = (name) => () => Promise.reject(Object.assign(new Error('x'), { name }));

test('a history file that cannot be read for a moment does not empty the charts', async () => {
	const fsm = {};
	const hist = { t: [ T0, T0 + 60 ], s: { lvl: [ 0, 0 ] } };
	fsm.read_direct = () => Promise.resolve(JSON.stringify(hist));
	const p = view(FULL, { fs: { read_direct: (f) => fsm.read_direct(f) } });
	await p.refreshSlow();
	assert.deepEqual(p.minHist, hist);
	fsm.read_direct = fail('Error');
	await p.refreshSlow();
	assert.deepEqual(p.minHist, hist);
	/* the file is gone: the logs were cleared */
	fsm.read_direct = fail('NotFoundError');
	await p.refreshSlow();
	assert.equal(p.minHist, null);
});

test('the start of a stream whose channel was filled in later is one entry', () => {
	const o = view(FULL);
	const start = (d) => ev(100, 'iptv', 'stream_start', Object.assign({ kbps: 8000 }, d), { src: 'stream', lvl: 'info' });
	const first = ev(0, 'system', 'monitor_start', {}, { src: 'collector', lvl: 'info' });
	o.allEvents = [ first, start({ ch: '239.0.0.1, 239.0.0.2' }) ];
	o.last[1] = { events: [ start({ ch: 'Test HD', grp: '239.0.0.1' }), first ] };
	assert.deepEqual(o.events().map((e) => [ e.type, e.d.ch ]), [ [ 'stream_start', 'Test HD' ], [ 'monitor_start', undefined ] ]);
	/* two channels with lost packets in the same second stay two */
	const ts = (grp) => ev(100, 'iptv', 'ts_errors', { grp, cc: 1 }, { src: 'quality' });
	o.allEvents = [ first, ts('239.0.0.1'), ts('239.0.0.2') ];
	o.last = [ o.last[0], { events: [ ts('239.0.0.1'), first ] } ];
	assert.equal(o.events().length, 3);
});
