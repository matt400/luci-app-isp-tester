'use strict';
'require view';
'require rpc';
'require poll';
'require fs';
'require ui';
'require dom';
'require isp_tester.diagnose as diagnose';
'require isp_tester.wizard as wizard';
'require isp_tester.tvtext as tv';
'require isp_tester.labtext as lab';
'require isp_tester.outage as outage';
'require isp_tester.proof as proof';
'require isp_tester.sha256 as sha256';
'require isp_tester.style as style';

/*
 * Text children of E() become text nodes. LuCI's dom.append() puts a plain
 * string child in with innerHTML; here strings carry what came from outside:
 * channel names read from the IPTV stream (DVB SDT), lines of the system
 * log, notes, names reported by the second router. No child in this view is
 * meant as markup (the charts set innerHTML themselves).
 */
var E = (function(E0) {
	var txt = function(c) { return (typeof c === 'string' || typeof c === 'number') ? [ '' + c ] : c; };
	return function(type, attr, data) {
		if (arguments.length < 3 && (attr == null || typeof attr !== 'object' || Array.isArray(attr) || attr instanceof Node))
			return E0(type, txt(attr));
		return E0(type, attr, txt(data));
	};
})(window.E);

/* seconds the router's clock is ahead of this browser's: "for 5 min",
 * "updated 10 s ago" and the stale check are measured on the router's clock
 * (the times in the data are its own); a PC or router clock that is off by
 * a minute showed "MONITOR IS NOT WORKING" before */
var SKEW = 0;

function rnow() {
	return Date.now() / 1000 + SKEW;
}

var callStatusRpc = rpc.declare({
	object: 'luci.isp_tester',
	method: 'status',
	params: [ 'mt' ],
	expect: { '': {} }
});

/* the last state and newest events read: asked again with their marker,
 * the router sends them only when they changed */
var LAST_ST = null, LAST_MT = 0, LAST_EV = null, LAST_R = null, FAILED = 0;

function callStatus() {
	return callStatusRpc(LAST_ST ? LAST_MT : 0).then(function(r) {
		/* no answer (rpcd restarting: an empty object) is not "monitoring is
		 * turned off": what was there stays for two polls, then it is said */
		if (!r || r.enabled == null)
			return (LAST_R && ++FAILED < 3) ? LAST_R : { failed: true, enabled: LAST_R ? LAST_R.enabled : null };
		FAILED = 0;
		if (r && typeof r.now === 'number') SKEW = r.now - Date.now() / 1000;
		if (r) setZone(r.tz);
		if (r && r.same && LAST_ST) r.state = LAST_ST;
		else if (r && r.state) { LAST_ST = r.state; LAST_MT = r.mt || 0; }
		LAST_R = r;
		return r;
	});
}

var callProof = rpc.declare({
	object: 'luci.isp_tester',
	method: 'proof_status',
	expect: { '': {} }
});

var callEventsRpc = rpc.declare({
	object: 'luci.isp_tester',
	method: 'events',
	params: [ 'limit', 'area', 'ver' ],
	expect: { '': {} }
});

/* the newest events (limit <= 200, no area): only when the timeline changed */
function callEvents(limit, area) {
	var recent = !area && limit > 0 && limit <= 200;
	return callEventsRpc(limit, area, recent && LAST_EV ? LAST_EV.ver : 0).then(function(r) {
		if (!recent) return r;
		if (r && r.same && LAST_EV) return LAST_EV;
		if (r && r.ver != null) LAST_EV = r;
		/* a call that failed is no empty timeline: what was there stays */
		else if (LAST_EV && !(r && r.events)) return LAST_EV;
		return r;
	});
}

var callClear = rpc.declare({
	object: 'luci.isp_tester',
	method: 'clear',
	expect: { '': {} }
});

var callMark = rpc.declare({
	object: 'luci.isp_tester',
	method: 'mark',
	params: [ 'what', 'note', 'ago', 'ref', 'seen' ],
	expect: { '': {} }
});

var callMaint = rpc.declare({
	object: 'luci.isp_tester',
	method: 'maint',
	params: [ 'minutes', 'note' ],
	expect: { '': {} }
});

var callHintClose = rpc.declare({
	object: 'luci.isp_tester',
	method: 'hint_close',
	params: [ 'hint' ],
	expect: { '': {} }
});

var callCableTest = rpc.declare({
	object: 'luci.isp_tester',
	method: 'cable_test',
	params: [ 'device' ],
	expect: { '': {} }
});

var callCableTestStatus = rpc.declare({
	object: 'luci.isp_tester',
	method: 'cable_test_status',
	expect: { '': {} }
});

var callSetEnabled = rpc.declare({
	object: 'luci.isp_tester',
	method: 'set_enabled',
	params: [ 'enabled' ],
	expect: { '': {} }
});

var CSS = [
	'.ispt-banner{display:flex;align-items:center;gap:1em;padding:1em 1.2em;border-radius:8px;margin-bottom:1em;border:1px solid rgba(128,128,128,.25)}',
	'.ispt-banner .big{font-size:1.5em;font-weight:bold}',
	'.ispt-hint{flex-basis:100%;border:1px solid rgba(59,111,192,.45);background:rgba(59,111,192,.07);border-radius:6px;padding:.6em .9em;margin-top:.4em}',
	'.ispt-hint p{margin:.4em 0}',
	'.ispt-hint-head{display:flex;align-items:center;gap:.6em;flex-wrap:wrap}',
	'.ispt-banner .sub{opacity:.8;margin-top:.2em}',
	'.ispt-banner .btns{display:flex;flex-wrap:wrap;gap:.5em}',
	'.ispt-banner .meta{margin-left:auto;text-align:right;font-size:max(12px,.9em);opacity:.8}',
	'.ispt-bg-ok{background:rgba(46,157,79,.12);border-color:rgba(46,157,79,.5)}',
	'.ispt-bg-warn{background:rgba(224,161,0,.14);border-color:rgba(224,161,0,.6)}',
	'.ispt-bg-fail{background:rgba(214,69,65,.14);border-color:rgba(214,69,65,.6)}',
	'.ispt-bg-unknown{background:rgba(128,128,128,.1)}',
	'.ispt-pulse{animation:ispt-pulse 1.2s ease-in-out infinite}',
	'@keyframes ispt-pulse{0%,100%{opacity:1}50%{opacity:.35}}',
	'.ispt-cards{display:flex;flex-wrap:wrap;gap:1em;margin-bottom:1em}',
	/* cards: status and the key numbers first, details below (folded) */
	'.ispt-card{display:flex;flex-direction:column;flex:1 1 300px;min-width:0}',
	'.ispt-card>h3{display:flex;align-items:center;gap:.4em}.ispt-card>h3 .ispt-chip{margin-left:auto}',
	/* one label and one value per row, a thin line between rows (easier to
	 * follow a row across); labels at 75 %: still over 4.5:1 contrast */
	'.ispt-kv{display:grid;grid-template-columns:min(13em,40%) minmax(0,1fr);column-gap:1em;font-size:max(12px,.93em);align-items:baseline}',
	'.ispt-kv>span{padding:.32em 0;border-bottom:1px solid rgba(128,128,128,.13)}',
	'.ispt-kv>span:nth-last-child(-n+2){border-bottom:0}',
	'.ispt-kv .k{opacity:.75}',
	'.ispt-subv{display:block;font-size:max(12px,.9em);opacity:.75;margin-top:.1em}',
	'.ispt-kv>span:nth-child(2n){overflow-wrap:anywhere}',
	'.ispt-kpis{display:grid;grid-template-columns:repeat(auto-fit,minmax(5.6em,1fr));gap:.35em;margin:.1em 0 .8em 0}',
	'.ispt-kpi{border-radius:6px;padding:.4em .1em .4em .35em;background:rgba(128,128,128,.08);border-top:3px solid transparent;min-width:0}',
	'.ispt-kpi.l-warn{border-top-color:var(--ispt-warn-line)}.ispt-kpi.l-fail{border-top-color:var(--ispt-fail-line);background:rgba(214,69,65,.08)}',
	/* a label wraps rather than being cut ("Łącza akt…") */
	'.ispt-kpi .l{letter-spacing:-.03em;font-size:max(12px,.75em);opacity:.8;line-height:1.25;overflow-wrap:break-word;hyphens:auto}',
	'.ispt-kpi .v{font-size:1.3em;font-weight:600;font-variant-numeric:tabular-nums;line-height:1.25;white-space:nowrap}.ispt-kpi .v.long{font-size:1em}',
	'.ispt-kpi .u{font-size:max(12px,.65em);font-weight:normal;opacity:.8;margin-left:.2em}',
	'.ispt-sec{font-size:max(12px,.85em);font-weight:600;opacity:.85;margin:1em 0 .3em 0;padding-top:.55em;border-top:1px solid rgba(128,128,128,.25);text-transform:uppercase;letter-spacing:.03em}',
	'.ispt-more{margin-top:.6em}',
	'.ispt-more>summary{cursor:pointer;font-size:max(12px,.9em);opacity:.8;padding:.2em 0;user-select:none}',
	'.ispt-more>summary:hover{opacity:1}',
	'.ispt-big{font-size:1.6em;font-weight:bold}',
	'.ispt-reasons{margin:0 0 .7em 0;padding:.4em .7em;list-style:none;font-size:max(12px,.92em);border-radius:6px;background:rgba(128,128,128,.08);border:1px solid var(--ispt-border)}',
	'.ispt-reasons.warn{background:rgba(224,161,0,.1);border-color:rgba(224,161,0,.6)}.ispt-reasons.fail{background:rgba(214,69,65,.08);border-color:rgba(214,69,65,.55)}',
	'.ispt-reasons li{padding:.15em 0}',
	'.ispt-mini{width:100%;border-collapse:collapse;font-size:max(12px,.92em)}',
	'.ispt-mini td,.ispt-mini th{padding:.3em .35em;text-align:left;border-bottom:1px solid rgba(128,128,128,.15)}',
	'.ispt-mini th{opacity:.8;font-weight:normal;font-size:max(12px,.9em);white-space:nowrap}',
	'.ispt-mini .n{text-align:right;font-variant-numeric:tabular-nums;white-space:nowrap}',
	/* a table wider than its card scrolls inside it instead of spilling out
	 * (the last resort: short headers and folded columns come first); a
	 * label may wrap, numbers do not */
	'.ispt-tscroll{max-width:100%;overflow-x:auto;-webkit-overflow-scrolling:touch}',
	'.ispt-mini .lbl{overflow-wrap:anywhere;min-width:6em}.ispt-dtab td{overflow-wrap:break-word}',
	'.ispt-mini th[title],.ispt-dtab th[title]{cursor:help;text-decoration:underline dotted rgba(128,128,128,.5)}',
	'.ispt-tnote{font-size:max(12px,.8em);margin-top:.3em}',
	'.ispt-pfoot{font-size:max(12px,.8em);margin-top:.5em;display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:.5em 1em}',
	'.ispt-pfoot .cbi-button{font-size:1em;padding:.15em .7em;line-height:1.6}',
	/* stream quality chips: a long one wraps inside the card */
	'.ispt-qc{margin-top:.2em}.ispt-qc .ispt-stat{white-space:normal}',
	/* a phone (~360 px): narrower labels, the cards' own padding smaller, the
	 * banner's numbers and buttons under its text, the time over two lines */
	'@media (max-width:480px){.ispt-kv{grid-template-columns:minmax(6em,9em) minmax(0,1fr);column-gap:.6em}.ispt-card{padding:.7em .7em}.ispt-mini td,.ispt-mini th{padding:.3em .25em}.ispt-mini .pk{display:none}.ispt-kpis{grid-template-columns:repeat(2,minmax(0,1fr))}.ispt-kpi{padding:.4em .6em}' +
		'.ispt-banner{flex-wrap:wrap}.ispt-banner>div{flex:1 1 60%;min-width:0}.ispt-banner>.meta,.ispt-banner>.btns{flex-basis:100%;text-align:left}.ispt-banner>.btns .cbi-button{flex:1 1 auto;padding-top:.45em;padding-bottom:.45em;height:auto}.ispt-diag .list li{flex-wrap:wrap}.ispt-diag .list li>span:nth-child(2){flex:1 1 60%}.ispt-tl td.when,.ispt-tl td.area{white-space:normal}}',
	'.ispt-mini .zero{opacity:.75}',
	'.ispt-mini .bad{color:var(--ispt-fail-text);font-weight:600}',
	'.ispt-chart{margin:.3em 0 1em 0}',
	'.ispt-chart svg{width:100%;height:auto;display:block}',
	'.ispt-svgwrap{position:relative}',
	'.ispt-tip{position:absolute;top:4px;z-index:5;pointer-events:none;background:rgba(30,30,30,.92);color:#fff;padding:.35em .6em;border-radius:5px;font-size:max(12px,.82em);white-space:nowrap;line-height:1.4}',
	'.ispt-nav{display:flex;flex-wrap:wrap;align-items:center;gap:.4em;margin-bottom:.6em}',
	'.ispt-nav .cbi-button.active{font-weight:bold;outline:2px solid currentColor}',
	'.ispt-nav .win{margin-left:.6em;font-weight:bold}',
	'.ispt-diag{display:flex;flex-wrap:wrap;gap:1em;border:1px solid rgba(128,128,128,.25);border-radius:8px;padding:.8em 1em;margin-bottom:1em}',
	'.ispt-diag .head{flex:0 0 260px}',
	'.ispt-diag .rep{flex-basis:100%}',
	'.ispt-diag .verdict{font-size:1.2em;font-weight:bold;margin:.2em 0}',
	'.ispt-diag .list{flex:1 1 380px;min-width:0;margin:0;padding:0;list-style:none}',
	'.ispt-diag .list li{display:flex;gap:.5em;align-items:baseline;padding:.25em 0;border-bottom:1px solid rgba(128,128,128,.12)}.ispt-diag .list li>span:nth-child(2){overflow-wrap:anywhere}',
	'.ispt-side{flex:none;font-size:max(12px,.75em);padding:.1em .5em;border-radius:1em;color:#fff;white-space:nowrap}',
	'.ispt-side.isp{background:#c0563b}.ispt-side.home{background:#3b6fc0}.ispt-side.edge{background:#8a6d3b}.ispt-side.info{background:var(--ispt-off)}',
	'.ispt-scale{display:flex;height:.6em;border-radius:.3em;overflow:hidden;margin:.5em 0 .2em 0;background:rgba(128,128,128,.15)}',
	'.ispt-scale-lbl{display:flex;justify-content:space-between;font-size:max(12px,.8em);opacity:.8}',
	'.ispt-tl tr.click{cursor:pointer}',
	'.ispt-tl tr.click:hover td{background:rgba(128,128,128,.08)}',
	'.ispt-chart .title{font-size:max(12px,.9em);opacity:.8;margin-bottom:.2em}',
	'.ispt-legend{font-size:max(12px,.85em);opacity:.85}',
	'.ispt-legend span{margin-right:1em;white-space:nowrap}',
	'.ispt-legend i{display:inline-block;width:1em;height:.25em;vertical-align:middle;margin-right:.3em}',
	'.ispt-actions .end{display:flex;flex-wrap:wrap;gap:.5em;margin-left:auto}',
	'.ispt-filter{display:flex;gap:.4em;flex-wrap:wrap;margin-bottom:.6em}',
	'.ispt-filter .cbi-button.active{font-weight:bold;outline:2px solid currentColor}',
	'.ispt-tl{width:100%;border-collapse:collapse}',
	'.ispt-tl td{padding:.35em .5em;border-bottom:1px solid rgba(128,128,128,.15);vertical-align:top}',
	'.ispt-tl tr.lvl-err td:first-child{border-left:4px solid var(--ispt-fail-line)}',
	'.ispt-tl tr.lvl-warn td:first-child{border-left:4px solid var(--ispt-warn-line)}',
	'.ispt-tl tr.lvl-info td:first-child{border-left:4px solid var(--ispt-info-line)}',
	'.ispt-tl td:last-child{overflow-wrap:anywhere}.ispt-tl .ispt-mini td:not(.lbl){overflow-wrap:normal}',
	'.ispt-tl .when{white-space:nowrap;opacity:.8;font-size:max(12px,.92em)}',
	'.ispt-tl .lv{width:1em;padding-right:0;white-space:nowrap}.ispt-tl .lv .ispt-dot{width:1em;height:1em;margin:0}',
	'.ispt-tl .when button{font:inherit;color:inherit;height:auto;min-height:24px;margin:0;padding:0;border:0;background:none;box-shadow:none;text-align:left;white-space:inherit;overflow-wrap:normal;word-break:normal;cursor:pointer}.ispt-tl .when button:hover,.ispt-tl .when button:focus-visible{text-decoration:underline}.ispt-tl .when button:focus-visible{outline:2px solid currentColor;outline-offset:2px}',
	'.ispt-tl .area{white-space:nowrap;font-size:max(12px,.85em);opacity:.75}',
	'.ispt-hours{display:flex;align-items:flex-end;gap:2px;height:90px;margin:.4em 0 .2em 0}',
	'.ispt-hours div{flex:1;background:#d4774a;min-height:1px;border-radius:2px 2px 0 0}',
	'.ispt-hours div.zero{background:rgba(128,128,128,.2)}',
	'.ispt-hours-lbl{display:flex;gap:2px;font-size:max(12px,.75em);opacity:.8}',
	'.ispt-hours-lbl span{flex:1;text-align:center}',
	'.ispt-choices{display:flex;flex-wrap:wrap;gap:.5em;margin:.6em 0}',
	'.ispt-groups{font-family:monospace;font-size:max(12px,.9em)}',
	/* a hint with a fix: a box with an icon and a title, the text in the normal
	 * colour (red is kept for faults; long red text is hard to read) */
	'.ispt-path{font-weight:600}',
	/* channels and ports as tags; a small table for lists of devices */
	'.ispt-tags{display:flex;flex-wrap:wrap;gap:.3em}',
	'.ispt-ch{display:inline-block;padding:.05em .5em;border-radius:4px;background:rgba(128,128,128,.12);font-size:max(12px,.92em);white-space:nowrap}.ispt-kv .ispt-ch{white-space:normal}',
	'.ispt-ch .ip{font-family:monospace;font-size:max(12px,.92em);opacity:.75;margin-left:.3em}',
	'.ispt-port{display:inline-block;padding:0 .45em;border-radius:4px;border:1px solid rgba(128,128,128,.35);font-family:monospace;font-size:max(12px,.92em);white-space:nowrap}',
	'.ispt-dtab{width:100%;border-collapse:collapse;font-size:max(12px,.92em);margin:.2em 0 .3em 0}',
	'.ispt-dtab th{text-align:left;font-weight:normal;opacity:.75;font-size:max(12px,.9em);padding:.25em .4em;border-bottom:1px solid rgba(128,128,128,.25);white-space:nowrap}',
	'.ispt-dtab td{padding:.4em .4em;border-bottom:1px solid rgba(128,128,128,.13);vertical-align:top}',
	'.ispt-dtab tr:last-child td{border-bottom:0}',
	'.ispt-dtab .mac{font-family:monospace;font-size:max(12px,.92em)}',
	/* counters side by side: in time | late | none */
	'.ispt-stats{display:inline-flex;flex-wrap:wrap;gap:.3em}',
	'.ispt-stat{padding:.05em .5em;border-radius:4px;background:rgba(128,128,128,.12);white-space:nowrap}',
	'.ispt-stat b{font-variant-numeric:tabular-nums;margin-left:.25em}',
	'.ispt-stat.bad{background:rgba(214,69,65,.14)}',
	'.ispt-host{display:inline-block;font-size:max(12px,.8em);padding:0 .45em;margin-right:.35em;border-radius:1em;background:rgba(59,111,192,.18);white-space:nowrap}',
	'.ispt-bg-maint{background:rgba(59,130,196,.12);border-color:rgba(59,130,196,.5)}',
	'.ispt-tl tr.maint td{opacity:.75}',
	'.ispt-mtag{display:inline-block;font-size:max(12px,.75em);padding:0 .45em;margin-left:.4em;border-radius:1em;background:rgba(59,130,196,.2);white-space:nowrap}'
].join('\n');

var COLORS = [ '#3b82c4', '#d4774a', '#7a59c0', '#2e9d8f', '#c44b8a', '#8a9a2e' ];

/* ------------------------------------------------------------ formatting */

function lvl(l) {
	return (l === 'ok' || l === 'warn' || l === 'fail') ? l : 'unknown';
}

function levelText(l) {
	switch (lvl(l)) {
	case 'ok':   return _('OK');
	case 'warn': return _('Warning');
	case 'fail': return _('Fault');
	default:     return _('No data');
	}
}

function dot(l, big) {
	return E('span', { 'class': 'ispt-dot ispt-' + lvl(l) + (big ? ' big' : '') + (l === 'fail' ? ' ispt-pulse' : '') });
}

/* the same where nothing beside it says the state in words */
function stateIcon(l) {
	var text = l === 'info' ? _('Information') : levelText(l);
	return E('span', { 'class': 'ispt-dot ispt-' + l, 'role': 'img', 'aria-label': text, 'title': text });
}

function chip(l) {
	return E('span', { 'class': 'ispt-chip ' + lvl(l) }, levelText(l));
}

function fmtDur(s) {
	s = Math.max(0, Math.round(s || 0));
	var d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60), sec = s % 60;
	if (d > 0) return _('%d d %d h').format(d, h);
	if (h > 0) return _('%d h %d min').format(h, m);
	if (m > 0) return _('%d min %d s').format(m, sec);
	return _('%d s').format(sec);
}

/* a duration in a table cell: "45 s", "4 min", "2 h 5 min", "3 d 4 h" -
 * seconds only under a minute (fmtDur keeps them: "4 min 1 s") */
function fmtDurShort(s) {
	s = Math.max(0, Math.round(s || 0));
	var d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
	if (d > 0) return h ? _('%d d %d h').format(d, h) : _('%d d').format(d);
	if (h > 0) return m ? _('%d h %d min').format(h, m) : _('%d h').format(h);
	if (m > 0) return _('%d min').format(m);
	return _('%d s').format(s);
}

/* a table that scrolls inside its card when it is still too wide */
function tscroll(table) {
	return E('div', { 'class': 'ispt-tscroll' }, table);
}

/*
 * The count columns of the ports table, folded when they say nothing: a
 * column that is 0 (or has no data) on every port becomes one note under the
 * table ("Pause: 0 on all ports"). vals = one { key: number|null } per port;
 * returns { show: [ keys ], notes: [ { k, zero } ] } (zero false = no data
 * on any port)
 */
function foldCols(keys, vals) {
	var show = [], notes = [];
	keys.forEach(function(k) {
		var any = false, data = false;
		vals.forEach(function(v) {
			if (v[k] != null) data = true;
			if (v[k] != null && v[k] !== 0) any = true;
		});
		if (any) show.push(k);
		else notes.push({ k: k, zero: data });
	});
	return { show: show, notes: notes };
}

/* the language set in LuCI (System → Language), which the theme writes into
 * <html lang>; dates and numbers follow it, not the browser's own language */
var LOCALE = (function() {
	var l = (document.documentElement.getAttribute('lang') || '').replace(/_/g, '-');
	if (!l || l === 'auto') return undefined;
	try { Intl.DateTimeFormat.supportedLocalesOf([ l ]); return l; } catch (e) { return undefined; }
})();

/*
 * Every time is shown and exported in the router's local time (System → Time
 * zone), as its samples are written - not in the browser's: a router set to
 * another zone than the PC (or none at all, UTC) had its samples and its
 * timeline an hour apart. RTZ = its IANA zone when the browser knows it,
 * ROFF = its UTC offset now (s) otherwise; both null = the browser's own.
 */
var RTZ = null, ROFF = null, RFMT = null;

function setZone(tz) {
	var name = tz && tz.name, ok = null;
	if (name) try { RFMT = new Intl.DateTimeFormat('en-US', { timeZone: name, hourCycle: 'h23', year: 'numeric', month: '2-digit',
		day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit' }); ok = name; } catch (e) { ok = null; }
	RTZ = ok;
	ROFF = (!ok && tz && typeof tz.off === 'number') ? tz.off : null;
}

/* { y, mo, d, h, mi, s } of ts in the router's time */
function rparts(ts) {
	if (RTZ && RFMT) {
		var p = {};
		RFMT.formatToParts(new Date(ts * 1000)).forEach(function(x) { p[x.type] = +x.value; });
		return { y: p.year, mo: p.month, d: p.day, h: p.hour % 24, mi: p.minute, s: p.second };
	}
	var d = new Date((ts + (ROFF != null ? ROFF : 0)) * 1000), u = ROFF != null;
	return { y: u ? d.getUTCFullYear() : d.getFullYear(), mo: (u ? d.getUTCMonth() : d.getMonth()) + 1, d: u ? d.getUTCDate() : d.getDate(),
		h: u ? d.getUTCHours() : d.getHours(), mi: u ? d.getUTCMinutes() : d.getMinutes(), s: u ? d.getUTCSeconds() : d.getSeconds() };
}

/* ts of y-mo-d h:00 in the router's time (DST: the offset of that moment) */
function rtime(y, mo, d, h) {
	var g = Date.UTC(y, mo - 1, d, h || 0) / 1000;
	var off = function(ts) { var p = rparts(ts); return Date.UTC(p.y, p.mo - 1, p.d, p.h, p.mi, p.s) / 1000 - Math.floor(ts); };
	var t = g - off(g);
	var o2 = off(t);
	return (g - o2 === t) ? t : g - o2;
}

/* toLocaleString options in the router's time: [ ts to format, options ] */
function rfmt(ts, o) {
	if (RTZ) return [ ts, Object.assign({ timeZone: RTZ }, o) ];
	if (ROFF != null) return [ ts + ROFF, Object.assign({ timeZone: 'UTC' }, o) ];
	return [ ts, o ];
}

/* number with a fixed count of decimals, in the LuCI language (1,5 in Polish) */
function num(v, dec) {
	return Number(v).toLocaleString(LOCALE, { minimumFractionDigits: dec || 0, maximumFractionDigits: dec || 0 });
}

/* a measured number as it is, with the decimals it has (at most two), in the
 * LuCI language: "-21.4 dBm" stood beside "1,5 Mbit/s" in a Polish page */
function dnum(v) {
	return (v == null || v === '' || isNaN(v)) ? '?' : Number(v).toLocaleString(LOCALE, { maximumFractionDigits: 2 });
}

/* what `ethtool --cable-test` says of a pair */
function cableCode(c) {
	return c === 'OK' ? _('OK') : c === 'Open Circuit' ? _('open (cut or not connected)') : c === 'Short within Pair' ? _('short within the pair')
		: c === 'Short to another pair' ? _('short to another pair') : c === 'Unknown' ? _('could not be measured') : (c || '?');
}

/* a fault that was ended without being seen to end */
function endNote(d) {
	return d.no_data ? ' · ' + _('no readings any more, how it ended is not known')
		: '';
}

/* "2026-11-21 18:29:03": for CSV files and file names (machine-readable) */
/* samples.csv carries the router's time with its UTC offset: written in the
 * router's time zone as set (System → Time zone), as the timeline export is -
 * the collector's own zone may be an older one. Rows from an older version
 * have no offset and stay as they are (the router's time then). */
function samplesCsv(data) {
	/* "no data": a counter that does not see the port's traffic (a switch chip) */
	return (data || '').replace(/^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d)([+-]\d\d:\d\d),/gm, function(m, d, t, off) {
		return isoTime(Date.parse(d + 'T' + t + off) / 1000) + ',';
	}).replace(/,no data(?=,|$)/gm, ',' + _('no data'));
}

/* samples.csv and the file before it (samples.prev.csv): the collector
 * starts a new file when one holds keep_s of rows (a rename, not a rewrite).
 * With the same columns they are one table, cut to the last keep_s; a file
 * with other columns (from before a ping target or a port was added) is
 * given apart: { csv, other } */
function joinSamples(prev, cur, keep, now) {
	var lines = function(t) { return (t || '').split('\n').filter(function(l) { return l !== ''; }); };
	var p = lines(prev), c = lines(cur);
	if (!c.length) return { csv: prev || '', other: null };
	if (p.length < 2) return { csv: cur, other: null };
	if (p[0] !== c[0]) return { csv: cur, other: prev };
	var from = now - keep;
	var rows = p.slice(1).concat(c.slice(1)).filter(function(l) {
		var m = l.match(/^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d)([+-]\d\d:\d\d)?,/);
		if (!m || !m[3]) return true;
		return Date.parse(m[1] + 'T' + m[2] + m[3]) / 1000 >= from;
	});
	return { csv: [ c[0] ].concat(rows).join('\n') + '\n', other: null };
}

/* in the router's time (see RTZ) */
function isoTime(ts) {
	var p = rparts(ts);
	var pad = function(n) { return (n < 10 ? '0' : '') + n; };
	return p.y + '-' + pad(p.mo) + '-' + pad(p.d) + ' ' + pad(p.h) + ':' + pad(p.mi) + ':' + pad(p.s);
}

/* date and time for people, in the LuCI language */
function fmtTime(ts) {
	var f = rfmt(ts, { year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit' });
	return new Date(f[0] * 1000).toLocaleString(LOCALE, f[1]);
}

/* shorter: day, month and time (with the year only when asked) */
function fmtShort(ts, year) {
	var o = { month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit' };
	if (year) o.year = 'numeric';
	var f = rfmt(ts, o);
	return new Date(f[0] * 1000).toLocaleString(LOCALE, f[1]);
}

/* time only today, day and time before */
function fmtWhen(ts) {
	var a = rparts(ts), b = rparts(rnow());
	return (a.y === b.y && a.mo === b.mo && a.d === b.d) ? hhmm(ts) : fmtShort(ts);
}

function fmtRate(kbps) {
	if (kbps == null) return '–';
	if (kbps >= 1000) return num(kbps / 1000, 1) + ' Mbit/s';
	return num(kbps) + ' kbit/s';
}

function fmtMs(v) {
	return (v == null) ? '–' : num(v, 1) + ' ms';
}

function fmtSpeed(mbit) {
	if (mbit == null || mbit < 0) return '–';
	return (mbit >= 1000) ? num(mbit / 1000, mbit % 1000 ? 1 : 0) + ' Gbit/s' : num(mbit) + ' Mbit/s';
}

/* the line's speed and where each value is from: one set in the settings and
 * the other one learned were both "highest seen" */
function lineSpeed(b) {
	var src = function(l) { return ' (' + (l ? _('highest seen') : _('set')) + ')'; };
	var rx = b.learned_rx != null ? b.learned_rx : b.learned, tx = b.learned_tx != null ? b.learned_tx : b.learned;
	if (!(b.cap_rx >= 1000)) return '–' + src(rx);
	return rx === tx ? '↓ %s / ↑ %s'.format(fmtRate(b.cap_rx), fmtRate(b.cap_tx)) + src(rx)
		: '↓ %s%s / ↑ %s%s'.format(fmtRate(b.cap_rx), src(rx), fmtRate(b.cap_tx), src(tx));
}

/* the duplex, only when it is not full; "unknown" (a bridge, a VLAN, a Wi-Fi
 * device: they have none) is no mode of the link: "– unknown" */
function duplexNote(d) {
	return d === 'half' ? ' ' + _('half duplex') : d && d !== 'full' && d !== 'unknown' ? ' ' + d : '';
}

/* [number, unit] of a bitrate, for the big numbers on the cards */
function rateParts(kbps) {
	if (kbps == null) return [ '–', '' ];
	return (kbps >= 1000) ? [ num(kbps / 1000, kbps >= 100000 ? 0 : 1), 'Mbit/s' ] : [ num(kbps), 'kbit/s' ];
}

/* one key number on a card: label, value, unit; level colours its top edge */
function kpi(label, value, unit, level, title) {
	return E('div', { 'class': 'ispt-kpi l-' + (level || 'ok'), 'title': title || label }, [
		E('div', { 'class': 'l' }, label),
		E('div', { 'class': String(value).length > 7 ? 'v long' : 'v' }, [ value, unit ? E('span', { 'class': 'u' }, unit) : '' ])
	]);
}

/* the names of the port counters a driver lacks */
function counterName(k) {
	switch (k) {
	case 'crc_rx':   return _('CRC errors');
	case 'pause_rx': return _('pause received');
	case 'pause_tx': return _('pause sent');
	case 'dropb_tx': return _('drops in the switch');
	case 'coll':     return _('collisions');
	default:         return k;
	}
}

/* where a port's counters come from (tooltip lines) */
function countersTitle(c) {
	if (!c) return [];
	var src = c.src === 'ethtool' ? _('switch / network chip counters (ethtool -S, driver %s)').format(c.drv || '?')
		: c.src === 'std' ? _('standard kernel statistics (ethtool-full)')
		: _('kernel interface counters (/sys)');
	var out = [ _('Counters: %s').format(src) + (c.std && c.src === 'ethtool' ? ' + ' + _('standard kernel statistics (ethtool-full)') : '') ];
	if (!c.sysfs) out.push(_('The kernel interface counters of this switch port count only what passes the router\'s CPU – errors and drops are read from the chip.'));
	if (c.missing) out.push(_('No data: %s').format(c.missing.map(counterName).join(', ')));
	if (c.raw) Object.keys(c.raw).forEach(function(k) { out.push('  ' + k + ': ' + c.raw[k]); });
	return out;
}

/* a short note beside the link when the port cannot show everything */
function countersNote(c) {
	if (!c) return null;
	if (c.unknown)
		return E('span', { 'class': 'ispt-warn-text', 'title': _('This driver\'s counters have not been checked: its errors, pause and drops are not judged, only shown as raw counters.') }, _('unknown driver'));
	if (c.need)
		return E('span', { 'class': 'ispt-muted', 'title': _('Install %s to see: %s').format(c.need, (c.missing || []).map(counterName).join(', ') || _('all counters')) },
			_('install %s').format(c.need));
	return null;
}

/* MDI (RFC 4445) of a stream as two numbers with units: Delay Factor and
 * Media Loss Rate (what the abbreviations mean is in the chip's title) */
function mdiText(g) {
	return _('DF %d ms · MLR %d/s').format(g.df, g.mlr || 0);
}

/* TR 101 290 counts of a stream since it began; '' when all are 0. The PCR
 * accuracy counts only on a constant-rate stream (pcr_mode 'cbr'): on a
 * variable-rate one (IPTV is mostly sent so) it does not apply - a count of
 * an older helper without pcr_mode is not shown either */
function trText(tr) {
	if (!tr) return '';
	var p = [];
	if (tr.pat) p.push(_('PAT missing %d×').format(tr.pat));
	if (tr.pmt) p.push(_('PMT missing %d×').format(tr.pmt));
	if (tr.pcr_gap) p.push(_('PCR gap %d×').format(tr.pcr_gap));
	if (tr.pcr_mode === 'cbr' && tr.pcr_ac) p.push(_('PCR inaccurate %d×').format(tr.pcr_ac));
	return p.length ? 'TR 101 290: ' + p.join(', ') : '';
}

/*
 * The stream quality of one channel as separate measures (shown as chips,
 * one per measure, never glued into one line): [ { k, t, title, bad } ].
 * mdi - delay factor and loss rate; tr - TR 101 290 errors (only when there
 * are some); pcr - the PCR accuracy is not judged (variable bitrate)
 */
function qualityParts(g) {
	var out = [];
	if (g.df != null)
		out.push({ k: 'mdi', t: mdiText(g), bad: (g.mlr || 0) > 0,
			title: _('MDI (RFC 4445), the worst second of the last minute. DF = Delay Factor: how late and bunched the packets came, in ms of buffer the decoder needs. MLR = Media Loss Rate: TS packets lost per second.') });
	var tr = trText(g.tr);
	if (tr)
		out.push({ k: 'tr', t: tr, bad: true,
			title: _('ETSI TR 101 290 checks since the channel started: PAT / PMT missing for over 0.5 s (priority 1), PCR more than 100 ms apart and PCR inaccurate (priority 2).') });
	if (g.tr && g.tr.pcr_mode === 'vbr')
		out.push({ k: 'pcr', t: _('PCR accuracy: n/a · VBR'), bad: false,
			title: _('TR 101 290 judges the PCR accuracy only on a constant-rate stream. This channel comes at a variable bitrate (as IPTV usually does), so the check does not apply – it is no fault.') });
	return out;
}

function qualityChips(g) {
	var p = qualityParts(g);
	return p.length ? E('span', { 'class': 'ispt-stats ispt-qc' }, p.map(function(x) {
		return E('span', { 'class': 'ispt-stat' + (x.bad ? ' bad' : ''), 'title': x.title }, x.t);
	})) : '';
}

/* what goes out of a decoder's port against what came in (outwatch.uc) */
function outText(o) {
	return o.res === 'nodata' ? _('no data – the switch chip forwards it by itself')
		: o.res !== 'seen' ? _('listening…')
		: o.lost ? _('%d losses inside the router').format(o.lost) : _('the same as came in');
}

/* a report of the user: what the router saw then */
function markFound(d) {
	if (d.found == null) return '';
	if (d.found) return ' · ' + _('measured at that time, too');
	var c = d.cut || {}, low = (c.min || []).filter(function(v) { return v != null; });
	return ' · ' + _('not visible on the router: look at the decoder, HDMI and the cable behind the port') +
		(low.length ? ' (' + _('a minute before and after: at least %s, %d losses').format(fmtRate(Math.min.apply(null, low)), (c.loss || []).filter(function(l) { return l[1] === 'L'; }).length) + ')' : '');
}

/* of the freezes: whose doing is shown, hinted at, not known */
function proofText(p) {
	return _('%d with proof, %d with a clue, %d undetermined').format(p.direct, p.clue, p.open);
}

/* how much of the time watched the picture quality was measured, by the 1-minute
 * history (24 h at most); hist: { t, s } */
function knownIn(hist, from, to) {
	var w = hist && hist.s && hist.s['iptv:w'], u = hist && hist.s && hist.s['iptv:u'], all = 0, un = 0;
	(w || []).forEach(function(v, i) { if (v > 0 && hist.t[i] >= from && hist.t[i] <= to) { all += v; un += (u && u[i]) || 0; } });
	return all > 0 ? { all: all, pct: 100 - un * 100 / all } : null;
}

/* report: what the stream itself looked like (needs the picture quality) */
function reportTv(st, evs, count, x, row, known) {
	var t = st.iptv;
	if (!t) return '';
	var q = t.quality, rows = '';
	var n = function(type) { return count(function(e) { return e.type === type; }); };
	/* (an entry of a pause only, no packet lost, is none of these) */
	var lost = function(e) { return !!(e.d.cc || e.d.tei || !e.d.gap); };
	var paused = count(function(e) { return e.type === 'ts_errors' && !lost(e); });
	rows += row(_('Lost packets in the stream (picture errors)'), _('%d×').format(count(function(e) { return e.type === 'ts_errors' && lost(e); })) +
		(paused ? ' · ' + _('pauses without a loss: %d×').format(paused) : ''));
	rows += row(_('Delivery jitter (MDI delay factor)'), _('%d×').format(n('stream_jitter')) +
		((q && q.last && q.last.groups || []).filter(function(g) { return g.df != null; }).map(function(g) { return ' · ' + (g.ch || g.grp) + ': ' + mdiText(g); }).join('')));
	/* (as every other row: this router's, and only what counts as a fault) */
	var tr = evs.filter(function(e) { return !e.host && isFault(e) && e.type === 'tr290'; });
	rows += row(_('Stream structure errors (TR 101 290)'), _('%d×').format(tr.length) + (tr.length ? ' · ' + _('PAT missing %d×, PMT missing %d×, PCR gap %d×').format(
		tr.reduce(function(a, e) { return a + (e.d.pat || 0); }, 0), tr.reduce(function(a, e) { return a + (e.d.pmt || 0); }, 0),
		tr.reduce(function(a, e) { return a + (e.d.pcr_gap || 0); }, 0)) : ''));
	/* the PCR accuracy: judged only on a constant-rate stream */
	var gs = (q && q.last && q.last.groups || []).filter(function(g) { return g.tr && g.tr.pcr_mode; });
	if (gs.length)
		rows += row(_('PCR accuracy (TR 101 290)'), gs.map(function(g) {
			return (g.ch || g.grp) + ': ' + (g.tr.pcr_mode === 'cbr' ? _('%d× inaccurate').format(g.tr.pcr_ac || 0) : _('not applicable (variable bitrate)'));
		}).join(' · '));
	if (t.zap && t.zap.n)
		rows += row(_('Channel change time (median, 95th percentile)'), _('%s to the first packet, %s to the picture, %d changes').format(
			msPair(t.zap.med, t.zap.p95), t.zap.pmt_n ? msPair(t.zap.pmt_med, t.zap.pmt_p95) : '–', t.zap.n));
	rows += row(_('Channel started slowly at the ISP (over 3 s)'), _('%d×').format(n('join_slow')));
	if (known) rows += row(_('Picture quality known'), _('%s%% of the time watched (%s of the last 24 h); the rest: packets the router itself did not keep up with, or a channel change').format(num(known.pct, known.pct >= 99.95 ? 0 : 1), fmtDur(known.all)));
	if (!q) rows += row(_('Picture quality'), _('not measured (needs the isp-tester-tsmon package and the option)'));
	return '<h2>' + x(_('TV stream quality')) + '</h2><table>' + rows + '</table>';
}

/* the report: the last results of the IPTV test tab, null = nothing tested. No
 * address, MAC or VLAN is in them */
function reportTest(st, x, row) {
	var t = st.iptv_test, h = '';
	var rows = function(list) { return list.map(function(r) { return row(r[0], r[1]); }).join(''); };
	var parts = [ [ t.quick, _('Quick check') ], [ t.active, _('Active tests') ] ];
	h += '<table>' + rows([ [ _('Measured with'), tv.versions(t.ver) ] ].concat(((st.peers && st.peers.list) || []).filter(function(p) { return p.hb && p.hb.ver; })
		.map(function(p) { return [ _('Router %s').format(p.name), tv.versions(p.hb.ver) ]; }))) + '</table>';
	if (t.causes)
		h += '<h3>' + x(_('Conclusion of the tests')) + '</h3><table>' + rows(t.causes.list.map(function(c) {
			return [ tv.causeText(c.c), tv.verdictText(c.v) + (c.ev || []).map(function(e) { return ' · ' + tv.evText(e); }).join('') ];
		})) + '</table><p>' + tv.helperText(t.causes.helper).map(x).join('<br>') + '</p>';
	if (t.obs) {
		var w = (t.obs.rows || []).filter(function(r) { return r.watched; });
		h += '<h3>' + x(_('Observation')) + '</h3><p class="muted">' + x(_('%s – %s, a channel was watched for %s of it.').format(fmtTime(t.obs.from), fmtTime(t.obs.end || rnow()), fmtDur(t.obs.watch_s))) + '</p><table>' +
			rows(w.map(function(r) { return [ tv.srcText(r.src) + ', ' + tv.ansText(r.ans), _('%d×, the channel stopped %d×').format(r.n, r.stop) + (r.back != null ? ' · ' + _('back after %s').format(tv.secs(r.back)) : '') ]; })) +
			row(_('Stopped without a question'), _('%d×').format((t.obs.nq || {}).rep || 0)) + '</table>';
	}
	parts.forEach(function(p) {
		if (p[0]) h += '<h3>' + x(p[1]) + '</h3><p class="muted">' + x(fmtTime(p[0].ts)) + '</p><table>' +
			rows((p[0].res || []).map(function(r) { return [ tv.title(r.id), tv.resText(r.res) + ' · ' + tv.why(r) + (r.ts ? ' (' + fmtTime(r.ts) + ')' : '') ]; })) + '</table>';
	});
	return '<h2>' + x(_('IPTV test')) + '</h2>' + h;
}

/* report: one line for every freeze, only what was measured. caps: the captures
 * there are, end(e): s it lasted, null = not known */
function reportFreezes(st, stalls, own, caps, end, x) {
	if (!stalls.length) return '';
	var ports = diagnose.wanPorts(st), known = ((st.ports && st.ports.list) || []).filter(function(p) { return ports.indexOf(p.dev) >= 0; })[0];
	var input = function(d) { return d.up === 'gone' ? _('nothing arrived') : d.up === 'flowing' ? _('the channel went on arriving') : _('not known'); };
	var igmp = function(d) {
		if (!d.ev) return _('not measured');
		if (d.ev.rep == null) return _('none seen');
		return _('sent %s s before').format(num(d.ev.rep, d.ev.rep < 10 ? 1 : 0)) + (d.ev.gq != null ? ' · ' + _('last question of the ISP %s s before').format(num(d.ev.gq, 0)) : '');
	};
	var cable = function(e) {
		var mine = own.filter(function(o) { return ports.indexOf((o.d && o.d.dev) || o.src) >= 0; });
		/* (errors are logged up to a minute after they began to be counted) */
		var near = mine.filter(function(o) { return [ 'link_down', 'link_flap', 'errors', 'speed_change' ].indexOf(o.type) >= 0 && (o.d && o.d.from != null ? o.d.from : o.ts) <= e.ts + 30 && o.ts >= e.ts - 30; });
		var last = mine.filter(function(o) { return (o.type === 'link_down' || o.type === 'link_up') && o.ts < e.ts - 30; }).pop();
		if (last && last.type === 'link_down') return _('no link since %s').format(fmtTime(last.ts));
		if (near.length) return near.map(function(o) { return o.type === 'errors' ? _('damaged frames: %s').format(o.d.crc != null ? o.d.crc : o.d.err) : o.type === 'speed_change' ? _('the speed changed') : _('the link dropped'); }).join(', ');
		return !known ? _('not measured') : known.counters && (known.counters.unknown || (known.counters.missing || []).indexOf('crc_rx') >= 0) ? _('link up, damaged frames not counted by this port') : _('link up, no damaged frames');
	};
	return '<h2>' + x(_('Every freeze: what was measured')) + '</h2><table class="ev"><tr>' + [ _('When'), _('Channel'), _('How long'), _('At the router\'s input'), _('IGMP report to the ISP'), _('Port towards the ISP'), _('Capture no.'), _('Clock') ].map(function(h) { return '<th style="width:auto">' + x(h) + '</th>'; }).join('') + '</tr>' +
		stalls.map(function(e) {
			var cap = (caps || []).filter(function(c) { return c.ts >= e.ts - 5 && c.ts <= e.ts + 15; })[0], s = end(e);
			return '<tr>' + [ fmtTime(e.ts), e.d.ch || '–', s == null ? _('not known') : fmtDur(s), input(e.d), igmp(e.d), cable(e), cap ? String(cap.id) + (cap.drops ? ' (' + _('incomplete') + ')' : '') : '–',
				e.nt === 1 ? _('NTP') : e.nt === 0 ? _('not synchronized') : _('not recorded') ].map(function(v) { return '<td>' + x(v) + '</td>'; }).join('') + '</tr>';
		}).join('') + '</table>';
}

/* report: what this router cannot know, whatever it has measured */
function reportLimits(copy, x) {
	return '<h3>' + x(_('What cannot be told from this router')) + '</h3><ul>' + [
		copy ? null : _('Whether a missing packet was lost at the ISP or on the cable just before the router: that takes a second measuring point before it.'),
		_('Whether the picture really stopped on the screen: only what passed the router is seen.'),
		_('What happens between the router\'s port and the decoder, and inside the decoder.'),
		_('Why the ISP stopped a channel. Only what it was sent, and when, is known.'),
		_('What the switch chip of the router passes on by itself, where its counters do not show it.')
	].filter(function(v) { return v; }).map(function(v) { return '<li>' + x(v) + '</li>'; }).join('') + '</ul>';
}

/* report: the files that belong to it, with their sums */
function reportFiles(sums, caps, w, x) {
	var c = (caps || []).filter(function(v) { return v.ts >= w.from && v.ts <= w.to; });
	if (!sums.length && !c.length) return '';
	return '<h2>' + x(_('Files that belong to this report')) + '</h2>' + (sums.length ? '<table class="ev"><tr><th>' + x(_('File')) + '</th><th>SHA-256</th></tr>' + sums.map(function(s) {
		return '<tr><td style="white-space:normal">' + x(s.name) + '</td><td style="font-family:monospace;overflow-wrap:anywhere">' + x(s.sum) + '</td></tr>'; }).join('') + '</table>' : '') +
		(c.length ? '<p>' + x(_('Captures on the router: %s. Each has its sum when it is downloaded.').format(c.map(function(v) { return _('no. %s').format(v.id); }).join(', '))) + '</p>' : '') +
		'<p class="muted">' + x(proof.sumNote()) + '</p>';
}

/* an entry that counts as a fault in the report, as in the analysis: not what
 * the router's own start did, a cable test, or the second router restarting */
function isFault(e) {
	return !startEv(e) && !(e.d && (e.d.ctest || e.d.peer));
}

/* report: every watched port that was in use - link, errors, pause, use */
function reportPorts(st, evs, count, x, row) {
	var list = ((st.ports && st.ports.list) || []).filter(function(p) { return !p.unused; });
	if (!list.length) return '';
	var by = function(dev, types) { return evs.filter(function(e) { return !e.host && isFault(e) && types.indexOf(e.type) >= 0 && (e.d && e.d.dev || e.src) === dev; }).length; };
	var rows = list.map(function(p) {
		var tot = p.totals || {}, c = p.counters;
		var v = [
			p.present === false ? _('missing') : p.up ? fmtSpeed(p.speed) + duplexNote(p.duplex) : _('down'),
			_('link drops %d×').format(by(p.dev, [ 'link_down', 'link_flap' ])),
			_('errors %d× (CRC since start: %s)').format(by(p.dev, [ 'errors' ]), tot.rx_crc_errors == null ? _('no data') : tot.rx_crc_errors),
			_('drops %d×').format(by(p.dev, [ 'drops' ])),
			_('pause %d×').format(by(p.dev, [ 'port_pause' ])),
			_('full %d×').format(by(p.dev, [ 'port_full' ])),
			_('duplex problems %d×').format(by(p.dev, [ 'duplex_half', 'duplex_mismatch' ]))
		];
		if (p.use && p.use.mc != null) v.push(_('multicast %s%% of what it sent').format(dnum(p.use.mc)));
		if (c && (c.unknown || c.missing)) v.push(c.unknown ? _('unknown driver') : _('No data: %s').format(c.missing.map(counterName).join(', ')));
		return row((p.label && p.label !== p.dev ? p.label + ' (' + p.dev + ')' : p.dev), v.join(' · '));
	}).join('');
	return '<h2>' + x(_('Ports')) + '</h2><table>' + rows + '</table>';
}

/* "median / 95th percentile" of milliseconds */
function msPair(med, p95) {
	var f = function(v) { return v == null ? '?' : (v >= 1000 ? num(v / 1000, 1) + ' s' : num(v) + ' ms'); };
	return _('%s (95%%: %s)').format(f(med), f(p95));
}

/* use of a port in % of its speed: the interval's average, the busiest
 * second in brackets; the multicast share in the tooltip */
function useCell(u, speed) {
	if (!u || (u.avg == null && u.peak == null)) return E('td', { 'class': 'n zero' }, '–');
	var t = [ _('Average: %s%% of %s').format(dnum(u.avg), fmtSpeed(speed)) ];
	if (u.peak != null) t.push(_('Busiest second: %s%%').format(dnum(u.peak)));
	else t.push(_('The busiest second is not measured on this port (its counters are read from the switch chip once per interval).'));
	if (u.mc != null) t.push(_('Multicast (TV) is %s%% of what the port sent').format(dnum(u.mc)));
	/* the busiest second is left out on a phone (it stays in the title) */
	return E('td', { 'class': 'n' + (u.full ? ' bad' : ''), 'title': t.join('\n') }, [
		u.avg != null ? Math.round(u.avg) + ' %' : '–', u.peak != null ? E('span', { 'class': 'pk' }, ' (' + Math.round(u.peak) + ')') : '' ]);
}

/* a numeric table cell: right-aligned, a zero is greyed, a non-zero problem count is red */
function numCell(v, badIfNonZero) {
	if (v == null) return E('td', { 'class': 'n zero' }, '–');
	return E('td', { 'class': 'n' + (v === 0 ? ' zero' : (badIfNonZero ? ' bad' : '')) }, num(v));
}

/* does a key/value row show a problem? (such rows are never folded away) */
function isAlert(node) {
	if (!node || !node.nodeType) return false;
	if (node.classList && node.classList.contains('ispt-warn-text')) return true;
	return !!(node.querySelector && node.querySelector('.ispt-warn-text, .ispt-dot.ispt-fail, .ispt-dot.ispt-warn'));
}

function targetName(label, host) {
	if (label === 'gateway')
		return host ? _('ISP gateway (%s)').format(host) : _('ISP gateway');
	return label;
}

function areaName(a) {
	switch (a) {
	case 'wan':    return _('Internet');
	case 'iptv':   return _('IPTV');
	case 'ports':  return _('Ports');
	case 'system': return _('Router');
	case 'user':   return _('Your reports');
	default:       return a;
	}
}

function reasonText(r) {
	return reasonText0(r) + (r.others_ok ? ' · ' + _('the other targets answer: this host, not the line') : '');
}

function reasonText0(r) {
	switch (r.c) {
	case 'dev_missing':     return _('Device %s does not exist').format(r.dev);
	case 'link_down':       return _('%s: link down for %s').format(r.dev, fmtDur(rnow() - r.since));
	case 'errors_now':      return _('%s: receiving errors right now').format(r.dev);
	case 'recent_events':   return r.dev
		? _('%s: problems in the last minutes (see timeline)').format(r.dev)
		: _('Problems in the last minutes (see timeline)');
	case 'target_fail':     return (r.loss != null && r.loss < 100)
		? _('%s: heavy packet loss (%d%%)').format(targetName(r.t), r.loss)
		: _('%s: no response (%d%% loss)').format(targetName(r.t), r.loss != null ? r.loss : 100);
	/* (one ping per collectd reading: one lost is 100 % of it, as in the timeline) */
	case 'target_degraded': return r.one
		? _('%s: 1 ping lost (collectd sends one ping every %s)').format(targetName(r.t), fmtDur(r.read_s || 30))
		/* (3 % lost, under the limit: not why the target is yellow) */
		: (r.loss > 0 && (r.why == null || r.why === 'loss'))
		? _('%s: %d%% packet loss').format(targetName(r.t), r.loss)
		: (r.why === 'jitter')
		? _('%s: high jitter %s').format(targetName(r.t), fmtMs(r.jitter))
		: _('%s: high latency %s').format(targetName(r.t), fmtMs(r.rtt));
	case 'wan_down':        return _('Internet unreachable for %s').format(fmtDur(rnow() - r.since));
	case 'wan_if_down':     return _('WAN interface %s is down (no PPPoE/DHCP session) for %s').format(r.iface, fmtDur(rnow() - r.since));
	case 'no_ping_source':  return _('No ping data: enable the Ping plugin of luci-app-statistics (collectd) and add the ISP gateway and far hosts there.');
	case 'proxy_down':      return _('Multicast proxy %s is not running').format(r.name || '');
	case 'igmp_noquery':    return _('The operator has stopped sending IGMP queries');
	case 'querier_script_err': return ({
			no_ip_full: _('The IGMP querier setting cannot work: the ip command of busybox knows no bridge options – install ip-full (Settings → IPTV → IGMP querier)'),
			no_vlan_snooping: _('The IGMP querier setting cannot work: the kernel or ip-full is too old for per-VLAN IGMP snooping (Settings → IPTV → IGMP querier)'),
			apply_failed: _('The IGMP querier script did not work when it was run – see Settings → IPTV → IGMP querier and the system log (iptv-querier)')
		})[r.err] || _('The IGMP querier script cannot be written: %s (Settings → IPTV → IGMP querier)').format(r.err);
	case 'tvport_diff':     return _('“Always feed TV to this port” is not in effect on %s – the port lost the setting (network restart, link down). It is set again when the port or an interface comes up.').format((r.ports || []).join(', '));
	case 'querier_diff':    return _('The bridge does not match the IGMP querier setting (%s) – a network restart without the script, or the script was changed by hand').format((r.what || []).join(', '));
	case 'querier_test':    return _('A test is running: the IGMP settings are changed for now (%s) and are put back when it ends. Nothing to fix.').format((r.what || []).join(', '));
	case 'querier_membership_short': return _('The bridge forgets a channel after %d s without a report, but the ISP asks only every ~%d s (needs at least %d s) – the decoder\'s channel can drop out between two queries. Raise the IPTV VLAN\'s mcast_membership_interval or let the router ask (Settings → IPTV → IGMP querier).').format(r.membership, r.isp, r.need);
	case 'querier_block_fail': return _('The ISP (%s) is still the IGMP querier although its queries should be blocked – the filter does not catch them').format(r.addr || '?');
	case 'querier_none':    return _('No IGMP querier on VLAN %d for %s – the channels expire').format(r.vlan, fmtDur(rnow() - r.since));
	case 'stream_stalled':  return _('Stream stopped %s ago').format(fmtDur(rnow() - r.since));
	case 'stream_dip':      return _('Bitrate is much lower than usual');
	case 'ts_errors':       return _('Picture errors in the incoming IPTV stream (see timeline)');
	case 'ts_jitter':       return _('Uneven IPTV delivery in the last minutes, no packet lost (see timeline)');
	case 'ts_tr290':        return _('IPTV stream structure warnings in the last minutes (see timeline)');
	case 'ts_quality':      return _('IPTV picture-quality warnings in the last minutes (see timeline)');
	case 'ts_no_helper':    return _('Picture quality needs the isp-tester-tsmon package: install it (see README).');
	case 'ts_helper_failed':
	case 'ts_helper_stalled': return _('Picture quality: the measuring helper (isp-tester-tsmon) stopped, it is restarted automatically – see the system log.');
	case 'ts_no_target':    return _('Picture quality: no IPTV interface to listen on (check the VLAN or device in Settings).');
	case 'ts_drops':        return _('The router was too busy to count every IPTV packet in the last minutes, so some errors may be its own (see the IPTV card).');
	case 'dec_fdb_failed':  return _('Decoders: cannot read the bridge MAC table (bridge fdb)');
	case 'bufferbloat_now': return _('Ping is up by %d ms while the link is %d%% full (%s) – bufferbloat, not an outage').format(r.add, r.load, r.dir === 'up' ? _('upload') : _('download'));
	case 'peer_offline':    return _('Router %s has not reported for %s (switched off, rebooting or the cable between the routers)').format(r.name, fmtDur(rnow() - r.since));
	case 'peer_level':      return _('Router %s reports: %s').format(r.name, levelText(r.lvl === 'fail' ? 'fail' : 'warn').toLowerCase());
	case 'vlan_vlan_not_found': return _('VLAN %d is not on any bridge port – check the VLAN number in Settings.').format(r.vlan);
	case 'vlan_no_bridge_tool': return _('The bridge command is missing: install ip-bridge.');
	case 'vlan_bridge_failed':
	case 'vlan_no_stats':   return _('Cannot read the counters of VLAN %d from the bridge.').format(r.vlan);
	case 'v6_down':         return _('IPv6 does not work for %s while IPv4 does – pages load slowly (the browser tries IPv6 first)').format(fmtDur(rnow() - r.since));
	case 'v6_if_down':      return _('IPv6 interface %s is down for %s').format(r.iface, fmtDur(rnow() - r.since));
	case 'v6_pd_lost':      return _('No IPv6 prefix from the ISP for %s – the home network has no IPv6').format(fmtDur(rnow() - r.since));
	case 'v6_no_route':     return _('No IPv6 default route for %s – the ISP stopped sending router advertisements').format(fmtDur(rnow() - r.since));
	case 'dns_fail_now':    return _('DNS: %d%% of the queries get no answer from the upstream server (for %s)').format(r.pct, fmtDur(rnow() - r.since));
	case 'dns_server_bad':  return _('DNS server %s retries or fails many queries').format(r.server);
	case 'sfp_los':         return _('No light from the line (SFP RX) for %s – the fibre, the connector or the ISP\'s side').format(fmtDur(rnow() - r.since));
	case 'sfp_weak':        return _('Optical signal weaker: RX %s dBm, usually %s dBm').format(dnum(r.rx), dnum(r.base));
	case 'sfp_alarm':       return _('SFP module alarm: %s').format((r.flags || []).join(', '));
	case 'sfp_gone':        return _('The SFP module on %s has not answered for %s').format(r.dev, fmtDur(rnow() - r.since));
	default:                return r.c;
	}
}

/* who asks on the IPTV VLAN (igmp_querier events) */
function querierName(who, addr, port) {
	switch (who) {
	case 'isp':    return _('the ISP') + (addr ? ' (' + addr + ')' : '');
	case 'other':  return _('another device') + ' (' + (addr || '?') + (port ? ', ' + port : '') + ')';
	case 'router': return _('this router');
	case 'wire':   return _('an unelected querier') + ' (' + (addr || '0.0.0.0') + ')';
	case 'off':    return _('snooping off');
	default:       return _('nobody');
	}
}

/* logged while the router was starting (collector: su) - not a fault. (The
 * d.boot of router_reboot is its boot time, not this mark) */
function startEv(e) {
	return !!(e && e.d && e.d.boot === 1 && e.type !== 'router_reboot');
}

/* why an entry is not counted (e.m) */
function uncounted(e) {
	return !e.m ? '' : e.d && e.d.fault === 'loop' ? _('port test') : e.d && e.d.fault === 'lab' ? _('trying a change') : e.d && e.d.fault ? _('simulated') : _('maintenance');
}

/* the text of an event, with what is known about its cause */
function eventText(e) {
	var d = e.d || {}, t = eventText0(e);
	/* (the link events say it in their own text) */
	if (startEv(e) && [ 'link_down', 'link_up', 'link_flap' ].indexOf(e.type) < 0) t += ' · ' + _('router start');
	if (d.peer) t += ' · ' + _('router %s was restarting – not a fault').format(d.peer);
	/* (the stream events say it in their own text) */
	if (d.main === 'reboot' && e.type !== 'stream_stall' && e.type !== 'stream_lost') t += mainNote(d.main);
	/* logged again: it outlasted the router's start or the maintenance */
	if (d.still) t += ' · ' + _('still down after the router\'s start or the maintenance');
	/* the IPTV test tab: a test was running, or its observation saw the same */
	if (d.test) t += ' · ' + _('an active IPTV test was running');
	if (e.type === 'stream_stall' && !e.host && LAST_ST && LAST_ST.iptv_test) {
		var tn = tv.stallNote(d, LAST_ST.iptv_test);
		if (tn) t += ' · ' + tn;
	}
	/* the Internet line's load in the seconds of a ping loss */
	if (d.load && (e.type === 'target_degraded' || e.type === 'target_fail')) t += ' · ' + loadNote(d.load);
	return t;
}

function loadNote(l) {
	var v = _('line ↓ %s ↑ %s Mbit/s at most').format(dnum(l.rx_mbit), dnum(l.tx_mbit));
	if (l.max == null) return v;
	return l.full ? _('the line was full (%d%%): the own traffic, not the ISP').format(l.max) + ' – ' + v
		: l.idle ? _('the line was almost idle (%d%%): not the own traffic').format(l.max) + ' – ' + v
		: _('line load up to %d%%').format(l.max) + ' – ' + v;
}

/* a ping target that lost while the others answered */
function lone(d) {
	return d.others_ok ? ' · ' + _('the other targets answer: this host, not the line') : '';
}

function eventText0(e) {
	var d = e.d || {};
	switch (e.type) {
	case 'monitor_start':   return _('Monitoring started (every %d s)').format(d.interval) +
		/* the collector was restarted right after: one entry, not two */
		(d.restarts ? ' · ' + _('restarted %d× right after (%s)').format(d.restarts, gapWhy(d.restart_why)) : '');
	case 'cleared':         return _('Logs cleared');
	case 'dev_missing':     return _('Device %s disappeared').format(d.dev);
	case 'dev_present':     return _('Device %s is back').format(d.dev);
	/* (info: a port that may be unplugged - a TV, a decoder - not a fault) */
	case 'link_down':       return d.ctest ? _('%s: link down for the cable test').format(d.dev) : d.boot
		? _('%s: no link yet – the router is starting').format(d.dev)
		: e.lvl === 'info'
		? _('%s: no link (device off or cable unplugged)').format(d.dev)
		: _('%s: link DOWN').format(d.dev);
	/* first: it had no link when monitoring started (or the router was
	 * starting) - it did not "come back" */
	case 'link_up':         return d.first
		? _('%s: link up (%s)').format(d.dev, fmtSpeed(d.speed)) + (d.boot ? ' · ' + _('router start') : '') + (d.ctest ? ' · ' + _('after the cable test') : '')
		: _('%s: link back after %s (%s)').format(d.dev, fmtDur(d.dur), fmtSpeed(d.speed));
	case 'link_flap':       return (d.down ? _('%s: no link – it came up for a moment and was lost again (%d×)') : _('%s: link dropped and came back %d× between samples')).format(d.dev, d.n) +
		(d.down_s != null ? ' · ' + _('down %s s in all, first at %s').format(dnum(d.down_s), fmtTime((d.at || [ e.ts ])[0])) : '') +
		(d.boot ? ' · ' + _('router start') : '');
	/* a TV or set-top box switched off that takes its link up now and then */
	case 'link_standby':    return _('%s: device in standby – the link came up %d× from %s to %s').format(d.dev, d.n, fmtShort(d.from), fmtShort(d.to)) +
		(d.max != null ? ', ' + _('for at most %s').format(fmtDur(d.max)) : '') +
		(d.rx || d.tx ? ' · ' + _('pause frames – %d received, %d sent').format(d.rx || 0, d.tx || 0) : '');
	case 'cable_test':      return _('%s: cable test – %s').format(d.dev, d.unsup ? _('not supported by this port') : d.err && !(d.pairs || []).length ? d.err
		: (d.pairs || []).map(function(p) { return p.pair + ': ' + cableCode(p.code) + (p.len != null ? ' (' + _('%s m').format(dnum(p.len)) + ')' : ''); }).join(', ') || '?');
	case 'speed_change':    return _('%s: link speed changed %s → %s').format(d.dev, fmtSpeed(d.from), fmtSpeed(d.to));
	/* (a chip without a CRC counter: no "CRC: 0" for a fact) */
	case 'errors':          return (d.crc == null ? _('%s: %d port errors').format(d.dev, d.err || 0)
		: _('%s: %d port errors, of them CRC/frame: %d').format(d.dev, d.err != null ? d.err : d.crc, d.crc)) +
		(d.crc > 0 ? ' · ' + _('cable or connector') : '');
	case 'drops':           return (d.room ? _('%s: %d dropped packets, %d of them for lack of room in the switch').format(d.dev, d.n, d.room) : _('%s: %d dropped packets').format(d.dev, d.n)) +
		(d.up ? ' · ' + _('port towards the ISP') : '');
	case 'port_full':       return _('%s: link full – %s%% of %s%s').format(d.dev, dnum(d.pct), fmtSpeed(d.speed), d.peak ? ' ' + _('in its busiest second') : '') +
		(d.mc != null ? ' · ' + _('multicast %s%% of what it sent').format(dnum(d.mc)) : '') + (d.up ? ' · ' + _('port towards the ISP') : '');
	case 'stream_jitter':   return _('%s: uneven delivery – the decoder needed up to %d ms of buffer to play it smoothly (in %d of %d seconds), no packet was lost (Delay Factor, MDI)').format(d.ch || d.grp || '?', d.df, d.secs, d.of) +
		' · ' + _('if the picture froze then, the network between the operator\'s source and the router delivers unevenly');
	/* below the limit, but far above what the channel usually has */
	case 'ts_order':        return _('%s: IPTV datagrams arrived in the wrong order (%d×) or twice (%d×). Nothing was lost; some decoders cope badly with it – it comes from two ways through the ISP\'s network').format(d.ch || d.grp || '?', d.n || 0, d.dup || 0);
	case 'ts_maybe':        return _('%s: possibly %d–%d IPTV packets lost at once (%d×). The counters start over after 16 datagrams and show nothing; the stream\'s own clock says so. No proof').format(d.ch || d.grp || '?', d.lo || 0, d.hi || 0, d.n || 1);
	case 'df_rise':         return _('%s: the delivery is getting less even – the decoder needed %d ms of buffer in the last %d min, usually %d ms (Delay Factor, MDI); no packet was lost').format(d.ch || d.grp || '?', d.df, d.min, d.usual);
	case 'tr290':           return _('%s: stream structure error (TR 101 290, priority %d): PAT missing %d×, PMT missing %d×, PCR more than 100 ms apart %d×').format(d.ch || d.grp || '?', d.prio, d.pat || 0, d.pmt || 0, d.pcr_gap || 0) +
		(d.pcr_ac ? ' · ' + _('PCR inaccurate %d× (constant-rate stream)').format(d.pcr_ac) : '') +
		' · ' + _('made where the stream is made – the operator\'s side');
	case 'qdisc_drops':     return _('%s: the router\'s own queue (%s) dropped %d packets – a shaper (SQM) does this on purpose under load; together with ping loss it is the router or the home line, not the ISP').format(d.dev || e.src, d.kind || '?', d.n || 0) +
		(d.backlog ? ' · ' + _('up to %d packets waiting').format(d.backlog) : '');
	case 'duplex_half':     return _('%s: the link runs in HALF duplex at %s – slow and losing frames under load; check the cable and the settings of the device on it').format(d.dev, fmtSpeed(d.speed)) +
		(d.an === 0 ? ' · ' + _('autonegotiation is off on the router\'s port') : '');
	case 'autoneg_off':     return _('%s: autonegotiation is off (fixed %s, %s duplex) – if the other side negotiates, it falls back to half duplex').format(d.dev, fmtSpeed(d.speed), d.duplex || '?') +
		(d.lp === 0 ? ' · ' + _('the other side does not negotiate either') : '');
	case 'speed_low':       return _('%s: link at %s, expected %s – a damaged pair in the cable, a bad plug, or the device switched to a lower speed').format(d.dev, fmtSpeed(d.speed), fmtSpeed(d.expect));
	case 'duplex_mismatch': return _('%s: %d collisions / deferred frames on a link that reports full duplex – the other side runs half duplex (duplex mismatch): frames are lost under load').format(d.dev, d.n || 0) +
		(d.an === 0 ? ' · ' + _('autonegotiation is off on the router\'s port') : d.lp === 0 ? ' · ' + _('the other side does not negotiate') : '');
	case 'port_pause':      return _('%s: pause frames – %d received, %d sent').format(d.dev, d.rx || 0, d.tx || 0) + ' · ' +
		(d.rx ? _('the device on this port asked the router to stop sending for a moment (it cannot keep up)') : _('the switch asked the device on this port to wait (the switch\'s buffer was full)')) +
		(d.up ? ' · ' + _('port towards the ISP') : '');
	/* one ping per collectd reading (as luci-app-statistics ships it: ping every
	 * 30 s): one lost ping is 100 % of that reading - no outage of 30 s */
	case 'target_degraded': return d.one
		? _('%s: 1 ping lost (collectd sends one ping every %s)').format(targetName(e.src, d.host), fmtDur(d.read_s || 30)) + lone(d)
		: (d.loss > 0 && (d.why == null || d.why === 'loss'))
		? _('%s: %d%% packet loss (avg %s)').format(targetName(e.src, d.host), d.loss, fmtMs(d.rtt)) + lone(d)
		: (d.why === 'jitter')
		? _('%s: high jitter %s (ping %s)').format(targetName(e.src, d.host), fmtMs(d.jitter), fmtMs(d.rtt))
		: _('%s: high latency %s').format(targetName(e.src, d.host), fmtMs(d.rtt));
	/* "not responding" only when nothing came back (with 2 pings per round
	 * one lost was 50 % - and "not responding") */
	case 'target_fail':     return ((d.loss != null && d.loss < 100)
		? _('%s: heavy packet loss (%d%%)').format(targetName(e.src, d.host), d.loss)
		: _('%s: not responding (%d%% loss)').format(targetName(e.src, d.host), d.loss != null ? d.loss : 100)) +
		lone(d);
	/* back at the next reading: the trouble was inside one reading (30 s by
	 * default) - how long it really lasted is not known */
	case 'target_ok':       return d.no_data ? _('%s: not measured any more – how the trouble ended is not known').format(targetName(e.src, d.host)) : d.read_s
		? _('%s: OK again at the next reading (%s)').format(targetName(e.src, d.host), fmtMs(d.rtt))
		: _('%s: OK again after %s (%s)').format(targetName(e.src, d.host), fmtDur(d.dur), fmtMs(d.rtt));
	case 'wan_down':        return _('INTERNET DOWN – no target responds');
	case 'wan_up':          return _('Internet back after %s').format(fmtDur(d.dur));
	case 'stream_start':    return (d.svc
		? _('Decoders began fetching data in standby (programme guide or update, %s)').format(fmtRate(d.kbps))
		: _('IPTV stream started (%s)').format(fmtRate(d.kbps))) + chNote(d.ch);
	case 'stream_stall':    return (d.zap
		? _('IPTV: the new channel did not start after a channel change (was %s)').format(fmtRate(d.avg))
		: _('IPTV STREAM STOPPED (was %s)').format(fmtRate(d.avg))) + chNote(d.ch) +
		(d.zap && d.to_ch ? ' · ' + _('switched to %s').format(d.to_ch) : '') + (d.main ? '' : (d.nohome != null && d.up !== 'flowing'
			/* no home port had the channel any more: nothing reported it to the ISP */
			? ' · ' + _('no decoder here had the channel in this router\'s table for %s before – no report went to the ISP, so it stopped sending (router side, not the ISP)').format(fmtDur(d.nohome))
			: (d.who === 'link' ? '' : uplinkNote(d.up)))) + mainNote(d.main) + whoNote(d.who, false, d.link_why, d.miss) + whoNote(d.mw, true, d.mlink_why, d.mmiss) + evNote(d.ev) +
		/* the ISP had heard nothing about this channel for longer than it keeps one */
		/* (not beyond about twice that: the channel kept coming, so the reports
		 * went where this router does not see them - older entries said "5 d") */
		(!d.zap && d.limit && d.rep_ago != null && d.rep_ago > d.limit && d.rep_ago <= 2 * d.limit + 60
			? ' · ' + (d.no_rep ? _('no IGMP report for it went to the ISP in %s') : _('the last IGMP report for it went to the ISP %s before')).format(fmtDur(d.rep_ago))
			: '');
	/* to_ch: it came back on another channel - the viewer switched away from
	 * the frozen one (ch is the channel that stopped) */
	case 'stream_resume':   return _('IPTV stream resumed after %s').format(fmtDur(d.dur)) +
		(d.link ? ' · ' + (d.link_why === 'overflow' || d.link_why === 'pause'
			? _('the router\'s port towards the ISP (%s) could not keep up – the router, not the ISP').format(d.link)
			: d.link_why === 'test' ? _('a test had taken the port towards the ISP (%s) down – not a fault').format(d.link)
			: _('the port towards the ISP (%s) had errors or dropped its link – cable or plug').format(d.link)) : igmpNote(d.igmp)) + chNote(d.ch) +
		(d.to_ch ? ' · ' + _('then switched to %s').format(d.to_ch) : '') + byNote(d);
	case 'stream_off':      return d.svc
		/* avg is the highest rate of its pieces, dur from the first piece to
		 * the last - pauses included (hours, when the guide trickles all night) */
		? _('Decoders fetched data in standby (programme guide or update): up to %s, over %s').format(fmtRate(d.avg), fmtDur(d.dur))
		: d.uplink
		? _('IPTV stream ended: the link towards the ISP went down (%s) – not the viewer').format(d.uplink)
		: d.unwatched
		? _('IPTV stream ended: this router passed it on to no device at home (nobody watched it here, not an outage)')
		: _('IPTV stream ended: decoder switched off (no channel subscribed)');
	case 'stream_lost':     return (d.zap
		? _('IPTV: the channel switched to did not start within %s (not in the subscription, or the ISP does not send it)').format(fmtDur(d.dur))
		: (d.groups > 0 && !d.left && !d.main)
		? _('IPTV stream did not come back within %s (channel still subscribed: outage)').format(fmtDur(d.dur))
		: _('IPTV stream did not come back within %s (decoder off or outage)').format(fmtDur(d.dur))) + chNote(d.ch) + mainNote(d.main) + endNote(d);
	case 'stream_dip':      return _('IPTV bitrate dropped to %s (usual %s)').format(fmtRate(d.kbps), fmtRate(d.avg)) + chNote(d.ch) + mainNote(d.main);
	case 'copy_test':       return d.op === 'start' ? _('Measuring before the router: started') : _('Measuring before the router, over: %s').format(proof.side(d.sum)[0]) + (d.why && d.why !== 'stopped' ? ' · ' + proof.problem(d.why, '?')[0] : '');
	case 'out_loss':        return _('Packets of %s came in whole and did not go out to %s (%d×): lost inside the router (bridge, queue), not at the ISP').format(d.ch || d.grp || '?', d.port || '?', d.times || 1) +
		(d.drops ? ' · ' + _('the port itself dropped %d packets').format(d.drops) : '');
	case 'port_stall':      return _('The router stopped passing the channel to %s (%s) – it still arrives from the uplink and goes to %s').format(d.port, d.ch || d.grp || '?', (d.others || []).join(', ')) +
		(d.expired ? ' · ' + _('no IGMP report came from that port, its membership ran out') : '');
	case 'igmp_foreign':    return _('Another decoder reported watching %s (the report came in through %s) – a decoder behind this router may skip its own report because of it. No matter if the main router has “Always feed TV to this port” on its port towards this router').format(d.ch || d.grp || '?', d.port || '?');
	case 'port_resume':     return _('The router passes the channel to %s again after %s (%s)').format(d.port, fmtDur(d.dur), d.ch || d.grp || '?');
	/* only a pause (q_gap), nothing lost: it read "~0 packets lost (0 gaps)" */
	/* ask: a second router that does not see the decoders' leaves */
	case 'ts_errors':       return d.ask
		? _('%s: the stream paused for %d ms and went on elsewhere – a channel change or a loss; the main router judges it').format(d.ch ? '%s (%s)'.format(d.ch, d.grp) : (d.grp || '?'), d.gap || 0)
		: (!d.cc && !d.tei && d.gap)
		? _('%s: the IPTV stream paused for up to %d ms, no packet lost – possible short freeze').format(d.ch ? '%s (%s)'.format(d.ch, d.grp) : (d.grp || '?'), d.gap)
		: (d.rtp > 0 ? _('%s: %d IPTV datagrams lost in %s, counted by their numbers – possible picture glitch').format(d.ch ? '%s (%s)'.format(d.ch, d.grp) : (d.grp || '?'), d.rtp, fmtDur(d.win))
		: _('%s: at least %d IPTV packets lost in %s (%d gaps) – possible picture glitch').format(
			d.ch ? '%s (%s)'.format(d.ch, d.grp) : (d.grp || '?'), Math.max(d.lost, d.lo || 0), fmtDur(d.win), d.cc + (d.tei || 0)) +
			(d.hi > Math.max(d.lost, d.lo || 0) ? ' · ' + _('by the stream\'s own clock up to %d').format(d.hi) : '')) +
		(d.pids > 1 ? ' · ' + _('picture, sound and tables at once: one larger loss') : '') +
		(d.late ? ' · ' + _('the router read it %d ms late: pauses are uncertain').format(d.late) : '') +
		(d.gap >= 100 ? ' · ' + _('longest pause %d ms').format(d.gap) : '') +
		(d.both ? ' · ' + _('both routers saw it: lost before the main router or at its input') : '');
	case 'wan_if_down':     return _('WAN interface %s DOWN (PPPoE/DHCP session lost)').format(d.iface);
	/* first: down since monitoring started (boot) - no outage was logged */
	case 'wan_if_up':       return (d.first
		? _('WAN interface %s is up').format(d.iface)
		: _('WAN interface %s up again after %s').format(d.iface, fmtDur(d.dur))) + (d.ip ? ' · ' + d.ip : '');
	case 'wan_reconnect':   return _('WAN session restarted (previous one lasted %s)').format(fmtDur(d.prev));
	case 'wan_ip_change':   return _('WAN address changed %s → %s').format(d.from, d.to);
	case 'igmp_noquery':    return _('No IGMP query from the operator for %s (usually every %s)').format(fmtDur(d.silent), fmtDur(d.expected)) +
		(d.router ? ' – ' + _('the router asks the decoders itself, the channels are not affected') : '');
	case 'igmp_noquery_ok': return _('IGMP queries from the operator again after %s').format(fmtDur(d.dur));
	case 'join_slow':       return _('The ISP started %s only %s after a decoder asked for it – slow channel start on the operator side').format(d.ch || d.grp || '?', num((d.ms || 0) / 1000, 1) + ' s');
	case 'igmp_noanswer':   return _('No answer to the operator\'s IGMP query about %s: no report from here reached the ISP while the channel was playing').format(d.ch || d.grp || '?') +
		(d.n > 1 ? ' (' + _('%d×').format(d.n) + ')' : '');
	case 'igmp_querier':    return _('IGMP querier of VLAN %s: %s → %s').format(d.vlan || '?', querierName(d.from, d.prev_addr, d.prev_port), querierName(d.to, d.addr, d.port)) +
		(d.from === 'isp' && d.to === 'router' && d.after ? ' · ' + _('no query from the ISP for %s').format(fmtDur(d.after)) : '') +
		(d.held ? ' · ' + _('the previous one asked for %s').format(fmtDur(d.held)) : '') +
		(d.to === 'isp' && d.blocked ? ' · ' + _('its queries should be blocked: the filter does not catch them') : '');
	case 'igmp_no_querier': return _('NO IGMP querier on VLAN %s – the channels will expire').format(d.vlan || '?');
	case 'igmp_no_querier_ok': return d.to === 'off'
		? _('IGMP snooping switched off on VLAN %s – no querier needed (after %s)').format(d.vlan || '?', fmtDur(d.dur))
		: _('IGMP querier on VLAN %s again after %s: %s').format(d.vlan || '?', fmtDur(d.dur), querierName(d.to, d.addr, d.port));
	case 'proxy_down':      return _('Multicast proxy %s STOPPED').format(d.name);
	case 'proxy_up':        return _('Multicast proxy %s running again after %s').format(d.name, fmtDur(d.dur));
	case 'proxy_restart':   return _('Multicast proxy %s restarted').format(d.name);
	case 'cpu_high':        return _('Router CPU busy: %d%% on %s (softirq %d%%)').format(d.cpu, d.core || 'cpu', d.sirq);
	case 'cpu_high_ok':     return _('Router CPU load normal again after %s').format(fmtDur(d.dur));
	case 'mem_low':         return _('Router is low on RAM: %d%% free').format(d.pct);
	case 'mem_low_ok':      return _('Router RAM OK again after %s').format(fmtDur(d.dur));
	case 'conntrack_full':  return _('Connection table %d%% full (%d of %d)').format(d.pct, d.n, d.max);
	case 'conntrack_full_ok': return _('Connection table OK again after %s').format(fmtDur(d.dur));
	case 'iptv_test':       return tv.eventText(d);
	case 'change_test':     return lab.eventText(d);
	case 'uplink_silent': case 'uplink_silent_ok': case 'uplink_gap': case 'wan_dhcp': case 'wan_restarted': case 'outage_cause':
	case 'lan_noinet': case 'lan_noinet_ok': case 'isp_changed': case 'cfg_changed': case 'path_mtu': case 'path_mtu_ok':
	case 'offload_stall': case 'rogue_dhcp': case 'dhcp_pool': case 'wan_fix': case 'loop_test': case 'offload_test': case 'net_sim':
		return outage.eventText(e, { dur: fmtDur, time: fmtShort });
	case 'user_mark':       return _('You reported: %s').format(markText(d.what)) + (d.note ? ' – „' + d.note + '”' : '') + markFound(d);
	case 'log':             return logText(d.kind) + ' – ' + d.prog + ': „' + d.msg + '”' + (d.n > 1 ? ' (%d×)'.format(d.n) : '');
	case 'trace':           return traceText(e);
	case 'sfp_rx_drop':     return _('OPTICAL SIGNAL WEAKER: RX %s dBm, usually %s dBm (%s dB less) on %s').format(dnum(d.rx), dnum(d.base),
		d.base != null ? num(d.base - d.rx, 1) : '?', d.dev) + (d.why === 'module' ? ' · ' + _('the module itself warns') : d.why === 'min' ? ' · ' + _('below the set limit') : '');
	/* (no_data: another port or module is watched now - it was "Light is back
	 * after ... (RX ? dBm)" for a light nobody saw come back) */
	case 'sfp_rx_drop_ok':  return d.no_data ? _('SFP module on %s: another module is watched now').format(d.dev) : _('Optical signal back to %s dBm after %s (weakest %s dBm)').format(dnum(d.rx), fmtDur(d.dur), dnum(d.min));
	case 'sfp_los':         return _('NO LIGHT from the line on %s (SFP RX) – the fibre, the connector or the ISP\'s side').format(d.dev);
	case 'sfp_los_ok':      return d.no_data ? _('SFP module on %s: another module is watched now').format(d.dev)
		: _('Light is back after %s (RX %s dBm)').format(fmtDur(d.dur), dnum(d.rx));
	case 'sfp_alarm':       return _('SFP module alarm: %s').format((d.flags || []).join(', ')) + (d.temp != null ? ' · %s °C'.format(dnum(d.temp)) : '');
	case 'sfp_alarm_ok':    return d.no_data ? _('SFP module on %s: another module is watched now').format(d.dev)
		: _('SFP module alarm over after %s').format(fmtDur(d.dur));
	case 'sfp_gone':        return _('SFP module on %s does not answer any more (taken out, or it hung)').format(d.dev);
	case 'sfp_gone_ok':     return d.no_data ? _('SFP module on %s: another module is watched now').format(d.dev)
		: _('SFP module on %s answers again after %s').format(d.dev, fmtDur(d.dur));
	case 'decoder_restart': return _('Decoder %s RESTARTED – away for %s on %s (%s)').format(e.src, fmtDur(d.dur), d.port,
		{ link: _('port link went down'), fdb: _('vanished from the MAC table'), quiet: _('silent while the stream stopped') }[d.via] || d.via) +
		(d.stream ? ' – ' + _('the stream stopped because of it, not at the ISP') : '');
	case 'decoder_off':     return _('Decoder %s switched off or unplugged (%s)').format(e.src, d.port);
	case 'decoder_on':      return _('Decoder %s is back after %s').format(e.src, fmtDur(d.dur));
	case 'bufferbloat':     return _('BUFFERBLOAT: ping %s → %s (+%d ms) with the link %d%% full (%s %s of %s Mbit/s)').format(
		fmtMs(d.base), fmtMs(d.rtt), d.add, d.load, d.dir === 'up' ? _('upload') : _('download'),
		dnum(d.dir === 'up' ? d.tx_mbit : d.rx_mbit), dnum(d.dir === 'up' ? d.cap_tx_mbit : d.cap_rx_mbit));
	case 'bufferbloat_ok':  return d.no_data ? _('Bufferbloat: not measured any more – how it ended is not known (at most +%d ms)').format(d.max_add)
		: _('Bufferbloat over after %s (at most +%d ms)').format(fmtDur(d.dur), d.max_add);
	case 'peer_lost':       return _('Router %s stopped reporting').format(e.src) + (d.maint ? ' · ' + _('it is in maintenance') : '');
	case 'peer_back':       return _('Router %s reports again after %s').format(e.src, fmtDur(d.dur));
	case 'v6_down':         return _('IPv6 DOWN – no IPv6 target responds while IPv4 works (pages load slowly)');
	/* (its outage became the whole Internet's: IPv6 is not back) */
	case 'v6_up':           return d.no_data ? _('IPv6: not measured any more – how the outage ended is not known')
		: d.all_down ? _('IPv6: after %s nothing answers at all any more, IPv4 neither – see the Internet outage').format(fmtDur(d.dur))
		: _('IPv6 works again after %s').format(fmtDur(d.dur));
	case 'v6_if_down':      return _('IPv6 interface %s DOWN (DHCPv6 session lost)').format(d.iface);
	case 'v6_if_up':        return d.first ? _('IPv6 interface %s is up').format(d.iface) : _('IPv6 interface %s up again after %s').format(d.iface, fmtDur(d.dur));
	case 'v6_pd_lost':      return _('IPv6 prefix LOST (%s) – the home network has no IPv6').format((d.prev || []).join(', ') || '–');
	case 'v6_pd_back':      return d.down ? _('IPv6 prefix: the loss (%s) went on as a lost IPv6 session').format(fmtDur(d.dur))
		: _('IPv6 prefix back after %s: %s').format(fmtDur(d.dur), (d.prefix || []).join(', ')) + (d.same === false ? ' · ' + _('a different one') : '');
	case 'v6_pd_change':    return _('IPv6 prefix CHANGED %s → %s – devices at home renumber, IPv6 connections break').format((d.from || []).join(', '), (d.to || []).join(', '));
	case 'v6_no_route':     return _('No IPv6 default route on %s – no router advertisement from the ISP for %s').format(d.iface, fmtDur(d.after));
	case 'v6_route_back':   return d.down ? _('IPv6 default route: its loss (%s) went on as a lost IPv6 session').format(fmtDur(d.dur))
		: _('IPv6 default route back after %s').format(fmtDur(d.dur));
	case 'dns_fail':        return _('DNS FAILING: %d%% of the queries sent upstream got no answer (%d of %d within %s)').format(d.pct, d.unans, d.fwd, fmtDur(d.win));
	/* (all_down: it ended because nothing at all answers any more) */
	case 'dns_ok':          return d.all_down ? _('DNS: not judged any more, the whole Internet is down') : d.no_data ? _('DNS: no queries for 10 min, the failure is no longer watched (at worst %d%% unanswered)').format(d.max_pct)
		: _('DNS answers again after %s (at worst %d%% unanswered)').format(fmtDur(d.dur), d.max_pct);
	case 'dns_server_bad':  return _('DNS server %s: %d of %d queries retried or failed within %s (%d retried = no answer in time, %d failed = SERVFAIL/REFUSED)').format(e.src, d.bad, d.sent, fmtDur(d.win), d.retried, d.failed) +
		(d.lat != null ? ' · ' + _('average %d ms').format(d.lat) : '');
	case 'dns_server_ok':   return d.all_down ? _('DNS: not judged any more, the whole Internet is down') : d.no_data
		? _('DNS server %s: no statistics any more (removed from the DNS settings, or the statistics are off)').format(e.src)
		: _('DNS server %s answers normally again').format(e.src);
	case 'router_reboot':   return _('ROUTER RESTARTED – up since %s').format(d.boot ? fmtTime(d.boot) : '?') + (d.ram ? ' · ' + _('earlier data was in RAM and is lost') : '');
	case 'collector_restart': return (d.why === 'hung'
		? _('Monitor restarted by the watchdog: it hung (last report %s before)')
		: _('Monitor restarted after it stopped unexpectedly (last report %s before)')).format(fmtDur(d.after));
	case 'data_gap':        return _('NOT MEASURED from %s to %s (%s): %s').format(d.from ? fmtTime(d.from) : '?', fmtTime(d.to), fmtDur(d.len), gapWhy(d.why));
	case 'ntp_sync':        return _('Clock synchronized by NTP (stratum %s)').format(d.stratum != null ? d.stratum : '?') + (d.after != null && d.after < 3600 ? ' · ' + _('%s after boot').format(fmtDur(d.after)) : '');
	case 'ntp_unsync':      return _('Clock NOT synchronized any more (NTP lost its servers) – times may drift');
	case 'ntp_off':         return _('No NTP client running – the times in the log cannot be trusted');
	case 'maint_start':     return (d.extend ? _('Maintenance extended until %s') : _('MAINTENANCE until %s: what happens meanwhile is not counted and not notified')).format(hhmm(d.until)) + (d.note ? ' – „' + d.note + '”' : '');
	case 'maint_end':       return _('Maintenance over after %s').format(fmtDur(d.dur)) + (d.early ? ' (' + _('ended by hand') + ')' : '');
	case 'dhcp_lease':      return _('Decoder %s: address %s from the operator').format(e.src, d.ip) + (d.lease ? ' · ' + _('lease %s').format(fmtDur(d.lease)) : '') + (d.server ? ' · ' + _('server %s').format(d.server) : '');
	case 'dhcp_new':        return _('Decoder %s took an address anew (switched on or restarted): %s').format(e.src, d.ip);
	case 'dhcp_ip_change':  return _('Decoder %s: address CHANGED %s → %s – the operator gave it a new one, the picture may stop for a moment').format(e.src, d.from, d.to);
	case 'dhcp_nak':        return _('Decoder %s: the operator REFUSED its lease (DHCPNAK)').format(e.src);
	case 'dhcp_expired':    return d.unk
		? _('Decoder %s: lease of %s ran out – probably switched off').format(e.src, d.ip)
		: _('Decoder %s: lease of %s ran out without a renewal').format(e.src, d.ip) + ' · ' + _('the decoder is on');
	case 'dhcp_late':       return _('Decoder %s renewed its lease %s after it had run out').format(e.src, fmtDur(d.late));
	case 'clock_step':      return _('Clock set by %s%s').format(d.by > 0 ? '+' : '−', fmtDur(Math.abs(d.by))) +
		(d.fixed ? ' · ' + _('%d earlier entries of this boot moved to the right time').format(d.fixed) : '');
	default:                return e.type;
	}
}

function fmtPct(v) {
	return v == null ? '–' : num(v, v < 1 ? 2 : 1);
}

function fmtKB(kb) {
	return kb == null ? '–' : (kb >= 1024 ? _('%s MB').format(num(kb / 1024, 1)) : _('%s kB').format(num(kb)));
}

/* what the tester itself uses: proof that it does not load the router */
function selfTitle(s) {
	var t = _('Share of the router\'s whole CPU (%d cores) used by the tester:').format(s.ncpu || 1) + '\n' +
		_('collector (with logread, bridge, rrdtool it runs): now %s%%, average %s%%, at most %s%%, RAM %s').format(fmtPct(s.cpu), fmtPct(s.avg), fmtPct(s.max), fmtKB(s.rss));
	if (s.tsmon) t += '\n' + _('tsmon (IPTV picture): now %s%%, at most %s%%, RAM %s').format(fmtPct(s.tsmon.cpu), fmtPct(s.tsmon.max), fmtKB(s.tsmon.rss));
	return t;
}

function gapWhy(w) {
	switch (w) {
	case 'reboot':  return _('the router restarted');
	case 'stopped': return _('monitoring was turned off');
	case 'crash':   return _('the collector stopped unexpectedly');
	case 'hung':    return _('the collector hung and was restarted by the watchdog');
	case 'stall':   return _('the collector was blocked');
	case 'now':     return _('the collector does not report now');
	default:        return w || '?';
	}
}

/* rows of the timeline drawn at once */
var TL_MAX = 200;

/* maintenance periods [{ from, to, note }] (this router) that touch [from, to] */
function maintIn(events, from, to, nowTs) {
	var out = [], open = null;
	/* failures brought about by hand (IPTV test) are such a time as well */
	var hand = null;
	events.filter(function(e) { return !e.host && (e.type === 'net_sim' || e.type === 'iptv_test' && e.d && e.d.what === 'fault'); })
		.sort(function(a, b) { return a.ts - b.ts; }).forEach(function(e) {
			if (hand != null) out.push({ from: hand, to: e.d.op === 'end' ? e.ts : Math.min(e.ts, hand + 1800), note: _('simulated') });
			hand = e.d.op === 'start' ? e.ts : null;
		});
	if (hand != null) out.push({ from: hand, to: Math.min(nowTs, hand + 7200), note: _('simulated') });
	events.filter(function(e) { return !e.host && (e.type === 'maint_start' || e.type === 'maint_end'); })
		.sort(function(a, b) { return a.ts - b.ts; }).forEach(function(e) {
			if (e.type === 'maint_start') {
				/* one that has no end in the log (the router restarted during it:
				 * it is kept in RAM) was over by its planned end: the next one,
				 * days later, continued it, and everything between was left out */
				if (open && !(e.d.extend && e.ts <= open.until)) {
					out.push({ from: open.from, to: Math.min(open.until, e.ts), note: open.note });
					open = null;
				}
				if (open) open.until = e.d.until;
				else open = { from: e.ts, until: e.d.until, note: e.d.note };
			}
			else if (open) { out.push({ from: open.from, to: Math.min(open.until, e.ts), note: open.note }); open = null; }
		});
	if (open) out.push({ from: open.from, to: Math.min(open.until, nowTs), note: open.note });
	return out.filter(function(p) { return p.to >= from && p.from <= to; });
}

/*
 * When a change was tried (lab.wins.json, the same list by which the router
 * leaves an entry out): one test, the times with the change on that lie in
 * [from, to]. From the start of the test to its end was one window before - a
 * test of a day took the whole day for "excluded", with the hours in it that
 * were as always. Tests of a version that kept no list: short ones as a whole,
 * of long ones it is not known
 */
function labTests(log, events, from, to, nowTs) {
	var list = ((log && log.list) || []).slice(), start = null, known = {};
	list.forEach(function(t) { known[t.ts] = 1; });
	events.filter(function(e) { return !e.host && e.type === 'change_test'; }).sort(function(a, b) { return a.ts - b.ts; }).forEach(function(e) {
		if (e.d.op === 'start') start = e;
		else if (start) {
			if (!start.d.id && e.ts - start.ts <= 3600) list.push({ ts: start.ts, what: start.d.list || [], wins: [ [ start.ts, e.ts ] ] });
			start = null;
		}
	});
	return list.map(function(t) {
		return { ts: t.ts, tv: !!t.tv, what: t.what || [], on: !t.end && !!known[t.ts], wins: t.wins.map(function(p) { return { from: p[0], to: p[1] == null ? nowTs : p[1] }; })
			.filter(function(p) { return p.to > from && p.from < to; }) };
	}).filter(function(t) { return t.wins.length; }).sort(function(a, b) { return a.ts - b.ts; });
}

/* periods without measurements [{ from, to, why }] that touch [from, to] */
function gapsIn(events, from, to) {
	return events.filter(function(e) { return e.type === 'data_gap' && !e.host && e.d && e.d.to >= from && (e.d.from || e.d.to) <= to; })
		.map(function(e) { return { from: e.d.from || e.d.to, to: e.d.to, why: e.d.why }; })
		.sort(function(a, b) { return a.from - b.from; });
}

var MARKS = [
	[ 'tv_freeze', _('TV froze') ],
	[ 'tv_pixel', _('TV picture breaks up') ],
	[ 'net_slow', _('Internet is slow') ],
	[ 'net_down', _('I have no Internet') ],
	[ 'other', _('Something else') ]
];

function markText(w) {
	for (var i = 0; i < MARKS.length; i++)
		if (MARKS[i][0] === w) return MARKS[i][1];
	return _('Something else');
}

function logText(k) {
	switch (k) {
	case 'ppp_echo':       return _('PPPoE: the ISP stopped answering LCP echo');
	case 'ppp_auth':       return _('PPPoE: authentication failed');
	case 'ppp_discovery':  return _('PPPoE: no answer from the ISP access server');
	case 'ppp_down':       return _('PPPoE: connection terminated');
	case 'dhcp_fail':      return _('DHCP: no lease from the ISP');
	case 'dhcp6_fail':     return _('DHCPv6: no answer or no prefix from the ISP');
	case 'proxy_log':      return _('Multicast proxy error');
	case 'nic_timeout':    return _('Network driver / switch chip hang');
	case 'conntrack_drop': return _('Connection table full, packets dropped');
	case 'oom':            return _('Router ran out of memory');
	case 'dns_limit':      return _('DNS server overloaded (query limit)');
	default:               return _('System log');
	}
}

/* "lags only when the link is full?" from the collector's ping/load statistics */
function bloatText(b) {
	if (b.idle_avg == null) return _('measuring…');
	if (!b.load_n) return _('%s at low load; the link has not been full yet').format(fmtMs(b.idle_avg));
	var add = b.load_avg - (b.base != null ? b.base : b.idle_avg);
	var share = b.bloat_n / b.load_n;
	/* (a full link may even answer faster: "-2 ms", not "+-2 ms") */
	return '%s / %s (%s%s) – '.format(fmtMs(b.base != null ? b.base : b.idle_avg), fmtMs(b.load_avg), add < 0 ? '-' : '+', fmtMs(Math.abs(add))) +
		(share >= 0.5 ? _('lags only when the link is full (bufferbloat)')
			: share > 0 ? _('sometimes higher at full link')
			: _('no extra delay at full link'));
}

/* the result of a traceroute/mtr snapshot, in one line */
function traceText(e) {
	var d = e.d || {}, tool = d.tool === 'mtr' ? 'mtr' : 'traceroute';
	var head = _('Path snapshot (%s) to %s').format(tool, d.host) + (d.after != null && d.after > 2 && d.after <= 3600 ? ' ' + _('(%s after the loss started)').format(fmtDur(d.after)) : '') + ': ';
	if (d.err || !(d.hops || []).length) return head + _('no result') + (d.err ? ' (' + d.err + ')' : '');
	if (!d.first_bad) return head + _('no loss to the destination any more – the loss was over, or only ICMP replies of a router on the way were slow');
	return head + (d.first_bad === 1
		? _('loss from the first hop (%s) to the destination – the access line or the ISP\'s first router').format(d.bad_ip || '?')
		: _('loss starts at hop %d (%s) and carries on to the destination (%d%%); up to hop %s (%s) it was fine').format(
			d.first_bad, d.bad_ip || '?', d.dest_loss, d.last_good != null ? d.last_good : '?', d.good_ip || '?'));
}

/* the hops of a snapshot, as a table (timeline and report) */
function traceTable(d) {
	return tscroll(E('table', { 'class': 'ispt-mini', 'style': 'margin:.3em 0;max-width:36em' }, [
		E('tr', {}, [ E('th', {}, _('Hop')), E('th', {}, _('Address')), E('th', {}, _('Loss')), E('th', {}, _('Ping')) ])
	].concat((d.hops || []).map(function(h) {
		var bad = d.first_bad != null && h.n >= d.first_bad;
		return E('tr', { 'class': bad ? 'ispt-warn-text' : '' }, [
			E('td', {}, String(h.n)), E('td', { 'class': 'lbl' }, h.ip || '???'), E('td', {}, '%d%%'.format(h.loss)),
			E('td', {}, h.avg != null ? fmtMs(h.avg) : '–')
		]);
	}))));
}

/* why the answers to the ISP's queries are not counted here (iptv.uc
 * ans_blind), null = they are ("router": the queries are dropped, as set) */
function ansBlindText(why) {
	switch (why) {
	case 'ap':       return _('not counted on an access point – the main router passes the queries and the answers');
	case 'snooping': return _('not counted – IGMP snooping is off, so the switch passes the reports by itself and the router does not see them');
	default:         return null;
	}
}

/* this router is an access point and the part (wan, dns, igmpq, querier,
 * tvport) was not kept on by the user: the main router does it */
function apSkips(st, part) {
	var r = st && st.role;
	return !!r && r.role === 'ap' && (r.keep || []).indexOf(part) < 0;
}

/* events received from the second router carry its host name */
function hostBadge(e) {
	return e.host ? E('span', { 'class': 'ispt-host', 'title': _('Logged by router %s').format(e.host) }, e.host) : '';
}

/* the channel(s) being watched, stored with the event */
function chNote(ch) {
	return ch ? ' · ' + _('channel %s').format(ch) : '';
}

/* a stop of the second router explained by the main one (it saw the decoder's
 * leave or its standby fetch, which the second router cannot see) */
function mainNote(why) {
	return why === 'off' ? ' · ' + _('the main router saw the decoder switch off at that moment – not an outage')
		: why === 'svc' ? ' · ' + _('during a standby data fetch of the decoders (seen by the main router) – not an outage')
		: why === 'zap' ? ' · ' + _('the channel was changed at that moment (seen by the main router) – not an outage')
		: why === 'reboot' ? ' · ' + _('the main router was restarting – not an outage')
		: '';
}

/* channel name of a multicast group, from the status (null = not known) */
function chName(t, grp) {
	var n = t && t.channels && t.channels.names && t.channels.names[grp];
	return (n && n.name) ? n.name : null;
}

/* "TVP 1 (239.0.0.1)", or just the group */
function chLabel(t, grp) {
	var n = chName(t, grp);
	return n ? '%s (%s)'.format(n, grp) : grp;
}

/* ---- building blocks of the card details */

/* a label of a details row */
function kk(label, title) {
	return E('span', { 'class': 'k', 'title': title || null }, label);
}

/* a value: the main text, then lines of detail under it (smaller) */
function vv(main, subs, cls) {
	/* main may be a list (a dot and a text): LuCI's E() does not flatten
	 * nested lists, it would print them as "[object HTMLSpanElement],..." */
	var out = Array.isArray(main) ? main.slice() : [ main ];
	(subs || []).forEach(function(x) { if (x != null && x !== '') out.push(E('span', { 'class': 'ispt-subv' }, x)); });
	return E('span', { 'class': cls || null }, out);
}

/* a hint with a fix (title, what it means, how to fix it) */
function note(level, title, text, fix) {
	return E('div', { 'class': 'ispt-note ' + level, 'role': 'note' }, [
		dot(level),
		E('div', {}, [ E('span', { 'class': 't' }, title), text,
			fix ? E('span', { 'class': 'fix' }, fix) : '' ])
	]);
}

/* a channel as a tag: its name, then the group (the group alone when it has no name) */
function chTag(t, grp) {
	var n = chName(t, grp);
	return E('span', { 'class': 'ispt-ch', 'title': grp }, n ? [ n, E('span', { 'class': 'ip' }, grp) ] : grp);
}

function chTags(t, groups) {
	return E('span', { 'class': 'ispt-tags' }, groups.map(function(g) { return chTag(t, g); }));
}

function portTag(p) {
	return E('span', { 'class': 'ispt-port' }, p);
}

/* a small table for the details: header texts, rows of cells */
function dtab(head, rows) {
	return tscroll(E('table', { 'class': 'ispt-dtab' }, [
		E('tr', {}, head.map(function(h) { return E('th', {}, h); }))
	].concat(rows.map(function(r) { return E('tr', {}, r.map(function(c) { return E('td', {}, c); })); }))));
}

/* "since 21:18 (2 min 15 s)": the clock time and how long */
function sinceText(ts) {
	return _('since %s (%s)').format(fmtWhen(ts), fmtDur(rnow() - ts));
}

/* [ [ 'lan1', [ groups ] ], … ]: the groups of each decoder port, by port name */
function groupsByPort(mdb) {
	var by = {}, order = [];
	mdb.forEach(function(m) {
		if (!by[m.port]) { by[m.port] = []; order.push(m.port); }
		if (by[m.port].indexOf(m.grp) < 0) by[m.port].push(m.grp);
	});
	return order.sort().map(function(p) { return [ p, by[p] ]; });
}

/* the one channel being watched now: its name, or "unknown" when the
 * channel or its name cannot be told (all joined groups are listed under
 * Bridge groups / Channels joined) */
function watching(t) {
	var c = t.channels;
	if (!c || !c.enabled || !t.igmp || !(t.igmp.groups || []).length) return null;
	var g = t.igmp.current, n = g && c.names && c.names[g];
	if (!n || !n.name) return E('em', {}, _('unknown'));
	return [ E('strong', {}, n.name), ' ', E('span', { 'class': 'ispt-groups' }, g),
		n.src === 'manual' ? ' · ' + _('name set by hand') : (n.provider ? ' · ' + n.provider : '') ];
}

/*
 * IGMPv2 report suppression, seen by what happened: a port of a router
 * lost a channel that still arrived and that another port kept (port_stall).
 * Another decoder's report on the second router's uplink (igmp_foreign) only
 * says that it could happen: it is added to a suggestion, never one by
 * itself, and does not bring a closed one back. Nothing either with IGMP
 * snooping off on this router: every port gets all channels then, and the
 * option is not offered. A suggestion with its fix (Settings -> IPTV -> Always feed
 * TV to these ports), not a warning; closed by the user, it comes back only
 * when it happens again after that.
 * events: the timeline, w: the window, st: the state, closed: when it was
 * closed (s, 0 = never). null = nothing to suggest.
 * ports: every port that lost a channel (a port of the second router named
 * with it), local: the ones of this router - the ports to choose
 */
function suppressHint(events, w, st, closed) {
	var t = st && st.iptv, sn = null;
	/* the IPTV VLAN's own snooping first, then the whole bridge's */
	if (t && t.querier && t.querier.conf) sn = t.querier.conf.snooping;
	if (sn == null && t && t.tvport) sn = t.tvport.snooping;
	if (sn == null && t && t.bridge) sn = t.bridge.snooping;
	if (sn === 0 || sn === '0') return null;
	var occ = events.filter(function(e) {
		return (e.type === 'port_stall' || e.type === 'igmp_foreign') && !e.m && e.ts >= w.from && e.ts <= w.to;
	});
	var lost = occ.filter(function(e) { return e.type === 'port_stall'; });
	if (!lost.length) return null;
	var last = lost.reduce(function(a, e) { return e.ts > a.ts ? e : a; });
	if (closed && last.ts <= closed) return null;
	/* (n, chs: of the ports that lost a channel; the reports of other
	 * decoders were counted as "a port lost a channel" too) */
	var ports = [], local = [], chs = [], n = 0;
	lost.forEach(function(e) {
		n++;
		if (e.d.port) {
			var p = (e.host ? e.host + ':' : '') + e.d.port;
			if (ports.indexOf(p) < 0) ports.push(p);
			if (!e.host && local.indexOf(e.d.port) < 0) local.push(e.d.port);
		}
		var c = e.d.ch || e.d.grp;
		if (c && chs.indexOf(c) < 0) chs.push(c);
	});
	/* gone while the option is in effect where it is needed: on every port of
	 * this router that lost a channel, or (only the second router's ports) on
	 * any port of this router */
	var tv = t && t.tvport;
	var on = (tv && tv.active) || [];
	if (local.length ? local.every(function(p) { return on.indexOf(p) >= 0; }) : on.length > 0) return null;
	return { last: last.ts, n: n, ports: ports, local: local, chs: chs,
		missing: local.filter(function(p) { return on.indexOf(p) < 0; }),
		foreign: occ.some(function(e) { return e.type === 'igmp_foreign'; }) };
}

/* whether the channel stopped arriving from the ISP (older events: nothing) */
/* whose freeze it was, judged by the order of the IGMP messages on the
 * ISP's port (collector: stall_ev); main: the main router's verdict on a
 * freeze of the second router */
function whoNote(who, main, why, miss) {
	var t;
	switch (who) {
	case 'left':    t = _('a decoder at home left the channel just then (channel change or standby) – not the ISP'); break;
	case 'q_noans': t = _('the ISP asked about this channel just before and no decoder here answered – home side (IGMP)'); break;
	case 'norep':   t = _('no IGMP report about the channel reached the ISP for longer than it keeps one – home side'); break;
	case 'isp_all': t = _('every channel from the ISP stopped at the same moment – ISP side or the line to it'); break;
	case 'isp':     t = _('reports went out, no decoder left the channel, the ISP stopped it anyway – ISP side'); break;
	case 'isp_q':   t = _('the ISP asked about this channel, the answer left the router in time, and the channel stopped anyway – probably the ISP side; whether the answer reached it is not known'); break;
	case 'zap_q':   t = _('one decoder left the channel, another one here answered the ISP in time that it still watched, and the ISP cut the channel anyway – ISP side'); break;
	case 'q_unsure': t = _('the ISP asked about this channel; whether it got an answer in time is undetermined') + (missNote(miss) ? ' (' + missNote(miss) + ')' : ''); break;
	case 'link':    t = why === 'overflow' ? _('the router\'s port towards the ISP could not take the data in at that moment (receive buffer overflow) – the router, not the ISP')
			: why === 'test' ? _('a test of the port towards the ISP took its link down at that moment – not a fault')
			: why === 'pause' ? _('the router asked the ISP\'s device to pause (its port\'s buffer was full) at that moment – the router, not the ISP')
			: _('CRC errors or a dropped link on the port towards the ISP at that moment – cable or plug (crimp), not the ISP'); break;
	case 'blind':   t = _('the decoders\' IGMP messages are not visible on the ISP port – cannot be told'); break;
	default:        return '';
	}
	return ' · ' + (main ? _('the main router judged: %s').format(t) : t);
}

/* what keeps the verdict of a freeze undetermined (d.miss) */
function missNote(miss) {
	switch (miss) {
	case 'edge': return _('the answer went out at the very end of the time');
	case 'late': return _('the answer went out after the time was over');
	case 'lim':  return _('how long the query waited is not known');
	case 'gap':  return _('the IGMP journal has a gap then');
	case 'dec':  return _('which decoder answered is not known');
	case 'noq':  return _('another decoder reported the channel after the leave, but no query of the ISP was seen');
	default:     return '';
	}
}

/* a moment relative to the stop: "1.7 s before", "0.4 s after" */
function relStop(s) {
	var a = Math.abs(s), v = a >= 60 ? fmtDur(a) : _('%s s').format(num(a, 1));
	return (s > 0 ? _('%s after') : _('%s before')).format(v);
}

/* the IGMP evidence of a freeze (s relative to the stop), in order of time */
function evNote(ev) {
	if (!ev) return '';
	var p = [];
	if (ev.lv != null) p.push([ ev.lv, _('leave %s').format(relStop(ev.lv)) ]);
	if (ev.q != null) p.push([ ev.q, _('ISP query about the channel %s').format(relStop(ev.q)) ]);
	if (ev.rep != null) p.push([ -ev.rep, _('report %s').format(relStop(-ev.rep)) +
		(ev.ans != null ? ' (' + (ev.lim ? _('answered after %s s of %s s').format(num(ev.ans, 2), num(ev.lim, 1)) : _('answered after %s s').format(num(ev.ans, 2))) + ')' : '') ]);
	p = p.sort(function(a, b) { return a[0] - b[0]; }).map(function(x) { return x[1]; });
	if (ev.on) p.push(_('%d other channel(s) kept coming').format(ev.on));
	if (ev.off) p.push(_('%d other channel(s) stopped too').format(ev.off));
	return p.length ? ' · IGMP: ' + p.join(', ') : '';
}

/* the IGMP messages around a freeze (d.jr: [ s from the stop, kind, channel,
 * decoder, s the query waits ]) */
function jrKind(k) {
	switch (k) {
	case 'G': return _('ISP: general query');
	case 'Q': return _('ISP: query about the channel');
	case 'r': return _('another subscriber\'s report');
	case 'R': return _('report (watching)');
	case 'L': return _('leave');
	default:  return k;
	}
}

/* folded out in the timeline */
function journalTable(d) {
	return E('div', {}, [
		tscroll(E('table', { 'class': 'ispt-mini', 'style': 'margin:.3em 0;max-width:42em' }, [ E('tr', {}, [ _('Time from the stop'), _('IGMP message'), _('Channel'), _('Decoder') ].map(function(h) { return E('th', {}, h); })) ]
			.concat(d.jr.map(function(j) {
				return E('tr', {}, [
					E('td', {}, _('%s s').format((j[0] > 0 ? '+' : '') + num(j[0], 1))),
					E('td', { 'class': 'lbl' }, jrKind(j[1]) + (j[4] ? ' (' + _('waits %s s').format(num(j[4], 1)) + ')' : '')),
					E('td', {}, !j[2] ? '–' : j[2] === d.grp && d.ch ? d.ch : j[2]),
					E('td', {}, j[3] ? 'D' + j[3] : '–')
				]);
			})))),
		d.who === 'isp_q' ? E('div', { 'class': 'ispt-muted' }, _('Nobody here left the channel before the query: it was probably caused by another subscriber.')) : ''
	]);
}

/* the same for the CSV and the report: "-1.7 Q, -1.0 R D1" */
function journalText(d) {
	if (!d || !Array.isArray(d.jr) || !d.jr.length) return '';
	return ' · ' + _('IGMP journal (s from the stop): %s').format(d.jr.map(function(j) {
		return (j[0] > 0 ? '+' : '') + num(j[0], 1) + ' ' + j[1] + (j[4] ? '(' + num(j[4], 1) + ')' : '') + (j[3] ? ' D' + j[3] : '') + (j[2] && j[2] !== d.grp ? ' ' + j[2] : '');
	}).join('; '));
}

/* what came just before the data did again (stream_resume) */
function byNote(d) {
	switch (d.by) {
	case 'rep':  return ' · ' + _('came back after a decoder\'s report');
	case 'gq':   return ' · ' + _('came back after the answer to the ISP\'s general query');
	case 'join': return ' · ' + _('came back when another channel was asked for');
	case 'unk':  return ' · ' + _('what brought it back is undetermined');
	default:     return '';
	}
}

function uplinkNote(up) {
	switch (up) {
	case 'gone':    return ' · ' + _('the ISP stopped sending (the channel was gone on the uplink)');
	case 'flowing': return ' · ' + _('the channel was still arriving on the uplink');
	case 'unknown': return ' · ' + _('whether the ISP stopped sending: undetermined');
	default:        return '';
	}
}

function igmpNote(ig) {
	switch (ig) {
	case 'zap':    return ' · ' + _('channel change');
	case 'left':   return ' · ' + _('IGMP membership was dropped');
	case 'joined': return ' · ' + _('still subscribed, data stopped');
	default:       return '';
	}
}

/* hours of the day { from: 0..23, to: 1..24 }, "to" not included; from >= to
 * goes over midnight (22–2). null = the whole day */
function inHours(ts, hr) {
	if (!hr) return true;
	var h = rparts(ts).h;
	return hr.from < hr.to ? (h >= hr.from && h < hr.to) : (h >= hr.from || h < hr.to);
}

/* seconds of [a, b] within the hours (local time, day by day) */
function clipLen(a, b, hr) {
	if (!(b > a)) return 0;
	if (!hr) return b - a;
	var total = 0, p = rparts(a);
	var ranges = hr.from < hr.to ? [ [ hr.from, hr.to ] ] : [ [ 0, hr.to ], [ hr.from, 24 ] ];
	/* day by day in the router's time (Date.UTC rolls the date over) */
	for (var i = 0; ; i++) {
		var day = new Date(Date.UTC(p.y, p.mo - 1, p.d + i));
		var y = day.getUTCFullYear(), mo = day.getUTCMonth() + 1, dd = day.getUTCDate();
		if (rtime(y, mo, dd, 0) >= b) break;
		ranges.forEach(function(r) {
			var s0 = rtime(y, mo, dd, r[0]), e0 = rtime(y, mo, dd, r[1]);
			total += Math.max(0, Math.min(b, e0) - Math.max(a, s0));
		});
	}
	return total;
}

function hoursText(hr) {
	return hr ? _('%02d:00–%02d:59 every day').format(hr.from, (hr.to + 23) % 24) : _('the whole day');
}

/* the time of this router's first entry on the timeline, at most dflt */
function oldestEvent(events, dflt) {
	return events.reduce(function(m, e) { return (!e.host && e.ts > 0 && e.ts < m) ? e.ts : m; }, dflt);
}

/* "2026-11-21" of a local day, for <input type="date"> */
function dayStr(ts) {
	return isoTime(ts).substr(0, 10);
}

/* local midnight of "2026-11-21" */
function dayTs(s) {
	var m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s || '');
	return m ? rtime(+m[1], +m[2], +m[3], 0) : null;
}

/* problems per hour of day, to spot e.g. evening congestion */
function hourHistogram(events, from, to) {
	var h = [];
	for (var i = 0; i < 24; i++) h.push(0);
	events.forEach(function(e) {
		if (e.ts < from || e.ts > to || e.lvl === 'info' || e.type === 'trace' || e.m || e.type === 'user_mark') return;
		/* the end of a problem is not one of its own (as in the analysis:
		 * "stream did not come back" was counted as a second problem) */
		if (diagnose.recovery[e.type]) return;

		h[rparts(e.ts).h]++;
	});
	return h;
}

/* ---------------------------------------------------------------- charts */

function esc(s) {
	return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/"/g, '&quot;');
}

/* typical spacing of samples, used to detect gaps (collector stopped, reboot) */
function medianStep(t) {
	if (t.length < 3) return 60;
	var d = [];
	for (var i = 1; i < t.length; i++) d.push(t[i] - t[i - 1]);
	d.sort(function(a, b) { return a - b; });
	return d[Math.floor(d.length / 2)] || 60;
}

function hhmm(ts, secs) {
	var o = { hour: '2-digit', minute: '2-digit' };
	if (secs) o.second = '2-digit';
	var f = rfmt(ts, o);
	return new Date(f[0] * 1000).toLocaleTimeString(LOCALE, f[1]);
}

/* attach a crosshair + tooltip to an svg chart */
function attachTooltip(wrap, svgEl, geo, t, lines) {
	var tip = E('div', { 'class': 'ispt-tip', 'style': 'display:none' });
	var cross = document.createElementNS('http://www.w3.org/2000/svg', 'line');
	cross.setAttribute('y1', geo.T); cross.setAttribute('y2', geo.H - geo.B);
	cross.setAttribute('stroke', 'currentColor'); cross.setAttribute('opacity', '0.5');
	cross.setAttribute('stroke-dasharray', '3 3'); cross.style.display = 'none';
	svgEl.appendChild(cross);
	wrap.appendChild(tip);

	svgEl.addEventListener('mousemove', function(ev) {
		var r = svgEl.getBoundingClientRect();
		var px = (ev.clientX - r.left) / r.width * geo.W;
		if (px < geo.L || px > geo.W - geo.R) { tip.style.display = 'none'; cross.style.display = 'none'; return; }
		var ts = geo.t0 + (px - geo.L) / (geo.W - geo.L - geo.R) * geo.span;

		var lo = 0, hi = t.length - 1;
		while (hi - lo > 1) { var mid = (lo + hi) >> 1; if (t[mid] < ts) lo = mid; else hi = mid; }
		var k = (Math.abs(t[lo] - ts) <= Math.abs(t[hi] - ts)) ? lo : hi;
		if (Math.abs(t[k] - ts) > geo.step * 2) { tip.style.display = 'none'; cross.style.display = 'none'; return; }

		var xx = geo.x(t[k]);
		cross.setAttribute('x1', xx); cross.setAttribute('x2', xx); cross.style.display = '';
		dom.content(tip, [ E('strong', {}, fmtTime(t[k])) ].concat(lines(k).map(function(l) { return E('div', {}, l); })));
		tip.style.display = '';
		var left = (xx / geo.W) * r.width;
		tip.style.left = (left > r.width * 0.6 ? left - tip.offsetWidth - 12 : left + 12) + 'px';
	});
	svgEl.addEventListener('mouseleave', function() { tip.style.display = 'none'; cross.style.display = 'none'; });
}

/* which control has the focus: what it is, what it says, and which one of
 * those that say the same (none: null) */
function controls(root) { return Array.prototype.slice.call(root.querySelectorAll('button,summary,input,select,a[href]')); }
function controlName(n) { return n.tagName + '|' + (n.getAttribute('aria-label') || (n.tagName === 'INPUT' ? n.parentNode : n).textContent); }

function focusKey(root) {
	var a = document.activeElement;
	if (!a || a === root || !root.contains || !root.contains(a)) return null;
	var name = controlName(a);
	return { name: name, nth: controls(root).filter(function(n) { return controlName(n) === name; }).indexOf(a) };
}

function focusBack(root, key) {
	var n = controls(root).filter(function(x) { return controlName(x) === key.name; })[Math.max(0, key.nth)];
	if (n) n.focus({ preventScroll: true });
}

/* the charts are drawn as wide as the page: scaled down from 800 to a phone,
 * their text was under 5 px high, and on a big screen larger than the page's */
function chartWidth(root) {
	var w = root && root.clientWidth;
	/* (the first time the page is not there yet: as wide as LuCI's part of it) */
	if (!w && typeof document.getElementById === 'function') w = (document.getElementById('view') || {}).clientWidth;
	return w ? Math.max(280, Math.min(1600, Math.round(w))) : 800;
}

/*
 * series: [{ name, color, data: [v|null], fmt }], t: [ts]
 * opts: { from, to, title, bands, fmt (axis), min_max, legend, height, width }
 */
function lineChart(t, series, opts) {
	opts = opts || {};
	var W = opts.width || 800, H = opts.height || 150, L = 46, R = 8, T = 8, B = 20;
	var n = t.length;

	if (n < 2)
		return E('div', { 'class': 'ispt-muted' }, _('Collecting data…'));

	var t0 = (opts.from != null) ? opts.from : t[0];
	var t1 = (opts.to != null) ? opts.to : t[n - 1];

	/* the scale of what is shown: the data holds up to 24 h, and one peak
	 * hours outside the window made the curve in it a flat line */
	var max = opts.min_max || 1;
	series.forEach(function(s) { s.data.forEach(function(v, i) { if (v != null && v > max && t[i] >= t0 && t[i] <= t1) max = v; }); });
	var lead = max / Math.pow(10, Math.floor(Math.log10(max)));
	max = niceMax(max);
	/* (1 and 10 too: in quarters they read 0.3, 0.8 and 3, 8) */
	var divs = (Math.round(max / Math.pow(10, Math.floor(Math.log10(max)))) === 5 || lead > 5 || max === 1 || max === 10) ? 5 : 4;
	/* counts: whole numbers only ("0 0 1 1 1" beside one CRC error) */
	if (!opts.fmt && max < 4) divs = max;

	var span = Math.max(1, t1 - t0);
	var step = medianStep(t);
	var x = function(ts) { return L + (ts - t0) / span * (W - L - R); };
	var y = function(v) { return T + (1 - Math.max(0, Math.min(v, max)) / max) * (H - T - B); };

	var svg = '<svg viewBox="0 0 ' + W + ' ' + H + '" xmlns="http://www.w3.org/2000/svg" font-size="12" fill="currentColor">';

	/* highlighted bands (e.g. loss / stall) */
	(opts.bands || []).forEach(function(b) {
		/* cut to the window: one that began before it covered the axis labels */
		if (b.to < t0 || b.from > t1) return;
		var x0 = Math.min(Math.max(L, x(b.from)), W - R - 2), x1 = Math.min(W - R, x(b.to));
		svg += '<rect x="' + x0 + '" y="' + T + '" width="' + Math.max(2, x1 - x0) +
			'" height="' + (H - T - B) + '" fill="' + b.color + '" opacity="0.25"><title>' + esc(b.title || '') + '</title></rect>';
	});

	for (var i = 0; i <= divs; i++) {
		var v = max * i / divs, yy = y(v);
		svg += '<line x1="' + L + '" x2="' + (W - R) + '" y1="' + yy + '" y2="' + yy + '" stroke="currentColor" opacity="0.12"/>';
		svg += '<text x="' + (L - 4) + '" y="' + (yy + 4) + '" text-anchor="end" opacity="0.8">' + esc(opts.fmt ? opts.fmt(v) : Math.round(v)) + '</text>';
	}

	var ticks = W < 480 ? 2 : 4;
	for (var j = 0; j <= ticks; j++) {
		var ts = t0 + span * j / ticks;
		svg += '<text x="' + x(ts) + '" y="' + (H - 5) + '" text-anchor="' + (j === 0 ? 'start' : j === ticks ? 'end' : 'middle') + '" opacity="0.8">' +
			hhmm(ts, span < 600) + '</text>';
	}

	series.forEach(function(s) {
		var path = '', pen = false;
		for (var k = 0; k < n; k++) {
			var val = s.data[k];
			if (val == null || (k > 0 && t[k] - t[k - 1] > step * 3)) pen = false;
			if (val == null || t[k] < t0 || t[k] > t1) { pen = false; continue; }
			/* (h0: a value alone between two without one is a dot, not nothing) */
			path += (pen ? 'L' : 'M') + x(t[k]).toFixed(1) + ' ' + y(val).toFixed(1) + (pen ? '' : 'h0');
			pen = true;
		}
		if (path)
			svg += '<path d="' + path + '" fill="none" stroke="' + s.color + '" stroke-width="1.6" stroke-linejoin="round" stroke-linecap="round"/>';
	});

	svg += '</svg>';

	var div = E('div', { 'class': 'ispt-svgwrap' });
	div.innerHTML = svg;

	attachTooltip(div, div.firstChild, { W: W, H: H, L: L, R: R, T: T, B: B, t0: t0, span: span, step: step, x: x }, t, function(k) {
		return series.map(function(s) {
			var v = s.data[k];
			return s.name + ': ' + (v == null ? (s.loss && s.loss[k] >= 100 ? _('no response') : '–') : (s.fmt ? s.fmt(v, k) : String(v)));
		});
	});

	var legend = E('div', { 'class': 'ispt-legend' }, series.map(function(s) {
		return E('span', {}, [ E('i', { 'style': 'background:' + s.color }), s.name ]);
	}));

	return E('div', { 'class': 'ispt-chart' }, [
		opts.title ? E('div', { 'class': 'title' }, opts.title) : '',
		div,
		series.length > 1 || opts.legend ? legend : ''
	]);
}

/* thin green/yellow/red strip showing overall health over time; grey
 * hatched = not measured (router off, monitoring off) */
function statusRibbon(t, lvls, from, to, gaps, maints, minutes, width) {
	var W = width || 800, H = 22, L = 46, R = 8;
	var span = Math.max(1, to - from), step = medianStep(t);
	var x = function(ts) { return L + (ts - from) / span * (W - L - R); };
	var col = [ 'var(--ispt-ok-line)', 'var(--ispt-warn-line)', 'var(--ispt-fail-line)' ];

	var svg = '<svg viewBox="0 0 ' + W + ' ' + H + '" xmlns="http://www.w3.org/2000/svg" font-size="12" fill="currentColor">' +
		'<rect x="' + L + '" y="4" width="' + (W - L - R) + '" height="14" fill="currentColor" opacity="0.08"/>';

	for (var k = 0; k < t.length; k++) {
		var v = lvls[k];
		/* a sample covers the time before it; a point of the 1-minute history
		 * is dated to the start of its minute (it was drawn a minute early) */
		var a = minutes ? t[k] : t[k] - step, b = a + step;
		if (v == null || b < from || a > to) continue;
		var x0 = Math.max(L, x(a)), x1 = Math.min(W - R, x(b));
		svg += '<rect x="' + x0.toFixed(1) + '" y="4" width="' + Math.max(0.8, x1 - x0).toFixed(1) + '" height="14" fill="' + (col[v] || '#999') + '"/>';
	}
	svg += '<defs><pattern id="ispt-hatch" width="6" height="6" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">' +
		'<rect width="3" height="6" fill="#888" opacity="0.55"/></pattern></defs>';
	(maints || []).forEach(function(g) {
		var x0 = Math.max(L, x(g.from)), x1 = Math.min(W - R, x(g.to));
		if (x1 <= x0) return;
		svg += '<rect x="' + x0.toFixed(1) + '" y="4" width="' + Math.max(0.8, x1 - x0).toFixed(1) + '" height="14" fill="#3b82c4" opacity="0.75">' +
			'<title>' + esc(g.title || _('Maintenance (not counted)') + (g.note ? ': ' + g.note : '')) + '</title></rect>';
	});
	(gaps || []).forEach(function(g) {
		var x0 = Math.max(L, x(g.from)), x1 = Math.min(W - R, x(g.to));
		if (x1 <= x0) return;
		svg += '<rect x="' + x0.toFixed(1) + '" y="4" width="' + Math.max(0.8, x1 - x0).toFixed(1) + '" height="14" fill="url(#ispt-hatch)">' +
			'<title>' + esc(_('Not measured: %s').format(gapWhy(g.why))) + '</title></rect>';
	});
	svg += '<text x="' + (L - 4) + '" y="15" text-anchor="end" opacity="0.8">' + esc(_('State')) + '</text></svg>';

	var div = E('div', { 'class': 'ispt-svgwrap' });
	div.innerHTML = svg;
	attachTooltip(div, div.firstChild, { W: W, H: H, L: L, R: R, T: 4, B: 4, t0: from, span: span, step: step, x: x }, t, function(k) {
		return [ levelText([ 'ok', 'warn', 'fail' ][lvls[k]]) ];
	});
	return E('div', { 'class': 'ispt-chart' }, div);
}

function niceMax(v) {
	var p = Math.pow(10, Math.floor(Math.log10(v)));
	var f = v / p;
	return (f <= 1 ? 1 : f <= 2 ? 2 : f <= 5 ? 5 : 10) * p;
}

/* contiguous ranges where pred(i) is true -> bands */
function bandsFor(t, pred, color, title) {
	var out = [], start = null, step = medianStep(t);
	/* not over a time without samples: a loss in the last minute before the
	 * router was switched off was a red band until the next morning */
	var end = function(i) { out.push({ from: t[start], to: i < t.length ? Math.min(t[i], t[i - 1] + 2 * step) : t[i - 1], color: color, title: title }); start = null; };
	for (var i = 0; i < t.length; i++) {
		if (start != null && t[i] - t[i - 1] > step * 3) end(i);
		if (pred(i)) { if (start == null) start = i; }
		else if (start != null) end(i);
	}
	if (start != null) end(t.length);
	return out;
}

/* -------------------------------------------------------------- download */

function download(name, text, mime) {
	var blob = new Blob([ text ], { type: mime || 'text/csv' });
	var a = E('a', { href: URL.createObjectURL(blob), download: name, style: 'display:none' });
	document.body.appendChild(a);
	a.click();
	setTimeout(function() { URL.revokeObjectURL(a.href); a.remove(); }, 1000);
}

/* a file that is evidence: its SHA-256 shown on the page, a file of it on request
 * (two downloads at once: the browser may let only one through, and it was the
 * sum that came), and named in the report made after it. (sessionStorage: until the page is closed) */
function sumsOf() {
	try { return JSON.parse(window.sessionStorage.getItem('ispt-sums') || '[]'); } catch (e) { return []; }
}
function downloadSum(name, text, mime) {
	var bytes = new TextEncoder().encode(text), sum = sha256.hex(bytes);
	download(name, bytes, mime);
	try { window.sessionStorage.setItem('ispt-sums', JSON.stringify(sumsOf().concat({ name: name, sum: sum, ts: rnow() }).slice(-20))); } catch (e) {}
	ui.addNotification(null, E('div', {}, [ E('p', {}, name), E('p', { 'style': 'font-family:monospace;overflow-wrap:anywhere' }, 'SHA-256 ' + sum), E('p', {}, proof.sumNote()),
		E('p', {}, proof.sumButton(name, sum)) ]), 'info');
	return sum;
}

function stamp() {
	return isoTime(rnow()).replace(/[: ]/g, '-');
}

function csvCell(v) {
	v = (v == null) ? '' : String(v);
	/* channel names come from the stream, notes from whoever clicked: a
	 * leading = + - @ would be run as a formula by a spreadsheet (the
	 * collector's own CSV guards against it the same way) */
	if (/^[=+\-@\t\r]/.test(v)) v = "'" + v;
	return /[",\r\n]/.test(v) ? '"' + v.replace(/"/g, '""') + '"' : v;
}

/* a row of the timeline export; the last column says why an entry does not
 * count (a test, maintenance), as the tag in the timeline does */
var EVENT_COLS = 'time,level,router,area,source,event,message,not_counted';
function eventRow(e, me) {
	return [ isoTime(e.ts), e.lvl, e.host || me, e.area, e.src, e.type, eventText(e) + journalText(e.d), uncounted(e) ].map(csvCell).join(',');
}

/* ------------------------------------------------------------------ view */

var RANGES = [ [ 3600, _('1 h') ], [ 6 * 3600, _('6 h') ], [ 24 * 3600, _('24 h') ] ];

/* null = there is no such file, undefined = it could not be read now */
function readJson(path) {
	return fs.read_direct(path).then(function(t) {
		try { return JSON.parse(t); } catch (e) { return null; }
	}).catch(function(e) { return (e && e.name === 'NotFoundError') ? null : undefined; });
}

/* the details too: picture errors of two channels in one tick (both from
 * source "quality") had the same time, type and source, and the second one
 * vanished from the timeline, the charts and the report */
function evKey(e) {
	return e.ts + '|' + e.type + '|' + e.src + '|' + (e.host || '') + '|' + JSON.stringify(e.d || null);
}

/* recent: the newest events (rpcd, every 5 s), base: the whole timeline file
 * (every 30 s). The recent list is the end of the timeline without holes, so
 * between its first and its last second it is the timeline: the file's copies
 * there are left out. They were compared by their content, and an entry the
 * collector completed later (the channel's name, whose freeze it was, "that
 * router was restarting") was shown and counted twice until the file was read
 * again. At its first and last second the file may hold others too: matched
 * there by what does not change (evId; the channel of a stream's start is
 * filled in later).
 * Newest first. Events of the same second keep the order they happened in
 * (the file is oldest first, rpcd's recent list newest first): a stable sort
 * of that mix by time alone turned them around in the exported CSV
 * (read oldest first) - "stalled" after "resumed", "link up" before "down" */
function evId(e) {
	return e.ts + '|' + e.type + '|' + e.src + '|' + (e.host || '') + '|' + ((e.type !== 'stream_start' && e.d && e.d.grp) || '');
}

function mergeEvents(recent, base) {
	var lo = Infinity, hi = -Infinity, edge = {}, out = [], late = [];
	recent.forEach(function(e) { if (e.ts < lo) lo = e.ts; if (e.ts > hi) hi = e.ts; });
	recent.forEach(function(e) {
		if (e.ts === lo || e.ts === hi) { var k = evId(e); edge[k] = (edge[k] || 0) + 1; }
	});
	base.forEach(function(e) {
		if (e.ts > lo && e.ts < hi) return;
		if (e.ts === lo || e.ts === hi) {
			var k = evId(e);
			if (edge[k] > 0) { edge[k]--; return; }
		}
		/* the file was read after the recent list: what is new in it is later */
		(e.ts >= hi && lo !== hi ? late : out).push(e);
	});
	out = out.concat(recent.slice().reverse(), late);
	var pos = new Map();
	out.forEach(function(e, i) { pos.set(e, i); });
	return out.sort(function(x, y) { return (y.ts - x.ts) || (pos.get(y) - pos.get(x)); });
}

return view.extend({
	filter: '',
	range: 24 * 3600,     /* visible window length */
	end: null,            /* window end (null = live / now) */
	allEvents: [],
	minHist: null,
	evCache: null,
	proofData: null,      /* the captures, the measurement before the router (ubus "proof_status") */
	outData: null,        /* the journal of outages (ubus "outage") */
	outKeep: {},          /* what is open on its card */

	load: function() {
		/* (rpcd restarting after an update: an error page that stayed; the poll
		 * goes on from "No answer from the router") */
		return Promise.all([ callStatus().catch(function() { return { failed: true, enabled: null }; }),
			callEvents(200, '').catch(function() { return {}; }), readJson('/tmp/isp-tester/events.json'), readJson('/tmp/isp-tester/history.json'), readJson('/tmp/isp-tester/lab.wins.json') ]);
	},

	/* ---- time window */
	now: function() {
		var st = this.last && this.last[0] && this.last[0].state;
		return Math.max(rnow(), st ? st.ts : 0);
	},

	win: function() {
		var to = (this.end == null) ? this.now() : this.end;
		return { from: to - this.range, to: to, live: this.end == null };
	},

	setWindow: function(range, end) {
		this.range = range;
		this.end = (end == null || end >= this.now() - 5) ? null : end;
		this.redraw();
	},

	/* the merged timeline is asked for about ten times per redraw (cards,
	 * charts, analysis, timeline): the same inputs give the same list, so it
	 * is merged and sorted once. Callers must not change the returned array. */
	events: function() {
		var recent = (this.last && this.last[1] && this.last[1].events) || [];
		var base = this.allEvents || [];
		/* "another decoder's report came in" says nothing while this router
		 * feeds TV to a port anyway (Settings -> IPTV -> Always feed TV):
		 * left out of the timeline then (the second router, which logs them,
		 * cannot know) */
		var st = this.last && this.last[0] && this.last[0].state;
		var tv = st && st.iptv && st.iptv.tvport;
		var fed = !!(tv && tv.active && tv.active.length);
		var c = this.evCache;
		if (c && c.recent === recent && c.base === base && c.fed === fed) return c.out;
		var out = mergeEvents(recent, base);
		if (fed) out = out.filter(function(e) { return e.type !== 'igmp_foreign'; });
		this.evCache = { recent: recent, base: base, fed: fed, out: out };
		return out;
	},

	/* this router's events, oldest first, for the chart bands (each chart
	 * filtered and sorted the whole timeline again on every 5 s redraw) */
	ownAsc: function() {
		var all = this.events(), c = this.ascCache;
		if (c && c.all === all) return c.out;
		var out = all.filter(function(e) { return !e.host; }).reverse();
		this.ascCache = { all: all, out: out };
		return out;
	},

	rangeName: function(range) {
		var r = RANGES.filter(function(x) { return x[0] === range; })[0];
		return r ? r[1] : fmtDur(range);
	},

	/* chart data for the window: fine 10 s data when live and it covers the window, 1-minute aggregates otherwise */
	chartData: function(st, w) {
		var fine = st.history || { t: [], s: {} };
		if (w.live && fine.t.length && fine.t[0] <= w.from + (st.interval || 10) * 2)
			return { h: fine, fine: true };
		/* (one minute is no line yet: the charts of the first minute turned back
		 * into "Collecting data…") */
		if (w.live && this.range <= 3600 && !(this.minHist && this.minHist.t.length > 1))
			return { h: fine, fine: true };
		return { h: this.minHist || { t: [], s: {} }, fine: false };
	},

	renderNav: function() {
		var self = this, w = this.win();
		var btn = function(label, active, fn, title) {
			return E('button', { 'class': 'cbi-button' + (active ? ' active' : ''), 'aria-pressed': active ? 'true' : 'false', 'aria-label': title || null, 'title': title || '', 'click': fn }, label);
		};
		var winText = w.live
			? _('last %s (live)').format(this.rangeName(this.range))
			: fmtShort(w.from) + ' – ' + fmtShort(w.to);

		return E('div', { 'class': 'ispt-nav' }, RANGES.map(function(r) {
			return btn(r[1], self.range === r[0], function() { self.setWindow(r[0], self.end); });
		}).concat([
			btn('◀', false, function() { var x = self.win(); self.setWindow(self.range, x.to - self.range / 2); }, _('Earlier')),
			btn('▶', false, function() { var x = self.win(); if (!x.live) self.setWindow(self.range, x.to + self.range / 2); }, _('Later')),
			btn(_('Now'), w.live, function() { self.setWindow(self.range, null); }),
			E('span', { 'class': 'win' }, winText)
		]));
	},

	/* ---- probable cause */
	renderDiagnosis: function(st, w) {
		var self = this, r = this.analyze(st, w);

		var total = r.isp + r.home;
		var ispPct = total ? Math.round(r.isp * 100 / total) : 0;

		var head = E('div', { 'class': 'head' }, [
			E('div', { 'class': 'ispt-muted' }, _('Probable cause (%s)').format(w.live ? _('last %s').format(this.rangeName(this.range)) : _('selected period'))),
			E('div', { 'class': 'verdict' }, [ dot(r.verdict === 'none' || r.verdict === 'minor' ? 'ok' : r.verdict === 'mixed' ? 'warn' : 'fail'), diagnose.verdictText(r.verdict) ]),
			total ? E('div', {}, [
				E('div', { 'class': 'ispt-scale' }, [
					E('div', { 'style': 'width:' + ispPct + '%;background:#c0563b' }),
					E('div', { 'style': 'width:' + (100 - ispPct) + '%;background:#3b6fc0' })
				]),
				E('div', { 'class': 'ispt-scale-lbl' }, [
					E('span', {}, _('ISP %d%%').format(ispPct)),
					E('span', {}, _('Router / home %d%%').format(100 - ispPct))
				]),
				E('div', { 'class': 'ispt-muted', 'style': 'font-size:max(12px,.85em);margin-top:.3em' },
					diagnose.confidenceText(r.confidence) + ' · ' + _('%d problems, %d IPTV freezes').format(r.problems, r.stalls) +
					(r.stalls ? ' (' + proofText(r.proof) + ')' : '') +
					(r.zaps ? ' · ' + _('%d channel changes ignored').format(r.zaps) : '') +
					(r.decoder_stalls ? ' · ' + _('%d during decoder restarts').format(r.decoder_stalls) : '') +
					(r.decoder_off_stalls ? ' · ' + _('%d when the decoder was switched off').format(r.decoder_off_stalls) : ''))
			]) : E('div', { 'class': 'ispt-muted', 'style': 'font-size:max(12px,.9em)' }, _('Nothing was logged that points at a fault.'))
		]);

		/* the 8 that weigh most (the verdict rests on them), shown by time:
		 * the latest first, findings without a moment (notes) at the end */
		var items = r.findings.slice(0, 8).sort(function(a, b) {
			return (b.last || 0) - (a.last || 0);
		}).map(function(f) {
			return E('li', {}, [
				E('span', { 'class': 'ispt-side ' + f.side }, diagnose.sideText(f.side)),
				E('span', {}, diagnose.findingText(f)),
				f.last ? E('span', { 'class': 'ispt-muted', 'style': 'margin-left:auto;white-space:nowrap;font-size:max(12px,.85em);font-variant-numeric:tabular-nums',
					'title': fmtTime(f.last) }, _('last %s').format(fmtWhen(f.last))) : ''
			]);
		});

		return E('div', { 'class': 'ispt-diag' }, [
			head,
			items.length ? E('ul', { 'class': 'list' }, items) : '',
			this.renderSuggestions(st, w),
			E('div', { 'class': 'rep' }, E('button', { 'class': 'cbi-button cbi-button-action', 'title': _('Summary of the selected period for your ISP; print it or save it as PDF.'),
				'click': function() { self.reportDialog(); } }, _('Report for the ISP'))),
			E('div', { 'class': 'ispt-muted', 'style': 'flex-basis:100%;font-size:max(12px,.8em)' },
				_('Heuristic based on what happened at the same time; treat it as a hint, not proof. The timeline below is the evidence.'))
		]);
	},

	/* suggestions with their fix (not warnings): shown under the probable
	 * causes until closed; back only when it happens again after that */
	renderSuggestions: function(st, w) {
		var self = this, hints = (this.last && this.last[0] && this.last[0].hints) || {};
		var h = suppressHint(this.events(), w, st, hints.suppress || 0);
		if (!h) return '';
		var tv = st.iptv && st.iptv.tvport;
		var what = [];
		if (h.ports.length)
			what.push(_('%d× a port lost a channel that still arrived and that another port kept (%s; %s).').format(h.n, h.ports.join(', '), h.chs.join(', ')));
		if (h.foreign)
			what.push(_('Another decoder\'s IGMP report came in on the second router\'s uplink: the decoder behind it may keep its own report back.'));
		var close = function() {
			return callHintClose('suppress').then(function(r) {
				if (self.last && self.last[0]) self.last[0].hints = (r && r.hints) || Object.assign({}, hints, { suppress: Math.floor(rnow()) });
				self.redraw();
			}).catch(function(e) {
				ui.addNotification(null, E('p', _('Could not save: %s').format(e.message)), 'error');
			});
		};
		var where = h.missing.length
			? _('Settings → IPTV → “Always feed TV to this port”: choose %s.').format(h.missing.join(', '))
			: _('Settings → IPTV → “Always feed TV to this port”: on the main router choose the port towards the second router.');
		return E('div', { 'class': 'ispt-hint' }, [
			E('div', { 'class': 'ispt-hint-head' }, [
				E('strong', {}, _('Suggestion: IGMPv2 report suppression between decoders')),
				E('span', { 'class': 'ispt-muted', 'style': 'margin-left:auto;font-size:max(12px,.85em)', 'title': fmtTime(h.last) }, _('last %s').format(fmtWhen(h.last))),
				E('button', { 'class': 'cbi-button', 'click': ui.createHandlerFn(this, close),
					'title': _('Hidden until it happens again') }, _('Close'))
			]),
			E('p', {}, _('Decoders that speak IGMPv2 and watch the same channel hear each other\'s reports and stop sending their own. The switch chip passes these reports from port to port by itself, so the router sees no report from the silent decoder\'s port and stops the channel there: that decoder freezes while the other one plays.')),
			what.length ? E('p', {}, what.join(' ')) : '',
			E('p', {}, [ E('strong', {}, _('Fix:')), ' ', where, ' ',
				_('The port then gets every channel watched at home whatever reports came from it – usually some tens of Mbit/s more on that port. Not for a port with a switch behind it that has no IGMP snooping and other devices on it.'),
				tv && tv.err ? E('span', { 'class': 'ispt-warn-text' }, ' ' + _('It is set but not in effect – see Settings.')) : '' ])
		]);
	},

	analyze: function(st, w, hr) {
		var br = st.iptv && st.iptv.bridge;
		return diagnose.analyze(this.events(), w.from, w.to, {
			/* only these hours of every day (report), null = all */
			inHours: hr ? function(ts) { return inHours(ts, hr); } : null,
			wan_device: st.wan && st.wan.device,
			/* ping targets behind the ISP's gateway, null = no pings at all */
			far_targets: st.wan && st.wan.targets && st.wan.targets.length ? st.wan.targets.filter(function(t) { return t.label !== 'gateway' && !t.own && t.loss != null; }).length : null,
			/* the ports the Internet really goes through (its device may be a VLAN) */
			wan_ports: diagnose.wanPorts(st),
			/* the port the IPTV comes in on: may be another one */
			uplink: diagnose.iptvPort(st),
			/* s of a span within the chosen hours (report) */
			clip: hr ? function(a, b) { return clipLen(a, b, hr); } : null,
			iptv_direction: st.iptv && st.iptv.direction,
			bridge: br,
			membership_interval: br && br.membership_interval,
			query_interval: br && br.query_interval,
			igmp: st.iptv && st.iptv.igmp,
			igmpq: st.iptv && st.iptv.igmpq,
			querier: st.iptv && st.iptv.querier,
			/* the observation of the IPTV test tab: answered in time, stopped anyway */
			obs: st.iptv_test && st.iptv_test.obs ? { out: tv.obsSum(st.iptv_test.obs, 'out', [ 'ok' ]), home: tv.obsSum(st.iptv_test.obs, 'home', [ 'ok' ]) } : null,
			iptv_on: !!st.iptv
		});
	},

	/* ---- banner */
	renderBanner: function(res) {
		var st = res.state;

		if (res.failed) {
			return E('div', { 'class': 'ispt-banner ispt-bg-unknown' }, [
				dot('unknown', true),
				E('div', { 'class': 'big' }, _('No answer from the router.'))
			]);
		}

		if (!res.enabled) {
			return E('div', { 'class': 'ispt-banner ispt-bg-unknown' }, [
				dot('unknown', true),
				E('div', {}, [
					E('div', { 'class': 'big' }, _('Monitoring is turned off')),
					E('div', { 'class': 'sub' }, res.data_link
						? _('Nothing is measured or logged. The data collected so far stays in %s.').format(res.data_link)
						: _('Nothing is measured or logged. The data collected so far stays available until reboot.'))
				]),
				E('div', { 'class': 'meta' }, E('button', {
					'class': 'cbi-button cbi-button-positive',
					'click': ui.createHandlerFn(this, 'toggleEnabled', true)
				}, _('Turn on')))
			]);
		}

		if (!res.running) {
			return E('div', { 'class': 'ispt-banner ispt-bg-fail' }, [
				dot('fail', true),
				E('div', {}, [
					E('div', { 'class': 'big' }, _('Monitoring is not running')),
					E('div', { 'class': 'sub' }, _('It is turned on but the collector is not running – see the system log (logread -e isp-tester).'))
				]),
				E('div', { 'class': 'meta' }, E('button', {
					'class': 'cbi-button cbi-button-positive',
					'click': ui.createHandlerFn(this, 'toggleEnabled', true)
				}, _('Restart')))
			]);
		}

		if (!st) {
			return E('div', { 'class': 'ispt-banner ispt-bg-unknown' }, [
				dot('unknown', true),
				E('div', { 'class': 'big' }, _('Waiting for the first measurement…'))
			]);
		}

		/* running, but the state is not updated: hung (procd's watchdog restarts it) */
		var stale = rnow() - st.ts;
		var wdt = (st.watchdog && st.watchdog.timeout) || Math.max(60, st.interval * 6);
		if (stale > Math.max(st.interval * 3, 30)) {
			return E('div', { 'class': 'ispt-banner ispt-bg-fail' }, [
				dot('fail', true),
				E('div', {}, [
					E('div', { 'class': 'big' }, _('MONITOR IS NOT WORKING')),
					E('div', { 'class': 'sub' }, (stale < wdt + 30
						? _('The collector has not reported for %s – it seems to hang. The watchdog restarts it automatically after %s.')
						: _('The collector has not reported for %s, and the watchdog (%s) did not restart it – see the system log (logread -e isp-tester).')).format(fmtDur(stale), fmtDur(wdt)) +
						' ' + _('Nothing is measured meanwhile; the gap will be in the report.'))
				]),
				E('div', { 'class': 'meta' }, E('button', {
					'class': 'cbi-button cbi-button-positive',
					'click': ui.createHandlerFn(this, 'toggleEnabled', true)
				}, _('Restart')))
			]);
		}

		var o = lvl(st.overall);
		var problems = [];
		[ [ 'wan', st.wan ], [ 'iptv', st.iptv ], [ 'ports', st.ports ] ].forEach(function(a) {
			if (a[1] && a[1].level && a[1].level !== 'ok' && a[1].level !== 'unknown')
				problems.push(areaName(a[0]) + ': ' + levelText(a[1].level).toLowerCase());
		});
		((st.peers && st.peers.list) || []).forEach(function(p) {
			if (!p.online && p.level === 'warn') problems.push(_('%s: not reporting').format(p.name));
			else if (p.level === 'warn' || p.level === 'fail') problems.push(p.name + ': ' + levelText(p.level).toLowerCase());
		});

		var headline = (o === 'ok') ? _('Everything works')
			: (o === 'warn') ? _('Works, but there were problems')
			: _('Fault right now');

		var c1 = st.counts && st.counts.h1 || { warn: 0, err: 0 };
		var c24 = st.counts && st.counts.h24 || { warn: 0, err: 0 };

		return E('div', { 'class': 'ispt-banner ispt-bg-' + o }, [
			dot(o, true),
			E('div', {}, [
				E('div', { 'class': 'big' }, headline),
				E('div', { 'class': 'sub say' }, problems.length ? problems.join(' · ') : _('Internet, IPTV and ports look healthy.'))
			]),
			E('div', { 'class': 'meta' }, [
				E('div', {}, _('Last hour: %d errors, %d warnings').format(c1.err, c1.warn)),
				E('div', {}, _('Last 24 h: %d errors, %d warnings').format(c24.err, c24.warn)),
				E('div', { 'class': stale > st.interval * 3 ? 'ispt-warn-text' : '' },
					_('Updated %s ago · running for %s').format(fmtDur(stale), fmtDur(st.ts - st.started))),
			]),
			/* what is pressed the moment something happens; the rest is below */
			E('div', { 'class': 'btns' }, [
				E('button', { 'class': 'cbi-button cbi-button-action important',
					'title': _('Click the moment you notice a problem (TV freezes, Internet slow). It is logged and compared with the measurements.'),
					'click': ui.createHandlerFn(this, 'showMark') }, [ E('span', { 'class': 'ispt-i flag', 'aria-hidden': 'true' }), _('Problem now') ]),
				st.iptv ? E('button', { 'class': 'cbi-button cbi-button-action',
					'title': _('One click, nothing to choose: the TV picture stands still at this moment.'),
					'click': ui.createHandlerFn(this, 'froze') }, _('TV froze now')) : ''
			])
		]);
	},

	froze: function() {
		var self = this;
		return callMark('tv_freeze', '', 0).then(function(r) {
			ui.addNotification(null, E('p', r && r.result ? _('Logged. In a minute the timeline says what was measured then.') : _('Could not log the report.')), r && r.result ? 'info' : 'error');
			setTimeout(function() { self.refreshNow(); }, 12000);
		}).catch(function(e) { ui.addNotification(null, E('p', _('Could not log the report.') + ' ' + e.message), 'error'); });
	},

	/* a freeze was measured in the last half hour: did anybody see it? One at a
	 * time, the newest first, and none that nobody could see (a channel change) */
	renderAsk: function(st) {
		var self = this, t = rnow(), done = this.asked || (this.asked = {});
		if (!st.iptv) return '';
		var s = this.events().filter(function(e) {
			return !e.host && !e.m && e.type === 'stream_stall' && e.lvl === 'err' && e.ts > t - 1800 && e.d && !e.d.seen && e.d.who !== 'left' && !e.d.zap && !done[e.ts];
		})[0];
		if (!s) return '';
		var say = function(v, text) {
			return E('button', { 'class': 'cbi-button', 'style': 'margin-left:.4em', 'click': function() {
				done[s.ts] = 1;
				callMark('', '', 0, s.ts, v).catch(function() { delete done[s.ts]; });
				self.redraw();
			} }, text);
		};
		return E('div', { 'class': 'ispt-banner ispt-bg-maint', 'style': 'padding:.5em 1em' }, [
			E('div', {}, [ E('strong', {}, _('Did the picture freeze at %s?').format(fmtTime(s.ts).slice(-8))), ' ', s.d.ch ? '(' + s.d.ch + ') ' : '',
				say('yes', _('Yes')), say('no', _('No')), say('away', _('I was not watching')) ])
		]);
	},

	showMark: function() {
		var self = this, clicked = Date.now();
		var note = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'style': 'width:100%', 'maxlength': 200,
			'placeholder': _('Optional note, e.g. channel, room, what you saw') });
		var send = function(what) {
			ui.hideModal();
			/* the time of the click counts, not of the choice: the router dates
			 * the mark back by the seconds spent in this dialog (it used the
			 * moment of the choice, and only said how late that was) */
			var late = Math.max(0, Math.round((Date.now() - clicked) / 1000));
			return callMark(what, note.value || '', late).then(function(r) {
				ui.addNotification(null, E('p', r && r.result
					? _('Logged. It will appear in the timeline within one interval.')
					: _('Could not log the report.') + (r && r.error === 'not_running' ? ' ' + _('Monitoring is not running.') : '')), r && r.result ? 'info' : 'error');
				setTimeout(function() { self.refreshSlow().then(function() { self.redraw(); }); }, 12000);
			}).catch(function(e) {
				ui.addNotification(null, E('p', _('Could not log the report.') + ' ' + e.message), 'error');
			});
		};
		ui.showModal(_('What is wrong right now?'), [
			E('p', _('This puts a mark on the timeline. The analysis then checks whether the router measured something at that moment.')),
			E('div', { 'class': 'ispt-choices' }, MARKS.map(function(m) {
				return E('button', { 'class': 'cbi-button cbi-button-action', 'click': function() {
					send(m[0]);
					/* (the page is a device at home: what it reaches tells the router from the rest) */
					if (m[0] === 'net_down' && self.last && self.last[0].state && self.last[0].state.outage) return outage.noInternet();
				} }, m[1]);
			})),
			note,
			E('div', { 'class': 'right', 'style': 'margin-top:.8em' }, E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Cancel')))
		]);
	},

	/* the collector keeps restarting: say so, the measurements have holes */
	renderRestarts: function(st) {
		var t = rnow();
		var n = this.events().filter(function(e) { return !e.host && e.type === 'collector_restart' && e.ts > t - 3600; }).length;
		if (n < 2) return '';
		return E('div', { 'class': 'ispt-banner ispt-bg-warn', 'style': 'padding:.5em 1em' }, [
			dot('warn'), E('div', {}, [ E('strong', {}, _('The monitor restarted %d× in the last hour').format(n)), ' – ',
				_('it crashes or hangs; see the system log (logread -e isp-tester) and report it. Measurements have short gaps.') ])
		]);
	},

	/* start, extend or end (0) a maintenance and say what came of it (done:
	 * '' = nothing to say) */
	sendMaint: function(min, note, done, failed) {
		var self = this;
		return callMaint(min, note).then(function(r) {
			/* a request the router refused is not "not running" */
			var ok = r && r.result && r.running;
			if (!ok || done)
				ui.addNotification(null, E('p', ok ? done : (r && r.result) ? _('Monitoring is not running.') : failed), ok ? 'info' : 'warning');
			setTimeout(function() { self.refreshNow(); }, 11000);
		}).catch(function(e) {
			ui.addNotification(null, E('p', failed + ' ' + e.message), 'error');
		});
	},

	/* ---- maintenance: "I am working on the network" */
	showMaint: function() {
		var self = this;
		var note = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'style': 'width:100%', 'maxlength': 120,
			'placeholder': _('Optional note, e.g. replacing the switch') });
		var go = function(min) {
			ui.hideModal();
			return self.sendMaint(min, note.value || '', _('Maintenance starts within one interval.'), _('Could not start the maintenance.'));
		};
		ui.showModal(_('Working on the network'), [
			E('p', _('While you re-plug cables, restart the switch or change settings, what happens is still logged, but it is not counted as a fault: it is left out of the analysis and the report, the cards do not stay yellow afterwards, and no notifications are sent.')),
			E('div', { 'class': 'ispt-choices' }, [ 15, 30, 60, 120 ].map(function(m) {
				return E('button', { 'class': 'cbi-button cbi-button-action', 'click': function() { go(m); } }, _('%d min').format(m));
			})),
			note,
			E('div', { 'class': 'right', 'style': 'margin-top:.8em' }, E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Cancel')))
		]);
	},

	/* ---- cable test of a port (ethtool-full, a PHY that can do it): on
	 * request only, it takes the link down for a few seconds */
	cableTestDialog: function(st) {
		var ports = ((st.ports && st.ports.list) || []).map(function(p) { return p.dev; });
		var sel = E('select', { 'class': 'cbi-input-select' }, ports.map(function(d) { return E('option', { 'value': d }, d); }));
		var out = E('div', { 'style': 'margin-top:.8em' }), unsup = [], missing = null, busy = false;
		var MISSING = { no_ethtool: _('ethtool is not installed.'), no_ethtool_full: _('The cable test needs the ethtool-full package.') };
		var start = E('button', { 'class': 'cbi-button cbi-button-negative' }, _('Test the cable now'));
		var noTest = function(dev) {
			out.textContent = '';
			out.appendChild(E('p', { 'class': 'ispt-warn-text' }, ports.length > 1 && ports.every(function(d) { return unsup.indexOf(d) >= 0; })
				? _('None of these ports supports the cable test.') : _('%s does not support the cable test.').format(dev)));
			out.appendChild(E('p', {}, _('The port\'s chip or its driver in this OpenWrt version cannot do it. This says nothing about the cable, and the link was not interrupted. To check the cable, watch the port\'s errors (CRC) and link speed in the Ports card, or try another cable.')));
		};
		/* what is known before a test: missing package, ports that cannot */
		var ready = function() {
			var no = unsup.indexOf(sel.value) >= 0;
			start.disabled = busy || no || !!missing;
			if (busy) return;
			if (missing) out.textContent = MISSING[missing] || '';
			else if (no) noTest(sel.value);
			else out.textContent = '';
		};
		var learn = function(r) {
			unsup = (r && r.unsup) || unsup;
			missing = (r && r.missing) || null;
			Array.prototype.forEach.call(sel.options, function(o) {
				o.textContent = unsup.indexOf(o.value) >= 0 ? _('%s (not supported)').format(o.value) : o.value;
			});
		};
		sel.addEventListener('change', ready);
		callCableTestStatus().then(function(r) { learn(r); ready(); }).catch(function() {});
		var show = function(r) {
			if (r.state === 'unsupported' || (r.res && r.res.unsup)) { noTest(r.dev); return true; }
			if (r.state === 'running' || r.state === 'reading') { out.textContent = _('Testing %s…').format(r.dev); return false; }
			if (r.state !== 'done' || !r.res) { out.textContent = _('The test did not give a result.') + (r.out ? ' ' + r.out : ''); return true; }
			var x = r.res;
			if (x.err && !(x.pairs || []).length) { out.textContent = _('The test could not run: %s').format(x.err); return true; }
			out.innerHTML = '';
			out.appendChild(tscroll(E('table', { 'class': 'ispt-mini' }, [ E('tr', {}, [ E('th', {}, _('Pair')), E('th', {}, _('Result')), E('th', { 'class': 'n' }, _('Fault at')) ]) ].concat(
				x.pairs.map(function(p) {
					return E('tr', {}, [ E('td', {}, p.pair), E('td', { 'class': p.code === 'OK' || p.code === 'Unknown' ? 'lbl' : 'lbl ispt-warn-text' }, cableCode(p.code)),
						E('td', { 'class': 'n' }, p.len != null ? _('%s m').format(dnum(p.len)) : '–') ]);
				})))));
			out.appendChild(E('p', { 'class': 'ispt-muted' }, x.ok ? _('All pairs OK.') : _('A pair that is open or shorted at a few metres is usually the plug or the wall socket; near the far end, the device\'s plug. A 100 Mbit/s link uses only pairs A and B.')));
			return true;
		};
		start.addEventListener('click', function() {
			busy = start.disabled = sel.disabled = true;
			var end = function() {
				busy = sel.disabled = false;
				start.disabled = !!missing || unsup.indexOf(sel.value) >= 0;
			};
			out.textContent = _('Starting…');
			callCableTest(sel.value).then(function(r) {
				if (!r || !r.result) {
					if (r && r.error === 'unsupported') {
						if (unsup.indexOf(sel.value) < 0) unsup = unsup.concat(sel.value);
						noTest(sel.value);
						end();
						return;
					}
					end();
					out.textContent = MISSING[r && r.error] || ({ no_device: _('Not a physical port.'), busy: _('A test is already running.') })[r && r.error] || _('Could not start the test.');
					return;
				}
				var tries = 0;
				var poll = function() {
					callCableTestStatus().then(function(x) {
						learn(x);
						if (show(x)) end();
						else if (++tries > 30) { out.textContent = _('The test did not give a result.'); end(); }
						else setTimeout(poll, 3000);
					}).catch(function() {
						if (++tries > 30) { out.textContent = _('The test did not give a result.'); end(); }
						else setTimeout(poll, 3000);
					});
				};
				/* a port that cannot do it refuses at once */
				setTimeout(poll, 1000);
			}).catch(function(e) {
				end();
				out.textContent = _('Could not start the test.') + ' ' + e.message;
			});
		});
		ui.showModal(_('Cable test'), [
			E('p', _('The port measures its cable pair by pair and finds a cut or a short, and how far away it is. Only ports whose chip can do it, and only with the ethtool-full package.')),
			E('p', { 'class': 'ispt-warn-text' }, _('The link of the port goes down for a few seconds during the test (TV and Internet over it stop for that time). It is logged as the test, not as a fault.')),
			E('div', { 'style': 'display:flex;gap:.6em;align-items:center' }, [ E('label', {}, _('Port')), sel, start ]),
			out,
			E('div', { 'class': 'right', 'style': 'margin-top:.8em' }, E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Close')))
		]);
	},

	renderMaint: function(st) {
		var m = st.maint;
		if (!m || !m.active) return '';
		return E('div', { 'class': 'ispt-banner ispt-bg-maint', 'style': 'padding:.5em 1em' }, [
			E('span', { 'class': 'ispt-i tools', 'style': 'font-size:1.4em', 'aria-hidden': 'true' }),
			E('div', {}, [ E('strong', {}, _('Maintenance until %s').format(hhmm(m.until))), ' – ',
				_('not counted as faults, no notifications (for %s so far)').format(fmtDur(rnow() - m.since)) + (m.note ? ' · „' + m.note + '”' : '') ]),
			E('div', { 'class': 'meta' }, [
				E('button', { 'class': 'cbi-button', 'click': ui.createHandlerFn(this, function() {
					/* at most a day (the router refuses more): +30 near the limit did nothing */
					return this.sendMaint(Math.min(1440, Math.max(1, Math.round((m.until - rnow()) / 60)) + 30), m.note || '', '', _('Could not extend the maintenance.'));
				}) }, _('+30 min')), ' ',
				E('button', { 'class': 'cbi-button cbi-button-negative', 'click': ui.createHandlerFn(this, function() {
					return this.sendMaint(0, '', _('Maintenance ends within one interval.'), _('Could not end the maintenance.'));
				}) }, _('End now'))
			])
		]);
	},

	refreshNow: function() {
		var self = this;
		/* (one that fails: the next poll, 5 s later) */
		return Promise.all([ callStatus(), callEvents(200, '') ]).then(function(d) { self.last = [ d[0], d[1] ]; self.redraw(); }, function() {});
	},

	/* ---- clock: times are only worth something when it is synchronized */
	renderClock: function(st) {
		var n = st.ntp;
		if (!n || (n.state === 'synced' && !n.untrusted) || n.state === 'unknown') return '';
		var text = n.state === 'off' ? _('No NTP client is running on the router (System → System → Time synchronization). The times in the log and in the report cannot be trusted.')
			: n.untrusted ? _('The clock has not been confirmed by NTP since the router started (%s ago). Times logged until then are corrected automatically when NTP sets the clock.').format(fmtDur(n.uptime))
			: _('The clock is not synchronized (NTP reports no server). The times in the log may be wrong – check the Internet connection and System → System → Time synchronization.');
		return E('div', { 'class': 'ispt-banner ispt-bg-warn', 'style': 'padding:.5em 1em' }, [
			dot('warn'), E('div', {}, [ E('strong', {}, _('Clock not synchronized')), ' – ', text ])
		]);
	},

	/* ---- cards */
	renderWan: function(st) {
		var w = st.wan;
		var skip = apSkips(st, 'wan');
		if (!w)
			return this.disabledCard(_('Internet'), skip ? _('Not needed on an access point – the main router watches the Internet.') : null);

		var targets = w.targets || [];
		var rows = targets.map(function(t) {
			return E('tr', {}, [
				E('td', { 'class': 'lbl' }, [ dot(t.level), targetName(t.label, t.host),
					t.own ? E('small', { 'class': 'ispt-muted' }, ' – ' + _('this router\'s own address: does not test the line')) : '' ]),
				E('td', { 'class': 'n' + (t.loss ? ' bad' : (t.loss === 0 ? ' zero' : '')) }, (t.loss == null) ? '–' : num(t.loss) + ' %'),
				E('td', { 'class': 'n' }, fmtMs(t.rtt)),
				/* (a stable line's jitter is hundredths of a ms: 0.0 said "not measured";
				 * with one ping per reading there is none: null, shown as –) */
				E('td', { 'class': 'n' }, (t.jitter != null && t.jitter < 1) ? num(t.jitter, 2) + ' ms' : fmtMs(t.jitter))
			]);
		});

		/* the key numbers: the worst loss, the ping of the gateway (else of the
		 * first target), the traffic */
		var real = targets.filter(function(t) { return !t.own; });
		var gw = real.filter(function(t) { return t.label === 'gateway'; })[0] || real[0];
		/* a target is yellow for its loss or for its ping: each number is
		 * coloured by its own (1 % loss was yellow for another target's ping,
		 * a gateway's 4 ms red for its loss) */
		var why = {};
		(w.reasons || []).forEach(function(r) { if (r.t != null && r.why) why[r.t] = r.why; });
		var byLoss = function(t) { return t.loss > 0 && (why[t.label] == null || why[t.label] === 'loss'); };
		var worst = null, worstLvl = 'ok';
		real.forEach(function(t) {
			if (t.loss != null && (worst == null || t.loss > worst)) worst = t.loss;
			if (byLoss(t) && (t.level === 'fail' || (t.level === 'warn' && worstLvl !== 'fail'))) worstLvl = t.level;
		});
		var rx = rateParts(w.rx_kbps), tx = rateParts(w.tx_kbps);
		var kpis = E('div', { 'class': 'ispt-kpis' }, [
			kpi(_('Packet loss'), worst == null ? '–' : num(worst), worst == null ? '' : '%', worst ? worstLvl : 'ok', _('The highest loss of all targets')),
			kpi(_('Ping'), gw && gw.rtt != null ? num(gw.rtt, 1) : '–', gw && gw.rtt != null ? 'ms' : '', gw && !(gw.rtt != null && byLoss(gw)) ? lvl(gw.level) : 'ok', gw ? targetName(gw.label, gw.host) : ''),
			kpi(_('Download'), rx[0], rx[1]),
			kpi(_('Upload'), tx[0], tx[1])
		]);

		/* details, by topic */
		var conn = [];
		conn.push(E('span', { 'class': 'k' }, _('WAN device')), E('span', {}, w.device || '–'));
		if (w.source)
			conn.push(E('span', { 'class': 'k' }, _('Ping data')), E('span', { 'class': w.source.type ? '' : 'ispt-warn-text' },
				w.source.type === 'unixsock' ? _('collectd (live)')
				: w.source.type === 'rrd' ? _('collectd RRD files (delayed; enable the UnixSock plugin for live values)')
				: _('none')));
		/* a setup hint, not a fault: a box with the fix, by the ping table */
		var coarse = '';
		if (w.ping_coarse) {
			var every = fmtDur(w.ping_coarse.read_s || 30);
			coarse = note('warn', _('Ping only every %s – too rarely for reliable results').format(every),
				_('Loss can only show 0 or 100 %%, jitter is not measured, and one lost ping looks like an outage of %s.').format(every),
				[ _('How to fix:') + ' ', _('set the interval of the Ping plugin to 1 s in'), ' ',
					E('span', { 'class': 'ispt-path' }, _('Statistics → Setup → Network plugins → Ping')), '.' ]);
		}
		var head = [];
		if (w.session) {
			var ss = w.session;
			head.push(E('span', { 'class': 'k' }, _('Session')), E('span', { 'class': ss.up ? '' : 'ispt-warn-text' },
				ss.up ? _('%s, up for %s').format((ss.proto || '').toUpperCase() || 'WAN', fmtDur(ss.uptime)) : _('DOWN')));
			head.push(E('span', { 'class': 'k' }, _('Address')), E('span', {}, (ss.ip || '–') +
				(ss.reconnects ? ' · ' + _('%d reconnects since start').format(ss.reconnects) : '')));
		}
		var v6kv = [], dnskv = [], linekv = [];
		if (w.v6) {
			var v6 = w.v6;
			if (!v6.found)
				v6kv.push(kk(_('State')), E('span', { 'class': 'ispt-muted' }, _('no DHCPv6 interface (wan6)')));
			else if (!v6.up)
				v6kv.push(kk(_('State')), E('span', { 'class': v6.pd_seen ? 'ispt-warn-text' : '' }, _('%s down').format(v6.iface)));
			else {
				v6kv.push(kk(_('Prefix')), v6.prefixes && v6.prefixes.length ? E('span', {}, v6.prefixes.join(', '))
					: E('span', { 'class': v6.pd_seen ? 'ispt-warn-text' : 'ispt-muted' }, v6.pd_seen ? _('prefix lost') : _('no prefix from the ISP')));
				v6kv.push(kk(_('Default route')), v6.route ? E('span', {}, _('RA OK'))
					: E('span', { 'class': v6.route_seen ? 'ispt-warn-text' : 'ispt-muted' }, _('no default route')));
			}
			if (v6.targets)
				v6kv.push(kk(_('Ping')), E('span', { 'class': v6.down ? 'ispt-warn-text' : '' }, _('%d of %d answer').format(v6.targets_ok, v6.targets)));
			else if (v6.found && v6.up)
				v6kv.push(kk(_('Ping')), E('span', { 'class': 'ispt-muted', 'title': _('Add an IPv6 host (e.g. 2606:4700:4700::1111) to the collectd Ping plugin') }, _('no IPv6 ping target')));
		}
		if (w.dns) {
			var dn = w.dns, dl = dn.last || {}, dsub = [];
			if (dn.err)
				dnskv.push(kk(_('Statistics'), _('DNS of the router, from dnsmasq\'s own statistics')), E('span', { 'class': 'ispt-muted' }, _('no statistics from dnsmasq (ubus)')));
			else {
				dnskv.push(kk(_('Queries'), _('DNS of the router, from dnsmasq\'s own statistics')), vv(_('%s queries/min').format(num(dl.q || 0)),
					[ dl.q ? _('%d%% from the cache').format(Math.round(dl.local * 100 / dl.q)) : '' ]));
				if (dn.unans)
					dnskv.push(kk(_('Unanswered')), E('span', { 'class': dn.bad ? 'ispt-warn-text' : '' }, _('%d%% unanswered').format(dl.pct || 0)));
			}
			(dn.servers || []).forEach(function(x) {
				var d = x.d || {}, bits = [];
				if (x.lat != null) bits.push(num(x.lat) + ' ms');
				if (d.sent) bits.push(_('%d%% bad').format(Math.round((d.bad || 0) * 100 / d.sent)));
				dnskv.push(kk(_('Server %s').format(x.server)), E('span', { 'class': x.bad ? 'ispt-warn-text' : '',
					'title': _('Since the previous statistics: %d sent, %d retried, %d failed').format(d.sent || 0, d.retried || 0, d.failed || 0) }, bits.join(' · ') || '–'));
			});
			/* only the WAN's servers are judged (entered there, else the ISP's) */
			if (dn.only && (dn.dump !== 0 || !dn.only.length) && !dn.logqueries && !dn.err && !(dn.servers || []).length)
				dsub.push(dn.only.length
					? _('WAN servers %s: no statistics yet').format(dn.only.join(', '))
					: _('the WAN has no DNS servers (none entered, none from the ISP)'));
			else if (dn.only && dn.servers && dn.servers.length)
				dsub.push(dn.only_src === 'wan' ? _('servers entered on the WAN') : _('servers from the ISP'));
			if (dn.logqueries && !dn.err)
				dsub.push(E('span', { 'title': _('dnsmasq logs every query, so it is not asked for its per-server statistics (it would also write its whole cache to the log).') },
					_('no per-server statistics')));
			/* never asked for (the system log is not read, or dns.dump 0): "no
			 * statistics yet" waited for what does not come */
			else if (dn.dump === 0 && !dn.err && dn.only && dn.only.length && !(dn.servers || []).length)
				dsub.push(_('no per-server statistics'));
			if (dsub.length)
				dnskv.push(kk(_('Servers')), E('span', { 'class': 'ispt-muted' }, dsub.reduce(function(a, x, i) {
					/* (one flat list: LuCI's E() prints a nested one as text) */
					return a.concat(i ? [ ' · ' ] : [], [ x ]);
				}, [])));
		}
		if (w.bloat) {
			var b = w.bloat;
			linekv.push(E('span', { 'class': 'k' }, _('Line speed')), E('span', {},
				lineSpeed(b)));
			linekv.push(E('span', { 'class': 'k', 'title': _('Ping of the gateway at low load and with the link full, from collectd and the WAN traffic of the same interval') }, _('Ping idle / full link')),
				E('span', { 'class': b.active ? 'ispt-warn-text' : '' }, bloatText(b)));
		}

		if (w.sfp) {
			var sp = w.sfp, sv = [];
			if (!sp.ok)
				sv.push(E('span', { 'class': 'ispt-warn-text' }, sp.ethtool ? (sp.err ? _('no answer from the module on %s (%s)').format(sp.dev || '?', sp.err) : _('no module on %s').format(sp.dev || '?')) : _('install ethtool')));
			else {
				var bad = sp.los || sp.drop;
				sv.push(E('span', { 'class': bad ? 'ispt-warn-text' : '', 'title': _('Received power; usually %s dBm, a fall of %s dB counts as a fault').format(dnum(sp.base), dnum(sp.drop_db)) },
					sp.rx != null ? 'RX ' + num(+sp.rx, 1) + ' dBm' : _('RX no light')));
				if (sp.tx != null) sv.push(' · TX ' + num(+sp.tx, 1) + ' dBm');
				if (sp.temp != null) sv.push(' · ' + num(+sp.temp) + ' °C');
				if (sp.alarm) sv.push(E('span', { 'class': 'ispt-warn-text' }, ' · ' + (sp.flags || []).join(', ')));
			}
			linekv.push(E('span', { 'class': 'k', 'title': _('From the SFP module itself (ethtool -m %s)').format(sp.dev || '') }, _('Optical signal')), E('span', {}, sv));
		}

		return E('div', { 'class': 'ispt-card ispt-l l-' + lvl(w.level) }, [
			E('h3', {}, [ _('Internet'), chip(w.level) ]),
			skip ? E('div', { 'class': 'ispt-muted' }, _('This router is an access point: the main router watches the Internet, so this card can be switched off in Settings → Internet (WAN).')) : '',
			this.reasons(w.reasons, w.level),
			kpis,
			tscroll(E('table', { 'class': 'ispt-mini' }, [
				E('tr', {}, [ E('th', {}, _('Target')), E('th', { 'class': 'n' }, _('Loss')), E('th', { 'class': 'n' }, _('Ping')),
					E('th', { 'class': 'n', 'title': _('Standard deviation of the ping time (collectd)') }, _('Jitter')) ])
			].concat(rows.length ? rows : [ E('tr', {}, E('td', { colspan: 4, 'class': 'ispt-muted' }, _('Waiting for ping results…'))) ]))),
			coarse,
			this.details('wan', head, [
				[ _('Connection'), conn ], [ 'IPv6', v6kv ], [ 'DNS', dnskv ], [ _('Line'), linekv ]
			])
		]);
	},

	renderIptv: function(st) {
		var t = st.iptv;
		if (!t)
			return this.disabledCard(_('IPTV'), _('Set the IPTV VLAN (or device) in Settings.'));

		var stateText = {
			playing: _('Stream running'),
			stalled: _('STREAM STOPPED'),
			idle: _('No stream (decoder off?)')
		}[t.state] || t.state;

		var v = t.vlan, where;
		if (v) {
			var home = (v.ports || []).filter(function(p) { return p !== v.upstream; }).sort();
			where = [ kk(_('VLAN')), E('span', {}, String(v.id)), kk(_('Bridge')), E('span', {}, v.bridge || '?') ];
			if (v.upstream)
				where.push(kk(_('Port towards the ISP')), E('span', {}, portTag(v.upstream)));
			where.push(kk(_('Ports in the home')), E('span', { 'class': 'ispt-tags' }, home.length ? home.map(portTag) : '–'));
		}
		else
			where = [ kk(_('Device')), E('span', {}, '%s (%s)'.format(t.device, t.direction === 'tx' ? _('outgoing') : _('incoming'))) ];

		/* (it was so already when the monitor (re)started: for at least that
		 * long, as for the links under Ports) */
		var stateFor = stateText + ' · ' + _('for %s').format((t.since <= st.started + (st.interval || 10) ? '≥ ' : '') + fmtDur(rnow() - t.since));
		/* the key numbers: state, bitrate now and usually, packets */
		/* (a new channel that did not start after a channel change is yellow on the
		 * card, not a stop of the ISP: red here beside it) */
		var stLvl = t.state === 'stalled' ? (t.level === 'warn' ? 'warn' : 'fail') : t.state === 'playing' ? 'ok' : 'unknown';
		var now = rateParts(t.kbps), avg = rateParts(t.avg || null);
		var kpis = E('div', { 'class': 'ispt-kpis' }, [
			kpi(_('Stream'), { playing: _('running'), stalled: _('STOPPED'), idle: _('none') }[t.state] || t.state || '–', '', stLvl,
				stateFor),
			/* (no stream: what trickles on in standby is not a channel gone low) */
			kpi(_('Bitrate'), now[0], now[1], t.state !== 'idle' && t.kbps && t.avg && t.kbps < t.avg / 2 ? 'warn' : 'ok'),
			kpi(_('Usual'), avg[0], avg[1]),
			kpi(_('Packets/s'), t.pps != null ? num(t.pps) : '–', '')
		]);

		var head = [
			E('span', { 'class': 'k' }, _('State')), E('span', { 'class': t.state === 'stalled' ? 'ispt-warn-text' : '' }, stateFor)
		];
		var kv = [], igmp = [], qry = [];

		var wv = watching(t);
		if (wv)
			head.push(E('span', { 'class': 'k' }, _('Watching')), E('span', {}, wv));

		/* decoders found in the bridge MAC table of the IPTV VLAN: one row each */
		var decBad = false;
		var decRows = (t.decoders || []).map(function(x) {
			var on = x.present && !x.off;
			if (!on && !x.off) decBad = true;
			if (on && x.quiet) decBad = true;
			var state = on
				? vv(_('since %s').format(fmtWhen(x.since)), [ fmtDur(rnow() - x.since) ].concat(x.quiet ? [ E('span', { 'class': 'ispt-warn-text' }, _('silent for %s').format(fmtDur(rnow() - x.active))) ] : []))
				: E('span', { 'class': x.off ? 'ispt-muted' : 'ispt-warn-text' },
					/* with the day when it is not today (off since last night showed only "22:15") */
					x.off ? _('off / unplugged since %s').format(fmtWhen(x.since)) : _('not visible for %s').format(fmtDur(rnow() - x.since)));
			/* its own IGMP reports (isp-tester-tsmon): told apart from another decoder on the same port */
			var g = x.groups || [];
			var chans = g.length ? vv(chTags(t, g), x.igmp ? [] : [ _('all channels on its port') ]) : E('span', { 'class': 'ispt-muted' }, '–');
			return [
				E('span', { 'style': 'white-space:nowrap' }, [ dot(on ? (x.quiet ? 'warn' : 'ok') : (x.off ? 'unknown' : 'fail')), E('span', { 'class': x.label ? '' : 'mac' }, x.label || x.mac) ]),
				portTag(x.port), state, chans
			];
		});
		var decs = decRows.length ? { node: dtab([ _('Decoder'), _('Port'), _('Visible'), _('Channels it asks for') ], decRows), alert: decBad } : null;

		/* the decoders' DHCP lease from the operator */
		var dhcpBad = false;
		var dhcpRows = (t.dhcp || []).map(function(x) {
			var bad = [];
			if (x.changes) bad.push(_('IP changed %d×').format(x.changes));
			if (x.naks) bad.push(_('refused %d×').format(x.naks));
			if (x.expired) bad.push(_('lease expired'));
			if (bad.length) dhcpBad = true;
			return [
				E('span', { 'class': x.label ? '' : 'mac', 'title': _('Seen from the operator\'s DHCP replies (%s)').format(x.via === 'dnsmasq' ? 'dnsmasq' : _('in the IPTV VLAN')) }, x.label || x.mac),
				x.ip || '–',
				vv(x.lease ? fmtDur(x.lease) : '–', [ x.last_ack ? _('renewed %s ago').format(fmtDur(rnow() - x.last_ack)) : '', _('%d renewals').format(x.renew) ]),
				bad.length ? E('span', { 'class': 'ispt-warn-text' }, bad.join(', ')) : E('span', { 'class': 'ispt-muted' }, _('none'))
			];
		});
		var dhcp = dhcpRows.length ? { node: dtab([ _('Decoder'), _('IP address'), _('Lease'), _('Problems') ], dhcpRows), alert: dhcpBad } : null;

		if (t.quality) {
			var q = t.quality, qe = {
				no_helper: _('needs the isp-tester-tsmon package'),
				no_target: _('no interface to listen on'),
				helper_failed: _('the measuring helper stopped, restarting'),
				helper_stalled: _('the measuring helper does not respond')
			}[q.error], qv;

			if (qe)
				qv = [ dot('warn'), ' ', qe ];
			else if (!q.last)
				qv = _('starting…');
			else if (!q.last.groups || !q.last.groups.length)
				qv = _('no stream right now');
			else
				qv = q.last.groups.map(function(g) {
					var bad = g.cc + g.tei;
					return E('div', {}, [ dot(g.lvl === 'err' ? 'fail' : g.lvl), chTag(t, g.grp), ' ',
						vv(bad ? _('%d lost-packet gaps (~%d packets) in the last minute').format(bad, g.lost) : _('no errors in the last minute'), [
							g.gap >= 100 ? _('longest pause %d ms').format(g.gap) : '',
							g.total ? _('%d since the channel started').format(g.total) : '',
							qualityChips(g) ]) ]);
				});

			head.push(E('span', { 'class': 'k' }, _('Picture quality')), E('span', {}, qv));
			if (q.running && q.since && !qe)
				kv.push(kk(_('Measuring')), vv(_('continuously, every packet'), [ sinceText(q.since) ]));
			if (q.drop_ts && rnow() - q.drop_ts < 600)
				kv.push(E('span', { 'class': 'k' }, _('Not counted')),
					E('span', {}, [ dot('warn'), ' ', _('%d packets the router was too busy to count (last %s ago) – errors at that time are not logged').format(q.dropped, fmtDur(rnow() - q.drop_ts)) ]));
			if (t.out)
				kv.push(kk(_('Sent to the decoders'), _('After a freeze the stream is also counted where it goes out to a decoder: as the router hands it over, not as it leaves on the cable.')),
					E('span', {}, t.out.map(function(o) { return o.port + ': ' + outText(o); }).join(' · ')));
			if (t.zap && t.zap.n)
				kv.push(kk(_('Channel change time'), _('From a decoder asking for a channel (IGMP join) to its first packet from the ISP, and to the first PMT (the picture can start then): median and 95th percentile of the channel changes since the monitor started.')),
					vv(_('%s to the first packet, %s to the picture').format(msPair(t.zap.med, t.zap.p95), t.zap.pmt_n ? msPair(t.zap.pmt_med, t.zap.pmt_p95) : '–'),
						[ _('%d channel changes').format(t.zap.n) ]));
			if (q.zap_skip)
				kv.push(E('span', { 'class': 'k' }, _('Channel changes')),
					E('span', {}, _('%d errors right after a channel change not counted (zapping away and back restarts the stream at the operator)').format(q.zap_skip)));
		}

		if (t.bridge) {
			igmp.push(kk(_('IGMP snooping')), vv(t.bridge.snooping == null ? '–' : (t.bridge.snooping === '1' ? _('on') : _('off')),
				[ t.bridge.per_vlan && t.vlan ? _('%s, VLAN %d').format(t.bridge.name, t.vlan.id) : t.bridge.name ]));
			igmp.push(E('span', { 'class': 'k', 'title': _('Whether this router\'s own querier is switched on. It asks only while no other querier (the ISP) is elected.') }, _('Router\'s querier')),
				E('span', {}, t.bridge.querier == null ? '–' : (t.bridge.querier === '1' ? _('on') : _('off'))));
		}
		var qr = t.querier;
		if (qr && qr.who && qr.who !== 'off') {
			var qwho, qlvl = 'ok', qaddr = qr.addr;
			switch (qr.who) {
			case 'isp':    qwho = _('the ISP'); break;
			case 'other':  qwho = _('another device'); qaddr = qaddr || '?'; qlvl = 'warn'; break;
			case 'router': qwho = _('this router'); qaddr = null; break;
			case 'wire':   qwho = _('an unelected querier'); qaddr = qaddr || '0.0.0.0'; break;
			default:       qwho = _('nobody – the channels will expire'); qaddr = null; qlvl = 'fail';
			}
			if ((qr.reasons || []).some(function(r) { return r.c === 'querier_block_fail'; })) qlvl = 'warn';
			igmp.push(kk(_('Asks now'), _('Who sends the IGMP queries on the IPTV VLAN right now, as elected by the bridge. Every change is in the timeline.')),
				vv([ dot(qlvl), qwho ], [ qaddr ? (qr.port ? _('%s on %s').format(qaddr, qr.port) : qaddr) : '', qr.since ? _('since %s').format(fmtWhen(qr.since)) : '' ],
					qlvl === 'ok' ? '' : 'ispt-warn-text'));
		}
		/* also when nobody is known to ask, or snooping is off: exactly what a
		 * script that did not work leaves behind - the line with "the bridge
		 * differs" was hidden then */
		if (qr && qr.mode && qr.mode !== 'unmanaged') {
			var modeTxt = { off: _('the ISP alone'), backup: _('the ISP, the router as a backup'), router: _('only the router') }[qr.mode] || qr.mode;
			var bad = (qr.diff && qr.diff.length) || (qr.script && qr.script.err);
			var msub = [];
			if (qr.diff && qr.diff.length) msub.push(E('span', { 'class': 'ispt-warn-text' }, _('the bridge differs (%s)').format(qr.diff.join(', '))));
			if (qr.test && qr.test.length) msub.push(_('a test is running, changed for now: %s').format(qr.test.join(', ')));
			if (qr.nft && qr.nft.ok) msub.push(_('ISP queries blocked: %d').format(qr.nft.drops || 0) +
				(qr.nft.last ? ' (' + _('last %s ago').format(fmtDur(rnow() - qr.nft.last)) + ')' : ''));
			if (qr.nft && qr.nft.out_ok && qr.nft.out != null) msub.push(_('own queries kept from the ISP: %d').format(qr.nft.out));
			igmp.push(kk(_('Querier setup'), _('Settings → IPTV → IGMP querier, kept in the system script /etc/hotplug.d/iface/99-iptv-querier.')),
				vv([ dot(bad ? 'warn' : 'ok'), modeTxt ], msub));
		}

		if (t.igmpq) {
			var iq = t.igmpq, qtip = _('General IGMP queries sent by the operator on the IPTV VLAN, seen by the router. Without them the memberships time out.');
			if (iq.gen > 0) {
				/* (the router asks the decoders itself: the ISP's silence, or its
				 * queries dropped on purpose, lets nothing expire) */
				var silent = iq.silent && !iq.router;
				qry.push(kk(_('Last query'), qtip), vv([ dot(silent ? 'fail' : 'ok'), _('%s ago').format(fmtDur(iq.age)) ],
					silent ? [ _('SILENT, memberships can expire') ] : iq.silent ? [ _('the router asks the decoders itself, the channels are not affected') ] : [],
					silent ? 'ispt-warn-text' : ''));
				qry.push(kk(_('Interval')), E('span', {}, _('every ~%s').format(fmtDur(iq.expected))));
				if (iq.src)
					qry.push(kk(_('Sent by')), E('span', {}, iq.src + (iq.ver ? ' · IGMPv' + iq.ver : '')));
			}
			else
				qry.push(kk(_('Last query'), qtip), vv([ dot(iq.never ? 'warn' : 'ok'), iq.never ? _('none seen in %s').format(fmtDur(iq.seen_for)) : _('waiting for the first query') ],
					[], iq.never ? 'ispt-warn-text' : ''));
			/* did a report for every playing channel go back to the ISP in time */
			var a = iq.ans;
			var blind = ansBlindText(iq.ans_blind);
			if (blind)
				qry.push(kk(_('Answers to the ISP')), E('span', { 'class': 'ispt-muted' }, blind));
			else if (a && iq.ans_judged && (a.ok + a.late + a.miss) > 0)
				qry.push(kk(_('Answers to the ISP'), _('For every general query of the operator: did a report for each channel playing at that moment go out to the ISP within the query\'s response time? The router does not answer itself – it passes the query to the decoders and their reports back. Without answers the ISP stops the channel.')),
					vv([ dot(a.miss ? 'warn' : 'ok'), E('span', { 'class': 'ispt-stats' }, [
						E('span', { 'class': 'ispt-stat' }, [ _('in time'), E('b', {}, num(a.ok)) ]),
						E('span', { 'class': 'ispt-stat' + (a.late ? ' bad' : '') }, [ _('late'), E('b', {}, num(a.late)) ]),
						E('span', { 'class': 'ispt-stat' + (a.miss ? ' bad ispt-warn-text' : '') }, [ _('none'), E('b', {}, num(a.miss)) ]) ]) ],
					[ a.lat_ms != null && (a.ok + a.late) ? _('last after %s, longest %s').format(num(a.lat_ms / 1000, 1) + ' s', num(a.lat_max_ms / 1000, 1) + ' s') : '',
						a.pend ? _('%d being checked: did the channel stop').format(a.pend) : '' ]));
		}
		/* Settings -> IPTV -> Always feed TV to these ports: what each port really has */
		var tv = t.tvport;
		if (tv && ((tv.ports || []).length || tv.err)) {
			var tvBad = (tv.diff || []).length || tv.err;
			igmp.push(kk(_('TV always fed to'), _('Ports set as permanent multicast router ports of the IPTV VLAN (Settings → IPTV → Always feed TV to these ports): they get every channel watched at home. Read from the bridge once a minute.')),
				vv([ dot(tvBad ? 'warn' : 'ok'), (tv.ports || []).map(function(x) {
					return x.have === x.want ? x.port : x.have == null ? _('%s (cannot be read)').format(x.port) : _('%s (has %d, not %d)').format(x.port, x.have, x.want);
				}).join(', ') || '–' ], [ tv.err ? E('span', { 'class': 'ispt-warn-text' }, _('not in effect – see Settings')) : '' ]));
		}
		if (t.bridge && t.bridge.membership_interval)
			igmp.push(kk(_('Membership timeout'), _('Settings of this router\'s bridge, not what the operator sends.')), E('span', {}, _('%d s').format(t.bridge.membership_interval)),
				kk(_('Query interval'), _('Settings of this router\'s bridge, not what the operator sends.')), E('span', {}, t.bridge.query_interval ? _('%d s').format(t.bridge.query_interval) : '–'));
		/* channels on the bridge: one row per port */
		var mdb = null;
		if (t.bridge && t.bridge.mdb)
			mdb = { node: t.bridge.mdb.length
				? dtab([ _('Port'), _('Channels') ], groupsByPort(t.bridge.mdb).map(function(r) { return [ portTag(r[0]), chTags(t, r[1]) ]; }))
				: E('div', { 'class': 'ispt-muted' }, _('none')) };
		if (t.igmp) {
			var ig = t.igmp;
			if (!v || ig.proxy_seen) igmp.push(E('span', { 'class': 'k' }, _('Multicast proxy')), E('span', {},
				ig.proxy_running ? [ dot('ok'), ig.proxy ] : ig.proxy_seen ? [ dot('fail'), _('%s not running').format(ig.proxy) ] : _('none found')));
			if (ig.dev && !v)
				igmp.push(E('span', { 'class': 'k' }, _('Channels joined (%s)').format(ig.dev)), E('span', { 'class': 'ispt-groups' },
					!ig.found ? _('device not in IGMP table') :
					(ig.groups && ig.groups.length ? ig.groups.map(function(g) { return chLabel(t, g); }).join(', ') : _('none')) + (ig.version ? ' · IGMP' + ig.version.replace('V', 'v') : '') +
					(ig.last_change ? ' · ' + _('changed %s ago').format(fmtDur(rnow() - ig.last_change)) : '')));
		}

		return E('div', { 'class': 'ispt-card ispt-l l-' + lvl(t.level) }, [
			E('h3', {}, [ _('IPTV'), chip(t.level) ]),
			this.reasons(t.reasons, t.level),
			kpis,
			this.details('iptv', head, [
				[ _('Where it is measured'), where ], [ _('Picture quality'), kv ], [ _('Decoders'), decs ], [ _('DHCP of the decoders'), dhcp ],
				[ _('IGMP snooping and querier'), igmp ], [ _('IGMP queries from the ISP'), qry ], [ _('Channels on the bridge'), mdb ]
			])
		]);
	},

	renderPorts: function(st) {
		var p = st.ports;
		if (!p || !p.list || !p.list.length)
			return this.disabledCard(_('Ports'), _('Add ports to watch in Settings.'));

		/* null = the port has no such counter ("no data"), not 0 */
		var sum2 = function(a, b) { return (a == null && b == null) ? null : (a || 0) + (b || 0); };
		var up = 0, errs = 0, drops = 0, flaps = 0, noErr = 0, noDrop = 0, noFlap = 0;
		var vals = p.list.map(function(x) {
			var tot = x.totals || {};
			var v = { err: sum2(tot.rx_errors, tot.tx_errors), drop: sum2(tot.rx_dropped, tot.tx_dropped),
				use: x.use && (x.use.avg != null || x.use.peak != null) ? 1 : null,
				pause: sum2(tot.pause_rx, tot.pause_tx), flaps: tot.carrier_changes != null ? tot.carrier_changes : null };
			if (x.up) up++;
			if (v.err == null) noErr++;
			if (v.drop == null) noDrop++;
			if (v.flaps == null) noFlap++;
			errs += v.err || 0; drops += v.drop || 0; flaps += v.flaps || 0;
			return v;
		});

		/* the count columns: a short header, what it is in full in its title */
		var COLS = {
			err:   { h: _('Err'), full: _('Errors'), title: _('Total errors since boot'), cell: function(v) { return numCell(v.err, true); } },
			drop:  { h: _('Drop'), full: _('Dropped'), title: _('Total dropped packets since boot'), cell: function(v) { return numCell(v.drop, false); } },
			use:   { h: _('Use'), full: _('Use of the link'), title: _('How full the link is: average of the last interval in % of the link speed; the busiest second in brackets where it is measured (links of 100 Mbit/s or slower whose kernel counters see all traffic)'),
				cell: function(v, x) { return useCell(x.use, x.speed); } },
			pause: { h: _('Pause'), full: _('Pause frames'), title: _('Pause frames received and sent since boot (flow control); – = the port has no such counter'), cell: function(v) { return numCell(v.pause, false); } },
			flaps: { h: _('Flaps'), full: _('Link flaps'), title: _('Link state changes since the router\'s start ended (the ports negotiating while it starts are not counted)'),
				cell: function(v, x) {
					var c = numCell(v.flaps, false), b = (x.totals || {}).boot_flaps;
					if (b) c.setAttribute('title', _('%d more while the router was starting (not counted)').format(b));
					return c;
				} }
		};
		var fold = foldCols([ 'err', 'drop', 'pause', 'flaps' ], vals);
		var useNo = vals.every(function(v) { return v.use == null; });
		var cols = [ 'err', 'drop' ].filter(function(k) { return fold.show.indexOf(k) >= 0; })
			.concat(useNo ? [] : [ 'use' ])
			.concat([ 'pause', 'flaps' ].filter(function(k) { return fold.show.indexOf(k) >= 0; }));
		var name = function(n) { return COLS[n.k].full; };
		var zero = fold.notes.filter(function(n) { return n.zero; }).map(name);
		var nodata = fold.notes.filter(function(n) { return !n.zero; }).map(name).concat(useNo ? [ COLS.use.full ] : []);
		var notes = [];
		if (zero.length) notes.push(_('0 on all ports: %s').format(zero.join(', ')));
		if (nodata.length) notes.push(_('No data from any port: %s').format(nodata.join(', ')));
		/* link changes while the router started: the ports negotiating, not faults */
		var bootF = p.list.filter(function(x) { return x.totals && x.totals.boot_flaps; }).map(function(x) {
			return _('%s %d×').format(x.label || x.dev, x.totals.boot_flaps);
		});
		if (p.su) notes.push(_('The router is starting: link changes now are not counted as flaps.'));
		else if (bootF.length) notes.push(_('Link changes while the router started, not counted: %s').format(bootF.join(', ')));

		/* a link that was up already when the monitor (re)started, settings saved
		 * for one: up for at least that long - it read "10 s" for a link of days */
		var upFor = function(x, f) { return (x.since <= st.started + (st.interval || 10) ? '≥ ' : '') + f(rnow() - x.since); };
		var rows = p.list.map(function(x, i) {
			var link = x.unused ? E('span', { 'class': 'ispt-muted', 'title': _('No link and no traffic since the router started: not counted until something is plugged in.') }, _('not used'))
				: !x.present ? E('span', { 'class': 'ispt-warn-text' }, _('missing'))
				: x.up ? fmtSpeed(x.speed) + duplexNote(x.duplex)
				: E('span', { 'class': x.level === 'fail' ? 'ispt-warn-text' : 'ispt-muted' }, _('down'));
			if (x.nodata && x.up)
				link = E('span', {}, [ link, ' ', E('span', { 'class': 'ispt-muted', 'title': _('The switch chip forwards this port\'s traffic by itself, so the router\'s counters do not see it: the bitrate cannot be measured.') }, _('bitrate: no data')) ]);
			var cn = countersNote(x.counters);
			if (cn) link = E('span', {}, [ link, ' ', cn ]);
			return E('tr', { 'title': (x.reasons || []).map(reasonText).concat(countersTitle(x.counters)).join('\n') }, [
				E('td', { 'class': 'lbl' }, [ dot(x.level), x.label && x.label !== x.dev ? E('span', {}, [ x.label, ' ', E('span', { 'class': 'ispt-muted' }, x.dev) ]) : x.dev ]),
				E('td', { 'class': 'n', 'style': 'text-align:left' }, link),
				E('td', { 'class': 'n', 'title': x.up ? upFor(x, fmtDur) : null }, x.up ? upFor(x, fmtDurShort) : '–')
			].concat(cols.map(function(k) { return COLS[k].cell(vals[i], x); })));
		});

		var reasons = [];
		p.list.forEach(function(x) { (x.reasons || []).forEach(function(r) { reasons.push(r); }); });

		var n = p.list.length, unusedN = p.list.filter(function(x) { return x.unused; }).length;
		var kpis = E('div', { 'class': 'ispt-kpis' }, [
			kpi(_('Links up'), num(up) + ' / ' + num(n - unusedN), '', up < n - unusedN ? lvl(p.level) : 'ok'),
			kpi(_('Errors'), noErr === n ? '–' : num(errs), '', errs ? 'warn' : 'ok', _('Total errors since boot')),
			/* (no port has the counter: no data, not "0") */
			kpi(_('Dropped'), noDrop === n ? '–' : num(drops), '', 'ok', _('Total dropped packets since boot')),
			kpi(_('Link flaps'), noFlap === n ? '–' : num(flaps), '', 'ok', _('Link state changes since the router\'s start ended (the ports negotiating while it starts are not counted)'))
		]);

		return E('div', { 'class': 'ispt-card ispt-l l-' + lvl(p.level) }, [
			E('h3', {}, [ _('Ports'), chip(p.level) ]),
			this.reasons(reasons, p.level),
			kpis,
			tscroll(E('table', { 'class': 'ispt-mini' }, [
				E('tr', {}, [ E('th', {}, _('Port')), E('th', {}, _('Link')),
					E('th', { 'class': 'n', 'title': _('How long the link has been up') }, _('Up for')) ].concat(cols.map(function(k) {
					return E('th', { 'class': 'n', 'title': COLS[k].full + ': ' + COLS[k].title }, COLS[k].h);
				})))
			].concat(rows))),
			E([], notes.map(function(t) { return E('div', { 'class': 'ispt-muted ispt-tnote' }, t); })),
			E('div', { 'class': 'ispt-pfoot' }, [
				E('span', { 'class': 'ispt-muted' }, p.boot != null
					? _('Counters since the router started, %s ago.').format(fmtDur(rnow() - p.boot))
					: _('Counters since the router started.')),
				E('button', { 'class': 'cbi-button', 'type': 'button', 'click': L.bind(function(ev) { ev.preventDefault(); this.cableTestDialog(st); }, this) }, _('Cable test…'))
			])
		]);
	},

	renderPeers: function(st) {
		var pl = (st.peers && st.peers.list) || [];
		return pl.map(function(p) {
			var hb = p.hb || {}, kv = [];
			kv.push(E('span', { 'class': 'k' }, _('Reports')), E('span', { 'class': p.online ? '' : 'ispt-warn-text' },
				p.online ? _('%s ago from %s').format(fmtDur(rnow() - p.seen), p.addr || '?')
					: _('nothing for %s (last from %s)').format(fmtDur(rnow() - p.seen), p.addr || '?')));
			if (p.online && hb.up)
				kv.push(E('span', { 'class': 'k' }, _('Monitoring for')), E('span', {},
					/* (its start is of its own clock, p.off behind this one's) */
					fmtDur(rnow() - hb.up - (p.off || 0))));
			if (p.off)
				kv.push(E('span', { 'class': 'k' }, _('Clock')), E('span', { 'class': 'ispt-warn-text' },
					_('off by %d s – its events are moved to this router\'s time').format(p.off)));
			if (hb.iptv)
				kv.push(E('span', { 'class': 'k' }, _('IPTV')), E('span', {}, [ dot(hb.iptv.lvl),
					({ playing: _('Stream running'), stalled: _('STREAM STOPPED'), idle: _('No stream (decoder off?)') }[hb.iptv.state] || hb.iptv.state) +
					(hb.iptv.kbps ? ' · ' + fmtRate(hb.iptv.kbps) : '') ]));
			((hb.iptv && hb.iptv.dec) || []).forEach(function(x) {
				kv.push(E('span', { 'class': 'k' }, _('Decoder %s').format(x.label)), E('span', {}, [ dot(x.off ? 'unknown' : x.up ? 'ok' : 'fail'),
					/* switched off (standby): grey, as on its own router - it was a red "not visible" */
					x.off ? _('switched off (%s)').format(x.port) : x.up ? _('on %s').format(x.port) : _('not visible (%s)').format(x.port) ]));
			});
			(hb.ports || []).forEach(function(x) {
				kv.push(E('span', { 'class': 'k' }, x.label && x.label !== x.dev ? '%s (%s)'.format(x.label, x.dev) : x.dev),
					E('span', {}, [ dot(x.lvl), x.up ? fmtSpeed(x.speed) : _('down') ]));
			});
			return E('div', { 'class': 'ispt-card ispt-l l-' + lvl(p.level) }, [
				E('h3', {}, [ _('Router %s').format(p.name), chip(p.level) ]),
				E('div', { 'class': 'ispt-kv' }, kv),
				E('div', { 'class': 'ispt-muted', 'style': 'font-size:max(12px,.85em);margin-top:.4em' },
					_('Its events are on the timeline below, marked with its name.'))
			]);
		});
	},

	disabledCard: function(title, hint) {
		return E('div', { 'class': 'ispt-card ispt-l l-unknown' }, [
			E('h3', {}, [ title, chip('unknown') ]),
			E('div', { 'class': 'ispt-muted' }, hint || _('Disabled in Settings.'))
		]);
	},

	/* in the colour of the card: a warning in a red box read as a fault */
	reasons: function(list, level) {
		if (!list || !list.length) return '';
		return E('ul', { 'class': 'ispt-reasons ' + lvl(level) }, list.map(function(r) {
			return E('li', {}, [ E('span', { 'class': 'ispt-i ' + (r.c === 'querier_test' ? 'info' : 'warn'), 'aria-hidden': 'true' }), reasonText(r) ]);
		}));
	},

	/* the rows of a card: 'head' always shown, the sections folded under
	 * "More details" - except rows that show a problem, which stay visible.
	 * The folded state is kept over the 5 s refresh. */
	details: function(key, head, sections) {
		var self = this, shown = head.slice(), more = [];
		this.opened = this.opened || {};

		var blocks = [];
		sections.forEach(function(sec) {
			var kv = sec[1], rest = [];
			if (!kv) return;
			/* a block (a table): kept open when it shows a problem */
			if (!Array.isArray(kv)) {
				(kv.alert ? blocks : more).push(E('div', { 'class': 'ispt-sec' }, sec[0]), kv.node);
				return;
			}
			for (var i = 0; i + 1 < kv.length; i += 2) {
				if (isAlert(kv[i + 1])) shown.push(kv[i], kv[i + 1]);
				else rest.push(kv[i], kv[i + 1]);
			}
			if (rest.length) more.push(E('div', { 'class': 'ispt-sec' }, sec[0]), E('div', { 'class': 'ispt-kv' }, rest));
		});

		return E([], [
			shown.length ? E('div', { 'class': 'ispt-kv', 'style': 'margin-top:.6em' }, shown) : '',
			E([], blocks),
			more.length ? E('details', {
				'class': 'ispt-more',
				'open': this.opened[key] ? '' : null,
				'toggle': function(ev) { self.opened[key] = ev.target.open; }
			}, [ E('summary', {}, _('More details')) ].concat(more)) : ''
		]);
	},

	/* ---- charts */
	renderCharts: function(st, w) {
		var cd = this.chartData(st, w);
		var h = cd.h, t = h.t || [], s = h.s || {};
		var out = [], cw = this.chartW = chartWidth(this.root);
		var lossMax = function(data) { return data.some(function(v, i) { return v >= 100 && t[i] >= w.from && t[i] <= w.to; }); };

		if (s.lvl)
			out.push(statusRibbon(t, s.lvl, w.from, w.to, gapsIn(this.events(), w.from, w.to), maintIn(this.events(), w.from, w.to, this.now())
				.concat(Array.prototype.concat.apply([], labTests(this.labLog, this.events(), w.from, w.to, this.now()).map(function(l) {
					return l.wins.map(function(p) { return { from: p.from, to: p.to, title: l.tv ? _('Trying a change (the TV is not counted)') : _('Trying a change (not counted)') }; });
				}))), !cd.fine, cw));

		var targets = (st.wan && st.wan.targets) || [];
		/* a target that never answers has only a loss series (rtt is always null) */
		var labels = [];
		Object.keys(s).forEach(function(k) {
			var m = /^(rtt|loss):(.*)$/.exec(k);
			if (m && labels.indexOf(m[2]) < 0) labels.push(m[2]);
		});
		if (labels.length) {
			var series = [], lossBands = [];
			labels.forEach(function(label, i) {
				var tg = targets.filter(function(x) { return x.label === label; })[0];
				var loss = s['loss:' + label] || [];
				var jit = s['jit:' + label] || [];
				series.push({ name: targetName(label, tg && tg.host), color: COLORS[i % COLORS.length], data: s['rtt:' + label] || t.map(function() { return null; }), loss: loss,
					fmt: (function(l, j) { return function(v, k) {
						return fmtMs(v) + (j[k] != null ? ' · ' + _('jitter %s').format(fmtMs(j[k])) : '') + (l[k] > 0 ? ' · ' + _('loss %d%%').format(l[k]) : '');
					}; })(loss, jit) });
				lossBands = lossBands.concat(bandsFor(t, function(k) { return loss[k] > 0; }, lossMax(loss) ? 'var(--ispt-fail-line)' : 'var(--ispt-warn-line)', _('Packet loss')));
			});
			out.push(lineChart(t, series, { from: w.from, to: w.to, width: cw, title: _('Ping (ms) – red/yellow background = packet loss'), bands: lossBands, min_max: 20, legend: true }));
		}

		if (s['iptv:kbps']) {
			var kb = s['iptv:kbps'];
			/* stall periods come from the events: an idle decoder (0 kbit/s) is not a fault */
			/* this router's stream only (the second router measures its own) */
			var evs = this.ownAsc();
			var stallBands = [];
			evs.forEach(function(e, i) {
				if (e.type !== 'stream_stall') return;
				var fe = diagnose.faultEnd(evs, i, function(x) { return x.type === 'stream_stall'; }, function(x) { return x.type === 'stream_resume' || x.type === 'stream_lost'; }, 0);
				var end = fe.ongoing ? null : fe.ts;
				if (end == null) end = (st.iptv && st.iptv.state === 'stalled') ? st.ts : e.ts + (st.interval || 10);
				if (end >= w.from && e.ts <= w.to)
					stallBands.push({ from: e.ts, to: end, color: 'var(--ispt-fail-line)', title: _('Stream stopped for %s').format(fmtDur(end - e.ts)) });
			});
			var ibr = [ {
				name: cd.fine ? _('IPTV bitrate') : _('IPTV bitrate (1 min average)'), color: '#7a59c0',
				data: kb.map(function(v) { return v == null ? null : v / 1000; }),
				fmt: function(v) { return fmtRate(v * 1000); }
			} ];
			/* lowest 1 s value per point: shows freezes shorter than the chart step */
			if (s['iptv:min'] && s['iptv:min'].some(function(v, k) { return v != null && kb[k] != null && v < kb[k] * 0.8; }))
				ibr.push({
					name: _('Lowest 1 s bitrate'), color: 'var(--ispt-fail-line)',
					data: s['iptv:min'].map(function(v) { return v == null ? null : v / 1000; }),
					fmt: function(v) { return fmtRate(v * 1000); }
				});
			out.push(lineChart(t, ibr, {
				legend: ibr.length > 1,
				from: w.from, to: w.to, width: cw,
				title: _('IPTV bitrate (Mbit/s) – red = stream stopped while watching'),
				bands: stallBands,
				fmt: function(v) { return num(v, 1); },
				min_max: 1
			}));
		}

		if (s['wan:rx']) {
			var evs2 = this.ownAsc();
			var bloatBands = [];
			evs2.forEach(function(e, i) {
				if (e.type !== 'bufferbloat') return;
				var fe = diagnose.faultEnd(evs2, i, function(x) { return x.type === 'bufferbloat'; }, function(x) { return x.type === 'bufferbloat_ok'; }, 0);
				var end = fe.ongoing ? null : fe.ts;
				if (end == null) end = (st.wan && st.wan.bloat && st.wan.bloat.active) ? st.ts : e.ts + 60;
				if (end >= w.from && e.ts <= w.to)
					bloatBands.push({ from: e.ts, to: end, color: 'var(--ispt-warn-line)', title: _('Bufferbloat: ping +%d ms').format(e.d.add) });
			});
			var mb = function(v) { return v == null ? null : v / 1000; };
			out.push(lineChart(t, [
				{ name: _('Download'), color: '#3b6fc0', data: s['wan:rx'].map(mb), fmt: function(v) { return fmtRate(v * 1000); } },
				{ name: _('Upload'), color: '#2a9d5b', data: (s['wan:tx'] || []).map(mb), fmt: function(v) { return fmtRate(v * 1000); } }
			], { from: w.from, to: w.to, width: cw, title: _('WAN traffic (Mbit/s) – yellow = bufferbloat (ping up while the link is full)'),
				bands: bloatBands, fmt: function(v) { return num(v, v < 10 ? 1 : 0); }, min_max: 1, legend: true }));
		}

		if (s['sfp:rx'] && s['sfp:rx'].some(function(v) { return v != null; })) {
			/* dBm are negative and the chart starts at 0: shifted by 40, the axis labels shift back */
			var evs3 = this.ownAsc();
			var sfpBands = [];
			evs3.forEach(function(e, i) {
				if (e.type !== 'sfp_rx_drop' && e.type !== 'sfp_los') return;
				var fe = diagnose.faultEnd(evs3, i, function(x) { return x.type === e.type; }, function(x) { return x.type === e.type + '_ok'; }, 0);
				var end = fe.ongoing ? null : fe.ts;
				if (end == null) end = st.ts;
				if (end >= w.from && e.ts <= w.to)
					sfpBands.push({ from: e.ts, to: end, color: 'var(--ispt-fail-line)', title: e.type === 'sfp_los' ? _('No light') : _('Weaker signal') });
			});
			var dbm = function(v) { return v == null ? null : v + 40; };
			var sser = [ { name: _('RX power'), color: '#2a9d5b', data: s['sfp:rx'].map(dbm), fmt: function(v) { return num(v - 40, 1) + ' dBm'; } } ];
			if (s['sfp:tx'] && s['sfp:tx'].some(function(v) { return v != null; }))
				sser.push({ name: _('TX power'), color: '#7a59c0', data: s['sfp:tx'].map(dbm), fmt: function(v) { return num(v - 40, 1) + ' dBm'; } });
			out.push(lineChart(t, sser, { from: w.from, to: w.to, width: cw, bands: sfpBands, legend: true, min_max: 40,
				title: _('Optical power of the SFP module (dBm) – red background = signal weaker / no light'),
				fmt: function(v) { return Math.round(v - 40); } }));
		}

		var errSeries = [], ci = 0;
		Object.keys(s).forEach(function(k) {
			if (k.indexOf('err:') !== 0) return;
			var data = s[k];
			if (!data.some(function(v, i) { return v > 0 && t[i] >= w.from && t[i] <= w.to; })) return;
			errSeries.push({ name: k.substr(4), color: COLORS[ci++ % COLORS.length], data: data });
		});
		if (errSeries.length)
			out.push(lineChart(t, errSeries, { from: w.from, to: w.to, width: cw, title: cd.fine ? _('Interface errors per interval') : _('Interface errors per minute'), min_max: 1, legend: true }));

		/* use of the ports (% of the link speed), where it was measured */
		var useSeries = [], ui2 = 0;
		Object.keys(s).forEach(function(k) {
			if (k.indexOf('use:') !== 0) return;
			var data = s[k];
			if (!data.some(function(v, i) { return v >= 50 && t[i] >= w.from && t[i] <= w.to; })) return;
			useSeries.push({ name: k.substr(4), color: COLORS[ui2++ % COLORS.length], data: data, fmt: function(v) { return Math.round(v) + ' %'; } });
		});
		if (useSeries.length)
			out.push(lineChart(t, useSeries, { from: w.from, to: w.to, width: cw, title: _('Use of the ports (% of the link speed) – shown when a port was at least half full'), min_max: 100, legend: true }));

		/* MDI of the IPTV stream: delay factor (ms) and lost packets per second */
		if (s['iptv:df'] && s['iptv:df'].some(function(v, i) { return v != null && t[i] >= w.from && t[i] <= w.to; }))
			out.push(lineChart(t, [
				{ name: _('Delay factor (ms)'), color: '#7a59c0', data: s['iptv:df'] },
				{ name: _('Lost packets/s'), color: 'var(--ispt-fail-line)', data: s['iptv:mlr'] || [] }
			], { from: w.from, to: w.to, width: cw, title: _('IPTV delivery (MDI): delay factor and media loss rate – the worst second of each point'), min_max: 20, legend: true }));

		var hasData = t.some(function(ts) { return ts >= w.from && ts <= w.to; });

		/* dom.append does not flatten nested arrays: an array child would be stringified to "[object HTMLDivElement],…" */
		return E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('History')),
			this.renderNav()
		].concat(hasData ? out : [ E('div', { 'class': 'ispt-muted' },
			t.length ? (st.data && st.data.link ? _('No data for this period.') : _('No data for this period (data is kept in RAM for up to 24 h and is lost on reboot).')) : _('Collecting data…')) ]));
	},

	/* ---- when do problems happen */
	renderHours: function(w) {
		var from = w.live && this.range < 24 * 3600 ? this.now() - 24 * 3600 : w.from;
		var h = hourHistogram(this.events(), from, w.to);
		var max = Math.max.apply(null, h);
		if (!max) return '';
		var lbl = [];
		for (var i = 0; i < 24; i++) lbl.push(E('span', {}, (i % 3 === 0) ? String(i) : ''));
		return E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('When do problems happen')),
			E('div', { 'class': 'ispt-muted', 'style': 'font-size:max(12px,.9em)' },
				_('Problems per hour of the day (%s). A peak in the evening points at an overloaded ISP network.').format(
					fmtShort(from) + ' – ' + fmtShort(w.to))),
			E('div', { 'class': 'ispt-hours' }, h.map(function(n, i) {
				return E('div', { 'class': n ? '' : 'zero', 'style': 'height:' + Math.max(1, Math.round(n * 100 / max)) + '%',
					'title': _('%02d:00–%02d:59: %d problems').format(i, i, n) });
			})),
			E('div', { 'class': 'ispt-hours-lbl' }, lbl)
		]);
	},

	/* ---- printable report for the ISP */
	/* which days and hours the report (or the timeline CSV) covers */
	reportDialog: function() {
		var self = this, w = this.win(), nowTs = this.now();
		/* the timeline reaches further back than the 24 h of measurements: the
		 * days before yesterday could not be chosen, though their events are here */
		var oldest = oldestEvent(this.events(), nowTs - 86400);
		var mode = 'window';
		var dFrom = E('input', { 'type': 'date', 'class': 'cbi-input-text', 'value': dayStr(Math.max(oldest, nowTs - 6 * 86400)),
			'min': dayStr(oldest), 'max': dayStr(nowTs) });
		var dTo = E('input', { 'type': 'date', 'class': 'cbi-input-text', 'value': dayStr(nowTs), 'min': dayStr(oldest), 'max': dayStr(nowTs) });
		var hsel = function(v, max) {
			var s = E('select', { 'class': 'cbi-input-select' });
			for (var i = (max === 24 ? 1 : 0); i <= max; i++) s.appendChild(E('option', { 'value': i, 'selected': i === v ? '' : null }, '%02d:00'.format(i % 24)));
			return s;
		};
		var hFrom = hsel(18, 23), hTo = hsel(24, 24);
		var allDay = E('input', { 'type': 'checkbox', 'checked': '' });
		var setHours = function(f, t) { if (f == null) { allDay.checked = true; } else { allDay.checked = false; hFrom.value = f; hTo.value = t; } sync(); };
		var radio = function(v, label) {
			return E('label', { 'style': 'display:block;margin:.3em 0' }, [ E('input', { 'type': 'radio', 'name': 'ispt-rp', 'value': v, 'checked': v === mode ? '' : null,
				'change': function() { mode = v; sync(); } }), ' ', label ]);
		};
		var days = E('div', { 'style': 'margin:.2em 0 .4em 1.6em;display:flex;gap:.5em;align-items:center;flex-wrap:wrap' }, [ _('from'), dFrom, _('to'), dTo ]);
		var hours = E('div', { 'style': 'display:flex;gap:.5em;align-items:center;flex-wrap:wrap' }, [ _('from'), hFrom, _('to'), hTo ]);
		var sync = function() {
			days.style.opacity = mode === 'days' ? 1 : .45;
			dFrom.disabled = dTo.disabled = mode !== 'days';
			hours.style.opacity = allDay.checked ? .45 : 1;
			hFrom.disabled = hTo.disabled = allDay.checked;
		};
		allDay.addEventListener('change', sync);

		var pick = function() {
			var pw = w;
			if (mode === 'days') {
				var f = dayTs(dFrom.value), t = dayTs(dTo.value);
				if (f == null || t == null) return null;
				if (t < f) { var x = f; f = t; t = x; }
				var e = rparts(t + 43200), nx = new Date(Date.UTC(e.y, e.mo - 1, e.d + 1));
				pw = { from: f, to: Math.min(nowTs, rtime(nx.getUTCFullYear(), nx.getUTCMonth() + 1, nx.getUTCDate(), 0) - 1), live: false };
			}
			var hr = allDay.checked ? null : { from: +hFrom.value, to: +hTo.value };
			if (hr && hr.from === hr.to % 24) hr = null;
			return { w: pw, hr: hr };
		};

		var btn = function(cls, label, fn) {
			return E('button', { 'class': 'cbi-button ' + cls, 'click': function() { var p = pick(); if (!p) return; ui.hideModal(); fn(p); } }, label);
		};

		ui.showModal(_('Report for the ISP'), [
			E('p', {}, _('Choose the period and, if the problem shows only at certain times (e.g. in the evening when you watch TV), the hours of the day. Everything – the summary, the assessment, the event list and the measurement coverage – then counts only those hours.')),
			E('h4', {}, _('Days')),
			radio('window', _('The period shown in the charts: %s').format(fmtShort(w.from, true) + ' – ' + fmtShort(w.to, true))),
			radio('days', _('Chosen days')), days,
			E('div', { 'class': 'ispt-muted', 'style': 'font-size:max(12px,.85em)' }, _('Only the measurements and the timeline kept on the router are available here (Settings → General → Keep measurements for). Older files are on the device the data is sent to (Settings → Integrations → Send data to another device).')),
			E('h4', {}, _('Hours of the day')),
			E('label', { 'style': 'display:block;margin:.3em 0' }, [ allDay, ' ', _('The whole day') ]),
			hours,
			E('div', { 'style': 'margin:.4em 0;display:flex;gap:.4em;flex-wrap:wrap' }, [
				E('button', { 'class': 'cbi-button', 'click': function() { setHours(18, 24); } }, _('Evening 18–24')),
				E('button', { 'class': 'cbi-button', 'click': function() { setHours(18, 23); } }, _('18–23')),
				E('button', { 'class': 'cbi-button', 'click': function() { setHours(6, 18); } }, _('Daytime 6–18')),
				E('button', { 'class': 'cbi-button', 'click': function() { setHours(null); } }, _('Whole day'))
			]),
			E('div', { 'class': 'right', 'style': 'margin-top:1em' }, [
				E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Cancel')), ' ',
				btn('cbi-button-action', _('Download timeline (CSV)'), function(p) { self.exportRange(p.w, p.hr); }), ' ',
				btn('cbi-button-action', _('Download report (HTML)'), function(p) { self.writeReport(p.w, null, p.hr); }), ' ',
				btn('cbi-button-positive', _('Open report'), function(p) { self.openReport(p.w, p.hr); })
			])
		]);
		sync();
	},

	openReport: function(w, hr) {
		var self = this;
		w = w || this.win();
		if (!(this.last && this.last[0] && this.last[0].state)) return Promise.resolve();
		var win = window.open('', '_blank');
		if (win) win.document.write('<p style="font:14px sans-serif">' + esc(_('Preparing the report…')) + '</p>');
		self.writeReport(w, win, hr);
		return Promise.resolve();
	},

	/* this router's name, for the "router" column: its own events have no
	 * host (only the second router's do), and the column was empty for them */
	hostName: function() {
		var st = this.last && this.last[0] && this.last[0].state;
		return (st && st.host) || '';
	},

	/* the timeline of any period and hours, from what is loaded */
	exportRange: function(w, hr) {
		var list = this.events().filter(function(e) { return e.ts >= w.from && e.ts <= w.to && inHours(e.ts, hr); }).reverse();
		var lines = [ EVENT_COLS ], me = this.hostName();
		list.forEach(function(e) {
			lines.push(eventRow(e, me));
		});
		downloadSum('isp-tester-events-' + dayStr(w.from) + '_' + dayStr(w.to) + (hr ? '_%02d-%02d'.format(hr.from, hr.to) : '') + '.csv', lines.join('\n') + '\n');
	},

	writeReport: function(w, win, hr) {
		var res = this.last && this.last[0], st = res && res.state;
		var r = this.analyze(st, w, hr);
		/* (turned around first: the entries of one second in the order they came) */
		var inWin = this.events().filter(function(e) { return e.ts >= w.from && e.ts <= w.to; }).reverse().sort(function(a, b) { return a.ts - b.ts; });
		/* events of the chosen hours; start/end pairs below use all of them */
		/* what happened during maintenance is not counted (e.m) */
		var evs = inWin.filter(function(e) { return inHours(e.ts, hr) && !e.m; });
		var ownAll = inWin.filter(function(e) { return !e.host; });
		var own = evs.filter(function(e) { return !e.host; });
		var ownLong = this.events().filter(function(e) { return !e.host && e.ts <= w.to; }).reverse().sort(function(a, b) { return a.ts - b.ts; });

		/* a freeze while a decoder restarted (on either router) is not the ISP's */
		var decR = inWin.filter(function(e) { return e.type === 'decoder_restart'; });
		/* (as in the analysis) not while the operator sent no IGMP queries: a
		 * decoder that only watches is silent then and looks restarted */
		/* (the router asked itself then: no effect) */
		var noQ = diagnose.periods(ownLong.filter(function(e) { return !(/^igmp_noquery/.test(e.type) && e.d && e.d.router); }), [ 'igmp_noquery' ], w.to);
		/* nor when the only decoder watching was switched off (as in the analysis) */
		var near1h = this.events().filter(function(e) { return e.ts >= w.from - 3600 && e.ts <= w.to + 3600 && !e.m; });
		var decO = near1h.filter(function(e) { return e.type === 'decoder_off' && e.d && e.d.alone === true; });
		var again = near1h.filter(function(e) { return (e.type === 'stream_start' && !(e.d && e.d.svc)) || e.type === 'decoder_on'; });
		var mi = st.iptv && st.iptv.bridge && st.iptv.bridge.membership_interval;
		var byDecoder = function(s) {
			if (noQ.some(function(p) { return s.ts >= p.from - 30 && s.ts <= p.to + 30; })) return false;
			return !diagnose.ispStopped(s) && decR.some(function(r) { return !(r.d && r.d.alone === false) && s.ts >= r.ts - 15 && s.ts <= r.ts + ((r.d && r.d.dur) || 0) + 10; }) ||
				decO.some(function(r) { return diagnose.offCovers(r, s, again, mi); });
		};

		/* outage / freeze durations from start/end pairs (this router's
		 * measurements); with hours chosen: those that overlap them, the total
		 * counting only the time within them */
		var sum = function(startType, endTypes) {
			var n = 0, total = 0, longest = 0;
			/* also one that began before the period and lasted into it (a freeze
			 * is minutes at most, and judged by what the analysis looked at) */
			var evl = (startType === 'stream_stall') ? ownAll : ownLong;
			evl.forEach(function(e, i) {
				if (e.type !== startType || e.m || startEv(e)) return;
				/* the freezes the analysis counts, no others (one that began
				 * before the chosen hours is not in it: judged here) */
				if (startType === 'stream_stall' && (inHours(e.ts, hr) ? r.counted.indexOf(e) < 0 : (e.d && e.d.who === 'left') || byDecoder(e))) return;
				/* (over a restart of the monitor too, see faultEnd: an outage
				 * with the settings saved in between ended there) */
				var end = diagnose.faultEnd(evl, i, function(x) { return x.type === startType && !startEv(x); },
					function(x) { return endTypes.indexOf(x.type) >= 0; }, w.to);
				/* (e.d.still: counted from the end of the router's start or of the
				 * maintenance, its end tells the whole time) */
				/* a channel change is not a freeze */
				if (end.end && end.end.d && end.end.d.igmp === 'zap') return;
				var d = Math.max(0, (end.end && !end.over && !(e.d && e.d.still) && end.end.d && end.end.d.dur) || (end.ts - e.ts));
				if (e.ts + d <= w.from && e.ts < w.from) return;
				var start = Math.max(e.ts, w.from);
				var inside = clipLen(start, e.ts + Math.max(d, 1), hr);
				if (hr && !inside) return;
				total += hr ? inside : e.ts + d - start;
				if (d > longest) longest = d;
				n++;
			});
			return { n: n, total: total, longest: longest };
		};
		var net = sum('wan_down', [ 'wan_up' ]);
		var tv = sum('stream_stall', [ 'stream_resume', 'stream_lost' ]);
		var count = function(f) { return own.filter(function(e) { return isFault(e) && f(e); }).length; };
		var hostArea = function(e) { return (e.host ? e.host + ' · ' : '') + areaName(e.area); };
		var peerNames = ((st.peers && st.peers.list) || []).map(function(p) { return p.name; }).join(', ');

		/* times without measurements, and how much of the period was measured */
		var allEv = this.events();
		var gaps = gapsIn(allEv, w.from, w.to);
		var firstTs = allEv.reduce(function(m, e) { return (!e.host && e.ts < m) ? e.ts : m; }, Infinity);
		if (firstTs > w.from + 60 && firstTs < w.to)
			gaps.unshift({ from: w.from, to: firstTs, why: 'before' });
		/* the collector does not report now (off, hung): since then nothing is
		 * measured - it was counted as covered, "100 % of the period" */
		var silent = Math.max(st.ts, w.from);
		if (w.to - silent > (st.interval || 10) * 3 + 30 && !gaps.some(function(g) { return g.to > silent && g.from <= silent + 60; }))
			gaps.push({ from: silent, to: w.to, why: res.enabled === false ? 'stopped' : 'now' });
		var unmeasured = 0;
		gaps = gaps.filter(function(g) { return clipLen(Math.max(g.from, w.from), Math.min(g.to, w.to), hr) > 0; });
		gaps.forEach(function(g) { unmeasured += clipLen(Math.max(g.from, w.from), Math.min(g.to, w.to), hr); });
		var coverage = Math.max(0, 100 - unmeasured * 100 / Math.max(1, clipLen(w.from, w.to, hr)));

		var x = function(v) { return String(v == null ? '' : v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'); };
		var row = function(k, v) { return '<tr><th>' + x(k) + '</th><td>' + x(v) + '</td></tr>'; };
		var h = hourHistogram(evs, w.from, w.to), hmax = Math.max.apply(null, h) || 1;
		var targets = ((st.wan && st.wan.targets) || []).map(function(t) { return targetName(t.label, t.host); }).join(', ');

		var html = '<!DOCTYPE html><html><head><meta charset="utf-8"><title>' + x(_('Connection fault report')) + '</title><style>' +
			'body{font:14px/1.45 sans-serif;margin:2em;color:#222}h1{font-size:1.5em;margin:0}h2{font-size:1.15em;margin:1.4em 0 .4em;border-bottom:1px solid #ccc}' +
			'table{border-collapse:collapse;width:100%}th,td{text-align:left;padding:.25em .5em;border-bottom:1px solid #eee;vertical-align:top}th{width:35%;font-weight:600}' +
			'.ev td:first-child{white-space:nowrap;width:11em}.err td{color:#b02a26}.hours{display:flex;align-items:flex-end;gap:2px;height:80px}' +
			'.hours div{flex:1;background:#d4774a}.hl{display:flex;gap:2px;font-size:.75em}.hl span{flex:1;text-align:center}' +
			'.muted{color:#777;font-size:.9em}@media print{button{display:none}}</style></head><body>' +
			'<button onclick="window.print()" style="float:right">' + x(_('Print / save as PDF')) + '</button>' +
			'<h1>' + x(_('Connection fault report')) + '</h1>' +
			'<p class="muted">' + x(_('Period: %s – %s · generated %s by luci-app-isp-tester').format(fmtTime(w.from), fmtTime(w.to), fmtTime(rnow()))) + '</p>' +
			(hr ? '<p><b>' + x(_('Only the hours %s are counted in this report.').format(hoursText(hr))) + '</b></p>' : '') +
			'<h2>' + x(_('Measurement coverage')) + '</h2><table>' +
			row(_('Measured'), _('%s%% of the period').format(num(coverage, coverage >= 99.95 ? 0 : 1)) +
				(gaps.length ? ' · ' + _('not measured: %s in %d periods (listed below)').format(fmtDur(unmeasured), gaps.length) : ' · ' + _('without interruption'))) +
			row(_('Router restarts'), _('%d×').format(allEv.filter(function(e) { return e.type === 'router_reboot' && !e.host && e.ts >= w.from && e.ts <= w.to && inHours(e.ts, hr); }).length)) +
			row(_('Monitor restarts (crash / watchdog)'), _('%d×').format(allEv.filter(function(e) { return e.type === 'collector_restart' && !e.host && e.ts >= w.from && e.ts <= w.to && inHours(e.ts, hr); }).length)) +
			(st.self && st.self.avg != null ? row(_('Load of the tester itself'), _('average %s%%, at most %s%% of the router\'s CPU, RAM %s (since %s) – the measurement does not load the router').format(
				fmtPct((st.self.avg || 0) + (st.self.tsmon ? (st.self.tsmon.avg != null ? st.self.tsmon.avg : st.self.tsmon.cpu) || 0 : 0)), fmtPct(st.self.max + (st.self.tsmon ? st.self.tsmon.max || 0 : 0)),
				fmtKB(st.self.rss_total), fmtTime(st.started))) : '') +
			(function() {
				var ms = maintIn(allEv, w.from, w.to, rnow()), len = 0;
				ms.forEach(function(m) { len += clipLen(Math.max(m.from, w.from), Math.min(m.to, w.to), hr); });
				if (!ms.length) return '';
				return row(_('Maintenance (excluded)'), _('%d×, %s – the user worked on the network: %s').format(ms.length, fmtDur(len),
					ms.map(function(m) { return fmtShort(m.from) + '–' + hhmm(m.to) + (m.note ? ' (' + m.note + ')' : ''); }).join(', ')));
			})() +
			labTests(this.labLog, allEv, w.from, w.to, rnow()).map(function(l) {
				var len = 0;
				l.wins.forEach(function(p) { len += clipLen(Math.max(p.from, w.from), Math.min(p.to, w.to), hr); });
				return row(_('Trying a change of the settings'), fmtTime(l.ts) + ' · ' + l.what.map(lab.changeText).join(', ') + ' · ' +
					(l.tv ? _('%s left out of the TV count (%d times with the change on); the Internet is counted all the time') : _('%s left out of every count (%d times with the change on)')).format(fmtDur(len), l.wins.length));
			}).join('') +
			row(_('Router clock'), (function() {
				var n = st.ntp || {};
				var s = n.state === 'synced' ? _('synchronized by NTP') + (n.stratum != null ? ' (' + _('stratum %s').format(n.stratum) + ')' : '')
					: n.state === 'off' ? _('NO NTP client – times not reliable')
					: n.state === 'unsynced' ? _('NOT synchronized now – times may be off')
					: _('NTP running, no report since boot yet');
				var steps = allEv.filter(function(e) { return e.type === 'clock_step' && !e.host && e.ts >= w.from && e.ts <= w.to; });
				return s + (steps.length ? ' · ' + _('set %d× in the period (entries logged before were corrected)').format(steps.length) : '');
			})()) +
			'</table>' +
			(gaps.length ? '<p class="muted">' + x(_('The router did not measure at these times; nothing in this report covers them:')) + '</p><table class="ev">' +
				gaps.map(function(g) {
					return '<tr><td>' + x(fmtTime(Math.max(g.from, w.from))) + ' – ' + x(fmtTime(Math.min(g.to, w.to))) + '</td><td>' + x(fmtDur(Math.min(g.to, w.to) - Math.max(g.from, w.from))) +
						'</td><td>' + x(g.why === 'before' ? _('monitoring had not started yet (or older data was deleted)') : gapWhy(g.why)) + '</td></tr>';
				}).join('') + '</table>' : '') +
			'<h2>' + x(_('Connection')) + '</h2><table>' +
			row(_('WAN interface / device'), (st.wan ? (st.wan.interface || '?') + ' / ' + (st.wan.device || '–') : '–')) +
			(st.wan && st.wan.session ? row(_('Session'), (st.wan.session.proto || '') + ' · ' + (st.wan.session.ip || '')) : '') +
			row(_('Ping targets'), targets || '–') +
			(peerNames ? row(_('Second router'), _('%s (its events are included, marked with its name)').format(peerNames)) : '') +
			(st.iptv ? row(_('IPTV measured on'), st.iptv.vlan ? _('VLAN %d on %s').format(st.iptv.vlan.id, st.iptv.vlan.bridge || '?') : st.iptv.device + ' (' + (st.iptv.direction === 'tx' ? _('outgoing') : _('incoming')) + ')') : '') +
			'</table><h2>' + x(_('Summary')) + '</h2><table>' +
			row(_('Internet outages'), _('%d, total %s, longest %s').format(net.n, fmtDur(net.total), fmtDur(net.longest))) +
			row(_('Packet loss at the ISP gateway'), _('%d×').format(count(function(e) { return e.src === 'gateway' && (e.type === 'target_degraded' || e.type === 'target_fail') && e.d && e.d.loss > 0; }))) +
			row(_('Packet loss to far targets'), _('%d×').format(count(function(e) { return e.area === 'wan' && e.src !== 'gateway' && e.src !== 'dns' && e.src !== 'netifd' && !(e.d && e.d.fam === 6) && (e.type === 'target_degraded' || e.type === 'target_fail') && e.d && e.d.loss > 0; }))) +
			row(_('WAN session drops (PPPoE/DHCP)'), _('%d×').format(count(function(e) { return e.type === 'wan_reconnect' || e.type === 'wan_if_down'; }))) +
			row(_('WAN port link drops'), _('%d×').format(diagnose.onePull(own.filter(function(e) { return isFault(e) && (e.type === 'link_down' || e.type === 'link_flap') && (e.area === 'wan' || diagnose.wanPorts(st).indexOf(e.src) >= 0); })).length)) +
			(st.wan && st.wan.v6 && st.wan.v6.found ? row(_('IPv6 outages (IPv4 working)'), (function() { var v = sum('v6_down', [ 'v6_up' ]); return _('%d, total %s, longest %s').format(v.n, fmtDur(v.total), fmtDur(v.longest)); })()) +
				row(_('IPv6 prefix lost / changed'), _('%d× / %d×').format(count(function(e) { return e.type === 'v6_pd_lost'; }), count(function(e) { return e.type === 'v6_pd_change'; }))) +
				row(_('No IPv6 router advertisement'), _('%d×').format(count(function(e) { return e.type === 'v6_no_route'; }))) : '') +
			row(_('Related messages in the system log'), _('%d×').format(count(function(e) { return e.type === 'log'; }))) +
			(st.iptv && st.iptv.dhcp && st.iptv.dhcp.length ? row(_('Decoder DHCP: address changes / refused / expired'), _('%d× / %d× / %d×').format(
				count(function(e) { return e.type === 'dhcp_ip_change'; }), count(function(e) { return e.type === 'dhcp_nak'; }),
				count(function(e) { return (e.type === 'dhcp_expired' || e.type === 'dhcp_late') && !(e.d && e.d.unk); }))) : '') +
			row(_('DNS failing (no answer from the upstream server)'), (function() { var v = sum('dns_fail', [ 'dns_ok' ]); return _('%d, total %s, longest %s').format(v.n, fmtDur(v.total), fmtDur(v.longest)); })() +
				(count(function(e) { return e.type === 'dns_server_bad'; }) ? ' · ' + _('servers with many failed queries: %s').format(own.filter(function(e) { return e.type === 'dns_server_bad'; }).map(function(e) { return e.src; }).filter(function(v, i, a) { return a.indexOf(v) === i; }).join(', ')) : '')) +
			row(_('IPTV freezes'), _('%d, total %s, longest %s').format(tv.n, fmtDur(tv.total), fmtDur(tv.longest)) + (r.zaps ? ' · ' + _('%d channel changes not counted').format(r.zaps) : '')) +
			(function() {
				var n = inWin.filter(function(e) { return !e.host && e.type === 'stream_stall' && e.d && e.d.fault === 'lab' && inHours(e.ts, hr); }).length;
				return n ? row(_('IPTV freezes while a setting was being tried (not counted)'), _('%d×').format(n)) : '';
			})() +
			row(_('Decoder restarts'), _('%d×').format(diagnose.oneRestart(evs.filter(function(e) { return e.type === 'decoder_restart'; })).length)) +
			row(_('Router overloaded'), _('%d×').format(count(function(e) { return e.type === 'cpu_high' || e.type === 'mem_low' || e.type === 'conntrack_full'; }))) +
			/* (also when the module does not answer now: the faults are what the row is for) */
			(st.wan && st.wan.sfp && (st.wan.sfp.ok || st.wan.sfp.gone || own.some(function(e) { return e.src === 'sfp'; })) ? row(_('Optical signal (SFP)'), _('weaker %d×, no light %d×').format(count(function(e) { return e.type === 'sfp_rx_drop'; }), count(function(e) { return e.type === 'sfp_los'; })) +
				(st.wan.sfp.gone ? ' · ' + _('the module does not answer now') : st.wan.sfp.rx != null ? ' · ' + _('now RX %s dBm, usually %s dBm, weakest %s dBm since start').format(dnum(st.wan.sfp.rx), dnum(st.wan.sfp.base), dnum(st.wan.sfp.min_rx)) : '')) : '') +
			row(_('Problems reported by the user'), _('%d×').format(count(function(e) { return e.type === 'user_mark'; }))) +
			(function() { var v = diagnose.viewerSum(allEv, w.from, w.to); return v.n ? row(_('The tester against the viewer'), diagnose.viewerText(v)) : ''; })() +
			'</table>' + reportTv(st, evs, count, x, row, knownIn(this.minHist, w.from, w.to)) + (st.iptv_test ? reportTest(st, x, row) : '') + reportPorts(st, evs, count, x, row) +
			outage.report(this.outData, w.from, w.to, x, row, Object.assign(this.outFmt(), { time: fmtTime })) +
			reportFreezes(st, r.counted.filter(function(e) { return !e.host && e.type === 'stream_stall' && e.ts >= w.from && e.ts <= w.to && inHours(e.ts, hr); }), ownAll, this.proofData && this.proofData.capture && this.proofData.capture.list, function(e) {
				var i = ownAll.indexOf(e), f = i < 0 ? null : diagnose.faultEnd(ownAll, i, function(o) { return o.type === 'stream_stall' && !startEv(o); }, function(o) { return o.type === 'stream_resume' || o.type === 'stream_lost'; }, w.to);
				return !f ? null : f.end && f.end.d && f.end.d.dur ? f.end.d.dur : f.end ? f.ts - e.ts : null;
			}, x) +
			(function(c) {
				if (!c) return '';
				var m = c.run || c.last;
				return m && m.sum ? '<h2>' + x(_('Measured before the router')) + '</h2><table>' + [ 'before', 'between', 'router', 'home', 'isp', 'unknown' ].filter(function(k) { return (m.n || {})[k]; }).map(function(k) { return row(proof.side(k)[0], _('%d×').format(m.n[k])); }).join('') + '</table>' : '';
			})(this.proofData && this.proofData.copy) +
			'<h2>' + x(_('Conclusions')) + '</h2><p class="muted">' + x(_('Everything above was measured. What follows is what the tester makes of it.')) + '</p><p><b>' + x(diagnose.verdictText(r.verdict)) + '</b> (' + x(diagnose.confidenceText(r.confidence)) + ')' + (r.stalls ? ' · ' + x(_('IPTV freezes') + ': ' + proofText(r.proof)) : '') + '</p><ul>' +
			r.findings.slice().sort(function(a, b) { return (b.last || 0) - (a.last || 0); }).map(function(f) {
				return '<li>[' + x(diagnose.sideText(f.side)) + '] ' + x(diagnose.findingText(f)) + (f.last ? ' <span class="muted">(' + x(_('last %s').format(fmtShort(f.last))) + ')</span>' : '') + '</li>';
			}).join('') +
			'</ul>' + (function(c) { var m = c && (c.run || c.last); return m && m.sum ? '<p>' + x(proof.sumText(m.sum)) + '</p>' : ''; })(this.proofData && this.proofData.copy) +
			reportLimits(this.proofData && this.proofData.copy && (this.proofData.copy.run || this.proofData.copy.last), x) + '<h2>' + x(_('Problems by hour of day')) + '</h2><div class="hours">' +
			h.map(function(n) { return '<div style="height:' + Math.max(1, Math.round(n * 100 / hmax)) + '%" title="' + n + '"></div>'; }).join('') +
			'</div><div class="hl">' + h.map(function(n, i) { return '<span>' + i + '</span>'; }).join('') + '</div>' +
			(function() {
				var tr = own.filter(function(e) { return e.type === 'trace' && e.d && (e.d.hops || []).length; });
				if (!tr.length) return '';
				return '<h2>' + x(_('Path snapshots at the moment of a loss')) + '</h2><p class="muted">' +
					x(_('Taken automatically when a loss started. Loss that starts at a hop and carries on to the destination shows where packets are lost; loss at a single hop only is a router that answers pings slowly.')) + '</p>' +
					tr.map(function(e) {
						return '<p><b>' + x(fmtTime(e.ts)) + '</b> – ' + x(traceText(e)) + '</p><table class="ev"><tr><th>' + x(_('Hop')) + '</th><th>' +
							x(_('Address')) + '</th><th>' + x(_('Loss')) + '</th><th>' + x(_('Ping')) + '</th></tr>' +
							e.d.hops.map(function(h) {
								return '<tr class="' + (e.d.first_bad != null && h.n >= e.d.first_bad ? 'err' : '') + '"><td>' + h.n + '</td><td>' + x(h.ip || '???') +
									'</td><td>' + h.loss + '%</td><td>' + x(h.avg != null ? fmtMs(h.avg) : '–') + '</td></tr>';
							}).join('') + '</table>';
					}).join('');
			})() +
			'<h2>' + x(_('Event log (problems only)')) + '</h2><table class="ev">' +
			evs.filter(function(e) { return e.lvl !== 'info'; }).map(function(e) {
				return '<tr class="' + (e.lvl === 'err' ? 'err' : '') + '"><td>' + x(fmtTime(e.ts)) + '</td><td>' + x(hostArea(e)) + '</td><td>' + x(eventText(e) + journalText(e.d)) + '</td></tr>';
			}).join('') + '</table>' +
			reportFiles(sumsOf().filter(function(s) { return !/report/.test(s.name); }), this.proofData && this.proofData.capture && this.proofData.capture.list, w, x) +
			'<p class="muted">' + x(_('Measured continuously on the customer\'s router. Times are local router time.')) + '</p></body></html>';

		if (!win) {
			downloadSum('isp-tester-report-' + stamp() + '.html', html, 'text/html');
			return;
		}
		win.document.open();
		win.document.write(html);
		win.document.close();
	},

	/* ---- timeline */
	renderTimeline: function(w) {
		var self = this;
		var list = this.events().filter(function(e) { return e.ts >= w.from && e.ts <= w.to + 1; });
		if (this.filter)
			list = list.filter(function(e) { return e.area === self.filter; });
		/* events of the second router: '' = all routers, '-' = this one */
		var hosts = [];
		this.events().forEach(function(e) { if (e.host && hosts.indexOf(e.host) < 0) hosts.push(e.host); });
		/* (its last entry is gone, the logs were cleared: the buttons vanish
		 * with it and the timeline stayed empty) */
		if (this.hostFilter && this.hostFilter !== '-' && hosts.indexOf(this.hostFilter) < 0) this.hostFilter = '';
		if (this.hostFilter)
			list = list.filter(function(e) { return self.hostFilter === '-' ? !e.host : e.host === self.hostFilter; });

		var buttons = [ [ '', _('All') ], [ 'wan', _('Internet') ], [ 'iptv', _('IPTV') ], [ 'ports', _('Ports') ], [ 'system', _('Router') ], [ 'user', _('Your reports') ] ]
			.map(function(f) {
				return E('button', {
					'class': 'cbi-button' + (self.filter === f[0] ? ' active' : ''), 'aria-pressed': self.filter === f[0] ? 'true' : 'false',
					'click': function() { self.filter = f[0]; self.redraw(); }
				}, f[1]);
			});

		if (hosts.length)
			buttons.push(E('span', { 'style': 'margin-left:.6em;display:flex;gap:.4em;flex-wrap:wrap' },
				[ [ '', _('All routers') ], [ '-', _('This router') ] ].concat(hosts.sort().map(function(h) { return [ h, h ]; })).map(function(f) {
					return E('button', {
						'class': 'cbi-button' + ((self.hostFilter || '') === f[0] ? ' active' : ''), 'aria-pressed': (self.hostFilter || '') === f[0] ? 'true' : 'false',
						'click': function() { self.hostFilter = f[0]; self.redraw(); }
					}, f[1]);
				})));

		var onlyProblems = E('label', { 'style': 'margin-left:auto' }, [
			E('input', {
				'type': 'checkbox', 'checked': this.onlyProblems ? '' : null,
				'change': function(e) { self.onlyProblems = e.target.checked; self.redraw(); }
			}), ' ', _('Only problems')
		]);
		if (this.onlyProblems)
			list = list.filter(function(e) { return e.lvl !== 'info'; });

		/* unfolded path snapshots stay open over the 5 s refresh (the whole
		 * view is rebuilt, which folded them back a moment after a click) */
		this.openedTrace = this.openedTrace || {};
		var rows = list.slice(0, TL_MAX).map(function(e) {
			/* a freeze: the IGMP messages around it fold out; a path snapshot: the hops do (clicks there do not move the charts) */
			var jr = !!(e.d && Array.isArray(e.d.jr) && e.d.jr.length);
			var tk = (jr || (e.type === 'trace' && e.d && (e.d.hops || []).length)) ? (jr ? [ e.ts, e.type, e.host || '' ].join('|') : evKey(e)) : null;
			var text = tk
				? E('details', {
					'open': self.openedTrace[tk] ? '' : null,
					'click': function(ev) { ev.stopPropagation(); },
					'toggle': function(ev) {
						if (ev.target.open) self.openedTrace[tk] = true;
						else delete self.openedTrace[tk];
					}
				}, [ E('summary', {}, eventText(e)), jr ? journalTable(e.d) : traceTable(e.d) ])
				: eventText(e);
			return E('tr', { 'class': 'click lvl-' + e.lvl + (e.m ? ' maint' : ''), 'title': e.d && e.d.fault === 'loop' ? _('Port test – not counted') : e.d && e.d.fault === 'lab' ? _('While a change was tried – not counted') : e.d && e.d.fault ? _('Simulated – not counted') : e.m ? _('During maintenance – not counted') : _('Show this moment in the charts'),
				'click': function() { self.setWindow(self.range > 3600 ? 3600 : self.range, e.ts + Math.min(self.range, 3600) / 2); } }, [
				/* (the button's click goes on to the row) */
				E('td', { 'class': 'lv' }, stateIcon(e.lvl === 'err' ? 'fail' : e.lvl === 'warn' ? 'warn' : 'info')),
				E('td', { 'class': 'when' }, E('button', { 'type': 'button' }, fmtTime(e.ts))),
				E('td', { 'class': 'area' }, [ hostBadge(e), areaName(e.area) ]),
				E('td', {}, [ text, e.m ? E('span', { 'class': 'ispt-mtag' }, uncounted(e)) : '' ])
			]);
		});

		return E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, w.live ? _('Timeline') : _('Timeline – selected period')),
			E('div', { 'class': 'ispt-filter' }, buttons.concat([ onlyProblems ])),
			rows.length
				? E('table', { 'class': 'ispt-tl' }, rows)
				: E('div', { 'class': 'ispt-muted' }, this.events().length ? _('No such events in this period.') : _('No events yet.')),
			/* cut without a word, a whole day looked like its last hour */
			list.length > TL_MAX
				? E('div', { 'class': 'ispt-muted' }, _('Only the newest %d of %d entries are shown – choose a shorter period, or download the timeline.').format(TL_MAX, list.length))
				: ''
		]);
	},

	/* ---- actions */
	renderActions: function() {
		var self = this, r = (this.last && this.last[0]) || {};
		return E('div', { 'class': 'ispt-actions' }, [
			E('button', { 'class': 'cbi-button cbi-button-action', 'click': ui.createHandlerFn(this, 'exportSamples') }, _('Download measurements (CSV)')),
			E('button', { 'class': 'cbi-button cbi-button-action', 'click': ui.createHandlerFn(this, 'exportEvents') }, _('Download timeline (CSV)')),
			/* (without a state there is no card with the probable cause) */
			r.state ? '' : E('button', { 'class': 'cbi-button cbi-button-action', 'title': _('Summary of the selected period for your ISP; print it or save it as PDF.'),
				'click': function() { self.reportDialog(); } }, _('Report for the ISP')),
			r.enabled ? E('button', { 'class': 'cbi-button',
				'title': _('You are about to re-plug cables or change settings: the next minutes are not counted as faults and send no notifications.'),
				'click': ui.createHandlerFn(this, 'showMaint') }, [ E('span', { 'class': 'ispt-i tools', 'aria-hidden': 'true' }), _('Working on the network') ]) : '',
			/* away from the downloads: what is cleared is gone */
			E('span', { 'class': 'end' }, [
				r.enabled ? E('button', { 'class': 'cbi-button', 'click': ui.createHandlerFn(this, 'toggleEnabled', false) }, _('Turn monitoring off')) : '',
				E('button', { 'class': 'cbi-button cbi-button-negative', 'click': function() { self.confirmClear(); } }, _('Clear logs'))
			])
		]);
	},

	renderFooter: function(st) {
		var bits = [];
		bits.push(st.data && st.data.link ? _('Data kept in %s (survives a reboot)').format(st.data.link) : _('Data kept in RAM (lost on reboot)'));
		if (st.self && st.self.cpu != null)
			bits.push(E('span', { 'title': selfTitle(st.self) }, _('Tester itself: CPU %s%% · RAM %s').format(fmtPct(st.self.total), fmtKB(st.self.rss_total))));
		if (st.role && st.role.role === 'ap') bits.push(_('role: access point'));
		if (st.wan && st.wan.trace)
			bits.push(st.wan.trace.tool ? _('path snapshot at a loss: %s%s').format(st.wan.trace.tool,
				st.wan.trace.running ? ' (' + _('running now') + ')' : '')
				: E('span', { 'class': 'ispt-warn-text' }, _('path snapshot at a loss: no traceroute / mtr on the router')));
		if (st.peer) {
			var pe = st.peer, perr = {
				no_key: _('no key set (at least 8 characters)'),
				bad_host: _('the address of the main router is not a valid IPv4 address'),
				no_digest: _('the ucode-mod-digest package is missing'),
				no_socket_module: _('the ucode-mod-socket package is missing'),
				socket: _('cannot open a socket'),
				bind: _('UDP port %d is in use').format(pe.port),
				no_ack: _('no answer – check the address, the key and that the main router receives'),
				same_name: _('the second router (%s) has the same host name as this one (%s): its events are refused – change one of them in System → System').format(pe.same_addr || '?', st.host || '?')
			}[pe.err];
			if (pe.role === 'send') {
				bits.push(E('span', { 'class': perr ? 'ispt-warn-text' : '' }, perr ? _('sending events to %s: %s').format(pe.host, perr)
					: !pe.last_ack ? _('sending events to %s (waiting for the first confirmation)').format(pe.host)
					: _('sending events to %s (last confirmed %s ago%s)').format(pe.host, fmtDur(rnow() - pe.last_ack),
						pe.pending ? ', ' + _('%d waiting').format(pe.pending) : '')));
				/* the main router was away for so long that the outbox overflowed */
				if (pe.dropped)
					bits.push(E('span', { 'class': 'ispt-warn-text' }, _('%d older events never reached the main router (the queue was full)').format(pe.dropped)));
			}
			else
				bits.push(E('span', { 'class': perr ? 'ispt-warn-text' : '' }, perr ? _('receiving events: %s').format(perr)
					: _('receiving events of the second router on UDP port %d').format(pe.port)));
			if (pe.bad && pe.bad_ts && rnow() - pe.bad_ts < 3600)
				bits.push(E('span', { 'class': 'ispt-warn-text' }, _('%d messages with a wrong key (last from %s)').format(pe.bad, pe.bad_addr || '?')));
		}
		if (st.notify) {
			var n = st.notify, failed = n.last_fail > (n.last_ok || 0);
			var need = { no_token: _('the bot token is missing'), no_chat: _('the chat ID is missing'), no_url: _('the address (URL) is missing or not valid') }[n.need];
			bits.push(need ? E('span', { 'class': 'ispt-warn-text' }, _('notifications cannot be sent: %s').format(need)) : !n.fetch ? _('notifications: uclient-fetch / wget missing')
				: failed ? _('notifications: last attempt failed %s ago (%d waiting)').format(fmtDur(rnow() - n.last_fail), n.pending)
				: n.last_ok ? _('notifications: last sent %s ago').format(fmtDur(rnow() - n.last_ok))
				: _('notifications: nothing sent yet'));
		}
		var parts = [];
		bits.forEach(function(b, i) { if (i) parts.push(' · '); parts.push(b); });
		return E('div', { 'class': 'ispt-muted', 'style': 'font-size:max(12px,.85em)' }, parts);
	},

	exportSamples: function() {
		var st = this.last && this.last[0] && this.last[0].state;
		var keep = (st && st.csv_keep_s) || 86400;
		return fs.read_direct('/tmp/isp-tester/samples.csv').then(function(data) {
			return fs.read_direct('/tmp/isp-tester/samples.prev.csv').catch(function() { return ''; }).then(function(prev) {
				var j = joinSamples(prev, data, keep, rnow());
				downloadSum('isp-tester-samples-' + stamp() + '.csv', samplesCsv(j.csv));
				/* the measurements from before the columns last changed (a ping
				 * target or a port added): their own file */
				if (j.other)
					downloadSum('isp-tester-samples-' + stamp() + '-previous.csv', samplesCsv(j.other));
			});
		}).catch(function(e) {
			ui.addNotification(null, E('p', _('Unable to read measurements: %s').format(e.message)), 'error');
		});
	},

	/* the whole timeline, read as a file: over ubus (rpcd "events" with no
	 * limit) a long one (up to 20000 entries, megabytes) is larger than a ubus
	 * message may be, and the download failed without a word */
	exportEvents: function() {
		var self = this;
		/* the newest ones read again too: they win over the file (mergeEvents) */
		return Promise.all([ this.refreshSlow(), callEvents(200, '') ]).then(function(d) {
			self.last = [ self.last[0], d[1] ];
			var lines = [ EVENT_COLS ], me = self.hostName();
			self.events().slice().reverse().forEach(function(e) {
				lines.push(eventRow(e, me));
			});
			downloadSum('isp-tester-events-' + stamp() + '.csv', lines.join('\n') + '\n');
		}).catch(function(e) {
			/* (as for the measurements: it failed without a word) */
			ui.addNotification(null, E('p', _('Unable to read the timeline: %s').format(e.message)), 'error');
		});
	},

	toggleEnabled: function(on) {
		var self = this;
		/* (the state asked for after it fails: the switch has worked, the next
		 * poll shows it) */
		return callSetEnabled(on).then(function() {
			return self.refreshNow();
		}).catch(function(e) {
			ui.addNotification(null, E('p', _('Unable to change monitoring state: %s').format(e.message)), 'error');
		});
	},

	confirmClear: function() {
		var self = this;
		ui.showModal(_('Clear logs'), [
			E('p', _('This deletes the timeline, charts and CSV measurements. Download them first if you need them for your ISP.')),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Cancel')), ' ',
				E('button', { 'class': 'cbi-button cbi-button-negative', 'click': function() {
					ui.hideModal();
					return callClear().then(function(r) {
						if (!r || !r.result) throw new Error('');
						/* drop the cached full timeline / 24 h history so old entries do not linger */
						self.allEvents = [];
						self.minHist = null;
						ui.addNotification(null, E('p', r.done ? _('Logs cleared.') : _('Logs will be cleared within one interval.')), 'info');
						if (r.done) {
							LAST_ST = LAST_EV = null;
							LAST_MT = 0;
							return Promise.all([ callStatus(), callEvents(200, '') ]).then(function(d) { self.last = d; self.redraw(); }, function() {});
						}
					}).catch(function(e) {
						ui.addNotification(null, E('p', _('Could not clear the logs.') + ' ' + e.message), 'error');
					});
				} }, _('Clear'))
			])
		]);
	},

	/* ---- assembly */
	redraw: function() {
		if (!this.root || !this.last) return;
		var res = this.last[0];
		var st = res.state;
		var w = this.win();

		var parts = [ this.renderBanner(res) ];
		if (st) parts.push(this.renderMaint(st), this.renderClock(st), this.renderRestarts(st), this.renderAsk(st));

		if (st) {
			parts.splice(1, 0, this.renderOutage(st));
			parts.push(this.renderDiagnosis(st, w));
			parts.push(E('div', { 'class': 'ispt-cards' }, [ this.renderWan(st), this.renderIptv(st), this.renderPorts(st) ].concat(this.renderPeers(st))));
			parts.push(this.renderCharts(st, w));
			parts.push(this.renderHours(w));
		}
		parts.push(this.renderTimeline(w));
		parts.push(this.renderActions());
		if (st) parts.push(this.renderFooter(st));

		/* everything is built anew every 5 s: who is on the page with the
		 * keyboard stays on the same button */
		var back = focusKey(this.root);
		dom.content(this.root, parts);
		if (back) focusBack(this.root, back);
		this.say();
	},

	/* the state for a screen reader: once when it changes, not every 5 s */
	say: function() {
		if (!this.live) return;
		var big = this.root.querySelector('.ispt-banner div.big'), sub = this.root.querySelector('.ispt-banner .sub.say');
		var t = (big ? big.textContent : '') + (sub ? ': ' + sub.textContent : '');
		if (t !== this.said) this.live.textContent = this.said = t;
	},

	/* ---- why the Internet is gone, directly under the banner */
	outFmt: function() {
		var st = this.last && this.last[0] && this.last[0].state;
		return { time: fmtShort, dur: fmtDur, num: num, now: rnow, peer: ((st && st.peers && st.peers.list) || []).some(function(p) { return p.online; }), side: function(id) { return id ? diagnose.causeSide(id, 'P') : 'info'; },
			save: function(name, text) { download(name, text, 'text/plain'); } };
	},

	renderOutage: function(st) {
		var self = this;
		/* (all is well: the card is on the Tests tab) */
		if (!st.outage || !st.outage.now) return '';
		return outage.renderCard(st.outage, this.outData, this.outKeep, this.outFmt(), function() { self.redraw(); });
	},

	refreshOutage: function() {
		var self = this, st = this.last && this.last[0] && this.last[0].state;
		if (!st || !st.outage) return Promise.resolve();
		return outage.load().then(function(r) { if (r && r.list) self.outData = r; }).catch(function() {});
	},

	refreshSlow: function() {
		var self = this;
		return Promise.all([ readJson('/tmp/isp-tester/events.json'), readJson('/tmp/isp-tester/history.json'), this.refreshOutage(), readJson('/tmp/isp-tester/lab.wins.json'),
			callProof().catch(function() { return null; }) ]).then(function(d) {
			if (d[4] && d[4].state) self.proofData = d[4].state;
			if (d[3] !== undefined) self.labLog = d[3];
			if (Array.isArray(d[0])) self.allEvents = d[0];
			/* (gone after "Clear logs", also one asked for in another tab: the old
			 * chart stayed until the page was opened again. A read that failed -
			 * Wi-Fi lost for a moment, uhttpd restarting - is not "gone": the
			 * charts were "Collecting data…" for the next half minute) */
			if (d[1] !== undefined) self.minHist = (d[1] && d[1].t) ? d[1] : null;
		});
	},

	render: function(data) {
		var self = this, ticks = 0, lost = 0, hover = 0;
		this.hiddenTicks = 0;
		this.last = [ data[0], data[1] ];
		if (Array.isArray(data[2])) this.allEvents = data[2];
		if (data[3] && data[3].t) this.minHist = data[3];
		this.labLog = data[4];
		this.root = E('div');
		this.live = E('div', { 'class': 'ispt-sr', 'role': 'status' });

		this.redraw();
		this.refreshOutage().then(function() { self.redraw(); });

		poll.add(function() {
			/* a page in a background tab: every 30 s instead of every 5 */
			if (document.hidden && ++self.hiddenTicks % 6 !== 0) return Promise.resolve();
			var slow = (++ticks % 6 === 0) ? self.refreshSlow() : Promise.resolve();
			return Promise.all([ callStatus(), callEvents(200, ''), slow ]).then(function(d) {
				lost = 0;
				self.last = [ d[0], d[1] ];
				/* do not re-render while the user hovers a chart (tooltip would jump) -
				 * for a minute at most: a mouse left there, or a tap on a phone (it
				 * never "leaves"), kept the old state on the page for good */
				if (self.root.querySelector('.ispt-tip:not([style*="none"])') && ++hover < 12) return;
				hover = 0;
				self.redraw();
			}, function() {
				/* the router cannot be reached at all (it restarts, the cable is
				 * out): the call fails instead of coming back empty, and the page
				 * went on with "Everything works, updated 3 s ago" */
				if (++lost < 3) return;
				self.last = [ { failed: true, enabled: null }, self.last[1] ];
				self.redraw();
			});
		}, 5);

		/* the charts follow the width of the page (a phone that is turned) */
		var late = null, fit = function() {
			if (self.chartW && self.root.clientWidth && Math.abs(chartWidth(self.root) - self.chartW) > 8) self.redraw();
		};
		window.addEventListener('resize', function() { window.clearTimeout(late); late = window.setTimeout(fit, 200); });
		window.setTimeout(fit, 0);

		/* the setup wizard is offered until it was run or skipped */
		var setup = E('div');
		wizard.banner().then(function(b) { if (b) setup.appendChild(b); });

		return E([], [
			E('style', {}, style.CSS + '\n' + outage.CSS + '\n' + CSS),
			E('h2', {}, _('ISP Tester')),
			E('div', { 'class': 'cbi-map-descr' }, _('Watches the Internet connection, IPTV stream and switch ports, and records every problem with a timestamp – so you have proof when you call your ISP.')),
			setup,
			this.live,
			this.root
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
