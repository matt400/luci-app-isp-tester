/*
 * isp-tester-loop - is it the router's port or what is behind it?
 * (part of luci-app-isp-tester)
 *
 *   isp-tester-loop -i DEV [-c]
 *
 * Puts the port's PHY into loopback for a moment (IEEE 802.3 register 0, bit
 * 14): what the router sends comes back to it before it reaches the cable. A
 * few frames of our own are sent and counted when they return. All back = the
 * CPU, the driver and the port work, the fault is behind the port. None back
 * means something only on a port where they do come back when the line is
 * healthy: not every PHY keeps its link to the CPU in this state. So the first
 * run belongs on a healthy line (the collector remembers it).
 *
 * The Internet and the TV stop for about 15 s. Only PHYs of the list below are
 * touched, every other one ends with "unsup" and nothing written. -c only says
 * whether the port could be tested.
 *
 * Taking it back does not depend on this process: a child holds the old
 * register value and writes it when the parent has ended, however it ended.
 *
 * Prints one JSON object: { res: back | lost | failed | unsup, sent, got,
 * phy, link (s until the link was back, -1 = it did not come back) }
 *
 * SPDX-License-Identifier: Apache-2.0
 */
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <arpa/inet.h>
#include <net/if.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <linux/if_ether.h>
#include <linux/if_packet.h>
#include <linux/mii.h>

/* (linux/sockios.h defines some of what musl's sys/ioctl.h has already) */
#ifndef SIOCGMIIPHY
#define SIOCGMIIPHY 0x8947
#define SIOCGMIIREG 0x8948
#define SIOCSMIIREG 0x8949
#endif

#define N_FRAMES  20
#define SETTLE_MS 1500        /* until the PHY loops (it wants 100 ms) */
#define HOLD_MAX  6           /* s in loopback at most, then the child acts */
#define LINK_MAX  20          /* s the link may take to come back */
#define ET_TEST   0x88b5      /* IEEE 802: local experimental */

static const struct { uint32_t id, mask; const char *name; } phys[] = {
	/* Maxlinear / Intel GPY211, GPY212, GPY24x: drivers/net/phy/mxl-gpy.c does
	 * its set_loopback by this same bit. (Not GPY115: with some of its
	 * firmware only a reset ends the loopback) */
	{ 0x67c9de00, 0xffffff00, "GPY21x" },
};

static int sk = -1;
static const char *dev;
static const char *fake;      /* tests: a file with 32 registers */

static int reg_io(int reg, int write, uint16_t *v)
{
	if (fake) {
		FILE *f = fopen(fake, "r+b");
		if (!f) return -1;
		fseek(f, reg * 2L, SEEK_SET);
		int ok = write ? fwrite(v, 2, 1, f) == 1 : fread(v, 2, 1, f) == 1;
		return fclose(f) == 0 && ok ? 0 : -1;
	}
	struct ifreq r;
	memset(&r, 0, sizeof(r));
	snprintf(r.ifr_name, sizeof(r.ifr_name), "%s", dev);
	struct mii_ioctl_data d;
	if (ioctl(sk, SIOCGMIIPHY, &r) < 0) return -1;
	memcpy(&d, &r.ifr_data, sizeof(d));
	d.reg_num = (uint16_t)reg;
	if (write) d.val_in = *v;
	memcpy(&r.ifr_data, &d, sizeof(d));
	if (ioctl(sk, write ? SIOCSMIIREG : SIOCGMIIREG, &r) < 0) return -1;
	memcpy(&d, &r.ifr_data, sizeof(d));
	if (!write) *v = d.val_out;
	return 0;
}

static double mono_now(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

static int carrier(void)
{
	char p[80], c = '0';
	snprintf(p, sizeof(p), "/sys/class/net/%s/carrier", dev);
	FILE *f = fopen(p, "re");
	if (!f) return 0;
	if (fread(&c, 1, 1, f) != 1) c = '0';
	fclose(f);
	return c == '1';
}

/* the register as it was; with autonegotiation the link is made anew, so the
 * other side and the kernel notice that the port is itself again */
static int put_back(uint16_t was)
{
	uint16_t v = was & (uint16_t)~BMCR_LOOPBACK, now = 0;
	for (int i = 0; i < 5; i++) {
		uint16_t w = (v & BMCR_ANENABLE) ? v | BMCR_ANRESTART : v;
		if (reg_io(MII_BMCR, 1, &w) == 0 && reg_io(MII_BMCR, 0, &now) == 0 && !(now & BMCR_LOOPBACK)) return 0;
		usleep(200000);
	}
	return -1;
}

static int say(const char *res, int sent, int got, const char *phy, double link)
{
	printf("{\"res\":\"%s\",\"sent\":%d,\"got\":%d,\"phy\":\"%s\",\"link\":%.1f}\n", res, sent, got, phy, link);
	fflush(stdout);
	return 0;
}

int main(int argc, char **argv)
{
	int c, only = 0;
	while ((c = getopt(argc, argv, "i:ch")) != -1) {
		if (c == 'i') dev = optarg;
		else if (c == 'c') only = 1;
		else { fprintf(stderr, "usage: isp-tester-loop -i DEV [-c]\n"); return 2; }
	}
	unsigned ifindex = dev && strlen(dev) < IFNAMSIZ ? if_nametoindex(dev) : 0;
	if (!ifindex) { fprintf(stderr, "no such device\n"); return 2; }
	fake = getenv("ISPT_FAKE_MII");
	sk = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
	uint16_t a = 0, b = 0, was = 0;
	const char *phy = NULL;
	if (sk >= 0 && reg_io(MII_PHYSID1, 0, &a) == 0 && reg_io(MII_PHYSID2, 0, &b) == 0)
		for (unsigned i = 0; i < sizeof(phys) / sizeof(phys[0]); i++)
			if (((((uint32_t)a << 16) | b) & phys[i].mask) == phys[i].id) phy = phys[i].name;
	if (!phy) return say("unsup", 0, 0, "", 0);
	if (only) return say("ok", 0, 0, phy, 0);
	if (!carrier() || reg_io(MII_BMCR, 0, &was) < 0 || (was & (BMCR_LOOPBACK | BMCR_PDOWN))) return say("failed", 0, 0, phy, 0);

	int fd = socket(AF_PACKET, SOCK_RAW | SOCK_CLOEXEC, 0);
	struct sockaddr_ll sll = { .sll_family = AF_PACKET, .sll_protocol = htons(ET_TEST), .sll_ifindex = (int)ifindex };
	struct ifreq r;
	memset(&r, 0, sizeof(r));
	snprintf(r.ifr_name, sizeof(r.ifr_name), "%s", dev);
	if (fd < 0 || bind(fd, (struct sockaddr *)&sll, sizeof(sll)) < 0 || ioctl(sk, SIOCGIFHWADDR, &r) < 0) return say("failed", 0, 0, phy, 0);

	/* the child first: it waits for a word that all is back, or for the end of
	 * this process, or for HOLD_MAX s */
	int pp[2];
	if (pipe(pp) < 0) return say("failed", 0, 0, phy, 0);
	pid_t kid = fork();
	if (kid < 0) return say("failed", 0, 0, phy, 0);
	if (kid == 0) {
		close(pp[1]);
		setsid();
		signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN); signal(SIGHUP, SIG_IGN); signal(SIGPIPE, SIG_IGN);
		prctl(PR_SET_NAME, "isp-loop-guard");
		struct pollfd p = { .fd = pp[0], .events = POLLIN };
		char ok = 0;
		if (poll(&p, 1, HOLD_MAX * 1000) > 0 && read(pp[0], &ok, 1) == 1 && ok == 'k') _exit(0);
		_exit(put_back(was) == 0 ? 0 : 1);
	}
	close(pp[0]);
	signal(SIGPIPE, SIG_IGN);

	uint16_t v = was | BMCR_LOOPBACK, now = 0;
	int sent = 0, got = 0, in = reg_io(MII_BMCR, 1, &v) == 0;
	if (in) {
		usleep(SETTLE_MS * 1000);
		in = reg_io(MII_BMCR, 0, &now) == 0 && (now & BMCR_LOOPBACK);
	}
	if (in) {
		uint8_t f[64] = { 0 }, in_f[128];
		uint32_t nonce = (uint32_t)getpid() ^ (uint32_t)time(NULL);
		/* to ourselves: should one leave the port after all, no device takes it */
		memcpy(f, r.ifr_hwaddr.sa_data, 6);
		memcpy(f + 6, r.ifr_hwaddr.sa_data, 6);
		f[12] = ET_TEST >> 8; f[13] = ET_TEST & 255;
		memcpy(f + 14, &nonce, 4);
		double end = mono_now() + 2;
		while (mono_now() < end) {
			if (sent < N_FRAMES) { f[18] = (uint8_t)sent; if (send(fd, f, sizeof(f), 0) == sizeof(f)) sent++; }
			struct pollfd p = { .fd = fd, .events = POLLIN };
			if (poll(&p, 1, 20) <= 0) continue;
			struct sockaddr_ll from;
			socklen_t fl = sizeof(from);
			ssize_t n;
			while ((n = recvfrom(fd, in_f, sizeof(in_f), MSG_DONTWAIT, (struct sockaddr *)&from, &fl)) > 0)
				if (from.sll_pkttype != PACKET_OUTGOING && n >= 19 && !memcmp(in_f + 14, &nonce, 4)) got++;
			if (got >= N_FRAMES) break;
		}
	}
	int back = put_back(was);
	/* (not told "k" when it could not: the child tries once more) */
	if (back == 0 && write(pp[1], "k", 1) != 1) back = -1;
	close(pp[1]);
	int st = 0;
	waitpid(kid, &st, 0);
	if (back < 0 && WIFEXITED(st) && WEXITSTATUS(st) == 0) back = 0;
	double t0 = mono_now(), link = -1;
	usleep(300000);
	while (mono_now() - t0 < LINK_MAX) {
		if (carrier()) { link = mono_now() - t0; break; }
		usleep(200000);
	}
	if (back < 0) fprintf(stderr, "the port could not be set back: restart the router\n");
	return say(!in || !sent ? "failed" : got * 2 >= sent ? "back" : "lost", sent, got, phy, link);
}
