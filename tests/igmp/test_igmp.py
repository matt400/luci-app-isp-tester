#!/usr/bin/env python3
"""Tests of isp-tester-igmp against a simulated operator.

Everything happens in a network namespace of its own: every test makes a veth
pair, runs the helper on one end and an "operator" (this script, --op) on the
other. The operator sends the channel (VLAN 10) while it is asked for, reacts
to a leave the way its options say, and writes down every frame it receives.
Addresses are documentation ones, nothing from a real network.

    python3 tests/igmp/test_igmp.py [NAME...]

As an ordinary user it needs `sudo -n` or unprivileged user namespaces; with
neither it is skipped (in CI, env CI set, that is a failure).
"""
import concurrent.futures
import json
import os
import select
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

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, '..', '..', 'tsmon', 'src', 'igmp.c')
BUILD = os.environ.get('IGMP_BUILD') or tempfile.gettempdir()
SHIPPED = os.path.join(BUILD, 'isp-tester-igmp')           # the real limits
FAST = os.path.join(BUILD, 'isp-tester-igmp-fast')         # short times, few repeats
SMALL = os.path.join(BUILD, 'isp-tester-igmp-small')       # FAST with a leave limit of 4
SERIES = os.path.join(BUILD, 'isp-tester-igmp-series')     # short, but all 20 repeats
FAST_DEF = dict(LEAVE_MIN_MS=700, CUT_MS=300, LISTEN_MS=400, JOIN_MS=1500, JOIN_AGAIN_MS=600, HOLD_MS=300,
	PAIR_MS=100, WATCH_MS=2600, QWATCH_MS=1400, STOP_MS=6000, BACK_MS=2000, A8_LIMIT_MS=5000, A10_MS=1200, FAULT_WATCH_MS=3000, FAULT_GAP_MS=800,
	N_CYC=2, N_LONG=2)

VID = 10
G1, G2 = '239.0.0.1', '239.0.0.2'
OP_IP, HOME_IP, DEC_IP = '192.0.2.1', '192.0.2.10', '192.0.2.20'
OP_MAC = bytes.fromhex('020000000001')
DEC_MAC = bytes.fromhex('020000000002')
SOL_PACKET, PACKET_AUXDATA = 263, 8


# ---------------------------------------------------------------- frames

def ip4(a):
	return socket.inet_aton(a)


def csum(b):
	if len(b) % 2:
		b += b'\0'
	s = sum(struct.unpack('!%dH' % (len(b) // 2), b))
	while s >> 16:
		s = (s & 0xffff) + (s >> 16)
	return ~s & 0xffff


def frame(src_mac, src, dst, proto, payload, vid=VID, opts=b''):
	d = ip4(dst)
	ihl = 20 + len(opts)
	h = struct.pack('!BBHHHBBH4s4s', 0x40 | ihl // 4, 0, ihl + len(payload), 0, 0, 1, proto, 0, ip4(src), d) + opts
	h = h[:10] + struct.pack('!H', csum(h)) + h[12:]
	tag = struct.pack('!HH', 0x8100, vid) if vid else b''
	return (bytes([1, 0, 0x5e, d[1] & 0x7f, d[2], d[3]]) + src_mac + tag + b'\x08\x00' + h + payload).ljust(60, b'\0')


def igmp(typ, grp, code=0, extra=b''):
	b = struct.pack('!BBH4s', typ, code, 0, ip4(grp)) + extra
	return b[:2] + struct.pack('!H', csum(b)) + b[4:]


def igmp_v3(rectype, grp, srcs=()):
	b = struct.pack('!BBHHHBBH4s', 0x22, 0, 0, 0, 1, rectype, 0, len(srcs), ip4(grp)) + b''.join(ip4(s) for s in srcs)
	return b[:2] + struct.pack('!H', csum(b)) + b[4:]


RA = bytes([0x94, 4, 0, 0])


def raw_socket(dev):
	# (with a protocol here it takes frames of every port until bind())
	s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, 0)
	s.setsockopt(SOL_PACKET, PACKET_AUXDATA, 1)
	s.bind((dev, 3))
	return s


def raw_recv(s):
	"""one frame as it was on the wire (the kernel takes the VLAN tag out), its packet type"""
	f, anc, _, addr = s.recvmsg(4096, 256)
	for lvl, typ, data in anc:
		if lvl == SOL_PACKET and typ == PACKET_AUXDATA:
			status, _, _, _, _, tci, _ = struct.unpack('IIIHHHH', data[:20])
			if status & 0x10:
				f = f[:12] + struct.pack('!HH', 0x8100, tci) + f[12:]
	return f, addr[2]


# ---------------------------------------------------------------- operator

class Group:
	def __init__(self):
		self.on = False         # the channel is being sent
		self.start = None       # it starts then
		self.qs = 0             # queries still to be sent after a leave
		self.next_q = None
		self.cut = None         # nobody answered by then: cut
		self.expire = None      # the general query must be answered by then


def operator(dev, o):
	"""o: vid; n queries after a leave, `lmqi` s apart, the cut `lmqi` s after
	the last; deaf = answers are ignored; no0 = nothing from 0.0.0.0 is
	accepted; gq = a general query every gq s, answered within gq_wait s or
	the channel is dropped; always = groups sent unasked; nocut; ts = real
	transport stream packets"""
	s = raw_socket(dev)
	s.setblocking(False)
	vid, n, lmqi, mr = o.get('vid', VID), o.get('n', 2), o.get('lmqi', 1.0), o.get('mr', 10)
	groups = {}
	log = []
	always = o.get('always', [])
	next_gq = time.monotonic() + o['gq'] if o.get('gq') else None
	next_data = time.monotonic()

	def send(f):
		try:
			s.send(f)
		except OSError:         # the link is down (tests/fault, H2)
			pass

	def query(grp, code):
		send(frame(OP_MAC, OP_IP, grp if grp != '0.0.0.0' else '224.0.0.1', 2, igmp(0x11, grp, code), vid, RA))
		log.append(('q', time.monotonic(), grp))

	data, seq = {}, {}
	print('ready', flush=True)
	while True:
		now = time.monotonic()
		times = [next_data] + [t for g in groups.values() for t in (g.start, g.next_q, g.cut, g.expire) if t]
		if next_gq:
			times.append(next_gq)
		r, _, _ = select.select([s, sys.stdin], [], [], max(0, min(times) - now))
		now = time.monotonic()
		if sys.stdin in r:
			cmd = sys.stdin.readline().split()
			if not cmd or cmd[0] == 'stop':
				break
			if cmd[0] == 'query':
				query(cmd[1], mr)
		if s in r:
			for _ in range(50):
				try:
					f, typ = raw_recv(s)
				except BlockingIOError:
					break
				if typ == 4:            # our own, going out
					continue
				log.append(('rx', now, f.hex()))
				p = 18 if f[12:14] == b'\x81\x00' else 14
				if f[p - 2:p] != b'\x08\x00' or f[p + 9] != 2:
					continue
				g = f[p + (f[p] & 15) * 4:]
				grp = socket.inet_ntoa(g[4:8])
				if o.get('no0') and f[p + 12:p + 16] == b'\0\0\0\0':
					continue
				st = groups.setdefault(grp, Group())
				if g[0] == 0x16:
					st.expire = None
					if not st.on and not st.start:
						st.start = now + 0.04
					# (a report on its way when the leave came does not take back the
					# question that is due: without one a test had nothing to see)
					elif not o.get('deaf') and not (st.next_q and st.qs == n):
						st.next_q = st.cut = None
				elif g[0] == 0x17 and (st.on or st.start) and not o.get('nocut'):
					st.qs, st.next_q, st.cut = n, now + 0.01, None
		for grp, st in groups.items():
			if st.start and now >= st.start:
				st.on, st.start = True, None
			if st.next_q and now >= st.next_q:
				query(grp, mr)
				st.qs -= 1
				if st.qs:
					st.next_q += lmqi
				else:
					st.next_q, st.cut = None, now + lmqi
			if (st.cut and now >= st.cut) or (st.expire and now >= st.expire):
				st.on, st.start, st.next_q, st.cut, st.expire = False, None, None, None, None
				log.append(('cut', now, grp))
		if next_gq and now >= next_gq:
			query('0.0.0.0', mr)
			next_gq += o['gq']
			for st in groups.values():
				if st.on:
					st.expire = now + o['gq_wait']
		if now >= next_data:
			# every 10 ms, 1000 bytes: 800 kbit/s
			for grp in set(always) | {g for g, st in groups.items() if st.on}:
				if grp not in data:
					data[grp] = frame(OP_MAC, OP_IP, grp, 17, struct.pack('!HHHH', 5000, 5000, 958, 0) + bytes(950), vid)
				if o.get('ts'):         # MPEG-TS, 7 packets each, their counters going on
					k = seq[grp] = seq.get(grp, -1) + 1
					body = b''.join(bytes([0x47, 1, 0, 0x10 | (k * 7 + i) & 15]) + bytes(184) for i in range(7))
					send(frame(OP_MAC, OP_IP, grp, 17, struct.pack('!HHHH', 5000, 5000, 8 + len(body), 0) + body, vid))
					continue
				send(data[grp])
			next_data = max(next_data + 0.01, now)
	print(json.dumps(log), flush=True)


# ---------------------------------------------------------------- rig

lock = threading.Lock()
rigs = 0


class Rig:
	"""a veth pair with the operator on its far end"""
	def __init__(self, tmp, **opts):
		global rigs
		with lock:
			rigs += 1
			n = rigs
		self.dev, self.far = 'h%d' % n, 'o%d' % n
		self.vid = opts.get('vid', VID)
		self.out, self.stamp = '%s/%d.json' % (tmp, n), '%s/%d.stamp' % (tmp, n)
		with lock:
			subprocess.run(['ip', 'link', 'add', self.dev, 'type', 'veth', 'peer', 'name', self.far], check=True)
			for d in (self.dev, self.far):
				try:
					with open('/proc/sys/net/ipv6/conf/%s/disable_ipv6' % d, 'w') as f:
						f.write('1')
				except OSError:
					pass
				subprocess.run(['ip', 'link', 'set', d, 'up'], check=True)
		# (/sys may still show the namespace outside)
		link = json.loads(subprocess.check_output(['ip', '-j', 'link', 'show', self.dev]))[0]
		self.mac = bytes.fromhex(link['address'].replace(':', ''))
		self.op = subprocess.Popen([sys.executable, os.path.abspath(__file__), '--op', self.far, json.dumps(opts)],
			stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
		assert self.op.stdout.readline() == 'ready\n'
		self.log = None

	def args(self, *a, binary=FAST):
		return [binary, '-i', self.dev, '-v', str(self.vid), '-g', G1, '-S', self.stamp] + list(a)

	def start(self, tests, *a, binary=FAST):
		return subprocess.Popen(self.args('-t', tests, '-o', self.out, *a, binary=binary), stderr=subprocess.PIPE, text=True)

	def run(self, tests, *a, binary=FAST, code=0):
		p = self.start(tests, *a, binary=binary)
		return self.finish(p, code)

	def finish(self, p, code):
		err = p.communicate(timeout=80)[1]
		assert p.returncode == code and not err, 'exit %d (expected %d) %s' % (p.returncode, code, err)
		return self.status()

	def status(self):
		with open(self.out) as f:
			return json.load(f)

	def wait(self, what, cond, limit=10):
		end = time.monotonic() + limit
		while time.monotonic() < end:
			try:
				if cond(self.status()):
					return
			except FileNotFoundError:
				pass
			time.sleep(0.02)
		raise AssertionError('no %s: %s' % (what, os.path.exists(self.out) and self.status()))

	def decoder(self, payload, dst=G1, vid=None):
		"""a decoder behind the bridge: its frame leaves through the port"""
		s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
		s.bind((self.dev, 0))
		s.send(frame(DEC_MAC, DEC_IP, dst, 2, payload, vid or self.vid, RA))
		s.close()

	def cmd(self, c):
		self.op.stdin.write(c + '\n')
		self.op.stdin.flush()

	def stop(self):
		"""the operator's log; checks every frame the helper sent"""
		time.sleep(0.05)
		self.cmd('stop')
		self.log = json.loads(self.op.stdout.read())
		self.op.wait()
		subprocess.run(['ip', 'link', 'del', self.dev], check=True)
		self.sent = []
		for k, t, x in self.log:
			if k != 'rx':
				continue
			f = bytes.fromhex(x)
			if f[6:12] == DEC_MAC or f[12:14] == b'\x86\xdd':    # a decoder's; the kernel's own IPv6
				continue
			self.sent.append((t,) + self.check_frame(f))
		return self.sent

	def check_frame(self, f):
		assert len(f) == 60 and f[6:12] == self.mac, f.hex()
		p = 14
		if self.vid:
			assert f[12:16] == struct.pack('!HH', 0x8100, self.vid), f.hex()
			p = 18
		assert f[p - 2:p] == b'\x08\x00'
		ip, ig = f[p:p + 24], f[p + 24:p + 32]
		assert ip[0] == 0x46 and struct.unpack('!H', ip[2:4])[0] == 32 and ip[8] == 1 and ip[9] == 2 and ip[20:] == RA
		assert csum(ip) == 0 and csum(ig) == 0 and not any(f[p + 32:])
		dst, grp = socket.inet_ntoa(ip[16:20]), socket.inet_ntoa(ig[4:])
		# a report or a leave and nothing else, above all no query
		assert ig[0] in (0x16, 0x17) and ig[1] == 0 and grp in (G1, G2), f.hex()
		assert dst == (grp if ig[0] == 0x16 else '224.0.0.2')
		assert f[:6] == bytes([1, 0, 0x5e, ip[17] & 0x7f, ip[18], ip[19]])
		return ig[0], grp, socket.inet_ntoa(ip[12:16])

	def leaves(self, grp=G1):
		return [s[0] for s in self.sent if s[1] == 0x17 and s[2] == grp]


def near(v, lo, hi, what=''):
	assert v is not None and lo <= v <= hi, '%s: %s not in %s..%s' % (what, v, lo, hi)


def finished(st, rig):
	"""a run that went through: the channel was left, it stopped, all counted"""
	assert st['state'] == 'done' and st['reason'] is None and st['pct'] == 100 and st['left'] == 0 and st['cur'] is None, st
	assert st['ended'] == {'left': True, 'stopped': True}, st
	assert st['v'] == 1 and st['upd'] >= st['ts'] and st['foreign_q'] == 0 and 'wait' not in st, st
	sent = rig.stop()
	assert st['leaves'] == sum(s[1] == 0x17 for s in sent) and st['reports'] == sum(s[1] == 0x16 for s in sent)
	assert sent[-1][1] == 0x17
	t = sorted(s[0] for s in sent if s[1] == 0x17)
	gap = min([b - a for a, b in zip(t, t[1:])], default=9)
	assert gap > 0.68, 'leaves %.3f s apart' % gap
	return st['tests']


# ---------------------------------------------------------------- tests

def t_a1_a2(tmp):
	r = Rig(tmp)
	st = r.run('a1,a2', '-s', HOME_IP)
	near(st['kbps'], 600, 900, 'kbps')
	t = finished(st, r)
	assert set(t) == {'a1', 'a2'} and t['a1']['n'] == t['a2']['n'] == len(t['a1']['runs']) == len(t['a2']['runs']) == 2
	assert len(r.leaves()) == 2              # shared cycles; nothing held at the end
	assert {s[3] for s in r.sent} == {HOME_IP}
	for x in t['a1']['runs']:
		near(x['first_ms'], 30, 400, 'first')
	for x in t['a2']['runs']:
		assert len(x['q']) == 2 and x['mr'] == 1000 and x['cut'] is True, x
		near(x['q'][0], 0, 300, 'q1')
		near(x['q'][1], 900, 1400, 'q2')
		near(x['last_ms'], 1900, 2500, 'last')


def t_a1_only_untagged(tmp):
	r = Rig(tmp, vid=0)
	t = finished(r.run('a1'), r)
	assert set(t) == {'a1'} and len(t['a1']['runs']) == 2 and len(r.leaves()) == 2
	assert {s[3] for s in r.sent} == {'0.0.0.0'}


def t_a2_never_cut(tmp):
	r = Rig(tmp, nocut=True)
	st = r.run('a1,a2')
	assert st['state'] == 'done' and st['ended'] == {'left': True, 'stopped': False}, st
	assert [(x['cut'], x['last_ms'], x['q'], x['mr']) for x in st['tests']['a2']['runs']] == [(False, None, [], None)] * 2
	assert len(st['tests']['a1']['runs']) == 1   # the second start could not be seen
	r.stop()


def t_a2_one_query(tmp):
	r = Rig(tmp, n=1)
	for x in finished(r.run('a2'), r)['a2']['runs']:
		assert len(x['q']) == 1 and x['cut'], x
		near(x['last_ms'], 900, 1500, 'last')


def answered(x, at=(0,)):
	assert x['cut'] is False and x['cut_ms'] is None and x['back_ms'] is None and x['gap_ms'] < 300, x
	assert len(x['ans']) == len(at), x
	for a, want in zip(x['ans'], at):
		near(a, max(0, want - 1), want + 150, 'ans')      # (whole ms on both sides)


def t_a3_a11_a6(tmp):
	r = Rig(tmp)
	t = finished(r.run('a6,a3,a11'), r)
	assert [len(t[a]['runs']) for a in ('a3', 'a6', 'a11')] == [3, 2, 2] and t['a3']['n'] == 3
	for x in t['a3']['runs'] + t['a11']['runs']:
		assert len(x['q']) == 1 and x['mr'] == 1000
		answered(x)
	for x in t['a6']['runs']:
		answered(x, (0, 300, 900))
	assert len(r.leaves()) == 8


def t_a3_deaf(tmp):
	"""cut although answered in time: this is the fault looked for"""
	r = Rig(tmp, deaf=True)
	t = finished(r.run('a3'), r)
	assert len(t['a3']['runs']) == 3
	for x in t['a3']['runs']:
		assert len(x['q']) == 2 and len(x['ans']) == 1 and x['ans'][0] < 150 and x['cut'] is True and x['back_ms'] is None, x
		near(x['cut_ms'], 1900, 2500, 'cut')
		assert x['gap_ms'] >= 300, x


def t_a4_strict(tmp):
	"""an operator that allows one query of 1 s"""
	r = Rig(tmp, n=1)
	t = finished(r.run('a4'), r)
	x = t['a4']['runs']
	assert [y['delay'] for y in x] == [200, 500, 900, 1100, 1500] and t['a4']['n'] == 5
	for y in x[:3]:
		answered(y, (y['delay'],)) if y['delay'] < 900 or not y['cut'] else None
	# 1100: the answer comes 100 ms after the cut, a pause too short to count
	assert 80 <= x[3]['gap_ms'] < 600, x[3]
	assert x[4]['cut'] is True, x[4]
	near(x[4]['cut_ms'], 900, 1400, 'cut')
	near(x[4]['back_ms'], 1450, 2200, 'back')
	near(x[4]['gap_ms'], 350, 900, 'gap')


def t_a5(tmp):
	r = Rig(tmp, n=4)
	x = finished(r.run('a5'), r)['a5']['runs'][0]
	assert x['answered'] == 2 and len(x['q']) == 2
	answered(x, (x['q'][1] - x['q'][0],))


def t_a5_one_query(tmp):
	r = Rig(tmp, n=1)
	x = finished(r.run('a5'), r)['a5']['runs'][0]
	assert x['answered'] == 0 and x['ans'] == [] and len(x['q']) == 1 and x['cut'] is True and x['back_ms'] is None, x


def t_a7(tmp):
	r = Rig(tmp, n=4, lmqi=0.4)
	t = finished(r.run('a7'), r)
	assert len(t['a7']['runs']) == 3
	for x in t['a7']['runs']:
		near(x['cut_ms'], 1500, 2100, 'cut')
		near(x['first_ms'], 30, 400, 'first')


def t_a9(tmp):
	r = Rig(tmp)
	t = finished(r.run('a9'), r)
	x = t['a9']['runs']
	assert [y['away'] for y in x] == [500, 1000, 2000, 3000, 5000]
	assert all(y['back'] and y['first_ms'] is not None for y in x), x
	assert x[0]['cut'] is False and len(x[0]['q']) == 1 and x[0]['gap_ms'] < 300, x[0]
	assert x[3]['cut'] and x[4]['cut'], x
	near(x[3]['gap_ms'], 600, 1500, 'gap')
	near(x[4]['gap_ms'], 2600, 3500, 'gap')
	near(x[4]['first_ms'], 30, 400, 'first')


def t_a10(tmp):
	r = Rig(tmp)
	t = finished(r.run('a10', '-G', G2), r)
	x = t['a10']['runs'][0]
	near(x['first_ms'], 30, 400, 'first')
	assert x['kept'] is True and x['gap_ms'] < 300 and len(r.leaves(G2)) == 1 and len(r.leaves()) == 1


def t_a8(tmp):
	"""general queries unanswered: the channel is dropped; no answer in between"""
	r = Rig(tmp, gq=1.5, gq_wait=1.2)
	st = r.run('a8')
	near(st['gq'], 1, 5, 'gq')
	x = finished(st, r)['a8']['runs'][0]
	assert x['limit_ms'] == 5000 and len(x['gq']) >= 1, x
	near(x['cut_ms'], x['gq'][0] + 1000, x['gq'][0] + 1700, 'cut')
	assert st['reports'] <= 3


def t_general_answered(tmp):
	"""the same operator, answered: never dropped"""
	r = Rig(tmp, gq=1.5, gq_wait=1.2)
	st = r.run('a3')
	assert st['gq'] >= 3, st
	for x in finished(st, r)['a3']['runs']:
		answered(x)
	assert not [e for e in r.log if e[0] == 'cut'][:-1], 'dropped'


def t_no_stream(tmp):
	r = Rig(tmp, no0=True)
	st = r.run('a1,a3')
	assert st['state'] == 'done' and st['reason'] == 'no_stream' and st['ended']['left'], st
	assert st['tests'] == {'a1': {'n': 2, 'runs': [{'first_ms': None}]}}, st
	r.stop()
	assert [s[1] for s in r.sent] == [0x16, 0x16, 0x17]     # asked twice, left


def t_flowing(tmp):
	r = Rig(tmp, always=[G1])
	st = r.run('a1', code=6)
	assert st['state'] == 'aborted' and st['reason'] == 'flowing' and st['tests'] == {}
	assert r.stop() == []


def t_flowing_second(tmp):
	"""somebody watches the second channel: our leave would take it away"""
	r = Rig(tmp, always=[G2])
	assert r.run('a10', '-G', G2, code=6)['reason'] == 'flowing'
	assert r.stop() == []


def t_foreign_query(tmp):
	"""a query nobody here caused is answered at once, and counted"""
	r = Rig(tmp)
	p = r.start('a8')
	r.wait('a8', lambda s: s['cur'] and s['cur']['t'] == 'a8' and s['kbps'])
	r.cmd('query ' + G1)
	st = r.finish(p, 0)
	assert st['foreign_q'] == 1 and st['tests']['a8']['runs'][0]['cut_ms'] is None and st['tests']['a8']['runs'][0]['foreign'] == 1, st
	r.stop()
	q = [e[1] for e in r.log if e[0] == 'q'][0]
	assert any(0 <= s[0] - q < 0.2 for s in r.sent if s[1] == 0x16)


def t_term(tmp):
	r = Rig(tmp)
	p = r.start('a3')
	r.wait('a3', lambda s: s['cur'] and s['cur']['t'] == 'a3' and s['leaves'])
	p.send_signal(signal.SIGTERM)
	t0 = time.monotonic()
	st = r.finish(p, 5)
	assert time.monotonic() - t0 < 1.5
	assert st['state'] == 'aborted' and st['reason'] == 'stopped' and st['ended'] == {'left': True, 'stopped': None}, st
	r.stop()
	assert r.sent[-1][1] == 0x17 and min(b - a for a, b in zip(r.leaves(), r.leaves()[1:])) > 0.68


def t_kill_cleanup(tmp):
	r = Rig(tmp)
	p = r.start('a3')
	r.wait('a leave', lambda s: s['leaves'])
	# a second one is refused and leaves the running one's status alone
	q = r.start('a1')
	q.communicate()
	assert q.returncode == 4 and r.status()['state'] == 'running' and r.status()['pid'] == p.pid
	p.kill()
	p.communicate()
	c = subprocess.run(r.args('-L', '-G', G2))
	assert c.returncode == 0
	r.stop()
	assert len(r.leaves(G2)) == 1 and r.sent[-1][1:3] == (0x17, G1)
	t = sorted(r.leaves() + r.leaves(G2))
	assert min(b - a for a, b in zip(t, t[1:])) > 0.68


def t_busy(tmp):
	r = Rig(tmp)
	p = r.start('a3')
	r.wait('start', lambda s: True)
	r2 = r.out
	r.out += '2'
	st = r.run('a1', code=4)
	assert st['state'] == 'aborted' and st['reason'] == 'busy' and st['leaves'] == 0
	r.out = r2
	p.terminate()
	r.finish(p, 5)
	r.stop()


def t_parent_dies(tmp):
	r = Rig(tmp)
	code = 'import subprocess,sys;p=subprocess.Popen(sys.argv[1:]);print(p.pid,flush=True);p.wait()'
	sh = subprocess.Popen([sys.executable, '-c', code] + r.args('-t', 'a3', '-o', r.out), stdout=subprocess.PIPE)
	r.wait('stream', lambda s: s['cur'] and s['reports'] >= 1)
	sh.kill()
	sh.communicate()
	r.wait('end', lambda s: s['state'] != 'running')
	assert r.status()['reason'] == 'stopped'
	r.stop()
	assert r.sent[-1][1] == 0x17


def t_usr1(tmp):
	r = Rig(tmp)
	p = r.start('a8')
	r.wait('stream', lambda s: s['kbps'])
	p.send_signal(signal.SIGUSR1)
	st = r.finish(p, 3)
	assert st['state'] == 'aborted' and st['reason'] == 'decoder' and st['ended'] == {'left': False, 'stopped': None}, st
	r.stop()
	assert r.leaves() == []


def t_decoder(tmp):
	"""a decoder asks for the channel (or the second one), IGMPv2 and v3"""
	for payload, dst in ((igmp(0x16, G1), G1), (igmp_v3(4, G1), '224.0.0.22'), (igmp_v3(5, G2, ['192.0.2.99']), '224.0.0.22')):
		r = Rig(tmp)
		p = r.start('a8', '-G', G2)
		r.wait('stream', lambda s: s['reports'])
		# none of these asks for one of the two
		r.decoder(igmp(0x16, '239.0.0.3'), '239.0.0.3')
		r.decoder(igmp_v3(3, G1), '224.0.0.22')
		r.decoder(igmp(0x16, G1), vid=VID + 1)
		time.sleep(0.2)
		assert p.poll() is None
		r.decoder(payload, dst)
		t0 = time.monotonic()
		st = r.finish(p, 3)
		assert time.monotonic() - t0 < 1 and st['reason'] == 'decoder', st
		r.stop()
		# G2 taken: G1 is still ours alone and is left, G2 is not
		two = dst == G2 or payload[8 + 4:8 + 8] == socket.inet_aton(G2)
		assert st['took'] == (2 if two else 1), st
		assert len(r.leaves()) == (1 if two else 0) and r.leaves(G2) == [], r.sent


def t_usr2(tmp):
	"""A10: a decoder takes one of the two channels, the other one is left"""
	for sig, bit, gone, kept in ((signal.SIGUSR2, 2, G1, G2), (signal.SIGUSR1, 1, G2, G1)):
		r = Rig(tmp)
		p = r.start('a10', '-G', G2)
		r.wait('both', lambda s: s['reports'] >= 2)
		time.sleep(0.3)
		p.send_signal(sig)
		st = r.finish(p, 3)
		assert st['reason'] == 'decoder' and st['took'] == bit and st['ended']['left'] is True, st
		r.stop()
		assert len(r.leaves(gone)) == 1 and r.leaves(kept) == [], r.sent


def t_link(tmp):
	r = Rig(tmp)
	p = r.start('a8')
	r.wait('stream', lambda s: s['reports'])
	subprocess.run(['ip', 'link', 'set', r.far, 'down'], check=True)
	st = r.finish(p, 1)
	assert st['state'] == 'error' and st['reason'] == 'link', st
	r.op.kill()
	r.op.communicate()


def t_leave_limit(tmp):
	r = Rig(tmp)
	st = r.run('a3,a5', binary=SMALL, code=4)       # 5 with the last one, 4 allowed
	assert st['state'] == 'aborted' and st['reason'] == 'leave_limit' and st['leaves'] == 0, st
	st = r.run('a3', binary=SMALL)
	assert st['state'] == 'done' and st['leaves'] == 4, st
	r.stop()
	assert len(r.leaves()) == 4


def t_shipped_spacing(tmp):
	"""the real limits: 2 s between leaves, also from one run to the next"""
	r = Rig(tmp, n=1, lmqi=0.1)
	p = r.start('a2', binary=SHIPPED)
	r.wait('leaves', lambda s: s['leaves'] >= 3, 30)
	p.terminate()
	r.finish(p, 5)
	assert subprocess.run(r.args('-L', binary=SHIPPED)).returncode == 0
	r.stop()
	t = r.leaves()
	assert len(t) >= 4 and min(b - a for a, b in zip(t, t[1:])) > 1.98, t


def t_shipped_cooldown(tmp):
	r = Rig(tmp, n=1, lmqi=0.1)
	# every test at once fits into the 80 leaves; put together from single
	# ones it is a full set all the same
	p = r.start('a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11', '-G', G2, binary=SHIPPED)
	r.wait('stream', lambda s: s['kbps'] or s['leaves'])
	p.terminate()
	r.finish(p, 5)
	for tests in ('a6,a11', 'full'):
		st = r.run(tests, binary=SHIPPED, code=4)
		assert st['state'] == 'aborted' and st['reason'] == 'cooldown' and st['leaves'] == 0, st
		near(st['wait'], 1700, 1801, 'wait')
	with open(r.stamp) as f:
		boot, leave, full = f.read().split()
	# single tests go on; a stamp of another boot or from the future is none
	for tests, stamp in (('a3', None), ('full', ('x' + boot[1:], leave, full)), ('full', (boot, str(int(leave) + 10**8), str(int(full) + 10**8)))):
		if stamp:
			with open(r.stamp, 'w') as f:
				f.write(' '.join(stamp) + '\n')
		time.sleep(0.5)
		p = r.start(tests, binary=SHIPPED)
		r.wait('start', lambda s: s['state'] == 'running' and s['pid'] == p.pid)
		p.terminate()
		r.finish(p, 5)
	r.stop()


def verdict(st, tests):
	"""what the collector makes of a measurement (tvactive.uc, tvcause.uc)"""
	uc = shlex.split(os.environ['UCODE'])
	p = subprocess.run(uc + [os.path.join(HERE, 'verdict.uc'), tests], input=json.dumps(st), stdout=subprocess.PIPE, text=True, check=True)
	j = json.loads(p.stdout)
	return {x['id']: (x['res'], x['why']) for x in j['res']}, {x['c']: x['v'] for x in j['causes']['list']}, j['causes']['helper']


def verdicts(tmp, tests, **opts):
	if not os.environ.get('UCODE') or not shutil.which(shlex.split(os.environ['UCODE'])[0]):
		assert not os.environ.get('CI'), 'no ucode'
		return None
	r = Rig(tmp, **dict(dict(n=1, lmqi=0.3, mr=3), **opts))
	st = r.run(tests, binary=SERIES)
	r.stop()
	return verdict(st, tests)


def t_verdict_correct(tmp):
	"""an operator that keeps to the rules, asks once, waits 0.3 s"""
	v = verdicts(tmp, 'a1,a2,a3,a4,a5,a7,a11')
	if not v:
		return
	res, cause, _ = v
	assert res == {'a1': ('ok', 'came'), 'a2': ('ok', 'asks'), 'a3': ('ok', 'kept'), 'a4': ('ok', 'limit'), 'a5': ('na', 'one_question'),
		'a7': ('ok', 'back'), 'a11': ('ok', 'kept')}, res
	assert cause['cut_home'] == 'excluded' and cause['cut_out'] == 'unknown', cause


def t_verdict_deaf(tmp):
	"""one that cuts although it was answered"""
	v = verdicts(tmp, 'a3,a11', deaf=True)
	if not v:
		return
	res, cause, _ = v
	assert res == {'a3': ('problem', 'cut'), 'a11': ('problem', 'cut')}, res
	assert cause['cut_home'] == 'confirmed' and cause['cut_out'] == 'unknown', cause


def t_verdict_twice(tmp):
	"""one that asks twice; one that never sends to 0.0.0.0"""
	v = verdicts(tmp, 'a5', n=2)
	if not v:
		return
	assert v[0] == {'a5': ('ok', 'second')}, v[0]
	v = verdicts(tmp, 'a1,a3', no0=True)
	assert v[0] == {'a1': ('unknown', 'no_stream'), 'a3': ('unknown', 'no_stream')}, v[0]


def t_filter(tmp):
	"""the nft rule of an active test (tvtest.uc): on a real bridge the channel
	reaches the packet sockets of the port, but no port at home, even one that is
	fed everything; the ISP's query about it and other channels pass"""
	uc = shlex.split(os.environ.get('UCODE', ''))
	sh = lambda *c, **k: subprocess.run(c, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, **k)
	if not uc or not shutil.which('nft') or not shutil.which('bridge') or sh('ip', 'link', 'add', 'brt', 'type', 'bridge', 'vlan_filtering', '1', 'mcast_snooping', '0').returncode:
		print('     (filter: no ucode, nft or bridge here, skipped)')
		return
	for a, b in (('upt', 'ispt'), ('lant', 'homet')):
		sh('ip', 'link', 'add', a, 'type', 'veth', 'peer', 'name', b, check=True)
		sh('ip', 'link', 'set', a, 'master', 'brt', check=True)
		sh('bridge', 'vlan', 'add', 'dev', a, 'vid', str(VID), check=True)
		for d in (a, b):
			sh('ip', 'link', 'set', d, 'up', check=True)
	sh('ip', 'link', 'set', 'brt', 'up', check=True)
	time.sleep(0.5)
	isp, tap, home = raw_socket('ispt'), raw_socket('upt'), raw_socket('homet')

	def seen(s, f):
		s.settimeout(0.3)
		try:
			while True:
				if raw_recv(s)[0][14:].startswith(f[14:60]):
					return True
		except socket.timeout:
			return False
	data = lambda g: frame(OP_MAC, OP_IP, g, 17, struct.pack('!HHHH', 5000, 5000, 108, 0) + bytes(100))
	deadline = time.monotonic() + 40       # (the port of a new bridge may be learning first)
	while True:
		isp.send(data(G1))
		if seen(home, data(G1)):
			break
		assert time.monotonic() < deadline, 'the bridge passes nothing'
	text = subprocess.run(uc + ['-L', os.path.join(HERE, '../uc/stub/*.uc'), os.path.join(HERE, 'filter.uc'), 'upt', str(VID), G1], stdout=subprocess.PIPE, text=True, check=True).stdout
	r = sh('nft', '-f', '-', input=text)
	assert r.returncode == 0, r.stderr
	seen(tap, b'x' * 60)
	isp.send(data(G1))
	assert seen(tap, data(G1)), 'the port itself sees it'
	assert not seen(home, data(G1)), 'it got into the home'
	isp.send(data(G2))
	assert seen(home, data(G2)), 'another channel'
	q = frame(OP_MAC, OP_IP, G1, 2, igmp(0x11, G1, 10), VID, RA)
	isp.send(q)
	assert seen(home, q), 'the query about it'
	time.sleep(3)
	isp.send(data(G1))
	assert seen(home, data(G1)), 'the rule ends by itself'


def t_arguments(tmp):
	r = Rig(tmp)
	good = {'-i': r.dev, '-v': '10', '-g': G1, '-t': 'a1', '-o': r.out, '-S': r.stamp}
	bad = [{'-i': 'nosuch'}, {'-i': 'x' * 40}, {'-i': 'lo'}, {'-v': '4095'}, {'-v': '-1'}, {'-v': '1x'}, {'-v': ''},
		{'-g': '192.0.2.5'}, {'-g': '224.0.0.5'}, {'-g': '240.0.0.1'}, {'-g': '239.0.0'}, {'-G': G1}, {'-G': '224.0.0.9'},
		{'-s': '239.0.0.9'}, {'-s': '127.0.0.1'}, {'-s': '255.255.255.255'}, {'-s': 'x'},
		{'-t': ''}, {'-t': 'a0'}, {'-t': 'a12'}, {'-t': 'a1,'}, {'-t': 'a1,a1'}, {'-t': 'b1'}, {'-t': 'a1 '}, {'-t': 'a10'},
		{'-t': None}, {'-o': None}, {'-S': None}, {'-v': None}, {'-L': ''}, {'-x': ''}]
	for b in bad:
		a = [FAST]
		for k, v in {**good, **b}.items():
			if v is not None:
				a += [k] if k == '-L' else [k, v]
		p = subprocess.run(a, stderr=subprocess.PIPE, text=True, timeout=10)
		assert p.returncode == 2 and p.stderr.startswith('isp-tester-igmp: ') or b == {'-x': ''} and p.returncode == 2, (b, p)
	assert not os.path.exists(r.out)
	assert r.stop() == []


# ---------------------------------------------------------------- start

def build():
	base = ['gcc', '-std=gnu99', '-O1', '-g', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined',
		'-fno-sanitize-recover=undefined', '-fno-omit-frame-pointer', SRC, '-o']
	fast = ['-D%s=%d' % x for x in FAST_DEF.items()]
	series = ['-D%s=%d' % x for x in dict(FAST_DEF, LEAVE_MIN_MS=300, WATCH_MS=900, QWATCH_MS=800, N_LONG=20, MAX_LEAVES=80).items()]
	for cmd in (base + [SERIES] + series, base + [SHIPPED], base + [FAST] + fast, base + [SMALL] + fast + ['-DMAX_LEAVES=4']):
		subprocess.run(cmd, check=True)


def reexec():
	"""into a network namespace of our own; returns when there is no way"""
	inner = [sys.executable, os.path.abspath(__file__)] + sys.argv[1:]
	# (sudo drops the environment)
	env = ['env', 'IGMP_NS=1', 'IGMP_BUILD=' + BUILD] + ['%s=%s' % (k, os.environ[k]) for k in ('CI', 'UCODE', 'LD_LIBRARY_PATH', 'PATH') if k in os.environ]
	ways = [['unshare', '-n']] if os.geteuid() == 0 else [['sudo', '-n', 'unshare', '-n'], ['unshare', '-Urn']]
	for w in ways:
		if not shutil.which(w[0]):
			continue
		probe = w + ['sh', '-c', 'ip link add p0 type veth peer name p1']
		if subprocess.run(probe, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL).returncode == 0:
			os.execvp(w[0], w + env + inner)


class Viewer:
	"""a decoder that watches G1 and answers the queries after d s (None = never)"""
	def __init__(self, rig, d=0.05):
		self.rig, self.d, self.on = rig, d, True
		rig.decoder(igmp(0x16, G1))
		self.t = threading.Thread(target=self.loop, daemon=True)
		self.t.start()
		time.sleep(0.5)

	def loop(self):
		s = raw_socket(self.rig.dev)
		s.settimeout(0.05)
		while self.on:
			try:
				f, typ = raw_recv(s)
			except (socket.timeout, OSError):
				continue
			if typ != 4 and f[12:14] == b'\x81\x00' and f[18 + 9] == 2 and f[18 + 24] == 0x11 and self.d is not None:
				time.sleep(self.d)
				self.rig.decoder(igmp(0x16, G1))
		s.close()

	def leave(self):
		self.d = None
		self.rig.decoder(igmp(0x17, G1), '224.0.0.2')

	def stop(self):
		self.on = False
		self.t.join()


def fault(tmp, case, *a, d=0.05, code=0, **opts):
	"""one failure by hand on a watched channel; the channel flows after it"""
	r = Rig(tmp, **opts)
	v = Viewer(r, d)
	p = subprocess.Popen(r.args('-F', case, '-o', r.out, *a), stderr=subprocess.PIPE, text=True)
	st = r.finish(p, code)
	v.stop()
	sent = r.stop()
	assert all(b - a > 0.68 for a, b in zip(r.leaves(), r.leaves()[1:]))
	assert st['leaves'] == len([s for s in sent if s[1] == 0x17]), st
	assert not sent or sent[-1][1] == 0x16 or st['fault']['flow'] or st['fault']['viewer_left'], st
	return st, st['fault'], sent


def t_fault_o1(tmp):
	"""the ISP asks, the decoder answers by itself, nothing stops"""
	st, f, sent = fault(tmp, 'o1')
	assert st['state'] == 'done' and [s[1] for s in sent] == [0x17], sent
	assert len(f['q']) == 1 and len(f['home']) == 1 and f['mr'] == 1000 and not f['cut'] and f['flow'] and f['own'] == -1, f
	near(f['home'][0] - f['q'][0], 40, 300, 'answer')
	near(f['t0'], time.time() - 30, time.time(), 'wall')


def t_fault_o1_deaf(tmp):
	"""an ISP that cuts all the same: the channel is asked for at the end"""
	st, f, sent = fault(tmp, 'o1', deaf=True)
	assert f['cut'] and f['flow'] and f['back_ms'] > f['cut_ms'], f
	assert [s[1] for s in sent] == [0x17, 0x16], sent


def t_fault_o2(tmp):
	st, f, sent = fault(tmp, 'o2:4')
	assert len(f['lv']) == 4 and len(f['q']) == 4 and len(f['home']) == 4 and not f['cut'], f


def t_fault_o3(tmp):
	"""nobody answers: cut after the second question, back at the end"""
	st, f, sent = fault(tmp, 'o3:5', d=None)
	assert f['cut'] and f['flow'] and not f['home'], f
	near(f['cut_ms'], 1900, 2500, 'cut')
	near(f['back_ms'], 4950, 5600, 'back')


def t_fault_o4(tmp):
	st, f, sent = fault(tmp, 'o4:500', d=None, n=1)
	assert not f['cut'] and [s[1] for s in sent] == [0x17, 0x16], f
	near(f['own'], 490, 700, 'answer')
	st, f, sent = fault(tmp, 'o4:1500', d=None, n=1)
	assert f['cut'] and f['flow'], f
	near(f['gap_ms'], 350, 900, 'gap')


def t_fault_o5(tmp):
	st, f, sent = fault(tmp, 'o5', '-G', G2)
	assert not f['cut'] and f['flow'] and 0 <= f['first_ms'] < 600, f
	assert [(s[1], s[2]) for s in sent] == [(0x16, G2), (0x17, G2)], sent


def t_fault_not_watched(tmp):
	"""nothing is sent for a channel that does not flow"""
	r = Rig(tmp)
	p = subprocess.Popen(r.args('-F', 'o1', '-o', r.out), stderr=subprocess.PIPE, text=True)
	assert r.finish(p, 7)['reason'] == 'not_flowing'
	assert r.stop() == []


def t_fault_viewer_leaves(tmp):
	"""the viewer switched away: over, and the channel is not asked for again"""
	r = Rig(tmp)
	v = Viewer(r, None)
	p = subprocess.Popen(r.args('-F', 'o3:30', '-o', r.out), stderr=subprocess.PIPE, text=True)
	r.wait('leave', lambda st: st['leaves'] == 1)
	v.leave()
	st = r.finish(p, 8)
	v.stop()
	assert st['reason'] == 'viewer_left' and [s[1] for s in r.stop()] == [0x17], st


def t_fault_stopped(tmp):
	"""stopped or killed in the middle: the channel comes back"""
	for sig in (signal.SIGTERM, signal.SIGKILL):
		r = Rig(tmp)
		v = Viewer(r, None)
		p = subprocess.Popen(r.args('-F', 'o3:30', '-o', r.out), stderr=subprocess.PIPE, text=True)
		r.wait('cut', lambda st: st.get('fault', {}).get('cut'))
		p.send_signal(sig)
		p.communicate(timeout=20)
		if sig == signal.SIGKILL:
			subprocess.run(r.args('-R'), check=True)
		v.stop()
		assert [s[1] for s in r.stop()] == [0x17, 0x16], r.sent


def t_fault_arguments(tmp):
	r = Rig(tmp)
	for a in (['-F', 'o6'], ['-F', 'o2:21'], ['-F', 'o2:0'], ['-F', 'o3:31'], ['-F', 'o4:3001'], ['-F', 'o1:2'], ['-F', 'o2'], ['-F', 'o3:5x'], ['-F', 'o5'],
			['-F', 'o1', '-L'], ['-F', 'o1', '-t', 'a1'], ['-R', '-L']):
		p = subprocess.run(r.args(*a, *([] if '-R' in a else ['-o', r.out])), capture_output=True, text=True)
		assert p.returncode == 2, (a, p.returncode, p.stderr)
	assert r.stop() == []


def main():
	if not os.environ.get('IGMP_NS'):
		build()
		sys.stdout.flush()
		reexec()
		print('igmp tests skipped: no network namespace can be made here')
		return 1 if os.environ.get('CI') else 0

	names = [n for n in globals() if n.startswith('t_') and (len(sys.argv) < 2 or n[2:] in sys.argv[1:])]
	failed, again = 0, []
	t0 = time.monotonic()
	with tempfile.TemporaryDirectory(dir=BUILD) as tmp:
		def one(n):
			t = time.monotonic()
			try:
				globals()[n](tmp)
				return n, None, time.monotonic() - t
			except Exception as e:
				import traceback
				return n, ''.join(traceback.format_exception(e)), time.monotonic() - t
		# mostly waiting: many at a time, even on two processors
		# (the longest first: the last one to end sets the time)
		names.sort(key=lambda n: not n.startswith('t_verdict'))
		with concurrent.futures.ThreadPoolExecutor(12) as ex:
			for f in concurrent.futures.as_completed([ex.submit(one, n) for n in names]):
				n, err, secs = f.result()
				print('%s %s (%.1f s)' % ('ok  ' if not err else 'FAIL', n[2:], secs))
				if err:
					again.append(n)
					print(err)
		# milliseconds are measured: one that failed among the others is run once
		# more with the machine to itself. A fault of the code fails there too
		for n in again:
			_, err, secs = one(n) if len(again) <= 3 else (n, 'too many failed', 0)
			print('%s, alone: %s (%.1f s)' % ('ok  ' if not err else 'FAIL', n[2:], secs))
			if err:
				failed += 1
				print(err)
		# operators of failed tests
		subprocess.run(['pkill', '-P', str(os.getpid())])
	print('%d tests, %d failed, %.0f s' % (len(names), failed, time.monotonic() - t0))
	return 1 if failed else 0


if __name__ == '__main__':
	if len(sys.argv) > 1 and sys.argv[1] == '--op':
		try:
			operator(sys.argv[2], json.loads(sys.argv[3]))
		except OSError:         # its port is gone (t_link)
			pass
	else:
		sys.exit(main())
