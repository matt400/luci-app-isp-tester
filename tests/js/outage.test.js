// The cause of an outage: its words (outage.js), the card, the browser's own
// check, the report, and what the analysis makes of it (diagnose.js).
// Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '../..');
const read = (f) => fs.readFileSync(path.join(ROOT, f), 'utf8');

String.prototype.format = function() {
	let i = 0; const a = arguments;
	return this.replace(/%(0?\d*)(\.\d+)?([dsf%])/g, (m, w, p, c) => c === '%' ? '%' : String(a[i++]).padStart(+w || 0, '0'));
};
class N {
	/* (LuCI writes a list among the children, or null, out as text) */
	constructor(tag, attr, kids) { if (Array.isArray(kids)) kids.forEach((k) => assert.ok(k instanceof N || typeof k === 'string', 'child: ' + k)); this.tag = tag; this.attr = attr || {}; this.kids = [].concat(kids == null ? [] : kids).filter((k) => k != null && k !== ''); }
	get text() { return this.kids.map((k) => k instanceof N ? k.text : String(k)).join(' '); }
	all(f, out = []) { if (f(this)) out.push(this); this.kids.forEach((k) => k instanceof N && k.all(f, out)); return out; }
}
global.Node = N;
global.window = { E: (t, a, k) => (k === undefined && (a instanceof N || Array.isArray(a) || typeof a !== 'object')) ? new N(t, {}, a) : new N(t, a, k) };
global.document = { documentElement: { getAttribute: () => 'en' }, addEventListener() {}, removeEventListener() {} };

const outage = global.outage = require('./outage-mod.js');
const diagnose = new Function('baseclass', '_', read('htdocs/luci-static/resources/isp_tester/diagnose.js'))({ extend: (o) => o }, (s) => s);

const table = read('root/usr/share/isp-tester/lib/wancause.uc');
const IDS = [ ...table.matchAll(/\{ id: '([KMTLSR]\d+)'/g) ].map((m) => m[1]);
const LAYERS = [ ...table.matchAll(/^\t\{ id: '([a-z]+)', bad:/gm) ].map((m) => m[1]);

const T = 1798341720, H = 3600;
const F = { time: (t) => 'T' + (t - T), dur: (s) => s + 's', num: String, save() {}, now: () => T + 100, side: (id) => id ? diagnose.causeSide(id, 'P') : 'info' };
const card = (o, data, keep) => outage.renderCard(o, data || null, keep || {}, F, () => {});
const layers = (st) => LAYERS.map((id) => ({ id, st: st[id] || null, ev: [] }));

test('every rule, layer, note and signal of the table has its words', () => {
	assert.ok(IDS.length > 50 && LAYERS.length === 12, IDS.length + ' ' + LAYERS.length);
	const none = outage.rule('no such rule');
	for (const id of IDS) {
		assert.notDeepEqual(outage.rule(id), none, id);
		assert.ok(outage.rule(id).every((t) => t.length > 10), id);
	}
	for (const l of LAYERS) assert.ok(outage.layerName(l) !== l && outage.layerHelp(l), l);
	for (const z of [ 'Z1', 'Z2', 'Z3', 'Z4', 'Z5', 'Z6', 'Z7', 'Z8' ]) assert.notEqual(outage.noteText(z, {}), z);
	const sigs = new Set([ ...table.slice(table.indexOf('const LAYERS'), table.indexOf('const NOTES')).matchAll(/\[ '([a-z0-9_]+)', /g) ].map((m) => m[1]));
	for (const s of [ 'back', 'in', 'wan' ]) sigs.delete(s);
	const bare = [ ...sigs ].filter((s) => outage.sigText(s, {}) === s && !/^[A-Z]/.test(s));
	/* (words that are a value in a list, not a signal) */
	assert.deepEqual(bare.filter((s) => ![ 'none', 'noreply', 'many', 'no', 'isp', 'some', 'wifi', 'auth', 'gw_mac', 'before', 'all' ].includes(s)), []);
});

test('a simulated outage has its start and its end in the timeline', () => {
	const say = (d) => outage.eventText({ type: 'net_sim', src: 'test', d }, { dur: String, time: String });
	assert.match(say({ op: 'start', kind: 'port' }), /Simulated Internet outage: the port towards the ISP is off/);
	assert.match(say({ op: 'end', kind: 'port', seen: 40, main: { id: 'K1', g: 'P', layer: 'link' }, back: 20 }), /over: recognized · Noticed after 40 s\..*Back 20 s after the end\./);
	assert.match(say({ op: 'end', kind: 'net', seen: null, why: 'stopped' }), /over: stopped/);
});

test('the same rules in the notifications, in both languages', () => {
	const msg = read('root/usr/share/isp-tester/lib/messages.uc');
	for (const id of IDS) assert.match(msg, new RegExp('\\t' + id + ': \\[ \'.+\', \'.+\' \\]'), id);
});

test('whose side a cause is on: a guess is on nobody\'s', () => {
	for (const id of IDS) assert.equal(diagnose.causeSide(id, 'N'), 'info', id);
	assert.deepEqual([ 'M1', 'T2', 'K1', 'M4', 'M2', 'M11', 'S2', 'nothing' ].map((i) => diagnose.causeSide(i, 'P')), [ 'isp', 'isp', 'edge', 'home', 'info', 'info', 'info', 'info' ]);
});

/* ---- the analysis */
const ev = (dt, type, d, x) => Object.assign({ ts: T + dt, lvl: 'err', area: 'wan', src: 'wan', type, d: d || {} }, x);
const down = [ ev(100, 'wan_down'), ev(110, 'target_fail', { loss: 100 }, { src: 'gateway' }), ev(400, 'target_fail', { loss: 100 }, { src: 'gateway' }),
	ev(420, 'trace', { first_bad: 1, bad_ip: null, hops: [] }), ev(900, 'wan_up', { dur: 800 }) ];
const why = (dt, id, g, x) => ev(dt, 'outage_cause', Object.assign({ id, g, kind: 'down', phase: 1 }, x), { lvl: 'info', src: 'cause' });
const run = (list) => diagnose.analyze(list.slice().sort((a, b) => a.ts - b.ts), T, T + H, {});
const of = (r, code) => r.findings.filter((f) => f.code === code)[0];

test('an outage without a cause is held against nobody', () => {
	const r = run(down);
	assert.deepEqual([ r.isp, r.home, r.verdict ], [ 0, 0, 'minor' ]);
	assert.match(diagnose.findingText(of(r, 'wan_down')), /undetermined/);
});

test('an outage follows its cause, the last word counts', () => {
	assert.equal(run(down.concat(why(130, 'M1', 'PR'))).verdict, 'isp');
	let r = run(down.concat(why(130, 'M1', 'PR'), why(960, 'M4', 'P', { end: 1 })));
	assert.deepEqual([ r.verdict, r.isp ], [ 'home', 0 ]);
	r = run(down.concat(why(130, 'M2', 'N')));
	assert.deepEqual([ r.isp, r.home ], [ 0, 0 ], 'undetermined');
	r = run(down.concat(ev(130, 'outage_cause', { unknown: 1, kind: 'down' })));
	assert.deepEqual([ r.isp, r.home ], [ 0, 0 ], 'unknown');
	assert.match(diagnose.findingText(of(run(down.concat(why(130, 'T1', 'PR'))), 'outage')), /lost your Internet session.*\(probable\)/);
});

test('the cause of a later outage is not taken for this one', () => {
	const r = run(down.concat(ev(1000, 'wan_down'), why(1040, 'M1', 'PR'), ev(1300, 'wan_up', { dur: 300 })));
	assert.deepEqual([ of(r, 'wan_down').n, of(r, 'outage').n ], [ 1, 1 ]);
});

test('a restart of the WAN by hand is no drop of the session by the ISP', () => {
	const r = run([ ev(10, 'wan_restarted', { who: 'user' }, { lvl: 'info' }), ev(12, 'wan_reconnect', { prev: 900 }, { lvl: 'warn' }) ]);
	assert.ok(!of(r, 'wan_session'));
	assert.ok(of(run([ ev(12, 'wan_reconnect', { prev: 900 }, { lvl: 'warn' }) ]), 'wan_session'));
});

/* ---- the card */
const now = { kind: 'down', since: T, main: { id: 'M1', g: 'PR', layer: 'port' }, also: [], notes: [], unknown: false, pro: [ 'stray' ], con: [], miss: [ 'loop' ], phases: [], sig: { stray: 20 } };

test('the card: an outage, after it, no data, nothing to watch', () => {
	let t = card({ layers: layers({ link: 'ok', port: 'bad' }), now }).text;
	for (const x of [ /No Internet/, /Since T0/, /beyond the router's port/, /What to do:/, /probable/, /20 single frames/ ]) assert.match(t, x);
	const last = Object.assign({}, now, { to: T + 50, dur: 50, fixed_by: 'wan_restart', back_first: 'tv' });
	t = card({ layers: layers({ link: 'ok' }), now: null, last }).text;
	for (const x of [ /Internet works/, /Last outage: T0 – T50, 50s/, /a restart of the WAN interface/, /TV came back first/ ]) assert.match(t, x);
	t = card({ layers: layers({}), now: null, last: null }).text;
	assert.match(t, /no data yet/);
	assert.doesNotMatch(t, /Internet works/);
	assert.equal(card(null), '');
});

test('a second cause and the notes are on the card too', () => {
	const t = card({ layers: layers({ port: 'bad' }), now: Object.assign({}, now, { also: [ { id: 'R11', g: 'P', layer: 'lan' } ], notes: [ 'Z5', 'Z6' ] }) }).text;
	for (const x of [ /Also: Another device at home gives out addresses/, /same time of day/, /restarted by itself/ ]) assert.match(t, x);
	assert.doesNotMatch(t, /\[object/);
});

test('an unknown combination and a check that still runs are said so', () => {
	const c = (x) => card({ layers: layers({ port: 'bad' }), now: Object.assign({}, now, { main: null }, x) }).text;
	assert.match(c({ unknown: true }), /It breaks at: Port\..*do not fit any known cause/);
	assert.match(c({ unknown: false }), /still checking/);
	assert.doesNotMatch(c({ unknown: false }), /What to do/);
});

test('a step that did not help twice gives way to the next one', () => {
	const c = (id, low) => outage.advice({ id, g: 'N', low }, diagnose.causeSide(id, 'P'));
	assert.doesNotMatch(c('T1'), /Next step/);
	assert.match(c('T1', 1), /did not help.*call the ISP/);
	assert.match(c('M4', 1), /did not help.*restart the router/);
});

test('a value that is gone is not made up', () => {
	const t = card({ layers: layers({ port: 'bad' }), now: Object.assign({}, now, { pro: [ 'gw_arp' ], sig: {} }) }).text;
	assert.doesNotMatch(t, /answers on the line/);
});

test('the history: too little data is said, not compared', () => {
	const side = (days) => ({ days, outages: 1, freezes: 0 });
	const data = (enough) => ({ list: [], changes: [ { ts: T, k: 'file', n: '/etc/config/network' } ], compare: { ts: T, k: 'openwrt', n: '25.12.7', before: side(1), after: side(4), enough }, patterns: [], snaps: [] });
	assert.match(card({ layers: [] }, data(false)).text, /Too little data/);
	assert.match(card({ layers: [] }, data(true)).text, /Outages a day/);
});

/* ---- the browser's own check */
test('what the browser reached, did not reach, or may not try', async () => {
	const listeners = [];
	document.addEventListener = (n, f) => listeners.push(f);
	const with_ = (f) => { global.fetch = f; return outage.reach([ 'https://192.0.2.1/', 'https://192.0.2.2/' ], 200); };
	assert.equal(await with_((u) => u.includes('.2/') ? Promise.resolve({}) : Promise.reject(new TypeError())), 1);
	assert.equal(await with_(() => Promise.reject(new TypeError())), 0);
	assert.equal(await with_(() => new Promise(() => {})), 0, 'no answer in time');
	assert.equal(await with_(() => { setTimeout(() => listeners.forEach((f) => f()), 5); return Promise.reject(new TypeError()); }), -1);
	assert.match(outage.browserText(-1, 0), /not allowed/);
	assert.match(outage.browserText(1, 0), /DNS/);
});

/* ---- the report */
test('the report: facts, what cannot be told, the question to the ISP', () => {
	const x = String, row = (k, v) => k + '=' + v + '\n';
	const o = { from: T, to: T + 900, dur: 900, kind: 'down', main: { id: 'T2', g: 'PR' }, fixed_by: 'wan_restart', stray: 2, stray_ts: [ T + 5 ],
		phases: [ { from: T, to: T + 600, main: { id: 'M1', g: 'PR' } }, { from: T + 600, to: T + 900, main: { id: 'T2', g: 'PR' } } ] };
	const r = (l) => outage.report({ list: l }, T - 10, T + 5000, x, row, F);
	const h = r([ o ]);
	for (const w of [ /Nothing but single frames arrived/, /did not answer ARP/, /cannot be told from the router/, /Question to the ISP.*T0 – T900/ ]) assert.match(h, w);
	assert.doesNotMatch(r([ Object.assign({}, o, { main: { id: 'M4', g: 'P' } }) ]), /Question to the ISP/, 'the router\'s own fault');
	assert.equal(r([]), '');
	assert.equal(r([ Object.assign({}, o, { from: T - 9000, to: T - 8000 }) ]), '', 'before the period');
});

/* ---- part D: the tests and the repair */
const R = (x) => Object.assign({ on: false, watchdog: false, run: null, step: null, done: [], done_ts: null, port_left: 6, loop: null, loop_ref: null, loop_tool: true, ab: null, ab_n: null, said: null }, x);
const quiet = (x, sig) => ({ layers: layers({ port: 'bad' }), offload: 'sw', repair: R(x), now: Object.assign({}, now, { stray: 0, sig: Object.assign({ silent: 'all' }, sig) }) });
const fine = (x, sig) => ({ layers: layers({ link: 'ok' }), offload: 'sw', repair: R(x), now: null, last: null, sig: Object.assign({ wan_down: false, link: true }, sig) });
const FP = Object.assign({}, F, { peer: true });
const can = (o, f) => Object.entries(outage.offers(o, f || FP)).filter((x) => x[1]).map((x) => x[0]).join();

test('a test is offered only where it can tell something', () => {
	assert.equal(can(quiet()), 'loop,pc');
	assert.equal(can(quiet({ loop_ref: 1 })), 'loop,pc');
	assert.equal(can(quiet({ loop_ref: 0 })), 'pc', 'says nothing on this port');
	assert.equal(can(quiet({ loop_tool: false })), 'pc');
	assert.equal(can(quiet({}, { stray: 3 })), '', 'single frames came: the port receives');
	assert.equal(can(quiet({}, { silent: 'wan' })), '');
	assert.equal(can(quiet({ run: 'repair' })), '', 'one thing at a time');
	assert.equal(can(fine()), 'ref');
	for (const o of [ fine({ loop_ref: 1 }), fine({ loop_ref: 0 }), fine({ loop_tool: false }), fine({}, { wan_down: true }), fine({}, { wan_down: undefined }) ]) assert.equal(can(o), '');
	const lan = { layers: [], offload: 'sw', repair: R(), now: Object.assign({}, now, { kind: 'lan', main: { id: 'R13', g: 'N' }, sig: {} }) };
	assert.equal(can(lan), 'offload');
	assert.equal(can(lan, F), '', 'no second router');
	assert.equal(can(Object.assign({}, lan, { offload: 'off' })), '');
	assert.equal(can({ now, repair: undefined }), '', 'an older collector');
});

test('what is missing names no test that is not offered', () => {
	const t = (o) => outage.renderCard(o, null, { ev: true }, FP, () => {}).text;
	const o = (x, stray) => { const q = quiet(x, { stray }); q.now.miss = [ 'loop', 'pc', 'outside' ]; return q; };
	assert.match(t(o({}, 0)), /A test of the router's port.*A test with a computer.*A look from outside/s);
	assert.doesNotMatch(t(o({ loop_ref: 0 }, 0)), /A test of the router's port/);
	const m1 = t(o({}, 5));
	assert.doesNotMatch(m1, /A test of the router's port|A test with a computer/);
	assert.match(m1, /A look from outside/);
});

test('the result of the port test, with and without a try on a good line', () => {
	const t = (res, healthy, ref) => outage.loopText({ res, healthy }, ref);
	assert.match(t('back', true), /will mean something/);
	assert.match(t('lost', true, 0), /says nothing on this router/);
	assert.match(t('back', false), /beyond it/);
	assert.match(t('lost', false, 1), /port does not work/);
	assert.match(t('lost', false, null), /proves nothing/);
	assert.match(t('unsup', false), /Nothing was changed/);
});

test('the offloading is blamed only after two rounds', () => {
	assert.match(outage.abText({ res: [ 'stall', 'ok', 'stall', 'ok' ], n: 2 }), /is the cause/);
	assert.match(outage.abText({ res: [ 'stall', 'ok', 'ok', 'ok' ], n: 1 }), /not enough/);
	assert.match(outage.abText({ res: [ 'ok', 'ok', 'ok', 'ok' ], n: 0 }), /not the cause/);
	assert.match(outage.abText({ res: [ 'noconn', 'ok', 'ok', 'ok' ], n: 0 }), /no result/);
	assert.match(outage.abText({ why: 'no_peer' }), /no result.*second router/i);
});

test('the repair on the card: what runs, what helped, what is in its way', () => {
	const T1 = T + 50, txt = (o) => outage.renderCard(o, null, {}, FP, () => {}).text;
	assert.match(txt(quiet({ on: true, run: 'repair', step: 'renew', done: [ { step: 'arp', ok: 0 } ] })), /repair is running.*Now: asked for the address again.*Before: asked for the gateway again – it did not help/s);
	let t = txt(quiet({ on: true, done: [ { step: 'port', ok: 1 } ], done_ts: T1, port_left: 5 }));
	assert.match(t, /off and on – it helped/);
	assert.match(t, /does not prove whose fault.*5 more times/s);
	t = txt(quiet({ on: true, done: [ { step: 'restart', ok: 1 } ], done_ts: T - 9000 }));
	assert.doesNotMatch(t, /it helped/, 'a round of an outage before');
	assert.match(txt(quiet({ on: true, watchdog: true })), /wan-watchdog.*does nothing/s);
	assert.doesNotMatch(txt(quiet({ on: false, watchdog: true })), /wan-watchdog/);
	assert.match(txt(quiet({ said: { op: 'loop', err: 'tv_test', ts: T1 } })), /Not started: An IPTV test/);
	assert.match(txt(fine({ loop: { ts: T1, res: 'back', healthy: true, link: -1 }, loop_ref: 1 })), /link did not come back/);
});

test('nothing starts before it was said what is interrupted', async () => {
	const calls = []; let modal = null;
	const el = global.window.E;
	const mod = require('./outage-mod.js').loadWith({ declare: (o) => (...a) => { calls.push([ o.method, ...a ]); return Promise.resolve({ result: true }); } },
		{ showModal: (h, k) => { modal = new N('div', {}, k); }, hideModal() {} }, el);
	mod.loopDialog(false);
	assert.match(modal.text, /Internet AND TV for about 15 seconds/);
	assert.deepEqual(calls, []);
	const go = modal.all((n) => n.tag === 'button').pop();
	await go.attr.click();
	assert.deepEqual(calls, [ [ 'outage_act', 'loop', true, false, '' ] ]);
	mod.offloadDialog();
	assert.match(modal.text, /up to 10 minutes.*slower.*comes back by itself/s);
	let then = 0;
	mod.simDialog('port', { watchdog: true }, true, () => then++);
	assert.match(modal.text, /no Internet AND no TV.*at most after 3.*wan-watchdog.*simulated/s);
	await modal.all((n) => n.tag === 'button').pop().attr.click();
	assert.deepEqual([ calls.pop(), then ], [ [ 'outage_act', 'sim', true, false, 'port' ], 1 ]);
	mod.simDialog('net', {}, true);
	assert.match(modal.text, /TV goes on.*already may go on/s);
	assert.doesNotMatch(modal.text, /wan-watchdog/);
	mod.pcDialog();
	assert.match(modal.text, /VLAN/);
	await modal.all((n) => n.tag === 'button' && /got no connection/.test(n.text))[0].attr.click();
	assert.deepEqual(calls[1], [ 'outage_act', 'pc', false, false, '' ]);
});

test('a simulated outage: noticed, named, or not', () => {
	const v = (x) => outage.simVerdict(Object.assign({ kind: 'net', seen: 40, back: 12, main: null, layer: null, why: null }, x));
	assert.equal(v({ main: { id: 'T1', g: 'PR', layer: 'gw' } })[0], 'ok');
	assert.equal(v({ kind: 'port', main: { id: 'K1', g: 'P', layer: 'link' } })[0], 'ok');
	assert.equal(v({ main: { id: 'K1', g: 'P', layer: 'link' } })[1], 'wrong cause');
	assert.match(v({ layer: 'beyond' })[2], /Noticed after 40 s.*ISP network/);
	assert.equal(v({ seen: null })[1], 'not noticed');
	assert.equal(v({ seen: null, why: 'stopped' })[0], 'unknown');
	assert.match(v({ why: 'nft', seen: null, back: 0 })[2], /firewall did not take/);
	assert.match(v({ back: null })[2], /did not come back within 5 minutes/);
	const c = outage.renderCard({ layers: layers({ gw: 'bad' }), now: Object.assign({}, now, { sim: 1 }), repair: R({ run: 'sim' }) }, null, {}, FP, () => {}).text;
	assert.match(c, /simulated/);
	assert.doesNotMatch(c, /What to do/, 'nobody is to be called for it');
});

test('the tests tab: what can be started, and what became of a request', () => {
	const src = read('htdocs/luci-static/resources/isp_tester/nettest.js');
	const net = new Function('baseclass', 'ui', 'dom', 'tz', 'outage', 'diagnose', 'tv', '_', src)({ extend: (o) => o }, {}, {}, {}, outage, diagnose, {}, (s) => s);
	assert.equal(net.blocked('loop', fine()), '');
	assert.match(net.blocked('loop', fine({ loop_ref: 0 })), /says nothing/, 'not interrupted for nothing');
	assert.match(net.blocked('loop', fine({ loop_tool: false })), /isp-tester-tsmon/);
	assert.equal(net.blocked('loop', quiet()), '');
	assert.match(net.blocked('loop', quiet({ loop_ref: 0 })), /says nothing/);
	assert.match(net.blocked('loop', quiet({}, { stray: 3 })), /receives/);
	assert.equal(net.blocked('sim', fine()), '');
	assert.match(net.blocked('sim', quiet()), /Only while the Internet works/);
	assert.match(net.blocked('sim', fine({ run: 'loop' })), /running/);
	assert.match(net.blocked('sim', { layers: [] }), /Update the package/);
	const ask = { op: 'loop', ts: T };
	assert.equal(net.waiting(null, R(), T), null);
	assert.equal(net.waiting(ask, R(), T + 10), 'wait');
	assert.equal(net.waiting(ask, R(), T + 100), 'late', 'it is said when no answer comes');
	assert.equal(net.waiting(ask, R({ loop: { ts: T - 50, res: 'back' } }), T + 10), 'wait', 'the result of before is not the answer');
	assert.equal(net.waiting(ask, R({ loop: { ts: T + 5, res: 'failed' } }), T + 10), null);
	assert.equal(net.waiting(ask, R({ said: { op: 'loop', err: 'busy', ts: T + 2 } }), T + 10), null);
	assert.equal(net.waiting(ask, R({ run: 'loop' }), T + 10), null);
	assert.equal(net.loopChip({ res: 'lost', healthy: true })[0], 'unknown', 'no fault of a line that works');
	assert.equal(net.abChip({ why: 'no_peer' })[0], 'unknown');
});

test('the tests tab: a port test that says nothing has no button', async () => {
	const src = read('htdocs/luci-static/resources/isp_tester/nettest.js');
	const view = async (state) => {
		const out = Object.assign({}, outage, { E: global.window.E, load: () => Promise.resolve({ now: T, running: true, role: 'main', state }) });
		const net = new Function('baseclass', 'ui', 'dom', 'tz', 'outage', 'diagnose', 'tv', '_', src)({ extend: (o) => o }, {},
			{ content: (n, k) => { n.kids = [].concat(k).filter((x) => x); } }, { format: () => 'then' }, out, diagnose, { num: String }, (s) => s);
		const p = net.create();
		await p.refresh();
		return p.node.all((n) => n.attr.class === 'ispt-test' && /^Test the port/.test(n.text))[0];
	};
	const buttons = (n) => n.all((x) => x.tag === 'button').length;
	assert.equal(buttons(await view(fine())), 1);
	const lost = { ts: T - 50, res: 'lost', healthy: true, link: 4.5 };
	for (const o of [ fine({ loop_ref: 0, loop: lost }), fine({ loop_ref: 0 }), quiet({ loop_ref: 0 }) ]) {
		const c = await view(o);
		assert.equal(buttons(c), 0);
		assert.match(c.text, /says nothing on this router.*test with a computer.*tried again/s);
		assert.doesNotMatch(c.text, /even on a good line|15 s/, 'said once');
	}
	assert.match((await view(fine({ loop_ref: 0, loop: Object.assign({}, lost, { link: -1 }) }))).text, /link did not come back/);
});
