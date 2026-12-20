'use strict';

/* stand-in for the router's uci module (the rpcd plugin's unit test) */
function cursor() {
	return { get: () => null, get_all: () => null, foreach: () => null };
}

export { cursor };
