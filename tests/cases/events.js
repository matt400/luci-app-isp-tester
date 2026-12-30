// The timeline cases of tests/cases/run.py: [ [ name, whose doing it was, whose
// the analysis says ] ]. isp | home | null (nobody's, or not known)
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const root = process.argv[2];
String.prototype.format = function() { let i = 0; const a = arguments; return this.replace(/%(\.\d+)?[dsf%]/g, (m) => m === '%%' ? '%' : String(a[i++])); };
global.outage = require(path.join(root, 'tests/js/outage-mod.js'));
const src = fs.readFileSync(path.join(root, 'htdocs/luci-static/resources/isp_tester/diagnose.js'), 'utf8');
const diagnose = new Function('baseclass', '_', src)({ extend: (o) => o }, (s) => s);

const cases = new Function('baseclass', fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/isp_tester/cases.js'), 'utf8'))({ extend: (o) => o });
console.log(JSON.stringify(cases.run(diagnose)));
