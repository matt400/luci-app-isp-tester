// Review round 28, second pass over overview.js.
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
const now = () => Math.floor(Date.now() / 1000);


const kpiOf = (n, label) => n.all((x) => /ispt-kpi /.test(x.attr.class) && x.kids[0].text === label)[0].attr.class;
const tick = () => new Promise((r) => setImmediate(r));

test('the loss and the ping are coloured each for its own', () => {
	const card = (targets, reasons) => view(FULL).renderWan({ wan: { level: 'warn', device: 'eth1', targets, reasons } });
	const gw = { label: 'gateway', host: '192.0.2.1', loss: 1, rtt: 180, level: 'warn' };
	let c = card([ gw ], [ { c: 'target_degraded', t: 'gateway', loss: 1, rtt: 180, why: 'rtt' } ]);
	assert.match(kpiOf(c, 'Packet loss'), /l-ok/);
	assert.match(kpiOf(c, 'Ping'), /l-warn/);
	c = card([ Object.assign({}, gw, { loss: 30, rtt: 4 }) ], [ { c: 'target_degraded', t: 'gateway', loss: 30, rtt: 4, why: 'loss' } ]);
	assert.match(kpiOf(c, 'Packet loss'), /l-warn/);
	assert.match(kpiOf(c, 'Ping'), /l-ok/);
	c = card([ Object.assign({}, gw, { loss: 100, rtt: null, level: 'fail' }) ], [ { c: 'target_fail', t: 'gateway', loss: 100, why: 'loss' } ]);
	assert.match(kpiOf(c, 'Packet loss'), /l-fail/);
	assert.match(kpiOf(c, 'Ping'), /l-fail/);
});

test('a slow target with a little loss is named for its latency', () => {
	const o = view(FULL), slow = { loss: 3, rtt: 180, why: 'rtt' };
	assert.match(o.reasons([ Object.assign({ c: 'target_degraded', t: 'a' }, slow) ]).text, /a: high latency 180/);
	assert.match(o.reasons([ { c: 'target_degraded', t: 'a', loss: 8, rtt: 9, why: 'loss' } ]).text, /a: 8% packet loss/);
	o.allEvents = [ ev(10, 'wan', 'target_degraded', slow, { src: 'a' }) ];
	assert.match(o.renderTimeline({ from: T0, to: T0 + 100 }).text, /a: high latency 180/);
});

test('maintenance: a refused or lost request is said so', async () => {
	const said = [];
	let answer;
	const o = view(FULL, { ui: { addNotification: (t, n, c) => said.push(n.text) }, rpc: { maint: () => answer() } });
	const bar = o.renderMaint({ maint: { active: true, until: now() + 600, since: now(), note: '' } });
	const press = async (i) => { said.length = 0; bar.all((x) => x.tag === 'button')[i].on.click(); await tick(); await tick(); return said.join(); };
	const st = global.setTimeout;
	global.setTimeout = () => 0;
	try {
		answer = () => Promise.resolve({ result: false, error: 'write' });
		assert.match(await press(0), /Could not extend/);
		assert.match(await press(1), /Could not end/);
		answer = () => Promise.reject(new Error('XHR'));
		assert.match(await press(1), /Could not end the maintenance\. XHR/);
		answer = () => Promise.resolve({ result: true, running: false });
		assert.match(await press(0), /not running/);
		answer = () => Promise.resolve({ result: true, running: true });
		assert.equal(await press(0), '');
		assert.match(await press(1), /ends within one interval/);
	} finally { global.setTimeout = st; }
});

test('opened while rpcd restarts: the page is there and goes on', async () => {
	const no = () => Promise.reject(new Error('Object not found')), said = [];
	const o = view(FULL, { rpc: { status: no, events: no, set_enabled: () => Promise.resolve({ result: true }) }, poll: { add() {} },
		ui: { addNotification: (t, n) => said.push(n.text) },
		wizard: { banner: () => Promise.resolve(null) }, fs: { read_direct: () => Promise.reject(new Error('none')) } });
	o.render(await o.load());
	assert.match(o.root.text, /No answer from the router/);
	await o.toggleEnabled(false);
	assert.deepEqual(said, [], 'the switch itself worked');
});

test('the filter of the second router goes with its last entry', () => {
	const o = view(FULL);
	o.hostFilter = 'r2';
	o.allEvents = [ ev(10, 'system', 'cleared') ];
	assert.match(o.renderTimeline({ from: T0, to: T0 + 100 }).text, /Logs cleared/);
	o.allEvents = [ ev(10, 'system', 'cleared'), ev(20, 'ports', 'link_down', { dev: 'lan1' }, { host: 'r2' }) ];
	o.hostFilter = 'r2';
	assert.doesNotMatch(o.renderTimeline({ from: T0, to: T0 + 100 }).text, /Logs cleared/);
});

test('texts: a pair not measured, a bufferbloat not measured any more, a state from before the start', () => {
	const o = view(FULL);
	o.allEvents = [ ev(10, 'ports', 'cable_test', { dev: 'lan1', pairs: [ { pair: 'A', code: 'Unknown' } ] }),
		ev(20, 'wan', 'bufferbloat_ok', { dur: 700, max_add: 90, no_data: true }) ];
	const t = o.renderTimeline({ from: T0, to: T0 + 100 }).text;
	assert.match(t, /A: could not be measured/);
	assert.match(t, /Bufferbloat: not measured any more .*\+90 ms/);
	assert.doesNotMatch(t, /Bufferbloat over/);
	const card = (since) => view(FULL).renderIptv({ started: now() - 100, interval: 10, iptv: { level: 'ok', state: 'playing', device: 'eth1.10', direction: 'rx', since } }).text;
	assert.match(card(now() - 95), /for ≥ /);
	assert.doesNotMatch(card(now() - 50), /≥/);
});
