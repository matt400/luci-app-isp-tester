'use strict';

/* the port of the ISP and its silence (lib/uplink.uc), the lease of the WAN
 * (wanlease.uc), the home's connections (lanview.uc), the masking (mask.uc) */

import * as fs from 'fs';
import { eq, ok, done } from './t.uc';
import { uplink_init, up, gp, uplink_second, vlan_dev, pick_uplink, uplink_put, uplink_quiet, hashed, RING_MIN } from '../../root/usr/share/isp-tester/lib/uplink.uc';
import { lease, lease_init, lease_line, lease_tick, lease_sig, lease_out, lease_netifd } from '../../root/usr/share/isp-tester/lib/wanlease.uc';
import { lan, lan_init, lan_judge, ct_count, is_private } from '../../root/usr/share/isp-tester/lib/lanview.uc';
import { mask_new, mask_text } from '../../root/usr/share/isp-tester/lib/mask.uc';
import { common_part, end_of } from '../../root/usr/share/isp-tester/lib/path.uc';
import { changed } from '../../root/usr/share/isp-tester/lib/netstate.uc';

let evs = [], emit = (lvl, area, src, type, d, ts) => push(evs, { lvl, src, type, d, ts });
global.ISPT_SKIP = 0;

/* ---- which port */
eq('a VLAN by its name', vlan_dev('br-lan.10'), { base: 'br-lan', vid: 10 });
eq('no VLAN', vlan_dev('eth1'), null);
uplink_init({ cfg: { iptv: {} }, emit, tv_bytes: () => null, tv_there: () => true });
eq('the only port of the VLAN', pick_uplink([ 'eth1' ]), 'eth1');
eq('two that could be it: not guessed', pick_uplink([ 'no1', 'no2' ]), null);

/* ---- silence */
let feed = (n, port, wan, tv) => { for (let i = 0; i < n; i++) { global.ISPT_SKIP += 10; uplink_put({ port, wan, tv }); } };
feed(3, 34000, 20000, 14000);
feed(3, 0, 0, 0);
eq('no hour to compare with: not known', uplink_quiet(true).st, null);
up.r = { port: [], wan: [], tv: [] }; up.low = { port: 0, wan: 0, tv: 0 };
feed(RING_MIN + 5, 34000, 20000, 14000);
eq('traffic', uplink_quiet(true).st, 'none');
feed(1, 0, 0, 0);
eq('one empty sample is no silence', uplink_quiet(true).st, 'none');
feed(1, 0, 0, 0);
eq('all of them', uplink_quiet(true).st, 'all');
feed(3, 1300, 0, 1300); feed(6, 0, 0, 0);
eq('single frames end no silence', uplink_quiet(true).st, 'all');
feed(18, 1500, 0, 1500);
eq('a little of the TV all the time: only the Internet is gone', uplink_quiet(true).st, 'wan');
eq('the silence did not become the usual', length(filter(up.r.port, (v) => v < 5000)), 0);
feed(20, 1200000, 0, 1190000);
eq('the TV is back, the Internet is not', uplink_quiet(true).st, 'wan');
feed(3, 1300000, 60000, 1190000);
eq('all back', uplink_quiet(true).st, 'none');
feed(20, 60000, 60000, 0);
eq('nobody watches: no silence of the ISP', uplink_quiet(false).st, 'none');
eq('somebody asked for a channel', uplink_quiet(true).st, 'tv');
up.r = { port: [], wan: [], tv: [] }; up.quiet = { port: null, wan: null, tv: null }; up.low = { port: 0, wan: 0, tv: 0 }; up.tvz = [];
feed(40, 900, 800, null); feed(6, 700, 600, null);
eq('a line that never has much is not silent with a little less', uplink_quiet(false).st, 'none');
/* offloaded: the WAN's own device counts nothing of it */
up.r = { port: [], wan: [], tv: [] };
uplink_put({ port: 5000000, wan: 0, tv: 1000000 });
eq('what the offload hides is the Internet\'s', up.last.wan, 4000000);

/* ---- a pause between two pings */
up.dev = 'none0';
let c = 0, sec = (n, add) => { for (let i = 0; i < n; i++) { global.ISPT_SKIP++; c += add; uplink_second(() => c); } };
evs = [];
sec(40, 500); sec(4, 0); sec(2, 500);
eq('4 s without a byte in steady traffic', map(evs, (e) => [ e.type, e.d.secs ]), [ [ 'uplink_gap', 4 ] ]);
global.ISPT_SKIP += 400; evs = [];
sec(5, 500); sec(4, 0); sec(5, 500); sec(3, 0); sec(2, 500);
eq('traffic with holes: nothing said', evs, []);

ok('a token, not the address', match(hashed('02:00:00:00:00:01'), /^[0-9a-f]{16}$/) && hashed('a') == hashed('A') && hashed('a') != hashed('b'));

/* ---- the lease */
lease_init({ emit, log_since: () => time() - 90000 });
let T = time() + global.ISPT_SKIP, line = (ago, msg) => lease_line({ ts: time() + global.ISPT_SKIP - ago, msg }, false);
evs = [];
line(80000, 'broadcasting discover');
line(80000, 'lease of 192.0.2.50 obtained from 192.0.2.1, lease time 86400');
line(36800, 'sending renew to server 192.0.2.1');
line(36799, 'lease of 192.0.2.50 obtained from 192.0.2.1, lease time 86400');
lease_tick('dhcp');
eq('renewed in time: nothing said', [ evs, lease_sig().renew, lease_sig().lease_ok ], [ [], 'ok', true ]);
global.ISPT_SKIP += 7000;
line(300, 'sending renew to server 192.0.2.1');
lease_tick('dhcp'); lease_tick('dhcp');
eq('no answer: once', map(evs, (e) => e.d.why), [ 'noreply' ]);
line(200, 'lease lost, entering init state');
line(190, 'broadcasting discover');
line(180, 'lease of 192.0.2.50 obtained from 192.0.2.1, lease time 86400');
eq('ignored, asked anew it got one', [ lease_sig().renew, lease_sig().discover ], [ 'noreply', 'ok' ]);
evs = [];
global.ISPT_SKIP += 43200 + 700;
lease_tick('dhcp');
eq('did not even ask', map(evs, (e) => e.d.why), [ 'notry' ]);
evs = [];
line(0, 'lease of 192.0.2.50 obtained from 192.0.2.1, lease time 86400');
lease_init({ emit, log_since: () => time() + global.ISPT_SKIP - 100 });
global.ISPT_SKIP += 44500;
lease_tick('dhcp');
eq('the log begins later than that: not known', [ evs, lease_out().st, lease_sig().renew ], [ [], 'unknown', null ]);
line(0, 'received DHCP NAK');
eq('refused', [ evs[0].d.why, lease_sig().renew ], [ 'nak', 'nak' ]);
lease_tick('static');
eq('a fixed address: does not apply', [ lease_out(), lease_sig() ], [ { st: 'na' }, {} ]);

/* ---- the devices at home */
ok('addresses of the home and of the Internet', is_private('192.168.1.2') && is_private('100.64.0.1') && !is_private('192.0.2.1') && !is_private('172.32.0.1'));
let ct = (state, src, dst, port, flags) => `ipv4     2 tcp      6 110 ${state}src=${src} dst=${dst} sport=${port} dport=443 ${flags ?? ''}src=${dst} dst=198.51.100.9 sport=443 dport=${port} mark=0 use=2`;
let syn = (src, dst, port) => ct('SYN_SENT ', src, dst, port, '[UNREPLIED] ');
let r = ct_count(join('\n', [ syn('192.168.1.2', '198.51.100.1', 1), syn('192.168.1.3', '198.51.100.2', 2), syn('192.168.1.2', '192.168.1.9', 3),
	ct('ESTABLISHED ', '192.168.1.4', '198.51.100.3', 4), ct('', '192.168.1.4', '198.51.100.3', 5, '[OFFLOAD] '), syn('192.168.1.1', '198.51.100.4', 6) ]), {}, { '192.168.1.1': true });
eq('tries, hosts, those that work, offloaded', [ r.tries, r.hosts, r.ok, r.off ], [ 2, 2, 2, 1 ]);
evs = []; lan_init({ emit });
let bad = { tries: 6, hosts: 3, ok: 0, off: 0, bad: { a: 3, b: 3 }, good: {} }, step = (x, w) => { global.ISPT_SKIP += 30; lan_judge(x, w); };
step(bad, true); step(bad, false); step(bad, false);
eq('the router has no Internet either: not this', evs, []);
step(bad, true); step(bad, true); step(bad, true);
eq('a minute of it', [ map(evs, (e) => e.type), lan.last.who ], [ [ 'lan_noinet' ], 'many' ]);
ok('no address in the entry', !match(sprintf('%J', evs), /[0-9]+\.[0-9]+\.[0-9]/));
step({ ...bad, tries: 0, hosts: 0, bad: {} }, true);
eq('a quiet home shows nothing', length(evs), 1);
step({ ...bad, tries: 1, ok: 4, good: { a: true } }, true);
eq('works again', evs[1].type, 'lan_noinet_ok');
evs = [];
step({ tries: 9, hosts: 1, ok: 0, off: 0, bad: { a: 9 }, good: {} }, true); step({ tries: 9, hosts: 1, ok: 0, off: 0, bad: { a: 9 }, good: {} }, true); step({ tries: 9, hosts: 1, ok: 0, off: 0, bad: { a: 9 }, good: {} }, true);
eq('one server that does not answer is no alarm', evs, []);
let one = { tries: 9, hosts: 4, ok: 5, off: 0, bad: { a: 9 }, good: { b: true } };
step(one, true); step(one, true); step(one, true);
eq('one broken device is no alarm', evs, []);

/* ---- the way */
let H = (...l) => map(l, (ip, i) => ({ n: i + 1, ip }));
eq('what both ways share', common_part(H('g', 'a', 'b', 'x', 't1'), H('g', 'a', 'b', 'y', 't2')), 3);
eq('ends inside it', end_of(H('g', 'a', 'b', 'x', 't1'), H('g', 'a', null, null), 3), 'isp');
eq('ends beyond it', end_of(H('g', 'a', 'b', 'x', 't1'), H('g', 'a', 'b', null), 3), 'beyond');
eq('no healthy one to compare with', end_of(null, H('g'), 3), null);
eq('what changed at the ISP', changed({ gw_mac: '1', dhcp: '2', lldp: '3' }, { gw_mac: '9', dhcp: '2' }), [ 'gw_mac' ]);

/* ---- nothing that names anybody */
let t = mask_text(mask_new(), 'default via 192.0.2.1 dev br-lan.10\n192.0.2.1 dev br-lan.10 lladdr aa:bb:cc:dd:ee:01 REACHABLE\nvlan 10 vid 20 "vlan": 20\n2001:db8::5 fe80::1\n[12:30:15] kernel 6.12.87 up\nuser joe@isp hostname box');
ok('addresses, MACs, VLANs, names are gone', !match(t, /192\.0|aa:bb|2001|fe80|\.10[^0-9]|joe|box| 10| 20/));
ok('the same one has the same name', index(t, 'default via IP1 dev br-lan.V1\nIP1 dev br-lan.V1 lladdr MAC1') == 0);
ok('times and versions stay', index(t, '[12:30:15] kernel 6.12.87 up') > 0);

done('uplink, lease, home, masking');
