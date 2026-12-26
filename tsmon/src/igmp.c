/*
 * isp-tester-igmp - how does the ISP react to IGMP leaves and answers?
 * (part of luci-app-isp-tester)
 *
 *   isp-tester-igmp -i DEV -v VID -g GROUP [-G GROUP2] [-s SRCIP] -t LIST -o STATUS.json -S STAMPFILE
 *   isp-tester-igmp -i DEV -v VID -g GROUP [-G GROUP2] [-s SRCIP] -L -S STAMPFILE
 *   isp-tester-igmp -i DEV -v VID -g GROUP [-G GROUP2] [-s SRCIP] -F CASE -o STATUS.json -S STAMPFILE
 *   isp-tester-igmp -i DEV -v VID -g GROUP [-s SRCIP] -R -S STAMPFILE
 *
 * tsmon only listens; this one asks. It joins and leaves a TEST channel that
 * nobody at home watches, as one or two viewers would, and measures what the
 * ISP does: when it asks "anyone still watching?" (IGMPv2 group-specific
 * query), how long it waits for the answer, and whether it cuts the channel
 * although the answer was sent. -L only sends the leave(s), to clean up after
 * a test process that was killed.
 *
 * A packet socket directly on the uplink port DEV is used, so our frames
 * bypass the bridge (and its IGMP snooping) and arriving ones are seen before
 * it. VID 0 = the channel comes without a tag. Only two kinds of frames can
 * be sent (see send_igmp): an IGMPv2 report and a leave, both for the test
 * channel. Never a query: a second querier on the ISP's VLAN could win the
 * election and stop the ISP's own.
 *
 * -F is the other way round: a failure brought about by hand, on the channel
 * somebody at home IS watching (it must be flowing, the tests above refuse
 * that). CASE: "o1" the ISP is made to ask about it (one leave, the decoder
 * answers by itself), "o2:N" N such questions, "o3:SEC" nobody answers for SEC
 * s (the caller keeps the decoders' answers back), "o4:MS" the only answer is
 * ours, MS after the question, "o5" GROUP2 is asked for beside it. The watched
 * channel is never left for good: however the run ends, it is asked for again
 * unless it flows or the viewer has left it. -R does only that, to clean up
 * after a process that was killed.
 *
 * The limits below protect the ISP's equipment (and the user from a port
 * block); they are compiled in, no option changes them.
 *
 * STATUS.json holds raw measurements only, the verdicts are made elsewhere.
 *
 * SIGTERM = stop, SIGUSR1 / SIGUSR2 = a decoder took GROUP / GROUP2 (also seen
 * here from its report); "took" in the status = which, as bits 1 / 2.
 *
 * Exit: 0 done, 1 error, 2 bad arguments, 3 a decoder took the channel,
 * 4 limit (cooldown, busy), 5 stopped, 6 the channel was already flowing (with
 * -F, -R: 7 the watched channel does not flow, 8 the viewer has left it).
 *
 * SPDX-License-Identifier: Apache-2.0
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <arpa/inet.h>
#include <net/if.h>
#include <net/if_arp.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <linux/ethtool.h>
#include <linux/filter.h>
#include <linux/if_ether.h>
#include <linux/if_packet.h>

#ifndef SIOCETHTOOL              /* <linux/sockios.h> clashes with musl's <sys/ioctl.h> */
#define SIOCETHTOOL 0x8946
#endif

/* limits; #ifndef only so that a test build can shorten them */
#ifndef LEAVE_MIN_MS
#define LEAVE_MIN_MS  2000       /* between any two leaves, also of two runs */
#endif
#ifndef MAX_LEAVES
#define MAX_LEAVES    80         /* per run, the last clean-up leave included */
#endif
#ifndef FULL_LEAVES
#define FULL_LEAVES   40         /* a run that plans more counts as a full set... */
#endif
#ifndef FULL_EVERY_MS
#define FULL_EVERY_MS 1800000    /* ...and of those one per 30 min is allowed */
#endif
/* timing of the measurement */
#ifndef CUT_MS
#define CUT_MS        500        /* no data for this long = the channel was cut */
#endif
#ifndef LISTEN_MS
#define LISTEN_MS     1500       /* before asking: does it flow already? */
#endif
#ifndef JOIN_MS
#define JOIN_MS       5000       /* how long a report may take to bring data... */
#endif
#ifndef JOIN_AGAIN_MS
#define JOIN_AGAIN_MS 2000       /* ...repeated once after this (it may get lost) */
#endif
#ifndef HOLD_MS
#define HOLD_MS       1000       /* data must flow this long before a leave */
#endif
#ifndef PAIR_MS
#define PAIR_MS       300        /* from the second viewer's report to the first one's leave */
#endif
#ifndef WATCH_MS
#define WATCH_MS      4000       /* watched after a leave, at least */
#endif
#ifndef QWATCH_MS
#define QWATCH_MS     2500       /* watched after the last query, at least */
#endif
#ifndef STOP_MS
#define STOP_MS       10000      /* how long a cut is waited for after a leave */
#endif
#ifndef BACK_MS
#define BACK_MS       5000       /* a9: watched after coming back */
#endif
#ifndef A8_LIMIT_MS
#define A8_LIMIT_MS   360000
#endif
#ifndef A10_MS
#define A10_MS        10000
#endif
#ifndef N_CYC
#define N_CYC         5          /* repeats of a1, a2 */
#endif
#ifndef N_LONG
#define N_LONG        20         /* repeats of a6, a11 */
#endif

/* a failure by hand (-F) */
#ifndef FAULT_WATCH_MS
#define FAULT_WATCH_MS 10000     /* watched after the last leave */
#endif
#ifndef FAULT_GAP_MS
#define FAULT_GAP_MS  2200       /* o2: between two leaves (>= LEAVE_MIN_MS) */
#endif
#define FAULT_N_MAX   20         /* o2: questions */
#define FAULT_S_MAX   30         /* o3: s without an answer */
#define FAULT_MS_MAX  3000       /* o4: ms until the answer */

#define QMAX      32             /* queries listed per run */
#define SNAP_IGMP 2048

enum { X_DONE, X_ERROR, X_USAGE, X_DECODER, X_LIMIT, X_STOPPED, X_FLOWING, X_NOT_FLOWING, X_VIEWER };

/* ------------------------------------------------------------ state */

static const char *dev, *out, *stamp_path;
static int fd = -1, sfd = -1, vid = -1;
static unsigned ifindex;
static uint8_t mac[6];
static uint32_t srcip;
static int ngrp;                 /* 1, or 2 with -G */

/* the channel(s): 0 = GROUP, 1 = GROUP2. All times are CLOCK_BOOTTIME s */
static struct stream {
	uint32_t addr;
	int held;                /* we have asked for it: the ISP waits for our leave */
	double t_last, t_flow;   /* last datagram; first one after the last cut; 0 = none */
	double t_mark, t_after;  /* first datagram after t_mark, 0 = none yet */
	double gen_due;          /* answer to a general query planned for then, 0 = none */
	/* the watched window */
	int w_on, w_cut;
	double w_gap, w_last, w_back;   /* longest pause; before the cut; first after it */
	double l_from, l_to;     /* the longest cut that is over: its two ends */
	uint64_t bytes;
} grp[2];

/* the scripted step: a leave and what is answered to the queries after it */
static struct {
	int on;
	int back;                /* a9: the viewer is back, every query is answered */
	double t0;               /* the leave */
	double q[QMAX];
	int nq, mr;
	struct { int qi, ms, sent; double due; } plan[3];
	int np;
	double ans[3];
	int nans;
} st;

/* a8: the general queries and since when they stay unanswered */
static int mute;
static double gq_t[QMAX];
static int gq_n;

static double t_leave;           /* the last leave, also of a run before; 0 = none known */
static double t_full;            /* the last full set */
static unsigned n_leaves, n_reports, n_foreign, n_gq, kbps;
static int planned, ever_data, drained;
static int ending;               /* 1 = the last leaves are being sent, 2 = watching the end */
static int end_left, end_stopped = -1;
static time_t wall0;
static pid_t parent;
static sigset_t wait_mask;
static volatile sig_atomic_t sig_term, sig_decoder;   /* sig_decoder: bit 0 / 1 = GROUP / GROUP2 */
static int took;                 /* the channels a decoder took, the same bits */

/* -F: the case (1-5, 0 = none), its number, and what came of it. The answers
 * are the decoders' own reports seen on the port (home) or ours */
static struct {
	int c, n;
	double t0, wall;         /* the first leave (o5: the request) */
	double lv[FAULT_N_MAX], q[2 * QMAX], home[QMAX];
	int nlv, nq, mr, nhome;
	int viewer;              /* 1 = the last message of a decoder was a leave */
	int own;                 /* o4: ms from the question to our answer, -1 = none */
	int first_ms, asked;     /* o5: the second channel */
} fl;

enum { A1 = 1, A2, A3, A4, A5, A6, A7, A8, A9, A10, A11, A_N };
static struct test {
	int want, n, runs;
	int leaves, est_ms;      /* per run */
	char *js;                /* the finished runs, JSON objects with commas */
	size_t len;
} tests[A_N] = {
	[A1]  = { .n = N_CYC,  .leaves = 1, .est_ms = HOLD_MS + 2600 },
	[A2]  = { .n = N_CYC,  .leaves = 1, .est_ms = HOLD_MS + 2600 },
	[A3]  = { .n = 3,      .leaves = 1, .est_ms = WATCH_MS + PAIR_MS },
	[A4]  = { .n = 5,      .leaves = 1, .est_ms = WATCH_MS + PAIR_MS + HOLD_MS / 2 },
	[A5]  = { .n = 1,      .leaves = 1, .est_ms = WATCH_MS + PAIR_MS },
	[A6]  = { .n = N_LONG, .leaves = 1, .est_ms = WATCH_MS + PAIR_MS },
	[A7]  = { .n = 3,      .leaves = 1, .est_ms = HOLD_MS + 2600 },
	[A8]  = { .n = 1,      .leaves = 0, .est_ms = A8_LIMIT_MS },
	[A9]  = { .n = 5,      .leaves = 1, .est_ms = BACK_MS + 2400 },
	[A10] = { .n = 1,      .leaves = 1, .est_ms = A10_MS },
	[A11] = { .n = N_LONG, .leaves = 1, .est_ms = WATCH_MS + PAIR_MS },
};
static int cur, cur_i;           /* the test being run, 0 = none */
static double cur_t0;
static long est_total, est_done; /* ms */

__attribute__((noreturn)) static void end_run(const char *state, const char *reason, int code, int leave);
static void fault_back(void);
static void taken(int bits);

__attribute__((noreturn, format(printf, 2, 3)))
static void die(int code, const char *fmt, ...)
{
	va_list ap;
	fprintf(stderr, "isp-tester-igmp: ");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	exit(code);
}

static double clk(clockid_t c)
{
	struct timespec ts;
	clock_gettime(c, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static double now_s(void) { return clk(CLOCK_BOOTTIME); }
static int ms_of(double s) { return s <= 0 ? 0 : (int)(s * 1000 + 0.5); }

/* ------------------------------------------------------------ stamp file */

/*
 * "BOOT_ID LAST_LEAVE_MS LAST_FULL_MS": keeps the limits over runs. Boot time
 * counts from 0 after a reboot, so a stamp of another boot says nothing (and
 * one from the future neither); both are taken as "never".
 */
static char boot_id[40];

static int stamp_write(void)
{
	char b[128];
	int n = snprintf(b, sizeof(b), "%s %.0f %.0f\n", boot_id, t_leave * 1000, t_full * 1000);
	if (pwrite(sfd, b, n, 0) != n) return -1;
	return ftruncate(sfd, n);
}

/* 0 = the file is ours (locked until the process ends), -1 = in use */
static int stamp_open(void)
{
	char b[128], id[40];
	double leave_ms, full_ms, now = now_s() * 1000;
	FILE *f = fopen("/proc/sys/kernel/random/boot_id", "r");
	if (!f || fscanf(f, "%39s", boot_id) != 1) strcpy(boot_id, "-");
	if (f) fclose(f);

	sfd = open(stamp_path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
	if (sfd < 0) die(X_ERROR, "%s: %s", stamp_path, strerror(errno));
	/* a process just killed needs a moment to let go of it */
	for (int i = 0; flock(sfd, LOCK_EX | LOCK_NB) < 0; i++) {
		if (i >= 10) return -1;
		usleep(50000);
	}
	ssize_t n = pread(sfd, b, sizeof(b) - 1, 0);
	b[n > 0 ? n : 0] = 0;
	if (sscanf(b, "%39s %lf %lf", id, &leave_ms, &full_ms) == 3 && !strcmp(id, boot_id)) {
		if (leave_ms > 0 && leave_ms <= now) t_leave = leave_ms / 1000;
		if (full_ms > 0 && full_ms <= now) t_full = full_ms / 1000;
	}
	/* without a stamp the limits would not hold: find out before sending */
	if (stamp_write() < 0) die(X_ERROR, "%s: cannot write", stamp_path);
	return 0;
}

/* ------------------------------------------------------------ status */

__attribute__((format(printf, 2, 3)))
static void js_add(struct test *t, const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(NULL, 0, fmt, ap);
	va_end(ap);
	char *p = realloc(t->js, t->len + n + 1);
	if (!p) die(X_ERROR, "out of memory");
	t->js = p;
	va_start(ap, fmt);
	vsnprintf(p + t->len, n + 1, fmt, ap);
	va_end(ap);
	t->len += n;
}

/* a new run object, closed by run_done() */
static struct test *run_new(int a)
{
	struct test *t = &tests[a];
	js_add(t, t->runs ? ",{" : "{");
	return t;
}

static void run_done(struct test *t)
{
	js_add(t, "}");
	t->runs++;
}

static void js_key(struct test *t, const char *key)
{
	js_add(t, "%s\"%s\":", t->js[t->len - 1] == '{' ? "" : ",", key);
}

static void js_int(struct test *t, const char *key, int known, int v)
{
	js_key(t, key);
	if (known) js_add(t, "%d", v); else js_add(t, "null");
}

/* a time as whole ms, or null */
static void js_ms(struct test *t, const char *key, int known, double s)
{
	js_int(t, key, known, known ? ms_of(s) : 0);
}

static void js_bool(struct test *t, const char *key, int v)
{
	js_key(t, key);
	js_add(t, v ? "true" : "false");
}

/* the times v[] as ms counted from t0 */
static void js_times(struct test *t, const char *key, const double *v, int n, double t0)
{
	js_key(t, key);
	js_add(t, "[");
	for (int i = 0; i < n; i++) js_add(t, "%s%d", i ? "," : "", ms_of(v[i] - t0));
	js_add(t, "]");
}

static int flowing(const struct stream *s);

static int status_write(const char *state, const char *reason, int wait)
{
	static char tmp[PATH_MAX];
	if (!out) return 0;
	if (snprintf(tmp, sizeof(tmp), "%s.tmp", out) >= (int)sizeof(tmp)) return -1;
	FILE *o = fopen(tmp, "we");
	if (!o) return -1;

	/* progress by the expected times, within a run by the clock */
	long done = est_done;
	if (cur) {
		long in = (long)((now_s() - cur_t0) * 1000);
		done += in < tests[cur].est_ms ? in : tests[cur].est_ms;
	}
	int over = strcmp(state, "running") != 0;
	int pct = !strcmp(state, "done") ? 100 : est_total ? (int)(done * 100 / est_total) : 0;
	if (!over && pct > 99) pct = 99;
	long left = over || done >= est_total ? 0 : (est_total - done + 999) / 1000;

	fprintf(o, "{\"v\":1,\"state\":\"%s\",\"reason\":", state);
	if (reason) fprintf(o, "\"%s\"", reason); else fputs("null", o);
	if (wait) fprintf(o, ",\"wait\":%d", wait);
	fprintf(o, ",\"pid\":%d,\"ts\":%lld,\"upd\":%lld,\"leaves\":%u,\"reports\":%u,\"foreign_q\":%u,\"gq\":%u,\"kbps\":%u,\"cur\":",
		(int)getpid(), (long long)wall0, (long long)time(NULL), n_leaves, n_reports, n_foreign, n_gq, kbps);
	if (cur && !over) fprintf(o, "{\"t\":\"a%d\",\"i\":%d,\"n\":%d}", cur, cur_i, tests[cur].n);
	else fputs("null", o);
	fprintf(o, ",\"pct\":%d,\"left\":%ld,\"tests\":{", pct, left);
	int k = 0;
	for (int a = A1; a < A_N; a++) {
		struct test *t = &tests[a];
		if (!t->runs) continue;
		fprintf(o, "%s\"a%d\":{\"n\":%d,\"runs\":[%s]}", k++ ? "," : "", a, t->n, t->js);
	}
	if (fl.c) {
		struct stream *s = &grp[0];
#define FT(x) (ms_of((x) - fl.t0) * ((x) >= fl.t0))
		fprintf(o, "},\"fault\":{\"c\":\"o%d\",\"n\":%d,\"t0\":%.3f,\"mr\":%d,\"flow\":%s,\"viewer_left\":%s", fl.c, fl.n, fl.wall, fl.mr,
			flowing(s) ? "true" : "false", fl.viewer ? "true" : "false");
		fputs(",\"lv\":[", o);
		for (int i = 0; i < fl.nlv; i++) fprintf(o, "%s%d", i ? "," : "", FT(fl.lv[i]));
		fputs("],\"q\":[", o);
		for (int i = 0; i < fl.nq; i++) fprintf(o, "%s%d", i ? "," : "", FT(fl.q[i]));
		fputs("],\"home\":[", o);
		for (int i = 0, m = 0; i < fl.nhome; i++) if (fl.t0 && fl.home[i] >= fl.t0) fprintf(o, "%s%d", m++ ? "," : "", FT(fl.home[i]));
		fprintf(o, "],\"own\":%d,\"cut\":%s,\"gap_ms\":%d", fl.own, s->w_cut ? "true" : "false", ms_of(s->w_gap));
		/* the longest one: a hiccup of half a second is not what was brought about */
		if (s->w_cut && s->t_last && now_s() - s->t_last >= CUT_MS / 1000.0 && now_s() - s->t_last > s->l_to - s->l_from)
			fprintf(o, ",\"cut_ms\":%d", FT(s->t_last));
		else if (s->w_cut && s->l_to > 0) fprintf(o, ",\"cut_ms\":%d,\"back_ms\":%d", FT(s->l_from), FT(s->l_to));
		else if (s->w_cut) fprintf(o, ",\"cut_ms\":%d", FT(s->w_last));
		if (fl.c == 5) fprintf(o, ",\"first_ms\":%d", fl.first_ms);
#undef FT
	}
	fprintf(o, "},\"took\":%d,\"ended\":{\"left\":%s,\"stopped\":%s}}\n", took, end_left ? "true" : "false",
		end_stopped < 0 ? "null" : end_stopped ? "true" : "false");
	int bad = ferror(o);
	if (fclose(o) != 0 || bad) { unlink(tmp); return -1; }
	return rename(tmp, out);
}

/* ------------------------------------------------------------ sending */

static void put16(uint8_t *p, unsigned v) { p[0] = v >> 8; p[1] = v & 255; }
static unsigned be16(const uint8_t *p) { return (p[0] << 8) | p[1]; }

static unsigned csum(const uint8_t *p, int n)
{
	uint32_t s = 0;
	for (int i = 0; i + 1 < n; i += 2) s += be16(p + i);
	if (n & 1) s += p[n - 1] << 8;
	while (s >> 16) s = (s & 0xffff) + (s >> 16);
	return ~s & 0xffff;
}

/* the only place that sends: a membership report for the channel, or (leave)
 * a leave for it. Returns the time just before it went out */
static double send_igmp(struct stream *s, int leave)
{
	uint8_t f[60];
	uint32_t dst = leave ? htonl(0xe0000002) : s->addr;
	const uint8_t *d = (const uint8_t *)&dst;
	int p = 12;

	memset(f, 0, sizeof(f));         /* also the padding to the shortest frame */
	f[0] = 0x01; f[2] = 0x5e; f[3] = d[1] & 0x7f; f[4] = d[2]; f[5] = d[3];
	memcpy(f + 6, mac, 6);
	if (vid) { put16(f + p, ETH_P_8021Q); put16(f + p + 2, vid); p += 4; }
	put16(f + p, ETH_P_IP);
	uint8_t *ip = f + p + 2, *ig = ip + 24;
	ip[0] = 0x46;                    /* 24 bytes: with the Router Alert option */
	ip[1] = 0xc0;                    /* as the kernel's own IGMP: internetwork control */
	put16(ip + 2, 32);
	put16(ip + 6, 0x4000);           /* don't fragment */
	ip[8] = 1;
	ip[9] = IPPROTO_IGMP;
	memcpy(ip + 12, &srcip, 4);
	memcpy(ip + 16, &dst, 4);
	ip[20] = 0x94; ip[21] = 4;
	put16(ip + 10, csum(ip, 24));
	ig[0] = leave ? 0x17 : 0x16;
	memcpy(ig + 4, &s->addr, 4);
	put16(ig + 2, csum(ig, 8));

	struct sockaddr_ll to = { .sll_family = AF_PACKET, .sll_ifindex = ifindex, .sll_halen = 6,
		.sll_protocol = htons(vid ? ETH_P_8021Q : ETH_P_IP) };
	memcpy(to.sll_addr, f, 6);
	double t = now_s();
	for (int i = 0; sendto(fd, f, sizeof(f), 0, (struct sockaddr *)&to, sizeof(to)) < 0; i++) {
		int e = errno;
		/* a full queue passes, once in a while */
		if ((e == ENOBUFS || e == EAGAIN || e == EINTR) && i < 5) { usleep(5000); t = now_s(); continue; }
		int down = e == ENETDOWN || e == ENXIO || e == ENODEV;
		/* (the channel may still be held: a last leave is tried, once) */
		end_run("error", down ? "link" : "send", X_ERROR, !down);
	}
	if (leave) n_leaves++; else n_reports++;
	return t;
}

static double send_report(struct stream *s)
{
	/* held before it is sent: a stop right after it must not forget the leave */
	s->held = 1;
	s->gen_due = 0;
	return send_igmp(s, 0);
}

static void pump(double until);

/* until LEAVE_MIN_MS (+ 10 for the clock's rounding) after the last leave */
static void leave_wait(void)
{
	double ok = t_leave ? t_leave + (LEAVE_MIN_MS + 10) / 1000.0 : 0;
	/* at least once: a decoder's report may be waiting in the queue */
	do pump(ok); while (now_s() < ok);
}

/* a leave, not sooner than allowed; still_held = the other viewer stays.
 * Returns when it was really sent */
static double send_leave(struct stream *s, int still_held)
{
	/* the last place is kept for the leave that ends the run (planned so) */
	if (n_leaves + (ending ? 0 : 1) >= MAX_LEAVES) {
		if (ending) return now_s();
		end_run("aborted", "leave_limit", X_LIMIT, 1);
	}
	leave_wait();
	/* (a decoder took it while we waited: it is not ours to leave) */
	if (ending && !s->held) return now_s();
	/* noted before it is sent: a kill in between must not lose it */
	t_leave = now_s();
	stamp_write();
	s->held = still_held;
	s->gen_due = 0;
	double t = send_igmp(s, 1);
	t_leave = now_s();
	return t;
}

/* ------------------------------------------------------------ receiving */

static void data_seen(struct stream *s, double t, unsigned len)
{
	double gap = s->t_last ? t - s->t_last : 0;
	if (!s->t_last || gap >= CUT_MS / 1000.0) s->t_flow = t;
	if (s->w_on && s->t_last) {
		if (gap > s->w_gap) s->w_gap = gap;
		if (gap >= CUT_MS / 1000.0 && !s->w_cut) { s->w_cut = 1; s->w_last = s->t_last; }
		if (s->w_cut && !s->w_back) s->w_back = t;
		if (gap >= CUT_MS / 1000.0 && gap > s->l_to - s->l_from) { s->l_from = s->t_last; s->l_to = t; }
	}
	if (!s->t_after && s->t_mark && t >= s->t_mark) s->t_after = t;
	if (t > s->t_last) s->t_last = t;
	s->bytes += len;
}

/* max response time, ms: 1/10 s, a floating point code in IGMPv3 */
static int query_mr(const uint8_t *g, int n)
{
	int c = g[1];
	if (n >= 12 && c >= 128) c = ((c & 15) | 16) << (((c >> 4) & 7) + 3);
	return c * 100;
}

static void query_seen(const uint8_t *g, int n, double t)
{
	uint32_t a;
	int mr = query_mr(g, n);
	memcpy(&a, g + 4, 4);
	if (!a) {
		n_gq++;
		if (mute) { if (gq_n < QMAX) gq_t[gq_n++] = t; return; }
		/* (code 0 = IGMPv1: 10 s) */
		int max = !mr || mr > 2000 ? 2000 : mr;
		for (int i = 0; i < ngrp; i++)
			if (grp[i].held && !grp[i].gen_due) grp[i].gen_due = t + (random() % (max + 1)) / 1000.0;
		return;
	}
	for (int i = 0; i < ngrp; i++) {
		if (grp[i].addr != a) continue;
		if (i == 0 && st.on) {
			if (!st.nq) st.mr = mr;
			for (int k = 0; k < st.np; k++)
				if (st.plan[k].qi == st.nq) st.plan[k].due = t + st.plan[k].ms / 1000.0;
			if (st.nq < QMAX) st.q[st.nq++] = t;
			if (fl.c && fl.nq < 2 * QMAX) { fl.q[fl.nq++] = t; fl.mr = mr; }
			if (st.back && !ending) send_report(&grp[0]);
		}
		else if (grp[i].held) {
			/* not our doing (someone else's leave?): a viewer answers */
			if (ending) continue;
			n_foreign++;
			send_report(&grp[i]);
		}
	}
}

static int grp_bit(uint32_t a)
{
	for (int i = 0; i < ngrp; i++) if (grp[i].addr == a) return 1 << i;
	return 0;
}

/* which of the channels does an IGMP message that leaves our port ask for?
 * Bit 0 / 1 = GROUP / GROUP2 */
static int is_join(const uint8_t *g, int n)
{
	uint32_t a;
	if (g[0] == 0x12 || g[0] == 0x16) {
		memcpy(&a, g + 4, 4);
		return grp_bit(a);
	}
	if (g[0] != 0x22) return 0;
	int nrec = be16(g + 6), p = 8, bits = 0;
	for (int r = 0; r < nrec && p + 8 <= n; r++) {
		int type = g[p], nsrc = be16(g + p + 2);
		memcpy(&a, g + p + 4, 4);
		/* EXCLUDE = any source but...; INCLUDE / ALLOW need a source to ask for anything */
		if (type == 2 || type == 4 || ((type == 1 || type == 3 || type == 5) && nsrc)) bits |= grp_bit(a);
		p += 8 + 4 * nsrc + 4 * g[p + 1];
	}
	return bits;
}

/* a frame that passed the filter (VLAN and type checked there) */
static void frame_seen(const uint8_t *f, int n, unsigned wire, int outgoing, double t)
{
	int l3 = be16(f + 12) == ETH_P_8021Q ? 18 : 14;
	if (n < l3 + 20) return;
	const uint8_t *ip = f + l3;
	int ihl = (ip[0] & 15) * 4, tot = be16(ip + 2);
	if ((ip[0] >> 4) != 4 || ihl < 20) return;
	if (ip[9] == IPPROTO_IGMP) {
		const uint8_t *g = ip + ihl;
		int len = tot - ihl;
		if (len < 8 || l3 + tot > n || csum(g, len)) return;
		if (!outgoing) { if (g[0] == 0x11) query_seen(g, len, t); }
		/* our own frames never come back to the socket that sent them, so
		 * this is a decoder: its channel now, no leave may be sent for it */
		else {
			int bits = is_join(g, len);
			if (fl.c) {
				/* the watched channel is a decoder's anyway; GROUP2 is not */
				if (bits & 1) { fl.viewer = 0; if (fl.nhome < QMAX) fl.home[fl.nhome++] = t; }
				else if (g[0] == 0x17 && !memcmp(g + 4, &grp[0].addr, 4)) fl.viewer = 1;
				bits &= 2;
			}
			if (bits) taken(bits);
		}
		return;
	}
	if (outgoing) return;
	for (int i = 0; i < ngrp; i++)
		if (!memcmp(ip + 16, &grp[i].addr, 4)) data_seen(&grp[i], t, wire);
}

/* reads what is queued. 1 = all of it, 0 = more is waiting */
static int drain(double real_to_boot, double now)
{
	static uint8_t buf[SNAP_IGMP];
	static union { struct cmsghdr h; char b[256]; } cb;
	for (int i = 0; i < 128; i++) {
		struct sockaddr_ll from;
		struct iovec iov = { buf, sizeof(buf) };
		struct msghdr mh = { .msg_name = &from, .msg_namelen = sizeof(from), .msg_iov = &iov, .msg_iovlen = 1,
			.msg_control = &cb, .msg_controllen = sizeof(cb) };
		ssize_t n = recvmsg(fd, &mh, MSG_DONTWAIT);
		if (n < 0) {
			if (errno == EINTR) continue;
			if (errno == EAGAIN || errno == EWOULDBLOCK) return 1;
			end_run("error", "link", X_ERROR, 0);
		}
		if (n < 14) continue;
		double t = now;
		unsigned wire = n;
		for (struct cmsghdr *c = CMSG_FIRSTHDR(&mh); c; c = CMSG_NXTHDR(&mh, c)) {
			if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_TIMESTAMPNS) {
				struct timespec ts;
				memcpy(&ts, CMSG_DATA(c), sizeof(ts));
				double x = ts.tv_sec + ts.tv_nsec / 1e9 + real_to_boot;
				/* (the wall clock was set in between: the time of reading) */
				if (x > now - 5 && x < now + 5) t = x;
			}
			else if (c->cmsg_level == SOL_PACKET && c->cmsg_type == PACKET_AUXDATA) {
				struct tpacket_auxdata aux;
				memcpy(&aux, CMSG_DATA(c), sizeof(aux));
				wire = aux.tp_len;       /* the filter keeps only the headers of data */
			}
		}
		frame_seen(buf, (int)n, wire, from.sll_pkttype == PACKET_OUTGOING, t);
	}
	return 0;
}

/* ------------------------------------------------------------ the loop */

/* a lost link looks like a cut channel: asked every second and before any
 * pause is called a cut. The driver is asked first (ETHTOOL_GLINK), the
 * interface's RUNNING flag follows the cable only up to a second later */
static void link_check(void)
{
	struct ifreq ifr;
	struct ethtool_value ev = { .cmd = ETHTOOL_GLINK };
	memset(&ifr, 0, sizeof(ifr));
	strncpy(ifr.ifr_name, dev, IFNAMSIZ - 1);
	if (ioctl(fd, SIOCGIFFLAGS, &ifr) < 0 || !(ifr.ifr_flags & IFF_UP) || !(ifr.ifr_flags & IFF_RUNNING))
		end_run("error", "link", X_ERROR, 0);
	ifr.ifr_data = (char *)&ev;
	if (ioctl(fd, SIOCETHTOOL, &ifr) == 0 && !ev.data) end_run("error", "link", X_ERROR, 0);
}

/* answers of the script not sent yet */
static int plan_open(void)
{
	for (int k = 0; k < st.np; k++)
		if (!st.plan[k].sent) return 1;
	return 0;
}

/*
 * Waits for the next event, at most until `until`, and handles it: frames,
 * answers that are due, signals, the status once a second. Everything that
 * ends the run early leaves from here (end_run), so the tests below read as
 * plain sequences.
 */
static void pump(double until)
{
	static double t_sec, rate_t;
	static uint64_t rate_b;
	double now = now_s(), next = t_sec + 1;

	if (sig_decoder & ~took) taken(sig_decoder & ~took);
	if (sig_term && !ending) end_run("aborted", "stopped", X_STOPPED, 1);

	if (until < next) next = until;
	for (int k = 0; st.on && k < st.np; k++)
		if (st.plan[k].due && !st.plan[k].sent && st.plan[k].due < next) next = st.plan[k].due;
	for (int i = 0; i < ngrp; i++)
		if (grp[i].gen_due > now && grp[i].gen_due < next) next = grp[i].gen_due;

	/* signals are let in only during ppoll: none is missed between the
	 * check above and the wait */
	double w = drained && next > now ? next - now : 0;
	struct timespec ts = { .tv_sec = (time_t)w, .tv_nsec = (long)((w - (time_t)w) * 1e9) };
	struct pollfd pfd = { .fd = fd, .events = POLLIN };
	int r = ppoll(&pfd, 1, &ts, &wait_mask);
	if (r > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) end_run("error", "link", X_ERROR, 0);

	/* what came before `now` is in the queue: once that is empty, a pause up
	 * to `now` is a real one and not just this process being slow */
	now = now_s();
	drained = drain(now - clk(CLOCK_REALTIME), now);
	for (int i = 0; drained && i < ngrp; i++) {
		struct stream *s = &grp[i];
		if (s->w_on && !s->w_cut && s->t_last && now - s->t_last >= CUT_MS / 1000.0) {
			link_check();
			s->w_cut = 1;
			s->w_last = s->t_last;
		}
	}

	for (int k = 0; st.on && !ending && k < st.np; k++) {
		if (!st.plan[k].due || st.plan[k].sent || st.plan[k].due > now_s()) continue;
		st.plan[k].sent = 1;
		st.ans[st.nans++] = send_report(&grp[0]);
	}
	for (int i = 0; !ending && i < ngrp; i++) {
		struct stream *s = &grp[i];
		if (!s->gen_due || s->gen_due > now) continue;
		/* an answer to a general query is a report like any other: sent
		 * before the scripted one it would spoil the measurement */
		if (i == 0 && st.on && plan_open()) continue;
		send_report(s);
	}

	if (now - t_sec < 1) return;
	t_sec = now;
	/* only seconds in which it flowed all the time, so the end of a run
	 * does not turn the rate of the channel into 0 */
	struct stream *s = &grp[0];
	if (rate_t && s->t_flow && s->t_flow <= rate_t && now - s->t_last < CUT_MS / 1000.0)
		kbps = (unsigned)((s->bytes - rate_b) * 8 / 1000.0 / (now - rate_t) + 0.5);
	rate_t = now;
	rate_b = s->bytes;
	link_check();
	/* the parent is gone (PDEATHSIG covers it, this is a backstop) */
	if (parent && getppid() != parent) sig_term = 1;
	status_write("running", NULL, 0);
}

static void sleep_ms(int ms)
{
	double end = now_s() + ms / 1000.0;
	while (now_s() < end) pump(end);
}

static int flowing(const struct stream *s)
{
	return s->t_last && now_s() - s->t_last < CUT_MS / 1000.0;
}

/* the watched channel must flow again: asked for (twice at most), unless the
 * viewer has left it meanwhile. Called once, at the end of every -F and -R */
static void fault_back(void)
{
	static int done;
	struct stream *s = &grp[0];
	if (done) return;
	done = 1;
	if (!ending) ending = 2;         /* no more signal, answer or leave from here on */
	st.on = 0;
	for (int i = 0; i < 2 && !flowing(s) && !fl.viewer; i++) {
		send_igmp(s, 0);
		double end = now_s() + JOIN_AGAIN_MS / 1000.0;
		while (now_s() < end && !flowing(s)) pump(now_s() + 0.05);
	}
}

/* a decoder has one of the channels (or both): that one is not left. The other
 * one is still ours alone: without a leave the ISP would go on sending it */
static void taken(int bits)
{
	took |= bits;
	for (int i = 0; i < ngrp; i++)
		if (took & (1 << i)) { grp[i].held = 0; grp[i].gen_due = 0; }
	int rest = grp[0].held || (ngrp > 1 && grp[1].held);
	/* (the last leaves are being sent: they go on without this one) */
	if (ending == 1 && rest) return;
	end_run("aborted", "decoder", X_DECODER, rest);
}

/* the end of the program: leaves what is held (unless leave = 0: a decoder
 * has the channel, or there is no link), writes the last status */
static void end_run(const char *state, const char *reason, int code, int leave)
{
	/* (called again while ending: the last leave cannot be sent, or must not) */
	if (leave && !ending) {
		ending = 1;
		st.on = 0;
		for (int i = ngrp - 1; i >= 0; i--)
			if (grp[i].held) send_leave(&grp[i], 0);
		end_left = n_leaves > 0;
		if (!strcmp(state, "done") && n_leaves) {
			struct stream *s = &grp[0];
			double from = now_s(), end = from + STOP_MS / 1000.0;
			ending = 2;
			cur = 0;
			while (now_s() < end && !sig_term) {
				pump(now_s() + 0.05);
				double last = s->t_last > from ? s->t_last : from;
				if (drained && now_s() - last >= CUT_MS / 1000.0) { end_stopped = 1; break; }
			}
			if (end_stopped < 0 && !sig_term) end_stopped = 0;
		}
	}
	/* (code X_ERROR: the link is gone or nothing can be sent) */
	if (fl.c && fl.t0 && code != X_ERROR) fault_back();
	if (took) { state = "aborted"; reason = "decoder"; code = X_DECODER; }
	status_write(state, reason, 0);
	exit(code);
}

/* ------------------------------------------------------------ steps */

/* asks for the channel and waits for its data: ms to the first datagram, -1 = none */
static int join(struct stream *s)
{
	s->t_after = 0;
	s->t_mark = now_s();
	double t = send_report(s);
	double again = t + JOIN_AGAIN_MS / 1000.0, end = t + JOIN_MS / 1000.0;
	while (!s->t_after && now_s() < end) {
		if (again && now_s() >= again) { send_report(s); again = 0; }
		pump(again ? again : end);
	}
	if (!s->t_after) return -1;
	return ms_of(s->t_after - t);
}

/* the test channel; the first request ever decides whether there is one */
static int join_main(void)
{
	int ms = join(&grp[0]);
	if (ms >= 0) {
		if (!ever_data && planned > FULL_LEAVES) {
			/* a full set has really begun (one that finds no stream does not count) */
			t_full = now_s();
			stamp_write();
		}
		ever_data = 1;
	}
	else if (!ever_data) {
		if (tests[A1].want) {
			struct test *t = run_new(A1);
			js_int(t, "first_ms", 0, 0);
			run_done(t);
		}
		end_run("done", "no_stream", X_DONE, 1);
	}
	return ms;
}

/* the channel is asked for and has been flowing for HOLD_MS; 0 = it does not come */
static int hold(void)
{
	struct stream *s = &grp[0];
	for (int i = 0; i < 2; i++) {
		if ((!s->held || !flowing(s)) && join_main() < 0) continue;
		while (flowing(s) && now_s() < s->t_flow + HOLD_MS / 1000.0) pump(s->t_flow + HOLD_MS / 1000.0);
		if (flowing(s)) return 1;
	}
	return 0;
}

static void win_open(struct stream *s)
{
	s->w_on = 1;
	s->w_cut = 0;
	s->w_gap = s->w_last = s->w_back = s->l_from = s->l_to = 0;
}

/* ends the window; a pause that has just begun is followed until it is
 * either a cut or over */
static void win_close(struct stream *s)
{
	while (!s->w_cut && now_s() - s->t_last > 0.05) pump(s->t_last + CUT_MS / 1000.0);
	double gap = now_s() - s->t_last;
	if (gap > s->w_gap) s->w_gap = gap;
	s->w_on = 0;
}

/* the leave of a step; stays = the second viewer remains and answers as planned */
static void step_leave(int stays)
{
	/* (waited before the step starts: a query until then is not ours) */
	leave_wait();
	st.nq = st.nans = st.mr = st.back = 0;
	win_open(&grp[0]);
	st.on = 1;
	st.t0 = send_leave(&grp[0], stays);
}

static void step_end(void)
{
	win_close(&grp[0]);
	st.on = 0;
	st.np = 0;
}

static void plan(int qi, int ms)
{
	st.plan[st.np].qi = qi;
	st.plan[st.np].ms = ms;
	st.plan[st.np].sent = 0;
	st.plan[st.np++].due = 0;
}

/* after a leave with nobody left: until the data has stopped, at most STOP_MS */
static void wait_cut(void)
{
	double end = st.t0 + STOP_MS / 1000.0;
	for (;;) {
		/* (an ISP that cuts first and asks later: its queries belong to this step) */
		double min = st.t0 + 1.5;
		if (st.nq && st.q[st.nq - 1] + 1.2 > min) min = st.q[st.nq - 1] + 1.2;
		double now = now_s();
		if (now >= end || (grp[0].w_cut && now >= min)) break;
		pump(now + 0.05);
	}
}

/* ------------------------------------------------------------ tests */

static void begin(int a, int i)
{
	cur = a;
	cur_i = i;
	cur_t0 = now_s();
}

static void done_one(int a) { est_done += tests[a].est_ms; cur = 0; }

/* a1 (time to the first datagram) and a2 (a leave nobody contradicts) are
 * the two halves of the same cycle */
static void test_cycles(void)
{
	int w1 = tests[A1].want, w2 = tests[A2].want;
	struct stream *s = &grp[0];
	for (int i = 1; i <= N_CYC; i++) {
		begin(w1 ? A1 : A2, i);
		int quiet = !flowing(s), ms = join_main();
		/* (still flowing after the last leave: there is no start to measure) */
		if (w1 && quiet) {
			struct test *t = run_new(A1);
			js_int(t, "first_ms", ms >= 0, ms);
			run_done(t);
		}
		if (ms >= 0 && hold()) {
			if (w2) cur = A2;
			step_leave(0);
			wait_cut();
			step_end();
			if (w2) {
				struct test *t = run_new(A2);
				js_times(t, "q", st.q, st.nq, st.t0);
				js_int(t, "mr", st.nq > 0, st.mr);
				js_ms(t, "last_ms", s->w_cut, s->w_last - st.t0);
				js_bool(t, "cut", s->w_cut);
				run_done(t);
			}
		}
		done_one(w1 ? A1 : A2);
	}
}

/* two viewers, one leaves, the other answers as planned (a3, a4, a5, a6, a11) */
static int two_viewers(int a, int i, int delay)
{
	struct stream *s = &grp[0];
	begin(a, i);
	st.np = 0;
	if (!hold()) return 0;
	send_report(s);                  /* the second viewer (or the first one, back again) */
	sleep_ms(PAIR_MS);
	switch (a) {
	case A4: plan(0, delay); break;
	case A5: plan(1, 0); break;
	case A6: plan(0, 0); plan(0, 300); plan(0, 900); break;
	default: plan(0, 0);
	}
	step_leave(1);
	for (;;) {
		double end = st.t0 + WATCH_MS / 1000.0, now = now_s();
		if (st.nq && st.q[st.nq - 1] + QWATCH_MS / 1000.0 > end) end = st.q[st.nq - 1] + QWATCH_MS / 1000.0;
		/* an ISP that keeps asking does not keep us here */
		if (end > st.t0 + 3 * WATCH_MS / 1000.0) end = st.t0 + 3 * WATCH_MS / 1000.0;
		if (now >= end) break;
		pump(end);
	}
	step_end();

	struct test *t = run_new(a);
	if (a == A4) js_int(t, "delay", 1, delay);
	if (a == A5) js_int(t, "answered", 1, st.nans ? 2 : 0);
	js_times(t, "q", st.q, st.nq, st.t0);
	js_int(t, "mr", st.nq > 0, st.mr);
	js_times(t, "ans", st.ans, st.nans, st.q[0]);
	js_bool(t, "cut", s->w_cut);
	js_ms(t, "gap_ms", 1, s->w_gap);
	js_ms(t, "cut_ms", s->w_cut, s->w_last - st.t0);
	js_ms(t, "back_ms", s->w_back > 0, s->w_back - st.t0);
	run_done(t);
	done_one(a);
	return 1;
}

/* a7: a cut channel asked for again at once */
static int test_a7(int i)
{
	struct stream *s = &grp[0];
	begin(A7, i);
	if (!hold()) return 0;
	step_leave(0);
	wait_cut();
	step_end();
	int cut = s->w_cut, ms = join_main();
	struct test *t = run_new(A7);
	js_ms(t, "cut_ms", cut, s->w_last - st.t0);
	js_int(t, "first_ms", cut && ms >= 0, ms);
	run_done(t);
	done_one(A7);
	return 1;
}

/* a8: a viewer whose answers to the general queries never arrive */
static int test_a8(void)
{
	struct stream *s = &grp[0];
	begin(A8, 1);
	if (!hold()) return 0;
	gq_n = 0;
	mute = 1;
	/* the ISP's timer starts anew here, so the time to the cut has a start */
	double t0 = send_report(s), end = t0 + A8_LIMIT_MS / 1000.0;
	unsigned foreign = n_foreign;
	win_open(s);
	while (!s->w_cut && now_s() < end) pump(now_s() + 0.1);
	win_close(s);
	mute = 0;
	struct test *t = run_new(A8);
	js_times(t, "gq", gq_t, gq_n, t0);
	js_ms(t, "cut_ms", s->w_cut, s->w_last - t0);
	js_int(t, "limit_ms", 1, A8_LIMIT_MS);
	/* (answered: the ISP's timer started anew, the time says nothing) */
	js_int(t, "foreign", 1, (int)(n_foreign - foreign));
	run_done(t);
	done_one(A8);
	return 1;
}

/* a9: gone for a moment (zapping there and back) */
static int test_a9(int i, int away)
{
	struct stream *s = &grp[0];
	begin(A9, i);
	if (!hold()) return 0;
	step_leave(0);
	double back = st.t0 + away / 1000.0;
	while (now_s() < back) pump(back);
	s->t_after = 0;
	s->t_mark = now_s();
	st.back = 1;
	double t0 = send_report(s), end = t0 + BACK_MS / 1000.0;
	while (now_s() < end) pump(end);
	step_end();
	struct test *t = run_new(A9);
	js_int(t, "away", 1, away);
	js_times(t, "q", st.q, st.nq, st.t0);
	js_bool(t, "cut", s->w_cut);
	js_ms(t, "gap_ms", 1, s->w_gap);
	js_bool(t, "back", flowing(s));
	js_ms(t, "first_ms", s->t_after > 0, s->t_after - t0);
	run_done(t);
	done_one(A9);
	return 1;
}

/* a10: does a second channel cost the first one? */
static int test_a10(void)
{
	struct stream *s = &grp[0], *s2 = &grp[1];
	begin(A10, 1);
	if (!hold()) return 0;
	win_open(s);
	double end = now_s() + A10_MS / 1000.0;
	int ms = join(s2);
	while (now_s() < end) pump(end);
	win_close(s);
	send_leave(s2, 0);
	struct test *t = run_new(A10);
	js_int(t, "first_ms", ms >= 0, ms);
	js_bool(t, "kept", !s->w_cut);
	js_ms(t, "gap_ms", 1, s->w_gap);
	run_done(t);
	done_one(A10);
	return 1;
}

/* the order is by what the state needs: the channel is kept between tests,
 * the two that may lose it for long come last. A test whose channel does
 * not come any more keeps the runs it has */
static void run_tests(void)
{
	static const int delays[] = { 200, 500, 900, 1100, 1500 }, aways[] = { 500, 1000, 2000, 3000, 5000 };
	static const int order[] = { A3, A4, A5, A6, A11, A7, A9, A10, A8 };
	long base = 0;
	if (tests[A1].want || tests[A2].want) {
		test_cycles();
		base = est_done;
	}
	for (unsigned k = 0; k < sizeof(order) / sizeof(order[0]); k++) {
		int a = order[k], ok = 1;
		if (!tests[a].want) continue;
		for (int i = 1; ok && i <= tests[a].n; i++) {
			switch (a) {
			case A7: ok = test_a7(i); break;
			case A8: ok = test_a8(); break;
			case A9: ok = test_a9(i, aways[i - 1]); break;
			case A10: ok = test_a10(); break;
			default: ok = two_viewers(a, i, a == A4 ? delays[i - 1] : 0);
			}
		}
		est_done = base += (long)tests[a].n * tests[a].est_ms;
		cur = 0;
	}
}

/* ------------------------------------------------------------ a failure by hand */

/* a leave of the channel a decoder goes on watching: not "held", nothing is
 * left at the end */
static void fault_leave(void)
{
	leave_wait();
	st.nq = 0;
	st.on = 1;
	double t = send_leave(&grp[0], 0);
	if (!fl.t0) { fl.t0 = st.t0 = t; fl.wall = clk(CLOCK_REALTIME) - (now_s() - t); }
	fl.lv[fl.nlv++] = t;
}

static void fault_run(void)
{
	struct stream *s = &grp[0], *s2 = &grp[1];
	double end;
	fl.own = fl.first_ms = -1;
	win_open(s);
	if (fl.c == 5) {
		fl.t0 = now_s();
		fl.wall = clk(CLOCK_REALTIME);
		end = fl.t0 + A10_MS / 1000.0;
		fl.first_ms = join(s2);
		while (now_s() < end) pump(end);
		win_close(s);
		send_leave(s2, 0);
		return;
	}
	if (fl.c == 4) plan(0, fl.n);
	for (int i = 0; i < (fl.c == 2 ? fl.n : 1); i++) {
		if (i) for (end = fl.lv[i - 1] + FAULT_GAP_MS / 1000.0; now_s() < end;) pump(end);
		/* (nobody watches it any more: nothing left to disturb) */
		if (fl.viewer) end_run("aborted", "viewer_left", X_VIEWER, 0);
		fault_leave();
	}
	end = fl.lv[fl.nlv - 1] + (fl.c == 3 ? fl.n : FAULT_WATCH_MS / 1000.0);
	while (now_s() < end) {
		pump(end);
		if (st.nans && fl.own < 0) fl.own = ms_of(st.ans[0] - st.q[0]);
		if (fl.viewer) end_run("aborted", "viewer_left", X_VIEWER, 0);
		/* cut and back again: seen enough */
		if (fl.c != 3 && s->w_back && now_s() > s->w_back + 2) break;
	}
	/* the pause is followed until fault_back() has ended it */
}

static void arg_fault(const char *a)
{
	static const int lo[] = { 0, 1, 2, 1, 1, 1 }, hi[] = { 0, 1, FAULT_N_MAX, FAULT_S_MAX, FAULT_MS_MAX, 1 };
	char *e;
	if (a[0] != 'o' || a[1] < '1' || a[1] > '5') die(X_USAGE, "bad case: %s", a);
	fl.c = a[1] - '0';
	fl.n = 1;
	int num = fl.c >= 2 && fl.c <= 4;
	if (num ? a[2] != ':' : a[2] != 0) die(X_USAGE, "bad case: %s", a);
	if (!num) return;
	long v = strtol(a + 3, &e, 10);
	if (a[3] < '0' || a[3] > '9' || *e || v < lo[fl.c] || v > hi[fl.c]) die(X_USAGE, "bad case: %s", a);
	fl.n = (int)v;
}

/* ------------------------------------------------------------ start */

/* kernel filter: IPv4 of the VLAN, IGMP whole, of the channels' UDP only the
 * headers. The tag is usually taken out of the frame by the kernel; frames
 * going out may still have it inline. X = 4 then, all later offsets move */
static void attach_filter(void)
{
	enum { INLINE = 7, NOTAG = 14, COMMON = 15, DROP = 23, HEAD = 24, WHOLE = 25 };
	uint32_t g0 = ntohl(grp[0].addr), g1 = ngrp > 1 ? ntohl(grp[1].addr) : g0;
#define AT(i, k, t, f) [i] = BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, k, (t) - (i) - 1, (f) - (i) - 1)
#define LD(c, k) BPF_STMT(BPF_LD | (c), k)
	struct sock_filter ins[] = {
		[0] = LD(BPF_W | BPF_ABS, SKF_AD_OFF + SKF_AD_VLAN_TAG_PRESENT),
		AT(1, 0, INLINE, 2),
		[2] = LD(BPF_W | BPF_ABS, SKF_AD_OFF + SKF_AD_VLAN_TAG),
		[3] = BPF_STMT(BPF_ALU | BPF_AND | BPF_K, 0xfff),
		AT(4, (uint32_t)vid, 5, DROP),
		[5] = BPF_STMT(BPF_LDX | BPF_IMM, 0),
		[6] = BPF_STMT(BPF_JMP | BPF_JA, COMMON - 6 - 1),
		[INLINE] = LD(BPF_H | BPF_ABS, 12),
		AT(8, ETH_P_8021Q, 9, NOTAG),
		[9] = LD(BPF_H | BPF_ABS, 14),
		[10] = BPF_STMT(BPF_ALU | BPF_AND | BPF_K, 0xfff),
		AT(11, (uint32_t)vid, 12, DROP),
		[12] = BPF_STMT(BPF_LDX | BPF_IMM, 4),
		[13] = BPF_STMT(BPF_JMP | BPF_JA, COMMON - 13 - 1),
		[NOTAG] = BPF_STMT(BPF_LDX | BPF_IMM, 0),
		[COMMON] = LD(BPF_H | BPF_IND, 12),
		AT(16, ETH_P_IP, 17, DROP),
		[17] = LD(BPF_B | BPF_IND, 14 + 9),
		AT(18, IPPROTO_IGMP, WHOLE, 19),
		AT(19, IPPROTO_UDP, 20, DROP),
		[20] = LD(BPF_W | BPF_IND, 14 + 16),
		AT(21, g0, HEAD, 22),
		AT(22, g1, HEAD, DROP),
		[DROP] = BPF_STMT(BPF_RET | BPF_K, 0),
		[HEAD] = BPF_STMT(BPF_RET | BPF_K, 96),
		[WHOLE] = BPF_STMT(BPF_RET | BPF_K, SNAP_IGMP),
	};
	if (vid) ins[NOTAG] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, 0);
	struct sock_fprog fp = { .len = sizeof(ins) / sizeof(ins[0]), .filter = ins };
	if (setsockopt(fd, SOL_SOCKET, SO_ATTACH_FILTER, &fp, sizeof(fp)) < 0)
		die(X_ERROR, "attach filter: %s", strerror(errno));
}

static void open_socket(void)
{
	/* the filter first, then bind(): nothing else is ever queued (tsmon.c) */
	int one = 1, rcv = 2 * 1024 * 1024;
	attach_filter();
	if (setsockopt(fd, SOL_PACKET, PACKET_AUXDATA, &one, sizeof(one)) < 0 ||
	    setsockopt(fd, SOL_SOCKET, SO_TIMESTAMPNS, &one, sizeof(one)) < 0)
		die(X_ERROR, "socket options: %s", strerror(errno));
	if (setsockopt(fd, SOL_SOCKET, SO_RCVBUFFORCE, &rcv, sizeof(rcv)) < 0)
		setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));
	struct sockaddr_ll sll = { .sll_family = AF_PACKET, .sll_protocol = htons(ETH_P_ALL), .sll_ifindex = ifindex };
	if (bind(fd, (struct sockaddr *)&sll, sizeof(sll)) < 0)
		die(X_ERROR, "bind %s: %s", dev, strerror(errno));
	/* the port itself has not joined the test channel */
	struct packet_mreq mr = { .mr_ifindex = ifindex, .mr_type = PACKET_MR_ALLMULTI };
	setsockopt(fd, SOL_PACKET, PACKET_ADD_MEMBERSHIP, &mr, sizeof(mr));
}

static void on_signal(int sig)
{
	if (sig == SIGUSR1) sig_decoder |= 1;
	else if (sig == SIGUSR2) sig_decoder |= 2;
	else sig_term = 1;
}

static uint32_t arg_group(const char *s)
{
	struct in_addr a;
	if (inet_pton(AF_INET, s, &a) != 1) die(X_USAGE, "bad group: %s", s);
	uint32_t h = ntohl(a.s_addr);
	if ((h >> 28) != 14 || (h >> 8) == 0xe00000) die(X_USAGE, "not a channel's multicast group: %s", s);
	return a.s_addr;
}

static void arg_tests(const char *s)
{
	if (!strcmp(s, "full")) s = "a1,a2,a3,a4,a5,a6,a7,a9,a11";
	for (;;) {
		char *e;
		if (s[0] != 'a' || s[1] < '1' || s[1] > '9') die(X_USAGE, "bad test list");
		long a = strtol(s + 1, &e, 10);
		if (a < A1 || a >= A_N || (*e && *e != ',')) die(X_USAGE, "bad test list");
		if (tests[a].want) die(X_USAGE, "test a%ld given twice", a);
		tests[a].want = 1;
		if (!*e) return;
		s = e + 1;
	}
}

static void usage(void)
{
	die(X_USAGE, "usage: -i DEV -v VID -g GROUP [-G GROUP2] [-s SRCIP] {-t LIST -o STATUS.json | -F CASE -o STATUS.json | -L | -R} -S STAMPFILE");
}

int main(int argc, char **argv)
{
	const char *list = NULL, *fcase = NULL, *g1 = NULL, *g2 = NULL, *src = NULL, *vs = NULL;
	int c, only_leave = 0, only_back = 0;
	pid_t pp = getppid();

	while ((c = getopt(argc, argv, "i:v:g:G:s:t:o:S:LF:R")) != -1) {
		switch (c) {
		case 'i': dev = optarg; break;
		case 'v': vs = optarg; break;
		case 'g': g1 = optarg; break;
		case 'G': g2 = optarg; break;
		case 's': src = optarg; break;
		case 't': list = optarg; break;
		case 'o': out = optarg; break;
		case 'S': stamp_path = optarg; break;
		case 'L': only_leave = 1; break;
		case 'F': fcase = optarg; break;
		case 'R': only_back = 1; break;
		default: usage();
		}
	}
	if (optind != argc || !dev || !vs || !g1 || !stamp_path || !*stamp_path) usage();
	if ((list != NULL) + (fcase != NULL) + only_leave + only_back != 1) usage();
	if (only_leave || only_back ? out != NULL : (!out || !*out)) usage();

	char *e;
	long v = strtol(vs, &e, 10);
	if (vs[0] < '0' || vs[0] > '9' || *e || v > 4094) die(X_USAGE, "bad VLAN: %s", vs);
	vid = (int)v;
	grp[0].addr = arg_group(g1);
	ngrp = 1;
	if (g2) {
		grp[1].addr = arg_group(g2);
		if (grp[1].addr == grp[0].addr) die(X_USAGE, "the two groups are the same");
		ngrp = 2;
	}
	if (src) {
		struct in_addr a;
		if (inet_pton(AF_INET, src, &a) != 1) die(X_USAGE, "bad source address: %s", src);
		unsigned top = ntohl(a.s_addr) >> 24;
		if (a.s_addr && (top == 0 || top == 127 || top >= 224)) die(X_USAGE, "not a host's address: %s", src);
		srcip = a.s_addr;
	}
	if (list) arg_tests(list);
	if (fcase) arg_fault(fcase);
	if (fl.c == 5 && ngrp < 2) die(X_USAGE, "o5 needs -G");
	if (tests[A10].want && ngrp < 2) die(X_USAGE, "a10 needs -G");

	if (strlen(dev) >= IFNAMSIZ || !(ifindex = if_nametoindex(dev))) die(X_USAGE, "no such device: %s", dev);
	/* protocol 0: receives nothing until bind() */
	fd = socket(AF_PACKET, SOCK_RAW | SOCK_CLOEXEC, 0);
	if (fd < 0) die(X_ERROR, "packet socket: %s", strerror(errno));
	struct ifreq ifr;
	memset(&ifr, 0, sizeof(ifr));
	strncpy(ifr.ifr_name, dev, IFNAMSIZ - 1);
	if (ioctl(fd, SIOCGIFHWADDR, &ifr) < 0 || ifr.ifr_hwaddr.sa_family != ARPHRD_ETHER)
		die(X_USAGE, "%s is not an Ethernet port", dev);
	memcpy(mac, ifr.ifr_hwaddr.sa_data, 6);

	/* blocked except while waiting (see pump) */
	struct sigaction sa;
	sigset_t block;
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigemptyset(&block);
	static const int sigs[] = { SIGTERM, SIGINT, SIGUSR1, SIGUSR2 };
	for (int i = 0; i < 4; i++) { sigaction(sigs[i], &sa, NULL); sigaddset(&block, sigs[i]); }
	sigprocmask(SIG_BLOCK, &block, &wait_mask);
	for (int i = 0; i < 4; i++) sigdelset(&wait_mask, sigs[i]);
	signal(SIGPIPE, SIG_IGN);

	wall0 = time(NULL);
	if (!only_leave && !only_back) {
		/* a test nobody waits for ends; the parent may have died before
		 * prctl() already. The clean-up (-L) is quick and must be done
		 * even if whoever started it is gone */
		prctl(PR_SET_PDEATHSIG, SIGTERM);
		if (pp == 1 || getppid() != pp) return X_STOPPED;
		parent = pp;
	}
	srandom((unsigned)(getpid() ^ (unsigned)(clk(CLOCK_REALTIME) * 1e6 / 7)));

	if (stamp_open() < 0) {
		/* (the running test writes the same status file: not touched) */
		char b[48] = "";
		FILE *f = out ? fopen(out, "re") : NULL;
		if (f) { if (!fgets(b, sizeof(b), f)) *b = 0; fclose(f); }
		if (!strstr(b, "\"state\":\"running\"")) status_write("aborted", "busy", 0);
		return X_LIMIT;
	}

	if (only_leave) {
		open_socket();
		link_check();
		drained = 1;
		for (int i = 0; i < ngrp; i++) grp[i].held = 1;
		end_run("aborted", NULL, X_DONE, 1);
	}

	if (only_back) {
		/* after a failure by hand that was killed */
		fl.c = 1;
		fl.t0 = now_s();
		open_socket();
		link_check();
		drained = 1;
		sleep_ms(CUT_MS);
		end_run("done", NULL, X_DONE, 0);
	}
	if (fl.c) {
		est_total = fl.c == 2 ? (long)fl.n * FAULT_GAP_MS + FAULT_WATCH_MS : fl.c == 3 ? fl.n * 1000L : fl.c == 5 ? A10_MS : FAULT_WATCH_MS;
		if (status_write("running", NULL, 0) < 0) die(X_ERROR, "%s: cannot write", out);
		open_socket();
		link_check();
		drained = 1;
		double until = now_s() + LISTEN_MS / 1000.0;
		while (now_s() < until) pump(until);
		if (!flowing(&grp[0])) end_run("aborted", "not_flowing", X_NOT_FLOWING, 0);
		if (fl.c == 5 && grp[1].t_last) end_run("aborted", "flowing", X_FLOWING, 0);
		fault_run();
		end_run("done", NULL, X_DONE, 0);
	}

	planned = 1;                     /* the one that ends the run */
	for (int a = A1; a < A_N; a++) {
		/* a1 and a2 share their cycles */
		if (!tests[a].want || (a == A2 && tests[A1].want)) continue;
		planned += tests[a].n * tests[a].leaves;
		est_total += (long)tests[a].n * tests[a].est_ms;
	}
	if (planned > MAX_LEAVES) {
		status_write("aborted", "leave_limit", 0);
		return X_LIMIT;
	}
	if (planned > FULL_LEAVES && t_full) {
		double left = t_full + FULL_EVERY_MS / 1000.0 - now_s();
		if (left > 0) {
			status_write("aborted", "cooldown", (int)left + 1);
			return X_LIMIT;
		}
	}
	if (status_write("running", NULL, 0) < 0) die(X_ERROR, "%s: cannot write", out);

	open_socket();
	link_check();
	drained = 1;
	double end = now_s() + LISTEN_MS / 1000.0;
	while (now_s() < end) {
		pump(end);
		/* someone watches it, or the ISP sends it to everyone: our leave
		 * could take it from them. The second channel gets a leave too */
		if (grp[0].t_last || (tests[A10].want && grp[1].t_last)) end_run("aborted", "flowing", X_FLOWING, 0);
	}
	run_tests();
	end_run("done", NULL, X_DONE, 1);
}
