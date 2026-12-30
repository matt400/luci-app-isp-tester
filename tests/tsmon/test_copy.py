#!/usr/bin/env python3
"""Two measuring points on one line (isp-tester-tsmon -m on the copy): what the helper
makes of two prepared streams, and what lib/proof.uc says about them.

    TSMON=/path/to/isp-tester-tsmon UCODE=ucode python3 tests/tsmon/test_copy.py
"""
import json
import os
import shlex
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..', '..'))
sys.path.insert(0, HERE)
import test_tsmon as T  # noqa: E402

UCODE = shlex.split(os.environ.get('UCODE', 'ucode'))
JUDGE = """
import { side_of, stop_of } from '%s/root/usr/share/isp-tester/lib/proof.uc';
import * as fs from 'fs';
let j = json(fs.stdin.read('all')), s = { m0: 0, bad: j.bad ?? [], both: j.both }, out = [];
for (let e in j.input.loss) if (e.k == 'L') push(out, side_of(e, j.copy, s));
if (j.stop) push(out, stop_of(j.stop.grp, j.stop.m, j.copy, s));
print(sprintf('%%J', out));
""" % ROOT


class TestCopy(unittest.TestCase):

	def judge(self, line, router, stop=None, bad=()):
		"""frames on the ISP's line as the switch copies them, and as they reach the router"""
		c, r = T.run(line, '-g', '500', '-Q', '-M'), T.run(router, '-g', '500', '-Q', '-M')
		both = any(e['k'] == 'R' for e in c['jrn'])
		p = subprocess.run(UCODE + ['-e', JUDGE], input=json.dumps({'input': r, 'copy': c, 'stop': stop, 'bad': list(bad), 'both': both}), capture_output=True, text=True, timeout=30)
		self.assertEqual(p.returncode, 0, p.stderr)
		return json.loads(p.stdout)

	@staticmethod
	def line(use_rtp, n=1200, vid=None):
		s = T.Stream(use_rtp=use_rtp)
		return [(1000 + i * 0.01, T.stream_frame(s.datagram(), vid=vid)) for i in range(n)]

	def test_the_same_loss_at_both(self):
		for rtp in (True, False):
			f = self.line(rtp)
			gone = f[:600] + f[602:]
			self.assertEqual(self.judge(gone, gone), ['before'], rtp)

	def test_whole_on_the_copy(self):
		for rtp in (True, False):
			f = self.line(rtp)
			self.assertEqual(self.judge(f, f[:600] + f[602:]), ['between'], rtp)

	def test_both_at_once(self):
		f = self.line(True)
		isp = f[:300] + f[302:]
		self.assertEqual(self.judge(isp, isp[:700] + isp[703:]), ['before', 'between'])

	def test_a_copy_that_drops_frames(self):
		f = self.line(True)
		self.assertEqual(self.judge(f, f[:600] + f[602:], bad=[[1005, 1007]]), ['unknown'])

	def test_who_let_the_channel_stop(self):
		f = self.line(False, 1000)
		tail = [(1010 + i, T.igmp_query_v2()) for i in range(1, 20)]
		stop = {'grp': T.GRP, 'm': 1009.99}
		rep = [(1004.005, T.igmp_report_v2())]
		self.assertEqual(self.judge(sorted(f + rep) + tail, f + tail, stop), ['isp'])
		# a report for another channel: both ways are copied, and for this one none went out
		other = [(1004.005, T.igmp_report_v2('239.1.1.9'))]
		self.assertEqual(self.judge(sorted(f + other) + tail, f + tail, stop), ['home'])
		self.assertEqual(self.judge(f + tail, f + tail, stop), ['unknown'])
		self.assertEqual(self.judge(self.line(False, 1900), f + tail, stop), ['between'])


if __name__ == '__main__':
	unittest.main(verbosity=2)
