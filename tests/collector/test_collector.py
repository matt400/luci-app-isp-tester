#!/usr/bin/env python3
"""The collector itself, run for a few seconds on a simulated router:
a fake /sys/class/net, a fake ethtool that prints captured outputs
(tests/fixtures/ethtool), a JSON config instead of UCI. Checks the events
and the state it writes. Needs ucode with the uloop module (ULOOP_SUPPORT).

    UCODE="ucode -L <modules>" python3 tests/collector/test_collector.py
"""
import json
import os
import shlex
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = os.path.normpath(os.path.join(os.path.dirname(__file__), '..', '..'))
COLLECTOR = os.path.join(ROOT, 'root/usr/share/isp-tester/collector.uc')
FX = os.path.join(ROOT, 'tests/fixtures/ethtool')
UCODE = shlex.split(os.environ.get('UCODE', 'ucode'))
STAT_KEYS = ['rx_bytes', 'tx_bytes', 'rx_packets', 'tx_packets', 'rx_errors', 'tx_errors', 'rx_dropped',
	'tx_dropped', 'rx_crc_errors', 'rx_frame_errors', 'rx_fifo_errors', 'rx_missed_errors', 'multicast', 'collisions']

ETHTOOL = r'''#!/bin/sh
# answers from files: <dir>/<args with spaces as _>
D=$(dirname "$0")/answers
echo "$*" >> "$(dirname "$0")/calls"
f="$D/$(echo "$*" | tr ' ' '_')"
[ -f "$f" ] && exec cat "$f"
exit 1
'''


def have_uloop():
	try:
		r = subprocess.run(UCODE + ['-e', 'require("uloop")'], capture_output=True, timeout=10)
		return r.returncode == 0
	except OSError:
		return False


class Sim:
	"""a fake router: ports, ethtool answers, config"""

	def __init__(self):
		self.dir = tempfile.mkdtemp(prefix='ispt-sim-')
		self.sys = os.path.join(self.dir, 'sys')
		for d in ('sys', 'run', 'var', 'dev', 'bin/answers', 'stub'):
			os.makedirs(os.path.join(self.dir, d), exist_ok=True)
		self.eth = os.path.join(self.dir, 'bin/ethtool')
		with open(self.eth, 'w') as f:
			f.write(ETHTOOL)
		os.chmod(self.eth, 0o755)
		self.cfg = {'interval': 2, 'wan': {'enabled': False}, 'iptv': {'enabled': False},
			'system': {'enabled': False}, 'logread': False, 'ports': []}

	def port(self, dev, dsa=False, up=True, speed=100, duplex='full', label='', expect_up=True, **stats):
		p = os.path.join(self.sys, dev)
		os.makedirs(os.path.join(p, 'statistics'), exist_ok=True)
		for k in STAT_KEYS:
			self.write(f'{dev}/statistics/{k}', stats.get(k, 0))
		self.link(dev, up)
		self.write(f'{dev}/speed', speed)
		self.write(f'{dev}/duplex', duplex)
		self.write(f'{dev}/carrier_changes', 1)
		self.write(f'{dev}/ifindex', 5 if dsa else 2)
		self.write(f'{dev}/iflink', 2)
		if dsa:
			self.write(f'{dev}/phys_switch_id', '00000000')
		os.makedirs(os.path.join(self.dir, 'dev', dev), exist_ok=True)
		if not os.path.lexists(os.path.join(p, 'device')):
			os.symlink(os.path.join(self.dir, 'dev', dev), os.path.join(p, 'device'))
		self.cfg['ports'].append({'device': dev, 'label': label, 'expect_up': expect_up})

	def write(self, rel, v):
		with open(os.path.join(self.sys, rel), 'w') as f:
			f.write(f'{v}\n')

	def link(self, dev, up):
		self.write(f'{dev}/carrier', 1 if up else 0)
		self.write(f'{dev}/operstate', 'up' if up else 'down')

	def answer(self, args, text=None, fixture=None):
		if fixture:
			with open(os.path.join(FX, fixture)) as f:
				text = f.read()
		with open(os.path.join(self.dir, 'bin/answers', args.replace(' ', '_')), 'w') as f:
			f.write(text)

	def calls(self):
		try:
			with open(os.path.join(self.dir, 'bin/calls')) as f:
				return f.read().splitlines()
		except OSError:
			return []

	def tool(self, name, script):
		"""a fake command (tc, logread...) in the simulation's bin"""
		path = os.path.join(self.dir, 'bin', name)
		with open(path, 'w') as f:
			f.write('#!/bin/sh\n' + script)
		os.chmod(path, 0o755)
		return path

	def start(self, osrelease='6.12.112', env=None):
		with open(os.path.join(self.dir, 'cfg.json'), 'w') as f:
			json.dump(self.cfg, f)
		e = dict(os.environ, ISP_TESTER_CONFIG=os.path.join(self.dir, 'cfg.json'), ISP_TESTER_SYSNET=self.sys,
			ISP_TESTER_RUNDIR=os.path.join(self.dir, 'run'), ISP_TESTER_VARDIR=os.path.join(self.dir, 'var'),
			ISP_TESTER_ETHTOOL=self.eth, ISP_TESTER_BRIDGE='/bin/false', ISP_TESTER_LOGREAD='/bin/true',
			ISP_TESTER_WATCHDOG='60', ISP_TESTER_OSRELEASE=osrelease)
		e.update(env or {})
		self.proc = subprocess.Popen(UCODE + ['-L', os.path.join(self.dir, 'stub'), COLLECTOR],
			cwd=os.path.dirname(COLLECTOR), env=e, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

	def wait(self, secs):
		time.sleep(secs)

	def stop(self):
		self.proc.terminate()
		out, _ = self.proc.communicate(timeout=10)
		self.log = out.decode(errors='replace')
		return self.log

	def events(self):
		with open(os.path.join(self.dir, 'run/events.json')) as f:
			return [e for e in json.load(f) if e['type'] not in ('monitor_start', 'router_reboot', 'data_gap')]

	def state(self):
		with open(os.path.join(self.dir, 'var/state.json')) as f:
			return json.load(f)

	def close(self):
		shutil.rmtree(self.dir, ignore_errors=True)


@unittest.skipUnless(have_uloop(), 'ucode without the uloop module')
class TestPorts(unittest.TestCase):

	def setUp(self):
		self.s = Sim()

	def tearDown(self):
		if getattr(self.s, 'proc', None) and self.s.proc.poll() is None:
			self.s.stop()
		self.s.close()

	def types(self):
		return [e['type'] for e in self.s.events()]

	def test_crc_of_a_dsa_port_comes_from_the_chip(self):
		"""mt7531 on 6.12: sysfs rx_crc_errors stays 0, RxCrcErr grows"""
		s = self.s
		s.port('lan2', dsa=True, label='decoder')
		s.answer('-i lan2', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan2', fixture='mt7531-6.12-lan-decoder.txt')
		s.start()
		s.wait(3)
		s.answer('-S lan2', fixture='mt7531-6.12-lan-decoder-2.txt')
		s.wait(4)
		log = s.stop()
		ev = {e['type']: e for e in s.events()}
		self.assertIn('errors', ev, log)
		self.assertEqual((ev['errors']['d']['crc'], ev['errors']['d']['err']), (2, 3))
		self.assertEqual(ev['port_pause']['d']['rx'], 3)
		p = s.state()['ports']['list'][0]
		self.assertEqual(p['counters']['drv'], 'mt7530')
		self.assertFalse(p['counters']['sysfs'])
		self.assertEqual(p['totals']['rx_crc_errors'], 2)

	def test_no_ethtool_no_data_not_zero(self):
		"""a DSA port without the ethtool package: errors are no data"""
		s = self.s
		s.port('lan2', dsa=True)
		s.start(env={'ISP_TESTER_ETHTOOL': '/bin/false'})
		s.wait(5)
		s.stop()
		p = s.state()['ports']['list'][0]
		self.assertIsNone(p['totals']['rx_crc_errors'])
		self.assertIsNone(p['crc'])
		self.assertEqual(p['counters']['need'], 'ethtool')

	def test_one_ethtool_call_per_port_per_tick(self):
		s = self.s
		s.port('lan2', dsa=True)
		s.answer('-i lan2', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan2', fixture='mt7531-6.12-lan-decoder.txt')
		s.start()
		s.wait(7.5)
		s.stop()
		reads = [c for c in s.calls() if c == '-S lan2']
		with open(os.path.join(s.dir, 'run/samples.csv')) as f:
			ticks = len(f.read().splitlines())     # rows + the first tick without a row
		# one per tick, plus the probe
		self.assertLessEqual(len(reads), ticks + 1, s.calls())

	def test_unused_port_no_events(self):
		"""no link and no traffic since boot: no "link down" at start"""
		s = self.s
		s.port('lan4', dsa=True, up=False)
		s.answer('-i lan4', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan4', 'NIC statistics:\n     TxBytes: 0\n     RxBytes: 0\n     RxCrcErr: 0\n     RxIngressDrop: 0\n')
		s.start()
		s.wait(5)
		s.stop()
		self.assertEqual(self.types(), [])
		self.assertTrue(s.state()['ports']['list'][0].get('unused'))

	def test_used_port_down_is_still_a_fault(self):
		s = self.s
		s.port('lan4', dsa=True, up=False)
		s.answer('-i lan4', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan4', fixture='mt7531-6.12-lan-decoder.txt')
		s.start()
		s.wait(4)
		s.stop()
		self.assertEqual(self.types(), ['link_down'])

	def test_duplex_mismatch(self):
		s = self.s
		s.port('lan3', dsa=True)
		s.answer('-i lan3', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan3', fixture='mt7531-6.12-lan-decoder-2.txt')
		s.answer('lan3', 'Settings for lan3:\n\tSpeed: 100Mb/s\n\tDuplex: Full\n\tAuto-negotiation: off\n')
		s.start()
		s.wait(4)
		s.answer('-S lan3', fixture='mt7531-6.12-lan-collisions.txt')
		s.wait(4)
		s.stop()
		t = self.types()
		self.assertIn('autoneg_off', t)
		self.assertIn('duplex_mismatch', t)

	def test_cable_test_is_no_fault(self):
		"""a cable test from the web UI takes the link down: logged as the test"""
		s = self.s
		s.port('lan2', dsa=True)
		s.answer('-i lan2', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan2', fixture='mt7531-6.12-lan-decoder.txt')
		s.start()
		s.wait(3)
		var = os.path.join(s.dir, 'var')
		with open(os.path.join(var, 'cable_test.json'), 'w') as f:
			json.dump({'state': 'running', 'ts': int(time.time()), 'dev': 'lan2'}, f)
		s.link('lan2', False)
		s.wait(2.5)
		with open(os.path.join(var, 'cable_test.out'), 'w') as f:
			f.write('Cable test started for device lan2.\nCable test completed for device lan2.\n'
				'Pair A code OK\nPair B code Open Circuit\nPair B, fault length: 3.20m\n')
		with open(os.path.join(var, 'cable_test.rc'), 'w') as f:
			f.write('0\n')
		s.link('lan2', True)
		s.wait(4)
		s.stop()
		ev = s.events()
		down = [e for e in ev if e['type'] == 'link_down']
		self.assertEqual([(e['lvl'], e['d'].get('ctest')) for e in down], [('info', 1)], ev)
		ct = [e for e in ev if e['type'] == 'cable_test']
		self.assertEqual(len(ct), 1, ev)
		self.assertEqual(ct[0]['lvl'], 'warn')
		self.assertEqual(ct[0]['d']['pairs'][1], {'pair': 'B', 'code': 'Open Circuit', 'len': 3.2})
		with open(os.path.join(var, 'cable_test.res')) as f:
			self.assertFalse(json.load(f)['ok'])

	def test_half_duplex_and_speed(self):
		s = self.s
		s.port('eth1', speed=100, duplex='half')
		s.cfg['ports'][0]['expect_speed'] = 1000
		s.answer('-i eth1', fixture='ethtool-i-mtk.txt')
		s.answer('-S eth1', fixture='mtk-eth1.txt')
		s.start()
		s.wait(6)
		s.stop()
		t = self.types()
		self.assertIn('duplex_half', t)
		self.assertIn('speed_low', t)


@unittest.skipUnless(have_uloop(), 'ucode without the uloop module')
class TestWan(unittest.TestCase):

	def setUp(self):
		self.s = Sim()

	def tearDown(self):
		if getattr(self.s, 'proc', None) and self.s.proc.poll() is None:
			self.s.stop()
		self.s.close()

	def test_qdisc_drops(self):
		"""the WAN device's own queue (SQM cake) dropping packets"""
		s = self.s
		s.port('eth1', speed=1000)
		s.cfg['ports'] = []
		s.cfg['wan'] = {'enabled': True, 'device': 'eth1', 'interface': ''}
		s.answer('-i eth1', fixture='ethtool-i-mtk.txt')
		s.answer('-S eth1', fixture='mtk-eth1.txt')
		cnt = os.path.join(s.dir, 'drops')
		with open(cnt, 'w') as f:
			f.write('1000')
		tc = s.tool('tc', f'''d=$(cat {cnt}); echo $((d + 100)) > {cnt}
echo "qdisc cake 8007: root refcnt 2 bandwidth 95Mbit"
echo " Sent 1203311990 bytes 9921102 pkt (dropped $d, overlimits 55012 requeues 0)"
echo " backlog 3028b 2p requeues 0"
''')
		s.start(env={'ISP_TESTER_TC': tc})
		s.wait(7)
		s.stop()
		ev = [e for e in s.events() if e['type'] == 'qdisc_drops']
		self.assertEqual(len(ev), 1, s.events())
		self.assertEqual(ev[0]['lvl'], 'info')
		self.assertGreaterEqual(ev[0]['d']['n'], 100)
		q = s.state()['wan']['qdisc']
		self.assertEqual(q['list'][0]['kind'], 'cake')


if __name__ == '__main__':
	unittest.main(verbosity=2)
