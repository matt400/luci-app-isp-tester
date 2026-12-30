'use strict';

/* F7: an account that may only read gets no form (it would need the settings,
 * and with them the keys), only what is set */
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const SRC = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/view/isp-tester/settings.js'), 'utf8');

test('settings: read-only account', () => {
	const E = (t, a, c) => [ t, a, c ], _ = (s) => s;
	const src = SRC.slice(SRC.indexOf('\trenderReadOnly: function'), SRC.indexOf('\trender: function(data) {'));
	const view = new Function('E', '_', 'return {' + src + '};')(E, _);
	const out = JSON.stringify(view.renderReadOnly({ secrets: { notify_token: true, peer_key: false } }));
	assert.match(out, /Bot token: set/);
	assert.match(out, /Shared key of the two routers: not set/);
	assert.doesNotThrow(() => view.renderReadOnly(null));
	assert.match(SRC.slice(SRC.indexOf('\trender: function(data) {')).slice(0, 400), /hasViewPermission\(\) === false/);
});
