'use strict';
'require baseclass';

/*
 * Times on the settings and VLAN pages in the router's zone (System -> Time
 * zone), as the overview shows them - not in the browser's.
 * tz = { name, off } from rpcd (router_tz); a name the browser does not know:
 * the router's UTC offset; nothing at all: the browser's own zone.
 */
return baseclass.extend({
	format: function(ts, tz, locale, opts) {
		var o = Object.assign({ year: 'numeric', month: '2-digit', day: '2-digit',
			hour: '2-digit', minute: '2-digit', second: '2-digit' }, opts || {});
		if (tz && tz.name)
			try { return new Date(ts * 1000).toLocaleString(locale, Object.assign({ timeZone: tz.name }, o)); } catch (e) {}
		if (tz && typeof tz.off === 'number')
			return new Date((ts + tz.off) * 1000).toLocaleString(locale, Object.assign({ timeZone: 'UTC' }, o));
		return new Date(ts * 1000).toLocaleString(locale, o);
	}
});
