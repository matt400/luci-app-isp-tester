// The Tester part of the Tests tab: the overall answer, the text to pass on, the
// cases of diagnose.js, an older page in the cache. Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '../..'), RES = path.join(ROOT, 'htdocs/luci-static/resources/isp_tester');
const read = (f) => fs.readFileSync(path.join(RES, f), 'utf8');
String.prototype.format = function() { let i = 0; const a = arguments; return this.replace(/%(\.\d+)?[dsf%]/g, (m) => m === '%%' ? '%' : String(a[i++])); };
const _ = (s) => s, ext = { extend: (o) => o };
global.window = { E: (...a) => a };
global.outage = require('./outage-mod.js');
const tv = new Function('baseclass', '_', 'document', read('tvtext.js'))(ext, _, { documentElement: { getAttribute: () => 'en' } });
const cases = new Function('baseclass', read('cases.js'))(ext), sha256 = new Function('baseclass', read('sha256.js'))(ext);
const diag = (src) => new Function('baseclass', '_', src)(ext, _);
const load = (diagnose, L, fetch) => new Function('baseclass', 'rpc', 'ui', 'dom', 'tz', 'outage', 'diagnose', 'tv', 'sha256', 'cases', '_', 'L', 'fetch', read('selftest.js'))(ext,
	{ declare: () => () => Promise.resolve({}) }, {}, {}, {}, global.outage, diagnose, tv, sha256, cases, _, L, fetch);
const T = load(diag(read('diagnose.js')), {}, null);

/* what the router's part can answer, from its source */
function codes() {
	const out = [], lib = (f) => fs.readFileSync(path.join(ROOT, 'root/usr/share/isp-tester/lib', f), 'utf8');
	for (const [ f, more ] of [ [ 'scrun.uc', '' ], [ 'scmeas.uc', '' ] ]) {
		const src = lib(f) + more;
		src.replace(/^function (sc_\w+)\([^]*?^}/gm, (body, name) => {
			const own = { sc_folder: 'folder', sc_collectd: 'collectd', sc_ping: 'ping', sc_wan: 'wan', sc_vlan: 'vlan' }[name];
			body.replace(/res\((id|'\w+'), ([^;]*?)\)/g, (m, id, rest) => {
				id = id === 'id' ? own : id.slice(1, -1);
				rest.replace(/'([a-z_]+)'/g, (x, c) => { if (!/^(ok|problem|unknown|na|no_vlan_snooping)$/.test(c)) out.push([ id, c ]); });
			});
			if (name === 'sc_tsmon') [ 'stopped', 'silent' ].forEach((c) => out.push([ 'tsmon', c ]));
		});
	}
	return out;
}

test('every answer of the router has its sentence', () => {
	const l = codes();
	assert.ok(l.length > 90, l.length);
	const none = l.filter(([ id, c ]) => !(T.TEXT[id] || {})[c] && !T.ANY[c]);
	assert.deepEqual(none, []);
	for (const c of [ 'all', 'wrong', 'not_tried', 'no_cases', 'no_tsmon', 'failed', 'time', 'busy' ]) assert.ok(T.ANY[c], c);
	const ids = new Set(T.CHECKS.map((c) => c[1]));
	assert.deepEqual([ ...new Set(l.map((x) => x[0])) ].filter((id) => !ids.has(id)), []);
	/* and no sentence throws when its numbers are there */
	const d = { n: 3, ok: 2, a: 1, b: 2, s: 9, iv: 60, age: 5, h: 3, mb: 1.5, up: 2, ev: 4, last: 5, ts: 5, dir: '/mnt', f: 'x', err: 'e', names: [], ports: 'lan1', dev: 'eth1', msg: 'm', less: 'y', what: 'filter', more: 'x', bad: [ { name: 'a channel change', f: 'x', why: 'columns', what: 'link', dev: 'lan1', k: 'rx', truth: 'loss', got: 'none', n: 1, line: 2, a: 1, b: 2, host: 'h' } ] };
	for (const id in T.TEXT) for (const c in Object.assign({}, T.ANY, T.TEXT[id])) assert.doesNotMatch(T.sentence({ id, c, d }, String).join(' '), /undefined|^[a-z]+(_[a-z]+)*$/, id + ' ' + c);
});

const all = (st, more) => T.CHECKS.filter((c) => c[1] !== 'who').map((c) => Object.assign({ id: c[1], g: c[0], st, c: 'x' }, (more || {})[c[1]]));
const WHO = { st: 'ok', c: 'all', d: { n: 12, ok: 12 } };
const say = (list, who, off) => T.overall(T.ordered(list, who), off);

test('one answer for all of it', () => {
	assert.deepEqual(say(all('ok'), WHO), [ 'ok', 'All checks passed' ]);
	assert.deepEqual(say(all('ok', { rate: { st: 'na' } }), WHO)[0], 'ok');
	assert.deepEqual(say(all('ok', { rate: { st: 'unknown' }, log: { st: 'unknown' } }), WHO), [ 'unknown', 'It works, but 2 things could not be checked' ]);
	assert.equal(say(all('ok', { rate: { st: 'unknown' }, log: { st: 'problem' } }), WHO)[1], 'The tester does not work properly');
	assert.equal(say(all('ok'), { st: 'problem' })[0], 'problem');
	assert.equal(say(all('na'), WHO, true)[0], 'unknown');
});

test('no data is never "passed"', () => {
	assert.equal(say(all('ok').slice(1), WHO)[1], 'It works, but 1 things could not be checked');
	assert.equal(say([], null)[0], 'unknown');
	assert.equal(say(all('na'), { st: 'na' })[0], 'unknown');
});

test('the cases go through the diagnose.js of the page, and a broken rule is named', () => {
	const good = T.tryCases();
	assert.deepEqual([ good.st, good.d.ok, good.d.n ], [ 'ok', 12, 12 ]);
	const src = read('diagnose.js'), broken = diag(src);
	const real = broken.analyze;
	broken.analyze = (...a) => { const r = real.apply(broken, a); return r.verdict === 'home' ? Object.assign(r, { verdict: 'isp' }) : r; };
	const bad = load(broken, {}, null).tryCases();
	assert.equal(bad.st, 'problem');
	assert.deepEqual(bad.d.bad.find((b) => b.name === 'lost inside the router'), { name: 'lost inside the router', truth: 'home', got: 'isp' });
	assert.match(T.sentence(Object.assign({ id: 'who' }, bad), String)[0], /lost inside the router – really: the home network, the tester says: the ISP/);
	/* one that throws */
	assert.equal(load({ analyze: () => { throw new Error('x'); } }, {}, null).tryCases().st, 'problem');
});

test('every case has a name in the language of the page', () => {
	const names = JSON.parse(fs.readFileSync(path.join(ROOT, 'tsmon/cases/captures.json'))).concat(JSON.parse(fs.readFileSync(path.join(ROOT, 'root/usr/share/isp-tester/cause-cases.json')))).map((c) => c.name).concat(cases.names);
	assert.equal(names.length, 39);
	assert.deepEqual(names.slice().sort(), Object.keys(T.NAMES).sort());
});

test('an older page in the cache is noticed', async () => {
	const L = { env: { base_url: '/luci-static/resources', resource_version: '1.2' } }, urls = [];
	const fetch = (u, o) => { urls.push(u, o.cache); return Promise.resolve({ ok: true, arrayBuffer: () => Promise.resolve(new TextEncoder().encode('old').buffer) }); };
	const M = load(null, L, fetch);
	assert.equal(await M.sameFiles({ diagnose: sha256.hex('old') }), true);
	assert.deepEqual(urls, [ '/luci-static/resources/isp_tester/diagnose.js?v=1.2', 'force-cache' ]);
	assert.equal(await M.sameFiles({ diagnose: sha256.hex('new') }), false);
	assert.equal(await M.sameFiles({ diagnose: null }), null);
	assert.equal(await M.sameFiles({}), null);
	assert.equal(await load(null, L, () => Promise.reject(new Error())).sameFiles({ diagnose: 'x' }), null);
});

test('the text to pass on is made of the results without addresses', () => {
	const last = { ts: 5, ver: { o: '25.12', k: '6.12', p: '0.2', t: '0.2' }, list: all('ok', { ping: { st: 'problem', c: 'differ', d: { bad: [ { host: '192.0.2.1', a: 100 } ] } } }),
		safe: all('ok', { ping: { st: 'problem', c: 'differ', d: { bad: [ { host: 'IP1', a: 100 } ] } } }) };
	const t = T.copyText(last, WHO, () => 'today');
	assert.match(t, /OpenWrt 25\.12, kernel 6\.12, luci-app-isp-tester 0\.2, isp-tester-tsmon 0\.2/);
	assert.match(t, /\[problem\] Does the Internet answer: IP1 answers, but the tester says it does not/);
	assert.doesNotMatch(t, /192\.0\.2/);
	assert.equal(t.split('\n').filter((l) => l[0] === '[').length, T.CHECKS.length);
});
