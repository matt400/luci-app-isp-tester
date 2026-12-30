'use strict';
'require baseclass';

/* SHA-256 (FIPS 180-4). The browser's own (crypto.subtle) is there only on
 * https, and LuCI is mostly opened over http. */

var K = [], H0 = [];
(function() {
	/* the first 32 bits of the fractions of the square and cube roots of the primes */
	var frac = function(x) { return ((x - Math.floor(x)) * 4294967296) | 0; }, n = 2, p = 0;
	for (; p < 64; n++) {
		for (var f = 2, prime = true; f * f <= n; f++) if (n % f === 0) { prime = false; break; }
		if (!prime) continue;
		if (p < 8) H0[p] = frac(Math.pow(n, 1 / 2));
		K[p++] = frac(Math.pow(n, 1 / 3));
	}
})();

/* data: a string (taken as UTF-8) or an ArrayBuffer / Uint8Array -> hex */
function hex(data) {
	var b = typeof data === 'string' ? new TextEncoder().encode(data) : data instanceof Uint8Array ? data : new Uint8Array(data);
	var len = b.length, total = ((len + 9 + 63) >> 6) << 6, tail = new Uint8Array(total - (len & ~63)), h = H0.slice(), w = new Int32Array(64);
	tail.set(b.subarray(len & ~63));
	tail[len & 63] = 0x80;
	var dv = new DataView(tail.buffer);
	dv.setUint32(tail.length - 8, Math.floor(len / 536870912));
	dv.setUint32(tail.length - 4, (len << 3) >>> 0);
	var block = function(d, o) {
		var i, a, s0, s1, t1, t2, v = h.slice();
		for (i = 0; i < 16; i++, o += 4) w[i] = (d[o] << 24) | (d[o + 1] << 16) | (d[o + 2] << 8) | d[o + 3];
		for (; i < 64; i++) {
			a = w[i - 15]; s0 = ((a >>> 7) | (a << 25)) ^ ((a >>> 18) | (a << 14)) ^ (a >>> 3);
			a = w[i - 2]; s1 = ((a >>> 17) | (a << 15)) ^ ((a >>> 19) | (a << 13)) ^ (a >>> 10);
			w[i] = (w[i - 16] + s0 + w[i - 7] + s1) | 0;
		}
		for (i = 0; i < 64; i++) {
			a = v[4]; s1 = ((a >>> 6) | (a << 26)) ^ ((a >>> 11) | (a << 21)) ^ ((a >>> 25) | (a << 7));
			t1 = (v[7] + s1 + ((a & v[5]) ^ (~a & v[6])) + K[i] + w[i]) | 0;
			a = v[0]; s0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
			t2 = (s0 + ((a & v[1]) ^ (a & v[2]) ^ (v[1] & v[2]))) | 0;
			v = [ (t1 + t2) | 0, v[0], v[1], v[2], (v[3] + t1) | 0, v[4], v[5], v[6] ];
		}
		for (i = 0; i < 8; i++) h[i] = (h[i] + v[i]) | 0;
	};
	for (var o = 0; o + 64 <= len; o += 64) block(b, o);
	for (o = 0; o < tail.length; o += 64) block(tail, o);
	return h.map(function(x) { return ('0000000' + (x >>> 0).toString(16)).slice(-8); }).join('');
}

return baseclass.extend({ hex: hex });
