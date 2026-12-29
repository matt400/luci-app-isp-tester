#!/usr/bin/env python3
"""The change lab in the running collector: a request starts a run of its own,
what is logged meanwhile is marked, the result is kept, nothing else starts
beside it. The run itself is checked in tests/lab.

    UCODE="ucode -L <modules>" python3 tests/collector/test_lab.py
"""
import json
import os
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_collector import have_uloop  # noqa: E402
from test_tvtest import Tv  # noqa: E402

FLOOD = {'id': 'port_flood', 'port': 'lan2', 'value': 0}


@unittest.skipUnless(have_uloop(), 'ucode without uloop')
class TestLab(unittest.TestCase):
	def setUp(self):
		self.r = Tv()
		os.makedirs(os.path.join(self.r.sys, 'lan2/brport'))
		for k, v in (('multicast_flood', 1), ('multicast_fast_leave', 0), ('multicast_router', 1)):
			self.r.write('lan2/brport/' + k, v)

	def tearDown(self):
		self.r.stop()
		self.r.close()

	def ask(self, **q):
		with open(os.path.join(self.r.dir, 'var/lab.req'), 'a') as f:
			f.write(json.dumps(dict(q, ts=int(time.time()))) + '\n')

	def spec(self, *changes, **more):
		return dict({'v': 1, 'baseline_sec': 30, 'soak_sec': 30, 'target_scope': {'kind': 'ports', 'ports': ['lan2']}, 'changes': list(changes)}, **more)

	def st(self):
		try:
			with open(os.path.join(self.r.dir, 'var/lab.json')) as f:
				return json.load(f)
		except (OSError, ValueError):
			return {}

	def until(self, what, cond, secs=20):
		end = time.time() + secs
		while time.time() < end:
			if cond():
				return
			time.sleep(0.2)
		self.fail('no %s: %s' % (what, self.st()))

	def flag(self):
		with open(os.path.join(self.r.sys, 'lan2/brport/multicast_flood')) as f:
			return f.read().strip()

	def look(self):
		"""what the page asks for"""
		self.r.put('var/lab.page', time.time())
		return (self.st().get('info') or {})

	def test_a_run(self):
		r = self.r
		r.start(env=r.env)
		self.until('channel', lambda: self.look().get('no', 'x') is None and self.look()['receivers'][0]['channels'])
		i = self.look()
		self.assertEqual((i['receivers'][0]['port'], i['receivers'][0]['channels'], i['changes']['port_flood']['ports']['lan2']), ('lan2', ['TV A'], {'now': 1}))
		self.assertEqual(i['changes']['snooping']['why'], 'unknown')
		# refused by the collector itself
		for spec, why in ((self.spec(dict(FLOOD, port='lan9'), target_scope={'kind': 'ports', 'ports': ['lan9']}), 'bad_scope'), (self.spec(FLOOD, target_scope={'kind': 'vlan', 'ports': []}), 'port_wide'),
				(self.spec(dict(FLOOD, value=1)), 'already'), (self.spec({'id': 'snooping', 'value': 0}, target_scope={'kind': 'vlan', 'ports': []}), 'unknown'), (self.spec(FLOOD, soak_sec=3), 'bad_time')):
			self.ask(op='start', spec=spec, min_ports=0)
			self.until(why, lambda: (self.st().get('err') or {}).get('code') == why)
		self.ask(op='start', spec=self.spec(FLOOD), min_ports=2)
		self.until('few', lambda: self.st()['err']['code'] == 'few_receivers')
		# started: no test of the TV beside it
		self.ask(op='start', spec=self.spec(FLOOD), min_ports=1)
		self.until('baseline', lambda: (self.st().get('run') or {}).get('phase') == 'baseline')
		self.assertEqual(self.flag(), '1')
		r.ask(op='quick')
		self.until('busy', lambda: '"busy"' in r.text('var/tvtest.json'))
		self.until('soak', lambda: self.flag() == '0', 45)
		self.until('phase', lambda: self.st()['run']['phase'] == 'soak', 20)
		# a link lost while the change is on is no fault of the line
		r.link('eth1', False)
		time.sleep(2.5)
		r.link('eth1', True)
		time.sleep(2)
		self.ask(op='stop')
		self.until('end', lambda: not self.st().get('run'), 40)
		self.assertEqual(self.flag(), '1')
		with open(os.path.join(r.dir, 'etc/lab.json')) as f:
			res = json.load(f)['list']
		self.assertEqual([(x['verdict'], x['why']) for x in res], [('ABORTED', ['stopped'])])
		with open(os.path.join(r.dir, 'run/lab/%d.json' % res[0]['ts'])) as f:
			text = f.read()
		self.assertGreater(len(json.loads(text)['rows']), 20)
		self.assertNotIn('239.0.0.1', text)
		self.assertNotRegex(text, r'([0-9a-f]{2}:){5}')
		time.sleep(2)
		ev = r.events()
		self.assertEqual([e['d']['op'] for e in ev if e['type'] == 'change_test'], ['start', 'end'])
		down = [e for e in ev if e['type'] in ('link_down', 'link_flap') and e['src'] == 'eth1']
		self.assertTrue(down and all(e.get('m') == 1 and e['d']['fault'] == 'lab' for e in down), down)

	def test_a_long_run(self):
		"""stopped, and once more ended by a restart of the monitor: both have a result"""
		r = self.r
		r.start(env=r.env)
		self.until('channel', lambda: self.look().get('no', 'x') is None and self.look()['receivers'][0]['channels'])
		spec = self.spec(FLOOD, long={'by': 'clock', 'secs': 86400})

		def results():
			try:
				with open(os.path.join(r.dir, 'etc/lab.json')) as f:
					return [(x['verdict'], x['why'], x['long']['by']) for x in json.load(f)['list']]
			except OSError:
				return []
		self.ask(op='start', spec=spec, min_ports=0)
		self.until('off', lambda: ((self.st().get('run') or {}).get('long') or {}).get('a', {}).get('watch', 0) > 1, 30)
		with open(os.path.join(r.dir, 'var/lab.watch')) as f:
			self.assertEqual(list(json.load(f)['watch']), ['lan2'])
		self.ask(op='stop')
		self.until('a result', lambda: len(results()) == 1)
		time.sleep(1.5)
		self.ask(op='start', spec=spec, min_ports=0)
		self.until('off again', lambda: ((self.st().get('run') or {}).get('long') or {}).get('a', {}).get('watch', 0) > 1, 30)
		r.stop()
		r.start(env=r.env)
		self.until('the second result', lambda: len(results()) == 2, 30)
		self.assertEqual([x[0] for x in results()] + [x[2] for x in results()], ['ABORTED', 'ABORTED', 'clock', 'clock'])
		self.assertEqual(self.flag(), '1')

	def test_the_monitor_stops_in_the_middle(self):
		r = self.r
		r.start(env=r.env)
		self.until('channel', lambda: self.look().get('no', 'x') is None and self.look()['receivers'][0]['channels'])
		self.ask(op='start', spec=self.spec(FLOOD), min_ports=0)
		self.until('soak', lambda: self.flag() == '0', 45)
		r.stop()
		self.until('back', lambda: self.flag() == '1', 10)
		self.until('nothing left', lambda: not os.path.exists(os.path.join(r.dir, 'var/lab.undo')), 10)


if __name__ == '__main__':
	unittest.main(verbosity=2)
