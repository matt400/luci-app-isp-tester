#!/usr/bin/env python3
"""The IPTV test tab in the running collector: a fake router (test_collector's
Sim), a fake isp-tester-tsmon that plays a channel, a fake isp-tester-igmp that
notes its arguments and signals, a fake nft. What the tests send is checked in
tests/igmp; here: who starts and ends them, and that nothing stays behind.

    UCODE="ucode -L <modules>" python3 tests/collector/test_tvtest.py
"""
import json
import os
import shutil
import signal
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_collector import Sim, have_uloop  # noqa: E402

A, X = '239.0.0.1', '239.0.0.9'

TSMON = r'''#!/usr/bin/env python3
import json, os, sys, time, signal
a = sys.argv
out = a[a.index('-o') + 1]
D = %(dir)r
uplink = 'eth1' in a
jrn, s, t0 = [], 0, time.time()
def add(k, grp='', mr=None, w=None):
    global s
    s += 1
    e = {'s': s, 'w': w or time.time(), 'k': k, 'grp': grp, 'h': 1}
    if mr: e['mr'] = mr
    jrn.append(e)
n = 0
signal.signal(signal.SIGTERM, lambda *x: os._exit(0))
while os.getppid() != 1:
    n += 1
    sec = int(time.time())
    if uplink:
        if n == 1: add('R', %(A)r)
        if sec %% 5 == 0: add('G', '', 10, sec + 0.0); add('R', %(A)r, None, sec + 0.013)
        if os.path.exists(D + '/ask'): os.unlink(D + '/ask'); add('Q', %(A)r, 10); add('R', %(A)r)
        # the test's own messages, seen on the port
        if os.path.exists(D + '/testing') and n %% 3 == 0: add('R', %(X)r); add('L', %(X)r); add('Q', %(X)r, 10)
    elif sec %% 5 == 0: add('r', %(A)r, None, sec + 0.010)
    g = [{'grp': %(A)r, 'id': 1, 'age': 100 + n, 'idle': 0.0, 'kbps': 9000, 'cc': 0, 'lost': 0, 'tei': 0, 'gaps': 0, 'av': 'video', 'df': [12], 'mlr': [0]}] if uplink else []
    if uplink and os.path.exists(D + '/testing'):
        g.append({'grp': %(X)r, 'id': 2, 'age': n, 'idle': 0.0, 'kbps': 9000, 'cc': 50 * n, 'lost': 50 * n, 'tei': 0, 'gaps': n, 'gap_last_ms': 900, 'av': 'video'})
    j = {'pid': os.getpid(), 'ts': int(time.time()), 'tsw': time.time(), 'up': time.time() - t0, 'drops': 0, 'groups': g, 'jrn': jrn[-100:], 'joins': [],
        'igmp': {'gen': n // 5, 'gen_age': 1, 'src': '192.0.2.1', 'max_resp': 10, 'qqic': 0, 'ver': 2}, 'members': []}
    with open(out + '.new', 'w') as f: json.dump(j, f)
    os.rename(out + '.new', out)
    time.sleep(1.02 - time.time() %% 1)
'''

IGMP = r'''#!/usr/bin/env python3
import json, os, sys, time, signal, ctypes
D, a = %(dir)r, sys.argv[1:]
def note(x):
    with open(D + '/igmp.log', 'a') as f: f.write(x + '\n')
note(' '.join(a))
if '-L' in a: sys.exit(0)
ctypes.CDLL(None).prctl(1, signal.SIGTERM)
out = a[a.index('-o') + 1]
tests = a[a.index('-t') + 1].split(',')
def put(state, reason=None, runs=2):
    t = {k: {'n': 3, 'runs': [{'q': [12], 'mr': 1000, 'ans': [3], 'cut': False, 'gap_ms': 20, 'first_ms': 40}] * runs} for k in tests}
    with open(out + '.new', 'w') as f:
        json.dump({'v': 1, 'state': state, 'reason': reason, 'pid': os.getpid(), 'leaves': 4, 'pct': 50, 'left': 5, 'cur': {'t': tests[0], 'i': 1, 'n': 3}, 'tests': t, 'ended': {'left': True, 'stopped': True}}, f)
    os.rename(out + '.new', out)
def term(*x): note('TERM leave'); put('aborted', 'stopped'); os._exit(5)
def usr2(*x): note('USR2 leave the first'); put('aborted', 'decoder'); os._exit(3)
signal.signal(signal.SIGUSR2, usr2)
def usr1(*x): note('USR1'); put('aborted', 'decoder'); os._exit(3)
signal.signal(signal.SIGTERM, term); signal.signal(signal.SIGUSR1, usr1)
open(D + '/testing', 'w').close()
put('running')
time.sleep(float(open(D + '/secs').read()))
put('done', None, 3)
'''

NFT = r'''D=%(dir)s
case "$*" in
"-f -") t=$(cat); echo "$t" >> $D/nft.log
	case "$t" in delete*) sed -i "/${t##* }/d" $D/tables;; *) echo "$t" | sed -n 's/^\(table bridge [a-z_0-9]*\).*/\1/p' >> $D/tables;; esac;;
"list tables bridge") cat $D/tables;;
"delete table bridge "*) sed -i "/$4/d" $D/tables; echo "$*" >> $D/nft.log;;
*) exit 1;;
esac
'''


class Tv(Sim):
	def __init__(self, secs=4):
		super().__init__()
		self.port('eth1')
		self.port('lan2')
		self.write('eth1/address', 'aa:bb:cc:00:00:01')
		os.makedirs(os.path.join(self.sys, 'br0/bridge'))
		self.write('br0/bridge/vlan_stats_enabled', 1)
		self.write('br0/bridge/multicast_snooping', 1)
		for p in ('eth1', 'lan2'):
			os.symlink('../br0', os.path.join(self.sys, p, 'master'))
		self.vlan = os.path.join(self.dir, 'vlan.json')
		self.mdb([A])
		with open(self.vlan, 'w') as f:
			v = [{'vlan': 10, 'rx_bytes': 10 ** 6, 'rx_packets': 1000, 'tx_bytes': 0, 'tx_packets': 0}]
			json.dump([{'ifname': 'eth1', 'vlans': v}, {'ifname': 'lan2', 'vlans': v}], f)
		m = {'dir': self.dir, 'A': A, 'X': X}
		br = self.tool('bridge', f'case "$*" in *"mdb show"*) cat {self.dir}/mdb.json;; *"vlan show vid"*) cat {self.vlan};; *) echo "[]";; esac\n')
		for n, t in (('tsmon', TSMON), ('igmp', IGMP)):
			p = os.path.join(self.dir, 'bin', n)
			with open(p, 'w') as f:
				f.write(t % m)
			os.chmod(p, 0o755)
		open(os.path.join(self.dir, 'tables'), 'w').close()
		self.put('secs', secs)
		self.env = {'ISP_TESTER_BRIDGE': br, 'ISP_TESTER_TSMON': os.path.join(self.dir, 'bin/tsmon'), 'ISP_TESTER_IGMP': os.path.join(self.dir, 'bin/igmp'),
			'ISP_TESTER_NFT': self.tool('nft', NFT % m)}
		self.cfg['iptv'] = {'enabled': True, 'vlan': 10, 'upstream': 'eth1', 'sample_interval': 1, 'min_kbps': 500, 'quality': True, 'names': True,
			'decoders': False, 'dhcp': False, 'igmp': True, 'igmp_query': True, 'channels': {A: 'TV A', X: 'TV X'}}

	def put(self, name, v):
		with open(os.path.join(self.dir, name), 'w') as f:
			f.write(str(v))

	def mdb(self, groups):
		with open(os.path.join(self.dir, 'mdb.new'), 'w') as f:
			json.dump([{'mdb': [{'dev': 'br0', 'port': 'lan2', 'grp': g, 'state': 'temp', 'vid': 10, 'timer': '200.00'} for g in groups], 'router': {}}], f)
		os.rename(os.path.join(self.dir, 'mdb.new'), os.path.join(self.dir, 'mdb.json'))

	def ask(self, **q):
		with open(os.path.join(self.dir, 'var/tvtest.req'), 'a') as f:
			f.write(json.dumps(dict(q, ts=int(time.time()))) + '\n')

	def text(self, name):
		try:
			with open(os.path.join(self.dir, name)) as f:
				return f.read()
		except OSError:
			return ''

	def tv(self):
		try:
			return json.loads(self.text('var/tvtest.json') or '{}')
		except ValueError:
			return {}

	def until(self, what, secs=25):
		end = time.time() + secs
		while time.time() < end:
			if what():
				return
			time.sleep(0.2)
		raise AssertionError('timeout: %s\n%s\n%s' % (self.tv(), self.text('igmp.log'), self.text('nft.log')))

	def go(self):
		self.start(env=self.env)
		self.until(lambda: self.tv().get('v') and self.text('var/tsmon.json'))
		time.sleep(3)

	def results(self):
		return json.loads(self.text('etc/tvtest.json') or '{"list":[]}')['list']

	def tests(self):
		return [(e['d']['op'], e['d']['what'], e['d'].get('why')) for e in self.events() if e['type'] == 'iptv_test']


@unittest.skipUnless(have_uloop(), 'ucode without uloop')
class TestTvTest(unittest.TestCase):
	def setUp(self):
		self.s = Tv()

	def tearDown(self):
		if getattr(self.s, 'proc', None) and self.s.proc.poll() is None:
			self.s.stop()
		shutil.rmtree(self.s.dir, ignore_errors=True)

	ACT = {'op': 'active', 'tests': ['a1', 'a3'], 'grp': X}

	def clean(self):
		self.s.until(lambda: self.s.text('tables').strip() == '')

	def test_run_to_the_end(self):
		"""the filter is there before anything is sent and gone after it; the
		test makes no entry of a fault, a stream or a channel change"""
		s = self.s
		s.go()
		s.ask(op='obs', hours=24)
		s.until(lambda: s.tv().get('obs'))
		s.ask(**self.ACT)
		s.until(lambda: (s.tv().get('run') or {}).get('what') == 'active')
		self.assertIn('timeout', s.text('nft.log'))
		self.assertIn(X, s.text('nft.log'))
		s.ask(op='quick')
		s.until(lambda: (s.tv().get('err') or {}).get('code') == 'busy')
		s.put('ask', '')
		s.until(lambda: s.results())
		r = s.results()[0]['active']['res']
		self.assertEqual([(x['id'], x['res']) for x in r], [('a1', 'ok'), ('a3', 'ok')])
		self.clean()
		s.until(lambda: s.tv()['obs']['rows'])
		self.assertEqual([(x['src'], x['ans'], x['n']) for x in s.tv()['obs']['rows']], [('out', 'ok', 1)], 'the test channel is not in the observation')
		self.assertEqual(s.tv()['obs']['idle'], 0)
		s.stop()
		bad = [e['type'] for e in s.events() if e['type'] in ('stream_stall', 'ts_errors', 'stream_start', 'stream_resume', 'join_slow')]
		self.assertEqual(bad, [])
		self.assertEqual(s.tests(), [('start', 'obs', None), ('start', 'active', None), ('end', 'active', None)])
		self.assertNotIn(X, s.text('run/events.json') + s.text('etc/tvtest.json'))

	def test_stop(self):
		s = self.s
		s.put('secs', 60)
		s.go()
		s.ask(**self.ACT)
		s.until(lambda: 'TERM' not in s.text('igmp.log') and os.path.exists(s.dir + '/testing'))
		s.ask(op='stop')
		s.until(lambda: s.results())
		self.assertIn('TERM leave', s.text('igmp.log'))
		self.assertEqual(s.results()[0]['active']['end'], 'stopped')
		self.assertEqual([x['res'] for x in s.results()[0]['active']['res']], ['unknown', 'unknown'], 'broken off: never ok')
		self.clean()

	def test_killed_helper(self):
		"""isp-tester-igmp killed: the channel is left for it, the filter goes"""
		s = self.s
		s.put('secs', 60)
		s.go()
		s.ask(**self.ACT)
		s.until(lambda: s.text('var/tvtest.igmp'))
		os.kill(json.loads(s.text('var/tvtest.igmp'))['pid'], signal.SIGKILL)
		s.until(lambda: ' -L ' in s.text('igmp.log'))
		self.clean()
		self.assertEqual(s.text('var/tvtest.run'), '')

	def test_restart_of_the_collector(self):
		"""the active run ends, the observation goes on with a gap"""
		s = self.s
		s.put('secs', 60)
		s.go()
		s.ask(op='obs', hours=24)
		s.ask(**self.ACT)
		s.until(lambda: s.text('var/tvtest.igmp') and s.tv().get('obs'))
		s.stop()
		s.until(lambda: 'TERM leave' in s.text('igmp.log'))
		s.start(env=self.s.env)
		s.until(lambda: (s.tv().get('obs') or {}).get('gaps') == 1)
		self.assertTrue(s.tv()['obs']['on'])
		self.assertIsNone(s.tv()['run'])
		self.clean()
		self.assertNotIn(' -L ', s.text('igmp.log'))

	def test_killed_collector(self):
		"""killed without a word: the helper ends by itself, the next run cleans up"""
		s = self.s
		s.put('secs', 60)
		s.go()
		s.ask(**self.ACT)
		s.until(lambda: s.text('var/tvtest.igmp'))
		s.proc.kill()
		s.proc.communicate()
		s.until(lambda: 'TERM leave' in s.text('igmp.log'))
		self.assertNotEqual(s.text('tables').strip(), '')
		s.start(env=self.s.env)
		s.until(lambda: ' -L ' in s.text('igmp.log'))
		self.clean()

	def test_decoder_takes_the_channel(self):
		"""at once: no leave, no filter; from now on a channel like any other"""
		s = self.s
		s.put('secs', 60)
		s.go()
		s.ask(**self.ACT)
		s.until(lambda: s.text('var/tvtest.igmp'))
		s.mdb([A, X])
		s.until(lambda: 'USR1' in s.text('igmp.log'), 10)
		s.until(lambda: s.text('tables').strip() == '', 3)
		self.assertNotIn('TERM', s.text('igmp.log'))
		self.assertNotIn(' -L ', s.text('igmp.log'))
		s.until(lambda: (s.tv().get('err') or {}).get('code') == 'decoder')
		s.ask(**self.ACT)
		s.until(lambda: (s.tv().get('err') or {}).get('code') == 'watched')

	def test_decoder_takes_the_second_channel(self):
		"""A10: the first one stays filtered until the ISP has stopped it"""
		s, y = self.s, '239.0.0.8'
		s.put('secs', 60)
		s.go()
		s.ask(op='active', tests=['a10'], grp=X, grp2=y)
		s.until(lambda: s.text('var/tvtest.igmp'))
		s.mdb([A, y])
		s.until(lambda: 'USR2' in s.text('igmp.log'), 10)
		self.assertNotIn('USR1', s.text('igmp.log'))
		s.until(lambda: (s.tv().get('err') or {}).get('code') == 'decoder')
		self.assertIn('delete element', s.text('nft.log'))
		self.assertIn('{ %s }' % y, s.text('nft.log'))
		self.assertNotEqual(s.text('tables').strip(), '')
		self.clean()

	def test_refused(self):
		s = self.s
		s.go()
		for q, code in ((dict(self.ACT, grp='224.0.0.5'), 'bad_channel'), (dict(self.ACT, grp='x; y'), 'bad_channel'), (dict(self.ACT, tests=['b1']), 'no_tests'),
				(dict(self.ACT, tests=['a10'], grp2=X), 'bad_channel'), (dict(self.ACT, own_src=True), 'no_src'), (dict(self.ACT, grp=A), 'watched')):
			s.ask(**q)
			s.until(lambda: (s.tv().get('err') or {}).get('code') == code, 6)
		self.assertEqual(s.text('igmp.log'), '')
		self.assertEqual(s.text('nft.log'), '')

	def test_quick_check(self):
		s = self.s
		s.go()
		s.ask(op='quick')
		s.until(lambda: s.results(), 40)
		r = {x['id']: x for x in s.results()[0]['quick']['res']}
		self.assertEqual(len(r), 8)
		self.assertEqual([r[k]['res'] for k in ('querier', 'general', 'uplink', 'suppress', 'quality')], ['ok', 'ok', 'ok', 'na', 'ok'], r)
		self.assertEqual(r['ports']['res'], 'problem', 'the port sent nothing')
		self.assertEqual(s.text('igmp.log') + s.text('nft.log'), '', 'nothing sent, no rule')
		self.assertFalse([f for f in os.listdir(s.dir + '/var') if f.startswith('tvtest.lan')])


if __name__ == '__main__':
	unittest.main(verbosity=2)
