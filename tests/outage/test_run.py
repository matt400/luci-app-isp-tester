#!/usr/bin/env python3
"""What changes the router for a moment (outage-run.uc, isp-tester-loop): the
state afterwards is the one before - at its end, when it is told to stop, when
its collector is gone and when it is killed itself.

    UCODE="ucode -L <modules>" python3 tests/outage/test_run.py

Needs root (or sudo -n), ip, nft with flowtables and gcc; what the kernel
cannot do is skipped. The PHY is a file with 32 registers and a program that
sends the frames back while its loopback bit is set.
"""
import json
import os
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..'))
RUN = os.path.join(ROOT, 'root/usr/share/isp-tester/outage-run.uc')
UCODE = shlex.split(os.environ.get('UCODE', 'ucode'))
NS = 'ispr%d' % (os.getpid() % 10000)

TABLE = '''table inet fw4 {
	flowtable ft { hook ingress priority filter; devices = { wan0 }; }
	chain forward {
		type filter hook forward priority filter; policy drop;
		ct state vmap { established : accept, related : accept } comment "x"
		meta l4proto { tcp, udp } flow add @ft
		iifname "lan0" accept comment "lan"
	}
}
'''


def can(cmd):
	return subprocess.run(cmd, shell=True, capture_output=True).returncode == 0


class Base(unittest.TestCase):

	def setUp(self):
		if os.geteuid() or not shutil.which('ip'):
			self.skipTest('needs root and ip')
		self.dir = tempfile.mkdtemp(prefix='ispt-run-')
		self.addCleanup(shutil.rmtree, self.dir, True)
		if not can('ip netns add %s && ip -n %s link add wan0 type veth peer name far0' % (NS, NS)):
			self.skipTest('no namespaces here')
		self.addCleanup(can, 'ip netns del ' + NS)
		can('ip -n %s link set wan0 up; ip -n %s link set far0 up; ip -n %s link set lo up' % (NS, NS, NS))
		self.env = dict(os.environ, ISP_TESTER_VARDIR=self.dir, ISP_TESTER_FW4='/bin/false', ISP_TESTER_BRIDGE='/bin/false')

	def ns(self, *a, **k):
		return subprocess.run(['ip', 'netns', 'exec', NS, *a], capture_output=True, text=True, env=self.env, **k)

	def start(self, *a):
		p = subprocess.Popen(['ip', 'netns', 'exec', NS, *UCODE, RUN, *a], env=self.env, stdout=subprocess.PIPE, text=True)
		self.addCleanup(lambda: (p.poll() is None and p.kill(), p.wait(), p.stdout.close()))
		return p


class TestOffload(Base):

	def setUp(self):
		super().setUp()
		r = self.ns('nft', '-f', '-', input=TABLE)
		if r.returncode:
			# (no flowtables in this kernel: a comment stands in for the rule)
			t = TABLE.replace('	flowtable ft { hook ingress priority filter; devices = { wan0 }; }\n', '').replace('flow add @ft', 'counter comment "x flow add @ft"')
			r = self.ns('nft', '-f', '-', input=t)
			if r.returncode:
				self.skipTest('no nft: ' + r.stderr.splitlines()[0])
		self.before = self.rules()
		self.assertIn('flow add', self.before)

	def rules(self):
		return self.ns('nft', 'list', 'table', 'inet', 'fw4').stdout

	def wait_off(self, off=True, secs=5):
		end = time.time() + secs
		while time.time() < end:
			if ('flow add' not in self.rules()) == off:
				return
			time.sleep(0.1)
		self.fail('still %s' % ('on' if off else 'off'))

	def test_off_and_on_again_in_its_place(self):
		p = self.start('offload', '2')
		self.wait_off()
		self.assertIn('established', self.rules(), 'only that rule')
		p.wait(10)
		self.assertTrue(json.loads(p.stdout.read())['ok'])
		self.assertEqual(self.rules(), self.before)
		self.assertEqual([f for f in os.listdir(self.dir)], [])

	def test_stopped(self):
		p = self.start('offload', '60')
		self.wait_off()
		open(os.path.join(self.dir, 'outage.stop'), 'w').close()
		p.wait(5)
		self.assertEqual(self.rules(), self.before)

	def test_killed(self):
		self.start('offload', '60')
		self.wait_off()
		tag = json.load(open(os.path.join(self.dir, 'outage.undo')))['tag']
		os.kill(tag, signal.SIGKILL)
		self.wait_off(False)
		self.assertEqual(self.rules(), self.before)

	def test_collector_gone(self):
		c = subprocess.Popen(['sleep', '100'])
		self.addCleanup(lambda: (c.kill(), c.wait()))
		p = self.start('offload', '60', str(c.pid))     # (a process that is no collector)
		p.wait(8)
		self.assertEqual(self.rules(), self.before)

	def test_second_one_refused(self):
		self.start('offload', '4')
		self.wait_off()
		self.assertEqual(json.loads(self.start('offload', '4').communicate()[0])['why'], 'busy')


class TestPort(Base):

	def up(self):
		return 'UP' in self.ns('ip', '-o', 'link', 'show', 'wan0').stdout.split('<')[1].split('>')[0].split(',')

	def test_down_and_up(self):
		p = self.start('port', 'wan0')
		time.sleep(1.2)
		self.assertFalse(self.up())
		p.wait(15)
		self.assertTrue(self.up())
		self.assertTrue(json.loads(p.stdout.read())['link'])

	def test_killed_while_down(self):
		self.start('port', 'wan0')
		time.sleep(1.2)
		os.kill(json.load(open(os.path.join(self.dir, 'outage.undo')))['tag'], signal.SIGKILL)
		time.sleep(2)
		self.assertTrue(self.up())


class TestLoop(Base):
	"""isp-tester-loop on a PHY made of a file"""

	def setUp(self):
		super().setUp()
		self.bin = os.path.join(self.dir, 'loop')
		subprocess.run(['gcc', '-std=gnu99', '-O1', '-g', '-fsanitize=address,undefined', '-o', self.bin, os.path.join(ROOT, 'tsmon/src/loop.c')], check=True)
		self.mii = os.path.join(self.dir, 'mii')
		self.regs(0x1140, 0x67c9, 0xde0a)
		self.env['ISPT_FAKE_MII'] = self.mii

	def regs(self, bmcr, id1, id2):
		with open(self.mii, 'wb') as f:
			f.write(struct.pack('=32H', bmcr, 0x796d, id1, id2, *[0] * 28))

	def bmcr(self):
		with open(self.mii, 'rb') as f:
			return struct.unpack('=H', f.read(2))[0]

	def mirror(self):
		"""the far end sends back what it gets, as long as the bit is set"""
		p = subprocess.Popen(['ip', 'netns', 'exec', NS, sys.executable, '-c',
			"import socket,struct\ns=socket.socket(17,3,socket.htons(3)); s.bind(('far0',0x88b5))\n"
			"while 1:\n d,a=s.recvfrom(2000)\n if a[2]!=4 and struct.unpack('=H',open('%s','rb').read(2))[0]&0x4000: s.send(d)\n" % self.mii])
		self.addCleanup(lambda: (p.kill(), p.wait()))
		time.sleep(0.5)

	def test_back(self):
		self.mirror()
		r = json.loads(self.ns(self.bin, '-i', 'wan0').stdout)
		self.assertEqual((r['res'], r['got'] >= 10), ('back', True), r)
		self.assertGreaterEqual(r['link'], 0)
		self.assertEqual(self.bmcr() & 0x4000, 0)

	def test_lost(self):
		r = json.loads(self.ns(self.bin, '-i', 'wan0').stdout)
		self.assertEqual((r['res'], r['got']), ('lost', 0))
		self.assertEqual(self.bmcr() & 0x4000, 0)

	def test_another_phy_is_not_touched(self):
		self.regs(0x1140, 0x0141, 0x0dd1)
		with open(self.mii, 'rb') as f:
			was = f.read()
		self.assertEqual(json.loads(self.ns(self.bin, '-i', 'wan0').stdout)['res'], 'unsup')
		with open(self.mii, 'rb') as f:
			self.assertEqual(f.read(), was)

	def test_only_asked(self):
		self.assertEqual(json.loads(self.ns(self.bin, '-i', 'wan0', '-c').stdout)['res'], 'ok')
		self.assertEqual(self.bmcr(), 0x1140)

	def test_killed_in_loopback(self):
		p = subprocess.Popen(['ip', 'netns', 'exec', NS, self.bin, '-i', 'wan0'], env=self.env, stdout=subprocess.DEVNULL)
		end = time.time() + 5
		while not self.bmcr() & 0x4000 and time.time() < end:
			time.sleep(0.02)
		self.assertTrue(self.bmcr() & 0x4000)
		p.kill()          # (ip netns exec has become the program itself)
		p.wait()
		time.sleep(0.6)
		self.assertEqual(self.bmcr() & 0x4000, 0)


if __name__ == '__main__':
	if os.geteuid() and subprocess.run(['sudo', '-n', 'true'], capture_output=True).returncode == 0:
		keep = ['%s=%s' % (k, os.environ[k]) for k in ('PATH', 'UCODE', 'LD_LIBRARY_PATH') if k in os.environ]
		os.execvp('sudo', ['sudo', '-n', 'env'] + keep + [sys.executable] + sys.argv)
	unittest.main(verbosity=2)
