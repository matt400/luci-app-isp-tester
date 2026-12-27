#!/usr/bin/env python3
"""Runs the test methods of unittest files side by side, each in a process of its
own. The collector's tests mostly wait in real time, each on its own simulated
router: one after the other they took 14 minutes.

    JOBS=16 python3 tests/par.py tests/collector/test_collector.py [more.py...]
"""
import importlib.util
import io
import multiprocessing
import os
import sys
import time
import unittest


def flat(suite):
	for t in suite:
		if isinstance(t, unittest.TestSuite):
			yield from flat(t)
		else:
			yield t


def one(i):
	out, t0 = io.StringIO(), time.monotonic()
	r = unittest.TextTestRunner(stream=out, verbosity=0).run(TESTS[i])
	why = '; '.join(sorted({w for _, w in r.skipped}))
	# (without the summary of a single test)
	text = '' if r.wasSuccessful() else out.getvalue().split('\n' + '-' * 70 + '\nRan ')[0]
	return i, r.wasSuccessful(), why, time.monotonic() - t0, text


TESTS = []


def main():
	for n, f in enumerate(sys.argv[1:]):
		name = os.path.splitext(os.path.basename(f))[0]
		sys.path.insert(0, os.path.dirname(os.path.abspath(f)))
		spec = importlib.util.spec_from_file_location(name, f)
		mod = sys.modules[name] = importlib.util.module_from_spec(spec)
		spec.loader.exec_module(mod)
		TESTS.extend(flat(unittest.defaultTestLoader.loadTestsFromModule(mod)))
	if not TESTS:
		print('no tests found')
		return 1
	jobs, t0, again, skipped = int(os.environ.get('JOBS') or 8 * (os.cpu_count() or 1)), time.monotonic(), [], 0
	# (forked: the tests are not loaded again; a new process for every test)
	with multiprocessing.get_context('fork').Pool(min(jobs, len(TESTS)), maxtasksperchild=1) as pool:
		for i, ok, why, secs, text in pool.imap_unordered(one, range(len(TESTS)), chunksize=1):
			print('%s %s (%.1f s)%s' % ('skip' if ok and why else 'ok  ' if ok else 'FAIL', TESTS[i].id(), secs, ' ' + why if why else ''), flush=True)
			skipped += bool(ok and why)
			if not ok:
				again.append(i)
				print(text, flush=True)
	# they measure real time: one that failed among the others is run once more
	# with the machine to itself. A fault of the code fails there too
	bad = []
	for i in again if len(again) <= 3 else []:
		with multiprocessing.get_context('fork').Pool(1) as pool:
			_, ok, _, secs, text = pool.apply(one, (i,))
		print('%s, alone: %s (%.1f s)' % ('ok  ' if ok else 'FAIL', TESTS[i].id(), secs), flush=True)
		if not ok:
			bad.append(i)
			print(text, flush=True)
	if len(again) > 3:
		bad = again
	print('%d tests, %d failed, %d skipped, %.0f s' % (len(TESTS), len(bad), skipped, time.monotonic() - t0))
	return 1 if bad else 0


if __name__ == '__main__':
	sys.exit(main())
