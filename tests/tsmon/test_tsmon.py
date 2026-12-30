#!/usr/bin/env python3
"""Tests of isp-tester-tsmon on synthetic captures (tsmon -r FILE.pcap).

Every test builds a small pcap in a temporary directory, runs the helper in
offline mode and checks the JSON it prints. Addresses are documentation /
locally administered ones, nothing from a real network.

    TSMON=/path/to/isp-tester-tsmon python3 tests/tsmon/test_tsmon.py
"""
import array
import fcntl
import itertools
import json
import os
import socket
import struct
import time
import subprocess
import sys
import tempfile
import unittest

TSMON = os.environ.get('TSMON', '/tmp/isp-tester-tsmon')

DEC_MAC = bytes.fromhex('020000000002')     # decoder (locally administered)
ISP_MAC = bytes.fromhex('020000000001')     # ISP side
GRP = '239.1.1.1'
ISP_IP = '192.0.2.1'
DEC_IP = '192.0.2.50'


# ---------------------------------------------------------------- frames

def ip4(a):
	return bytes(int(x) for x in a.split('.'))


def mcast_mac(grp):
	g = ip4(grp)
	return bytes([0x01, 0x00, 0x5e, g[1] & 0x7f, g[2], g[3]])


def csum(b):
	if len(b) % 2:
		b += b'\0'
	s = sum(struct.unpack('!%dH' % (len(b) // 2), b))
	while s >> 16:
		s = (s & 0xffff) + (s >> 16)
	return ~s & 0xffff


def ipv4(src, dst, proto, payload, ttl=1, opts=b''):
	ihl = 5 + len(opts) // 4
	h = struct.pack('!BBHHHBBH4s4s', 0x40 | ihl, 0, ihl * 4 + len(payload), 0, 0,
		ttl, proto, 0, ip4(src), ip4(dst)) + opts
	h = h[:10] + struct.pack('!H', csum(h)) + h[12:]
	return h + payload


def eth(dst, src, payload, vid=None, et=0x0800):
	if vid is not None:
		return dst + src + struct.pack('!HHH', 0x8100, vid, et) + payload
	return dst + src + struct.pack('!H', et) + payload


def udp(sport, dport, payload):
	return struct.pack('!HHHH', sport, dport, 8 + len(payload), 0) + payload


# (no two packets of a real stream carry the same: neither do these)
serial = itertools.count()


def ts_packet(pid, cc, payload=True, tei=False, disc=False):
	afc = (3 if disc else 1) if payload else 2
	b1 = (0x80 if tei else 0) | 0x40 | (pid >> 8)
	hdr = bytes([0x47, b1, pid & 0xff, (afc << 4) | (cc & 15)])
	if disc:
		body = bytes([1, 0x80]) + b'\xff' * 182
	elif not payload:
		body = bytes([183]) + b'\0' + b'\xff' * 182
	else:
		body = struct.pack('!Q', next(serial)) + b'\xff' * 176
	return hdr + body


def rtp(seq, payload, ts=0):
	return struct.pack('!BBHII', 0x80, 33, seq & 0xffff, ts, 0x1234) + payload


def stream_frame(tsdata, grp=GRP, vid=None):
	return eth(mcast_mac(grp), ISP_MAC, ipv4(ISP_IP, grp, 17, udp(1234, 5000, tsdata)), vid)


def igmp(typ, code, grp, extra=b''):
	m = struct.pack('!BBH4s', typ, code, 0, ip4(grp)) + extra
	return m[:2] + struct.pack('!H', csum(m)) + m[4:]


RA = b'\x94\x04\x00\x00'   # router alert option


def igmp_query_v2(src=ISP_IP, maxresp=100):
	return eth(mcast_mac('224.0.0.1'), ISP_MAC, ipv4(src, '224.0.0.1', 2, igmp(0x11, maxresp, '0.0.0.0'), opts=RA))


def igmp_report_v2(grp=GRP, vid=None, mac=DEC_MAC):
	return eth(mcast_mac(grp), mac, ipv4(DEC_IP, grp, 2, igmp(0x16, 0, grp), opts=RA), vid)


def igmp_leave_v2(grp=GRP, vid=None, mac=DEC_MAC):
	return eth(mcast_mac('224.0.0.2'), mac, ipv4(DEC_IP, '224.0.0.2', 2, igmp(0x17, 0, grp), opts=RA), vid)


def write_pcap(path, frames):
	"""frames: list of (time_s, bytes)"""
	with open(path, 'wb') as f:
		f.write(struct.pack('<IHHiIII', 0xa1b2c3d4, 2, 4, 0, 0, 65535, 1))
		for t, fr in frames:
			sec = int(t)
			usec = int(round((t - sec) * 1e6))
			f.write(struct.pack('<IIII', sec, usec, len(fr), len(fr)))
			f.write(fr)


class Stream:
	"""A TS stream on one PID, 7 TS packets per datagram (1316 bytes)."""

	def __init__(self, pid=0x100, use_rtp=False):
		self.pid, self.cc, self.seq, self.use_rtp = pid, 0, 0, use_rtp

	def datagram(self, skip_ts=0, skip_rtp=0, tei_at=None):
		self.cc = (self.cc + skip_ts) & 15
		pkts = b''
		for i in range(7):
			pkts += ts_packet(self.pid, self.cc, tei=(tei_at == i))
			self.cc = (self.cc + 1) & 15
		if self.use_rtp:
			self.seq = (self.seq + skip_rtp) & 0xffff
			pkts = rtp(self.seq, pkts)
			self.seq = (self.seq + 1) & 0xffff
		return pkts


def crc32_mpeg(b):
	c = 0xffffffff
	for x in b:
		c ^= x << 24
		for _ in range(8):
			c = ((c << 1) ^ 0x04c11db7) & 0xffffffff if c & 0x80000000 else (c << 1) & 0xffffffff
	return c


def psi_section(tid, ext, body):
	"""a long-form PSI section (version 0, current) with its CRC"""
	n = 5 + len(body) + 4
	sec = bytes([tid, 0xb0 | (n >> 8), n & 0xff, ext >> 8, ext & 0xff, 0xc1, 0, 0]) + body
	return sec + struct.pack('!I', crc32_mpeg(sec))


def psi_ts(pid, sec, cc=0):
	"""one TS packet carrying a whole section (pointer field 0)"""
	pl = b'\0' + sec
	return bytes([0x47, 0x40 | (pid >> 8), pid & 0xff, 0x10 | (cc & 15)]) + pl + b'\xff' * (184 - len(pl))


def pat(pmt_pid=0x1000, prog=1):
	return psi_section(0x00, 1, struct.pack('!HH', prog, 0xe000 | pmt_pid))


def pmt(streams, prog=1, pcr=0x100):
	"""streams: list of (stream_type, pid, descriptors)"""
	body = struct.pack('!HH', 0xe000 | pcr, 0xf000)
	for st, pid, desc in streams:
		body += struct.pack('!BHH', st, 0xe000 | pid, 0xf000 | len(desc)) + desc
	return psi_section(0x02, prog, body)


def psi_stream(streams, n=20, grp=GRP):
	"""a stream with a PAT and PMT in every datagram, besides the payload PID"""
	s = Stream()
	fr = []
	for i in range(n):
		d = psi_ts(0, pat(), i) + psi_ts(0x1000, pmt(streams), i) + s.datagram()[:5 * 188]
		fr.append((1000 + i * 0.02, stream_frame(d, grp=grp)))
	return fr


# ---------------------------------------------------------------- runner

def run(frames, *args):
	with tempfile.TemporaryDirectory() as d:
		p = os.path.join(d, 'cap.pcap')
		write_pcap(p, frames)
		out = subprocess.run([TSMON, '-r', p] + list(args), capture_output=True, text=True, timeout=30)
		if out.returncode != 0:
			raise AssertionError('tsmon failed (%d): %s' % (out.returncode, out.stderr))
		return json.loads(out.stdout)


def clean_stream(n=100, dt=0.02, t0=1000.0, **kw):
	s = Stream(**kw)
	return [(t0 + i * dt, stream_frame(s.datagram())) for i in range(n)]


def one_group(j):
	assert len(j['groups']) == 1, j['groups']
	return j['groups'][0]


class TestStream(unittest.TestCase):

	def test_clean_stream_has_no_errors(self):
		g = one_group(run(clean_stream(), '-g', '200'))
		self.assertEqual(g['grp'], GRP)
		self.assertEqual(g['pkts'], 100)
		self.assertEqual(g['ts_pkts'], 700)
		for k in ('cc', 'lost', 'tei', 'sync', 'gaps', 'restarts', 'rtp_lost'):
			self.assertEqual(g[k], 0, k)
		self.assertFalse(g['rtp'])

	def test_cc_jump_counts_lost_packets(self):
		s = Stream()
		fr = []
		for i in range(50):
			fr.append((1000 + i * 0.02, stream_frame(s.datagram(skip_ts=3 if i == 20 else 0))))
		g = one_group(run(fr))
		self.assertEqual(g['cc'], 1)
		self.assertEqual(g['lost'], 3)

	def test_one_duplicate_is_not_an_error(self):
		s = Stream()
		fr = [(1000 + i * 0.02, stream_frame(s.datagram())) for i in range(10)]
		# repeat the last TS packet once: allowed by ISO 13818-1
		last = (s.cc - 1) & 15
		dup = b''.join(ts_packet(s.pid, last) for _ in range(1)) + b''.join(
			ts_packet(s.pid, (s.cc + i) & 15) for i in range(6))
		s.cc = (s.cc + 6) & 15
		fr.append((1000.3, stream_frame(dup)))
		g = one_group(run(fr))
		self.assertEqual(g['cc'], 0)
		self.assertEqual(g['lost'], 0)

	def test_discontinuity_flag_is_not_an_error(self):
		s = Stream()
		fr = [(1000 + i * 0.02, stream_frame(s.datagram())) for i in range(10)]
		jump = ts_packet(s.pid, (s.cc + 7) & 15, disc=True)
		s.cc = (s.cc + 8) & 15
		fr.append((1000.3, stream_frame(jump + b''.join(ts_packet(s.pid, (s.cc + i) & 15) for i in range(6)))))
		g = one_group(run(fr))
		self.assertEqual(g['cc'], 0)

	def test_tei_counted_once(self):
		s = Stream()
		fr = [(1000 + i * 0.02, stream_frame(s.datagram(tei_at=3 if i == 5 else None))) for i in range(20)]
		g = one_group(run(fr))
		self.assertEqual(g['tei'], 1)
		self.assertEqual(g['cc'], 0, 'a TEI packet must not count again as a CC error')

	def test_tei_then_real_loss(self):
		s = Stream()
		fr = []
		for i in range(20):
			fr.append((1000 + i * 0.02, stream_frame(s.datagram(tei_at=6 if i == 5 else None,
				skip_ts=3 if i == 6 else 0))))
		g = one_group(run(fr))
		self.assertEqual(g['tei'], 1)
		self.assertEqual(g['cc'], 1)
		self.assertEqual(g['lost'], 3, 'the TEI packet is not counted again among the lost ones')

	def test_pause_counted_as_gap(self):
		s = Stream()
		fr, t = [], 1000.0
		for i in range(40):
			t += 0.45 if i == 20 else 0.02
			fr.append((t, stream_frame(s.datagram())))
		g = one_group(run(fr, '-g', '200'))
		self.assertEqual(g['gaps'], 1)
		self.assertGreaterEqual(g['gap_max_ms'], 440)
		self.assertLessEqual(g['gap_max_ms'], 460)
		self.assertEqual(g['restarts'], 0)

	def test_long_silence_is_restart_not_loss(self):
		s = Stream()
		fr, t = [], 1000.0
		for i in range(40):
			t += 6.0 if i == 20 else 0.02
			fr.append((t, stream_frame(s.datagram(skip_ts=5 if i == 20 else 0))))
		g = one_group(run(fr, '-g', '200'))
		self.assertEqual(g['restarts'], 1)
		self.assertEqual(g['cc'], 0, 'counters start over after a zap back')
		self.assertEqual(g['gaps'], 0)

	def test_rtp_sequence_gap(self):
		s = Stream(use_rtp=True)
		fr = [(1000 + i * 0.02, stream_frame(s.datagram(skip_rtp=2 if i == 10 else 0))) for i in range(30)]
		g = one_group(run(fr))
		self.assertTrue(g['rtp'])
		self.assertEqual(g['rtp_lost'], 2)

	def counted(self, dg, *keys, dt=0.0005):
		g = one_group(run([(1000 + i * dt, stream_frame(d)) for i, d in enumerate(dg)]))
		return tuple(g[k] for k in keys)

	def test_reordered_datagrams_are_not_lost(self):
		"""two that change places, one that comes three later: nothing is lost"""
		for use_rtp in (False, True):
			for a, b in ((10, 11), (10, 13)):
				s = Stream(use_rtp=use_rtp)
				dg = [s.datagram() for _ in range(40)]
				dg.insert(b, dg.pop(a))
				with self.subTest(use_rtp=use_rtp, late_by=b - a):
					self.assertEqual(self.counted(dg, 'cc', 'lost', 'rtp_lost', 'reord', 'dup', 'ts_pkts'), (0, 0, 0, 1, 0, 280))

	def test_reordered_datagrams_beside_a_real_loss(self):
		for use_rtp in (False, True):
			s = Stream(use_rtp=use_rtp)
			dg = [s.datagram() for _ in range(60)]
			del dg[30]
			dg[10], dg[11] = dg[11], dg[10]
			with self.subTest(use_rtp=use_rtp):
				self.assertEqual(self.counted(dg, 'cc', 'lost', 'rtp_lost', 'reord'), (1, 7, 1 if use_rtp else 0, 1))

	def test_later_than_the_window_is_lost(self):
		"""by 33 datagrams, or by 0.2 s: the picture has gone on without it"""
		for n, dt in ((33, 0.0005), (3, 0.07)):
			s = Stream(use_rtp=True)
			dg = [s.datagram() for _ in range(80)]
			dg.insert(10 + n, dg.pop(10))
			with self.subTest(n=n):
				self.assertEqual(self.counted(dg, 'lost', 'rtp_lost', 'reord', dt=dt), (7, 1, 0))

	def test_the_last_datagrams_do_not_stay_behind(self):
		"""a loss just before the stream ends, and before it is left for good"""
		for use_rtp in (False, True):
			s = Stream(use_rtp=use_rtp)
			dg = [s.datagram() for _ in range(20)]
			del dg[17]
			with self.subTest(use_rtp=use_rtp):
				self.assertEqual(self.counted(dg, 'cc', 'lost', 'ts_pkts'), (1, 7, 133))

	def test_a_datagram_that_comes_twice(self):
		for use_rtp in (False, True):
			for at in (11, 13):
				s = Stream(use_rtp=use_rtp)
				dg = [s.datagram() for _ in range(40)]
				dg.insert(at, dg[10])
				with self.subTest(use_rtp=use_rtp, at=at):
					self.assertEqual(self.counted(dg, 'cc', 'lost', 'rtp_lost', 'reord', 'dup', 'ts_pkts'), (0, 0, 0, 0, 1, 280))

	def test_padding_and_tables_sent_again_are_no_repetition(self):
		s, null = Stream(), bytes([0x47, 0x1f, 0xff, 0x10]) + b'\xff' * 184
		dg = []
		for i in range(30):
			dg += [s.datagram(), null * 7, psi_ts(0, pat(), i) + null * 6]
		self.assertEqual(self.counted(dg, 'cc', 'lost', 'dup'), (0, 0, 0))

	def clocked(self, lose=0, at=61, n=140, rate=lambda i: 7, pids=(0x100,), use_rtp=False):
		"""datagrams 1 ms apart, a PCR in every 4th; lose = datagrams lost before number at"""
		s, dg, cc, sent = Stream(use_rtp=use_rtp), [], {}, 0
		for i in range(n + lose):
			d = b''
			for k in range(7):
				if i % 20 == 0 and k < 2:
					pid, body = ((0, pat()), (0x1000, pmt([(0x1b, 0x100, b''), (0x03, 0x101, b'')])))[k]
					d += psi_ts(pid, body, i // 20)
					continue
				pid = pids[(i * 7 + k) % len(pids)] if k else 0x100
				cc[pid] = (cc.get(pid, -1) + 1) & 15
				if i % 4 == 0 and k == 2 and pid == 0x100:
					base = int(i * 0.001 * 90000)
					d += bytes([0x47, 1, 0, 0x30 | cc[pid], 7, 0x10]) + struct.pack('!IBB', base >> 1, ((base & 1) << 7) | 0x7e, 0) + struct.pack('!Q', next(serial)) + b'\xff' * 168
				else:
					d += ts_packet(pid, cc[pid])
			if not at <= i < at + lose:
				dg.append((1000 + i * 0.001, stream_frame(rtp(i, d) if use_rtp else d)))
		return run(dg, '-g', '200')

	def test_a_loss_larger_than_the_counter(self):
		"""3, 5 and 16 datagrams of a stream with one PID: the counters say 5, 3 and nothing"""
		for lose, cc in ((3, 5), (5, 3)):
			j = self.clocked(lose)
			g, e = one_group(j), j['loss']
			with self.subTest(lose=lose):
				self.assertEqual((g['lost'], len(e), e[0]['k'], e[0]['n']), (cc, 1, 'L', cc), j['loss'])
				self.assertTrue(e[0]['lo'] - 2 <= lose * 7 <= e[0]['hi'] + 2 and e[0]['hi'] - e[0]['lo'] <= 14, e)
		j = self.clocked(16, at=101, n=180)
		self.assertEqual((one_group(j)['lost'], [e['k'] for e in j['loss']]), (0, ['S']), j['loss'])
		self.assertTrue(j['loss'][0]['lo'] <= 114 and j['loss'][0]['hi'] >= 98, j['loss'])
		# with numbers there is nothing to guess
		j = self.clocked(16, at=101, n=180, use_rtp=True)
		self.assertEqual((one_group(j)['rtp_lost'], j['loss'][0]['rtp'], j['loss'][0]['sn']), (16, 16, 101))

	def test_several_pids_at_once_are_one_loss(self):
		j = self.clocked(2, pids=(0x100, 0x100, 0x101))
		self.assertEqual((len(j['loss']), j['loss'][0]['pids']), (1, [0x100, 0x101]), j['loss'])

	def test_nothing_lost_no_guess(self):
		for pids in ((0x100,), (0x100, 0x101)):
			j = self.clocked(0, n=600, pids=pids)
			g = one_group(j)
			self.assertEqual((g['lost'], g['est'], g['reord'], g['dup'], j['loss']), (0, [0, 0], 0, 0, []))

	def test_the_time_of_a_loss(self):
		"""to 0.1 s, and a pause is one entry of its own"""
		s = Stream()
		fr, t = [], 1000.0
		for i in range(60):
			t += 0.45 if i == 40 else 0.01
			fr.append((t, stream_frame(s.datagram(skip_ts=3 if i == 20 else 0))))
		j = run(fr, '-g', '200')
		a, b = j['loss']
		self.assertEqual((a['k'], a['n'], b['k']), ('L', 3, 'G'))
		self.assertAlmostEqual(a['w'], 1000.20, delta=0.02)
		self.assertAlmostEqual(b['w'], 1000.40, delta=0.02)
		self.assertAlmostEqual(b['ms'], 450, delta=5)

	def test_vlan_tagged_stream(self):
		s = Stream()
		fr = [(1000 + i * 0.02, stream_frame(s.datagram(), vid=387)) for i in range(20)]
		g = one_group(run(fr))
		self.assertEqual(g['pkts'], 20)

	def test_non_ts_datagram_ignored(self):
		fr = clean_stream(20)
		fr.append((1001.0, stream_frame(b'\x00' * 400, grp='239.1.1.2')))
		j = run(fr)
		self.assertEqual(len(j['groups']), 1)
		self.assertGreaterEqual(j['other'], 1)

	def test_pmt_video_channel(self):
		g = one_group(run(psi_stream([(0x1b, 0x100, b''), (0x03, 0x101, b'')])))
		self.assertTrue(g['psi']['pmt'])
		self.assertEqual(g['av'], 'video')

	def test_pmt_audio_only_by_descriptor(self):
		g = one_group(run(psi_stream([(0x06, 0x101, b'\x6a\x01\x00')])))
		self.assertEqual(g['av'], 'audio')

	def test_pmt_data_carousel_has_no_av(self):
		g = one_group(run(psi_stream([(0x0b, 0x100, b''), (0x05, 0x101, b'')])))
		self.assertEqual(g['av'], 'none', 'a DSM-CC carousel (guide, update) carries neither video nor audio')

	def test_no_pmt_yet_is_unknown(self):
		g = one_group(run(clean_stream(20)))
		self.assertFalse(g['psi']['pmt'])
		self.assertIsNone(g['av'])

	def test_non_ts_group_listed(self):
		fr = clean_stream(20)
		fr.append((1000.2, stream_frame(b'\x00' * 400, grp='224.2.2.9')))
		j = run(fr)
		self.assertEqual([x['grp'] for x in j['nonts']], ['224.2.2.9'])
		self.assertNotIn(GRP, [x['grp'] for x in j['nonts']])

	def test_two_groups_kept_apart(self):
		a, b = Stream(), Stream()
		fr = []
		for i in range(30):
			fr.append((1000 + i * 0.02, stream_frame(a.datagram(), grp='239.1.1.1')))
			fr.append((1000 + i * 0.02 + 0.01, stream_frame(b.datagram(skip_ts=1 if i == 3 else 0), grp='239.1.1.2')))
		j = run(fr)
		by = {g['grp']: g for g in j['groups']}
		self.assertEqual(by['239.1.1.1']['cc'], 0)
		self.assertEqual(by['239.1.1.2']['cc'], 1)


class TestIgmp(unittest.TestCase):

	def test_general_query_v2(self):
		fr = clean_stream(20)
		fr.append((1000.1, igmp_query_v2()))
		j = run(fr, '-Q')
		q = j['igmp']
		self.assertEqual(q['q'], 1)
		self.assertEqual(q['gen'], 1)
		self.assertEqual(q['ver'], 2)
		self.assertEqual(q['src'], ISP_IP)
		self.assertEqual(q['max_resp'], 100)

	def test_no_queries(self):
		j = run(clean_stream(20), '-Q')
		self.assertEqual(j['igmp']['q'], 0)
		self.assertEqual(j['igmp']['gen_age'], -1.0)

	def test_member_report_and_leave(self):
		fr = clean_stream(50)
		fr.append((1000.1, igmp_report_v2()))
		fr.append((1000.5, igmp_leave_v2()))
		j = run(fr, '-M')
		self.assertEqual(len(j['members']), 1)
		m = j['members'][0]
		self.assertEqual(m['mac'], '02:00:00:00:00:02')
		self.assertEqual(m['ver'], 2)
		self.assertEqual(m['reports'], 1)
		self.assertEqual(m['leaves'], 1)
		self.assertEqual(m['leave']['grp'], GRP)

	def test_ssdp_report_is_not_a_decoder(self):
		fr = clean_stream(20)
		fr.append((1000.1, igmp_report_v2('239.255.255.250')))
		j = run(fr, '-M')
		self.assertEqual(j['members'], [], 'SSDP joins (TV, phone) must not make a decoder')


class TestAnswers(unittest.TestCase):
	"""-Q: was the ISP's general query answered by a report for each group that flowed?"""

	def stream(self, secs, t0=1000.0):
		s = Stream()
		return [(t0 + i * 0.1, stream_frame(s.datagram())) for i in range(int(secs * 10))]

	def test_answered_in_time(self):
		fr = self.stream(30)
		fr.append((1001.0, igmp_query_v2(maxresp=100)))
		fr.append((1004.5, igmp_report_v2()))
		fr.sort(key=lambda x: x[0])
		j = run(fr, '-Q')
		a = j['igmp']['ans']
		self.assertEqual((a['ok'], a['late'], a['miss']), (1, 0, 0))
		self.assertEqual(a['lat_ms'], 3500)
		g = one_group(j)
		self.assertAlmostEqual(g['rep_age'], 1029.9 - 1004.5, delta=0.2)

	def test_late_answer(self):
		fr = self.stream(30)
		fr.append((1001.0, igmp_query_v2(maxresp=10)))   # 1 s + 2 s grace
		fr.append((1006.0, igmp_report_v2()))
		fr.sort(key=lambda x: x[0])
		a = run(fr, '-Q')['igmp']['ans']
		self.assertEqual((a['ok'], a['late'], a['miss']), (0, 1, 0))

	def test_no_answer_while_the_stream_flows_is_a_miss(self):
		fr = self.stream(30)
		fr.append((1001.0, igmp_query_v2(maxresp=10)))
		fr.sort(key=lambda x: x[0])
		j = run(fr, '-Q')
		a = j['igmp']['ans']
		self.assertEqual((a['ok'], a['miss']), (0, 1))
		self.assertEqual(a['miss_grp'], GRP)
		self.assertEqual(one_group(j)['rep_age'], -1.0)

	def test_stream_stopped_before_the_answer_was_due(self):
		fr = self.stream(2)                               # ends at ~1002
		fr.append((1001.0, igmp_query_v2(maxresp=100)))
		fr.append((1030.0, igmp_query_v2(maxresp=100)))   # moves the clock on
		fr.sort(key=lambda x: x[0])
		a = run(fr, '-Q')['igmp']['ans']
		self.assertEqual((a['ok'], a['late'], a['miss']), (0, 0, 0))

	def test_leave_cancels_the_wait(self):
		fr = self.stream(30)
		fr.append((1001.0, igmp_query_v2(maxresp=10)))
		fr.append((1001.5, igmp_leave_v2()))
		fr.sort(key=lambda x: x[0])
		a = run(fr, '-Q')['igmp']['ans']
		self.assertEqual(a['miss'], 0)

	def test_another_decoders_report_coming_in(self):
		# -> report suppression: somebody else's IGMPv2 report arrives on the uplink
		other = '02:00:00:00:00:77'
		rep = eth(mcast_mac(GRP), bytes.fromhex(other.replace(':', '')), ipv4(DEC_IP, GRP, 2, igmp(0x16, 0, GRP), opts=RA))
		fr = self.stream(30) + [(1010.0, rep)]
		fr.sort(key=lambda x: x[0])
		os.environ['TSMON_PCAP_IN'] = other
		try:
			g = one_group(run(fr, '-Q'))
		finally:
			del os.environ['TSMON_PCAP_IN']
		self.assertAlmostEqual(g['frep_age'], 1029.9 - 1010.0, delta=0.2)
		self.assertEqual(g['rep_age'], -1.0)

	def test_own_report_is_not_a_foreign_one(self):
		fr = self.stream(30) + [(1010.0, igmp_report_v2())]
		fr.sort(key=lambda x: x[0])
		self.assertEqual(one_group(run(fr, '-Q'))['frep_age'], -1.0)

	def test_join_report_before_the_first_packet(self):
		# the decoder joins, then the stream starts: that report counts
		fr = [(999.0, igmp_report_v2())] + self.stream(30)
		g = one_group(run(fr, '-Q'))
		self.assertAlmostEqual(g['rep_age'], 1029.9 - 999.0, delta=0.2)

	def test_report_outlives_a_pause_of_the_stream(self):
		# a stream silent for over GROUP_IDLE is forgotten, its last report is not
		fr = self.stream(10) + [(1005.0, igmp_report_v2())] + self.stream(10, t0=1100.0)
		fr.append((1060.0, igmp_query_v2()))
		fr.sort(key=lambda x: x[0])
		g = one_group(run(fr, '-Q'))
		self.assertAlmostEqual(g['rep_age'], 1109.9 - 1005.0, delta=0.3)

	def test_no_ans_without_queries(self):
		a = run(self.stream(5), '-Q')['igmp']['ans']
		self.assertEqual((a['ok'], a['late'], a['miss'], a['other']), (0, 0, 0, 0))
		self.assertEqual(a['miss_age'], -1.0)


class TestJournal(unittest.TestCase):
	"""the IGMP journal and the join times (-Q / -M): the order of the
	messages around a freeze tells whose it was"""

	OTHER = '239.1.1.2'

	def stream(self, secs, t0=1000.0, grp=GRP):
		s = Stream()
		return [(t0 + i * 0.1, stream_frame(s.datagram(), grp)) for i in range(int(secs * 10))]

	def gsq(self, grp=GRP):
		return eth(mcast_mac(grp), ISP_MAC, ipv4(ISP_IP, grp, 2, igmp(0x11, 10, grp), opts=RA))

	def test_order_of_messages(self):
		fr = self.stream(30)
		fr += [(1002.0, igmp_query_v2()), (1003.0, igmp_report_v2()), (1020.0, self.gsq()),
			(1025.0, igmp_leave_v2())]
		fr.sort(key=lambda x: x[0])
		j = run(fr, '-Q', '-M')
		ks = [(e['k'], e['grp']) for e in j['jrn']]
		self.assertEqual(ks, [('G', ''), ('R', GRP), ('Q', GRP), ('L', GRP)])
		w = [e['w'] for e in j['jrn']]
		self.assertAlmostEqual(w[3] - w[0], 23.0, delta=0.01)
		self.assertEqual(j['jrn_seq'], 4)

	def test_leave_is_noted_tagged_and_untagged(self):
		"""an IGMPv2 leave goes to 224.0.0.2, the channel is only in the IGMP
		message: not taken for a message about 224.0.0.x"""
		for vid in (None, 20):
			fr = [(1000.0, igmp_report_v2(vid=vid)), (1001.0, igmp_leave_v2(vid=vid))]
			j = run(fr, '-Q', '-M')
			self.assertEqual([(e['k'], e['grp']) for e in j['jrn']], [('R', GRP), ('L', GRP)], vid)

	def test_a_burst_of_channel_changes_is_kept(self):
		fr = []
		for i in range(40):
			fr += [(1000 + i * 0.2, igmp_leave_v2()), (1000 + i * 0.2 + 0.05, igmp_report_v2())]
		j = run(fr, '-Q', '-M')
		self.assertEqual([e['s'] for e in j['jrn']], list(range(1, 81)))

	def test_which_decoder_and_how_long_a_query_waits(self):
		other = bytes.fromhex('020000000003')
		fr = [(1000.0, igmp_report_v2()), (1001.0, igmp_report_v2(mac=other)), (1002.0, igmp_leave_v2()),
			(1002.1, self.gsq()), (1002.5, igmp_report_v2(mac=other)), (1003.0, igmp_query_v2()), (1004.0, igmp_query_v2(maxresp=0))]
		j = run(fr, '-Q', '-M')
		self.assertEqual([(e['k'], e['h']) for e in j['jrn']],
			[('R', 1), ('R', 2), ('L', 1), ('Q', -1), ('R', 2), ('G', -1), ('G', -1)])
		self.assertEqual([e['mr'] for e in j['jrn'] if 'mr' in e], [10, 100, 100], 'IGMPv1 has none: 10 s')
		self.assertNotIn('02:00', json.dumps(j['jrn']), 'no MAC in the journal')

	def test_a_decoder_keeps_its_number(self):
		"""the place of a decoder forgotten goes to another one, its number does not"""
		fr = [(1000 + i, igmp_report_v2(mac=bytes([2, 0, 0, 0, 1, i]))) for i in range(40)]
		hs = [e['h'] for e in run(fr, '-Q', '-M')['jrn']]
		self.assertEqual(hs, list(range(1, 41)))

	def zap_back(self, leave, report, other=False, resume=None, back_from=None):
		"""a channel at 50 datagrams/s; the data stops 1 s after the leave at 1010
		and goes on with other counters just after the report"""
		mac2 = bytes.fromhex('020000000003')
		stop, resume = 1011.0, resume or 1013.35
		s, fr = Stream(), []
		if other:
			fr.append((1005.0, igmp_report_v2(mac=mac2)))
		if leave:
			fr.append((1010.0, igmp_leave_v2()))
		if report:
			fr.append((resume - 0.05, igmp_report_v2()))
		i, first = 0, True
		while i < 1000:
			t = 1000.0 + i * 0.02
			i += 1
			if stop <= t < resume:
				continue
			fr.append((t, stream_frame(s.datagram(skip_ts=5 if t >= resume and first else 0))))
			if t >= resume:
				first = False
		fr.append((1000.0, igmp_report_v2()))
		fr.sort(key=lambda x: x[0])
		g = one_group(run(fr, '-Q', '-M', '-g', '500'))
		return g['cc'], g['gaps'], g['restarts']

	def test_zapped_away_and_back_is_no_loss(self):
		self.assertEqual(self.zap_back(True, True), (0, 0, 1))
		self.assertEqual(self.zap_back(True, True, resume=1014.9), (0, 0, 1))

	def test_the_same_break_without_a_leave_is_a_loss(self):
		self.assertEqual(self.zap_back(False, False), (1, 1, 0))
		self.assertEqual(self.zap_back(False, True), (1, 1, 0), 'a report alone')
		self.assertEqual(self.zap_back(True, False), (1, 1, 0), 'a leave alone')

	def test_a_break_while_another_decoder_watches_is_a_loss(self):
		self.assertEqual(self.zap_back(True, True, other=True), (1, 1, 0))

	def test_loss_while_another_decoder_watches_on(self):
		"""one leaves and comes back, the stream never stops: 6 packets lost count"""
		for other in (True, False):
			s, fr = Stream(), [(1000.0, igmp_report_v2()), (1005.0, igmp_leave_v2()), (1007.3, igmp_report_v2())]
			if other:
				fr.append((1004.0, igmp_report_v2(mac=bytes.fromhex('020000000003'))))
			fr += [(1000.0 + i * 0.02, stream_frame(s.datagram(skip_ts=6 if i == 370 else 0))) for i in range(600)]
			fr.sort(key=lambda x: x[0])
			g = one_group(run(fr, '-Q', '-M'))
			self.assertEqual((g['cc'], g['lost'], g['restarts']), (1, 6, 0))

	def test_join_answered_late(self):
		# asked for at 999, the first datagram at 1004: 5 s
		fr = [(999.0, igmp_report_v2())] + self.stream(5, t0=1004.0)
		j = run(fr, '-Q')
		self.assertEqual(len(j['joins']), 1)
		self.assertEqual(j['joins'][0]['grp'], GRP)
		self.assertAlmostEqual(j['joins'][0]['ms'], 5000, delta=5)

	def test_join_left_again_is_not_waited_for(self):
		# zapped past at 996, left at 997, chosen again at 1003.5: 0.5 s
		fr = [(996.0, igmp_report_v2()), (997.0, igmp_leave_v2()), (1003.5, igmp_report_v2())] + self.stream(5, t0=1004.0)
		j = run(fr, '-Q')
		self.assertEqual(len(j['joins']), 1)
		self.assertAlmostEqual(j['joins'][0]['ms'], 500, delta=5)

	def test_join_time_to_the_first_pmt(self):
		# asked for at 999, data at 1000.5, its first PMT at 1000.9: the picture can start then
		fr = [(999.0, igmp_report_v2())]
		st = Stream()
		for i in range(30):
			t = 1000.5 + i * 0.02
			d = st.datagram()[:5 * 188]
			if i == 20:
				d = psi_ts(0, pat(), 0) + psi_ts(0x1000, pmt([(0x1b, 0x100, b'')]), 0) + d
			fr.append((t, stream_frame(d)))
		j = run(fr, '-Q')
		self.assertEqual(len(j['joins']), 1)
		self.assertAlmostEqual(j['joins'][0]['ms'], 1500, delta=5)
		self.assertAlmostEqual(j['joins'][0]['pmt_ms'], 1900, delta=5)

	def test_refresh_of_a_flowing_channel_is_no_join(self):
		fr = self.stream(10)
		fr.append((1005.0, igmp_report_v2()))
		fr.sort(key=lambda x: x[0])
		self.assertEqual(run(fr, '-Q')['joins'], [])

	def test_join_never_answered(self):
		fr = [(999.0, igmp_report_v2(self.OTHER))] + self.stream(20)
		j = run(fr, '-Q')
		self.assertEqual([(x['grp'], x['ms']) for x in j['joins']], [(self.OTHER, -1)])

	def test_no_journal_without_igmp(self):
		self.assertNotIn('jrn', run(self.stream(2)))


class TestVlanScan(unittest.TestCase):
	"""-S: the VLANs seen in a capture and what each one carries (example VIDs)"""

	def scan(self, frames):
		j = run(frames, '-S', '0')
		return {(v['vid'], v.get('inner')): v for v in j['vlans']}

	def test_tagged_untagged_and_kinds(self):
		bc = bytes.fromhex('ffffffffffff')
		s = Stream()
		fr = []
		for i in range(5):
			fr.append((1000 + i * 0.01, stream_frame(s.datagram(), vid=20)))
		fr.append((1000.1, eth(mcast_mac('224.0.0.1'), ISP_MAC, ipv4(ISP_IP, '224.0.0.1', 2, igmp(0x11, 100, '0.0.0.0')), vid=20)))
		dhcp = udp(67, 68, bytes(240))
		fr.append((1000.2, eth(bc, ISP_MAC, ipv4(ISP_IP, '255.255.255.255', 17, dhcp, ttl=64), vid=10)))
		fr.append((1000.3, eth(bc, ISP_MAC, bytes(28), vid=10, et=0x0806)))
		fr.append((1000.4, eth(DEC_MAC, ISP_MAC, bytes(40), et=0x86dd)))
		fr.append((1000.5, eth(DEC_MAC, ISP_MAC, bytes(20), vid=30, et=0x8864)))
		v = self.scan(fr)
		self.assertEqual(set(v), {(None, None), (10, None), (20, None), (30, None)})
		self.assertEqual(v[(20, None)]['iptv'], 5)
		self.assertEqual(v[(20, None)]['igmp'], 1)
		self.assertEqual(v[(20, None)]['frames'], 6)
		self.assertEqual(v[(10, None)]['dhcp'], 1)
		self.assertEqual(v[(10, None)]['arp'], 1)
		self.assertEqual(v[(10, None)]['bcast'], 2)
		self.assertEqual(v[(None, None)]['ipv6'], 1)
		self.assertEqual(v[(30, None)]['pppoe'], 1)

	def test_qinq_and_order(self):
		inner = struct.pack('!HH', 0x8100, 40) + struct.pack('!H', 0x0806) + bytes(28)
		fr = [(1000.0, DEC_MAC + ISP_MAC + struct.pack('!HH', 0x88a8, 50) + inner),
			(1000.1, eth(DEC_MAC, ISP_MAC, bytes(28), vid=5, et=0x0806))]
		j = run(fr, '-S', '0')
		self.assertEqual([(x['vid'], x.get('inner')) for x in j['vlans']], [(5, None), (50, 40)])
		self.assertEqual(j['vlans'][1]['arp'], 1)

	def test_link_control_is_named(self):
		fr = [(1000.0, eth(bytes.fromhex('0180c200000e'), ISP_MAC, bytes(46), et=0x88cc)),
			(1000.1, eth(bytes.fromhex('0180c2000000'), ISP_MAC, bytes.fromhex('424203') + bytes(43), et=38)),
			(1000.2, eth(bytes.fromhex('01000ccccccc'), ISP_MAC, bytes.fromhex('aaaa0300000c2000') + bytes(38), et=60)),
			(1000.3, eth(DEC_MAC, ISP_MAC, bytes(46), et=0x9000)),
			(1000.4, eth(DEC_MAC, ISP_MAC, bytes(46), et=0x1234)),
			(1000.5, eth(DEC_MAC, ISP_MAC, bytes(46), et=0x1234)),
			(1000.6, eth(DEC_MAC, ISP_MAC, b'\xe0\xe0\x03' + bytes(43), et=46))]
		v = self.scan(fr)[(None, None)]
		self.assertEqual(v['ctl'], {'stp': 1, 'lldp': 1, 'cdp': 1, 'loop': 1})
		self.assertEqual(v['types'], {'0x1234': 2, 'LLC 0xe0': 1})
		self.assertEqual(v['other'], v['frames'])

	def test_device_search_is_no_stream(self):
		ssdp = ipv4(ISP_IP, '239.255.255.250', 17, udp(1900, 1900, bytes(60)))
		v = self.scan([(1000.0, eth(mcast_mac('239.255.255.250'), ISP_MAC, ssdp, vid=20))])[(20, None)]
		self.assertEqual((v['iptv'], v['ipv4']), (0, 1))

	@unittest.skipUnless(os.geteuid() == 0 and hasattr(socket, 'AF_PACKET'), 'needs root')
	def test_no_frames_of_other_interfaces(self):
		"""live: with traffic only on another interface nothing is listed"""
		names = ['ispt%d%s' % (os.getpid() % 10000, x) for x in 'abcd']
		ip = lambda *a: subprocess.run(('ip', 'link') + a, stderr=subprocess.DEVNULL).returncode
		try:
			if ip('add', names[0], 'type', 'veth', 'peer', 'name', names[1]) or ip('add', names[2], 'type', 'veth', 'peer', 'name', names[3]):
				self.skipTest('no veth here')
		except FileNotFoundError:
			self.skipTest('no ip here')
		try:
			for n in names:
				ip('set', n, 'up')
			flood = subprocess.Popen([sys.executable, '-c',
				"import socket\ns=socket.socket(socket.AF_PACKET,socket.SOCK_RAW); s.bind(('%s',0))\n"
				"while True: s.send(bytes(12)+b'\\x12\\x34'+bytes(46))" % names[3]])
			try:
				time.sleep(0.3)
				for _ in range(4):
					j = json.loads(subprocess.run([TSMON, '-i', names[0], '-S', '1'], check=True, capture_output=True).stdout)
					self.assertEqual([v for v in j['vlans'] if v['other']], [])
			finally:
				flood.kill()
				flood.wait()
		finally:
			ip('del', names[0])
			ip('del', names[2])


@unittest.skipUnless(os.geteuid() == 0 and hasattr(socket, 'AF_PACKET'), 'needs root')
class TestSilence(unittest.TestCase):
	"""-K: single frames while the ISP's port is silent; -X: strangers at home"""

	def setUp(self):
		self.a, self.b = ('ispk%d%s' % (os.getpid() % 10000, x) for x in 'ab')
		try:
			if subprocess.run(['ip', 'link', 'add', self.a, 'type', 'veth', 'peer', 'name', self.b], stderr=subprocess.DEVNULL).returncode:
				self.skipTest('no veth here')
		except FileNotFoundError:
			self.skipTest('no ip here')
		self.addCleanup(subprocess.run, ['ip', 'link', 'del', self.a])
		for n in (self.a, self.b):
			six = '/proc/sys/net/ipv6/conf/%s/disable_ipv6' % n
			if os.path.exists(six):
				with open(six, 'w') as f:
					f.write('1')
			subprocess.run(['ip', 'link', 'set', n, 'up'], check=True)
		self.out = tempfile.mktemp()
		self.addCleanup(lambda: os.path.exists(self.out) and os.unlink(self.out))
		self.sk = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
		self.sk.bind((self.b, 0))
		self.addCleanup(self.sk.close)

	def listen(self, *args, salt='x1'):
		p = subprocess.Popen([TSMON, *args], env=dict(os.environ, TSMON_SALT=salt))
		self.addCleanup(lambda: (p.poll() is None and p.kill(), p.wait()))
		time.sleep(0.5)
		return p

	def result(self, p):
		time.sleep(0.3)
		p.terminate()
		p.wait()
		with open(self.out) as f:
			return json.load(f)

	def own_mac(self):
		with open('/sys/class/net/%s/address' % self.a) as f:
			return bytes.fromhex(f.read().strip().replace(':', ''))

	def test_single_frames_by_vlan_and_kind(self):
		p = self.listen('-i', self.a, '-K', self.out)
		bc = b'\xff' * 6
		self.sk.send(eth(bc, ISP_MAC, bytes(28), vid=10, et=0x0806))
		self.sk.send(eth(mcast_mac('224.0.0.1'), ISP_MAC, ipv4(ISP_IP, '224.0.0.1', 2, bytes(8)), vid=20))
		self.sk.send(eth(bc, ISP_MAC, ipv4(ISP_IP, '255.255.255.255', 17, udp(67, 68, bytes(240))), vid=10))
		self.sk.send(bytes.fromhex('0180c200000e') + ISP_MAC + b'\x88\xcc' + bytes(46))
		j = self.result(p)
		self.assertEqual((j['frames'], j['own'], j['busy']), (4, 0, False))
		v = {x['vid']: x for x in j['vlans']}
		self.assertEqual((v[10]['arp'], v[10]['dhcp'], v[20]['igmp'], v[None]['ctl']), (1, 1, 1, 1))
		self.assertTrue(j['times'] and abs(j['last'] - time.time()) < 5)
		self.assertNotIn('02:00', json.dumps(j))
		self.assertRegex(j['ctl'], '^[0-9a-f]{16}$')

	def test_own_frame_that_comes_back_is_no_proof(self):
		p = self.listen('-i', self.a, '-K', self.out)
		self.sk.send(eth(b'\xff' * 6, self.own_mac(), bytes(28), et=0x0806))
		j = self.result(p)
		self.assertEqual((j['frames'], j['own'], j['last']), (0, 1, None))

	def test_nothing_heard(self):
		j = self.result(self.listen('-i', self.a, '-K', self.out))
		self.assertEqual((j['frames'], j['times'], j['vlans']), (0, [], []))

	def test_same_sender_same_hash_only_with_the_same_salt(self):
		def one(mac, salt):
			p = self.listen('-i', self.a, '-K', self.out, '-k', salt=salt)
			self.sk.send(bytes.fromhex('0180c200000e') + mac + b'\x88\xcc' + bytes(46))
			self.sk.send(eth(b'\xff' * 6, mac, bytes(28), et=0x0806))
			j = self.result(p)
			self.assertEqual(j['frames'], 1, '-k: only link control frames')
			return j['ctl']
		h = one(ISP_MAC, 's1')
		self.assertEqual(one(ISP_MAC, 's1'), h)
		self.assertNotEqual(one(DEC_MAC, 's1'), h)
		self.assertNotEqual(one(ISP_MAC, 's2'), h)

	def test_traffic_is_back(self):
		"""too much to count one by one: said so, and ended"""
		p = self.listen('-i', self.a, '-K', self.out)
		# (it goes on: a busy machine may drop a part of one burst)
		end = time.time() + 10
		while p.poll() is None and time.time() < end:
			for _ in range(500):
				self.sk.send(eth(b'\xff' * 6, ISP_MAC, bytes(46), et=0x0806))
		self.assertEqual(p.wait(1), 0)
		with open(self.out) as f:
			self.assertTrue(json.load(f)['busy'])

	def test_another_dhcp_server_and_our_address(self):
		p = self.listen('-X', self.out, '-a', '192.0.2.1,192.0.2.9')
		bc = b'\xff' * 6
		arp = lambda ip, mac: eth(bc, mac, struct.pack('!HHBBH', 1, 0x0800, 6, 4, 2) + mac + ip4(ip) + bytes(6) + ip4(ip), et=0x0806)
		self.sk.send(eth(bc, ISP_MAC, ipv4('192.0.2.7', '255.255.255.255', 17, udp(67, 68, b'\x02' + bytes(240)))))
		self.sk.send(eth(bc, ISP_MAC, ipv4('0.0.0.0', '255.255.255.255', 17, udp(68, 67, b'\x01' + bytes(240)))))
		self.sk.send(arp('192.0.2.1', DEC_MAC))
		self.sk.send(arp('192.0.2.50', DEC_MAC))
		self.sk.send(arp('192.0.2.1', self.own_mac()))
		time.sleep(10)
		with open(self.out) as f:
			ports = {x['dev']: x for x in json.load(f)['ports']}
		p.terminate()
		self.assertEqual((ports[self.a]['dhcp'], ports[self.a]['arp']), (1, 1))
		self.assertNotIn(self.b, ports)


def pcr_ts(pid, cc, pcr, payload=True):
	"""a TS packet with an adaptation field carrying a PCR (27 MHz)"""
	base, ext = pcr // 300, pcr % 300
	af = bytes([7, 0x10]) + struct.pack('!I', base >> 1) + bytes([((base & 1) << 7) | 0x7e | (ext >> 8), ext & 0xff])
	afc = 0x30 if payload else 0x20
	return bytes([0x47, pid >> 8, pid & 0xff, afc | (cc & 15)]) + af + b'\xaa' * (184 - len(af))


class TestQuality(unittest.TestCase):
	"""MDI (RFC 4445) and the TR 101 290 checks"""

	def mdi_stream(self, secs, jitter_at=None):
		"""50 datagrams a second, evenly; at jitter_at a 300 ms hold then a burst"""
		s, fr, t = Stream(), [], 1000.0
		for i in range(secs * 50):
			at = 1000.0 + i * 0.02
			if jitter_at is not None and jitter_at <= at < jitter_at + 0.3:
				at = jitter_at + 0.3
			fr.append((at, stream_frame(s.datagram())))
		return fr

	def test_mdi_even_stream(self):
		g = one_group(run(self.mdi_stream(6)))
		self.assertTrue(g['df'], g)
		self.assertLessEqual(max(g['df']), 25, g['df'])
		self.assertEqual(max(g['mlr']), 0)

	def test_mdi_delivery_jitter(self):
		g = one_group(run(self.mdi_stream(6, jitter_at=1003.2)))
		self.assertGreaterEqual(max(g['df']), 250, g['df'])
		self.assertEqual(max(g['mlr']), 0, 'no loss: jitter only')

	def test_mdi_stop_of_the_stream_is_no_jitter(self):
		"""the data stops mid-second and goes on 2.5 s later (a zap away and
		back): the two cut seconds were a DF of hundreds of ms"""
		fr = [(t + (2.5 if t >= 1005.31 else 0), f) for t, f in self.mdi_stream(12)]
		g = one_group(run(fr))
		self.assertGreaterEqual(len(g['df']), 5, g['df'])
		self.assertLessEqual(max(g['df']), 25, g['df'])

	def test_mdi_hold_over_the_end_of_a_second(self):
		"""a 400 ms hold across two windows is still jitter"""
		fr = [(1005.2 if 1004.8 <= t < 1005.2 else t, f) for t, f in self.mdi_stream(9)]
		g = one_group(run(fr))
		self.assertGreaterEqual(max(g['df']), 150, g['df'])

	def test_mdi_vbr_rate_step_no_jitter(self):
		"""a variable-rate channel: 30 datagrams a second, then 80 (even
		delivery all along) - drained at the window before's rate this read
		as a DF of over 1000 ms"""
		s, fr, at = Stream(), [], 1000.0
		while at < 1008.0:
			fr.append((at, stream_frame(s.datagram())))
			at += (1 / 30) if at < 1004.0 else (1 / 80)
		g = one_group(run(fr))
		self.assertTrue(g['df'], g)
		self.assertLessEqual(max(g['df']), 40, g['df'])

	def vbr_stream(self, secs, hold=None, pcr=True):
		"""a rate that changes within each second (30 datagrams/s for 0.5 s, then
		90), delivered on time by the stream's own clock; hold = (from, s)"""
		fr, cc, cc0, cc1, at, i = [], 0, 0, 0, 1000.0, 0
		while at < 1000.0 + secs:
			d = b''
			if i % 5 == 0:
				d += psi_ts(0, pat(), cc0) + psi_ts(0x1000, pmt([(0x1b, 0x100, b'')]), cc1)
				cc0 += 1
				cc1 += 1
			if pcr:
				d += pcr_ts(0x100, cc, int(round((at - 1000.0) * 27000000)))
				cc += 1
			while len(d) < 7 * 188:
				d += ts_packet(0x100, cc)
				cc += 1
			t = at
			if hold and hold[0] <= at < hold[0] + hold[1]:
				t = hold[0] + hold[1]
			fr.append((t, stream_frame(d)))
			at += 1 / 30 if (at % 1) < 0.5 else 1 / 90
			i += 1
		return fr

	def test_mdi_rate_change_within_a_second_is_no_jitter(self):
		g = one_group(run(self.vbr_stream(8)))
		self.assertGreaterEqual(len(g['df']), 4)
		self.assertLessEqual(max(g['df']), 25, g['df'])
		# without the stream's clock it cannot be told apart
		g = one_group(run(self.vbr_stream(8, pcr=False)))
		self.assertGreaterEqual(max(g['df']), 100, g['df'])

	def test_mdi_jitter_on_a_variable_rate(self):
		"""the same channel with its packets held back for 0.3 s: still found"""
		g = one_group(run(self.vbr_stream(8, hold=(1005.4, 0.3))))
		self.assertGreaterEqual(max(g['df']), 200, g['df'])

	def test_mdi_jitter_with_pcrs_on_a_constant_rate(self):
		fr = [(1003.5 if 1003.2 <= t < 1003.5 else t, f) for t, f in self.psi_pcr_stream(6)]
		g = one_group(run(fr))
		self.assertGreaterEqual(max(g['df']), 250, g['df'])

	def test_mdi_pause_between_two_windows(self):
		"""300 ms without data, not caught up after it, wherever it falls"""
		for at in (1005.5, 1005.8, 1005.9, 1006.0, 1006.2):
			g = one_group(run([(t + (0.3 if t >= at else 0), f) for t, f in self.psi_pcr_stream(9)]))
			self.assertGreaterEqual(max(g['df']), 250, (at, g['df']))

	def test_mdi_new_time_base_is_no_jitter(self):
		g = one_group(run(self.psi_pcr_stream(8, pcr_jump=1004.5)))
		self.assertLessEqual(max(g['df']), 25, g['df'])

	def test_mdi_loss_rate(self):
		s, fr = Stream(), []
		for i in range(300):
			fr.append((1000.0 + i * 0.02, stream_frame(s.datagram(skip_ts=2 if i % 50 == 25 else 0))))
		g = one_group(run(fr))
		self.assertGreaterEqual(max(g['mlr']), 2, g['mlr'])

	def test_mdi_new_stream_not_judged(self):
		g = one_group(run(self.mdi_stream(2)))
		self.assertLessEqual(len(g['df']), 1, 'the first windows of a new stream are skipped')

	def psi_pcr_stream(self, secs, pat_from=None, pat_to=None, pcr_every=0.04, pcr_jump=None):
		"""a channel: PAT + PMT (PCR on PID 0x100) every 0.1 s, PCR every pcr_every s"""
		fr, cc, cc0, cc1, n = [], 0, 0, 0, 0
		next_pcr = 1000.0
		for i in range(int(secs / 0.02)):
			t = 1000.0 + i * 0.02
			d = b''
			if i % 5 == 0:
				if not (pat_from is not None and pat_from <= t < pat_to):
					d += psi_ts(0, pat(), cc0)
					cc0 += 1
				d += psi_ts(0x1000, pmt([(0x1b, 0x100, b'')]), cc1)
				cc1 += 1
			if t >= next_pcr - 1e-9:
				pcr = int(round((t - 1000.0) * 27000000))
				if pcr_jump and t >= pcr_jump:
					pcr += 27000000 // 5
				d += pcr_ts(0x100, cc, pcr)
				cc += 1
				next_pcr += pcr_every
			while len(d) < 7 * 188:
				d += ts_packet(0x100, cc)
				cc += 1
			fr.append((t, stream_frame(d)))
		return fr

	def test_tr290_clean(self):
		tr = one_group(run(self.psi_pcr_stream(4)))['tr']
		self.assertEqual((tr['pat'], tr['pmt'], tr['pcr_gap']), (0, 0, 0), tr)
		self.assertGreater(tr['pcr_n'], 50)

	def test_tr290_pat_missing(self):
		tr = one_group(run(self.psi_pcr_stream(4, pat_from=1001.0, pat_to=1002.0)))['tr']
		self.assertEqual((tr['pat'], tr['pmt']), (1, 0), tr)

	def test_tr290_pcr_gap(self):
		tr = one_group(run(self.psi_pcr_stream(4, pcr_every=0.2)))['tr']
		self.assertGreater(tr['pcr_gap'], 5, tr)

	def test_tr290_lost_packets_are_no_pcr_gap(self):
		"""300 ms of the stream lost on the way: a loss, not a PCR the source left out"""
		fr = [(t, f) for t, f in self.psi_pcr_stream(4) if not 1002.0 <= t < 1002.3]
		g = one_group(run(fr))
		self.assertGreater(g['lost'], 0)
		self.assertEqual(g['tr']['pcr_gap'], 0, g['tr'])

	def rate_stream(self, secs, cbr=True, nulls=True, pcr_off=None, seed=7, spread=60):
		"""a channel, 7 TS packets per datagram.
		cbr: 2700 packets/s (~4 Mbit/s), a PCR every 100 packets, PCR =
		packet index x 10000 ticks exactly, a null packet (PID 0x1FFF) every
		10th. Else ~10000 packets/s with the null packets cut out (as an IPTV
		operator sends it): a PCR every 40 ms of stream time and 400 +-
		spread packets between two (spread 2 = 0.5 %: within the old check's
		"constant rate", yet each PCR ~100 us off the bytes).
		pcr_off(k) = ticks added to the k-th PCR"""
		import random
		rnd = random.Random(seed)
		pkts, cc, ccp, ccm, k = [], 0, 0, 0, 0
		next_pcr, t_stream = 0, 0.0
		rate = 2700 if cbr else 10000
		total = int(secs * rate)
		while len(pkts) < total:
			i = len(pkts)
			if i % 250 == 0:
				pkts.append(psi_ts(0, pat(), ccp)); ccp += 1
				pkts.append(psi_ts(0x1000, pmt([(0x1b, 0x100, b'')]), ccm)); ccm += 1
				continue
			if i >= next_pcr:
				pcr = i * 10000 if cbr else int(t_stream * 27000000)
				pcr += pcr_off(k) if pcr_off else 0
				pkts.append(pcr_ts(0x100, cc, pcr)); cc += 1; k += 1
				if cbr:
					next_pcr = i + 100
				else:
					n = rnd.randint(400 - spread, 400 + spread)
					next_pcr = i + n
					t_stream += 0.04
				continue
			if cbr and nulls and i % 10 == 0:
				pkts.append(ts_packet(0x1fff, 0))
			else:
				pkts.append(ts_packet(0x100, cc)); cc += 1
		fr = []
		for j in range(0, len(pkts) - 6, 7):
			fr.append((1000.0 + j / rate, stream_frame(b''.join(pkts[j:j + 7]))))
		return fr

	def test_pcr_accuracy_cbr_clean(self):
		tr = one_group(run(self.rate_stream(6)))['tr']
		self.assertEqual(tr['pcr_mode'], 'cbr', tr)
		self.assertEqual(tr['pcr_ac'], 0, tr)
		self.assertEqual(tr['pcr_gap'], 0, tr)

	def test_pcr_after_lost_packets_keeps_the_rate_constant(self):
		"""a datagram lost right before one that starts with a PCR, while the
		rate is being learned again after another loss"""
		fr = self.rate_stream(5.8)

		def starts_with_pcr(f):
			p = f[-7 * 188:]
			return p[3] & 0x20 and p[4] and p[5] & 0x10

		first = next(i for i, (t, f) in enumerate(fr) if t > 1004.0)
		pc = next(i for i, (t, f) in enumerate(fr) if t > 1004.8 and starts_with_pcr(f))
		tr = one_group(run([x for i, x in enumerate(fr) if i not in (first, pc - 1)]))['tr']
		self.assertEqual(tr['pcr_mode'], 'cbr', tr)
		self.assertEqual(tr['pcr_ac'], 0, tr)

	def test_pcr_accuracy_cbr_shifted_pcr_found(self):
		"""every 5th PCR 2 us (54 ticks) off: a real accuracy error"""
		tr = one_group(run(self.rate_stream(6, pcr_off=lambda k: 54 if k % 5 == 4 else 0)))['tr']
		self.assertEqual(tr['pcr_mode'], 'cbr', tr)
		self.assertGreater(tr['pcr_ac'], 10, tr)

	def test_pcr_accuracy_vbr_not_applicable(self):
		"""a variable-rate stream without null packets (as IPTV operators
		send it): ~25 PCRs/s were all 'inaccurate' before - not applicable"""
		for spread in (2, 60):
			tr = one_group(run(self.rate_stream(8, cbr=False, spread=spread)))['tr']
			self.assertEqual(tr['pcr_mode'], 'vbr', (spread, tr))
			self.assertEqual(tr['pcr_ac'], 0, (spread, tr))
			self.assertGreater(tr['pcr_n'], 150, tr)

	def test_pcr_accuracy_steady_without_nulls_not_judged(self):
		"""a steady rate but no null packets: no constant-rate TS, not judged"""
		tr = one_group(run(self.rate_stream(6, nulls=False, pcr_off=lambda k: 54 if k % 5 == 4 else 0)))['tr']
		self.assertEqual(tr['pcr_mode'], 'vbr', tr)
		self.assertEqual(tr['pcr_ac'], 0, tr)

	def test_pcr_accuracy_short_stream_unknown(self):
		"""under 2 s of stream time: not known yet, nothing counted"""
		tr = one_group(run(self.rate_stream(1.2)))['tr']
		self.assertIsNone(tr['pcr_mode'], tr)
		self.assertEqual(tr['pcr_ac'], 0, tr)

	def test_tr290_whole_stream_pause_is_no_pat_error(self):
		fr = self.psi_pcr_stream(2) + [(t + 1.0, f) for t, f in self.psi_pcr_stream(2)[0:0]]
		fr2 = [(t + 2.8, f) for t, f in self.psi_pcr_stream(2)]
		tr = one_group(run(fr + fr2))['tr']
		self.assertEqual((tr['pat'], tr['pmt']), (0, 0), tr)


class TestCapture(unittest.TestCase):
	"""-P: the headers around a loss, and -W: the same with other addresses"""

	def capture(self, frames, *args, read=lambda d, l: (d, l)):
		with tempfile.TemporaryDirectory() as d:
			write_pcap(d + '/in.pcap', frames)
			subprocess.run([TSMON, '-r', d + '/in.pcap', '-P', d + '/cap', *args], check=True, capture_output=True, timeout=60)
			ids = sorted(int(f[:-5]) for f in os.listdir(d + '/cap') if f.endswith('.pcap'))
			self.assertEqual(sorted(os.listdir(d + '/cap')), sorted('%d.%s' % (i, e) for i in ids for e in ('pcap', 'json')))
			return read(d, ids)

	@staticmethod
	def again(path, *args):
		return json.loads(subprocess.run([TSMON, '-r', path, *args], check=True, capture_output=True, text=True).stdout)

	@staticmethod
	def load(path):
		with open(path, 'rb') as f:
			return f.read()

	def lossy(self, use_rtp=True, secs=40, at=20, vid=10, dt=0.01, lose=2):
		s, fr = Stream(use_rtp=use_rtp), [(1000.2, igmp_report_v2(vid=vid))]
		for i in range(int(secs / dt)):
			d = s.datagram()
			if not at <= i * dt < at + lose * dt:
				fr.append((1000 + i * dt, stream_frame(d, vid=vid)))
			if i % 500 == 250:
				fr.append((1000 + i * dt + 0.001, igmp_report_v2(vid=vid)))
		return fr

	def test_ten_seconds_before_and_after(self):
		def read(d, ids):
			self.assertEqual(len(ids), 1)
			with open('%s/cap/%d.json' % (d, ids[0])) as f:
				m = json.load(f)
			raw = self.load('%s/cap/%d.pcap' % (d, ids[0]))
			self.assertEqual((m['why'], m['grp'], m['drops'], m['cut']), ('L', GRP, 0, 0))
			self.assertTrue(9.5 <= m['before'] <= 10.1 and 9.9 <= m['after'] <= 10.2, m)
			self.assertEqual(m['bytes'], len(raw))
			# about 100 bytes of 1358, and nothing of the picture
			self.assertLess(len(raw) / m['n'], 130)
			self.assertNotIn(b'\xff' * 8, raw)
			g = one_group(self.again('%s/cap/%d.pcap' % (d, ids[0]), '-M'))
			self.assertEqual((g['rtp_lost'], g['cc'], g['reordered'] if 'reordered' in g else 0), (2, 1, 0))
			return True
		self.assertTrue(self.capture(self.lossy(), read=read))

	def test_the_same_loss_without_rtp(self):
		def read(d, ids):
			return one_group(self.again('%s/cap/%d.pcap' % (d, ids[0])))
		g = self.capture(self.lossy(use_rtp=False, lose=1), read=read)
		self.assertEqual((g['cc'], g['lost'], g['duplicates'] if 'duplicates' in g else 0), (1, 7, 0))

	def test_no_real_address_goes_out(self):
		"""(the tests use 192.0.2.x and 02:00:... as -W does: other ones here)"""
		dec, isp, dmac, imac = '203.0.113.50', '203.0.113.1', bytes.fromhex('0a1122334466'), bytes.fromhex('0a1122334455')
		frames = self.lossy() + [(1041, eth(mcast_mac('224.0.0.22'), DEC_MAC, ipv4(DEC_IP, '224.0.0.22', 2, igmp(0x22, 0, '0.0.0.1', b'\x05\x00\x00\x01' + ip4(GRP) + ip4('198.51.100.9')), opts=RA), 10))]
		for was, new in ((ip4(DEC_IP), ip4(dec)), (ip4(ISP_IP), ip4(isp)), (DEC_MAC, dmac), (ISP_MAC, imac)):
			frames = [(t, f.replace(was, new)) for t, f in frames]

		def read(d, ids):
			for args, group in (((), True), (('-G',), False)):
				subprocess.run([TSMON, '-r', d + '/in.pcap', '-W', d + '/out', *args], check=True, capture_output=True)
				raw = self.load(d + '/out')
				for what in (dmac, imac, ip4(dec), ip4(isp), ip4('198.51.100.9'), struct.pack('!HH', 0x8100, 10)):
					self.assertNotIn(what, raw)
				self.assertEqual((ip4(GRP) in raw, mcast_mac(GRP) in raw), (group, group))
				self.assertEqual(one_group(self.again(d + '/out'))['rtp_lost'], 2)
				# every checksum fits what it covers now
				o = 24
				while o < len(raw):
					n = struct.unpack_from('<I', raw, o + 8)[0]
					f = raw[o + 16:o + 16 + n]
					o += 16 + n
					ihl = (f[18] & 15) * 4
					self.assertEqual(csum(f[18:18 + ihl]), 0)
					if f[27] == 2:
						self.assertEqual(csum(f[18 + ihl:]), 0)
			return True
		self.assertTrue(self.capture(frames, read=read))

	def test_nor_one_in_an_odd_place(self):
		"""IP options, a record's extra data, a record cut in the middle, IGMP nobody knows"""
		ip, rr = ip4('203.0.113.77'), b'\x07\x07\x08' + ip4('203.0.113.77') + b'\0'
		q = lambda typ, extra, opts=RA: (1001, eth(mcast_mac('224.0.0.22'), DEC_MAC, ipv4(DEC_IP, '224.0.0.22', 2, igmp(typ, 0, '0.0.0.1', extra), opts=opts), 10))
		rec = lambda aux=0, ns=0: bytes([4, aux, 0, ns]) + ip4('239.77.77.77')
		fr = self.lossy() + [q(0x16, b'', rr), q(0x22, rec(aux=1) + ip), q(0x13, ip * 3), q(0x22, rec()[:7]), q(0x22, rec(ns=2) + ip + ip[:3]), q(0x11, b'\0\0\0\5' + ip + ip[:2])]

		def read(d, ids):
			subprocess.run([TSMON, '-r', d + '/in.pcap', '-W', d + '/out', '-G'], check=True, capture_output=True)
			raw = self.load(d + '/out')
			for what in (ip, ip[:3], ip4('239.77.77.77')[:3]):
				self.assertNotIn(what, raw)
			return True
		self.assertTrue(self.capture(sorted(fr, key=lambda x: x[0]), read=read))

	def test_a_channel_that_stops(self):
		s = Stream()
		fr = [(1000 + i * 0.01, stream_frame(s.datagram())) for i in range(1500)]
		quiet = [(1000 + 15 + i, igmp_query_v2()) for i in range(1, 20)]
		why = lambda d, ids: [json.loads(self.load('%s/cap/%d.json' % (d, i)))['why'] for i in ids]
		self.assertEqual(self.capture(fr + quiet, '-Q', '-M', read=why), ['E'])
		# left by its decoder: nothing to keep
		self.assertEqual(self.capture(fr[:-1] + [(1014.985, igmp_leave_v2())] + quiet, '-Q', '-M', read=why), [])

	def test_five_files_the_newest(self):
		fr, s = [], Stream(use_rtp=True)
		for i in range(8 * 90 * 5):
			d = s.datagram()
			if i % (90 * 5) != 200:
				fr.append((1000 + i * 0.2, stream_frame(d)))
		ids = self.capture(fr, read=lambda d, ids: ids)
		self.assertEqual(len(ids), 5)
		self.assertGreater(ids[0], 1000 + 3 * 90)

	def test_more_than_the_room_there_is(self):
		"""40 000 datagrams a second for a while: less than 10 s fit, and it says so"""
		s = Stream(use_rtp=True)
		one = [stream_frame(s.datagram(), vid=10) for _ in range(300)]
		fr = [(1000 + i / 20000, one[i % 300]) for i in range(60000)]
		tail = Stream(use_rtp=True)
		tail.seq, tail.cc = 0, 0
		for i in range(100):
			d = tail.datagram()
			if i not in (50, 51):
				fr.append((1003 + i * 0.001, stream_frame(d, grp='239.1.1.2', vid=10)))

		def read(d, ids):
			sizes = [os.path.getsize('%s/cap/%d.pcap' % (d, i)) for i in ids]
			self.assertTrue(ids and sum(sizes) <= 8 << 20 and max(sizes) <= 4 << 20, sizes)
			return True
		self.assertTrue(self.capture(fr, read=read))


class TestLive(unittest.TestCase):
	"""the live capture (recvmmsg batches) on the loopback, where a packet socket is allowed"""

	def test_20_mbit_counted_whole(self):
		with tempfile.TemporaryDirectory() as d:
			st = os.path.join(d, 'st.json')
			p = subprocess.Popen([TSMON, '-i', 'lo', '-o', st], stderr=subprocess.PIPE)
			time.sleep(0.8)
			if p.poll() is not None:
				err = p.stderr.read().decode(errors='replace')
				p.stderr.close()
				self.skipTest('no packet socket here: ' + err)
			try:
				s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
				s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton('127.0.0.1'))
				st_ = Stream()
				n, t0 = 0, time.time()
				while time.time() - t0 < 3:          # 20 Mbit/s: ~1900 datagrams a second
					s.sendto(st_.datagram(), ('239.1.1.1', 5000))
					n += 1
					lag = n / 1900.0 - (time.time() - t0)
					if lag > 0:
						time.sleep(lag)
				time.sleep(1.5)
				with open(st) as f:
					j = json.load(f)
			finally:
				p.terminate()
				p.wait(5)
				p.stderr.close()
				s.close()
		g = [x for x in j['groups'] if x['grp'] == '239.1.1.1']
		if not g:
			self.skipTest('the loopback does not carry multicast here')
		self.assertEqual(g[0]['pkts'], n)
		self.assertEqual((g[0]['cc'], g[0]['lost'], j['drops']), (0, 0, 0))


class TestLiveIgmp(unittest.TestCase):
	"""what the router sends out of the port (the way a leave from home goes
	towards the ISP) through the kernel's filter, on a tap device"""

	def live(self, args, vid):
		dev = 'ispl%d' % (os.getpid() % 100000)
		try:
			fd = os.open('/dev/net/tun', os.O_RDWR)
			fcntl.ioctl(fd, 0x400454ca, struct.pack('16sH22x', dev.encode(), 0x1002))   # TUNSETIFF, tap
		except OSError as e:
			self.skipTest('no tap device here: %s' % e)
		try:
			with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
				fcntl.ioctl(s, 0x8914, struct.pack('16sH22x', dev.encode(), 1))
			with tempfile.TemporaryDirectory() as d:
				st = os.path.join(d, 'st.json')
				p = subprocess.Popen([TSMON, '-i', dev, '-d', 'in', '-o', st, '-Q', '-M'] + args, stderr=subprocess.DEVNULL)
				try:
					time.sleep(0.5)
					if p.poll() is not None:
						self.skipTest('no packet socket here')
					with socket.socket(socket.AF_PACKET, socket.SOCK_RAW) as s:
						s.bind((dev, 0))
						for f in (igmp_report_v2(vid=vid), igmp_leave_v2(vid=vid)):
							s.send(f + b'\0' * max(0, 60 - len(f)))
					os.write(fd, eth(mcast_mac(GRP), ISP_MAC, ipv4(ISP_IP, GRP, 2, igmp(0x11, 10, GRP), opts=RA), vid))
					time.sleep(1.6)
					with open(st) as f:
						return [(e['k'], e['grp']) for e in json.load(f)['jrn']]
				finally:
					p.kill()
					p.wait()
		finally:
			os.close(fd)

	def test_leave_going_out(self):
		want = [('R', GRP), ('L', GRP), ('Q', GRP)]
		self.assertEqual(self.live([], None), want, 'no tag')
		self.assertEqual(self.live(['-v', '20'], 20), want, 'tagged')
		self.assertEqual(self.live(['-v', '20', '-u'], None), want, "the port's own VLAN, no tag")
		self.assertEqual(self.live(['-v', '20'], 10), [], 'another VLAN')


def igmp_v3(*recs):
	"""an IGMPv3 report: records (type, group, number of sources)"""
	b = b''.join(struct.pack('!BBH', t, 0, n) + ip4(g) + ip4('198.51.100.1') * n for t, g, n in recs)
	m = struct.pack('!BBHHH', 0x22, 0, 0, 0, len(recs)) + b
	m = m[:2] + struct.pack('!H', csum(m)) + m[4:]
	return eth(mcast_mac('224.0.0.22'), DEC_MAC, ipv4(DEC_IP, '224.0.0.22', 2, m, opts=RA))


class TestReview24(unittest.TestCase):

	def test_ssm_leave(self):
		"""a source-specific host leaves with BLOCK_OLD_SOURCES (RFC 3376)"""
		fr = clean_stream(50)
		fr.append((1000.1, igmp_v3((5, GRP, 1))))
		fr.append((1000.5, igmp_v3((6, GRP, 1))))
		j = run(fr, '-M')
		m = j['members'][0]
		self.assertEqual((m['reports'], m['leaves']), (1, 1), m)
		self.assertEqual(m['leave']['grp'], GRP)

	def test_ssm_change_of_source_is_no_leave(self):
		fr = clean_stream(50)
		fr.append((1000.1, igmp_v3((5, GRP, 1))))
		fr.append((1000.5, igmp_v3((6, GRP, 1), (5, GRP, 1))))
		self.assertEqual(run(fr, '-M')['members'][0]['leaves'], 0)

	def test_ssm_leave_in_the_journal(self):
		fr = clean_stream(50)
		fr.append((1000.1, igmp_v3((5, GRP, 1))))
		fr.append((1000.5, igmp_v3((6, GRP, 1))))
		out = json.dumps(run(fr, '-Q'))
		self.assertIn('"L"', out)

	def test_ts_after_an_fec_datagram(self):
		"""the first datagram of the group is no TS: a channel all the same"""
		fr = [(999.9, stream_frame(b'\x80' * 200))] + clean_stream(50)
		j = run(fr)
		self.assertEqual([x['grp'] for x in j['nonts']], [])
		self.assertEqual([x['grp'] for x in j['groups']], [GRP])

	def test_pmt_moved_is_not_missing(self):
		"""the PMT on another PID: the old one's silence is no error"""
		fr, cc = [], [0, 0, 0]
		t = 1000.0
		for i in range(150):
			pid = 0x1000 if i < 50 else 0        # later: a PAT without a programme
			pkts = [psi_ts(0, pat(pid) if pid else psi_section(0, 1, b''), cc[0] & 15)]
			cc[0] += 1
			if pid:
				pkts.append(psi_ts(pid, pmt([(0x1b, 0x100, b'')]), cc[1] & 15))
				cc[1] += 1
			while len(pkts) < 7:
				pkts.append(ts_packet(0x100, cc[2] & 15))
				cc[2] += 1
			fr.append((t, stream_frame(b''.join(pkts))))
			t += 0.02
		g = run(fr)['groups'][0]
		self.assertEqual(g['tr']['pmt'], 0, g['tr'])

	def test_euro_in_a_channel_name(self):
		"""0xA4 of the default DVB table is the euro sign (EN 300 468 annex A)"""
		name = b'TV \xa4'
		desc = bytes([0x48, 3 + len(name), 1, 0, len(name)]) + name
		sdt = psi_section(0x42, 1, struct.pack('!HB', 1, 0xff) + struct.pack('!HBH', 1, 0xfc, 0x8000 | len(desc)) + desc)
		s, fr = Stream(), []
		for i in range(20):
			d = psi_ts(0, pat(), i) + psi_ts(0x1000, pmt([(0x1b, 0x100, b'')]), i) + psi_ts(0x11, sdt, i) + s.datagram()[:4 * 188]
			fr.append((1000 + i * 0.02, stream_frame(d)))
		self.assertEqual(run(fr)['groups'][0]['svc']['name'], 'TV €')


class TestReview25(unittest.TestCase):

	def test_fec_packet_that_begins_like_ts(self):
		"""the stream's error correction in the same group on another port:
		every 256th datagram's data begins with 0x47"""
		s, fr = Stream(use_rtp=True), []
		for i in range(60):
			fr.append((1000 + i * 0.02, stream_frame(s.datagram())))
			if i % 10 == 5:
				fr.append((1000.001 + i * 0.02, eth(mcast_mac(GRP), ISP_MAC, ipv4(ISP_IP, GRP, 17,
					udp(1234, 5002, rtp(7000 + i, b'\x47' + b'\x11' * 1315))))))
		g = one_group(run(fr))
		self.assertEqual((g['cc'], g['lost']), (0, 0), g)

	def test_damaged_packet_does_not_hide_a_later_loss(self):
		"""a damaged packet without payload leaves no counter step: it was
		subtracted from a loss minutes later"""
		s, fr = Stream(), []
		for i in range(300):
			fr.append((1000 + i * 0.02, stream_frame(s.datagram(skip_ts=2 if i == 250 else 0))))
			if i == 5:
				fr.append((1000.101, stream_frame(ts_packet(0x1fff, 0, payload=False, tei=True))))
		g = one_group(run(fr))
		self.assertEqual((g['tei'], g['lost']), (1, 2), g)

	def test_another_programme_after_a_restart(self):
		"""the group comes back with its PMT on another PID: read again"""
		fr, cc = [], {}
		def pkt(pid, sec):
			cc[pid] = cc.get(pid, -1) + 1
			return psi_ts(pid, sec, cc[pid] & 15)
		t, s = 1000.0, Stream()
		desc = bytes([0x48, 5, 1, 0, 2]) + b'TV'
		sdt = psi_section(0x42, 1, struct.pack('!HB', 1, 0xff) + struct.pack('!HBH', 1, 0xfc, 0x8000 | len(desc)) + desc)
		for part, pid in ((0, 0x1000), (1, 0x1100)):
			for i in range(200):
				d = pkt(0, pat(pid)) + pkt(pid, pmt([(0x1b, 0x100, b'')])) + pkt(0x11, sdt) + s.datagram()[:4 * 188]
				fr.append((t, stream_frame(d)))
				t += 0.02
			t += 30
		g = one_group(run(fr))
		self.assertEqual(g['tr']['pmt'], 0, g['tr'])


class TestReview28(unittest.TestCase):

	def test_data_group_that_begins_like_ts(self):
		"""raw data (no TS, no RTP): every 256th datagram begins with 0x47,
		and the group stayed listed as a stream instead of as data"""
		fr = [(1000 + i * 0.0125, stream_frame(bytes([i & 0xff]) + b'\x11' * 1315, grp='224.2.2.9')) for i in range(1000)]
		j = run(fr)
		self.assertEqual(j['groups'], [])
		self.assertEqual([x['grp'] for x in j['nonts']], ['224.2.2.9'])

	def test_new_rtp_sequence_is_no_pcr_gap(self):
		"""the sender restarts (new sequence and PCR base): the PCRs of the
		two runs have nothing to do with each other"""
		fr, cc, i = [], 0, 0
		for run_, base in ((0, 0), (1, 60)):
			for k in range(150):
				t = 1000 + i * 0.02
				d = psi_ts(0, pat(), i) + psi_ts(0x1000, pmt([(0x1b, 0x100, b'')]), i)
				d += pcr_ts(0x100, cc, int(round((k * 0.02 + base) * 27000000)))
				for n in range(1, 5):
					d += ts_packet(0x100, cc + n)
				cc += 5
				fr.append((t, stream_frame(rtp(100 + k + run_ * 20000, d))))
				i += 1
		g = one_group(run(fr))
		self.assertEqual(g['restarts'], 1)
		self.assertEqual((g['lost'], g['tr']['pcr_gap']), (0, 0), g)

	def test_outage_before_a_pcr_only_packet_is_no_pcr_gap(self):
		"""PCRs on a PID of their own (no payload, no counter): the first
		packet after an outage is one of them"""
		s, fr = Stream(pid=0x101), []
		for i in range(200):
			t = 1000 + i * 0.02
			d = pcr_ts(0x1ff, 0, int(round(i * 0.02 * 27000000)), payload=False)
			d += psi_ts(0, pat(), i) + psi_ts(0x1000, pmt([(0x1b, 0x101, b'')], pcr=0x1ff), i) + s.datagram()[:4 * 188]
			s.cc = (s.cc - 3) & 15
			if not 1002.0 <= t < 1002.3:
				fr.append((t, stream_frame(d)))
		g = one_group(run(fr))
		self.assertGreater(g['lost'], 0)
		self.assertEqual(g['tr']['pcr_gap'], 0, g['tr'])

	def sdt_name(self, services, prog):
		"""the name read from a stream whose SDT lists services = [(sid, name)]"""
		body = struct.pack('!HB', 1, 0xff)
		for sid, name in services:
			desc = bytes([0x48, 3 + len(name), 1, 0, len(name)]) + name
			body += struct.pack('!HBH', sid, 0xfc, 0x8000 | len(desc)) + desc
		sec = b'\0' + psi_section(0x42, 1, body)
		s, fr, cc = Stream(), [], 0
		for i in range(20):
			d = psi_ts(0, pat(prog=prog), i) + psi_ts(0x1000, pmt([(0x1b, 0x100, b'')]), i)
			for o in range(0, len(sec), 184):
				d += bytes([0x47, 0 if o else 0x40, 0x11, 0x10 | (cc & 15)]) + sec[o:o + 184].ljust(184, b'\xff')
				cc += 1
			fr.append((1000 + i * 0.02, stream_frame(d)))
		return (run(fr)['groups'][0]['svc'] or {}).get('name')

	def test_name_among_more_services_than_the_table_holds(self):
		"""the SDT of a whole transponder (20 services) kept on one channel"""
		self.assertEqual(self.sdt_name([(100 + n, b'TV %d' % n) for n in range(20)], 119), 'TV 19')

	def test_renamed_channel_in_the_second_sdt_section(self):
		"""the tables are read again (here after a pause): done with the
		first section of the SDT, the old name of the second one stayed"""
		def sdt(sid, name):
			desc = bytes([0x48, 3 + len(name), 1, 0, len(name)]) + name
			return psi_section(0x42, 1, struct.pack('!HB', 1, 0xff) + struct.pack('!HBH', sid, 0xfc, 0x8000 | len(desc)) + desc)

		s, fr = Stream(), []
		for i in range(60):
			name = b'Old' if i < 30 else b'New'
			sec = sdt(2, b'Other') if i % 2 == 0 else sdt(1, name)
			d = psi_ts(0, pat(), i) + psi_ts(0x1000, pmt([(0x1b, 0x100, b'')]), i) + psi_ts(0x11, sec, i) + s.datagram()[:4 * 188]
			s.cc = (s.cc - 3) & 15
			fr.append((1000 + i * 0.02 + (6 if i >= 30 else 0), stream_frame(d)))
		self.assertEqual(one_group(run(fr))['svc']['name'], 'New')

	def test_line_break_in_a_name(self):
		"""U+E08A is a line break like 0x8A of the one-byte tables"""
		for name in (b'TV\x8aHD', b'\x15TV\xee\x82\x8aHD', b'\x11' + 'TV\ue08aHD'.encode('utf-16-be')):
			self.assertEqual(self.sdt_name([(1, name)], 1), 'TV HD')

	def test_device_deleted_while_down(self):
		"""a network restart sets the device down, then deletes it and makes a
		new one of the same name: the helper stayed on, deaf"""
		def tap():
			fd = os.open('/dev/net/tun', os.O_RDWR)
			fcntl.ioctl(fd, 0x400454ca, struct.pack('16sH22x', dev.encode(), 0x1002))   # TUNSETIFF, tap
			return fd

		def flags(f):
			with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
				fcntl.ioctl(s, 0x8914, struct.pack('16sH22x', dev.encode(), f))         # SIOCSIFFLAGS

		dev = 'ispu%d' % (os.getpid() % 100000)
		try:
			fd = tap()
		except OSError as e:
			self.skipTest('no tap device here: %s' % e)
		with tempfile.TemporaryDirectory() as d:
			try:
				flags(1)
				p = subprocess.Popen([TSMON, '-i', dev, '-o', os.path.join(d, 'st.json')], stderr=subprocess.DEVNULL)
				try:
					time.sleep(0.5)
					if p.poll() is not None:
						self.skipTest('no packet socket here')
					flags(0)
					time.sleep(0.5)
					self.assertIsNone(p.poll(), 'only down: it goes on')
					os.close(fd)
					fd = tap()
					flags(1)
					self.assertEqual(p.wait(5), 6)
				finally:
					p.kill()
					p.wait()
			finally:
				os.close(fd)


def udp_csum(fr):
	"""a frame with the UDP checksum filled in (GRO joins only those)"""
	c = csum(fr[26:34] + struct.pack('!HH', 17, len(fr) - 34) + fr[34:] + bytes(len(fr) % 2))
	return fr[:40] + struct.pack('!H', c or 0xffff) + fr[42:]


def gro_list_on(dev):
	"""ethtool -K DEV rx-gro-list on (the default of OpenWrt's kernel)"""
	def ioctl(b):
		a = array.array('B', b)
		with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
			fcntl.ioctl(s, 0x8946, struct.pack('16sQ16x', dev.encode(), a.buffer_info()[0]))   # SIOCETHTOOL
		return a.tobytes()

	n = struct.unpack('=IIQI', ioctl(struct.pack('=IIQI', 0x37, 0, 1 << 4, 0)))[3]       # GSSET_INFO, features
	names = ioctl(struct.pack('=III', 0x1b, 4, n) + bytes(32 * n))[12:]                   # GSTRINGS
	i = [names[k * 32:k * 32 + 32].rstrip(b'\0') for k in range(n)].index(b'rx-gro-list')
	bits = [(1 << i % 32,) * 2 if k == i // 32 else (0, 0) for k in range((n + 31) // 32)]
	ioctl(struct.pack('=II', 0x3b, len(bits)) + b''.join(struct.pack('=II', *b) for b in bits))   # SFEATURES


class TestJoinedDatagrams(unittest.TestCase):
	"""the kernel joins datagrams that arrive together into one frame (GRO,
	OpenWrt's kernel by default): nothing is lost in it"""

	def test_rtp_headers_in_the_middle(self):
		s, fr = Stream(use_rtp=True), []
		for i in range(50):
			fr.append((1000 + i * 0.02, stream_frame(b''.join(s.datagram() for _ in range(1 + i % 5)))))
		g = one_group(run(fr))
		self.assertEqual((g['pkts'], g['ts_pkts']), (150, 1050))
		self.assertEqual((g['cc'], g['lost'], g['sync'], g['rtp_lost'], g['restarts']), (0, 0, 0, 0, 0))

	def test_loss_between_joined_ones(self):
		s = Stream(use_rtp=True)
		fr = [(1000, stream_frame(s.datagram()))]
		a = s.datagram()
		s.datagram()                          # lost
		g = one_group(run(fr + [(1000.02, stream_frame(a + s.datagram()))]))
		self.assertEqual((g['cc'], g['lost'], g['rtp_lost']), (1, 7, 1))

	def test_header_extension_in_the_first_only(self):
		"""a header extension on some packets: the next one without it is
		shorter, so the kernel puts it last into the joined frame"""
		s, fr = Stream(use_rtp=True), []
		for i in range(50):
			a = s.datagram()
			a = bytes([a[0] | 0x10]) + a[1:12] + struct.pack('!HHI', 0xbede, 1, 0x10010000) + a[12:]
			fr.append((1000 + i * 0.02, stream_frame(a + s.datagram())))
		g = one_group(run(fr))
		self.assertEqual((g['pkts'], g['ts_pkts']), (100, 700))
		self.assertEqual((g['cc'], g['lost'], g['sync'], g['rtp_lost']), (0, 0, 0, 0))

	def test_the_kernel_joins_them(self):
		for use_rtp in (False, True):
			with self.subTest(rtp=use_rtp):
				self.live(use_rtp)

	def live(self, use_rtp):
		dev = 'isp%s%d' % ('gr' if use_rtp else 'g', os.getpid() % 100000)
		try:
			fd = os.open('/dev/net/tun', os.O_RDWR)
			self.addCleanup(os.close, fd)
			fcntl.ioctl(fd, 0x400454ca, struct.pack('16sH22x', dev.encode(), 0x1012))    # TUNSETIFF, tap with NAPI
			with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
				fcntl.ioctl(s, 0x8914, struct.pack('16sH22x', dev.encode(), 1))          # SIOCSIFFLAGS, up
			gro_list_on(dev)
			# what comes within 3 ms is handled together
			for k, v in (('gro_flush_timeout', '3000000'), ('napi_defer_hard_irqs', '100')):
				with open('/sys/class/net/%s/%s' % (dev, k), 'w') as f:
					f.write(v)
		except (OSError, ValueError) as e:
			self.skipTest('no tap device with GRO here: %s' % e)
		with tempfile.TemporaryDirectory() as d:
			st = os.path.join(d, 'st.json')
			p = subprocess.Popen([TSMON, '-i', dev, '-o', st], stderr=subprocess.DEVNULL)
			try:
				time.sleep(0.5)
				if p.poll() is not None:
					self.skipTest('no packet socket here')
				s = Stream(use_rtp=use_rtp)
				for _ in range(30):
					for _ in range(12):
						os.write(fd, udp_csum(stream_frame(s.datagram())))
					time.sleep(0.03)
				time.sleep(1.2)
				with open(st) as f:
					g = one_group(json.load(f))
			finally:
				p.kill()
				p.wait()
		self.assertEqual((g['ts_pkts'], g['cc'], g['lost'], g['sync'], g['rtp_lost']), (30 * 12 * 7, 0, 0, 0, 0))


def nla(t, payload):
	"""one netlink attribute, padded to 4 bytes"""
	ln = 4 + len(payload)
	return struct.pack('=HH', ln, t) + payload + bytes((4 - ln % 4) % 4)


def vlan_x(vid, rxb, rxp, txb, txp):
	# struct bridge_vlan_xstats: 4 x u64, u16 vid, u16 flags, u32 pad
	return nla(1, struct.pack('=QQQQHHI', rxb, rxp, txb, txp, vid, 0, 0))   # BRIDGE_XSTATS_VLAN


def stats_msg(ifindex, attr_type, vlans, seq=0):
	# RTM_NEWSTATS (92): if_stats_msg (u8 family, u8, u16, u32 ifindex, u32 filter_mask) + attrs
	body = struct.pack('=BBHII', 0, 0, 0, ifindex, 0)
	body += nla(attr_type | 0x8000, nla(1 | 0x8000, b''.join(vlans)))   # XSTATS(_SLAVE) > LINK_XSTATS_TYPE_BRIDGE
	return struct.pack('=IHHII', 16 + len(body), 92, 2, seq, 0) + body


class TestBridgeVlanStats(unittest.TestCase):
	"""-B: the bridge's per-VLAN counters from RTM_GETSTATS, no bridge process"""

	def test_counters_of_the_vlan(self):
		lo = socket.if_nametoindex('lo')
		dump = stats_msg(lo, 2, [vlan_x(10, 1, 1, 1, 1), vlan_x(20, 4113220019, 3001234, 88123, 1102)])
		dump += stats_msg(lo, 3, [vlan_x(20, 5, 6, 7, 8)])
		dump += stats_msg(999999, 3, [vlan_x(20, 9, 9, 9, 9)])     # a device that is gone: left out
		dump += struct.pack('=IHHII', 20, 3, 2, 0, 0) + struct.pack('=i', 0)   # NLMSG_DONE
		with tempfile.TemporaryDirectory() as d:
			nl = os.path.join(d, 'nl.bin')
			with open(nl, 'wb') as f:
				f.write(dump)
			out = os.path.join(d, 'vlan.txt')
			p = subprocess.Popen([TSMON, '-v', '20', '-I', '-B', out], env=dict(os.environ, TSMON_NL_REPLAY=nl))
			try:
				for _ in range(30):
					time.sleep(0.1)
					if os.path.exists(out):
						break
				time.sleep(0.2)
				with open(out) as f:
					lines = f.read().splitlines()
			finally:
				p.terminate()
				p.wait(5)
		self.assertTrue(lines[0].startswith('ts '), lines)
		self.assertEqual(lines[1:], ['lo 4113220019 3001234 88123 1102', 'lo 5 6 7 8'])

	def test_needs_a_vlan(self):
		r = subprocess.run([TSMON, '-I', '-B', '/tmp/x'], capture_output=True, timeout=10)
		self.assertEqual(r.returncode, 2)


if __name__ == '__main__':
	unittest.main(verbosity=2)
