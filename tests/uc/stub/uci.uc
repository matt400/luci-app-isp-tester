'use strict';

/* stand-in for the router's uci module (the rpcd plugin's unit test) */
function cursor() {
	/* global.UCI_GET = { 'config.section.option': value } */
	return { get: (c, s, o) => global.UCI_GET?.[`${c}.${s}.${o}`], 
		/* global.UCI_ALL = { 'config.section': { option: value } } */
		get_all: (c, s) => global.UCI_ALL?.[`${c}.${s}`],
		/* global.UCI_SET = []: what was set */
		set: (...a) => { if (global.UCI_SET) push(global.UCI_SET, a); }, commit: () => true,
		/* global.UCI_STUB = { config: [ sections ] } */
		foreach: (conf, typ, cb) => { for (let x in (global.UCI_STUB?.[conf] ?? [])) cb(x); } };
}

export { cursor };
