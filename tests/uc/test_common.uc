'use strict';

/* validators and helpers (lib/common.uc) and the messages (lib/messages.uc) */

import { eq, ok, done } from './t.uc';
import { num, bool, aslist, valid_host, valid_dev, valid_group, valid_ip, mc_ignored, round, worst, is_collector, write_atomic, cut_text, hyst_low, hyst_high }
	from '../../root/usr/share/isp-tester/lib/common.uc';
import { MSG, GAP_WHY_EN, GAP_WHY_PL, MARK_EN, MARK_PL, dur_txt, event_text, event_msg, tstamp_off }
	from '../../root/usr/share/isp-tester/lib/messages.uc';

/* ---- the time of a samples.csv row carries its UTC offset */
eq('tstamp_off UTC', tstamp_off(0), '1970-01-01 00:00:00+00:00');
for (let x in [ [ 'CET-1', '1970-01-01 01:00:00+01:00' ], [ 'EST5', '1969-12-31 19:00:00-05:00' ], [ 'IST-5:30', '1970-01-01 05:30:00+05:30' ] ]) {
	let p = require('fs').popen(`TZ=${x[0]} ${getenv('UCODE') || 'ucode'} -L '${getenv('PWD')}/tests/uc/stub/*.uc' -e 'import { tstamp_off } from "${getenv('PWD')}/root/usr/share/isp-tester/lib/messages.uc"; print(tstamp_off(0));'`);
	eq(`tstamp_off ${x[0]}`, p?.read('all'), x[1]);
	p?.close();
}

/* ---- num / bool / aslist */
eq('num', num('12.5', 0), 12.5);
eq('num empty -> default', num('', 7), 7);
eq('num null -> default', num(null, 7), 7);
eq('num garbage -> default', num('x', 7), 7);
eq('num zero is a value', num('0', 7), 0);
eq('bool 1/on/true/yes', [ bool('1'), bool('on'), bool('true'), bool('yes'), bool(true), bool(1) ], [ true, true, true, true, true, true ]);
eq('bool 0/off', [ bool('0'), bool('off'), bool('no') ], [ false, false, false ]);
eq('bool empty -> default', bool('', true), true);
eq('aslist', [ aslist(null), aslist('a'), aslist([ 'a', 'b' ]) ], [ [], [ 'a' ], [ 'a', 'b' ] ]);

/* ---- what may go into a command line */
ok('host name', valid_host('example.com'));
ok('host ipv6', valid_host('2001:db8::1'));
ok('host no shell chars', !valid_host('a.com;reboot'));
ok('host no spaces', !valid_host('a b'));
ok('host not empty', !valid_host(''));
ok('host not a number', !valid_host(5));
ok('dev', valid_dev('lan1') && valid_dev('br-lan.387') && valid_dev('eth0@if3'));
ok('dev no slash', !valid_dev('../etc'));
ok('dev no $()', !valid_dev('$(id)'));
ok('dev length', !valid_dev('a' + sprintf('%032d', 0)));
ok('group', valid_group('239.1.1.1') && valid_group('224.0.0.1'));
ok('group not unicast', !valid_group('192.0.2.1'));
ok('group not 240+', !valid_group('240.0.0.1'));
ok('group octets', !valid_group('239.256.1.1'));
ok('group no suffix', !valid_group('239.1.1.1 or 1'));
ok('ip', valid_ip('192.0.2.1'));
ok('ip octets', !valid_ip('192.0.2.256'));
ok('ip no names', !valid_ip('router.lan'));

/* ---- groups that are no channel */
ok('ignored link-local', mc_ignored('224.0.0.22'));
ok('ignored ssdp', mc_ignored('239.255.255.250'));
ok('ignored slp', mc_ignored('239.255.255.253'));
ok('ignored ipv6 link', mc_ignored('ff02::fb'));
ok('ignored empty', mc_ignored(null));
ok('channel kept', !mc_ignored('239.1.1.1'));

/* ---- round / worst */
eq('round', round(2.345, 2), 2.35);
eq('round negative', round(-2.5, 0), -3);
eq('round null', round(null, 1), null);
eq('worst', [ worst('ok', 'warn'), worst('err', 'warn'), worst('info', 'ok') ], [ 'warn', 'err', 'info' ]);

/* ---- messages: both languages say the same things */
function specs(f) {
	let out = [];
	for (let m in (match(f, /%[-+ 0#]*[0-9]*(\.[0-9]+)?[dsfJ%]/g) ?? [])) push(out, m[0]);
	return out;
}
let en = MSG.en, pl = MSG.pl;
eq('MSG pl has every en key', filter(keys(en), (k) => !(k in pl)), []);
eq('MSG en has every pl key', filter(keys(pl), (k) => !(k in en)), []);
let bad = [];
for (let k in en)
	if (k in pl && sprintf('%J', specs(en[k])) != sprintf('%J', specs(pl[k])))
		push(bad, `${k}: ${join(' ', specs(en[k]))} / ${join(' ', specs(pl[k]))}`);
eq('MSG same format specifiers in en and pl', bad, []);
eq('GAP_WHY keys', sort(keys(GAP_WHY_PL)), sort(keys(GAP_WHY_EN)));
eq('MARK keys', sort(keys(MARK_PL)), sort(keys(MARK_EN)));

/* every message can be built from an event without data (no crash, no "%s" left) */
let broken = [];
for (let lang in [ 'en', 'pl' ])
	for (let k in MSG[lang]) {
		let s;
		try { s = event_text({ type: k, area: 'wan', src: 'x', d: {} }, lang); }
		catch (e) { push(broken, `${lang}.${k}: ${e}`); continue; }
		if (type(s) != 'string' || s == '') push(broken, `${lang}.${k}: empty`);
	}
eq('event_text works for every type', broken, []);

/* ---- durations */
eq('dur s', dur_txt(59), '59s');
eq('dur m', dur_txt(61), '1m01s');
eq('dur h', dur_txt(3725), '1h02m');
eq('dur null', dur_txt(null), '0s');

/* ---- is_collector: only ucode running the collector, not a process that
 * names its path (an editor, a grep, a shell) */
eq('collector started by procd', is_collector('/usr/bin/ucode\0/usr/share/isp-tester/collector.uc\0'), true);
eq('collector with options', is_collector('ucode\0-L\0/x\0./root/usr/share/isp-tester/collector.uc\0'), true);
eq('an editor of it', is_collector('vi\0/usr/share/isp-tester/collector.uc\0'), false);
eq('a shell naming it', is_collector('/bin/sh\0-c\0ucode /usr/share/isp-tester/collector.uc\0'), false);
eq('ucode running something else', is_collector('/usr/bin/ucode\0/usr/share/isp-tester/querier-gen.uc\0'), false);
eq('no command line (kernel thread)', is_collector(''), false);
eq('process gone', is_collector(null), false);

/* ---- write_atomic: a write that fails leaves no part of it behind */
{
	let fs = require('fs'), d = fs.realpath('/tmp') + `/ispt-wa-${time()}`;
	fs.mkdir(d);
	/* /dev/full: every write says "no space left" */
	fs.symlink('/dev/full', `${d}/x.json.tmp`);
	fs.writefile(`${d}/x.json`, 'old');
	eq('no room: said so, the old file stays', [ !!write_atomic(`${d}/x.json`, 'new'), fs.readfile(`${d}/x.json`) ], [ false, 'old' ]);
	eq('no room: nothing left behind', fs.lstat(`${d}/x.json.tmp`), null);
	ok('room again: written', write_atomic(`${d}/x.json`, 'new') && fs.readfile(`${d}/x.json`) == 'new');
	fs.unlink(`${d}/x.json`);
	fs.rmdir(d);
}

/* ---- a freeze explained by the router's own port: no cable in the message */
{
	let m = (d) => event_msg({ type: 'stream_stall', area: 'iptv', src: 'stream', d }, 'en');
	ok('CRC errors: the cable', index(m({ who: 'link', link_why: 'crc' }), 'cable') >= 0);
	ok('receive buffer full: the router, not the cable', index(m({ who: 'link', link_why: 'overflow' }), 'cable') < 0 && index(m({ who: 'link', link_why: 'overflow' }), 'the router') >= 0);
	ok('the main router\'s verdict the same', index(m({ mw: 'link', mlink_why: 'pause' }), 'cable') < 0);
}

/* ---- cut by bytes, never inside a character: invalid UTF-8 blocked Telegram */
eq('cut_text: a letter that does not fit is left out whole', cut_text('zażółć', 4), 'zaż');
eq('cut_text: not half of it', cut_text('zażółć', 5), 'zaż');
eq('cut_text: short enough', [ cut_text('ół', 4), cut_text(null, 5), cut_text('abc', 2) ], [ 'ół', '', 'ab' ]);

/* ---- a warning can always end */
eq('hysteresis: the usual limits as before', [ hyst_low(90, 10), hyst_high(10, 5), hyst_low(80, 5) ], [ 80, 15, 75 ]);
ok('a limit near 0 / 100 can be left', hyst_low(10, 10) > 0 && hyst_low(5, 5) > 0 && hyst_high(97, 5) < 100);

/* ---- the texts of notifications */
let count = (s, x) => length(split(s, x)) - 1;
for (let x in [ [ 'stream_jitter', { df: 300, secs: 2, of: 5 } ], [ 'join_slow', { ms: 5000 } ], [ 'port_stall', { port: 'lan2' } ],
	[ 'igmp_noanswer', { n: 1, limit: 260 } ], [ 'tr290', { prio: 1, pat: 1, pmt: 0 } ] ])
	eq(`${x[0]}: the channel once`, count(event_msg({ type: x[0], area: 'iptv', src: 'iptv', d: { ch: 'Test TV', grp: '239.1.1.1', ...x[1] } }, 'en'), 'Test TV'), 1);
for (let l in [ 'en', 'pl' ]) {
	let m = event_msg({ type: 'ts_errors', src: 'quality', d: { ch: 'Test TV', grp: '239.1.1.1', cc: 0, lost: 0, tei: 0, gaps: 0, gap: 900 } }, l);
	ok(`only a pause: says so, no "~0 packets" (${l})`, index(m, '900 ms') >= 0 && index(m, '~0') < 0);
	ok(`a new channel that never started did not "come back" (${l})`,
		event_msg({ type: 'stream_lost', src: 'iptv', d: { after: 60, zap: 1 } }, l) != event_msg({ type: 'stream_lost', src: 'iptv', d: { after: 60 } }, l));
	ok(`IPv6 up for the first time (${l})`,
		event_msg({ type: 'v6_if_up', src: 'ipv6', d: { iface: 'wan6', dur: 40, first: true } }, l) == event_msg({ type: 'v6_if_up', src: 'ipv6', d: { iface: 'wan6', dur: 90, first: true } }, l));
}

done('test_common');
