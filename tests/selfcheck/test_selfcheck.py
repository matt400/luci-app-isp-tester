#!/usr/bin/env python3
"""The self-check (selfcheck.uc) on a simulated router: every check has to be able
to fail. Each is tried in order, broken and without data. With the collector itself
where it matters, else with a state written by hand.

    UCODE="ucode -L <modules>" TSMON=/path/to/isp-tester-tsmon python3 tests/selfcheck/test_selfcheck.py
"""
import gzip
import json
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..', '..'))
sys.path.insert(0, os.path.join(ROOT, 'tests/collector'))
import test_collector as T  # noqa: E402

SC = os.path.join(ROOT, 'root/usr/share/isp-tester/selfcheck.uc')
CASES = os.path.join(ROOT, 'tsmon/cases')
DEPS = {'collectd': {'installed': True, 'ping': True, 'ping_on': True, 'ping_hosts': 2, 'ping_ops': 2, 'unixsock': False}}
GW, FAR = '192.0.2.1', '198.51.100.7'
LOG = '%s daemon.info netifd: wan is up\n'


def log_time(ago=60):
	return time.strftime('%a %b %e %H:%M:%S %Y', time.gmtime(time.time() - ago))


class Router(T.Sim):
	"""as the collector's, with the commands and files the self-check looks at"""

	def __init__(self):
		super().__init__()
		self.var, self.run_dir = os.path.join(self.dir, 'var'), os.path.join(self.dir, 'run')
		self.etc = os.path.join(self.dir, 'etc')
		os.makedirs(self.etc)
		self.env = {'PATH': os.path.join(self.dir, 'bin') + ':' + os.environ['PATH'], 'TZ': 'UTC',
			'ISP_TESTER_SYSNET': self.sys, 'ISP_TESTER_RUNDIR': self.run_dir, 'ISP_TESTER_VARDIR': self.var, 'ISP_TESTER_ETC': self.etc,
			'ISP_TESTER_CONFIG': os.path.join(self.dir, 'cfg.json'), 'ISP_TESTER_PROC': self.proc_dir, 'ISP_TESTER_PID': os.path.join(self.dir, 'pid'),
			'ISP_TESTER_PKGROOT': os.path.join(self.dir, 'root'), 'ISP_TESTER_CASES': os.path.join(self.dir, 'cases'), 'ISP_TESTER_DATADIR': '',
			'ISP_TESTER_LOGREAD': os.path.join(self.dir, 'bin/logread'), 'ISP_TESTER_TSMON': os.path.join(self.dir, 'none')}
		self.log_text(LOG % log_time())
		self.req = {'enabled': True, 'deps': DEPS}
		self.cfg.update(interval=2)
		self.proc = None
		self.sc = SC

	def put_file(self, path, text):
		"""(as the collector's, but some of these write from two threads)"""
		tmp = os.path.join(self.dir, f'new.{threading.get_ident()}')
		with open(tmp, 'w') as f:
			f.write(text)
		os.rename(tmp, path)

	def log_text(self, text):
		with open(os.path.join(self.dir, 'log'), 'w') as f:
			f.write(text)
		self.tool('logread', 'cat "$(dirname "$0")/../log"\n')

	def j(self, path, data):
		self.put_file(path, data if isinstance(data, str) else json.dumps(data))

	def state_file(self, **kw):
		"""a state by hand: in order, everything at rest"""
		st = {'ts': int(time.time()), 'started': int(time.time()) - 900, 'interval': 2, 'watchdog': {'timeout': 60, 'last': int(time.time()), 'err': None},
			'ports': {'list': []}, 'ntp': {'state': 'synced'}}
		st.update(kw)
		self.j(os.path.join(self.var, 'state.json'), st)

	def own(self, pid, first=True):
		"""this process belongs to the simulated router"""
		p = os.path.join(self.proc_dir, str(pid))
		if not os.path.lexists(p):
			os.symlink(f'/proc/{pid}', p)
		if first:
			with open(os.path.join(self.dir, 'pid'), 'w') as f:
				f.write(f'{pid}\n')

	def job(self, name, ms=60, env=None):
		"""one job: { id: result }"""
		self.j(self.env['ISP_TESTER_CONFIG'], self.cfg)
		self.j(os.path.join(self.var, 'selfcheck.req'), self.req)
		out = os.path.join(self.dir, 'out.' + name)
		r = subprocess.run(T.UCODE + [self.sc, 'job', name, out], env={**os.environ, **self.env, **(env or {})}, capture_output=True, text=True, timeout=ms)
		if r.returncode:
			raise AssertionError(r.stderr)
		with open(out) as f:
			return {x['id']: x for x in json.load(f)}

	def all(self, env=None, wait=True):
		self.j(self.env['ISP_TESTER_CONFIG'], self.cfg)
		self.j(os.path.join(self.var, 'selfcheck.req'), self.req)
		p = subprocess.Popen(T.UCODE + [self.sc, 'run'], env={**os.environ, **self.env, **(env or {})}, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
		if not wait:
			return p
		_, err = p.communicate(timeout=75)
		if err:
			raise AssertionError(err)
		return self.result()

	def result(self):
		with open(os.path.join(self.var, 'selfcheck.json')) as f:
			r = json.load(f)
		return r, {x['id']: x for x in r['list']}

	def files(self):
		out = {}
		for d in (self.run_dir, self.etc, self.var):
			for n in sorted(os.listdir(d)):
				p = os.path.join(d, n)
				if os.path.isfile(p) and not n.startswith('selfcheck.'):
					with open(p, 'rb') as f:
						out[p] = f.read()
		return out


class Base(unittest.TestCase):
	def setUp(self):
		self.s = Router()
		self.more = []

	def tearDown(self):
		for p in self.more:
			p.kill()
			p.wait()
		if self.s.proc and self.s.proc.poll() is None:
			self.s.proc.send_signal(signal.SIGCONT)
			self.s.stop()
		self.s.close()

	def is_(self, got, st, c, **d):
		self.assertEqual((got['st'], got['c']), (st, c), got)
		for k, v in d.items():
			self.assertEqual(got['d'].get(k), v, got)
		return got


@unittest.skipUnless(T.have_uloop(), 'ucode without the uloop module')
class TestWithCollector(Base):

	def collector(self):
		self.s.start(env=self.s.env)
		self.s.own(self.s.proc.pid)
		self.s.wait(3)

	def traffic(self, dev, kbps):
		"""counts on until the end of the test"""
		v, end = [10 ** 9], threading.Event()

		def go():
			last = time.time()
			while not end.wait(0.03):
				now = time.time()
				v[0] += kbps[0] * 125 * (now - last)
				last = now
				self.s.write(dev + '/statistics/rx_bytes', int(v[0]))
		t = threading.Thread(target=go)
		t.start()
		self.addCleanup(t.join)
		self.addCleanup(end.set)

	def test_in_order_and_nothing_is_changed(self):
		s = self.s
		s.port('lan1', speed=1000)
		self.traffic('lan1', [20000])
		self.collector()
		s.stop()
		before = s.files()
		with open(os.path.join(s.var, 'stopped'), 'w') as f:      # (as the init script)
			f.write('%d\n' % time.time())
		s.start(env=s.env)
		s.own(s.proc.pid)
		s.wait(3)
		r, x = s.all()
		self.assertEqual(r['state'], 'done')
		self.is_(x['service'], 'ok', 'one')
		self.is_(x['fresh'], 'ok', 'changes')
		self.is_(x['ports'], 'ok', 'same', n=1)
		self.is_(x['rate'], 'ok', 'same', n=1)
		self.is_(x['files'], 'ok', 'fine')
		self.is_(x['folder'], 'ok', 'ram')
		self.is_(x['cause'], 'ok', 'all', n=13, ok=13)
		for i in ('ping', 'wan', 'collectd', 'vlan', 'tvch', 'tvflow', 'querier', 'tvport', 'tsmon', 'loss'):
			self.assertEqual(x[i]['st'], 'na', x[i])
		self.assertEqual([i for i in x if x[i]['st'] == 'problem'], [], x)
		self.assertLess(r['took'], 30)
		# nothing of it in the timeline, no setting, nothing left behind
		s.stop()
		after = s.files()
		new = json.loads(after[os.path.join(s.run_dir, 'events.json')])
		old = json.loads(before[os.path.join(s.run_dir, 'events.json')])
		self.assertLessEqual({e['type'] for e in new[len(old):]}, {'monitor_start', 'data_gap'})
		self.assertEqual([n for n in os.listdir(s.var) if n.startswith('selfcheck.')], ['selfcheck.json'])
		self.assertEqual([n for n in os.listdir(s.run_dir) if 'selfcheck' in n], [])

	def test_hangs(self):
		"""the check itself comes to its end"""
		s = self.s
		s.port('lan1', speed=1000)
		self.collector()
		s.proc.send_signal(signal.SIGSTOP)
		r, x = s.all()
		self.assertEqual(r['state'], 'done')
		self.is_(x['service'], 'ok', 'one')
		self.is_(x['fresh'], 'problem', 'stuck')
		self.assertEqual((x['ports']['st'], x['rate']['st']), ('unknown', 'unknown'))

	def test_two_of_them(self):
		s = self.s
		self.collector()
		p = subprocess.Popen(['bash', '-c', 'exec -a /usr/bin/ucode sleep 60'])
		self.more.append(p)
		d = os.path.join(s.proc_dir, str(p.pid))
		os.makedirs(d)
		with open(os.path.join(d, 'cmdline'), 'w') as f:
			f.write('/usr/bin/ucode\0/usr/share/isp-tester/collector.uc\0')
		self.is_(s.job('service')['service'], 'problem', 'many', n=2)

	def test_a_port_that_is_read_twice_as_fast(self):
		"""the counters of the self-check run at half the speed of the collector's:
		for it, the collector doubles them"""
		s = self.s
		s.port('lan1', speed=1000)
		s.port('lan2', speed=100, up=False)
		self.traffic('lan1', [20000])
		self.collector()
		other = os.path.join(s.dir, 'sys2')
		shutil.copytree(s.sys, other, symlinks=True)
		end = threading.Event()

		def go():
			while not end.wait(0.03):
				try:
					with open(os.path.join(s.sys, 'lan1/statistics/rx_bytes')) as f:
						v = int(f.read()) // 2
				except (OSError, ValueError):
					continue
				with open(os.path.join(s.dir, 'new2'), 'w') as f:
					f.write(f'{v}\n')
				os.rename(os.path.join(s.dir, 'new2'), os.path.join(other, 'lan1/statistics/rx_bytes'))
		t = threading.Thread(target=go)
		t.start()
		self.addCleanup(t.join)
		self.addCleanup(end.set)
		time.sleep(0.5)
		x = s.job('watch', env={'ISP_TESTER_SYSNET': other})
		self.is_(x['ports'], 'ok', 'same')
		self.is_(x['rate'], 'problem', 'differ')
		self.assertEqual([(b['dev'], b['k']) for b in x['rate']['d']['bad']], [('lan1', 'rx')])
		# lan1 and lan2 in each other's place
		end.set()
		t.join()
		for a, b in (('carrier', 0), ('operstate', 'down')):
			with open(os.path.join(other, 'lan1', a), 'w') as f:
				f.write(f'{b}\n')
		for a, b in (('carrier', 1), ('operstate', 'up')):
			with open(os.path.join(other, 'lan2', a), 'w') as f:
				f.write(f'{b}\n')
		x = s.job('watch', env={'ISP_TESTER_SYSNET': other})
		self.is_(x['ports'], 'problem', 'differ')
		self.assertEqual([(b['dev'], b['what']) for b in x['ports']['d']['bad']], [('lan1', 'link'), ('lan2', 'link')])

	def test_little_traffic(self):
		s = self.s
		s.port('lan1', speed=1000)
		self.traffic('lan1', [40])
		self.collector()
		self.is_(s.job('watch')['rate'], 'unknown', 'small')


class TestAlone(Base):
	"""without a collector"""

	def test_none(self):
		self.is_(self.s.job('service')['service'], 'problem', 'none')
		x = self.s.job('watch')
		self.is_(x['fresh'], 'problem', 'no_state')
		self.is_(x['rate'], 'unknown', 'no_state')

	def test_switched_off_by_the_user(self):
		s = self.s
		s.req['enabled'] = False
		r, x = s.all()
		self.assertTrue(r['off'])
		self.is_(x['service'], 'na', 'off')
		self.is_(x['fresh'], 'na', 'off')
		self.is_(x['cause'], 'ok', 'all')
		self.assertEqual([i for i in x if x[i]['st'] == 'problem'], [], x)

	def test_an_old_state(self):
		self.s.state_file(ts=int(time.time()) - 100)
		self.is_(self.s.job('watch')['fresh'], 'problem', 'old')
		self.is_(self.s.job('watchdog')['watchdog'], 'unknown', 'no_state')

	def test_watchdog(self):
		s, now = self.s, int(time.time())
		ev = os.path.join(s.run_dir, 'events.json')
		s.state_file()
		self.is_(s.job('watchdog')['watchdog'], 'unknown', 'no_events')
		s.j(ev, [{'ts': now - 90000, 'type': 'collector_restart', 'd': {'why': 'hung'}}, {'ts': now - 100, 'type': 'collector_restart', 'd': {'why': 'stopped'}}])
		self.is_(s.job('watchdog')['watchdog'], 'ok', 'fine')
		s.j(ev, [{'ts': now - 100, 'type': 'collector_restart', 'd': {'why': 'hung'}}])
		self.is_(s.job('watchdog')['watchdog'], 'problem', 'restarts', n=1, last=now - 100)
		s.j(ev, [])
		s.state_file(watchdog={'err': 'ubus', 'last': None})
		self.is_(s.job('watchdog')['watchdog'], 'problem', 'refused')
		s.state_file(watchdog={'err': None, 'last': None})
		self.is_(s.job('watchdog')['watchdog'], 'unknown', 'never')

	def pkg(self, name, ver, apk=False):
		p = os.path.join(self.s.dir, 'root', 'lib/apk/db/installed' if apk else f'usr/lib/opkg/info/{name}.control')
		os.makedirs(os.path.dirname(p), exist_ok=True)
		with open(p, 'a') as f:
			f.write(f'C:Q1abc=\nP:{name}\nV:{ver}\nA:noarch\n\n' if apk else f'Package: {name}\nVersion: {ver}\nDepends: libc\n')

	def test_versions(self):
		s = self.s
		s.env['ISP_TESTER_TSMON'] = '/bin/true'
		self.is_(s.job('tsmon')['versions'], 'unknown', 'no_pkg')
		for apk in (False, True):
			shutil.rmtree(os.path.join(s.dir, 'root'), ignore_errors=True)
			self.pkg('luci-app-isp-tester', '0.2.40-r1', apk)
			self.pkg('isp-tester-tsmon', '0.2.40-r3', apk)
			self.is_(s.job('tsmon')['versions'], 'ok', 'same', a='0.2.40')
			shutil.rmtree(os.path.join(s.dir, 'root'))
			self.pkg('luci-app-isp-tester', '0.2.41-1', apk)
			self.pkg('isp-tester-tsmon', '0.2.40-1', apk)
			self.is_(s.job('tsmon')['versions'], 'problem', 'differ', a='0.2.41-1', b='0.2.40-1')

	def test_tsmon(self):
		s = self.s
		s.cfg['iptv'] = {'enabled': True, 'vlan': 30, 'quality': False}
		x = s.job('tsmon')
		self.is_(x['tsmon'], 'na', 'optional')
		self.is_(x['versions'], 'na', 'no_tsmon')
		s.cfg['iptv']['quality'] = True
		x = s.job('tsmon')
		self.is_(x['tsmon'], 'problem', 'missing')
		self.is_(x['versions'], 'unknown', 'no_tsmon')
		s.env['ISP_TESTER_TSMON'] = '/bin/true'
		self.is_(s.job('tsmon')['tsmon'], 'unknown', 'no_state')
		s.state_file(iptv={'vlan': {'upstream': None}}, interval=60)
		self.is_(s.job('tsmon')['tsmon'], 'unknown', 'no_port')
		s.state_file(iptv={'vlan': {'upstream': 'eth1'}}, interval=60)
		self.is_(s.job('tsmon')['tsmon'], 'problem', 'stopped')
		d = os.path.join(s.proc_dir, '4000000')
		os.makedirs(d)
		with open(os.path.join(d, 'cmdline'), 'w') as f:
			f.write('/usr/sbin/isp-tester-tsmon\0-i\0eth1\0-o\0' + s.var + '/tsmon.json\0')
		s.state_file(iptv={'vlan': {'upstream': 'eth1'}}, interval=60)
		self.is_(s.job('tsmon')['tsmon'], 'problem', 'silent')
		s.j(os.path.join(s.var, 'tsmon.json'), {'ts': int(time.time()), 'groups': []})
		self.is_(s.job('tsmon')['tsmon'], 'ok', 'runs')

	def collectd(self, age=5):
		"""a collectd that answers on its socket"""
		import socket
		p = os.path.join(self.s.dir, 'sock')
		srv = socket.socket(socket.AF_UNIX)
		srv.bind(p)
		srv.listen(4)

		def go():
			while True:
				try:
					c, _ = srv.accept()
				except OSError:
					return
				f = c.makefile('rw')
				for line in f:
					f.write('1 Value found\nvalue=0.0\n' if line.startswith('GETVAL') else
						'2 Values found\n%d.0 r/ping/ping-192.0.2.1\n%d.0 r/ping/ping_droprate-192.0.2.1\n' % ((time.time() - age,) * 2))
					f.flush()
				c.close()
		threading.Thread(target=go, daemon=True).start()
		self.addCleanup(srv.close)
		return p

	def test_collectd(self):
		s = self.s
		s.cfg['wan'] = {'enabled': True, 'interface': 'wan'}
		s.req['deps'] = None
		self.is_(s.job('collectd')['collectd'], 'unknown', 'no_deps')
		for d, c in (({'installed': False}, 'missing'), ({'ping': False}, 'missing'), ({'ping_on': False}, 'ping_off'), ({'ping_hosts': 0}, 'ping_off')):
			s.req['deps'] = {'collectd': dict(DEPS['collectd'], **d)}
			self.is_(s.job('collectd')['collectd'], 'problem', c)
		s.cfg['role'] = 'ap'
		self.is_(s.job('collectd')['collectd'], 'na', 'ap')
		s.cfg['role'] = 'main'
		s.req['deps'] = DEPS
		s.state_file(wan={'source': {'type': 'rrd'}}, interval=60)
		self.is_(s.job('collectd')['collectd'], 'ok', 'rrd')
		s.state_file(wan={'source': {'type': None}}, interval=60)
		self.is_(s.job('collectd')['collectd'], 'problem', 'no_socket')
		s.cfg['wan']['collectd_socket'] = os.path.join(s.dir, 'nothing')
		self.is_(s.job('collectd')['collectd'], 'problem', 'no_answer')
		s.cfg['wan']['collectd_socket'] = self.collectd()
		self.is_(s.job('collectd')['collectd'], 'ok', 'fresh', n=1)

	def test_collectd_old_values(self):
		s = self.s
		s.cfg['wan'] = {'enabled': True, 'collectd_socket': self.collectd(500)}
		self.is_(s.job('collectd')['collectd'], 'problem', 'old')

	def test_files(self):
		s, now = self.s, int(time.time())
		f = lambda n: os.path.join(s.run_dir, n)
		self.is_(s.job('files')['files'], 'na', 'none')
		ev = [{'ts': now - 50, 'type': 'a'}, {'ts': now - 5, 'type': 'b'}]
		s.j(f('events.json'), ev)
		s.j(f('history.json'), {'t': [1, 2], 's': {'x': [0, 1]}})
		s.j(f('channels.json'), {})
		s.j(os.path.join(s.etc, 'outages.json'), {'out': [], 'chg': []})
		s.j(f('samples.csv'), 'time,a,b\n1,,\n2,3,4\n')
		self.is_(s.job('files')['files'], 'ok', 'fine', n=5, ev=2)

		def bad(name, text, why, good):
			s.j(f(name), text)
			g = self.is_(s.job('files')['files'], 'problem', 'bad')
			self.assertEqual([(b['f'], b['why']) for b in g['d']['bad']], [(name, why)])
			s.j(f(name), good)
		bad('events.json', json.dumps(ev)[:-9], 'broken', ev)
		bad('events.json', ev[::-1], 'order', ev)
		bad('events.json', ev + [{'ts': now + 4000, 'type': 'c'}], 'future', ev)
		bad('history.json', {'t': [1, 2], 's': {'x': [0]}}, 'broken', {'t': [], 's': {}})
		bad('samples.csv', 'time,a,b\n1,2\n2,3,4\n', 'columns', 'time,a,b\n')
		# another router's clock is ahead: not this one's fault
		s.j(f('events.json'), ev + [{'ts': now + 4000, 'type': 'c', 'host': 'r2'}])
		self.is_(s.job('files')['files'], 'ok', 'fine')
		os.unlink(f('events.json'))
		s.state_file(interval=60)
		self.is_(s.job('files')['files'], 'problem', 'no_events')
		s.state_file(interval=60, started=now - 10)
		self.is_(s.job('files')['files'], 'ok', 'fine')

	def test_folder(self):
		s = self.s
		self.is_(s.job('folder')['folder'], 'ok', 'ram')
		self.assertEqual(os.listdir(s.run_dir), [])
		full = "echo 'Filesystem 1024-blocks Used Available Capacity Mounted on'; echo 'x 100 %s %s 99%% %s'\n"
		s.tool('df', full % (90, 10, '/tmp/x'))
		self.is_(s.job('folder')['folder'], 'problem', 'full')
		s.tool('df', 'exit 1\n')
		self.is_(s.job('folder')['folder'], 'unknown', 'no_df')
		# on a stick: linked, mounted, there
		stick = os.path.join(s.dir, 'stick')
		os.makedirs(stick + '/isp-tester')
		s.env['ISP_TESTER_DATADIR'] = stick
		self.is_(s.job('folder')['folder'], 'problem', 'not_used')
		os.rmdir(s.run_dir)
		os.symlink(stick + '/isp-tester', s.run_dir)
		s.tool('df', full % (0, 999999, stick))
		self.is_(s.job('folder')['folder'], 'ok', 'stick')
		s.tool('df', full % (0, 999999, '/overlay'))
		self.is_(s.job('folder')['folder'], 'problem', 'not_mounted')
		shutil.rmtree(stick)
		self.is_(s.job('folder')['folder'], 'problem', 'gone')

	def test_a_folder_that_cannot_be_written(self):
		s = self.s
		os.rmdir(s.run_dir)
		os.symlink('/proc/self', s.run_dir)      # (root may write anywhere else)
		self.is_(s.job('folder')['folder'], 'problem', 'no_write')
		os.unlink(s.run_dir)
		os.makedirs(s.run_dir)
		if subprocess.run(['mount', '-t', 'tmpfs', '-o', 'size=16k', 'tmpfs', s.run_dir], capture_output=True).returncode:
			self.skipTest('no right to mount a full file system')
		try:
			with open(os.path.join(s.run_dir, 'all'), 'wb') as f:
				f.write(bytes(16384))
			self.is_(s.job('folder')['folder'], 'problem', 'no_write')
		finally:
			subprocess.run(['umount', s.run_dir], check=True)

	def test_clock(self):
		s = self.s
		self.is_(s.job('clock')['clock'], 'unknown', 'not_heard')
		s.j(os.path.join(s.var, 'ntp.last'), {'action': 'stratum', 'stratum': 3})
		self.is_(s.job('clock')['clock'], 'ok', 'synced')
		for st, want, c in (('unsynced', 'problem', 'unsynced'), ('off', 'problem', 'no_client'), ('unknown', 'unknown', 'not_heard')):
			s.state_file(ntp={'state': st}, interval=60)
			self.is_(s.job('clock')['clock'], want, c)

	def test_log(self):
		s = self.s
		self.is_(s.job('log')['log'], 'ok', 'clean', h=0)
		s.log_text(LOG % log_time(90000) + '%s daemon.err ucode[7]: isp-tester: tick failed: old\n' % log_time(88000))
		self.is_(s.job('log')['log'], 'ok', 'clean', h=24)
		s.log_text(LOG % log_time() + '%s daemon.err ucode[7]: isp-tester: tick failed: no answer of 192.0.2.77\n' % log_time())
		g = self.is_(s.job('log')['log'], 'problem', 'errors', n=1)
		self.assertNotIn('192.0.2.77', json.dumps(g))
		s.tool('logread', 'exit 1\n')
		self.is_(s.job('log')['log'], 'unknown', 'no_log')
		s.env['ISP_TESTER_LOGREAD'] = '/bin/true'
		self.is_(s.job('log')['log'], 'unknown', 'no_log')


class TestMeasures(Base):
	"""the tester's state by hand against commands that answer from files"""

	def setUp(self):
		super().setUp()
		s = self.s
		s.cfg['wan'] = {'enabled': True, 'interface': 'wan', 'ping_read_s': 1}
		s.cfg['iptv'] = {'enabled': True, 'vlan': 30, 'names': True}
		self.wan = {'device': 'eth1.10', 'session': {'up': True}, 'source': {'gateway': GW},
			'targets': [{'host': GW, 'loss': 0}, {'host': FAR, 'loss': 0}, {'host': '203.0.113.3', 'loss': 100, 'own': True}]}
		self.iptv = {'state': 'playing', 'vlan': {'bridge': 'br', 'upstream': 'eth1', 'ports': ['eth1', 'lan1']},
			'bridge': {'snooping': '1', 'mdb': [{'grp': '239.9.9.9', 'port': 'lan1'}]}}
		s.port('eth1')
		self.answers = os.path.join(s.dir, 'up')
		os.makedirs(self.answers)
		s.tool('ping', 'for h; do :; done; [ -e "$(dirname "$0")/../up/$h" ]\n')
		self.reach(GW, FAR)
		self.system()
		self.fresh()

	def reach(self, *hosts):
		for h in os.listdir(self.answers):
			os.unlink(os.path.join(self.answers, h))
		for h in hosts:
			open(os.path.join(self.answers, h), 'w').close()

	def system(self, up=True, dev='eth1.10', gw=GW, ports=('eth1', 'lan1', 'br'), mdb=('239.9.9.9', '239.255.255.250'), kbps=0):
		s = self.s
		say = lambda x: "cat <<'X'\n%s\nX\n" % json.dumps(x)
		s.tool('ubus', say({'up': up, 'l3_device': dev, 'route': [{'target': '0.0.0.0', 'mask': 0, 'nexthop': gw}] if up else []}))
		s.tool('ip', f"echo 'default via {gw} dev {dev} proto static'\n")
		t0 = time.time()
		s.tool('bridge', 'case "$*" in\n*"-s vlan show"*) now=$(date +%s%N); b=$(( (now / 1000000 - ' + str(int(t0 * 1000)) + ') * ' + str(kbps) + ' / 8 + 5000 ));\n'
			'echo "[{\\"ifname\\":\\"eth1\\",\\"vlans\\":[{\\"vid\\":30,\\"rx_bytes\\":$b}]}]" ;;\n*"vlan show"*)\n' + say([{'ifname': p, 'vlans': [{'vlan': 20, 'vlanEnd': 40}]} for p in ports]) +
			';;\n*mdb*)\n' + say([{'mdb': [{'dev': 'br', 'port': 'lan1', 'grp': g, 'vid': 30} for g in mdb], 'router': {}}]) + ';;\nesac\n')

	def fresh(self, live=False, **kw):
		"""live: written again every second, as the collector does"""
		self.s.state_file(wan=self.wan, iptv=self.iptv, **kw)
		if live:
			end = threading.Event()

			def go():
				while not end.wait(1):
					self.s.state_file(wan=self.wan, iptv=self.iptv, **kw)
			t = threading.Thread(target=go)
			t.start()
			self.addCleanup(t.join)
			self.addCleanup(end.set)

	def test_ping(self):
		s = self.s
		self.is_(s.job('ping')['ping'], 'ok', 'agrees', n=2, up=2)
		# the Internet is gone, and the tester says so: that is right
		self.reach()
		self.wan['targets'][0]['loss'] = self.wan['targets'][1]['loss'] = 100
		self.fresh(True)
		self.is_(s.job('ping')['ping'], 'ok', 'agrees', up=0)
		# it says so, and they answer
		self.reach(GW, FAR)
		g = self.is_(s.job('ping')['ping'], 'problem', 'differ')
		self.assertEqual([b['host'] for b in g['d']['bad']], [GW, FAR])
		# some of the pings are lost: no contradiction, whatever answers
		self.wan['targets'][0]['loss'] = self.wan['targets'][1]['loss'] = 40
		time.sleep(1.2)
		self.is_(s.job('ping')['ping'], 'ok', 'agrees')
		self.wan['targets'] = []
		time.sleep(1.2)
		self.is_(s.job('ping')['ping'], 'unknown', 'no_targets')

	def test_ping_the_other_way_round(self):
		self.reach(GW)
		self.fresh(True)
		g = self.is_(self.s.job('ping')['ping'], 'problem', 'differ')
		self.assertEqual([b['host'] for b in g['d']['bad']], [FAR])

	def test_an_outage_that_begins_now(self):
		self.reach()
		self.fresh(True)
		threading.Timer(2, lambda: [t.update(loss=100) for t in self.wan['targets']]).start()
		self.is_(self.s.job('ping')['ping'], 'unknown', 'changing')

	def test_no_ping_command(self):
		self.s.tool('ping', 'exit 127\n')
		self.is_(self.s.job('ping')['ping'], 'unknown', 'no_ping')

	def test_wan(self):
		s = self.s
		self.is_(s.job('wan')['wan'], 'ok', 'same')
		self.fresh(True)
		for kw, what in (({'gw': '192.0.2.254'}, 'gw'), ({'dev': 'eth0'}, 'dev'), ({'up': False}, 'up')):
			self.system(**kw)
			g = self.is_(s.job('wan')['wan'], 'problem', 'differ')
			self.assertIn(what, [b['what'] for b in g['d']['bad']])
		self.wan['session']['up'] = False
		time.sleep(1.2)
		self.is_(s.job('wan')['wan'], 'ok', 'down')
		s.tool('ubus', 'exit 4\n')
		self.is_(s.job('wan')['wan'], 'unknown', 'no_ubus')

	def test_vlan(self):
		s = self.s
		self.is_(s.job('vlan')['vlan'], 'ok', 'same', n=2)
		self.fresh(True)
		self.system(ports=('eth1', 'lan3'))
		self.is_(s.job('vlan')['vlan'], 'problem', 'differ', ports='lan1, lan3')
		s.tool('bridge', 'exit 1\n')
		self.is_(s.job('vlan')['vlan'], 'unknown', 'no_bridge')

	def test_channels(self):
		s = self.s
		self.iptv['state'] = 'idle'
		self.fresh()
		x = s.job('tv')
		self.is_(x['tvch'], 'na', 'nobody')
		self.is_(x['tvflow'], 'na', 'nobody')
		self.iptv['state'] = 'playing'
		self.fresh(True)
		x = s.job('tv')
		self.is_(x['tvch'], 'ok', 'same', n=1)
		self.is_(x['tvflow'], 'unknown', 'no_tsmon')
		self.system(mdb=('239.8.8.8',))
		self.is_(s.job('tv')['tvch'], 'problem', 'differ', more='239.9.9.9', less='239.8.8.8')
		s.tool('bridge', 'exit 1\n')
		self.is_(s.job('tv')['tvch'], 'unknown', 'no_table')
		self.iptv['bridge']['snooping'] = '0'
		time.sleep(1.2)
		self.is_(s.job('tv')['tvch'], 'na', 'no_snooping')

	def test_bitrate(self):
		s = self.s
		self.fresh(True)
		end = threading.Event()

		def go():
			while not end.wait(0.5):
				s.j(os.path.join(s.dir, 'var/tsmon.json'), {'ts': int(time.time()), 'groups': [{'grp': '239.9.9.9', 'idle': 0, 'kbps': 8000}, {'grp': '239.9.9.8', 'idle': 30, 'kbps': 4000}]})
		t = threading.Thread(target=go)
		t.start()
		self.addCleanup(t.join)
		self.addCleanup(end.set)
		self.system(kbps=8100)
		self.is_(s.job('tv')['tvflow'], 'ok', 'same', a=8000)
		self.system(kbps=4000)
		self.is_(s.job('tv')['tvflow'], 'problem', 'differ')
		self.system(kbps=20000)
		self.is_(s.job('tv')['tvflow'], 'unknown', 'other')

	def test_settings(self):
		s = self.s
		x = s.job('set')
		self.is_(x['querier'], 'na', 'unmanaged')
		self.is_(x['tvport'], 'na', 'unused')
		s.cfg['querier'] = {'mode': 'router'}
		s.cfg['tvport'] = {'ports': ['lan1']}
		x = s.job('set')
		self.is_(x['querier'], 'unknown', 'no_state')
		self.is_(x['tvport'], 'unknown', 'no_state')
		self.iptv['querier'] = {'mode': 'router', 'diff': []}
		self.iptv['tvport'] = {'diff': [], 'active': ['lan1'], 'ports': [{'port': 'lan1', 'have': 2}]}
		self.fresh()
		x = s.job('set')
		self.is_(x['querier'], 'ok', 'as_set')
		self.is_(x['tvport'], 'ok', 'as_set', n=1)
		self.iptv['querier']['diff'] = ['filter']
		self.iptv['tvport'].update(diff=['lan1'], active=[])
		self.fresh()
		x = s.job('set')
		self.is_(x['querier'], 'problem', 'differ', what='filter')
		self.is_(x['tvport'], 'problem', 'differ', ports='lan1')
		self.iptv['querier']['diff'] = ['unreadable']
		self.iptv['tvport'].update(diff=[], ports=[{'port': 'lan1', 'have': None}])
		self.fresh()
		x = s.job('set')
		self.is_(x['querier'], 'unknown', 'unreadable')
		self.is_(x['tvport'], 'unknown', 'unreadable')

	def test_a_test_started_meanwhile(self):
		"""what was compared while something is interrupted on purpose says nothing"""
		self.fresh(True)
		self.system(gw='192.0.2.254')
		open(os.path.join(self.s.var, 'outage.undo'), 'w').close()
		self.is_(self.s.job('wan')['wan'], 'unknown', 'busy', what='outage')

	def test_a_command_that_never_ends(self):
		"""only its own check is not known"""
		s = self.s
		self.fresh(True)
		s.tool('ubus', 'exec sleep 300\n')
		s.tool('logread', 'exec sleep 300\n')
		r, x = s.all()
		self.assertEqual(r['state'], 'done')
		self.assertLess(r['took'], 60)
		self.is_(x['wan'], 'unknown', 'no_ubus')
		self.is_(x['log'], 'unknown', 'no_log')
		self.is_(x['vlan'], 'ok', 'same')
		self.is_(x['cause'], 'ok', 'all')

	def test_no_address_in_the_text_to_pass_on(self):
		s = self.s
		self.fresh(True)
		self.system(gw='192.0.2.254', mdb=('239.8.8.8',))
		self.reach()
		r, x = s.all()
		self.assertEqual((x['wan']['st'], x['ping']['st'], x['tvch']['st']), ('problem',) * 3)
		self.assertIn(GW, json.dumps(r['list']))
		safe = json.dumps(r['safe'])
		for t in ('192.0.2.', FAR, '239.', 'eth1.10'):
			self.assertNotIn(t, safe)
		self.assertEqual([i['id'] for i in r['safe']], [i['id'] for i in r['list']])

	def test_access_point(self):
		"""no Internet of its own, no IPTV, nothing measured yet: no false alarm"""
		s = self.s
		s.cfg.update(role='ap', iptv={'enabled': False})
		self.wan = None
		self.iptv = None
		s.req['deps'] = {'collectd': {'installed': False}}
		s.tool('ubus', 'exit 4\n')
		s.j(os.path.join(s.run_dir, 'events.json'), [])
		self.fresh(True)
		_, x = s.all()
		self.assertEqual([i for i in x if x[i]['st'] == 'problem'], ['service'], x)

	def test_killed_in_the_middle(self):
		s = self.s
		self.fresh()
		before = s.files()
		p = s.all(wait=False)
		time.sleep(1.5)
		p.kill()
		p.wait()
		p.stderr.close()
		self.assertEqual(s.result()[0]['state'], 'running')
		time.sleep(1)
		self.assertEqual({k: v for k, v in s.files().items() if not k.endswith('state.json')}, {k: v for k, v in before.items() if not k.endswith('state.json')})
		self.assertEqual(os.listdir(s.run_dir), [])


class TestJudges(Base):
	def setUp(self):
		super().setUp()
		self.cases = self.s.env['ISP_TESTER_CASES']
		shutil.copytree(CASES, self.cases)
		self.s.env['ISP_TESTER_TSMON'] = os.environ['TSMON']

	def test_losses(self):
		s = self.s
		self.is_(s.job('loss')['loss'], 'ok', 'all', n=14, ok=14)
		self.assertEqual([n for n in os.listdir(s.var) if 'pcap' in n], [])
		# a damaged recording is not the helper's fault
		p = os.path.join(self.cases, '10.pcap.gz')
		with open(p, 'rb') as f:
			whole = f.read()
		with open(p, 'wb') as f:
			f.write(whole[:900])
		g = self.is_(s.job('loss')['loss'], 'unknown', 'not_tried', ok=13)
		self.assertEqual(g['d']['names'], ['one datagram lost'])
		with open(p, 'wb') as f:
			f.write(gzip.compress(gzip.decompress(whole)))
		# another helper: hears no loss at all / says nothing
		s.env['ISP_TESTER_TSMON'] = s.tool('deaf', "echo '{\"groups\":[{\"cc\":0}],\"loss\":[]}'\n")
		g = self.is_(s.job('loss')['loss'], 'problem', 'wrong', ok=9)
		self.assertIn({'name': 'one datagram lost', 'truth': 'loss', 'got': 'none'}, g['d']['bad'])
		s.env['ISP_TESTER_TSMON'] = '/bin/false'
		self.is_(s.job('loss')['loss'], 'problem', 'wrong', ok=0)
		shutil.rmtree(self.cases)
		self.is_(s.job('loss')['loss'], 'unknown', 'no_cases')
		s.env['ISP_TESTER_TSMON'] = '/nothing'
		self.is_(s.job('loss')['loss'], 'na', 'no_tsmon')

	def test_a_broken_rule(self):
		"""in a copy of the package: T1 needs something else now"""
		s = self.s
		pkg = os.path.join(s.dir, 'isp-tester')
		shutil.copytree(os.path.dirname(SC), pkg)
		p = os.path.join(pkg, 'lib/wancause.uc')
		with open(p) as f:
			src = f.read()
		self.assertIn("const T1 = [ [ 'gw_arp', false ]", src)
		with open(p, 'w') as f:
			f.write(src.replace("const T1 = [ [ 'gw_arp', false ]", "const T1 = [ [ 'gw_arp', true ]"))
		s.sc = os.path.join(pkg, 'selfcheck.uc')
		g = self.is_(s.job('cause')['cause'], 'problem', 'wrong', n=13, ok=11)
		self.assertEqual({(b['truth'], b['got']) for b in g['d']['bad']}, {('T1', 'unknown')})
		self.assertIn('one CRC error does not hide the gateway', [b['name'] for b in g['d']['bad']])
		os.unlink(os.path.join(pkg, 'cause-cases.json'))
		self.is_(s.job('cause')['cause'], 'unknown', 'no_cases')


if __name__ == '__main__':
	unittest.main(verbosity=2)
