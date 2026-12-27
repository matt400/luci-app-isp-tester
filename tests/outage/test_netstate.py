#!/usr/bin/env python3
"""Is the router itself in order (lib/netstate.uc, lib/uplink.uc), on a real
bridge in a namespace: the port of the ISP found by its VLAN, a VLAN taken off
the port, a port blocked by STP, a gateway seen on a home port, a route left
behind, a firewall without NAT; and the picture of an outage
(outage-snap.uc): masked, and no longer than allowed.

    UCODE="ucode -L <modules>" python3 tests/outage/test_netstate.py

Needs root, ip, bridge and nft; skipped without them.
"""
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..'))
PKG = os.path.join(ROOT, 'root/usr/share/isp-tester')
UCODE = shlex.split(os.environ.get('UCODE', 'ucode'))
NS = 'ispn%d' % (os.getpid() % 10000)
GW, ISP, HOME = '02:00:00:00:00:01', '02:00:00:00:00:11', '02:00:00:00:00:22'


def sh(cmd, check=True):
	return subprocess.run(cmd, shell=True, check=check, capture_output=True, text=True).stdout


def able():
	if os.geteuid() or not all(shutil.which(x) for x in ('ip', 'bridge', 'nft')):
		return False
	r = [subprocess.run(c.replace('NS', NS + 't'), shell=True, capture_output=True).returncode for c in (
		'ip netns add NS && ip -n NS link add name b0 type bridge', 'ip -n NS link add name b1 type bridge vlan_filtering 1', 'ip netns del NS')]
	global REAL
	REAL = r[1] == 0
	return r[0] == 0


# a kernel whose bridge knows no VLANs: `bridge vlan show` is answered from a
# file then, the rest stays real (CI has a kernel that does)
REAL = True


@unittest.skipUnless(able(), 'needs root, a bridge, nft')
class TestNetstate(unittest.TestCase):

	def setUp(self):
		self.dir = tempfile.mkdtemp(prefix='ispt-ns-')
		n = 'ip -n %s ' % NS
		sh('ip netns add ' + NS)
		self.addCleanup(shutil.rmtree, self.dir, True)
		self.addCleanup(sh, 'ip netns del ' + NS, False)
		sh(n + 'link add name br-x type bridge' + (' vlan_filtering 1 vlan_default_pvid 0' if REAL else ''))
		self.vl = {}
		self.env = {}
		if not REAL:
			self.env['ISP_TESTER_BRIDGE'] = fake = os.path.join(self.dir, 'bridge')
			with open(fake, 'w') as f:
				f.write('#!/bin/sh\ncase "$*" in *"vlan show"*) cat %s/vlans ;; *) exec bridge "$@" ;; esac\n' % self.dir)
			os.chmod(fake, 0o755)
		for p, v in (('up0', (10, 20)), ('home0', (20, 30))):
			sh(n + 'link add %s type veth peer name %sf' % (p, p))
			sh(n + 'link set %s master br-x up' % p)
			sh(n + 'link set %sf up' % p)
			for x in v:
				self.vlan('add', p, x)
		if REAL:
			sh('bridge -n %s vlan add dev br-x vid 10 self' % NS)
		sh(n + 'link set br-x up')
		# (a kernel without VLAN devices: the name is all that is looked at)
		if subprocess.run(shlex.split(n + 'link add link br-x name br-x.10 type vlan id 10'), capture_output=True).returncode:
			sh(n + 'link add br-x.10 type veth peer name xf')
			sh(n + 'link set xf up')
		sh(n + 'link set br-x.10 up')
		sh(n + 'addr add 192.0.2.50/24 dev br-x.10')
		sh(n + 'neigh add 192.0.2.1 lladdr %s dev br-x.10' % GW)
		self.fw4 = os.path.join(self.dir, 'fw4')
		open(self.fw4, 'w').close()

	def vlan(self, what, port, vid):
		if REAL:
			sh('bridge -n %s vlan %s dev %s vid %d' % (NS, what, port, vid))
			return
		l = self.vl.setdefault(port, set())
		l.add(vid) if what == 'add' else l.discard(vid)
		with open(os.path.join(self.dir, 'vlans'), 'w') as f:
			json.dump([{'ifname': p, 'vlans': [{'vlan': v} for v in sorted(x)]} for p, x in self.vl.items()], f)

	def uc(self, code):
		f = os.path.join(self.dir, 't.uc')
		with open(f, 'w') as o:
			o.write("import { uplink_init, uplink_find, uplink_port, up } from '%s/lib/uplink.uc';\nimport { state_look, state_reset } from '%s/lib/netstate.uc';\n"
				"uplink_init({ cfg: { iptv: { upstream: '%s' } }, emit: () => 0, tv_there: () => false });\n%s" % (PKG, PKG, '', code))
		r = subprocess.run(['ip', 'netns', 'exec', NS, *UCODE, '-L', os.path.join(ROOT, 'tests/uc/stub/*.uc'), f], capture_output=True, text=True,
			env=dict(os.environ, ISP_TESTER_FW4=self.fw4, ISP_TESTER_VARDIR=self.dir, **self.env))
		self.assertEqual(r.returncode, 0, r.stderr)
		return json.loads(r.stdout)

	def look(self):
		return self.uc("let l = state_look({ port: 'up0', br: 'br-x', vid: 10, dev: 'br-x.10', ip: '192.0.2.50', gw: '192.0.2.1', busy: false });\nprintf('%J', l);")

	def test_the_port_of_a_wan_on_a_bridge_vlan(self):
		f = self.uc("printf('%J', [ uplink_find('br-x.10'), uplink_find('up0'), uplink_find('nothere') ]);")
		self.assertEqual((f[0]['dev'], f[0]['vid'], f[0]['br']), ('up0', 10, 'br-x'))
		self.assertEqual((f[1]['dev'], f[1]['br']), ('up0', None))
		self.assertEqual((f[2]['dev'], f[2]['why']), (None, 'gone'))

	def test_a_vlan_with_two_ports_is_not_guessed(self):
		self.vlan('add', 'home0', 10)
		# (both are plain network devices with nothing that tells them apart)
		self.assertEqual(self.uc("printf('%J', uplink_find('br-x.10'));")['why'], 'ambiguous')

	def test_all_in_order(self):
		sh("ip netns exec %s nft add table inet fw4" % NS)
		sh("ip netns exec %s nft add chain inet fw4 n '{ type nat hook postrouting priority 100; }'" % NS)
		sh("ip netns exec %s nft add rule inet fw4 n masquerade" % NS)
		l = self.look()
		self.assertEqual({k: l.get(k) for k in ('vlan_there', 'stp_block', 'port_ok', 'gw_lan', 'mac_dup', 'stale_route', 'fw', 'nat', 'gw_arp', 'filter_blocks')},
			{'vlan_there': True, 'stp_block': False, 'port_ok': True, 'gw_lan': False, 'mac_dup': False, 'stale_route': False, 'fw': True, 'nat': True, 'gw_arp': True, 'filter_blocks': False})

	def test_vlan_gone_from_the_port(self):
		self.vlan('del', 'up0', 10)
		l = self.look()
		self.assertEqual((l['vlan_there'], l['port_ok']), (False, False))

	def test_blocked_by_stp(self):
		# (with STP on, a port that comes up listens first and passes nothing)
		sh('ip -n %s link set br-x type bridge stp_state 1 forward_delay 3000' % NS)
		sh('ip -n %s link set up0 down; ip -n %s link set up0 up; sleep 0.3' % (NS, NS))
		l = self.look()
		self.assertEqual((l['stp_block'], l['port_ok']), (True, False))

	def test_gateway_on_a_home_port(self):
		sh('bridge -n %s fdb add %s dev home0 master dynamic%s' % (NS, GW, ' vlan 20' if REAL else ''))
		self.assertTrue(self.look()['gw_lan'])

	def test_route_left_behind(self):
		sh('ip -n %s route add 198.51.100.0/24 dev br-x.10 scope link' % NS)
		self.assertTrue(self.look()['stale_route'])

	def test_firewall(self):
		l = self.look()
		self.assertEqual((l['fw'], l['nat']), (False, False), 'no table fw4')
		sh('ip netns exec %s nft add table inet fw4' % NS)
		l = self.look()
		self.assertEqual((l['fw'], l['nat']), (True, False), 'a table without NAT')
		self.fw4 = ''
		l = self.look()
		self.assertEqual((l['fw'], l['nat']), (None, None), 'another firewall: not known')

	def test_filter_left_behind(self):
		sh('ip netns exec %s nft add table bridge isp_tester_t5' % NS)
		self.assertTrue(self.look()['filter_blocks'])

	def test_picture(self):
		spec, out = os.path.join(self.dir, 's.json'), os.path.join(self.dir, 'o.txt')
		with open(spec, 'w') as f:
			json.dump({'why': 'start', 'port': 'up0', 'dev': 'br-x.10', 'br': 'br-x', 'gw': '192.0.2.1', 'hosts': ['192.0.2.7'], 'iface': 'wan'}, f)
		for i in range(300):
			subprocess.run(['ip', '-n', NS, 'route', 'add', '198.51.%d.%d/32' % (100 + i // 250, i % 250), 'dev', 'br-x.10'])
		subprocess.run(['ip', 'netns', 'exec', NS, *UCODE, os.path.join(PKG, 'outage-snap.uc'), spec, out], check=True, env=dict(os.environ, ISP_TESTER_VARDIR=self.dir))
		with open(out) as f:
			t = f.read()
		self.assertLessEqual(len(t), 20100)
		for part in ('== ping', '== gateway in ARP', '== routes', '== bridge: VLANs', '== bridge: state', '== firewall', '== connections', '== counters', '== kernel'):
			self.assertIn(part, t)
		self.assertNotRegex(t, r'192\.0\.2|198\.51|02:00:00|br-x\.10')


if __name__ == '__main__':
	# (CI runs as a user that may use sudo)
	if os.geteuid() and subprocess.run(['sudo', '-n', 'true'], capture_output=True).returncode == 0:
		keep = [k for k in ('PATH', 'UCODE', 'LD_LIBRARY_PATH') if k in os.environ]
		os.execvp('sudo', ['sudo', '-n', 'env', *['%s=%s' % (k, os.environ[k]) for k in keep], sys.executable, *sys.argv])
	unittest.main(verbosity=2)
