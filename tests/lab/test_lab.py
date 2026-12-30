#!/usr/bin/env python3
"""One experiment of the change lab (lab-run.uc) from its start to its end.

Two routers: one made of files (what the picture, the ports and the settings do
is written by the test), and a real bridge with an operator and two decoders on
the same channel (tests/fault). In both: everything is as before afterwards -
at the end, at Stop, at a limit, when the collector is gone and when the runner
is killed. The times are shortened in a copy of the package.

    UCODE="ucode -L <modules>" python3 tests/lab/test_lab.py [NAME...]

The real bridge needs root, nft, tc, bridge; without them that part is skipped
(in CI that is a failure).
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
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..', '..'))
sys.path.insert(0, os.path.join(ROOT, 'tests/fault'))
import test_fault as F  # noqa: E402

UCODE = shlex.split(os.environ.get('UCODE', 'ucode'))
A, B = '239.0.0.1', '239.0.0.2'
SHORT = (('lib/labcase.uc', 'const MIN_S = 30,', 'const MIN_S = 2,'), ('lib/labcase.uc', 'least: { vals: [ 0, 1 ], s: 300 }', 'least: { vals: [ 0, 1 ], s: 3 }'), ('lib/labcase.uc', 'const SETTLE_S = 10;', 'const SETTLE_S = 2;'),
	('lib/labcase.uc', 'const WASH_S = 270;', 'const WASH_S = 7;'), ('lib/labcase.uc', 'const RECOVER_S = 20;', 'const RECOVER_S = 3;'), ('lib/labcase.uc', 'const SLACK_S = 25;', 'const SLACK_S = 6;'),
	('lab-run.uc', 'const RETURN_S = 130;', 'const RETURN_S = 8;'),
	('lib/labcase.uc', 'const LONG = [ 10800,', 'const LONG = [ 60, 120, 10800,'), ('lib/lablong.uc', 'max(300, min(3600, int(secs / 8)))', 'max(5, min(3600, int(secs / 8)))'), ('lib/lablong.uc', 'const OFF_MIN = 135;', 'const OFF_MIN = 5;'), ('lib/lablong.uc', 'int(20 * chance(G))', '0'),
	('lib/lablong.uc', 'const EPISODE_S = 120;', 'const EPISODE_S = 3;'), ('lib/lablong.uc', 'const MIN_WATCH = 600;', 'const MIN_WATCH = 5;'), ('lab-run.uc', 'const NOBODY_S = 10;', 'const NOBODY_S = 6;'), ('lab-run.uc', 'const ROW_S = 300;', 'const ROW_S = 2;'),
	('lib/labsnoop.uc', 'const TRIAL_S = 900;', 'const TRIAL_S = 12;'), ('lib/labsnoop.uc', 'const REST_S = 600;', 'const REST_S = 5;'), ('lib/labsnoop.uc', 'const BACK_S = 60;', 'const BACK_S = 2;'), ('lib/labsnoop.uc', 'const NEAR_S = 30;', 'const NEAR_S = 3;'),
	('lib/labsnoop.uc', 'const TURN_S = 10800;', 'const TURN_S = 8;'), ('lib/labsnoop.uc', 'const WATCH_S = 7 * 86400;', 'const WATCH_S = 30;'), ('lib/labsnoop.uc', 'const WALL_S = 14 * 86400;', 'const WALL_S = 240;'), ('lib/labsnoop.uc', 'const FRESH_S = 150;', 'const FRESH_S = 3;'),
	('lib/labcase.uc', "ask: 'snooping', baseline_sec: 60", "ask: 'snooping', baseline_sec: 4"))


def spec(*changes, base=4, soak=5, kind='bridge', ports=(), **policy):
	return {'v': 1, 'baseline_sec': base, 'soak_sec': soak, 'target_scope': {'kind': kind, 'ports': list(ports)}, 'changes': list(changes), 'rollback_policy': policy}


SNOOP = {'id': 'snooping', 'value': 0}


class Common:
	"""start, watch and end lab-run.uc; self.dir, self.pkg, self.cmd, self.env()"""

	def begin(self, sp, **more):
		self.tag = str(int(time.time() * 1000))
		with open(self.dir + '/spec', 'w') as f:
			json.dump(dict({'tag': self.tag, 'pid': self.collector.pid, 'br': 'br0', 'vid': 10, 'spec': sp, 'up': 'wan1', 'queues': [], 'receivers': []}, **more), f)
		self.p = subprocess.Popen(self.cmd + UCODE + [self.pkg + '/lab-run.uc', 'run', self.dir + '/spec'], env=self.env())
		return self

	def load(self, name):
		try:
			with open(self.dir + '/var/' + name) as f:
				return json.load(f)
		except (OSError, ValueError):
			return {}

	def phase(self, *names, secs=20):
		end = time.time() + secs
		while time.time() < end:
			if self.load('lab.run').get('phase') in names:
				return
			time.sleep(0.05)
		raise AssertionError('no %s: %s' % (names, self.load('lab.run')))

	def finish(self, secs=40):
		assert self.p.wait(secs) == 0, self.p.returncode
		assert self.load('lab.run')['phase'] == 'done'
		assert not os.path.exists(self.dir + '/var/lab.undo'), 'something left to take back'
		return self.load('lab.run.report')

	def fake_collector(self):
		return subprocess.Popen(['bash', '-c', 'exec -a ucode %s -c "import time; time.sleep(9999)" /x/isp-tester/collector.uc' % sys.executable])


# ------------------------------------------------------- a router of files

class Paper(Common):
	"""TV A on lan1 and lan2, TV B on lan3; the test changes self.tv(state)"""

	def __init__(self, tmp, pkg, n):
		self.dir, self.pkg, self.cmd = '%s/p%d_' % (tmp, n), pkg, []
		self.sys = self.dir + '/sys'
		os.makedirs(self.dir + '/var')
		self.val = {}
		self.put('br0/bridge/multicast_snooping', 1)
		self.put('br0/bridge/multicast_querier', 1)
		for i, p in enumerate(('wan1', 'lan1', 'lan2', 'lan3')):
			for k, v in {'ifindex': i + 2, 'iflink': i + 2, 'flags': '0x1003', 'carrier': 1, 'carrier_changes': 1, 'speed': 100, 'statistics/tx_bytes': 0,
					'brport/multicast_router': 1, 'brport/multicast_flood': 1, 'brport/multicast_fast_leave': 0}.items():
				self.put('%s/%s' % (p, k), v)
		os.makedirs(self.dir + '/proc/net')
		self.stat(0, 0)
		self.collector = self.fake_collector()
		self.watch = {'lan1': [A], 'lan2': [A], 'lan3': [B]}
		self.cc = 0
		self.jrn, self.over = [], False
		self.skew = 0       # the clock of the wall was set by this
		# what the TV does: gone = channels that stop, starve = ports that get nothing, flood = kbit/s more on every port
		self.tv = lambda snoop: {}
		self.beat = threading.Thread(target=self.live, daemon=True)
		self.beat.start()
		time.sleep(0.3)

	def put(self, f, v):
		p = '%s/%s' % (self.sys, f)
		os.makedirs(os.path.dirname(p), exist_ok=True)
		with open(p + '.new', 'w') as h:
			h.write('%s\n' % v)
		os.rename(p + '.new', p)

	def stat(self, busy, idle):
		"""the processor, in ticks; in place, the runner never sees half of it"""
		with open(self.dir + '/proc/stat.new', 'w') as f:
			f.write('cpu0 %d 0 0 %d 0 0 0 0\n' % (busy, idle))
		os.rename(self.dir + '/proc/stat.new', self.dir + '/proc/stat')

	def get(self, f):
		with open('%s/%s' % (self.sys, f)) as h:
			return h.read().strip()

	def leave(self, grp, who):
		self.jrn.append({'s': len(self.jrn) + 1, 'w': time.time(), 'k': 'L', 'grp': grp, 'h': who})

	def join(self, grp, who):
		self.jrn.append({'s': len(self.jrn) + 1, 'w': time.time(), 'k': 'R', 'grp': grp, 'h': who})

	def live(self):
		busy = rest = 0
		sent, idle, last = {p: 0 for p in self.watch}, {A: 0, B: 0}, time.time()
		while not self.over:
			t = time.time()
			dt, last = t - last, t
			s = self.tv(self.get('br0/bridge/multicast_snooping') == '1')
			self.cc += s.get('cc', 0)
			busy, rest = busy + s.get('cpu', 20), rest + 100 - s.get('cpu', 20)
			self.stat(busy, rest)
			for g in idle:
				idle[g] = idle[g] + dt if g in s.get('gone', ()) else 0
			for p, gs in self.watch.items():
				kbps = 0 if p in s.get('starve', ()) else sum(8000 for g in gs if g not in s.get('gone', ()))
				sent[p] += (kbps + s.get('flood', 0)) * 125 * dt
				self.put(p + '/statistics/tx_bytes', int(sent[p]))
			if not s.get('blind'):
				j = {'pid': 77, 'ts': int(t + self.skew), 'tsw': t + self.skew, 'mono': time.monotonic(), 'drops': 0, 'jrn': self.jrn, 'groups': [{'grp': g, 'id': i, 'idle': round(idle[g], 1), 'kbps': 8000, 'av': 'video',
					'cc': self.cc if g == A else 0, 'tei': 0, 'gaps': 0} for i, g in enumerate((A, B))]}
				with open(self.dir + '/var/tsmon.new', 'w') as f:
					json.dump(j, f)
				os.rename(self.dir + '/var/tsmon.new', self.dir + '/var/tsmon.json')
			# what the collector says about who watches what
			with open(self.dir + '/var/lab.watch.new', 'w') as f:
				json.dump({'ts': int(t), 'watch': self.watch, 'why': []}, f)
			os.rename(self.dir + '/var/lab.watch.new', self.dir + '/var/lab.watch')
			time.sleep(0.2)

	def env(self):
		return dict(os.environ, ISP_TESTER_VARDIR=self.dir + '/var', ISP_TESTER_SYSNET=self.sys, ISP_TESTER_PROC=self.dir + '/proc', ISP_TESTER_BRIDGE='/bin/false', ISP_TESTER_NFT='/bin/false',
			ISP_TESTER_TC='/bin/false', ISP_TESTER_ETHTOOL='/bin/false', ISP_TESTER_SQM=self.dir + '/sqm', ISP_TESTER_SQM_STATE=self.dir + '/sqmstate')

	def go(self, sp, **more):
		return self.begin(sp, **dict({'per_vlan': False, 'ports': list(self.watch), 'grps': [A, B], 'watch': self.watch}, **more))

	def same(self):
		assert [self.get('br0/bridge/multicast_' + k) for k in ('snooping', 'querier')] == ['1', '1']
		for p in self.watch:
			assert [self.get('%s/brport/multicast_%s' % (p, k)) for k in ('router', 'flood', 'fast_leave')] == ['1', '1', '0'], p

	def close(self):
		self.over = True
		self.collector.kill()
		self.collector.wait()
		subprocess.run(['pkill', '-9', '-f', self.dir], check=False)
		self.beat.join()


def done(r, sp, v, why, **more):
	rep = r.go(sp, **more).finish()
	assert (rep['verdict'], rep['why']) == (v, why), (rep['verdict'], rep['why'], rep['log'], rep['compare'])
	r.same()
	return rep


def p_pass(new):
	"""three decoders on two channels, nothing happens"""
	r = new()
	rep = done(r, spec(SNOOP), 'LITTLE', ['snoop_short'])
	assert rep['before'] == rep['after'] and not rep['diff'] and rep['back'] is True, rep
	assert [x['what'] for x in rep['log'] if x['what'] in ('baseline', 'changed', 'soak', 'rollback', 'recover')] == ['baseline', 'changed', 'soak', 'rollback', 'recover']
	assert rep['rule_out'] > 1000 and rep['candidate']['watch_s'] >= 4 and rep['candidate']['ports']['lan1']['kbps'] > 6000, rep
	assert len(rep['rows']) > 8 and len(rep['rows'][0]) == len(rep['axis'])


def p_change_is_on(new):
	r = new()
	r.go(spec(SNOOP))
	r.phase('soak')
	assert r.get('br0/bridge/multicast_snooping') == '0'
	r.finish()
	r.same()


def p_all_channels_stop(new):
	r = new()
	r.tv = lambda snoop: {} if snoop else {'gone': (A, B)}
	rep = done(r, spec(SNOOP, soak=30, tv_stop_s=2), 'REGRESS', ['tv_stop'])
	assert rep['secs'] < 25 and rep['back'] is True, rep


def p_one_port_of_three(new):
	"""the others go on: only the counters of the port show it"""
	r = new()
	r.tv = lambda snoop: {} if snoop else {'starve': ('lan2',)}
	rep = done(r, spec(SNOOP, soak=30, port_short_s=3), 'REGRESS', ['port_short'])
	assert rep['end']['port'] == 'lan2' and rep['secs'] < 25, rep


def p_flood(new):
	r = new()
	r.tv = lambda snoop: {} if snoop else {'flood': 82000}
	rep = done(r, spec(SNOOP, soak=30), 'REGRESS', ['port_load'])
	assert rep['end']['v'] >= 85, rep


def p_processor(new):
	r = new()
	r.tv = lambda snoop: {} if snoop else {'cpu': 100}
	done(r, spec(SNOOP, soak=30), 'REGRESS', ['cpu'])


def p_busy_before(new):
	"""as busy without the change: not its doing"""
	r = new()
	r.tv = lambda snoop: {'cpu': 100, 'flood': 82000}
	rep = done(r, spec(SNOOP, base=9, soak=14), 'LITTLE', ['snoop_short'])
	assert [x.get('at') or x['port'] for x in rep['log'] if x['what'] == 'busy_before'][:2] == ['cpu', 'lan1'], rep['log']


def p_errors_from_the_isp(new):
	"""measured before the bridge: worse, but never a REGRESS"""
	r = new()
	r.tv = lambda snoop: {} if snoop else {'cc': 3}
	rep = done(r, spec(SNOOP), 'DEGRADED', ['cc'])
	assert [m['where'] for m in rep['compare'] if m['id'] == 'cc'] == ['uplink']


def p_viewer_switches_off(new):
	"""all three have left: nobody's fault"""
	r = new()
	t = []

	def tv(snoop):
		if snoop and not t:
			return {}
		if not t:
			t.append(1)
			for g, h in ((A, 1), (A, 2), (B, 3)):
				r.leave(g, h)
		return {'gone': (A, B)}
	r.tv = tv
	done(r, spec(SNOOP, soak=30), 'ABORTED', ['viewer_left'])


def p_one_of_two_leaves(new):
	"""one decoder leaves A, the other one still wanted it"""
	r = new()
	t = []

	def tv(snoop):
		if snoop and not t:
			return {}
		if not t:
			t.append(1)
			r.leave(A, 1)
		return {'gone': (A, B)} if not snoop else {}
	r.tv = tv
	done(r, spec(SNOOP, soak=30), 'REGRESS', ['tv_stop'])


def p_no_tv_before(new):
	r = new()
	r.tv = lambda snoop: {'gone': (A, B)}
	rep = done(r, spec(SNOOP, base=10), 'ABORTED', ['no_tv'])
	assert rep.get('on') is None, 'something was changed'


def p_helper_silent(new):
	r = new()
	r.tv = lambda snoop: {} if snoop else {'blind': 1}
	done(r, spec(SNOOP, soak=12), 'ABORTED', ['no_data'])


def p_overridden(new):
	"""a hotplug script sets it back in the middle"""
	r = new()
	r.go(spec(SNOOP, soak=20))
	r.phase('soak')
	r.put('br0/bridge/multicast_snooping', 1)
	rep = r.finish()
	assert (rep['verdict'], rep['why']) == ('ABORTED', ['overridden']), rep
	r.same()


def p_two_changes_and_ports(new):
	r = new()
	r.go(spec({'id': 'port_flood', 'port': 'lan1', 'value': 0}, {'id': 'port_router', 'port': 'lan2', 'value': 2}, kind='ports', ports=['lan1', 'lan2']))
	r.phase('soak')
	assert r.get('lan1/brport/multicast_flood') == '0' and r.get('lan2/brport/multicast_router') == '2'
	assert r.finish()['verdict'] == 'PASS'
	r.same()


def p_sqm(new):
	r = new()
	os.makedirs(r.dir + '/sqmstate')
	open(r.dir + '/sqmstate/wan1.state', 'w').close()
	with open(r.dir + '/sqm', 'w') as f:
		f.write('#!/bin/sh\ncase $1 in stop) rm -f %s/sqmstate/*.state;; start) : > %s/sqmstate/wan1.state;; esac\n' % (r.dir, r.dir))
	os.chmod(r.dir + '/sqm', 0o755)
	r.go(spec({'id': 'sqm', 'value': 0}, kind='vlan'))
	r.phase('soak')
	assert os.listdir(r.dir + '/sqmstate') == []
	assert r.finish()['verdict'] == 'PASS'
	assert os.listdir(r.dir + '/sqmstate') == ['wan1.state']


def long(secs=60, kind='clock', **more):
	return dict(spec(SNOOP, **more), long={'by': kind, 'secs': secs})


def p_long(new):
	"""on and off by turns, everything back in between and at the end"""
	r = new()
	r.go(long())
	seen = set()
	while r.p.poll() is None:
		j = r.load('lab.run')
		seen.add((j.get('phase'), os.path.exists(r.dir + '/var/lab.undo')))
		time.sleep(0.05)
	rep = r.finish()
	assert ('on', True) in seen and ('off', False) in seen, seen
	assert (rep['verdict'], rep['why']) == ('LITTLE', ['fz_none', 'snoop_short']), rep
	assert rep['long']['turns'] >= 2 and 58 <= rep['secs'] < 75, rep['long']
	assert min(rep['long'][k]['watch'] for k in 'ab') > 8 and not rep['diff'], rep['long']
	r.same()


def p_long_freezes_with_it(new):
	"""the TV stops soon after every change: put back each time, over after three"""
	r = new()
	t = [0]

	def tv(snoop):
		t[0] = 0 if snoop else t[0] or time.time()
		return {'gone': (A, B)} if t[0] and time.time() - t[0] > 3 else {}
	r.tv = tv
	r.go(long(120, tv_stop_s=2))
	rep = r.finish(150)
	assert rep['verdict'] == 'REGRESS' and rep['why'] == ['tv_stop'], (rep['why'], rep['long'], rep['freezes'], rep['log'])
	assert rep['long']['turns'] == 3 and rep['long']['b']['n'] == 3 and rep['long']['a']['n'] == 0, rep['long']
	r.same()


def p_long_nothing_changed(new):
	"""the same turns, and not one setting touched"""
	r = new()
	r.go(dict(spec({'id': 'none', 'value': 0}), long={'by': 'clock', 'secs': 60}))
	while r.p.poll() is None:
		r.same()
		assert not r.load('lab.run').get('on_m'), 'a window to leave out'
		time.sleep(0.1)
	rep = r.finish()
	assert rep['long']['turns'] >= 2 and not rep['diff'] and rep['why'][0] == 'fz_none', rep['why']


def p_long_late_effect(new):
	"""what comes of the change after it was taken back is not held against the time without it"""
	r = new()
	t = {'was': '1', 'at': 0}

	def tv(snoop):
		q = r.get('br0/bridge/multicast_querier')
		if q != t['was']:
			t.update(was=q, at=time.time())
		return {'gone': (A, B)} if q == '1' and 2 < time.time() - t['at'] < 5.4 and t['at'] else {}
	r.tv = tv
	r.go(dict(spec({'id': 'querier', 'value': 0}), long={'by': 'clock', 'secs': 60}))
	rep = r.finish(90)
	assert rep['long']['a']['f'] == 0 and rep['long']['swap'] >= 1, (rep['long'], rep['freezes'], rep['bands'])
	r.same()


def p_long_cable(new):
	"""the link to the ISP drops in every turn with the change, and once without it"""
	r = new()
	r.go(long())
	n = 1

	def drop():
		nonlocal n
		n += 1
		r.put('wan1/carrier', 0)
		r.tv = lambda snoop: {'gone': (A, B)}
		time.sleep(3.4)
		n += 1
		r.put('wan1/carrier', 1)
		r.put('wan1/carrier_changes', n)
		r.tv = lambda snoop: {}
	for ph in ('off', 'on', 'off', 'on'):
		r.phase(ph)
		time.sleep(3)
		drop()
	rep = r.finish(90)
	assert rep['long']['other'] >= 3 and rep['long']['a']['f'] == rep['long']['b']['f'] == 0, (rep['long'], rep['freezes'])
	assert rep['why'][0] == 'fz_none' and {f['why'] for f in rep['freezes']} == {'link'}, rep['freezes']
	r.same()


def p_cable(new):
	"""the short test: no result, instead of a change that stops the TV"""
	r = new()
	r.go(spec(SNOOP, soak=30, tv_stop_s=2))
	r.phase('soak')
	r.put('wan1/carrier', 0)
	r.tv = lambda snoop: {'gone': (A, B)}
	r.phase('rollback', 'recover')
	r.put('wan1/carrier', 1)
	r.tv = lambda snoop: {}
	rep = r.finish()
	assert (rep['verdict'], rep['why']) == ('ABORTED', ['uplink_lost']), rep['why']


def p_long_nobody_watches(new):
	"""switched off in the middle: it waits, nothing changed, and no freeze"""
	r = new()
	r.go(long(60, 'watch'))
	r.phase('on')
	for g, h in ((A, 1), (A, 2), (B, 3)):
		r.leave(g, h)
	r.tv = lambda snoop: {'gone': (A, B)}
	r.phase('wait')
	time.sleep(3)
	assert not os.path.exists(r.dir + '/var/lab.undo')
	r.same()
	for g, h in ((A, 1), (A, 2), (B, 3)):
		r.join(g, h)
	r.tv = lambda snoop: {}
	r.phase('off')
	rep = r.finish(120)
	assert rep['verdict'] == 'LITTLE' and rep['why'] == ['fz_none', 'snoop_short'], (rep['why'], rep['freezes'])
	assert rep['long']['a']['watch'] + rep['long']['b']['watch'] >= 58, rep['long']
	r.same()


def p_long_result_so_far(new):
	"""killed in the middle: what there was is on disk; and no more writes than allowed"""
	for most, kill in ((None, True), (4, False)):
		r = new()
		f = r.dir + '/lab.part.json'
		r.go(long(), part={'file': f, 'every': 5, 'max': most, 'wall': 60})
		if kill:
			time.sleep(30)
			r.p.kill()
			r.p.wait()
			with open(f) as h:
				j = json.load(h)
			assert j['long']['a']['watch'] > 4 and j['upto'] >= time.time() - 9 and j['verdict'] and j['long']['seed'], j
			continue
		seen = set()
		while r.p.poll() is None:
			if os.path.exists(f):
				seen.add(os.stat(f).st_ino)
			time.sleep(0.1)
		assert 3 <= len(seen) <= 4, seen
		r.finish()


def p_long_clock_set(new):
	"""an hour back with the change on, an hour on without it: each freeze on its own side"""
	r = new()
	r.go(long())
	for ph, by in (('on', -3600), ('off', 3600)):
		r.phase(ph)
		time.sleep(2.5 if by < 0 else 4)
		r.skew += by
		r.tv = lambda snoop: {'gone': (A, B)}
		time.sleep(3.4)
		r.tv = lambda snoop: {}
	rep = r.finish(90)
	assert (rep['long']['a']['f'], rep['long']['b']['f']) == (1, 1), (rep['long'], rep['freezes'], rep['bands'], rep['ts'], rep['log'])
	assert all(0 < f['ts'] - rep['ts'] < 70 for f in rep['freezes']), rep['freezes']
	r.same()


def p_long_stopped(new):
	r = new()
	r.go(long(120))
	r.phase('on')
	r.p.send_signal(signal.SIGTERM)
	rep = r.finish(10)
	assert rep['why'][0] == 'stopped', rep
	r.same()


def p_long_killed(new):
	r = new()
	r.go(long(120))
	r.phase('on')
	time.sleep(1)
	assert r.get('br0/bridge/multicast_snooping') == '0'
	r.p.kill()
	r.p.wait()
	t = time.time()
	while os.path.exists(r.dir + '/var/lab.undo'):
		assert time.time() - t < 5, 'the guard did nothing'
		time.sleep(0.05)
	r.same()


class Operator:
	"""asks every second and cuts a channel nobody has reported for `keep` s. While
	snooping is on the decoders answer; off, nobody asks them (the router's own
	querier is part of its snooping)"""

	def __init__(self, r, keep=5, answered=lambda snoop: snoop):
		self.r, self.keep, self.answered, self.rep, self.last = r, keep, answered, time.time(), 0
		self.also = lambda snoop: {}

	def __call__(self, snoop):
		t, r = time.time(), self.r
		if t - self.last >= 1:
			self.last = t
			r.jrn.append({'s': len(r.jrn) + 1, 'w': t, 'k': 'G', 'grp': None})
			if self.answered(snoop):
				self.rep = t
				for i, g in enumerate((A, A, B)):
					r.join(g, i + 1)
		return dict({'gone': (A, B)} if t - self.rep > self.keep else {}, **self.also(snoop))


ASK = {'v': 1, 'ask': 'snooping'}


def p_ask_it_stops(new):
	"""the operator cuts the channels off without reports: two trials, and the answer"""
	r = new()
	r.tv = Operator(r)
	rep = r.go(ASK).finish(120)
	a = rep['ask']
	assert (a['answer']['a'], a['answer']['why'], a['answer']['who']) == ('on', 'stops', 'home') and rep['verdict'] == 'PASS', (a, rep['log'])
	assert len(a['tries']) == 2 and a['rests'] == 0 and a['stage'] == 1 and all(3 <= t['s'] <= 7 and t['back'] <= 4 for t in a['tries']), a
	r.same()


def p_ask_operator_drops_it(new):
	"""the reports go out all the time, and it stops all the same"""
	r = new()
	r.tv = Operator(r, answered=lambda snoop: True)
	t = [0]

	def also(snoop):
		t[0] = 0 if snoop else t[0] or time.time()
		return {'gone': (A,)} if t[0] and time.time() - t[0] > 5 else {}
	r.tv.also = also
	a = r.go(ASK).finish(120)['ask']
	assert (a['answer']['why'], a['answer']['who']) == ('stops', 'isp'), a
	r.same()


def p_ask_once_is_chance(new):
	"""one stop, and none in the two trials after it"""
	r = new()
	r.tv = Operator(r, answered=lambda snoop: True)
	t = [0, 0]

	def also(snoop):
		if snoop:
			t[0] = 0
			return {}
		if not t[0]:
			t[0], t[1] = time.time(), t[1] + 1
		return {'gone': (A, B)} if t[1] == 1 and time.time() - t[0] > 4 else {}
	r.tv.also = also
	rep = r.go(ASK).finish(150)
	a = rep['ask']
	assert (a['answer']['a'], a['answer']['why'], len(a['tries']), rep['verdict']) == ('unknown', 'once', 3, 'LITTLE'), a
	r.same()


def p_ask_begun_anew(new):
	"""another channel in the first trial, a script that sets it back in the second: neither counts"""
	r = new()
	r.tv = Operator(r, answered=lambda snoop: True)
	r.go(ASK)
	r.phase('try')
	time.sleep(3)
	r.leave(B, 3)
	r.tv.also = lambda snoop: {'gone': (B,)}
	r.phase('rest')
	r.tv.also = lambda snoop: {}
	r.join(B, 3)
	r.phase('try')
	time.sleep(2)
	r.put('br0/bridge/multicast_snooping', 1)
	r.phase('rest')
	assert r.load('lab.run')['ask'] == {'stage': 1, 'tries': [], 'rests': 0, 'again': 2}, r.load('lab.run')['ask']
	r.p.send_signal(signal.SIGTERM)
	rep = r.finish()
	assert (rep['ask']['answer']['a'], rep['ask']['answer']['why'], rep['why']) == ('unknown', 'early', ['stopped']), rep['ask']
	r.same()


def p_ask_both_stages(new):
	"""nothing stops: by turns, and what little there is gives no answer"""
	r = new()
	r.tv = Operator(r, answered=lambda snoop: True)
	r.go(ASK)
	r.phase('try')
	r.phase('off', secs=40)
	rep = r.finish(260)
	a = rep['ask']
	assert (a['stage'], a['tries'], a['answer']['a'], a['answer']['why']) == (2, [{'s': None}], 'unknown', 'little') and a['answer']['more'] > 0, a
	assert min(rep['long'][k]['watch'] for k in 'ab') >= 5 and rep['verdict'] == 'LITTLE', rep['long']
	r.same()


def p_ask_killed_in_the_return(new):
	"""snooping comes back in three moves: cut short in the middle, the querier is not left off"""
	r = new()
	for snoop in (0, 1):
		r.put('br0/bridge/multicast_snooping', snoop)
		r.put('br0/bridge/multicast_querier', 0)
		with open(r.dir + '/var/lab.undo', 'w') as f:
			json.dump({'tag': '1', 'pid': 0, 'S': {'br': 'br0', 'vid': 10, 'per_vlan': False}, 'steps': [{'id': 'snooping', 'value': 0, 'was': 1, 'querier': 1, 'back': 1}]}, f)
		subprocess.run(UCODE + [r.pkg + '/lab-run.uc', 'restore'], env=r.env(), check=True)
		r.same()


def p_bridge_fails_for_a_moment(new):
	"""a read or a write that fails once is no "somebody else's"; and what stays wrong stays noted"""
	for fail, back in ((1, True), (99, False)):
		r = new()
		st, br = r.dir + '/st', r.dir + '/bridge'
		with open(st, 'w') as f:
			f.write('0 1 %d' % fail)
		with open(br, 'w') as f:
			f.write('''#!%s
import sys
a = sys.argv[1:]
s, q, bad = map(int, open('%s').read().split())
if bad:
	open('%s', 'w').write('%%d %%d %%d' %% (s, q, bad - 1))
	sys.exit(1)
if 'show' in a:
	print('[{"ifname":"br0","vlans":[{"vlan":10,"mcast_snooping":%%d,"mcast_querier":%%d}]}]' %% (s, q))
elif 'mcast_snooping' in a: s = int(a[-1])
elif 'mcast_querier' in a: q = int(a[-1])
open('%s', 'w').write('%%d %%d 0' %% (s, q))
''' % (sys.executable, st, st, st))
		os.chmod(br, 0o755)
		with open(r.dir + '/var/lab.undo', 'w') as f:
			json.dump({'tag': '1', 'pid': 0, 'S': {'br': 'br0', 'vid': 10, 'per_vlan': True}, 'steps': [{'id': 'snooping', 'value': 0, 'was': 1, 'querier': 1}]}, f)
		subprocess.run(UCODE + [r.pkg + '/lab-run.uc', 'restore'], env=dict(r.env(), ISP_TESTER_BRIDGE=br), check=True)
		with open(st) as f:
			assert (f.read()[:3] == '1 1') == back
		assert os.path.exists(r.dir + '/var/lab.undo') != back


def p_ask_cut_short(new):
	"""the collector gone, or the runner killed, in every phase"""
	for ph in ('baseline', 'try', 'rest', 'on'):
		for how in ('collector', 'runner'):
			r = new()
			r.tv = Operator(r, answered=lambda snoop: True)
			t = [0, 0]

			def also(snoop, t=t, ph=ph):
				# (a rest comes after a stop, and no second one)
				if snoop:
					t[0] = 0
					return {}
				t[0] = t[0] or time.time()
				return {'gone': (A, B)} if ph == 'rest' and time.time() - t[0] > 3 else {}
			r.tv.also = also
			r.go(ASK)
			r.phase(ph, secs=60)
			time.sleep(0.5)
			if how == 'collector':
				r.collector.kill()
				r.collector.wait()
				assert r.finish()['why'] == ['collector']
			else:
				r.p.kill()
				r.p.wait()
				end = time.time() + 6
				while os.path.exists(r.dir + '/var/lab.undo'):
					assert time.time() < end, 'the guard did nothing'
					time.sleep(0.05)
			r.same()


def p_already_so(new):
	r = new()
	rep = done(r, spec({'id': 'snooping', 'value': 1}), 'ABORTED', ['apply'])
	assert rep['end']['why'] == 'already'


def p_stop(new):
	r = new()
	r.go(spec(SNOOP, soak=30))
	r.phase('soak')
	r.p.send_signal(signal.SIGTERM)
	t = time.time()
	while r.get('br0/bridge/multicast_snooping') != '1':
		assert time.time() - t < 3, 'not put back at once'
		time.sleep(0.05)
	rep = r.finish()
	assert (rep['verdict'], rep['why']) == ('ABORTED', ['stopped']), rep
	r.same()


def p_collector_gone(new):
	r = new()
	r.go(spec(SNOOP, soak=30))
	r.phase('soak')
	r.collector.kill()
	r.collector.wait()
	assert r.finish()['why'] == ['collector']
	r.same()


def p_runner_killed(new):
	r = new()
	r.go(spec(SNOOP, soak=30))
	r.phase('soak')
	r.p.kill()
	r.p.wait()
	t = time.time()
	while os.path.exists(r.dir + '/var/lab.undo'):
		assert time.time() - t < 5, 'the guard did nothing'
		time.sleep(0.05)
	r.same()


def p_runner_hangs(new):
	"""stopped dead, not killed: the guard's time runs out"""
	r = new()
	r.go(spec(SNOOP, base=2, soak=2))
	r.phase('settle', 'soak')
	r.p.send_signal(signal.SIGSTOP)
	t = time.time()
	while os.path.exists(r.dir + '/var/lab.undo'):
		assert time.time() - t < 35, 'the guard did nothing'
		time.sleep(0.2)
	r.p.wait(5)
	r.same()


def p_restore(new):
	"""what the collector's next start does, the guard being dead too"""
	r = new()
	r.go(spec(SNOOP, soak=30))
	r.phase('soak')
	subprocess.run(['pkill', '-9', '-f', self_guard(r)], check=False)
	r.p.kill()
	r.p.wait()
	time.sleep(1.2)
	assert r.get('br0/bridge/multicast_snooping') == '0'
	subprocess.run(UCODE + [r.pkg + '/lab-run.uc', 'restore'], env=r.env(), check=True)
	r.same()


def self_guard(r):
	return 'lab-run.uc guard ' + r.tag


def p_bad_specs(new):
	r = new()
	for sp, more in ((spec({'id': 'snooping', 'value': 2}), {}), (spec(SNOOP, soak=121), {}), (spec({'id': 'querier', 'value': 0}, soak=2), {}), (spec(SNOOP, tv_stop_s=0), {}), (spec(), {}), (dict(spec(SNOOP), v=2), {}),
			(spec({'id': 'port_flood', 'port': 'eth9', 'value': 0}, kind='ports', ports=['eth9']), {}), (spec(SNOOP), {'br': 'br0; x'}), (spec(SNOOP), {'vid': 0}), (spec(SNOOP), {'ports': ['../x']})):
		r.go(sp, **more)
		assert r.p.wait(10) == 2, (sp, more)
		assert not os.path.exists(r.dir + '/var/lab.undo')
	r.same()


# ----------------------------------------------------------- a real bridge

class Bridge(F.Router, Common):
	"""snooping per VLAN, both decoders on the same channel, isp-tester-tsmon"""

	def __init__(self, tmp, pkg):
		super().__init__(tmp, pkg, {'ts': True})
		self.cmd = ['ip', 'netns', 'exec', self.ns]
		self.procs.append(subprocess.Popen(self.cmd + [F.TSMON, '-i', 'wan1', '-v', '10', '-d', 'in', '-o', self.dir + '/var/tsmon.json'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
		self.until('the helper', lambda: self.load('tsmon.json').get('groups'), 15)

	# (Common's, not those of the simulated faults)
	begin, finish, load = Common.begin, Common.finish, Common.load

	def go(self, sp):
		return self.begin(sp, per_vlan=True, ports=['lan1', 'lan2'], grps=[F.G1], watch={'lan1': [F.G1], 'lan2': [F.G1]})

	def snoop(self):
		for e in json.loads(self.bridge('-j', '-d', 'vlan', 'global', 'show', 'dev', 'br0')):
			for v in e['vlans']:
				if v['vlan'] == 10:
					return v['mcast_snooping']


def b_snooping(new):
	"""flooded for a while: both go on, and the table is there again afterwards"""
	r = new()
	r.go(spec(SNOOP, kind='vlan', soak=6))
	r.phase('soak')
	assert r.snoop() == 0
	rep = r.finish()
	# (the processor is this machine's, busy with the other tests)
	assert not set(rep['why']) - {'same', 'better', 'snoop_short', 'cpu', 'sirq', 'softnet'} and rep['before'] == rep['after'], (rep['why'], rep)
	for p in ('lan1', 'lan2'):
		assert F.gap(r, p, rep['on'], rep['off'] + 2) < 1.5, p
	r.same()


SNIFF = '''
import socket, sys, time
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3))
s.settimeout(0.5)
n, end = 0, time.time() + float(sys.argv[1])
while time.time() < end:
	try:
		f, a = s.recvfrom(2048)
	except socket.timeout:
		continue
	if a[2] == socket.PACKET_OUTGOING:
		continue
	o = 18 if f[12:14] == b'\\x81\\x00' else 14
	if f[o - 2:o] == b'\\x08\\x00' and f[o + 9] == 2 and f[o + (f[o] & 15) * 4] == 0x11:
		n += 1
print(n)
'''


def b_snooping_own_querier(new):
	"""the router may ask, too: the picture goes on when snooping is back, and the operator never hears it"""
	r = new()
	r.bridge('vlan', 'global', 'set', 'vid', '10', 'dev', 'br0', 'mcast_querier', '1')
	rule = 'oifname "wan1" ether type 8021q vlan id 10 @ll,216,8 2 @ll,272,32 0xe0000001 drop'
	subprocess.run(r.cmd + ['nft', '-f', '-'], check=True, text=True, input='table bridge isp_tester {\n%s}\n' % ''.join(
		'chain %s {\ntype filter hook %s priority -300; policy accept;\n%s\n}\n' % (h, h, rule) for h in ('output', 'postrouting')))
	r.before = r.state()
	r.go(spec(SNOOP, kind='vlan', soak=6))
	r.phase('soak')
	assert r.snoop() == 0
	p = subprocess.Popen(['ip', 'netns', 'exec', r.far['wan1'], sys.executable, '-c', SNIFF, '14'], stdout=subprocess.PIPE, text=True)
	rep = r.finish()
	for port in ('lan1', 'lan2'):
		assert F.gap(r, port, rep['on'], rep['off'] + 4) < 1.5, (port, F.gap(r, port, rep['on'], rep['off'] + 4))
	r.same()
	assert p.communicate(timeout=30)[0].strip() == '0', 'a query of the router got out to the operator'


def b_port_flood_and_router(new):
	r = new()
	r.go(spec({'id': 'port_router', 'port': 'lan1', 'value': 2}, {'id': 'fast_leave', 'port': 'lan1', 'value': 1}, kind='ports', ports=['lan1']))
	assert r.finish()['verdict'] in ('PASS', 'DEGRADED')
	r.same()


def b_runner_killed(new):
	r = new()
	r.go(spec(SNOOP, kind='vlan', soak=30))
	r.phase('soak')
	os.kill(r.load('lab.run')['pid'], signal.SIGKILL)
	r.p.wait()
	r.until('the guard', lambda: not os.path.exists(r.dir + '/var/lab.undo'), 6)
	assert r.snoop() == 1
	r.same()


def b_uplink_silent(new):
	"""the operator stops: rolled back on its own"""
	r = new()
	r.go(spec(SNOOP, kind='vlan', soak=60, tv_stop_s=2))
	r.phase('soak')
	r.op.send_signal(signal.SIGSTOP)
	r.phase('rollback', 'recover', secs=10)
	r.op.send_signal(signal.SIGCONT)
	rep = r.finish()
	assert rep['why'][-1] == 'tv_stop' and rep['verdict'] == 'REGRESS', rep
	r.same()


# ---------------------------------------------------------------------- all

def main():
	if os.geteuid() and subprocess.run(['sudo', '-n', 'true'], capture_output=True).returncode == 0:
		keep = ['%s=%s' % (k, os.environ[k]) for k in ('UCODE', 'LD_LIBRARY_PATH', 'PATH', 'CI') if k in os.environ]
		os.execvp('sudo', ['sudo', '-n', 'env'] + keep + [sys.executable] + sys.argv)
	why = 'not root' if os.geteuid() else F.ready()
	tmp = tempfile.mkdtemp(prefix='isl-')
	pkg = tmp + '/isp-tester'
	shutil.copytree(os.path.join(ROOT, 'root/usr/share/isp-tester'), pkg)
	for f, a, b in SHORT:
		with open('%s/%s' % (pkg, f)) as h:
			src = h.read()
		assert a in src, a
		with open('%s/%s' % (pkg, f), 'w') as h:
			h.write(src.replace(a, b))
	names = [n for n in globals() if n[:2] in ('p_', 'b_') and (len(sys.argv) < 2 or n[2:] in sys.argv[1:])]
	if why:
		print('the real bridge is skipped: ' + why)
		names = [n for n in names if n[0] == 'p']
	else:
		F.T.FAST = tmp + '/isp-tester-igmp'
		F.TSMON = tmp + '/isp-tester-tsmon'
		subprocess.run(['gcc', '-std=gnu99', '-O1', '-o', F.T.FAST, F.T.SRC], check=True)
		subprocess.run(['gcc', '-std=gnu99', '-O2', '-o', F.TSMON, os.path.join(ROOT, 'tsmon/src/tsmon.c')], check=True)
	count, lock = [0], threading.Lock()

	def one(n):
		rs, t = [], time.time()

		def new():
			with lock:
				count[0] += 1
				i = count[0]
			rs.append(Paper(tmp, pkg, i) if n[0] == 'p' else Bridge(tmp, pkg))
			return rs[-1]
		try:
			globals()[n](new)
			return n, None, time.time() - t
		except Exception:  # noqa: BLE001
			return n, traceback.format_exc()[-2500:], time.time() - t
		finally:
			for r in rs:
				r.close()
	bad = 1 if why and os.environ.get('CI') else 0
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
