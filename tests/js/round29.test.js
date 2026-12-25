// Round 29, the overview page: freezes after the ISP's query, less noise.
// Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/view/isp-tester/overview.js'), 'utf8');

String.prototype.format = function() {
	let i = 0; const a = arguments;
	return this.replace(/%(0?\d*)(\.\d+)?([dsf%])/g, (m, w, p, c) => c === '%' ? '%' : String(a[i++]).padStart(+w || 0, '0'));
};
global.window = { E: (t, a, k) => ({ t, a, k }) };
global.document = { documentElement: { getAttribute: () => 'en' } };

const V = new Function('_', 'rpc', 'diagnose', 'E',
	src.replace(/^'require .*$/gm, '').replace(/^return view\.extend\([^]*$/m, 'return { eventText, reasonText, journalText, journalTable, evNote };'))(
	(s) => s, { declare: () => () => Promise.resolve({}) }, {}, (t, a, k) => ({ t, a, k }));

const T = 1766600000;
const text = (type, d, x) => V.eventText(Object.assign({ ts: T, lvl: 'warn', area: 'iptv', src: 'stream', type, d }, x));

test('the evidence reads in order of time, without minus signs', () => {
	assert.equal(V.evNote({ rep: 1, q: -1.7, ans: 0.7, lim: 1 }), ' · IGMP: ISP query about the channel 1.7 s before, report 1.0 s before (answered after 0.70 s of 1.0 s)');
	assert.equal(V.evNote({ q: 0.4 }), ' · IGMP: ISP query about the channel 0.4 s after');
});

test('verdicts after a query', () => {
	assert.match(text('stream_stall', { who: 'isp_q', up: 'gone' }), /probably the ISP side; whether the answer reached it is not known/);
	assert.match(text('stream_stall', { who: 'q_unsure', miss: 'edge' }), /undetermined \(the answer went out at the very end/);
	assert.match(text('stream_stall', { mw: 'q_unsure', mmiss: 'late' }, { host: 'R2' }), /the main router judged: .*after the time was over/);
	assert.match(text('stream_resume', { dur: 60, by: 'gq' }), /answer to the ISP's general query/);
});

test('a loss to one ping target says so', () => {
	assert.match(text('target_degraded', { loss: 7, others_ok: 3 }, { area: 'wan', src: '192.0.2.8' }), /7% packet loss.*this host, not the line/);
	assert.match(V.reasonText({ c: 'target_degraded', t: '192.0.2.8', loss: 7, others_ok: 1 }), /this host, not the line/);
	assert.doesNotMatch(V.reasonText({ c: 'target_degraded', t: '192.0.2.8', loss: 7 }), /this host/);
});

test('the journal folds out and is short in the CSV', () => {
	const d = { grp: '239.1.1.1', ch: 'A', who: 'isp_q', jr: [ [ -1.7, 'Q', '239.1.1.1', null, 1 ], [ -1, 'R', '239.1.1.1', 1, null ], [ 0.4, 'L', '239.1.1.2', 2, null ] ] };
	assert.match(V.journalText(d), /: -1\.7 Q\(1\.0\); -1\.0 R D1; \+0\.4 L D2 239\.1\.1\.2$/);
	assert.equal(V.journalText({}), '');
	assert.match(JSON.stringify(V.journalTable(d)), /probably caused by another subscriber/);
});
