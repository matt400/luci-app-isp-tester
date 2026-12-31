#!/usr/bin/env python3
"""The collector itself, run for a few seconds on a simulated router:
a fake /sys/class/net, a fake ethtool that prints captured outputs
(tests/fixtures/ethtool), a JSON config instead of UCI. Checks the events
and the state it writes. Needs ucode with the uloop module (ULOOP_SUPPORT).

    UCODE="ucode -L <modules>" python3 tests/collector/test_collector.py
"""
import contextlib
import fcntl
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

BOOT = 0.25        # s, see Sim.booted()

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


@contextlib.contextmanager
def loading():
	"""as many collectors load at a time as there are processors: dozens at once
	(tests/par.py) kept those already running from their ticks"""
	n = os.cpu_count() or 1
	files = [open(os.path.join(tempfile.gettempdir(), f'ispt-load-{os.getuid()}.{i}'), 'w') for i in range(n)]
	try:
		while True:
			for f in files:
				try:
					fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
				except OSError:
					continue
				yield
				return
			time.sleep(0.02)
	finally:
		for f in files:      # (closing gives the lock back)
			f.close()


class Sim:
	"""a fake router: ports, ethtool answers, config"""

	def __init__(self):
		self.dir = tempfile.mkdtemp(prefix='ispt-sim-')
		self.sys = os.path.join(self.dir, 'sys')
		for d in ('sys', 'run', 'var', 'dev', 'bin/answers', 'stub', 'proc'):
			os.makedirs(os.path.join(self.dir, d), exist_ok=True)
		# the host's /proc, but a router up for a day: a CI runner booted a
		# minute ago would put the collector in the router's start period,
		# where the link mode is not judged
		self.proc_dir = os.path.join(self.dir, 'proc')
		for n in ('loadavg', 'meminfo', 'net', 'self', 'stat', 'sys'):
			os.symlink(os.path.join('/proc', n), os.path.join(self.proc_dir, n))
		with open(os.path.join(self.proc_dir, 'uptime'), 'w') as f:
			f.write('86400.00 80000.00\n')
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

	def put_file(self, path, text):
		"""at once: the collector never reads a file half written"""
		tmp = os.path.join(self.dir, 'new')
		with open(tmp, 'w') as f:
			f.write(text)
		os.rename(tmp, path)

	def write(self, rel, v):
		self.put_file(os.path.join(self.sys, rel), f'{v}\n')

	def link(self, dev, up):
		self.write(f'{dev}/carrier', 1 if up else 0)
		self.write(f'{dev}/operstate', 'up' if up else 'down')

	def answer(self, args, text=None, fixture=None):
		if fixture:
			with open(os.path.join(FX, fixture)) as f:
				text = f.read()
		self.put_file(os.path.join(self.dir, 'bin/answers', args.replace(' ', '_')), text)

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
			ISP_TESTER_WATCHDOG='60', ISP_TESTER_ETC=os.path.join(self.dir, 'etc'), ISP_TESTER_OSRELEASE=osrelease, ISP_TESTER_PROC=self.proc_dir)
		e.update(env or {})
		with loading():
			self.proc = subprocess.Popen(UCODE + ['-L', os.path.join(self.dir, 'stub'), COLLECTOR],
				cwd=os.path.dirname(COLLECTOR), env=e, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
			self.booted()

	def booted(self):
		"""until the collector is in its main loop, where its first tick is 1 s
		away. Many tests run at once: loading it may take much longer than on an
		idle machine, and the waits below count from here"""
		end = time.time() + 20
		while time.time() < end and self.proc.poll() is None:
			try:
				with open(f'/proc/{self.proc.pid}/wchan') as f:
					w = f.read()
			except OSError:
				w = ''
			if 'poll' in w:
				break
			if w in ('', '0') and time.time() > end - 19:     # (this kernel does not tell)
				break
			time.sleep(0.01)
		# (as if it had started BOOT ago: a wait of whole or half seconds ends
		# as far as possible from a tick, never together with it)
		self.due = time.time() - BOOT
		self.first = time.time()

	def wait(self, secs):
		"""counted from the end of the last wait: the ticks do not shift against
		what the test does, however busy the machine is"""
		now = time.time()
		if now - self.due > 0.5:
			self.due = now
		self.due += secs
		time.sleep(max(0, self.due - now))
		# the first one includes the first tick, however long its commands took:
		# what the test changes next is compared with what that tick read
		if self.first and secs >= 2:
			st, end = os.path.join(self.dir, 'var/state.json'), time.time() + 10
			while time.time() < end and self.proc.poll() is None and not (os.path.exists(st) and os.path.getmtime(st) >= self.first):
				time.sleep(0.02)
			self.first = None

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

	def test_timeline_version_fits_rpcd(self):
		"""rpcd takes an integer argument of 32 bits only: a larger version made
		every poll of the overview fail; it still grows over a restart"""
		s = Sim()
		try:
			s.port('lan1')
			p = os.path.join(s.dir, 'var/events.recent.json')
			vers = []
			for _ in range(2):
				s.start()
				s.wait(4)
				s.stop()
				with open(p) as f:
					vers.append(json.load(f)['ver'])
			self.assertLess(vers[1], 2 ** 31)
			self.assertGreater(vers[1], vers[0])
		finally:
			s.stop() if s.proc.poll() is None else None
			shutil.rmtree(s.dir, ignore_errors=True)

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

	def uptime(self, secs):
		with open(os.path.join(self.s.proc_dir, 'uptime'), 'w') as f:
			f.write(f'{secs}.00 10.00\n')

	def test_flaps_of_the_routers_start_kept_apart(self):
		"""the ports negotiating while the router starts are no flaps of the
		port: shown apart (boot_flaps), also after the collector restarts"""
		s = self.s
		s.port('lan1')
		s.write('lan1/carrier_changes', 3)
		self.uptime(60)
		s.start()
		s.wait(3)
		tot = s.state()['ports']['list'][0]['totals']
		self.assertEqual((tot['carrier_changes'], tot['boot_flaps']), (0, 3))
		self.assertTrue(s.state()['ports']['su'])
		# the start is over (300 s), then one real flap (down and up)
		self.uptime(400)
		s.wait(2.5)
		s.write('lan1/carrier_changes', 5)
		s.wait(2.5)
		st = s.state()['ports']
		self.assertEqual((st['list'][0]['totals']['carrier_changes'], st['list'][0]['totals']['boot_flaps']), (2, 3))
		self.assertIsNone(st['su'])
		self.assertIsInstance(st['boot'], int)
		s.stop()
		# a restart of the collector in the same boot (settings saved)
		s.start()
		s.wait(3)
		s.stop()
		tot = s.state()['ports']['list'][0]['totals']
		self.assertEqual((tot['carrier_changes'], tot['boot_flaps']), (2, 3), s.log)
		# and saved once more within a minute, before the next sign of life
		s.start()
		s.wait(3)
		s.stop()
		tot = s.state()['ports']['list'][0]['totals']
		self.assertEqual((tot['carrier_changes'], tot['boot_flaps']), (2, 3), s.log)

	def test_flaps_without_the_start_all_counted(self):
		"""a run that did not start with the router and found nothing saved"""
		s = self.s
		s.port('lan1')
		s.write('lan1/carrier_changes', 3)
		s.start()
		s.wait(3)
		s.stop()
		tot = s.state()['ports']['list'][0]['totals']
		self.assertEqual((tot['carrier_changes'], tot['boot_flaps']), (3, None))

	def test_used_port_down_is_still_a_fault(self):
		s = self.s
		s.port('lan4', dsa=True, up=False)
		s.answer('-i lan4', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan4', fixture='mt7531-6.12-lan-decoder.txt')
		s.start()
		s.wait(4)
		s.stop()
		self.assertEqual(self.types(), ['link_down'])

	def test_port_down_at_start_comes_back(self):
		"""its loss was logged at the start: coming up is "back", a recovery"""
		s = self.s
		s.port('eth1', up=False, rx_bytes=1000)
		s.start()
		s.wait(3)
		s.link('eth1', True)
		s.wait(3)
		s.stop()
		up = [e for e in s.events() if e['type'] == 'link_up']
		self.assertEqual([(e['lvl'], e['d'].get('first')) for e in up], [('warn', None)], s.events())

	def test_ethtool_gives_nothing_once_is_no_error(self):
		"""mtk_eth_soc: sysfs rx_errors counts bad checksums, no line errors -
		also in an interval in which ethtool did not answer"""
		s = self.s
		s.port('eth1', speed=1000, rx_crc_errors=7)   # as in the fixture
		s.answer('-i eth1', fixture='ethtool-i-mtk.txt')
		s.answer('-S eth1', fixture='mtk-eth1.txt')
		s.start()
		s.wait(3)
		a = os.path.join(s.dir, 'bin/answers/-S_eth1')
		os.rename(a, a + '.off')
		s.write('eth1/statistics/rx_errors', 40)
		s.wait(3)
		os.rename(a + '.off', a)
		s.write('eth1/statistics/rx_errors', 80)
		s.wait(3)
		s.stop()
		self.assertEqual([e for e in s.events() if e['type'] == 'errors'], [])

	def test_crc_errors_sysfs_does_not_have(self):
		"""mvneta never fills rx_crc_errors, mt7530 (6.16+) not rx_errors: the
		number of errors and the CRC ones agree in the log and the totals"""
		s = self.s
		s.cfg['interval'] = 3          # (room for a slow first reading of two ports)
		s.port('eth1', speed=1000)
		s.answer('-i eth1', 'driver: mvneta\n')
		s.answer('-S eth1', 'NIC statistics:\n     bad_crc_event: 0\n     good_fc_received: 0\n')
		s.port('lan1', dsa=True)
		s.answer('-i lan1', 'driver: dsa\n')
		mt = 'NIC statistics:\n     TxDrop: 0\n     TxCrcErr: 0\n     RxCrcErr: %d\n     RxIngressDrop: 0\n'
		s.answer('-S lan1', mt % 0)
		s.start(osrelease='6.16.2')
		s.wait(3)
		s.answer('-S eth1', 'NIC statistics:\n     bad_crc_event: 5\n     good_fc_received: 0\n')
		s.write('eth1/statistics/rx_errors', 5)
		s.answer('-S lan1', mt % 4)
		s.write('lan1/statistics/rx_crc_errors', 4)
		# (after a slow first tick a reading may still be the one before, held for
		# most of an interval: logged a tick later)
		s.wait(7)
		s.stop()
		ev = {e['d']['dev']: (e['d']['err'], e['d']['crc']) for e in s.events() if e['type'] == 'errors'}
		self.assertEqual(ev, {'eth1': (5, 5), 'lan1': (4, 4)})
		tot = {p['dev']: (p['totals']['rx_errors'], p['totals']['rx_crc_errors']) for p in s.state()['ports']['list']}
		self.assertEqual(tot, {'eth1': (5, 5), 'lan1': (4, 4)})

	def test_up_since_the_flap(self):
		"""a flap between two ticks: "up for" starts again"""
		s = self.s
		s.port('eth1', rx_bytes=1000)
		s.start()
		s.wait(5)
		a = s.state()['ports']['list'][0]['since']
		s.write('eth1/carrier_changes', 3)
		s.wait(3)
		s.stop()
		self.assertIn('link_flap', self.types())
		self.assertGreaterEqual(s.state()['ports']['list'][0]['since'], a + 3)

	def test_data_from_ram_joined_to_the_stick(self):
		"""the USB stick mounted after the monitor had started: its timeline
		and history stay, what was collected in RAM is added"""
		s = self.s
		s.port('eth1')
		t = int(time.time())
		ev = lambda ts, src: {'ts': ts, 'lvl': 'info', 'area': 'system', 'src': src, 'type': 'cleared', 'd': {}}
		run = os.path.join(s.dir, 'run')
		os.makedirs(os.path.join(run, 'ram'))
		def put(rel, x):
			with open(os.path.join(run, rel), 'w') as f:
				f.write(x if isinstance(x, str) else json.dumps(x))
		put('events.json', [ev(t - 90000, 'stick'), ev(t - 80000, 'stick')])
		put('ram/events.json', [ev(t - 60, 'ram')])
		put('history.json', {'t': [t - 7200], 's': {'x': [1]}})
		put('ram/history.json', {'t': [t - 120], 's': {'x': [2]}})
		put('samples.csv', 'time,a\n1,1\n')
		put('ram/samples.csv', 'time,a\n2,2\n')
		put('ram/channels.json', '{}')
		s.start()
		s.wait(3)
		log = s.stop()
		self.assertEqual([e['src'] for e in s.events() if e['type'] == 'cleared'], ['stick', 'stick', 'ram'], log)
		with open(os.path.join(run, 'history.json')) as f:
			h = json.load(f)
		self.assertEqual(h['t'][:2], [t - 7200, t - 120])
		self.assertEqual(h['s']['x'][:2], [1, 2])
		self.assertFalse(os.path.exists(os.path.join(run, 'ram')))
		self.assertTrue(os.path.exists(os.path.join(run, 'channels.json')))
		csv = [f for f in os.listdir(run) if f.startswith('samples')]
		txt = ''.join(open(os.path.join(run, f)).read() for f in csv)
		self.assertIn('1,1\n2,2\n', txt)

	def test_ram_copy_of_the_stick_is_not_doubled(self):
		"""the folder cleared in the settings and set again: the RAM had a copy
		of what the stick has"""
		s = self.s
		s.port('eth1')
		t = int(time.time())
		ev = lambda ts: {'ts': ts, 'lvl': 'info', 'area': 'system', 'src': 'x', 'type': 'cleared', 'd': {}}
		run = os.path.join(s.dir, 'run')
		os.makedirs(os.path.join(run, 'ram'))
		def put(rel, x):
			with open(os.path.join(run, rel), 'w') as f:
				f.write(x if isinstance(x, str) else json.dumps(x))
		put('events.json', [ev(t - 9000), ev(t - 8000)])
		put('ram/events.json', [ev(t - 9000), ev(t - 8000), ev(t - 60)])
		put('samples.csv', 'time,a\n1,1\n')
		put('ram/samples.csv', 'time,a\n1,1\n2,2\n')
		s.start()
		s.wait(3)
		log = s.stop()
		self.assertEqual([e['ts'] for e in s.events() if e['type'] == 'cleared'], [t - 9000, t - 8000, t - 60], log)
		txt = ''.join(open(os.path.join(run, f)).read() for f in os.listdir(run) if f.startswith('samples'))
		self.assertIn('1,1\n2,2\n', txt)
		self.assertEqual(txt.count('1,1\n'), 1)

	def test_link_back_after_the_device_was_gone(self):
		"""a USB network card pulled out: its link goes first, then the device.
		Back with the link up: "link DOWN" has an end"""
		s = self.s
		s.port('eth1', rx_bytes=1000)
		s.start()
		s.wait(3)
		s.link('eth1', False)
		s.wait(3)
		p = os.path.join(s.sys, 'eth1')
		os.rename(p, s.dir + '/gone')
		s.wait(3)
		os.rename(s.dir + '/gone', p)
		s.link('eth1', True)
		s.wait(3)
		log = s.stop()
		self.assertEqual(self.types(), ['link_down', 'dev_missing', 'dev_present', 'link_up'], log)
		self.assertGreaterEqual(s.events()[-1]['d']['dur'], 4)

	def test_flap_of_a_port_without_link(self):
		s = self.s
		s.port('eth1', up=False, rx_bytes=1000)
		s.start()
		s.wait(3)
		s.write('eth1/carrier_changes', 3)
		s.wait(3)
		s.stop()
		fl = [e['d'].get('down') for e in s.events() if e['type'] == 'link_flap']
		self.assertEqual(fl, [1], s.events())

	def test_errors_waiting_at_the_stop_are_written(self):
		"""within a minute of the last entry they wait; Save & Apply lost them"""
		s = self.s
		s.port('eth1', rx_bytes=1000)
		s.start()
		s.wait(3)
		s.write('eth1/statistics/rx_errors', 5)
		s.wait(2.5)
		s.write('eth1/statistics/rx_errors', 12)
		s.wait(2.5)
		s.stop()
		self.assertEqual([e['d']['err'] for e in s.events() if e['type'] == 'errors'], [5, 7])

	def test_errors_right_now_only_while_they_come(self):
		"""one soon after a logged one stood as "right now" for the whole cooldown"""
		s = self.s
		s.port('eth1', rx_bytes=1000)
		s.cfg['err_cooldown'] = 60
		s.start()
		s.wait(3)
		s.write('eth1/statistics/rx_errors', 5)
		s.wait(2.5)
		s.write('eth1/statistics/rx_errors', 12)
		s.wait(4)
		p = s.state()['ports']['list'][0]
		s.stop()
		self.assertEqual((p['level'], [r['c'] for r in p['reasons']]), ('warn', ['recent_events']))

	def test_drops_waiting_when_the_device_vanishes(self):
		"""not only the errors: the drops of a card just pulled out too"""
		s = self.s
		s.port('eth1', rx_bytes=1000)
		s.cfg['err_cooldown'] = 60
		s.start()
		s.wait(3)
		s.write('eth1/statistics/rx_dropped', 100)
		s.wait(2.5)
		s.write('eth1/statistics/rx_dropped', 300)
		s.wait(2.5)
		shutil.rmtree(os.path.join(s.sys, 'eth1'))
		s.wait(2.5)
		s.stop()
		self.assertEqual([e['type'] for e in s.events()], ['drops', 'drops', 'dev_missing'])

	def test_drops_of_the_isp_port_at_the_stop(self):
		"""written at the end of a run they still say it is the ISP's port"""
		s = self.s
		s.port('eth1', rx_bytes=1000)
		s.cfg['wan'] = {'enabled': False, 'device': 'eth1'}
		s.cfg['err_cooldown'] = 60
		s.start()
		s.wait(3)
		s.write('eth1/statistics/rx_dropped', 100)
		s.wait(2.5)
		s.write('eth1/statistics/rx_dropped', 300)
		s.wait(2.5)
		s.stop()
		self.assertEqual([(e['d']['n'], e['d'].get('up')) for e in s.events() if e['type'] == 'drops'], [(100, 1), (200, 1)])

	def request(self, name, x):
		with open(os.path.join(self.s.dir, 'var', name), 'w') as f:
			f.write(x if isinstance(x, str) else json.dumps(x))

	def test_maintenance_over_a_reboot(self):
		"""the router restarted during the maintenance (what is in RAM is gone)"""
		s = self.s
		s.port('eth1')
		s.start()
		s.wait(2)
		self.request('maint.pending', {'minutes': 30, 'note': 'switch'})
		s.wait(3)
		until = s.state()['maint']['until']
		s.stop()
		for f in os.listdir(os.path.join(s.dir, 'var')):
			os.unlink(os.path.join(s.dir, 'var', f))
		s.start()
		s.wait(3)
		m = s.state()['maint']
		self.assertTrue(m and m['active'], m)
		self.assertEqual((m['until'], m['note']), (until, 'switch'))
		# ended by hand: not there after the next one
		self.request('maint.pending', {'minutes': 0})
		s.wait(3)
		s.stop()
		self.assertFalse(os.path.exists(os.path.join(s.dir, 'etc/maint.json')))

	def test_maintenance_by_the_time_of_the_entry(self):
		"""an entry dated before the maintenance counts, one of its time that
		comes after its end does not"""
		s = self.s
		s.port('eth1')
		s.start()
		s.wait(2)
		self.request('maint.pending', {'minutes': 30, 'note': 'x'})
		s.wait(2.5)
		t = int(time.time())
		self.request('marks.pending', json.dumps({'ts': t - 600, 'what': 'other', 'note': 'before'}) + '\n' +
			json.dumps({'ts': t, 'what': 'other', 'note': 'during'}) + '\n')
		s.wait(2.5)
		self.request('maint.pending', {'minutes': 0})
		s.wait(2.5)
		self.request('marks.pending', json.dumps({'ts': t, 'what': 'other', 'note': 'late'}) + '\n' +
			json.dumps({'ts': int(time.time()), 'what': 'other', 'note': 'after'}) + '\n')
		s.wait(2.5)
		s.stop()
		m = {e['d']['note']: e.get('m') for e in s.events() if e['type'] == 'user_mark'}
		self.assertEqual(m, {'before': None, 'during': 1, 'late': 1, 'after': None})

	def test_port_still_down_after_the_maintenance(self):
		"""it went down while being worked on and never came back: a fault
		(also when it had been down and back shortly before)"""
		s = self.s
		s.port('lan1', speed=1000, rx_bytes=1000)
		s.start()
		s.wait(3)
		s.link('lan1', False)
		s.write('lan1/carrier_changes', 2)
		s.wait(3)
		self.request('maint.pending', {'minutes': 30})
		s.wait(3)
		s.link('lan1', True)
		s.write('lan1/carrier_changes', 3)
		s.wait(3)
		s.link('lan1', False)
		s.write('lan1/carrier_changes', 4)
		s.wait(3)
		self.request('maint.pending', {'minutes': 0})
		s.wait(6.5)
		s.stop()
		downs = [(e.get('m'), e['lvl'], e['d'].get('still')) for e in s.events() if e['type'] == 'link_down']
		self.assertEqual(downs, [(None, 'err', None), (1, 'err', None), (None, 'err', 1)])

	def test_cable_test_of_before_the_start(self):
		"""dated to when it was made"""
		s = self.s
		s.port('lan1')
		t = int(time.time()) - 7200
		v = os.path.join(s.dir, 'var')
		for n, x in (('json', json.dumps({'state': 'running', 'ts': t, 'dev': 'lan1'})), ('out', 'Cable test started for device lan1.\nPair A code OK\n'), ('rc', '0\n')):
			with open(os.path.join(v, 'cable_test.' + n), 'w') as f:
				f.write(x)
		s.start()
		s.wait(4)
		s.stop()
		self.assertEqual([e['ts'] for e in s.events() if e['type'] == 'cable_test'], [t])

	def test_optional_port_back_after_the_device_was_gone(self):
		"""a port that may be unplugged: no warning"""
		s = self.s
		s.port('lan1', speed=1000, rx_bytes=1000, expect_up=False)
		s.start()
		s.wait(3)
		s.link('lan1', False)
		s.write('lan1/carrier_changes', 2)
		s.wait(3)
		p = os.path.join(s.sys, 'lan1')
		os.rename(p, p + '_x')
		s.wait(3)
		os.rename(p + '_x', p)
		s.link('lan1', True)
		s.write('lan1/carrier_changes', 3)
		s.wait(3)
		s.stop()
		self.assertEqual([e['lvl'] for e in s.events() if e['type'] == 'link_up'], ['info'])

	def test_outage_of_the_routers_start_goes_on(self):
		"""nothing answers since the boot: a fault once the start is over"""
		s = self.s
		rrd = os.path.join(s.dir, 'rrd')
		s.cfg['wan'] = {'enabled': True, 'interface': '', 'rrd_dir': rrd, 'collectd_socket': '', 'trace': False}
		tool = s.tool('rrdtool', 'cat "$2"\n')
		# (one of the two is the gateway: others are asked before it is an outage)
		nobody = s.tool('ping', 'exit 1\n')
		d = os.path.join(rrd, 'r/ping')
		os.makedirs(d)

		def lost():
			for h in ('192.0.2.1', '192.0.2.2'):
				for k, v in (('ping', 'nan'), ('ping_droprate', '1')):
					with open(f'{d}/{k}-{h}.rrd', 'w') as f:
						f.write(f'{int(time.time())}: {v}\n')

		def uptime(n):
			with open(os.path.join(s.proc_dir, 'uptime'), 'w') as f:
				f.write(f'{n}.00 1.00\n')

		uptime(60)
		lost()
		s.start(env={'ISP_TESTER_RRDTOOL': tool, 'PATH': os.path.dirname(nobody) + ':' + os.environ['PATH']})
		for i in range(3):
			s.wait(2)
			lost()
		uptime(400)
		for i in range(4):
			s.wait(2)
			lost()
		s.stop()
		downs = [(e['lvl'], e['d'].get('boot'), e['d'].get('still')) for e in s.events() if e['type'] == 'wan_down']
		self.assertEqual(downs, [('info', 1, None), ('err', None, 1)])

	def test_clear_during_maintenance(self):
		s = self.s
		s.port('eth1')
		s.start()
		s.wait(2)
		self.request('maint.pending', {'minutes': 30, 'note': 'x'})
		s.wait(2.5)
		self.request('clear', '1')
		s.wait(2.5)
		s.stop()
		self.assertEqual(self.types(), ['cleared', 'maint_start'])

	def test_user_mark_is_no_warning_of_the_router(self):
		s = self.s
		s.port('eth1')
		s.start()
		s.wait(2)
		self.request('marks.pending', json.dumps({'ts': int(time.time()), 'what': 'tv_freeze', 'note': ''}) + '\n')
		s.wait(3)
		s.stop()
		self.assertIn('user_mark', self.types())
		self.assertEqual(s.state()['counts']['h1']['warn'], 0)

	def test_duplex_mismatch(self):
		s = self.s
		s.port('lan3', dsa=True)
		s.answer('-i lan3', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan3', fixture='mt7531-6.12-lan-decoder-2.txt')
		s.answer('lan3', 'Settings for lan3:\n\tSpeed: 100Mb/s\n\tDuplex: Full\n\tAuto-negotiation: off\n')
		s.start()
		s.wait(6)
		s.answer('-S lan3', fixture='mt7531-6.12-lan-collisions.txt')
		s.wait(5)
		s.stop()
		t = self.types()
		self.assertIn('autoneg_off', t)
		self.assertIn('duplex_mismatch', t)

	def test_no_duplex_mismatch_while_the_link_settles(self):
		"""a collision right after the link blinked (the device at the port boots)"""
		s = self.s
		s.port('lan3', dsa=True)
		s.answer('-i lan3', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan3', fixture='mt7531-6.12-lan-decoder-2.txt')
		s.start()
		s.wait(6)
		s.write('lan3/carrier_changes', 3)
		s.answer('-S lan3', fixture='mt7531-6.12-lan-collisions.txt')
		s.wait(5)
		s.stop()
		t = self.types()
		self.assertIn('link_flap', t)
		self.assertNotIn('duplex_mismatch', t)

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

	def test_cable_test_pair_not_measured(self):
		"""the chip gives no code for a pair (ethtool: Unknown): no fault of the cable"""
		s = self.s
		s.port('lan2', rx_bytes=1000)
		s.start()
		s.wait(3)
		var = os.path.join(s.dir, 'var')
		for n, t in (('out', 'Cable test completed for device lan2.\nPair A code OK\nPair B code Unknown\n'), ('rc', '0\n'),
				('json', json.dumps({'state': 'running', 'ts': int(time.time()), 'dev': 'lan2'}))):
			with open(os.path.join(var, 'cable_test.' + n), 'w') as f:
				f.write(t)
		s.wait(4)
		s.stop()
		self.assertEqual([e['lvl'] for e in s.events() if e['type'] == 'cable_test'], ['info'], s.events())

	def test_cable_test_not_supported(self):
		"""refused by the port: said so, and a link drop right after is a real one"""
		s = self.s
		s.port('lan2', dsa=True)
		s.answer('-i lan2', fixture='ethtool-i-dsa.txt')
		s.answer('-S lan2', fixture='mt7531-6.12-lan-decoder.txt')
		s.start()
		s.wait(3)
		var = os.path.join(s.dir, 'var')
		with open(os.path.join(var, 'cable_test.out'), 'w') as f:
			f.write('netlink error: PHY driver does not support cable testing\nnetlink error: Operation not supported\n')
		with open(os.path.join(var, 'cable_test.rc'), 'w') as f:
			f.write('1\n')
		with open(os.path.join(var, 'cable_test.json'), 'w') as f:
			json.dump({'state': 'running', 'ts': int(time.time()), 'dev': 'lan2'}, f)
		s.wait(3)
		s.link('lan2', False)
		s.wait(3)
		s.stop()
		ev = s.events()
		ct = [e for e in ev if e['type'] == 'cable_test']
		self.assertEqual([(e['lvl'], e['d'].get('unsup'), e['d'].get('err')) for e in ct], [('info', 1, None)], ev)
		down = [e for e in ev if e['type'] == 'link_down']
		self.assertEqual([e['d'].get('ctest') for e in down], [None], ev)

	def test_csv_rotates_without_rewriting(self):
		"""a full samples.csv becomes samples.prev.csv; the rows are not rewritten"""
		s = self.s
		s.port('eth1', speed=1000)
		s.answer('-i eth1', fixture='ethtool-i-mtk.txt')
		s.answer('-S eth1', fixture='mtk-eth1.txt')
		s.cfg['max_samples'] = 2
		s.start()
		s.wait(9)
		s.stop()
		run = os.path.join(s.dir, 'run')
		with open(os.path.join(run, 'samples.prev.csv')) as f:
			prev = f.read().splitlines()
		with open(os.path.join(run, 'samples.csv')) as f:
			cur = f.read().splitlines()
		self.assertEqual(prev[0], cur[0])
		self.assertEqual(len(prev), 3, prev)     # header + max_samples rows
		self.assertLessEqual(len(cur) - 1, 2, cur)

	def test_csv_new_column_without_room(self):
		"""a port is added and the storage has no room for a second copy of
		samples.csv: every row must still have as many cells as its header"""
		s = self.s
		s.port('eth1')
		s.port('eth2')
		run = os.path.join(s.dir, 'run')
		cols = [ 'link', 'speed', 'err', 'crc', 'drop', 'rx_kbps', 'tx_kbps', 'use_pct' ]
		with open(os.path.join(run, 'samples.csv'), 'w') as f:
			f.write(','.join([ 'time', 'overall', 'overall_why' ] + [ f'eth1_{c}' for c in cols ]) + '\n' + '2026-01-01 00:00:00+00:00,ok,,up,100,0,0,0,1,1,1\n')
		# (the copy cannot be written)
		os.mkdir(os.path.join(run, 'samples.csv.tmp'))
		s.start()
		s.wait(6)
		s.stop()
		with open(os.path.join(run, 'samples.csv')) as f:
			rows = [l.split(',') for l in f.read().splitlines()]
		self.assertGreater(len(rows), 1, s.log)
		self.assertIn('eth2_link', rows[0])
		self.assertEqual({len(r) for r in rows}, {len(rows[0])}, rows)
		with open(os.path.join(run, 'samples.prev.csv')) as f:
			self.assertIn('2026-01-01', f.read())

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

	def test_a_port_listed_twice(self):
		"""the expected speed stays with its own port, not the one before it"""
		s = self.s
		s.port('eth1', speed=100, rx_bytes=1000)
		s.port('eth2', speed=1000, rx_bytes=1000)
		s.cfg['ports'].insert(0, dict(s.cfg['ports'][0]))        # eth1, eth1, eth2 ...
		s.cfg['ports'].append(dict(s.cfg['ports'][0], expect_speed=2500))   # ... eth1 again
		s.start()
		s.wait(7.5)
		s.stop()
		self.assertEqual([e for e in s.events() if e['type'] == 'speed_low'], [])

	def test_speed_after_a_cable_test(self):
		"""the link negotiates again after a cable test: no fault"""
		s = self.s
		s.port('eth1', speed=1000, rx_bytes=1000)
		s.start()
		s.wait(3.5)
		with open(os.path.join(s.dir, 'var/cable_test.json'), 'w') as f:
			json.dump({'state': 'running', 'ts': int(time.time()), 'dev': 'eth1'}, f)
		s.write('eth1/speed', 100)
		s.wait(3)
		s.stop()
		self.assertEqual([(e['lvl'], e['d'].get('ctest')) for e in s.events() if e['type'] == 'speed_change'], [('info', 1)])

	def boot_before(self, step=7200, ago=30):
		"""alive.json of a run of this boot, with a clock `step` s behind"""
		with open('/proc/sys/kernel/random/boot_id') as f:
			boot = f.read().strip()
		t = int(time.time())
		with open(os.path.join(self.s.dir, 'run/alive.json'), 'w') as f:
			json.dump({'ts': t - step - ago, 'boot_id': boot, 'started': t - step - ago - 60, 'first': t - step - ago - 60,
				'off': t - time.clock_gettime(time.CLOCK_MONOTONIC) - step}, f)
		return t

	def blinks(self, expect_up):
		"""a port that comes up four times for a moment: its link events"""
		s = self.s
		s.cfg['interval'] = 1
		s.port('lan3', up=False, expect_up=expect_up)
		s.start()
		s.wait(3)
		for i in range(4):
			s.link('lan3', True)
			s.write('lan3/carrier_changes', 2 + i * 2)
			s.wait(2.6)
			s.link('lan3', False)
			s.write('lan3/carrier_changes', 3 + i * 2)
			s.wait(5.2)
		s.stop()
		return [e for e in s.events() if e['type'].startswith('link_')]

	def test_device_in_standby_is_one_entry(self):
		"""a port that may be unplugged and blinks every few minutes: one entry"""
		ev = self.blinks(False)
		self.assertEqual([e['type'] for e in ev], ['link_standby'], self.s.log)
		self.assertEqual(ev[0]['d']['n'], 4)

	def test_port_that_must_be_up_every_drop(self):
		"""the same blinks of a port that must be up: every drop"""
		ev = self.blinks(True)
		# (a short one may fall between two readings: a link_flap)
		self.assertEqual(len([e for e in ev if e['type'] in ('link_down', 'link_flap')]), 4, ev)
		self.assertNotIn('link_standby', [e['type'] for e in ev])

	def test_clock_step_leaves_the_boot_before_alone(self):
		"""data on a USB stick, the router starts 2 h behind: only what this boot
		noted is moved, not the rows and points of 2 h ago the stick holds"""
		s = self.s
		s.port('eth1')
		# (what "this boot" noted 50 s ago needs a machine up that long: a CI
		# runner gets here sooner)
		time.sleep(max(0, 55 - time.monotonic()))
		t = self.boot_before()
		row = lambda x: time.strftime('%Y-%m-%d %H:%M:%S+00:00', time.gmtime(x))
		run = os.path.join(s.dir, 'run')
		before, this = [ t - 7260, t - 7215, t - 600 ], [ t - 7250, t - 7220 ]
		with open(os.path.join(run, 'samples.csv'), 'w') as f:
			f.write('time,overall\n' + ''.join(row(x) + ',ok\n' for x in before + this))
		with open(os.path.join(run, 'history.json'), 'w') as f:
			json.dump({'t': before + this, 's': {'lvl': [0] * 5}}, f)
		s.start(env={'TZ': 'UTC'})
		s.wait(4)
		s.stop()
		with open(os.path.join(run, 'history.json')) as f:
			got = json.load(f)['t'][:5]
		# (the step is measured in whole seconds: 7200, or one more or less)
		by = got[3] - this[0]
		self.assertAlmostEqual(by, 7200, delta=1, msg=s.log)
		want = before + [ x + by for x in this ]
		self.assertEqual(got, want)
		with open(os.path.join(run, 'samples.csv')) as f:
			self.assertEqual([l.split(',')[0] for l in f.read().splitlines()[1:6]], [row(x) for x in want], s.log)

	def test_maintenance_goes_on_when_the_clock_is_set_between_two_runs(self):
		s = self.s
		s.port('eth1')
		t = self.boot_before()
		with open(os.path.join(s.dir, 'var/maint.json'), 'w') as f:
			json.dump({'since': t - 7200 - 100, 'until': t - 7200 + 1700, 'note': 'x'}, f)
		s.start()
		s.wait(4)
		s.stop()
		self.assertAlmostEqual(s.state()['maint']['until'], t + 1700, delta=1, msg=s.log)
		self.assertNotIn('maint_end', self.types())

	def test_times_that_are_no_whole_seconds(self):
		"""a time written as 1797000250.0 by an older version: put right at the
		start, or the self-check calls the timeline damaged until it is cleared"""
		s = self.s
		s.port('eth1')
		t = int(time.time()) - 600
		with open(os.path.join(s.dir, 'run/events.json'), 'w') as f:
			json.dump([{'ts': t + 0.0, 'lvl': 'warn', 'area': 'iptv', 'src': 'igmp', 'type': 'igmp_noquery', 'd': {}}], f)
		s.start()
		s.wait(3)
		log = s.stop()
		ev = s.events()
		self.assertIn(t, [e['ts'] for e in ev if e['type'] == 'igmp_noquery'], log)
		self.assertEqual([e['type'] for e in ev if type(e['ts']) is not int], [], log)

	def test_full_timeline_keeps_the_start(self):
		"""a full timeline from USB, the clock days behind until NTP: what is
		logged at the start is older than all of it, and was thrown away"""
		s = self.s
		s.port('eth1')
		s.cfg['max_events'] = 50
		t = int(time.time()) + 86400
		with open(os.path.join(s.dir, 'run/events.json'), 'w') as f:
			json.dump([{'ts': t + i, 'lvl': 'info', 'area': 'system', 'src': 'x', 'type': 'cleared', 'd': {}} for i in range(50)], f)
		s.start(env={'ISP_TESTER_CLOCKFIX': '1'})
		s.wait(3)
		s.stop()
		with open(os.path.join(s.dir, 'run/events.json')) as f:
			ev = json.load(f)
		self.assertIn('monitor_start', [e['type'] for e in ev])
		self.assertEqual((len(ev), ev[-1]['ts']), (50, t + 49))

	def test_link_gone_after_a_cable_test(self):
		"""the link did not come back after the test: a fault, once its minute is over"""
		s = self.s
		s.port('eth1', speed=1000, rx_bytes=1000)
		s.start()
		s.wait(3.5)
		with open(os.path.join(s.dir, 'var/cable_test.json'), 'w') as f:
			json.dump({'state': 'running', 'ts': int(time.time()) - 55, 'dev': 'eth1'}, f)
		s.link('eth1', False)
		s.wait(9)
		s.link('eth1', True)
		s.wait(2.5)
		s.stop()
		self.assertEqual([(e['type'], e['lvl'], e['d'].get('ctest')) for e in s.events()],
			[('link_down', 'info', 1), ('link_down', 'err', None), ('link_up', 'warn', None)], s.log)

	def test_device_missing_since_the_start(self):
		"""a device that did not appear after a router restart: a fault once the start is over"""
		s = self.s
		s.port('eth1')
		s.cfg['ports'] += [{'device': 'eth9', 'label': '', 'expect_up': True}, {'device': 'eth8', 'label': '', 'expect_up': False}]
		self.uptime(60)
		s.start()
		s.wait(3)
		self.uptime(400)
		s.wait(5)
		s.stop()
		miss = lambda d: [(e['lvl'], e['d'].get('boot'), e['d'].get('still')) for e in s.events() if e['type'] == 'dev_missing' and e['src'] == d]
		self.assertEqual(miss('eth9'), [('info', 1, None), ('err', None, 1)], s.log)
		self.assertEqual(miss('eth8'), [('info', 1, None)], s.log)

	def test_proxy_back_after_a_restart(self):
		"""the multicast proxy stopped, came back while the settings were saved:
		its entry has an end"""
		s = self.s
		s.port('eth1')
		s.cfg['iptv'] = {'enabled': True, 'device': 'eth1', 'quality': False, 'names': False, 'decoders': False, 'dhcp': False, 'igmp_query': False}
		pid = os.path.join(s.proc_dir, '99999999')

		def proxy(on):
			if not on:
				return shutil.rmtree(pid)
			os.mkdir(pid)
			with open(os.path.join(pid, 'comm'), 'w') as f:
				f.write('igmpproxy\n')

		proxy(True)
		s.start()
		s.wait(3)
		proxy(False)
		s.wait(3)
		s.stop()
		proxy(True)
		s.start()
		s.wait(4)
		s.stop()
		self.assertEqual([e['type'] for e in s.events() if e['src'] == 'proxy'], ['proxy_down', 'proxy_up'], s.log)

	def test_low_ram_over_after_a_restart(self):
		"""RAM low, settings saved while it is above the limit but not yet well
		again: the entry has its end"""
		s = self.s
		s.port('eth1')
		s.cfg['system'] = {'enabled': True, 'mem_warn': 10, 'cpu_warn': 0, 'conntrack_warn': 0}
		mem = os.path.join(s.proc_dir, 'meminfo')
		os.unlink(mem)

		def free(pct):
			with open(mem + '.new', 'w') as f:
				f.write(f'MemTotal: 100000 kB\nMemFree: {pct}000 kB\nMemAvailable: {pct}000 kB\n')
			os.rename(mem + '.new', mem)

		free(8)
		s.start()
		s.wait(4)
		s.stop()
		free(12)
		s.start()
		s.wait(4)
		free(40)
		s.wait(4)
		s.stop()
		self.assertEqual([e['type'] for e in s.events() if e['src'] == 'router'], ['mem_low', 'mem_low_ok'], s.log)

	def test_the_open_minute_is_kept(self):
		"""a restart (Save & Apply) leaves no hole in the 24 h chart"""
		s = self.s
		s.port('eth1')
		s.start()
		s.wait(5.5)
		s.stop()
		p = os.path.join(s.dir, 'run/history.json')
		self.assertTrue(os.path.exists(p), 'nothing written')
		with open(p) as f:
			self.assertGreaterEqual(len(json.load(f)['t']), 1)
		# the next run goes on in the same minute: one point of both
		s.start()
		s.wait(5.5)
		s.stop()
		with open(p) as f:
			h = json.load(f)
		self.assertEqual(len(h['t']), len(set(h['t'])), h['t'])
		self.assertTrue(all(len(v) == len(h['t']) for v in h['s'].values()))


@unittest.skipUnless(have_uloop(), 'ucode without the uloop module')
class TestWan(unittest.TestCase):

	def setUp(self):
		self.s = Sim()

	def tearDown(self):
		if getattr(self.s, 'proc', None) and self.s.proc.poll() is None:
			self.s.stop()
		self.s.close()

	def test_one_wakeup_a_second(self):
		"""the WAN load reader rides on the IPTV sampler's 1 s timer (A6)"""
		s = self.s
		s.port('eth1', speed=1000)
		s.cfg['ports'] = []
		s.cfg['wan'] = {'enabled': True, 'device': 'eth1', 'interface': ''}
		s.cfg['iptv'] = {'enabled': True, 'device': 'eth1', 'sample_interval': 1, 'quality': False, 'names': False,
			'igmp': False, 'decoders': False, 'dhcp': False, 'igmp_query': False}
		s.answer('-i eth1', fixture='ethtool-i-mtk.txt')
		s.answer('-S eth1', fixture='mtk-eth1.txt')
		s.start()
		s.wait(5)
		s.stop()
		self.assertEqual(s.state()['self']['sec_timers'], 1)

	def test_loss_to_one_target_is_over_when_it_is_over(self):
		"""the others answered: the card is not yellow for 15 min after it"""
		s = self.s
		s.port('eth1', speed=1000)
		s.cfg['ports'] = []
		s.cfg['wan'] = {'enabled': True, 'device': 'eth1', 'interface': ''}
		def level(d, more=()):
			t = int(time.time()) - 60
			with open(os.path.join(s.dir, 'run/events.json'), 'w') as f:
				json.dump([{'ts': t, 'lvl': 'warn', 'area': 'wan', 'src': '192.0.2.8', 'type': 'target_degraded', 'd': dict({'loss': 7}, **d)}] + [dict(x, ts=t + 5) for x in more], f)
			s.start()
			s.wait(4)
			s.stop()
			w = s.state()['wan']
			return w['level'], 'recent_events' in [r['c'] for r in w['reasons']]
		self.assertEqual(level({'others_ok': 3}), ('ok', False))
		self.assertEqual(level({}), ('warn', True))
		self.assertEqual(level({'others_ok': 3, 'multi': 1}), ('warn', True))
		other = {'lvl': 'warn', 'area': 'wan', 'src': '192.0.2.9', 'type': 'target_degraded', 'd': {'loss': 7, 'others_ok': 3}}
		self.assertEqual(level({'others_ok': 3}, [other]), ('warn', True), 'now one target, now another: the line')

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

	def test_wan_cable_out_since_the_start(self):
		"""nothing ever went through the WAN port: no empty socket, a fault"""
		s = self.s
		s.port('eth1', up=False)
		s.cfg['ports'] = []
		s.cfg['wan'] = {'enabled': True, 'device': 'eth1', 'interface': ''}
		s.start()
		s.wait(3.5)
		s.stop()
		self.assertEqual([(e['type'], e['lvl']) for e in s.events()], [('link_down', 'err')])

	def wan_over(self, l3):
		s = self.s
		s.port('eth1', speed=1000)
		s.port(l3, speed=1000)
		s.cfg['ports'] = []
		s.cfg['wan'] = {'enabled': True, 'interface': 'wan'}
		s.answer('-i eth1', fixture='ethtool-i-mtk.txt')
		s.answer('-S eth1', fixture='mtk-eth1.txt')
		st = os.path.join(s.dir, 'wan.json')
		with open(st, 'w') as f:
			json.dump({'up': True, 'uptime': 1000, 'device': 'eth1' if l3 == 'pppoe-wan' else l3, 'l3_device': l3}, f)
		s.start(env={'ISP_TESTER_WANSTATUS': st})
		s.wait(3)
		s.link('eth1', False)
		if l3 != 'pppoe-wan':
			s.link(l3, False)
		s.wait(4)
		s.stop()
		return [(e['src'], e['area'], e['type'], e['lvl']) for e in s.events() if e['type'].startswith('link')]

	def test_cable_out_under_pppoe(self):
		"""the port under the session is watched: the cable to the ISP out"""
		self.assertEqual(self.wan_over('pppoe-wan'), [('eth1', 'wan', 'link_down', 'err')])
		w = self.s.state()['wan']
		self.assertEqual((w['device'], w['phys'], w['level']), ('pppoe-wan', 'eth1', 'fail'))

	def test_wan_never_up_since_the_start(self):
		"""the device of a session that never came up: the cable is out"""
		s = self.s
		s.port('eth1', up=False)
		s.cfg['ports'] = []
		s.cfg['wan'] = {'enabled': True, 'interface': 'wan'}
		st = os.path.join(s.dir, 'wan.json')
		with open(st, 'w') as f:
			json.dump({'up': False, 'proto': 'dhcp', 'device': 'eth1'}, f)
		s.start(env={'ISP_TESTER_WANSTATUS': st})
		s.wait(3.5)
		s.stop()
		self.assertIn(('eth1', 'wan', 'link_down', 'err'), [(e['src'], e['area'], e['type'], e['lvl']) for e in s.events()])
		self.assertEqual(s.state()['wan']['level'], 'fail')

	def test_role_of_the_router(self):
		"""the role set by hand is in state.json; it switches nothing off"""
		s = self.s
		s.port('eth1', speed=1000)
		s.cfg['wan'] = {'enabled': True, 'device': 'eth1'}
		s.cfg.update(role='ap', ap_keep=['igmpq'])
		s.start()
		s.wait(3)
		s.stop()
		self.assertEqual(s.state()['role'], {'role': 'ap', 'keep': ['igmpq']}, s.log)
		self.assertTrue(s.state()['wan'])

	def test_cable_out_under_a_vlan_told_once(self):
		self.assertEqual(self.wan_over('eth1.10'), [('eth1.10', 'wan', 'link_down', 'err')])


LOGREAD_FAKE = r'''#!/usr/bin/env python3
import socket, sys, time
a = sys.argv[1:]
open('@CALLS@', 'a').write(' '.join(a) + '\n')
n = int(a[a.index('-l') + 1]) if '-l' in a else 300
lines = open('@LOG@').read().splitlines()
if '-f' not in a:
	print('\n'.join(lines[-n:]))
	sys.exit(0)
host, port = a[a.index('-r') + 1], int(a[a.index('-r') + 2])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
def send(l):
	# "Sun Nov 23 09:05:07 2025 daemon.err kernel: msg" -> "<27>Nov 23 09:05:07 [t.000] kernel: msg"
	w = l.split(' ')
	when = time.mktime(time.strptime(' '.join(l.split()[1:5]), '%b %d %H:%M:%S %Y'))
	msg = l.split(' ', 6)[6] if len(l.split()) > 6 else ''
	s.sendto(('<27>%s [%d.000] %s' % (time.strftime('%b %d %H:%M:%S', time.localtime(when)), when, msg)).encode(), (host, port))
done = len(lines)
for l in lines[-n:]:
	send(l)
while True:
	time.sleep(0.2)
	lines = open('@LOG@').read().splitlines()
	for l in lines[done:]:
		send(l)
	done = len(lines)
'''


@unittest.skipUnless(have_uloop(), 'ucode without the uloop module')
class TestVlan(unittest.TestCase):
	def run_vlan(self, tv):
		"""IPTV VLAN of a bridge: 10 kbit/s from the ISP and a device at home that
		uploads 125 KB in one second of four; tv: a channel from the ISP too"""
		s = Sim()
		try:
			s.port('eth1')
			s.port('lan2', dsa=True)
			os.makedirs(os.path.join(s.sys, 'br0/bridge'))
			s.write('br0/bridge/vlan_stats_enabled', 1)
			for p in ('eth1', 'lan2'):
				os.symlink('../br0', os.path.join(s.sys, p, 'master'))
			cnt = os.path.join(s.dir, 'vlan.json')
			br = s.tool('bridge', f'case "$*" in *"vlan show vid"*) cat {cnt};; *) echo "[]";; esac\n')

			def put(b, u):
				v = [{'vlan': 20, 'rx_bytes': b, 'rx_packets': b // 1000, 'tx_bytes': 0, 'tx_packets': 0}]
				with open(cnt + '.new', 'w') as f:
					json.dump([{'ifname': 'eth1', 'vlans': v}, {'ifname': 'lan2', 'vlans': v}], f)
				os.rename(cnt + '.new', cnt)
				s.write('eth1/statistics/rx_bytes', u)
			s.cfg['interval'] = 2
			s.cfg['iptv'] = {'enabled': True, 'vlan': 20, 'upstream': 'eth1', 'sample_interval': 1, 'min_kbps': 500,
				'quality': False, 'names': False, 'decoders': False, 'dhcp': False, 'igmp': False}
			b = u = 10 ** 6
			put(b, u)
			s.start(env={'ISP_TESTER_BRIDGE': br})
			for i in range(16):
				time.sleep(1)
				isp = 1400000 if tv else 1250
				b += isp + (125000 if i > 5 and i % 4 == 0 else 0)
				u += isp + isp // 50
				put(b, u)
			st = s.state()
			s.stop()
			return [e['type'] for e in s.events() if e['area'] == 'iptv'], st['iptv']['state']
		finally:
			s.stop() if s.proc.poll() is None else None
			shutil.rmtree(s.dir, ignore_errors=True)

	def end_then_down(self, dev):
		"""the stream ends (nobody at home got it), then the link of dev goes"""
		s = Sim()
		try:
			s.port('eth1')
			s.port('lan2', dsa=True)
			os.makedirs(os.path.join(s.sys, 'br0/bridge'))
			s.write('br0/bridge/vlan_stats_enabled', 1)
			for p in ('eth1', 'lan2'):
				os.symlink('../br0', os.path.join(s.sys, p, 'master'))
			cnt = os.path.join(s.dir, 'vlan.json')
			br = s.tool('bridge', f'case "$*" in *"vlan show vid"*) cat {cnt};; *) echo "[]";; esac\n')
			s.cfg['iptv'] = {'enabled': True, 'vlan': 20, 'upstream': 'eth1', 'sample_interval': 1, 'min_kbps': 500,
				'quality': False, 'names': False, 'decoders': False, 'dhcp': False, 'igmp': False}
			b = 10 ** 6
			for i in range(16):
				b += 1400000 if i < 9 else 0
				v = [{'vlan': 20, 'rx_bytes': b, 'rx_packets': b // 1000, 'tx_bytes': 0, 'tx_packets': 0}]
				with open(cnt + '.new', 'w') as f:
					json.dump([{'ifname': 'eth1', 'vlans': v}, {'ifname': 'lan2', 'vlans': v}], f)
				os.rename(cnt + '.new', cnt)
				s.write('eth1/statistics/rx_bytes', b)
				if i == 0:
					s.start(env={'ISP_TESTER_BRIDGE': br})
				if i == 13:
					s.link(dev, False)
				time.sleep(1)
			time.sleep(1)
			s.stop()
			ev = s.events()
			self.assertTrue([e for e in ev if e['type'] == 'link_down'], ev)
			off = [e for e in ev if e['type'] == 'stream_off']
			self.assertEqual(len(off), 1, ev)
			return off[0]['d'].get('uplink')
		finally:
			s.stop() if s.proc.poll() is None else None
			shutil.rmtree(s.dir, ignore_errors=True)

	def test_a_home_port_down_is_not_the_way_to_the_isp(self):
		self.assertIsNone(self.end_then_down('lan2'))

	def test_the_uplink_down_ended_the_stream(self):
		self.assertEqual(self.end_then_down('eth1'), 'eth1')

	def test_upload_from_home_is_no_stream(self):
		t, st = self.run_vlan(False)
		self.assertEqual((t, st), ([], 'idle'))

	def test_channel_is_a_stream(self):
		t, st = self.run_vlan(True)
		self.assertEqual((t, st), (['stream_start'], 'playing'))


	def test_counters_read_twice_are_no_stall(self):
		"""the helper's counters (tsmon -B) read twice between two writings: the
		channel plays on, no second with 0 kbit/s. Here every writing is read
		twice (one every 2 s, sampled every second)"""
		s = Sim()
		try:
			s.port('eth1')
			s.port('lan2', dsa=True)
			os.makedirs(os.path.join(s.sys, 'br0/bridge'))
			s.write('br0/bridge/vlan_stats_enabled', 1)
			for p in ('eth1', 'lan2'):
				os.symlink('../br0', os.path.join(s.sys, p, 'master'))
			br = s.tool('bridge', '''case "$*" in *"vlan show vid"*) echo '[{"ifname":"eth1","vlans":[{"vlan":20,"rx_bytes":1,"rx_packets":1}]},{"ifname":"lan2","vlans":[{"vlan":20,"rx_bytes":1,"rx_packets":1}]}]';; *) echo "[]";; esac\n''')
			ts = s.tool('tsmon', f'U={s.sys}/eth1/statistics/rx_bytes\n' + '''while [ $# -gt 0 ]; do [ "$1" = -B ] && F=$2; shift; done
exec >/dev/null 2>&1 </dev/null
b=1000000; n=0
while [ $((n += 1)) -lt 15 ]; do
	b=$((b + 2800000))
	printf 'ts %s\\neth1 %s %s 0 0\\nlan2 0 0 1 1\\n' "$(date +%s)" $b $((b / 1000)) > "$F.n" && echo $b > "$U" && mv "$F.n" "$F"
	sleep 2
done
''')
			s.cfg['interval'] = 4
			s.cfg['iptv'] = {'enabled': True, 'vlan': 20, 'upstream': 'eth1', 'sample_interval': 1, 'min_kbps': 500,
				'quality': False, 'names': False, 'decoders': False, 'dhcp': False, 'igmp': False}
			s.start(env={'ISP_TESTER_BRIDGE': br, 'ISP_TESTER_TSMON': ts})
			s.wait(16)
			st = s.state()['iptv']
			log = s.stop()
			self.assertEqual(st['state'], 'playing', log)
			self.assertGreater(st['min'], 5000, st)
			self.assertEqual(st['stall_s'], 0, st)
		finally:
			s.stop() if s.proc.poll() is None else None
			s.close()


class TestLog(unittest.TestCase):
	"""the system log read by one logread -f that keeps running"""

	LINE = '%s daemon.err kernel: NETDEV WATCHDOG: eth1 (mtk_soc_eth): transmit queue 0 timed out\n'

	def setUp(self):
		self.s = Sim()
		self.log = os.path.join(self.s.dir, 'syslog')
		with open(self.log, 'w') as f:
			f.write(self.LINE % time.strftime('%a %b %d %H:%M:%S %Y', time.localtime(time.time() - 3600)))
		# a logread: -l N alone prints the last N lines; -f -l N -t -u -r host
		# port sends the last N and then every new one as a UDP datagram, in
		# logread's remote format
		path = os.path.join(self.s.dir, 'bin/logread')
		with open(path, 'w') as f:
			f.write(LOGREAD_FAKE.replace('@LOG@', self.log).replace('@CALLS@', os.path.join(self.s.dir, 'bin/logread.calls')))
		os.chmod(path, 0o755)

	def tearDown(self):
		if getattr(self.s, 'proc', None) and self.s.proc.poll() is None:
			self.s.stop()
		self.s.close()

	def add(self, n=1):
		with open(self.log, 'a') as f:
			for _ in range(n):
				f.write(self.LINE % time.strftime('%a %b %d %H:%M:%S %Y'))

	def test_one_logread_new_lines_only(self):
		s = self.s
		s.cfg['logread'] = True
		s.start(env={'ISP_TESTER_LOGREAD': os.path.join(s.dir, 'bin/logread')})
		s.wait(3)
		self.add()
		s.wait(4)
		log = s.stop()
		ev = [e for e in s.events() if e['type'] == 'log']
		# the old line (an hour ago) is history; the new one once
		self.assertEqual([(e['d']['kind'], e['d']['n']) for e in ev], [('nic_timeout', 1)], log)
		with open(os.path.join(s.dir, 'bin/logread.calls')) as f:
			calls = f.read().splitlines()
		self.assertEqual(len([c for c in calls if '-f' in c]), 1, calls)
		self.assertEqual([c for c in calls if '-f' not in c], [], calls)

	def test_restarted_logread_no_duplicates(self):
		"""logd restarted: logread -f is started again, its replay is not logged twice"""
		s = self.s
		s.cfg['logread'] = True
		s.cfg['err_cooldown'] = 10
		s.start(env={'ISP_TESTER_LOGREAD': os.path.join(s.dir, 'bin/logread')})
		s.wait(2.5)
		self.add()
		s.wait(2.5)
		subprocess.run(['pkill', '-f', os.path.join(s.dir, 'bin/logread')])
		s.wait(9)
		self.add()
		s.wait(4)
		log = s.stop()
		with open(os.path.join(s.dir, 'bin/logread.calls')) as f:
			calls = f.read().splitlines()
		self.assertEqual(len(calls), 2, calls)
		ev = [e for e in s.events() if e['type'] == 'log']
		# two new lines: one event each (the cooldown is 10 s), the replayed one not again
		self.assertEqual(sum(e['d']['n'] for e in ev), 2, (ev, log))

	def test_dhcp_client_of_the_wan(self):
		"""netifd logs its DHCP clients' output: the WAN's counts, not another's"""
		s = self.s
		s.cfg['logread'] = True
		s.start(env={'ISP_TESTER_LOGREAD': os.path.join(s.dir, 'bin/logread')})
		s.wait(3)
		with open(self.log, 'a') as f:
			for i in ('guest', 'wan'):
				f.write(time.strftime('%a %b %d %H:%M:%S %Y') + f' daemon.notice netifd: {i} (123): udhcpc: lease lost, entering init state\n')
		s.wait(4)
		log = s.stop()
		self.assertEqual([(e['d']['kind'], e['d']['n']) for e in s.events() if e['type'] == 'log'], [('dhcp_fail', 1)], log)

	def test_replay_after_single_lines(self):
		"""the same message once per tick, then logread starts again: the
		replay is recognised by several lines, not by the last one alone"""
		s = self.s
		s.cfg['logread'] = True
		s.cfg['err_cooldown'] = 5
		def other(x):
			with open(self.log, 'a') as f:
				f.write(time.strftime('%a %b %d %H:%M:%S %Y') + f' daemon.info prog: {x}\n')
		s.start(env={'ISP_TESTER_LOGREAD': os.path.join(s.dir, 'bin/logread')})
		s.wait(3)
		self.add()
		s.wait(2.5)
		other('tick')
		s.wait(2.5)
		subprocess.run(['pkill', '-f', os.path.join(s.dir, 'bin/logread')])
		# while it is down: a warning, then the very text of the last line
		# seen (same second in a burst)
		with open(self.log) as f:
			last = f.read().splitlines()[-1]
		self.add()
		with open(self.log, 'a') as f:
			f.write(last + '\n')
		s.wait(12)
		log = s.stop()
		self.assertEqual(sum(e['d']['n'] for e in s.events() if e['type'] == 'log'), 2, log)


SHIM = r'''
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include <sys/syscall.h>
/* the wall clock of the router: this machine's, plus the seconds in $CLOCK_OFF */
time_t time(time_t *t)
{
	struct timespec ts;
	long v = 0;
	const char *p = getenv("CLOCK_OFF");
	FILE *f = p ? fopen(p, "r") : NULL;
	if (f) { if (fscanf(f, "%ld", &v) != 1) v = 0; fclose(f); }
	syscall(SYS_clock_gettime, CLOCK_REALTIME, &ts);
	if (t) *t = ts.tv_sec + v;
	return ts.tv_sec + v;
}
'''


@unittest.skipUnless(have_uloop() and shutil.which('gcc'), 'ucode without the uloop module, or no gcc')
class TestClock(unittest.TestCase):
	"""the clock is set while the collector runs (time() replaced by a preloaded one)"""

	def setUp(self):
		self.s = Sim()
		so, c = (os.path.join(self.s.dir, 'shim' + x) for x in ('.so', '.c'))
		with open(c, 'w') as f:
			f.write(SHIM)
		subprocess.run(['gcc', '-D_GNU_SOURCE', '-shared', '-fPIC', '-o', so, c], check=True)
		self.off = os.path.join(self.s.dir, 'clock.off')
		self.env = {'LD_PRELOAD': so, 'CLOCK_OFF': self.off, 'TZ': 'UTC'}

	def tearDown(self):
		if getattr(self.s, 'proc', None) and self.s.proc.poll() is None:
			self.s.stop()
		self.s.close()

	def clock(self, off):
		with open(self.off + '.new', 'w') as f:
			f.write(str(off))
		os.rename(self.off + '.new', self.off)

	def test_step_of_a_trusted_clock(self):
		"""set right hours after the start: "running for" is no 3 days longer, and
		a restart right after (Save & Apply) does not find the step once more"""
		s = self.s
		s.port('eth1')
		self.clock(-40)
		s.start(env=self.env)
		s.wait(3.5)
		self.clock(0)
		s.wait(3)
		st = s.state()
		self.assertLess(st['ts'] - st['started'], 20)
		self.assertGreaterEqual(st['ts'], st['started'])
		s.stop()
		s.start(env=self.env)
		s.wait(3)
		s.stop()
		by = [e['d']['by'] for e in s.events() if e['type'] == 'clock_step']
		self.assertEqual(len(by), 1, s.log)
		self.assertAlmostEqual(by[0], 40, delta=1)      # (measured in whole seconds)

	def test_log_line_of_before_the_step(self):
		"""a message logged seconds before the first NTP sync, read after it:
		no entry (and no notification) of days ago"""
		s = self.s
		s.port('eth1')
		s.cfg['logread'] = True
		with open(os.path.join(s.proc_dir, 'uptime'), 'w') as f:
			f.write('60.00 1.00\n')
		log = os.path.join(s.dir, 'syslog')
		line = lambda off: time.strftime('%a %b %d %H:%M:%S %Y', time.gmtime(time.time() + off)) + ' daemon.warn pppd[99]: Timeout waiting for PADO packets\n'
		with open(log, 'w') as f:
			f.write(line(-90000))
		self.clock(-86400)
		tool = s.tool('logread', '')
		with open(tool, 'w') as f:
			f.write(LOGREAD_FAKE.replace('@LOG@', log).replace('@CALLS@', tool + '.calls'))
		s.start(env=dict(self.env, ISP_TESTER_LOGREAD=tool, ISP_TESTER_CLOCKFIX='1'))
		# (a line of now is read first: the log is known)
		s.wait(2)
		with open(log, 'a') as f:
			f.write(line(-86400).replace('Timeout waiting for PADO packets', 'hello'))
		s.wait(2.5)
		with open(log, 'a') as f:
			f.write(line(-86400))
		self.clock(0)
		s.wait(3)
		s.stop()
		ev = [e for e in s.events() if e['type'] == 'log']
		self.assertEqual([(e['lvl'], e['d'].get('boot')) for e in ev], [('info', 1)], (ev, s.log))
		self.assertLess(abs(ev[0]['ts'] - time.time()), 20)


	def test_restart_between_the_step_and_the_next_tick(self):
		"""the 1 s IPTV sampler finds the first NTP step; a restart (the stick
		mounted, Save & Apply) before the next main tick found it once more: a
		second entry, and a maintenance longer by the step"""
		s = self.s
		s.port('eth1')
		s.cfg['interval'] = 6
		s.cfg['iptv'] = {'enabled': True, 'device': 'eth1', 'sample_interval': 1}
		with open(os.path.join(s.proc_dir, 'uptime'), 'w') as f:
			f.write('60.00 1.00\n')
		self.clock(-86400)
		with open(os.path.join(s.dir, 'var/maint.pending'), 'w') as f:
			f.write('{"minutes":30}')
		env = dict(self.env, ISP_TESTER_CLOCKFIX='1')
		s.start(env=env)
		# main ticks at 1, 7 and 13 s
		s.wait(9)
		self.clock(0)
		s.wait(2.2)
		s.stop()
		s.start(env=env)
		s.wait(3)
		s.stop()
		ev, now = s.events(), time.time()
		by = [e['d']['by'] for e in ev if e['type'] == 'clock_step']
		self.assertEqual(len(by), 1, s.log)
		self.assertAlmostEqual(by[0], 86400, delta=1)      # (measured in whole seconds)
		self.assertLess(s.state()['maint']['until'] - now, 1900)
		# the last hour's chart of the run before is in the new clock too
		t = s.state()['history']['t']
		self.assertGreaterEqual(len(t), 1)
		self.assertLess(now - t[0], 60)


@unittest.skipUnless(have_uloop(), 'ucode without the uloop module')
class TestOutage(unittest.TestCase):
	"""the cause of an outage in the real collector (the long course of one is
	in tests/uc/test_outage.uc)"""

	def setUp(self):
		self.s = s = Sim()
		s.port('eth1', speed=1000)
		s.port('lan1', speed=1000)
		s.cfg.update({'ports': [], 'wan': {'enabled': True, 'interface': 'wan'}, 'iptv': {'enabled': False}, 'dns': {'enabled': False}})
		os.unlink(os.path.join(s.proc_dir, 'net'))
		os.makedirs(os.path.join(s.proc_dir, 'net'))
		self.wan(True)
		self.env = {'ISP_TESTER_WANSTATUS': os.path.join(s.dir, 'wan.json'), 'ISP_TESTER_TRACEROUTE': '/bin/false', 'ISP_TESTER_ROOT': '/nonexistent',
			'ISP_TESTER_SYSUPGRADE': os.path.join(s.dir, 'sysupgrade.conf'), 'ISP_TESTER_TSMON': '/bin/false', 'ISP_TESTER_NFT': '/bin/false'}
		with open(self.env['ISP_TESTER_SYSUPGRADE'], 'w') as f:
			f.write('/etc/x')

	def tearDown(self):
		if getattr(self.s, 'proc', None) and self.s.proc.poll() is None:
			self.s.stop()
		self.s.close()

	def wan(self, up, uptime=5000):
		with open(os.path.join(self.s.dir, 'wan.json'), 'w') as f:
			json.dump({'up': up, 'uptime': uptime, 'device': 'eth1', 'l3_device': 'eth1', 'proto': 'dhcp', 'data': {'leasetime': 86400},
				'ipv4-address': [{'address': '192.0.2.50', 'mask': 24}] if up else [], 'route': [{'target': '0.0.0.0', 'mask': 0, 'nexthop': '192.0.2.1'}] if up else []}, f)

	def test_cable_out_and_in(self):
		s = self.s
		s.start(env=self.env)
		s.wait(4)
		o = s.state()['outage']
		self.assertIsNone(o['now'], o)
		self.assertEqual(o['port']['dev'], 'eth1')
		self.assertEqual(len(o['layers']), 12)
		s.link('eth1', False)
		self.wan(False)
		s.wait(5)
		o = s.state()['outage']
		self.assertEqual((o['now']['kind'], o['now']['main']['id'], o['now']['main']['g']), ('down', 'K1', 'P'), o)
		s.link('eth1', True)
		self.wan(True, 3)
		s.wait(5)
		o = s.state()['outage']
		self.assertIsNone(o['now'])
		self.assertEqual(o['last']['main']['id'], 'K1')
		log = s.stop()
		self.assertNotIn('failed', log)
		self.assertIn('outage_cause', [e['type'] for e in s.events()])
		with open(os.path.join(s.dir, 'etc/outages.json')) as f:
			j = json.load(f)
		self.assertEqual([(x['main']['id'], x['to'] is not None) for x in j['out']], [('K1', True)])
		self.assertNotIn('192.0.2', json.dumps(j))
		with open(self.env['ISP_TESTER_SYSUPGRADE']) as f:
			self.assertEqual(f.read(), '/etc/x\n' + os.path.join(s.dir, 'etc/outages.json') + '\n')
		self.assertEqual(s.log.count('Reference error'), 0, s.log)

	def test_damaged_journal_and_restart_in_an_outage(self):
		s = self.s
		os.makedirs(os.path.join(s.dir, 'etc'))
		with open(os.path.join(s.dir, 'etc/outages.json'), 'w') as f:
			f.write('{"out": [ {"id": 1, "fr')
		s.start(env=self.env)
		s.wait(3)
		s.link('eth1', False)
		self.wan(False)
		s.wait(4)
		s.stop()
		self.assertTrue(os.path.exists(os.path.join(s.dir, 'etc/outages.json.bad')))
		s.start(env=self.env)
		s.wait(5)
		s.link('eth1', True)
		self.wan(True, 3)
		s.wait(4)
		s.stop()
		with open(os.path.join(s.dir, 'etc/outages.json')) as f:
			j = json.load(f)
		self.assertEqual(len(j['out']), 1, 'one outage over a restart, not two')
		self.assertIsNotNone(j['out'][0]['to'])

	def test_access_point_has_none(self):
		s = self.s
		s.cfg['role'] = 'ap'
		s.start(env=self.env)
		s.wait(3)
		s.stop()
		self.assertIsNone(s.state()['outage'])


if __name__ == '__main__':
	unittest.main(verbosity=2)
