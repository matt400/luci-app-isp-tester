#!/usr/bin/env python3
"""Failures brought about by hand (tvfault-run.uc) on a real bridge.

Every test has namespaces of its own: a router (bridge br0 with IGMP snooping
per VLAN, the ports wan1, lan1, lan2), an operator behind wan1 (the one of
tests/igmp) and two decoders behind lan1 and lan2 that answer queries and
count what they get. For each case: the failure happens, and the router is the
same afterwards - at its end, when the collector is killed in the middle, and
when the runner itself is. The long cases are shortened in a copy of the
package. Addresses are documentation ones.

    UCODE="ucode -L <modules>" python3 tests/fault/test_fault.py [NAME...]

Needs root (or sudo -n), ucode with uloop, nft, tc, bridge and a kernel with
bridge and netem. Without them it is skipped (in CI that is a failure).
"""
import concurrent.futures
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..', '..'))
sys.path.insert(0, os.path.join(ROOT, 'tests/igmp'))
import test_igmp as T  # noqa: E402

UCODE = shlex.split(os.environ.get('UCODE', 'ucode'))
G1, G2 = T.G1, T.G2
MAC = {'lan1': '02:00:00:00:01:01', 'lan2': '02:00:00:00:01:02'}


# ---------------------------------------------------------------- a decoder

def decoder(mac, out):
	"""watches G1, answers every query at once; notes when data comes"""
	s = T.raw_socket('eth0')
	s.settimeout(0.05)
	m = bytes.fromhex(mac.replace(':', ''))

	def say(t):
		try:
			s.send(T.frame(m, T.DEC_IP, G1, 2, T.igmp(t, G1), 0, T.RA))
		except OSError:
			pass
	say(0x16)
	data, queries, stop = [], [], []
	signal.signal(signal.SIGTERM, lambda *a: stop.append(1))
	saved = 0
	while not stop:
		if time.time() - saved > 0.3:
			saved = time.time()
			with open(out + '.new', 'w') as f:
				json.dump({'data': data, 'q': queries}, f)
			os.rename(out + '.new', out)
		try:
			f, typ = T.raw_recv(s)
		except OSError:         # (nothing came, or the link is down)
			continue
		if typ == 4 or f[12:14] != b'\x08\x00':
			continue
		if f[23] == 17 and f[30:34] == T.ip4(G1):
			data.append((time.time(),))
		elif f[23] == 2 and f[14 + (f[14] & 15) * 4] == 0x11:
			queries.append(time.time())
			say(0x16)


# ---------------------------------------------------------------- the router

def run(*a, **k):
	return subprocess.run(a, check=k.pop('check', True), capture_output=True, text=True, **k)


class Router:
	n = 0
	lock = threading.Lock()

	def __init__(self, tmp, pkg, op=None, no_ask=False):
		with Router.lock:
			Router.n += 1
			i = Router.n
		self.dir = '%s/r%d' % (tmp, i)
		os.makedirs(self.dir + '/var')
		self.pkg, self.ns, self.procs = pkg, 'ift%d_%d' % (os.getpid(), i), []
		r, o = self.ns, dict({'gq': 3, 'gq_wait': 6, 'n': 2}, **(op or {}))
		if no_ask:
			o['nocut'] = True
		self.far = {p: '%s%s' % (r, p) for p in ('wan1', 'lan1', 'lan2')}
		run('ip', 'netns', 'add', r)
		run('ip', '-n', r, 'link', 'add', 'br0', 'type', 'bridge', 'vlan_filtering', '1', 'vlan_default_pvid', '0', 'mcast_snooping', '1', 'mcast_vlan_snooping', '1')
		for p, ns in self.far.items():
			run('ip', 'netns', 'add', ns)
			run('ip', 'netns', 'exec', ns, 'sysctl', '-qw', 'net.ipv6.conf.default.disable_ipv6=1')
			run('ip', '-n', r, 'link', 'add', p, 'type', 'veth', 'peer', 'name', 'eth0', 'netns', ns)
			run('ip', '-n', r, 'link', 'set', p, 'master', 'br0', 'up')
			run('ip', '-n', ns, 'link', 'set', 'eth0', 'up')
			self.bridge('vlan', 'add', 'dev', p, 'vid', '10', *([] if p == 'wan1' else ['pvid', 'untagged']))
		self.bridge('vlan', 'add', 'dev', 'br0', 'vid', '10', 'self')
		run('ip', '-n', r, 'link', 'set', 'br0', 'up')
		self.bridge('vlan', 'global', 'set', 'vid', '10', 'dev', 'br0', 'mcast_snooping', '1')
		self.bridge('vlan', 'set', 'vid', '10', 'dev', 'wan1', 'mcast_router', '2')
		# (a port the user always feeds: its setting must outlive a lost link)
		self.bridge('vlan', 'set', 'vid', '10', 'dev', 'lan2', 'mcast_router', '1')
		time.sleep(2.2)          # the ports learn first (no STP, but the timers)
		t0 = time.time()
		self.op = subprocess.Popen(['ip', 'netns', 'exec', self.far['wan1'], sys.executable, T.__file__, '--op', 'eth0', json.dumps(o)],
			stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
		assert self.op.stdout.readline() == 'ready\n'
		for p in ('lan1', 'lan2'):
			self.procs.append(subprocess.Popen(['ip', 'netns', 'exec', self.far[p], sys.executable, os.path.abspath(__file__), '--dec', MAC[p], self.dec_file(p)]))
		self.collector = subprocess.Popen(['bash', '-c', 'exec -a ucode %s -c "import time; time.sleep(9999)" /x/isp-tester/collector.uc' % sys.executable])
		self.procs.append(self.collector)
		self.until('the channel on both ports', lambda: all(self.flows(p) for p in ('lan1', 'lan2')), 20)
		# until the bridge has heard the operator's general query and the time for its
		# answers is over, it knows no querier and sends every channel everywhere
		time.sleep(max(0, o['gq'] + 1.5 - (time.time() - t0)) if o['gq'] < 10 else 0)
		self.before = self.state()

	def bridge(self, *a):
		return run('bridge', '-n', self.ns, *a).stdout

	def dec_file(self, p):
		return '%s/%s.json' % (self.dir, p)

	def dec(self, p):
		try:
			with open(self.dec_file(p)) as f:
				return json.load(f)
		except (OSError, ValueError):
			return {'data': [], 'q': []}

	def flows(self, p):
		d = self.dec(p)['data']
		return bool(d) and time.time() - d[-1][0] < 1

	def packets(self, p, a, b):
		return [x for x in self.dec(p)['data'] if a <= x[0] <= b]

	def until(self, what, cond, secs):
		end = time.time() + secs
		while time.time() < end:
			if cond():
				return
			time.sleep(0.1)
		raise AssertionError('no %s: %s' % (what, self.status()))

	def state(self):
		"""all a failure may touch, read from outside"""
		n, o = self.ns, {}
		# (the settings, not what the bridge has learned: who asks, its timers, how many groups)
		known = lambda t: [(b['ifname'], [{k: v for k, v in x.items() if 'querier_state' not in k and k not in ('router_ports', 'mcast_n_groups')} for x in b['vlans']]) for b in t]
		o['vlans'] = known(json.loads(self.bridge('-j', '-d', 'vlan', 'show')))
		o['global'] = known(json.loads(self.bridge('-j', '-d', 'vlan', 'global', 'show')))
		o['queues'] = [x for x in run('tc', '-n', n, 'qdisc', 'show').stdout.splitlines()]
		o['links'] = [(x['ifname'], 'UP' in x['flags'], x.get('master')) for x in json.loads(run('ip', '-n', n, '-j', 'link').stdout)]
		o['nft'] = run('ip', 'netns', 'exec', n, 'nft', 'list', 'ruleset').stdout
		return o

	def mdb(self):
		return sorted((e['port'], e['grp']) for b in json.loads(self.bridge('-j', 'mdb', 'show')) for e in b.get('mdb', []) if e['grp'].startswith('239.') and e['port'] != 'wan1')

	def env(self):
		return dict(os.environ, ISP_TESTER_VARDIR=self.dir + '/var', ISP_TESTER_IGMP=T.FAST, ISP_TESTER_NFT=shutil.which('nft'),
			ISP_TESTER_IP=shutil.which('ip'), ISP_TESTER_BRIDGE=shutil.which('bridge'), ISP_TESTER_TC=shutil.which('tc'),
			ISP_TESTER_ETHTOOL=getattr(self, 'ethtool', None) or shutil.which('ethtool') or '/none')

	def start(self, *cases, **more):
		spec = dict({'tag': str(int(time.time() * 1000)), 'pid': self.collector.pid, 'br': 'br0', 'vid': 10, 'per_vlan': True, 'up': 'wan1', 'untagged': False,
			'grps': [G1], 'grp2': G2, 'kbps': 800, 'cases': list(cases)}, **more)
		with open(self.dir + '/spec', 'w') as f:
			json.dump(spec, f)
		self.p = subprocess.Popen(['ip', 'netns', 'exec', self.ns] + UCODE + [self.pkg + '/tvfault-run.uc', 'run', self.dir + '/spec'], env=self.env())
		return self

	def status(self):
		try:
			with open(self.dir + '/var/tvfault.run') as f:
				return json.load(f)
		except (OSError, ValueError):
			return {}

	def on(self, secs=40):
		self.until('failure', lambda: self.status().get('phase') == 'on', secs)

	def finish(self, code=0, secs=90):
		assert self.p.wait(secs) == code, (self.p.returncode, self.status())
		time.sleep(0.5)
		return self.status()

	def same(self, mdb=True):
		"""as before, and TV on both ports"""
		assert not os.path.exists(self.dir + '/var/tvfault.undo'), 'something left to take back'
		now = self.state()
		for k in self.before:
			assert now[k] == self.before[k], (k, self.before[k], now[k])
		self.until('TV after it', lambda: all(self.flows(p) for p in ('lan1', 'lan2')), 30)
		if mdb:
			self.until('entries after it', lambda: self.mdb() == [('lan1', G1), ('lan2', G1)], 15)

	def close(self):
		for p in self.procs + [self.op]:
			p.kill()
			p.wait()
		run('pkill', '-9', '-f', self.dir, check=False)
		for n in [self.ns] + list(self.far.values()):
			run('ip', 'netns', 'del', n, check=False)


# ---------------------------------------------------------------- the cases

def gap(r, p, a, b):
	"""the longest pause of the channel at the decoder"""
	t = [a] + [x[0] for x in r.packets(p, a, b)] + [b]
	return max(y - x for x, y in zip(t, t[1:]))


def done(r, *cases, **more):
	r.start(*cases, **more)
	st = r.finish()
	assert st['phase'] == 'done' and st['same'] is True and st['err'] is None, st
	time.sleep(0.5)
	r.same()
	return st


CASES = {
	'o1': ({'id': 'o1'}, lambda r, x, st: x['igmp']['q'] and not x['igmp']['cut']),
	'o2': ({'id': 'o2', 'p': 2}, lambda r, x, st: len(x['igmp']['lv']) == 2 and not x['igmp']['cut']),
	'o3': ({'id': 'o3', 'p': 5}, lambda r, x, st: x['igmp']['cut'] and x['igmp']['flow'] and x['hit'] > 0 and gap(r, 'lan1', x['on'], x['off']) > 1.5),
	'o4': ({'id': 'o4', 'p': 3000}, lambda r, x, st: x['igmp']['cut'] and x['igmp']['own'] >= 2990 and x['hit'] > 0),
	'o5': ({'id': 'o5'}, lambda r, x, st: x['igmp']['first_ms'] >= 0 and not x['igmp']['cut'] and x['hit'] > 20),
	'k1': ({'id': 'k1', 'p': 4, 'mac': MAC['lan1']}, lambda r, x, st: x['hit'] > 0),
	'k2': ({'id': 'k2', 'p': 4}, lambda r, x, st: x['hit'] > 0),
	'k3': ({'id': 'k3', 'p': 4}, lambda r, x, st: x['hit'] > 0 and not [q for p in ('lan1', 'lan2') for q in r.dec(p)['q'] if x['on'] + 0.3 < q < x['off'] - 0.1]),
	'k4': ({'id': 'k4', 'port': 'lan1'}, lambda r, x, st: x['back'] > x['on'] and gap(r, 'lan1', x['on'], x['back'] + 0.3) > 0.1),
	'k5': ({'id': 'k5', 'p': 4}, lambda r, x, st: gap(r, 'lan1', x['on'], x['off']) < 1),
	's1': ({'id': 's1', 'p': 5, 'port': 'lan1'}, lambda r, x, st: 4.5 < gap(r, 'lan1', x['on'], x['off'] + 0.3) < 5.8 and gap(r, 'lan2', x['on'], x['off']) < 1),
	's2': ({'id': 's2', 'p': 1, 'port': 'lan2'}, lambda r, x, st: 0.8 < gap(r, 'lan2', x['on'], x['off'] + 0.3) < 1.8),
	's3': ({'id': 's3', 'p': 50, 'port': 'lan1'}, lambda r, x, st: 0.005 < x['hit'] / x['seen'] < 0.13),
	's4': ({'id': 's4', 'p': 1000, 'port': 'lan1'}, lambda r, x, st: 0.8 < gap(r, 'lan1', x['on'], x['off'] - 0.5) < 1.8),
	's5': ({'id': 's5', 'p': 300, 'port': 'lan1'}, lambda r, x, st: x['seen'] > 100),
	's6': ({'id': 's6', 'p': 'd10', 'port': 'lan1'}, lambda r, x, st: x['seen'] > 100),
	's7': ({'id': 's7', 'p': 50, 'port': 'lan1'}, lambda r, x, st: 0.15 < x['hit'] / x['seen'] < 0.65),
	'h1': ({'id': 'h1', 'p': 3, 'port': 'lan1'}, lambda r, x, st: gap(r, 'lan1', x['on'], x['off'] + 0.5) > 2.5 and gap(r, 'lan2', x['on'], x['off']) < 1),
	'h2': ({'id': 'h2', 'p': 3}, lambda r, x, st: gap(r, 'lan1', x['on'], x['off'] + 0.5) > 2.5 and gap(r, 'lan2', x['on'], x['off'] + 0.5) > 2.5),
	'h4': ({'id': 'h4', 'p': 10}, lambda r, x, st: True),
}
# not enough on a veth pair: H3 needs a port with a speed, see fake_ethtool()


def case_test(name):
	def t(new):
		c, check = CASES[name]
		r = new()
		st = done(r, c)
		x = st['cases'][name]
		assert x['ok'] is True and check(r, x, st), (x, gap(r, 'lan1', x['on'], x['off']))
	return t


def killed_test(name, who):
	"""test 2: killed in the middle - the state comes back by itself"""
	def t(new):
		c = dict(CASES[name][0])
		# (k4 is over with the decoder's next answer: asked rarely, it lasts)
		r = new({'gq': 40, 'gq_wait': 90}) if name == 'k4' else new()
		r.start(c)
		r.on()
		time.sleep(1.2)
		if who == 'collector':
			r.collector.kill()
			r.collector.wait()
			r.finish()
			assert r.status()['err'] == 'collector' or name in ('o5', 's2'), r.status()   # (over in no time)
		else:
			pid = r.status()['pid']
			os.kill(pid, signal.SIGKILL)
			r.p.wait()
			r.until('the guard', lambda: not os.path.exists(r.dir + '/var/tvfault.undo'), 90)
			time.sleep(1)
		r.same()
	return t


for _n in CASES:
	globals()['t_' + _n] = case_test(_n)
	globals()['t_collector_killed_' + _n] = killed_test(_n, 'collector')
for _n in ('o3', 'k2', 'k4', 'k5', 's1', 's5', 'h1', 'h2', 'h4'):
	globals()['t_runner_killed_' + _n] = killed_test(_n, 'runner')


def t_stopped(new):
	"""Stop = SIGTERM: at once, two cases together"""
	r = new()
	r.start({'id': 's1', 'p': 30, 'port': 'lan1'}, {'id': 'k5', 'p': 60})
	r.on()
	time.sleep(1)
	os.kill(r.status()['pid'], signal.SIGTERM)
	t = time.time()
	st = r.finish()
	assert time.time() - t < 5 and st['err'] == 'stopped' and st['same'], st
	r.same()


def t_pair(new):
	r = new()
	st = done(r, {'id': 'o1'}, {'id': 's1', 'p': 5, 'port': 'lan1'})
	assert st['cases']['o1']['ok'] and st['cases']['s1']['ok'], st


def t_bypass(new):
	"""test 4: the channel goes past the rules (here: a port it does not reach):
	nothing is brought about, and it says so"""
	r = new()
	r.start({'id': 's1', 'p': 5, 'port': 'lan9'})
	st = r.finish()
	assert st['err'] == 'bypass' and st['on'] is None and st['cases']['s1']['why'] == 'bypass' and st['same'], st
	r.same()


def t_no_message(new):
	"""nothing for the rule to keep back: not called a failure"""
	r = new({'gq': 100, 'gq_wait': 200})
	r.start({'id': 'k2', 'p': 4})
	st = r.finish()
	assert st['cases']['k2']['ok'] is False and st['cases']['k2']['why'] == 'no_msg', st
	r.same()


def t_queue_in_use(new):
	"""a queue set by the user (SQM) is left alone"""
	r = new()
	run('tc', '-n', r.ns, 'qdisc', 'add', 'dev', 'lan1', 'root', 'pfifo', 'limit', '77')
	r.before = r.state()
	r.start({'id': 's5', 'p': 20, 'port': 'lan1'})
	st = r.finish()
	assert st['cases']['s5']['ok'] is False and st['cases']['s5']['why'] == 'queue_used', st
	r.same()


def t_fed_port(new):
	"""mcast_router 2 of the port outlives its link"""
	r = new()
	r.bridge('vlan', 'set', 'vid', '10', 'dev', 'lan1', 'mcast_router', '2')
	r.before = r.state()
	done(r, {'id': 'h1', 'p': 3, 'port': 'lan1'})


ETHTOOL = r'''#!/bin/sh
S=%s
case "$1" in
-s) echo "$*" >> $S.log; shift; shift; while [ $# -gt 0 ]; do [ "$1" = advertise ] && echo "$2" > $S; shift; done; exit 0;;
esac
[ "$(cat $S)" = 0x008 ] && M="100baseT/Full" || M="100baseT/Full 1000baseT/Full"
printf 'Settings for %%s:\n\tAdvertised link modes:  %%s\n\tAdvertised pause frame use: Symmetric\n\tSpeed: 1000Mb/s\n\tDuplex: Full\n\tAuto-negotiation: on\n' "$1" "$M"
'''


def t_h3(new):
	"""the port's own offer comes back; a driver that does not follow: said so"""
	r = new()
	f = r.dir + '/ethtool'
	with open(f, 'w') as h:
		h.write(ETHTOOL % (r.dir + '/adv'))
	os.chmod(f, 0o755)
	with open(r.dir + '/adv', 'w') as h:
		h.write('0x2028')
	r.ethtool = f
	r.start({'id': 'h3', 'p': 15, 'port': 'lan1'})
	r.on()
	os.kill(r.status()['pid'], signal.SIGTERM)
	st = r.finish()
	with open(r.dir + '/adv.log') as h:
		log = h.read().splitlines()
	assert log[0] == '-s lan1 autoneg on advertise 0x008' and log[-1] == '-s lan1 autoneg on advertise 0x2028', log
	assert st['same'] and st['cases']['h3']['ok'] is False and st['cases']['h3']['why'] == 'driver', st
	r.same()


def t_refused(new):
	"""limits and pairs are checked here once more, whatever was asked for"""
	r = new()
	for cs in ([{'id': 's1', 'p': 31, 'port': 'lan1'}], [{'id': 'k2', 'p': 400}], [{'id': 'o2', 'p': 21}], [{'id': 's1', 'p': 5, 'port': 'wan1'}], [{'id': 'x1'}], [],
			[{'id': 'o1'}, {'id': 'o3', 'p': 5}], [{'id': 's1', 'p': 5, 'port': 'lan1'}, {'id': 'h1', 'p': 3, 'port': 'lan1'}],
			[{'id': 's1', 'p': 5, 'port': 'lan1; reboot'}], [{'id': 'k1', 'p': 60, 'mac': 'x'}],
			[{'id': 'o1'}, {'id': 'h4', 'p': 10}, {'id': 'k5', 'p': 60}]):
		r.start(*cs)
		r.finish(2)
	r.same()


# ---------------------------------------------------------------- with the tester itself

class Tester:
	"""the collector and isp-tester-tsmon on that router"""
	def __init__(self, r, **iptv):
		self.r, d = r, r.dir
		for x in ('run', 'etc', 'proc'):
			os.makedirs(d + '/' + x, exist_ok=True)
		# (up for a day: not in the router's start period)
		for n in ('loadavg', 'meminfo', 'net', 'self', 'stat', 'sys', 'modules'):
			if not os.path.lexists(d + '/proc/' + n):
				os.symlink('/proc/' + n, d + '/proc/' + n)
		with open(d + '/proc/uptime', 'w') as f:
			f.write('86400.00 80000.00\n')
		cfg = {'interval': 2, 'wan': {'enabled': False}, 'system': {'enabled': False}, 'logread': False,
			'ports': [{'device': p, 'label': '', 'expect_up': True} for p in ('wan1', 'lan1', 'lan2')],
			'iptv': dict({'enabled': True, 'vlan': 10, 'upstream': 'wan1', 'sample_interval': 1, 'min_kbps': 300, 'quality': True, 'names': True, 'decoders': True, 'dhcp': False,
				'igmp': True, 'igmp_query': True, 'channels': {G1: 'TV A', G2: 'TV B'}}, **iptv)}
		with open(d + '/cfg.json', 'w') as f:
			json.dump(cfg, f)
		self.start()

	def start(self):
		d = self.r.dir
		for f in ('state.json', 'tvtest.json', 'tvfault.json'):        # (of the run before)
			if os.path.exists(d + '/var/' + f):
				os.unlink(d + '/var/' + f)
		env = dict(self.r.env(), ISP_TESTER_CONFIG=d + '/cfg.json', ISP_TESTER_RUNDIR=d + '/run', ISP_TESTER_ETC=d + '/etc', ISP_TESTER_PROC=d + '/proc',
			ISP_TESTER_TSMON=TSMON, ISP_TESTER_LOGREAD='/bin/true', ISP_TESTER_WATCHDOG='60')
		self.log = open(d + '/collector.log', 'a')
		self.p = subprocess.Popen(['ip', 'netns', 'exec', self.r.ns] + UCODE + [self.r.pkg + '/collector.uc'], cwd=self.r.pkg, env=env, stdout=self.log, stderr=self.log)
		self.r.procs.append(self.p)
		self.until('the channel', lambda: self.info().get('no') is None and len(self.info().get('to', {}).get('chan', [])) == 2 and self.state().get('iptv', {}).get('state') == 'playing', 60)
		time.sleep(6)

	def read(self, name):
		try:
			with open(self.r.dir + '/' + name) as f:
				return json.load(f)
		except (OSError, ValueError):
			return {}

	def info(self):
		with open(self.r.dir + '/var/tvtest.page', 'w') as f:       # the page is open
			f.write('1')
		return self.read('var/tvfault.json')

	def state(self):
		return self.read('var/state.json')

	def tv(self):
		return self.read('var/tvtest.json')

	def until(self, what, cond, secs):
		end = time.time() + secs
		while time.time() < end:
			if cond():
				return
			time.sleep(0.5)
		with open(self.r.dir + '/collector.log') as f:
			log = f.read()[-1500:]
		raise AssertionError('no %s: %s\n%s\n%s' % (what, json.dumps(self.tv())[:1200], json.dumps(self.info())[:1500], log))

	def ask(self, **q):
		with open(self.r.dir + '/var/tvtest.req', 'a') as f:
			f.write(json.dumps(dict(q, ts=int(time.time()))) + '\n')

	def results(self):
		return self.read('etc/tvfault.json').get('list', [])

	def fault(self, *cases, mode='one', secs=150, **more):
		n = len(self.results())
		self.ask(op='fault', mode=mode, cases=list(cases), **more)
		self.until('result', lambda: len(self.results()) > n, secs)
		return self.results()[-1]

	def events(self):
		e = self.read('run/events.json')
		return [x for x in e if x['type'] not in ('monitor_start', 'data_gap', 'router_reboot')] if e else []


def judged(res, i=0):
	return {c['id']: (c.get('v'), c.get('vw')) for c in res['items'][i]['cases']}


def t_tester_o3_s1(new):
	"""test 3: the ISP's cut is seen at the ISP's port, a port that gets nothing
	at home; test 5: neither changes a count, a conclusion or the report"""
	r = new({'ts': True})
	t = Tester(r)
	t.ask(op='obs', hours=24)
	res = t.fault({'id': 'o3', 'p': 5})
	assert judged(res) == {'o3': ('right', 'uplink')}, (res, t.events())
	x = res['items'][0]['cases'][0]
	T.near(x['dur'], 2, 4.5, 'length')
	ev = t.events()
	stalls = [e for e in ev if e['type'] == 'stream_stall']
	assert stalls and all(e.get('m') == 1 and e['d']['fault'] == 'o3' for e in stalls), ev
	res = t.fault({'id': 's1', 'p': 15, 'port': 'lan1'})
	assert judged(res) == {'s1': ('right', 'port')}, (res, t.events()[-6:])
	time.sleep(5)            # (the log and the state are written a moment later)
	ev = t.events()
	loud = [e for e in ev if e['lvl'] != 'info' and not e.get('m')]
	assert not loud, loud
	ops = [(e['d']['op'], e['d']['what']) for e in ev if e['type'] == 'iptv_test']
	assert ops == [('start', 'obs')] + [('start', 'fault'), ('end', 'fault')] * 2, ops
	st = t.state()
	assert st['counts']['h1'] == {'warn': 0, 'err': 0}, st['counts']
	o = t.tv()['obs']
	assert o['on'] and o['gaps'] == 2 and not o['rows'] and not o['nq']['rep'] and not o['nq']['norep'], o
	assert MAC['lan1'] not in json.dumps(t.results()) and G1 not in json.dumps(t.results()), t.results()
	t.ask(op='answer', id=res['ts'], i=0, a='yes')
	t.until('answer', lambda: t.results()[-1]['items'][0].get('seen') == 'yes', 8)
	r.same()


def t_tester_series(new):
	"""one after the other; the ISP's question alone stops nothing, and nothing is said to be wrong"""
	r = new({'ts': True})
	t = Tester(r)
	res = t.fault({'id': 'o1'}, {'id': 's3', 'p': 10, 'port': 'lan2'}, {'id': 'h1', 'p': 3, 'port': 'lan1'}, mode='series', secs=300)
	assert res['why'] is None and res['left'] == 0 and len(res['items']) == 3, res
	assert judged(res, 0) == {'o1': ('right', 'quiet')} and judged(res, 1) == {'s3': ('hidden', 'behind')} and judged(res, 2) == {'h1': ('right', 'link')}, (res, t.events())
	r.same()


def t_tester_pair(new):
	r = new({'ts': True})
	t = Tester(r)
	res = t.fault({'id': 'o3', 'p': 5}, {'id': 's1', 'p': 15, 'port': 'lan2'}, mode='pair')
	assert judged(res) == {'o3': ('right', 'uplink'), 's1': ('right', 'port')}, (res, t.events())
	r.same()


def t_tester_refused(new):
	"""test 6: the collector lets nothing through that is over a limit or cannot be"""
	r = new({'ts': True})
	t = Tester(r)
	for code, mode, cs, more in (('bad_case', 'one', [{'id': 's1', 'p': 31, 'port': 'lan1'}], {}), ('bad_case', 'one', [{'id': 'o2', 'p': 80}], {}),
			('conflict', 'pair', [{'id': 'o1'}, {'id': 'o3', 'p': 5}], {}), ('bad_case', 'pair', [{'id': 'o1'}, {'id': 'k5', 'p': 60}, {'id': 'h4', 'p': 10}], {}),
			('bad_case', 'series', [{'id': 'o1'}, {'id': 'x', 'p': 5}], {}), ('conflict', 'series', [{'id': 'o1'}, {'id': 'o1'}], {}),
			('bad_port', 'one', [{'id': 's1', 'p': 5, 'port': 'wan1'}], {}), ('bad_port', 'one', [{'id': 'h1', 'p': 3, 'port': 'br0'}], {}),
			('wan_ok', 'one', [{'id': 'h2', 'p': 3}], {}), ('no_peer', 'one', [{'id': 's2', 'p': 5, 'port': 'lan2'}], {})):
		t.ask(op='fault', mode=mode, cases=cs, **more)
		t.until(code, lambda: (t.tv().get('err') or {}).get('code') == code, 10)
		t.ask(op='quick')        # (clears the message)
		t.until('quick', lambda: (t.tv().get('run') or {}).get('what') == 'quick', 10)
		t.ask(op='stop')
		t.until('stop', lambda: t.tv().get('run') is None, 10)
	assert not t.results() and r.state()['nft'] == ''
	# another test is running
	t.ask(op='quick')
	t.ask(op='fault', mode='one', cases=[{'id': 'o1'}])
	t.until('busy', lambda: (t.tv().get('err') or {}).get('code') == 'busy', 10)


def t_tester_killed(new):
	"""test 2 with the real collector: killed in the middle, started again"""
	r = new({'ts': True})
	t = Tester(r)
	t.ask(op='fault', mode='one', cases=[{'id': 's1', 'p': 30, 'port': 'lan1'}])
	t.until('failure', lambda: r.status().get('phase') == 'on', 40)
	time.sleep(2)
	t.p.kill()
	t.p.wait()
	r.until('the end', lambda: not os.path.exists(r.dir + '/var/tvfault.undo'), 20)
	r.same()
	t.start()
	assert (t.tv().get('err') or {}).get('code') == 'restart', t.tv()
	ev = [e for e in t.events() if e['type'] == 'iptv_test']
	assert ev[-1]['d']['why'] == 'restart' and ev[-1]['d']['what'] == 'fault', ev


# ---------------------------------------------------------------- main

def ready():
	if not (shutil.which(UCODE[0]) and all(shutil.which(b) for b in ('nft', 'tc', 'bridge', 'ip'))):
		return 'no ucode, nft, tc or bridge'
	if subprocess.run(UCODE + ['-e', 'require("uloop")'], capture_output=True).returncode:
		return 'ucode without uloop'
	for m in ('bridge', 'sch_netem', 'nft_meta_bridge'):
		subprocess.run(['modprobe', m], capture_output=True)
	n = 'iftprobe%d' % os.getpid()      # (tests/lab asks at the same time)
	run('ip', 'netns', 'add', n, check=False)
	try:
		if run('ip', '-n', n, 'link', 'add', 'brx', 'type', 'bridge', 'mcast_vlan_snooping', '1', 'vlan_filtering', '1', check=False).returncode:
			return 'no bridge with per-VLAN snooping in this kernel'
		if run('tc', '-n', n, 'qdisc', 'add', 'dev', 'lo', 'root', 'netem', 'delay', '1ms', check=False).returncode:
			global NETEM
			NETEM = False
	finally:
		run('ip', 'netns', 'del', n, check=False)
	return None


NETEM = True
TSMON = None


def main():
	if '--dec' in sys.argv:
		return decoder(*sys.argv[sys.argv.index('--dec') + 1:])
	if os.geteuid():
		if subprocess.run(['sudo', '-n', 'true'], capture_output=True).returncode == 0:
			keep = ['%s=%s' % (k, os.environ[k]) for k in ('UCODE', 'LD_LIBRARY_PATH', 'PATH', 'CI', 'IGMP_BUILD') if k in os.environ]
			os.execvp('sudo', ['sudo', '-n', 'env'] + keep + [sys.executable] + sys.argv)
		why = 'not root'
	else:
		why = ready()
	if why:
		print('skipped: ' + why)
		return 1 if os.environ.get('CI') else 0
	tmp = tempfile.mkdtemp(prefix='ift-')
	T.FAST = os.path.join(tmp, 'isp-tester-igmp')
	subprocess.run(['gcc', '-std=gnu99', '-O1', '-o', T.FAST, T.SRC] + ['-D%s=%d' % x for x in dict(T.FAST_DEF, FAULT_WATCH_MS=4000).items()], check=True)
	global TSMON
	TSMON = tmp + '/isp-tester-tsmon'
	subprocess.run(['gcc', '-std=gnu99', '-O2', '-o', TSMON, os.path.join(ROOT, 'tsmon/src/tsmon.c')], check=True)
	pkg = tmp + '/isp-tester'
	shutil.copytree(os.path.join(ROOT, 'root/usr/share/isp-tester'), pkg)
	with open(pkg + '/lib/tvfcase.uc') as f:
		src = f.read()
	for a, b in (('p: [ 60, 180, 360 ]', 'p: [ 4, 60, 180, 360 ]'), ("case 'k4': s = 60;", "case 'k4': s = 10;"), ("case 's7': s = 30;", "case 's7': s = 6;")):
		assert a in src, a
		src = src.replace(a, b)
	with open(pkg + '/lib/tvfcase.uc', 'w') as f:
		f.write(src)
	with open(pkg + '/tvfault-run.uc') as f:
		src = f.read()
	assert 'const SLACK = 20;' in src
	with open(pkg + '/tvfault-run.uc', 'w') as f:
		f.write(src.replace('const SLACK = 20;', 'const SLACK = 15;'))
	names = [n[2:] for n in globals() if n.startswith('t_') and (len(sys.argv) < 2 or n[2:] in sys.argv[1:])]
	if not NETEM:
		print('     (no netem in this kernel: s5 and s6 skipped)')
		names = [n for n in names if not n.endswith(('s5', 's6')) and n != 'queue_in_use']

	def one(n):
		rs, t = [], time.time()

		def new(*a, **k):
			rs.append(Router(tmp, pkg, *a, **k))
			return rs[-1]
		try:
			globals()['t_' + n](new)
			return n, None, time.time() - t
		except Exception as e:  # noqa: BLE001
			import traceback
			return n, traceback.format_exc()[-1800:] if not isinstance(e, AssertionError) else 'line %d: %s' % (traceback.extract_tb(e.__traceback__)[-1].lineno, str(e)[:1500]), time.time() - t
		finally:
			for r in rs:
				r.close()
	bad = 0
	# (mostly waiting. The longest go first: the last one to end sets the time)
	names.sort(key=lambda n: (not n.startswith('tester'), not n.startswith('runner')))
	with concurrent.futures.ThreadPoolExecutor(int(os.environ.get('JOBS', '12'))) as ex:
		for f in concurrent.futures.as_completed([ex.submit(one, n) for n in names]):
			n, err, s = f.result()
			print('%s %s (%.1f s)%s' % ('FAIL' if err else 'ok  ', n, s, '\n' + err if err else ''), flush=True)
			bad += bool(err)
	shutil.rmtree(tmp, ignore_errors=True)
	print('%d tests, %d failed' % (len(names), bad))
	return 1 if bad else 0


if __name__ == '__main__':
	sys.exit(main())
