// The stream quality line of a channel (overview.js: mdiText, trText,
// qualityParts): separate measures, never glued together; the PCR accuracy
// only on a constant-rate stream. Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/view/isp-tester/overview.js'), 'utf8');
function fn(name) {
	const m = src.match(new RegExp('^function ' + name + '\\([^]*?^}', 'm'));
	assert.ok(m, name + ' not found');
	return m[0];
}
/* LuCI's _() and String.prototype.format (only %d and %s are used here) */
const _ = (s) => s;
String.prototype.format = function() {
	let i = 0;
	const a = arguments;
	return this.replace(/%[ds%]/g, (x) => x === '%%' ? '%' : String(a[i++]));
};
const lib = new Function('_', fn('mdiText') + fn('trText') + fn('qualityParts') +
	'return { mdiText, trText, qualityParts };')(_);

test('MDI as two numbers with units, not "4:0"', () => {
	assert.equal(lib.mdiText({ df: 4, mlr: 0 }), 'DF 4 ms · MLR 0/s');
	assert.equal(lib.mdiText({ df: 12 }), 'DF 12 ms · MLR 0/s');
});

test('each measure on its own, the abbreviations explained in the title', () => {
	const p = lib.qualityParts({ df: 4, mlr: 0, tr: { pat: 1, pmt: 0, pcr_gap: 0, pcr_ac: null, pcr_mode: 'vbr' } });
	assert.deepEqual(p.map((x) => x.k), [ 'mdi', 'tr', 'pcr' ]);
	for (const x of p) {
		assert.ok(x.title && x.title.length > 20, x.k);
		assert.ok(!/\(/.test(x.t), 'no explanation in brackets in the text: ' + x.t);
	}
	assert.equal(p[0].bad, false);
	assert.equal(p[1].t, 'TR 101 290: PAT missing 1×');
	assert.equal(p[2].bad, false, 'not applicable is no fault');
});

test('PCR accuracy: counted only on a constant-rate stream', () => {
	assert.equal(lib.trText({ pat: 0, pmt: 0, pcr_gap: 0, pcr_ac: 2886, pcr_mode: 'vbr' }), '');
	assert.equal(lib.trText({ pat: 0, pmt: 0, pcr_gap: 0, pcr_ac: 2886 }), '', 'an older helper without pcr_mode');
	assert.equal(lib.trText({ pat: 0, pmt: 0, pcr_gap: 0, pcr_ac: 3, pcr_mode: 'cbr' }), 'TR 101 290: PCR inaccurate 3×');
	assert.deepEqual(lib.qualityParts({ df: 4, mlr: 0, tr: { pcr_ac: 0, pcr_mode: 'cbr' } }).map((x) => x.k), [ 'mdi' ]);
	assert.deepEqual(lib.qualityParts({ tr: { pcr_mode: null } }), []);
});

test('lost packets mark the MDI chip', () => {
	assert.equal(lib.qualityParts({ df: 30, mlr: 2 })[0].bad, true);
});
