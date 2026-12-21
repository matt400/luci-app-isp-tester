'use strict';

/* stand-in for the router's uci module (the rpcd plugin's unit test) */
function cursor() {
	return { get: () => null, get_all: () => null, 
		/* global.UCI_STUB = { config: [ sections ] } */
		foreach: (conf, typ, cb) => { for (let x in (global.UCI_STUB?.[conf] ?? [])) cb(x); } };
}

export { cursor };
