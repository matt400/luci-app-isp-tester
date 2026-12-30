#!/usr/bin/env python3
"""Cases with a known truth: what does the tester make of them?

Every mistake that was put right leaves one here - a small capture (made here,
nothing of a real network in it) or a few entries of the timeline - with what
really happened. The table says how many faults are found, missed and made up,
before the last improvement and now (last.json); one number worse than there
fails - or --save it, and say why in the PR.

    TSMON=/path/to/isp-tester-tsmon python3 tests/cases/run.py
    ... --root DIR      judge another tree by the same cases
    ... --save          these are the numbers now, the old ones "before"
    ... --pack          write the captures into the package isp-tester-tsmon, for
                        the self-check on the router (tsmon/cases)
"""
import gzip
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..', '..'))
sys.path.insert(0, os.path.join(ROOT, 'tests/tsmon'))
import test_tsmon as T  # noqa: E402

LOST, NOTHING = 'loss', None


def flow(n=60, rtp=False, dt=0.001, t0=1000.0, change=None, **kw):
	"""n datagrams; change(list) = what happens to them on the way"""
	s = T.Stream(use_rtp=rtp, **kw)
	d = [s.datagram() for _ in range(n)]
	d = change(d) or d if change else d
	return [(t0 + i * dt, T.stream_frame(x)) for i, x in enumerate(d)]


def swap(a, b):
	def f(d):
		d.insert(b, d.pop(a))
	return f


def twice(d):
	d.insert(12, d[10])


def without(a, n):
	def f(d):
		del d[a:a + n]
	return f


def both(*fs):
	def f(d):
		for x in fs:
			x(d)
	return f


def zapped(back):
	"""away from the channel and back within 2 s; back = another decoder watches on"""
	s, fr, t = T.Stream(), [(999.0, T.igmp_report_v2())], 1000.0
	if back:
		fr.append((999.5, T.igmp_report_v2(mac=bytes.fromhex('020000000003'))))
	for i in range(100):
		if i == 50:
			fr += [(t, T.igmp_leave_v2()), (t + 1.6, T.igmp_report_v2())]
			t += 1.8
		fr.append((t, T.stream_frame(s.datagram(skip_ts=5 if i == 50 else 0))))
		t += 0.02
	return fr


def clocked(lose, at):
	"""a stream with PAT, PMT and PCR, lose datagrams missing"""
	got = []
	real, T.run = T.run, lambda fr, *a: got.append(fr)
	try:
		T.TestStream('test_nothing_lost_no_guess').clocked(lose, at=at, n=180)
	finally:
		T.run = real
	return got[0]


CAPTURES = [
	('a clean stream', flow(), NOTHING),
	('a clean stream, RTP', flow(rtp=True), NOTHING),
	('two datagrams change places', flow(change=swap(20, 21)), NOTHING),
	('two datagrams change places, RTP', flow(rtp=True, change=swap(20, 21)), NOTHING),
	('one comes three later', flow(change=swap(20, 23)), NOTHING),
	('one comes twice', flow(change=twice), NOTHING),
	('one comes twice, RTP', flow(rtp=True, change=twice), NOTHING),
	('a channel left and chosen again', zapped(False), NOTHING),
	('the same with another decoder watching on: a loss', zapped(True), LOST),
	('one datagram lost', flow(change=without(30, 1)), LOST),
	('two lost, RTP', flow(rtp=True, change=without(30, 2)), LOST),
	('a loss beside a change of order', flow(change=both(without(40, 2), swap(10, 11))), LOST),
	('16 datagrams lost, the counters stand where they stood', clocked(16, 101), LOST),
	('a clean stream with its clock', clocked(0, 101), NOTHING),
]


PACKED = os.path.join(ROOT, 'tsmon/cases')


def capture_bytes(frames):
	with tempfile.TemporaryDirectory() as d:
		p = os.path.join(d, 'c.pcap')
		T.write_pcap(p, frames)
		with open(p, 'rb') as f:
			return f.read()


def pack():
	os.makedirs(PACKED, exist_ok=True)
	index = []
	for i, (name, frames, truth) in enumerate(CAPTURES):
		index.append({'f': '%02d.pcap.gz' % (i + 1), 'name': name, 'truth': truth})
		with open(os.path.join(PACKED, index[-1]['f']), 'wb') as f:
			f.write(gzip.compress(capture_bytes(frames), 9, mtime=0))
	with open(os.path.join(PACKED, 'captures.json'), 'w') as f:
		f.write('[\n' + ',\n'.join('\t' + json.dumps(x) for x in index) + '\n]\n')


def packed_differ():
	"""what the router gets is what is judged here (unpacked: another zlib packs
	the same data in another way)"""
	try:
		with open(os.path.join(PACKED, 'captures.json')) as f:
			index = json.load(f)
	except (OSError, ValueError):
		return ['captures.json']
	bad = [] if [(x['name'], x['truth']) for x in index] == [(n, t) for n, _, t in CAPTURES] else ['captures.json']
	if sorted(os.listdir(PACKED)) != sorted([x['f'] for x in index] + ['captures.json']):
		bad.append('the files')
	for x, (_, frames, _) in zip(index, CAPTURES):
		try:
			with gzip.open(os.path.join(PACKED, x['f'])) as f:
				same = f.read() == capture_bytes(frames)
		except (OSError, EOFError):
			same = False
		if not same:
			bad.append(x['f'])
	return bad


def by_capture(tsmon, frames):
	with tempfile.TemporaryDirectory() as d:
		p = os.path.join(d, 'c.pcap')
		T.write_pcap(p, frames)
		j = json.loads(subprocess.run([tsmon, '-r', p, '-M', '-Q', '-g', '0'], capture_output=True, text=True, check=True).stdout)
	return LOST if any(g['cc'] or g['rtp_lost'] for g in j['groups']) or any(e['k'] in 'LS' for e in j.get('loss', [])) else NOTHING


def main():
	if '--pack' in sys.argv:
		return pack()
	root = sys.argv[sys.argv.index('--root') + 1] if '--root' in sys.argv else ROOT
	n = {'found': 0, 'missed': 0, 'false': 0}
	bad = []

	def judge(name, truth, got):
		k = 'false' if got != truth and got is not None else 'missed' if got != truth else 'found' if truth else None
		if k:
			n[k] += 1
		if k in ('missed', 'false'):
			bad.append('%s: %s (%s, really %s)' % (k, name, got or 'nobody', truth or 'nobody'))
	for name, frames, truth in CAPTURES:
		judge(name, truth, by_capture(os.environ['TSMON'], frames))
	for name, truth, got in json.loads(subprocess.run(['node', os.path.join(HERE, 'events.js'), root], capture_output=True, text=True, check=True).stdout):
		judge(name, truth, got)
	last = os.path.join(HERE, 'last.json')
	with open(last) as f:
		kept = json.load(f)
	if '--save' in sys.argv:
		kept = {'before': kept['now'], 'now': n}
		with open(last, 'w') as f:
			json.dump(kept, f)
			f.write('\n')
	rows = [('', 'before', 'now')] + [(k, kept['before'].get(k, 0), n[k]) for k in n]
	print('\n'.join('%-8s %8s %8s' % r for r in rows))
	print('\n'.join(bad))
	if os.environ.get('GITHUB_STEP_SUMMARY'):
		with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as f:
			f.write('### Cases with a known truth\n\n|  | before | now |\n|---|---|---|\n' + ''.join('| %s | %s | %s |\n' % r for r in rows[1:]) + '\n'.join([''] + ['- ' + b for b in bad]) + '\n')
	was = kept['now']
	worse = [k for k in n if (n[k] < was[k] if k == 'found' else n[k] > was[k])]
	if worse:
		print('worse than before: ' + ', '.join(worse))
	stale = packed_differ()
	if stale:
		print('tsmon/cases is not what the generator makes (run.py --pack): ' + ', '.join(stale))
	return 1 if worse or stale else 0


if __name__ == '__main__':
	sys.exit(main())
