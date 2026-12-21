'use strict';

/* parsers of command output and log lines (lib/parsers.uc) */

import { eq, ok, done } from './t.uc';
import { urlenc, trace_parse_mtr, trace_parse_tr, trace_judge, median, sfp_dbm, sfp_parse, sfp_median,
	cd_parse_val, parse_log_line, uniq_list } from '../../root/usr/share/isp-tester/lib/parsers.uc';
import { log_udp_line, cable_parse } from '../../root/usr/share/isp-tester/lib/parsers.uc';
import { parse_stats, counters } from '../../root/usr/share/isp-tester/lib/portdrv.uc';

/* ---- urlenc */
eq('urlenc plain', urlenc('abc-XYZ_09.~'), 'abc-XYZ_09.~');
eq('urlenc space/specials', urlenc('a b&c=d/ł'), 'a%20b%26c%3Dd%2F%C5%82');
eq('urlenc empty', urlenc(''), '');

/* ---- mtr -r */
let mtr = `Start: 2026-11-23T10:00:00+0100
HOST: router                      Loss%   Snt   Last   Avg  Best  Wrst StDev
  1.|-- 192.0.2.1                 0.0%    10    1.1   1.2   1.0   1.5   0.1
  2.|-- ???                      100.0    10    0.0   0.0   0.0   0.0   0.0
  3.|-- 198.51.100.7             30.0%    10    9.9  10.4   9.1  12.0   0.8
  4.|-- 203.0.113.9              30.0%    10   15.1  15.3  14.9  16.0   0.3
`;
let hops = trace_parse_mtr(mtr);
eq('mtr hop count', length(hops), 4);
eq('mtr hop 1', hops[0], { n: 1, ip: '192.0.2.1', loss: 0, avg: 1.2 });
eq('mtr unknown hop', hops[1], { n: 2, ip: null, loss: 100, avg: null });
eq('mtr hop 3', hops[2], { n: 3, ip: '198.51.100.7', loss: 30, avg: 10.4 });
eq('mtr null input', trace_parse_mtr(null), []);

/* ---- busybox traceroute */
let tr = ` 1  192.0.2.1  0.912 ms  0.801 ms  0.790 ms
 2  * * *
 3  198.51.100.7  10.1 ms  *  10.3 ms
traceroute: some note
`;
hops = trace_parse_tr(tr);
eq('tr hop count', length(hops), 3);
eq('tr hop 1', hops[0], { n: 1, ip: '192.0.2.1', loss: 0, avg: 0.8 });
eq('tr silent hop', hops[1], { n: 2, ip: null, loss: 100, avg: null });
eq('tr hop 3 one lost', hops[2], { n: 3, ip: '198.51.100.7', loss: 33, avg: 10.2 });
eq('tr ipv6 hop', trace_parse_tr(' 1  2001:db8::1  1.0 ms  1.0 ms  1.0 ms')[0].ip, '2001:db8::1');

/* ---- where the loss starts */
eq('judge empty', trace_judge([]).first_bad, null);
let j = trace_judge([
	{ n: 1, ip: '192.0.2.1', loss: 0 },
	{ n: 2, ip: null, loss: 100 },
	{ n: 3, ip: '198.51.100.7', loss: 30 },
	{ n: 4, ip: '203.0.113.9', loss: 30 }
]);
eq('judge first bad skips the silent hop', [ j.first_bad, j.bad_ip ], [ 3, '198.51.100.7' ]);
eq('judge last good', [ j.last_good, j.good_ip ], [ 1, '192.0.2.1' ]);
eq('judge dest loss', j.dest_loss, 30);
j = trace_judge([ { n: 1, ip: '192.0.2.1', loss: 0 }, { n: 2, ip: '198.51.100.7', loss: 60 }, { n: 3, ip: '203.0.113.9', loss: 0 } ]);
eq('judge loss over at the end: nothing to blame', j.first_bad, null);
j = trace_judge([ { n: 1, ip: '192.0.2.1', loss: 50 }, { n: 2, ip: '203.0.113.9', loss: 50 } ]);
eq('judge loss from the first hop', [ j.first_bad, j.last_good ], [ 1, null ]);

/* ---- median */
eq('median empty', median([]), null);
eq('median odd', median([ 3, 1, 2 ]), 2);
eq('median even is not integer division', median([ 1, 2 ]), 1.5);
let a = [ 3, 1, 2 ];
median(a);
eq('median does not sort the input', a, [ 3, 1, 2 ]);
eq('sfp_median rounds', sfp_median([ -2.6666, -2.3333 ]), -2.5);

/* ---- ethtool -m */
eq('dbm', sfp_dbm('0.5412 mW / -2.67 dBm'), -2.67);
eq('dbm -inf', sfp_dbm('0.0000 mW / -inf dBm'), null);
let s = sfp_parse(`	Identifier                                : 0x03 (SFP)
	Laser output power                        : 1.1220 mW / 0.50 dBm
	Receiver signal average optical power     : 0.0501 mW / -13.00 dBm
	Module temperature                        : 45.50 degrees C / 113.90 degrees F
	Module voltage                            : 3.2800 V
	Laser bias current                        : 12.300 mA
	Laser rx power low alarm                  : Off
	Laser rx power low warning                : On
`);
eq('sfp values', [ s.tx, s.rx, s.temp, s.vcc, s.bias, s.has_rx ], [ 0.5, -13, 45.5, 3.28, 12.3, true ]);
eq('sfp flags only On', s.flags, [ 'Laser rx power low warning' ]);
eq('sfp no module data', sfp_parse('Cannot get module EEPROM information').has_rx, false);

/* ---- collectd values */
eq('cd number', cd_parse_val(' 12.5 '), 12.5);
eq('cd nan', cd_parse_val('nan'), null);
eq('cd -nan', cd_parse_val('-NaN'), null);
eq('cd U', cd_parse_val('U'), null);
eq('cd empty', cd_parse_val(null), null);
eq('cd garbage', cd_parse_val('abc'), null);

/* ---- logread lines (TZ=UTC in run.sh) */
let l = parse_log_line('Thu Nov 19 16:41:01 2026 daemon.notice pppd[1234]: PPP session is 7');
eq('log prog/pid/prio', [ l?.prog, l?.pid, l?.prio, l?.msg ], [ 'pppd', 1234, 'notice', 'PPP session is 7' ]);
eq('log ts', l?.ts, 1795106461);
l = parse_log_line('Mon Nov 23 09:05:07 2026 kern.warn kernel: [ 1234.567890] br-lan: port 2(lan2) entered disabled state');
eq('log kernel stamp removed', [ l?.prog, l?.pid, l?.msg ], [ 'kernel', null, 'br-lan: port 2(lan2) entered disabled state' ]);
l = parse_log_line('Mon Nov  2 09:05:07 2026 daemon.info dnsmasq-dhcp[3]: DHCPACK(br-lan)');
eq('log single-digit day', l?.prog, 'dnsmasq-dhcp');
eq('log not a log line', parse_log_line('garbage'), null);
eq('log bad month', parse_log_line('Mon Foo 23 09:05:07 2026 daemon.info x: y'), null);

/* ---- uniq_list */
eq('uniq keeps order, drops null', uniq_list([ 'b', 'a', null, 'b', 'c', 'a' ]), [ 'b', 'a', 'c' ]);

/* the switch chip's own byte counters of a port (ethtool -S), per driver
 * (the rest of the driver table: test_portdrv.uc) */
function hw(id, text) { let c = counters(id, parse_stats(text), null); return c ? { rx: c.rx_bytes, tx: c.tx_bytes } : null; }
let mt = 'NIC statistics:\n     tx_packets: 12\n     tx_bytes: 3400\n     rx_packets: 9\n     rx_bytes: 1200\n     TxDrop: 0\n     TxBytes: 912345678\n     RxBytes: 4567890\n';
eq('mt7530: the chip\'s bytes, not the CPU\'s', hw('mt7530', mt), { rx: 4567890, tx: 912345678 });
eq('qca8k', hw('qca8k', '     RxGoodByte: 55\n     TxByte: 66\n'), { rx: 55, tx: 66 });
eq('mv88e6xxx', hw('mv88e6xxx', '     in_good_octets: 7\n     out_octets: 8\n'), { rx: 7, tx: 8 });
eq('only the software counters: none', hw('mt7530', '     tx_bytes: 1\n     rx_bytes: 2\n'), { rx: null, tx: null });
eq('nothing', parse_stats(null), null);

/* ---- logread -f -t -u -r: a datagram turned into logread's printed line */
let ul = log_udp_line('<30>Nov 23 09:05:07 [1763885107.123] pppd[123]: No response to 4 echo-requests');
let pl = parse_log_line(ul);
eq('UDP log line: program, pid, message', [ pl.prog, pl.pid, pl.msg, pl.prio ], [ 'pppd', 123, 'No response to 4 echo-requests', 'info' ]);
eq('UDP log line: the exact time', pl.ts, 1763885107);
let kl = parse_log_line(log_udp_line('<3>Nov 23 09:05:07 [1763885107.000] kernel: [12345.678901] NETDEV WATCHDOG: eth1 timed out\n'));
eq('UDP kernel line', [ kl.prog, kl.msg ], [ 'kernel', 'NETDEV WATCHDOG: eth1 timed out' ]);
eq('not a log datagram', log_udp_line('hello'), null);
ok('a Sunday is a weekday name too', match(log_udp_line('<30>Dec 20 14:05:07 [1797771907.000] x: y'), /^Sun Dec 20 /));

/* ---- ethtool --cable-test */
let ct = cable_parse('Cable test started for device lan1.\nCable test completed for device lan1.\nPair A code OK\nPair B code OK\nPair C code Open Circuit\nPair C, fault length: 2.40m\nPair D code Short within Pair\nPair D, fault length: 15.20m\n');
eq('cable test: pairs', ct.pairs, [ { pair: 'A', code: 'OK', len: null }, { pair: 'B', code: 'OK', len: null },
	{ pair: 'C', code: 'Open Circuit', len: 2.4 }, { pair: 'D', code: 'Short within Pair', len: 15.2 } ]);
ok('cable test: done, not all OK', ct.done && !ct.ok);
ok('cable test: all OK', cable_parse('Cable test completed for device lan1.\nPair A code OK\nPair B code OK\n').ok);
let cerr = cable_parse('netlink error: Operation not supported\n');
eq('cable test: the PHY cannot', [ cerr.ok, cerr.err, length(cerr.pairs) ], [ false, 'netlink error: Operation not supported', 0 ]);

ok('cable test: the PHY cannot = not supported', cerr.unsup);
ok('cable test: the driver cannot = not supported', cable_parse('netlink error: PHY driver does not support cable testing\nnetlink error: Operation not supported\n').unsup);
ok('cable test: another refusal is not "not supported"', !cable_parse('netlink error: Network is down\n').unsup && !ct.unsup);

/* ethtool 6.15 says how it was measured, on both lines */
let cs = cable_parse('Cable test started for device lan1.\nCable test completed for device lan1.\nPair A code OK, source: TDR\nPair B code OK, source: TDR\n');
ok('cable test with the source: all OK', cs.ok && cs.pairs[0].code == 'OK');
eq('cable test with the source: a fault and its distance', cable_parse('Cable test completed for device lan1.\nPair C code Open Circuit, source: TDR\nPair C, fault length: 2.40m, source: TDR\n').pairs,
	[ { pair: 'C', code: 'Open Circuit', len: 2.4 } ]);

/* ---- what a program run by netifd says is logged by netifd */
let nl = parse_log_line('Sun Nov 23 09:05:07 2025 daemon.notice netifd: wan (1234): udhcpc: lease lost, entering init state');
eq('netifd: the program, its interface and message', [ nl?.prog, nl?.iface, nl?.pid, nl?.msg ], [ 'udhcpc', 'wan', 1234, 'lease lost, entering init state' ]);
nl = parse_log_line("Sun Nov 23 09:05:07 2025 daemon.notice netifd: Interface 'wan' is now down");
eq('netifd itself: as it is', [ nl?.prog, nl?.iface, nl?.msg ], [ 'netifd', null, "Interface 'wan' is now down" ]);

done('test_parsers');
