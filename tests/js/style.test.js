// The shared look (isp_tester/style.js): its colours can be read in both modes
// of the theme, and no page sets the colours of the states on its own again.
// Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const RES = path.join(__dirname, '../../htdocs/luci-static/resources');
const { CSS } = new Function('baseclass', fs.readFileSync(path.join(RES, 'isp_tester/style.js'), 'utf8'))({ extend: (o) => o });
const PAGES = [ 'isp_tester', 'view/isp-tester' ].flatMap((d) => fs.readdirSync(path.join(RES, d)).map((f) => d + '/' + f)).filter((f) => /\.js$/.test(f) && !/style\.js$/.test(f));

const vars = (s) => Object.fromEntries([ ...s.matchAll(/--ispt-([\w-]+):(#[0-9a-f]{3,6})/g) ].map((m) => [ m[1], m[2].length === 4 ? '#' + [ ...m[2].slice(1) ].map((c) => c + c).join('') : m[2] ]));
const lum = (c) => [ 1, 3, 5 ].map((i) => parseInt(c.slice(i, i + 2), 16) / 255).map((v) => v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4).reduce((a, v, i) => a + v * [ 0.2126, 0.7152, 0.0722 ][i], 0);
const ratio = (a, b) => { const l = [ lum(a), lum(b) ].sort((x, y) => y - x); return (l[0] + 0.05) / (l[1] + 0.05); };

const light = vars(CSS.match(/:root\{[^}]*\}/)[0]), dark = Object.assign({}, light, vars(CSS.match(/:root\[data-darkmode="true"\]\{[^}]*\}/)[0]));

for (const [ mode, v, bg ] of [ [ 'light', light, '#ffffff' ], [ 'dark', dark, '#222222' ] ])
	test('the colours of the states can be read: ' + mode, () => {
		for (const s of [ 'ok', 'warn', 'fail', 'off' ]) {
			assert.ok(ratio(v[s], v['on-' + s]) >= 4.5, 'chip ' + s);
			assert.ok(ratio(v[s + '-line'], bg) >= 3, 'line ' + s);
			if (v[s + '-text']) assert.ok(ratio(v[s + '-text'], bg) >= 4.5, 'text ' + s);
		}
	});

test('the pages take them from there, and no text is under 12 px', () => {
	for (const f of PAGES) {
		/* (the reports are pages of their own, printed) */
		const src = fs.readFileSync(path.join(RES, f), 'utf8').split('\n').filter((l) => !/<!DOCTYPE|'body\{|'\.ev td|'\.hours div|'\.muted\{color:#777/.test(l)).join('\n');
		assert.doesNotMatch(src, /#(d64541|b3261e|e0a100|f0ad4e|2e9d4f|1e7d3c|b26a00|ff8a80)\b/, f);
		assert.doesNotMatch(src, /font-size:0?\.\d+em/, f);
	}
});
