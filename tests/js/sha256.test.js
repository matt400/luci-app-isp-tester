'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');

const sha = new Function('baseclass', fs.readFileSync(path.join(__dirname, '../../htdocs/luci-static/resources/isp_tester/sha256.js'), 'utf8'))({ extend: (o) => o });
const real = (b) => crypto.createHash('sha256').update(b).digest('hex');

test('SHA-256 as everybody else has it, at every length around a block', () => {
	for (let n = 0; n < 200; n++) { const b = crypto.randomBytes(n); assert.equal(sha.hex(new Uint8Array(b)), real(b), n); }
	assert.equal(sha.hex('zażółć gęślą jaźń'), real('zażółć gęślą jaźń'));
	const big = crypto.randomBytes(3 << 20);
	assert.equal(sha.hex(new Uint8Array(big).buffer), real(big));
});
