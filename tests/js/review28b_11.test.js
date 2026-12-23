// Review round 28, second pass, area 11. Run: node --test tests/js/
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/view/isp-tester/overview.js'), 'utf8');

test('monitoring off after a reboot: the data on the stick does not "stay until reboot"', () => {
	const body = src.match(/^\trenderBanner: (function\(res\) \{[^]*?^\t\}),$/m);
	assert.ok(body, 'renderBanner not found');
	const _ = (s) => ({ toString: () => s, format: (x) => s.replace('%s', x) });
	const E = (tag, attr, kids) => [].concat(kids === undefined ? [] : kids).map(String).join('|');
	const banner = new Function('_', 'E', 'dot', 'ui', 'return ' + body[1])(_, E, () => '', { createHandlerFn: () => null });
	assert.match(banner({ enabled: false, state: null, data_link: '/mnt/sda1/isp-tester' }), /stays in \/mnt\/sda1\/isp-tester/);
	assert.match(banner({ enabled: false, state: null, data_link: null }), /until reboot/);
});
