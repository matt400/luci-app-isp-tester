// Review round 28, third pass (area 8): the probable cause as the overview page gives it its events.
// Run: node --test tests/js/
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
global.Node = class {};
global.window = { E: () => ({}), setTimeout: () => 0, addEventListener() {} };
global.document = { documentElement: { getAttribute: () => 'en' } };

const _ = (s) => s, ext = { extend: (o) => o };
const diagnose = new Function('baseclass', '_', read('isp_tester/diagnose.js'))(ext, _);
const tz = new Function('baseclass', read('isp_tester/tz.js'))(ext);

const T0 = 1764000000, H = 3600;
const ev = (dt, area, type, d, more) => Object.assign({ ts: T0 + dt, lvl: 'warn', area, src: '', type, d: d || {} }, more || {});
const stall = (dt, d) => ev(dt, 'iptv', 'stream_stall', Object.assign({ up: 'gone', grp: '239.1.1.1' }, d), { lvl: 'err', src: 'stream' });
const resume = (dt, d) => ev(dt, 'iptv', 'stream_resume', d, { src: 'stream' });
/* the page's list is newest first */
const run = (e) => diagnose.analyze(e.slice().reverse(), T0, T0 + H, { iptv_on: true, wan_device: 'eth1', membership_interval: 260 });
const codes = (r) => r.findings.map((f) => f.code);

/* the report's rows, events oldest first as in the timeline file */
function report(events, hours) {
	const src = read('view/isp-tester/overview.js'), names = [], mods = { view: ext, diagnose, tz, outage: require('./outage-mod.js'), style: { CSS: '' }, rpc: { declare: () => () => Promise.resolve({}) } };
	src.replace(/^'require (\S+?)(?: as (\w+))?';$/gm, (m, mod, as) => { names.push(as || mod.split('.').pop()); });
	const o = Object.create(new Function(...names, '_', 'E', 'L', src)(...names.map((n) => mods[n] || {}), _, () => ({}), { toArray: (x) => [].concat(x || []) }));
	o.last = [ { now: T0 + H, state: { host: 'r1', ts: T0 + H, started: T0, wan: { targets: [] }, ports: { list: [] },
		iptv: { state: 'playing', bridge: { membership_interval: 260 } } } }, { events: [] } ];
	o.allEvents = events;
	let html = '';
	o.writeReport({ from: T0, to: T0 + H }, { document: { open() {}, write(h) { html = h; }, close() {} } }, hours || null);
	return html;
}

const twice = [ stall(100), resume(110, { dur: 10, igmp: 'zap' }), stall(110), resume(410, { dur: 300, igmp: 'joined' }) ];

test('a freeze in the second the one before ended has its own end, also from the page\'s list (newest first)', () => {
	const r = run(twice);
	assert.equal(r.stalls, 1, codes(r).join());
	assert.ok(codes(r).includes('stall_upstream_joined'), codes(r).join());
	assert.deepEqual(codes(diagnose.analyze(twice, T0, T0 + H, { iptv_on: true })), codes(r));
});

test('the report counts that freeze with its own length', () => {
	const e = twice.map((x) => x.d.igmp ? Object.assign({}, x, { d: Object.assign({}, x.d, { igmp: 'joined' }) }) : x);
	const all = report(e);
	const row = /<th>([^<]*[Ff]reezes?[^<]*)<\/th><td>([^<]*)<\/td>/.exec(all);
	assert.ok(row, 'a row of the freezes');
	assert.match(row[2], /5 min 10 s/, row[2]);
});

test('a freeze proved at the ISP is not put down to the decoder that was restarted or switched off after it', () => {
	/* the last frame of a decoder that only watches is from before the stop */
	const dec = (type, d) => ev(100, 'iptv', type, Object.assign({ mac: 'aa:bb:cc:dd:ee:01', alone: true }, d), { lvl: 'info', src: 'Living room' });
	const restart = dec('decoder_restart', { dur: 200, via: 'quiet', stream: true }), off = dec('decoder_off', { via: 'aged', left_at: T0 + 360 });
	const isp = (dt) => stall(dt, { who: 'isp', ev: { rep: 61, gq: 65, on: 0, off: 0 } });
	for (const x of [ restart, off ]) {
		const r = run([ x, isp(160), resume(320, { dur: 160, igmp: 'joined' }) ]);
		assert.equal(r.stalls, 1, codes(r).join());
		assert.ok(codes(r).includes('stall_isp_proof'), codes(r).join());
	}
	/* without power: its last report is older than the ISP's last query, the channel ran out */
	for (const d of [ { who: 'isp', ev: { rep: 259, gq: 20 } }, { who: 'isp', ev: { gq: 20 } }, { who: 'isp' }, { who: 'norep', ev: { rep: 262, gq: 20 } } ])
		for (const x of [ restart, off ])
			assert.equal(run([ x, stall(160, d), resume(320, { dur: 160, igmp: 'joined' }) ]).stalls, 0);
	/* switched off, then its guide is fetched in standby and pauses */
	assert.equal(run([ off, stall(260, { who: 'isp', ev: { rep: 4, gq: 45 } }), resume(320, { dur: 60, igmp: 'joined' }) ]).stalls, 0);
});

test('dropped frames on the WAN port are told, without blaming anybody', () => {
	const r = run([ ev(100, 'wan', 'drops', { dev: 'eth1', n: 500 }, { src: 'eth1' }) ]);
	assert.equal(r.verdict, 'minor');
	assert.equal(r.home + r.isp, 0);
	assert.match(diagnose.findingText(r.findings[0]), /Frames dropped on eth1 \(1×\)/);
	/* a port listed under Ports: as before */
	assert.equal(run([ ev(100, 'ports', 'drops', { dev: 'lan3', n: 500 }, { src: 'lan3' }) ]).verdict, 'home');
});
