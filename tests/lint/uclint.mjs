// Static check of the ucode files, with ESLint's parser (ucode is close
// enough to JavaScript once its "for (k, v in o)" is rewritten).
//
// ucode resolves every name at compile time: a name used above its own
// "let" / "function" (also inside a function body declared earlier) is
// taken for a global, and with 'use strict' that is the runtime error
// "access to undeclared variable" - "ucode -c" does not see it. That is how
// the collector stopped on chn_current (PR #57). Checked here:
//   no-undef, no-use-before-define, no-dupe-keys, no-duplicate-case
//
//   node tests/lint/uclint.mjs file.uc...
import { Linter } from 'eslint';
import fs from 'fs';

// global functions of ucode (keys(global) of ucode itself)
const G = 'ARGV Infinity NaN REQUIRE_SEARCH_PATH SCRIPT_NAME arrtoip assert b64dec b64enc call chr clock die ' +
	'exists exit filter gc getenv global gmtime hex hexdec hexenc include index int iptoarr join json keys lc ' +
	'length loadfile loadstring localtime ltrim map match max min modules ord pop print printf proto push ' +
	'rawdelete rawget rawset regexp render replace require reverse rindex rtrim shift signal sleep slice sort ' +
	'sourcepath splice split sprintf substr system time timegm timelocal trace trim type uc uchr uniq unshift ' +
	'values warn wildcard';
const globals = Object.fromEntries(G.split(' ').map((n) => [ n, 'readonly' ]));
const linter = new Linter();
let bad = 0;

for (const f of process.argv.slice(2)) {
	let src = fs.readFileSync(f, 'utf8');
	if (src.startsWith('#!')) src = '//' + src.slice(2);
	src = src
		// for (let k, v in o) -> for (let [k, v] of o)
		.replace(/for\s*\(\s*(let\s+)?(\w+)\s*,\s*(\w+)\s+in\b/g, (m, l, a, b) => `for (${l ?? ''}[${a}, ${b}] of`)
		// the rpcd plugin ends with a top-level "return { ... }" next to imports
		.replace(/^return \{/m, 'export default {')
		// 0600 is octal in ucode
		.replace(/(?<![.\w])0([0-7]+)\b/g, '0o$1');
	const mod = /^\s*(import|export)\b/m.test(src);
	const msgs = linter.verify(src, {
		languageOptions: { ecmaVersion: 2022, sourceType: mod ? 'module' : 'script', globals,
			parserOptions: { ecmaFeatures: { globalReturn: !mod } } },
		rules: {
			'no-undef': 2,
			'no-use-before-define': [ 2, { functions: true, classes: true, variables: true } ],
			'no-dupe-keys': 2,
			'no-duplicate-case': 2
		}
	}, { filename: 'file.js' });
	for (const m of msgs) {
		bad++;
		console.log(`${f}:${m.line}:${m.column}: ${m.message}${m.ruleId ? ` [${m.ruleId}]` : ''}`);
	}
}
process.exit(bad ? 1 : 0);
