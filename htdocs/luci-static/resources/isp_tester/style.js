'use strict';
'require baseclass';

/*
 * The look the pages share: the colours of the states for both modes of the
 * theme, one card, one chip, one set of icons. A page puts style.CSS before
 * its own rules; the modules (outage, nettest, …) only use the names.
 *
 *   --ispt-ok/warn/fail/off     a filled area, with its --ispt-on-… text
 *   --ispt-…-line               borders, icons and charts (3:1 or more)
 *   --ispt-…-text               coloured text (4.5:1 or more)
 *
 * No text under 12 px: LuCI's own is 13 px, .75em of it cannot be read.
 */

/* an icon as a mask: it takes the colour given, in both modes */
function mask(inner) {
	var u = 'url("data:image/svg+xml,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#000" stroke-linecap="round" stroke-linejoin="round">' + inner + '</svg>')
		.replace(/'/g, '%27') + '") center/contain no-repeat';
	return '-webkit-mask:' + u + ';mask:' + u;
}

var ICON = {
	ok:    '<path d="M4 12.5l5 5L20 6.5" stroke-width="3.5"/>',
	fail:  '<path d="M6 6l12 12M18 6L6 18" stroke-width="3.5"/>',
	/* the "!" is cut out of the triangle */
	warn:  '<path d="M12 2.8L22.6 21H1.4ZM10.8 8.6v6.6h2.4V8.6ZM10.7 16.7v2.4h2.6v-2.4Z" fill="#000" fill-rule="evenodd" stroke="none"/>',
	info:  '<path d="M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20ZM10.7 10.4h2.6v7h-2.6ZM10.7 6.4h2.6v2.5h-2.6Z" fill="#000" fill-rule="evenodd" stroke="none"/>',
	flag:  '<path d="M5 22V3" stroke-width="2.5"/><path d="M5 4h14l-4 5l4 5H5Z" fill="#000" stroke-width="1.5"/>',
	tools: '<path d="M4.5 19.5L13 11" stroke-width="4.5"/><path d="M20.5 8a5 5 0 1 1-4.5-4.5" stroke-width="3.5"/>'
};

var DARK = '[data-darkmode="true"]';

var CSS = [
	':root{--ispt-ok:#1e7d3c;--ispt-on-ok:#fff;--ispt-warn:#f0ad4e;--ispt-on-warn:#222;--ispt-fail:#b3261e;--ispt-on-fail:#fff;--ispt-off:#666;--ispt-on-off:#fff;--ispt-accent:#2b6ca3;' +
		'--ispt-ok-line:#1e7d3c;--ispt-warn-line:#c27800;--ispt-fail-line:#c5362d;--ispt-off-line:#8a8a8a;--ispt-info-line:#3b82c4;' +
		'--ispt-ok-text:#1e7d3c;--ispt-warn-text:#8a5300;--ispt-fail-text:#b3261e;' +
		'--ispt-border:rgba(128,128,128,.35);--ispt-rule:rgba(128,128,128,.2)}',
	':root' + DARK + '{--ispt-ok-line:#3fa75f;--ispt-warn-line:#e0a100;--ispt-fail-line:#e5635c;' +
		'--ispt-ok-text:#7bd394;--ispt-warn-text:#f0ad4e;--ispt-fail-text:#ff8a80}',

	/* the state as an icon: its shape says it too, not only the colour */
	'.ispt-dot,.ispt-i{display:inline-block;flex:none}',
	'.ispt-dot{width:.8em;height:.8em;vertical-align:middle;margin-right:.35em;border-radius:50%;background:var(--ispt-off-line)}',
	'.ispt-dot.big{width:2em;height:2em;margin:0}',
	'.ispt-dot.ispt-ok{border-radius:0;background:var(--ispt-ok-line);' + mask(ICON.ok) + '}',
	'.ispt-dot.ispt-warn{border-radius:0;background:var(--ispt-warn-line);' + mask(ICON.warn) + '}',
	'.ispt-dot.ispt-fail{border-radius:0;background:var(--ispt-fail-line);' + mask(ICON.fail) + '}',
	'.ispt-dot.ispt-info{border-radius:0;background:var(--ispt-info-line);' + mask(ICON.info) + '}',
	'.ispt-i{width:1.1em;height:1.1em;vertical-align:-.2em;margin-right:.35em;background:currentColor}',
	'.ispt-i.warn{' + mask(ICON.warn) + '}.ispt-i.flag{' + mask(ICON.flag) + '}.ispt-i.tools{' + mask(ICON.tools) + '}',

	'.ispt-chip{display:inline-block;flex:none;font-size:max(12px,.85em);font-weight:600;line-height:1.5;border-radius:1em;padding:.1em .7em;white-space:nowrap;background:rgba(128,128,128,.2)}',
	'.ispt-chip.ok,.ispt-chip.excluded,.ispt-chip.PASS,.ispt-chip.better{background:var(--ispt-ok);color:var(--ispt-on-ok)}',
	'.ispt-chip.warn,.ispt-chip.likely,.ispt-chip.DEGRADED,.ispt-chip.worse,.ispt-chip.mid{background:var(--ispt-warn);color:var(--ispt-on-warn)}',
	'.ispt-chip.fail,.ispt-chip.problem,.ispt-chip.confirmed,.ispt-chip.REGRESS,.ispt-chip.bad,.ispt-chip.high{background:var(--ispt-fail);color:var(--ispt-on-fail)}',
	'.ispt-chip.unknown{background:var(--ispt-off);color:var(--ispt-on-off)}',

	/* one box for a card, an outage and a conclusion; its left edge says the state */
	'.ispt-card,.ispt-out,.ispt-main{border:1px solid var(--ispt-border);border-radius:8px;padding:var(--p,.8em) 1em;line-height:1.45}',
	'.ispt-l,.ispt-out,.ispt-main,.ispt-card.PASS,.ispt-card.DEGRADED,.ispt-card.REGRESS,.ispt-card.ABORTED,.ispt-card.LITTLE{border-left:5px solid var(--ispt-off-line)}',
	'.ispt-l.l-ok,.ispt-out.l-ok,.ispt-main.none,.ispt-card.PASS{border-left-color:var(--ispt-ok-line)}',
	'.ispt-l.l-warn,.ispt-out.l-warn,.ispt-main.found,.ispt-card.DEGRADED{border-left-color:var(--ispt-warn-line)}',
	'.ispt-l.l-fail,.ispt-out.l-fail,.ispt-main.isp,.ispt-main.router,.ispt-main.home,.ispt-card.REGRESS{border-left-color:var(--ispt-fail-line)}',
	'.ispt-card.LITTLE{border-left-color:var(--ispt-info-line)}',
	'.ispt-card>h3{margin:0 0 .5em;padding:0;border:0;font-size:1.15em}',

	'.ispt-actions{display:flex;gap:.5em;flex-wrap:wrap;margin:1em 0}',
	'.ispt-sub{font-size:max(12px,.92em);opacity:.85;line-height:1.45;overflow-wrap:anywhere}',
	'.ispt-muted{opacity:.8}',
	'.ispt-warn-text{color:var(--ispt-fail-text);font-weight:600}',
	/* LuCI greys the text of every list: these lists are the message */
	'.ispt-sub li,.ispt-diag li,.ispt-reasons li,.ispt-card li,.ispt-out li,.ispt-main li,.ispt-vnotes li{color:inherit}',
	/* for a screen reader only */
	'.ispt-sr{position:absolute;width:1px;height:1px;margin:-1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap}',
	'@media (prefers-reduced-motion:reduce){.ispt-pulse{animation:none!important}}'
].join('\n');

return baseclass.extend({ CSS: CSS });
