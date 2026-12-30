#!/usr/bin/env python3
"""Cross-file checks: translations and event types.

  - every _('...') of the LuCI views is in the .pot template and translated
    in po/pl, with the same %s / %d in the same order (a swapped or missing
    one garbles the text or throws in String.format)
  - every event type the collector emits has a text in the web UI
    (overview.js) and in the notifications / syslog (lib/messages.uc)
  - the notifications have the same texts and placeholders in both languages
  - every ubus method the pages call is in the rpcd plugin and in the ACL
  - the proofs named in docs/REQUIREMENTS.md are there

    python3 tests/consistency/test_consistency.py
"""
import ast
import glob
import json
import os
import re
import unittest

ROOT = os.path.normpath(os.path.join(os.path.dirname(__file__), '..', '..'))
UC = os.path.join(ROOT, 'root/usr/share/isp-tester')
OVERVIEW = os.path.join(ROOT, 'htdocs/luci-static/resources/view/isp-tester/overview.js')

# emitted only as information, never shown on their own / notified
NO_MESSAGE = {'cleared', 'monitor_start'}


def read(p):
	with open(p, encoding='utf-8') as f:
		return f.read()


def js_unquote(lit):
	if lit[0] == '"':
		return ast.literal_eval(lit)
	body = lit[1:-1].replace("\\'", "'").replace('"', '\\"')
	return ast.literal_eval('"' + body + '"')


def ui_strings():
	out = {}
	for f in glob.glob(os.path.join(ROOT, 'htdocs/**/*.js'), recursive=True):
		for m in re.finditer(r"\bN?_\(\s*('(?:[^'\\\n]|\\.)*'|\"(?:[^\"\\\n]|\\.)*\")\s*[,)]", read(f)):
			out.setdefault(js_unquote(m.group(1)), os.path.relpath(f, ROOT))
	for f in glob.glob(os.path.join(ROOT, 'root/usr/share/luci/menu.d/*.json')):
		for node in json.loads(read(f)).values():
			if 'title' in node:
				out.setdefault(node['title'], os.path.relpath(f, ROOT))
	return out


def parse_po(path):
	entries, cur, key = {}, None, None
	for line in read(path).splitlines():
		m = re.match(r'^(msgctxt|msgid|msgid_plural|msgstr(?:\[\d+\])?) "(.*)"$', line)
		if m:
			key = m.group(1)
			if key == 'msgid':
				cur = {}
			cur[key] = ast.literal_eval('"' + m.group(2) + '"')
			if key.startswith('msgstr'):
				entries[cur['msgid']] = cur
		elif line.startswith('"') and cur is not None:
			cur[key] += ast.literal_eval(line)
	entries.pop('', None)
	return entries


def specs(s):
	return re.findall(r'%[-+ 0#]*\d*(?:\.\d+)?[dsfxXJhq]', s.replace('%%', ''))


def call_args(src, name):
	"""top-level argument texts of every name(...) call"""
	for m in re.finditer(r'\b' + name + r'\(', src):
		i, depth, args, cur, quote = m.end(), 0, [], '', None
		while i < len(src):
			c = src[i]
			if quote:
				cur += c
				if c == '\\':
					cur += src[i + 1]
					i += 1
				elif c == quote:
					quote = None
			elif c in '\'"`':
				quote = c
				cur += c
			elif c in '([{':
				depth += 1
				cur += c
			elif c in ')]}':
				if depth == 0:
					args.append(cur.strip())
					break
				depth -= 1
				cur += c
			elif c == ',' and depth == 0:
				args.append(cur.strip())
				cur = ''
			else:
				cur += c
			i += 1
		yield args


def emitted_types():
	"""event types given as literals to emit(lvl, area, src, TYPE, ...)"""
	types = set()
	files = [os.path.join(UC, 'collector.uc')] + glob.glob(os.path.join(UC, 'lib/*.uc'))
	for f in files:
		src = read(f)
		for args in call_args(src, 'emit'):
			if len(args) < 4:
				continue
			a = args[3]
			# 'x', or cond ? 'x' : 'y' (not the literals of the condition)
			lits = re.findall(r"^'([a-z][a-z0-9_]*)'$", a) or re.findall(r"[?:]\s*'([a-z][a-z0-9_]*)'", a)
			types.update(lits)
	return types


def js_cases(src, func_start):
	"""case labels of the switch in the function starting at func_start"""
	i = src.index(func_start)
	j = src.index('default:', i)
	return set(re.findall(r"case '([a-z0-9_]+)':", src[i:j]))


class TestTranslations(unittest.TestCase):

	@classmethod
	def setUpClass(cls):
		cls.ui = ui_strings()
		cls.pot = parse_po(os.path.join(ROOT, 'po/templates/isp-tester.pot'))
		cls.pl = parse_po(os.path.join(ROOT, 'po/pl/isp-tester.po'))

	def test_ui_strings_in_template(self):
		missing = sorted('%s (%s)' % (s, f) for s, f in self.ui.items() if s not in self.pot)
		self.assertEqual(missing, [], 'run the LuCI i18n scan (./build/i18n-scan.pl) and update the .pot')

	def test_template_has_no_stale_strings(self):
		stale = sorted(s for s in self.pot if s not in self.ui)
		self.assertEqual(stale, [])

	def test_polish_complete(self):
		missing = sorted(s for s in self.pot if not self.pl.get(s, {}).get('msgstr'))
		self.assertEqual(missing, [])

	def test_polish_same_placeholders(self):
		bad = ['%r -> %r' % (k, v['msgstr']) for k, v in self.pl.items()
			if v.get('msgstr') and specs(k) != specs(v['msgstr'])]
		self.assertEqual(bad, [])

	def test_every_text_can_be_scanned(self):
		"""_(...) of anything but one literal is never translated, and
		the checks above do not see it"""
		bad = []
		for f in glob.glob(os.path.join(ROOT, 'htdocs/**/*.js'), recursive=True):
			src = read(f)
			for m in re.finditer(r"(?<![\w.$])N?_\((?!\))", src):
				if not re.match(r"\s*('(?:[^'\\\n]|\\.)*'|\"(?:[^\"\\\n]|\\.)*\")\s*\)", src[m.end():]):
					bad.append('%s: %s' % (os.path.relpath(f, ROOT), src[m.start():m.start() + 60]))
		self.assertEqual(bad, [])

	def test_no_duplicates(self):
		for f in ('po/templates/isp-tester.pot', 'po/pl/isp-tester.po'):
			ids = re.findall(r'^msgid (".*")$', read(os.path.join(ROOT, f)), re.M)
			self.assertEqual(sorted(i for i in set(ids) if ids.count(i) > 1), [], f)


class TestRpc(unittest.TestCase):

	def test_methods(self):
		src = read(os.path.join(ROOT, 'root/usr/share/rpcd/ucode/luci.isp_tester'))
		have = set(re.findall(r'^\t\t([a-z_]+): \{$', src[src.index("'luci.isp_tester': {"):], re.M))
		acl = json.loads(read(os.path.join(ROOT, 'root/usr/share/rpcd/acl.d/luci-app-isp-tester.json')))['luci-app-isp-tester']
		allowed = acl['read']['ubus']['luci.isp_tester'] + acl['write']['ubus']['luci.isp_tester']
		called = set()
		for f in glob.glob(os.path.join(ROOT, 'htdocs/**/*.js'), recursive=True):
			called |= set(re.findall(r"object: 'luci\.isp_tester',\s*method: '([a-z_]+)'", read(f)))
		self.assertGreater(len(called), 10)
		self.assertEqual(sorted(called - have), [], 'not in the rpcd plugin')
		self.assertEqual(sorted(allowed), sorted(have), 'the ACL and the rpcd plugin')
		# the settings hold the bot's token, the address for ntfy and the shared key
		self.assertNotIn('uci', acl['read'])
		self.assertEqual(acl['write']['uci'], {'isp_tester': ['read', 'write']})


class TestEventTypes(unittest.TestCase):

	@classmethod
	def setUpClass(cls):
		cls.types = emitted_types()
		msg = read(os.path.join(UC, 'lib/messages.uc'))
		en = msg[msg.index('en: {'):msg.index('pl: {')]
		cls.msg = set(re.findall(r'\b([a-z][a-z0-9_]*):\s*\'', en))
		pl = msg[msg.index('pl: {'):]
		pl = pl[:pl.index('\n};')]
		cls.en, cls.pl = (dict(re.findall(r"\b([a-z][a-z0-9_]*):\s*'((?:[^'\\]|\\.)*)'", x)) for x in (en, pl))

	def test_found_the_emits(self):
		self.assertGreater(len(self.types), 50)

	def test_every_type_has_a_ui_text(self):
		src = read(OVERVIEW)
		ui = js_cases(src, "case 'monitor_start':")
		self.assertEqual(sorted(self.types - ui), [])

	def test_every_type_has_a_message(self):
		self.assertEqual(sorted(self.types - self.msg - NO_MESSAGE), [])

	def test_messages_in_both_languages(self):
		self.assertGreater(len(self.en), 50)
		self.assertEqual(sorted(set(self.en) ^ set(self.pl)), [])
		self.assertEqual([k for k in self.en if specs(self.en[k]) != specs(self.pl[k])], [])


class TestRequirements(unittest.TestCase):

	def test_every_proof_is_there(self):
		doc = read(os.path.join(ROOT, 'docs/REQUIREMENTS.md'))
		rows = re.findall(r'^\| R(\d+) \| (.+?) \| (.+?) \| (.*?) \|$', doc, re.M)
		self.assertEqual([int(r[0]) for r in rows], list(range(1, doc.count('\n| R') + 1)))
		self.assertGreater(len(rows), 40)
		jobs = read(os.path.join(UC, 'selfcheck.uc'))
		checks = set(re.findall(r"'(\w+)'", ' '.join(re.findall(r'ids: \[ (.*?) \]', jobs)))) | {'who'}
		shown = set(re.findall(r"^\t\[ '(?:run|measure|judge)', '(\w+)'", read(os.path.join(ROOT, 'htdocs/luci-static/resources/isp_tester/selftest.js')), re.M))
		self.assertEqual(shown, checks, 'the checks of the router and those the page shows')
		bad = []
		for n, _, _, proof in rows:
			for p in proof.split('; '):
				m = re.match(r'(tests/[\w./-]+)(?:: (.+))?$', p)
				if p in ('manual', 'unverified'):
					continue
				if p.startswith('check '):
					ok = p[6:] in checks
				elif m and os.path.isfile(os.path.join(ROOT, m.group(1))):
					ok = not m.group(2) or m.group(2) in read(os.path.join(ROOT, m.group(1))).replace("\\'", "'")
				else:
					ok = False
				if not ok:
					bad.append('R%s: %s' % (n, p))
		self.assertEqual(bad, [])


if __name__ == '__main__':
	unittest.main(verbosity=2)
