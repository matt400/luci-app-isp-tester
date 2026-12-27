// The module isp_tester/outage.js as the views get it, with stand-ins for LuCI's
// (a helper of the tests in this folder, no test of its own).
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/isp_tester/outage.js'), 'utf8');

/* E and ui are looked up when they are used: a test brings its own */
function load(rpc, ui, E) {
	const win = { E: E || ((...a) => global.window.E(...a)) };
	return new Function('baseclass', 'rpc', 'ui', 'window', '_', src)({ extend: (o) => o }, rpc || { declare: () => () => Promise.resolve({}) }, ui || {}, win, (s) => s);
}

module.exports = load();
module.exports.loadWith = load;
