/*
 * isp-tester-tsmon - continuous MPEG-TS quality counter for IPTV multicast
 * (part of luci-app-isp-tester)
 *
 *   isp-tester-tsmon -i DEV [-v VID [-u]] [-d in|out] -o STATE.json [-g GAP_MS] [-D] [-Q] [-M] [-I] [-B FILE]
 *   isp-tester-tsmon -r CAPTURE.pcap [-g GAP_MS] [-D] [-Q] [-M]
 *   isp-tester-tsmon -i DEV -S SECS   (VLANs arriving on DEV, see run_vscan)
 *   isp-tester-tsmon -i DEV -K FILE [-k]   (single frames in a silence, see run_stray)
 *   isp-tester-tsmon -X FILE [-a IP,IP]    (another DHCP server at home, see run_lanw)
 *
 * Live mode listens on DEV with a packet socket. The kernel filter (classic
 * BPF) passes only IPv4 UDP multicast (not 224.0.0.x), in VLAN VID when -v is
 * given (with -u also untagged frames: VID is the port's PVID), so nothing
 * else ever reaches this process. Every datagram is
 * counted as it arrives, nothing is stored: per multicast group it counts
 *   - continuity counter (CC) errors per PID: a gap means lost TS packets
 *   - lost TS packets (estimated from the CC jump), transport error flags
 *   - RTP sequence gaps, when the stream is RTP-wrapped
 *   - pauses between datagrams of at least GAP_MS, and the longest one
 *   - the channel name, from the stream's PAT and SDT tables (sent in the
 *     clear also on scrambled channels)
 *   - what the stream carries, from its PMT (also in the clear): video,
 *     audio only, or neither (a data carousel: programme guide, software
 *     update) - so a decoder's data fetch is told from a channel by its
 *     content, on any operator, whatever its groups or bitrates are
 * Datagrams that do not carry MPEG-TS are not counted; their groups are only
 * listed ("nonts": EPG / service announcements, also data, not a channel).
 * With -Q it also notes the IGMP membership queries the operator sends on the
 * VLAN: how many, the time since the last general query (to 224.0.0.1), who
 * sends them and with which IGMP version and interval. Without queries the
 * memberships time out. With -M it notes the decoders' own IGMP messages
 * (reports and leaves, which go the other way: towards the ISP) per MAC
 * address, so two decoders behind one port are told apart: which groups
 * each one reported and when, and its last leave. -I (with -Q / -M) passes
 * only IGMP, no stream at all.
 * Once a second the cumulative counters of all groups are written to
 * STATE.json (atomically, via a .tmp file and rename); the collector reads it
 * and works out what changed. Packets the socket had to drop because this
 * process was too slow are reported too, so they are not mistaken for
 * losses of the ISP.
 *
 * -r reads a pcap file instead (offline test) and prints the same JSON once.
 *
 * With -B FILE (and -v VID) it also writes, once a second, the bridge's
 * per-VLAN counters of VID for the bridge and every port (RTM_GETSTATS,
 * LINK_XSTATS_TYPE_BRIDGE / BRIDGE_XSTATS_VLAN - what `bridge -s vlan show`
 * prints) to FILE, so the collector needs no `bridge` process a second for
 * the IPTV bitrate. -I with -B and neither -Q nor -M: only that, no capture.
 *
 * The process ends when its parent (the collector) ends.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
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
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <linux/filter.h>
#include <linux/if_ether.h>
#include <linux/if_packet.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <linux/if_link.h>
#include <linux/if_bridge.h>

#include "dvbtext.h"

#define MAX_GROUPS   16      /* groups followed at a time */
#define NPID         8192
#define CC_NONE      0xff
#define GROUP_IDLE   30.0    /* s without data: the group is forgotten */
#define TEI_STEP     1.0     /* s: the counter step of a damaged packet shows within it, or never */
#define GAP_RESET    5.0     /* s: a longer pause is a new stream (zap back), not a pause */
#define PSI_REFRESH  600.0   /* s: read PAT/SDT again (names change rarely) */
#define PSI_MAX      4096
#define NAME_MAX_LEN 64
#define RTP_JUMP     4096    /* RTP sequence jump ahead that is a new sequence, not a loss */
#define MDI_N        10      /* 1 s windows of DF / MLR reported (the collector reads every 10 s) */
#define VB_BIN       0.005   /* s: slot of the MDI virtual buffer (the DF is exact to about this) */
#define VB_NB        256     /* slots of a window: 1.28 s, later datagrams go to the last one */
#define MDI_PAUSE    1.0     /* s: no data for longer is a stop of the stream, no jitter */
#define PSI_MISS     0.5     /* s: PAT / PMT missing longer is a TR 101 290 error */
#define PCR_GAP      (27000000ULL / 10)  /* 100 ms in 27 MHz units */
#define PCR_AC_NS    500.0
/* datagrams that overtake each other: one that does not go on where the stream
 * stood waits for the missing one - this many datagrams or this long. Then it
 * is lost. Without RTP numbers there is only the 4 bit counter: with 7 packets
 * a datagram it fits again by itself after 6 to 15 of them, so fewer wait */
#define HOLD_RTP     32
#define HOLD_UDP     5
#define HOLD_S       0.1
#define PR_N         16      /* PCR intervals the usual rate is taken from */
/* the same datagram twice within this time is a repetition */
#define DUP_N        8
#define DUP_S        0.5
enum { PCRM_UNKNOWN, PCRM_CBR, PCRM_VBR };

struct psibuf {
	uint8_t data[PSI_MAX + 188];
	int len;                 /* -1 = not collecting */
};

struct service {
	int sid, type;
	int fresh;               /* read since the last psi_reset() */
	char name[NAME_MAX_LEN * 3 + 1];
	char provider[NAME_MAX_LEN * 3 + 1];
};

#define MAX_SVC 16

struct group {
	int used;
	uint32_t addr;           /* network byte order */
	unsigned id;             /* unique in this run, lets the reader see a new group */
	double cap_stop;         /* the stop that has been captured: its t_last */
	double t_first, t_last, t_psi;
	uint64_t pkts, bytes, ts_pkts;
	uint64_t cc_err, lost, tei, sync_err;
	unsigned tei_open;       /* TEI packets whose counter step has not shown up yet */
	double t_tei;            /* the last of them */
	uint64_t gaps, restarts;
	unsigned gap_last_ms, gap_max_ms;
	int rtp;
	int rtp_seq;
	int rtp_back;            /* "older" packets in a row: the sender started a new sequence */
	uint64_t rtp_lost;
	/* what waits for a datagram that was overtaken (see hold_add), by arrival */
	struct held { uint8_t *ts; int len, seq; double t; } hold[HOLD_RTP];
	int nhold;
	uint64_t reordered, duplicates;
	/* the losses with their time (loss_note), and how much really went missing */
	double t_done;           /* arrival of the last datagram that had its turn */
	unsigned ev;             /* the loss since the last PCR, 0 = none */
	struct { uint64_t d; unsigned n; } pr[PR_N];   /* PCR ticks and packets between two PCRs */
	unsigned npr;
	uint64_t pr_pos, pe_d, pe_n;     /* pe: the two PCRs around a loss */
	double ia_max;           /* the longest pause between two datagrams since the last PCR */
	uint64_t est_lo, est_hi;
	/* the last datagrams, to know one that comes twice */
	struct { uint64_t h; double t; } seen[DUP_N];
	unsigned nseen;
	/* bitrate since the last report */
	uint64_t rep_bytes, rep_pkts;
	double rep_t;
	unsigned kbps, pps;
	uint8_t last_cc[NPID];
	uint8_t dup[NPID];
	/* channel name; pat_new / sdt_new: read since the last psi_reset() */
	int psi_done, pat_seen, sdt_seen, pat_new, sdt_new;
	int pat[MAX_SVC], npat;
	struct service svc[MAX_SVC];
	int nsvc;
	/* the PMT of the first programme: what the stream carries */
	int pmt_pid;             /* 0 = not known (no PAT yet) */
	int pmt_seen, pmt_new, has_video, has_audio;
	struct psibuf psi[3];    /* PID 0, PID 0x11, the PMT's PID */
	/* -Q: the answers to the operator's general queries (see ans_query) */
	double t_rep;            /* last report for this group sent towards the ISP, < 0 = none */
	double t_frep;           /* last IGMPv1/v2 report for it that came IN, < 0 = none */
	double q_t, q_dl;        /* a general query waiting for its answer (< 0 = none), until when it is in time */
	int q_other;             /* another subscriber of the VLAN answered it (IGMPv2 report suppression) */
	/* MDI (RFC 4445) per 1 s window: a virtual buffer filled by the TS bytes
	 * as they arrive and drained at the stream's own rate in that window;
	 * DF = its swing / that rate, MLR = TS packets lost per second. The rate
	 * is known only when the window ends, so the bytes are kept per VB_BIN
	 * slot (before the slot's first datagram, after its last) and the
	 * drain applied at the close: a variable-rate stream (most IPTV) whose
	 * rate moved from one window to the next is no delivery jitter. Drained
	 * at the rate of the window before (as up to 1.x), a VBR channel going
	 * from 3 to 6 Mbit/s read as a DF of 1000 ms with the delivery even */
	double win_t;
	uint32_t vb_lo[VB_NB], vb_hi[VB_NB];
	float vb_t0[VB_NB], vb_t1[VB_NB];   /* the slot's first / last datagram, s into the window */
	uint64_t win_bytes, win_lost;
	/* the same delivery against the stream's own clock (see mdi_close):
	 * arrival time minus PCR of the window's PCRs, lowest and highest */
	double pj_t0;            /* arrival of the PCR counted from */
	uint64_t pj_pcr;         /* PCR ticks since it */
	double pj_lo, pj_hi, pj_first, pj_last;
	unsigned pj_n;
	double pj_prev;          /* the last one of the window before: a pause between two windows */
	int pj_cont;             /* pj_prev is of the same time base */
	int pj_bad;              /* a new time base within the window: not comparable */
	int vb_skip;             /* windows not judged (a new stream, a restart) */
	int mdi_hold;            /* a window that ended in silence, judged by when the data goes on */
	unsigned hold_df, hold_mlr;
	unsigned df_ms[MDI_N], mlr[MDI_N];
	unsigned mdi_n;          /* windows done; the last MDI_N are in the rings */
	/* ETSI TR 101 290: PAT / PMT missing > 0.5 s while the stream flows (P1),
	 * PCR every > 100 ms of stream time (P2), PCR accuracy > 500 ns (P2,
	 * only on a constant-rate stream, see pcr_note) */
	double t_pat, t_pmt;
	int pat_miss, pmt_miss, pcr_pid;
	uint64_t tr_pat, tr_pmt, tr_pcr_gap, tr_pcr_ac, tr_pcr_n;
	uint64_t pcr_last, pcr_lost, pcr_tei, nulls;
	int pcr_held;            /* the stream paused since the last PCR */
	int npcr;
	/* PCR accuracy: an anchor PCR and the stream time / packets since it */
	int pcr_mode;            /* PCRM_UNKNOWN, PCRM_CBR, PCRM_VBR */
	int ac_ready;            /* constant rate shown since the anchor: judged */
	unsigned ac_out;         /* PCRs off the line by a packet or more, in a row */
	uint64_t ac_pos, ac_null, ac_d, ac_pd, ac_pn;
};

static struct group groups[MAX_GROUPS];

/* multicast groups whose datagrams are not MPEG-TS (SAP / EPG announcements,
 * own data formats): only listed, so the collector knows they are no channel */
#define MAX_NONTS 16
static struct { uint32_t addr; double t_last; } nonts[MAX_NONTS];

/* DHCP replies of the operator's server to the decoders (-D): the decoder's
 * lease lives at the ISP, so only these packets show it. A ring of the last
 * ones, numbered, read by the collector. */
#define DHCP_RING 16
struct dhcp_ev {
	unsigned seq;
	long long wall;
	int type;                        /* 2 OFFER, 5 ACK, 6 NAK */
	uint8_t mac[6];
	uint32_t ip, server, mask, router, lease, t1;   /* t1 = renewal time (option 58), 0 = not sent */
	uint8_t renew;                   /* ciaddr set: the answer to a renewal (RENEWING/REBINDING), 0 = a start (INIT-REBOOT, SELECTING) */
};
static struct dhcp_ev dhcp_ring[DHCP_RING];
static unsigned dhcp_seq;
static int want_dhcp;
/* IGMP membership queries (-Q): the querier's own messages, seen on the VLAN */
static int want_igmp, want_stream = 1;
/* the decoders' reports and leaves (-M): per source MAC, the groups it
 * reported and when (monotonic), and its last leave */
static int want_members;
#define MEM_HOSTS  32
#define MEM_GROUPS 8
#define MEM_KEEP   600.0         /* s: a group not reported again for this long is forgotten */
#define MEM_HOST_KEEP 3600.0     /* s: a host silent this long is forgotten */
struct mem_host {
	int used;
	unsigned num;                /* its number in this run, never given to another decoder (the slot is) */
	uint8_t mac[6];
	uint32_t ip;                 /* IPv4 source of its last message */
	double t_last;               /* last report or leave */
	uint64_t reports, leaves;
	uint32_t grp[MEM_GROUPS];
	double t_grp[MEM_GROUPS];    /* < 0 = slot free */
	uint32_t leave_grp;
	double t_leave;              /* < 0 = none */
	int ver;                     /* version of its last report */
};
static struct mem_host members[MEM_HOSTS];
static unsigned mem_next;
static struct {
	uint64_t total, general;
	double t_gen, t_any;             /* monotonic time of the last general / any query, < 0 = none */
	uint32_t src;                    /* of the last general query */
	int ver;                         /* 1, 2 or 3 */
	unsigned max_resp_ds, qqic, qrv; /* 1/10 s, s, robustness (v3) */
} igmpq = { .t_gen = -1, .t_any = -1 };
/*
 * Did the ISP hear an answer to its general query (-Q)? Nothing in between
 * answers for the decoders here (no IGMP proxy): the router passes the query
 * down to them and their reports back up, and the ISP keeps sending a
 * channel only while reports for it come. For every group that flowed when
 * a general query came in, the first report for that group sent out of this
 * port is looked for: within the query's max response time (+ ANS_GRACE for
 * a second router or switch in between) it is "ok", later "late"; none at
 * all within ANS_WAIT after that while the stream still flowed = "miss" -
 * the decoder did not hear the query, or its report did not get out.
 * Not judged: a stream that stopped before the answer was due (switched
 * off, channel changed) or one the decoder left meanwhile; and a query that
 * another subscriber of a shared VLAN answered first (IGMPv2 hosts keep
 * quiet after hearing someone else's report: "other").
 */
#define ANS_GRACE 2.0
#define ANS_WAIT  10.0
static struct {
	uint64_t ok, late, miss, other;
	unsigned lat_ms, lat_max_ms;     /* the last answer's delay, the longest */
	uint32_t miss_grp;               /* the group of the last miss */
	double t_miss;                   /* when the answer was due, < 0 = no miss */
} ans = { .t_miss = -1 };
/* -r: no direction in a capture, every IGMP message is taken both ways */
static int pcap_mode;
/* no direction in what is read: a capture, or a copy of a switch port (-m) */
static int both_ways;
/* tests only (TSMON_PCAP_IN = source MAC): this frame of a capture counts as received */
static int pcap_in;
static unsigned next_id = 1;
static unsigned gap_ms = 500;
static uint64_t other, sock_drops;
/* -u: the VLAN is the port's PVID, its frames come untagged on the wire */
static int untagged;
static volatile sig_atomic_t stop;

__attribute__((noreturn, format(printf, 2, 3)))
static void die(int code, const char *fmt, ...)
{
	va_list ap;
	fprintf(stderr, "isp-tester-tsmon: ");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	exit(code);
}

static double mono_now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* ------------------------------------------------------------ DVB text */

static void put_u8(char **o, char *end, unsigned cp)
{
	char *p = *o;
	if (cp < 0x80) { if (p + 1 > end) return; *p++ = cp; }
	else if (cp < 0x800) { if (p + 2 > end) return; *p++ = 0xc0 | (cp >> 6); *p++ = 0x80 | (cp & 63); }
	else { if (p + 3 > end) return; *p++ = 0xe0 | (cp >> 12); *p++ = 0x80 | ((cp >> 6) & 63); *p++ = 0x80 | (cp & 63); }
	*o = p;
}

/* text that is already UTF-8: keep only well-formed sequences */
static void utf8_clean(const uint8_t *s, int n, int p, char **o, char *end)
{
	while (p < n) {
		unsigned c = s[p];
		int k = 0, j, ok = 1;
		if (c < 0x80) { if (c >= 0x20 && c != 0x7f && *o < end) *(*o)++ = c; p++; continue; }
		if (c >= 0xc2 && c <= 0xdf) k = 1;
		else if (c >= 0xe0 && c <= 0xef) k = 2;
		else if (c >= 0xf0 && c <= 0xf4) k = 3;
		else { p++; continue; }
		for (j = 1; j <= k; j++)
			if (p + j >= n || (s[p + j] & 0xc0) != 0x80) { ok = 0; break; }
		if (!ok) { p++; continue; }
		/* code point; overlong forms, surrogates and values above U+10FFFF are not valid UTF-8 */
		unsigned cp = (k == 1) ? ((c & 31) << 6) | (s[p + 1] & 63)
			: (k == 2) ? ((c & 15) << 12) | ((s[p + 1] & 63) << 6) | (s[p + 2] & 63)
			: ((c & 7) << 18) | ((s[p + 1] & 63) << 12) | ((s[p + 2] & 63) << 6) | (s[p + 3] & 63);
		if ((k == 2 && (cp < 0x800 || (cp >= 0xd800 && cp <= 0xdfff))) || (k == 3 && (cp < 0x10000 || cp > 0x10ffff))) {
			p++;
			continue;
		}
		/* DVB control codes in UTF-8 text are U+E080..U+E09F */
		if (cp == 0xe08a) put_u8(o, end, ' ');       /* a line break */
		else if (!(cp >= 0xe080 && cp <= 0xe09f) && *o + k + 1 <= end) {
			memcpy(*o, s + p, k + 1);
			*o += k + 1;
		}
		p += k + 1;
	}
}

/* DVB string (EN 300 468 annex A) -> UTF-8 */
static void dvb_text(const uint8_t *s, int n, char *out, size_t outsz)
{
	char *o = out, *end = out + outsz - 1;
	int p = 0, tbl;                  /* 0 = ISO 6937, 1..16 = ISO 8859-n, -1 = ASCII only */

	*out = 0;
	if (n <= 0) return;
	unsigned b = s[0];
	if (b >= 0x20) tbl = 0;
	else if (b >= 0x01 && b <= 0x0b) { tbl = b + 4; p = 1; }
	else if (b == 0x10 && n >= 3) { tbl = s[2]; p = 3; if (tbl < 1 || tbl > 16) tbl = -1; }
	else if (b == 0x15) { utf8_clean(s, n, 1, &o, end); *o = 0; return; }
	else if (b == 0x11) {
		/* UCS-2, big-endian */
		for (p = 1; p + 1 < n; p += 2) {
			unsigned cp = (s[p] << 8) | s[p + 1];
			if (cp == 0xe08a) cp = ' ';      /* a line break */
			if (cp >= 0x20 && !(cp >= 0x7f && cp <= 0x9f) && !(cp >= 0xd800 && cp <= 0xdfff) && !(cp >= 0xe080 && cp <= 0xe09f))
				put_u8(&o, end, cp);
		}
		*o = 0;
		return;
	}
	else { tbl = -1; p = 1; }        /* GB2312, Big5, KSC: only the ASCII part */

	while (p < n) {
		unsigned c = s[p++], cp = 0;
		if (c < 0x20 || c == 0x7f) continue;
		if (c < 0x80) { put_u8(&o, end, c); continue; }
		if (c < 0xa0) {
			/* control codes: 0x8a is a line break, the rest is emphasis on/off */
			if (c == 0x8a) put_u8(&o, end, ' ');
			continue;
		}
		if (tbl == 0) {
			if (c >= 0xc1 && c <= 0xcf) {
				size_t i;
				int is_acc = 0;
				for (i = 0; i < sizeof(acc6937) / sizeof(acc6937[0]); i++)
					if (acc6937[i].acc == c) { is_acc = 1; break; }
				if (is_acc) {
					if (p >= n) break;
					unsigned l = s[p++];
					/* accent with a letter it does not combine with: keep the letter */
					cp = l;
					for (i = 0; i < sizeof(acc6937) / sizeof(acc6937[0]); i++)
						if (acc6937[i].acc == c && (uint8_t)acc6937[i].base == l) { cp = acc6937[i].cp; break; }
				}
				else
					cp = iso6937[c - 0xa0];
			}
			else
				cp = iso6937[c - 0xa0];
		}
		else if (tbl > 0)
			cp = iso8859[tbl][c - 0xa0];
		if (cp) put_u8(&o, end, cp);
	}
	*o = 0;
}

/* collapse white space, trim, at most NAME_MAX_LEN characters */
static void clean_name(char *s)
{
	char *r = s, *w = s;
	int sp = 0, chars = 0;
	while (*r == ' ' || *r == '\t' || *r == '\n') r++;
	while (*r) {
		if (*r == ' ' || *r == '\t' || *r == '\n') { sp = 1; r++; continue; }
		if (sp) {
			if (chars >= NAME_MAX_LEN) break;
			*w++ = ' '; chars++; sp = 0;
		}
		if (((uint8_t)*r & 0xc0) != 0x80) {
			if (chars >= NAME_MAX_LEN) break;
			chars++;
		}
		*w++ = *r++;
	}
	*w = 0;
}

/* --------------------------------------------------------------- PSI */

static uint32_t crc_tab[256];

static void crc_init(void)
{
	for (uint32_t i = 0; i < 256; i++) {
		uint32_t c = i << 24;
		for (int j = 0; j < 8; j++)
			c = (c & 0x80000000) ? (c << 1) ^ 0x04c11db7 : (c << 1);
		crc_tab[i] = c;
	}
}

/* CRC-32/MPEG-2 over a whole section (including its CRC): 0 when intact */
static int crc32_ok(const uint8_t *s, int n)
{
	uint32_t crc = 0xffffffff;
	for (int i = 0; i < n; i++)
		crc = (crc << 8) ^ crc_tab[((crc >> 24) ^ s[i]) & 255];
	return crc == 0;
}

/* the PAT of the stream names the service sid */
static int in_pat(const struct group *g, int sid)
{
	for (int i = 0; i < g->npat; i++)
		if (g->pat[i] == sid) return 1;
	return 0;
}

static void parse_section(struct group *g, const uint8_t *s, int n)
{
	int tid = s[0];
	if (n < 12 || !(s[1] & 0x80) || !crc32_ok(s, n)) return;
	/* current_next_indicator: ignore tables that are not in force yet */
	if (!(s[5] & 1)) return;

	if (tid == 0x00) {
		int pmt = 0;
		g->npat = 0;
		for (int p = 8; p + 4 <= n - 4; p += 4) {
			int pn = (s[p] << 8) | s[p + 1];
			if (!pn) continue;           /* the NIT, not a programme */
			if (g->npat < MAX_SVC) g->pat[g->npat++] = pn;
			if (!pmt) pmt = ((s[p + 2] & 0x1f) << 8) | s[p + 3];
		}
		/* 0 and 0x11 are the PAT and SDT themselves: not a valid PMT PID */
		if (pmt == 0 || pmt == 0x11 || pmt == 0x1fff) pmt = 0;
		if (pmt != g->pmt_pid) {
			g->pmt_pid = pmt;
			g->pmt_seen = g->pmt_new = 0;
			/* the time of the old one says nothing about the new one (or
			 * about a stream without a PMT): it was "PMT missing" */
			g->t_pmt = -1;
			g->pmt_miss = 0;
			g->psi[2].len = -1;
		}
		g->pat_seen = g->pat_new = 1;
	}
	else if (tid == 0x02) {
		/* PMT: the elementary streams. Video and audio by their stream type
		 * (or, for type 6 "private PES", by the descriptor of the codec) */
		int pil = ((s[10] & 0x0f) << 8) | s[11];
		int p = 12 + pil, v = 0, a = 0;
		int pcr = ((s[8] & 0x1f) << 8) | s[9];
		if (pcr != g->pcr_pid) { g->pcr_pid = (pcr == 0x1fff) ? 0 : pcr; g->npcr = 0; }
		while (p + 5 <= n - 4) {
			int st = s[p], esl = ((s[p + 3] & 0x0f) << 8) | s[p + 4];
			int d = p + 5, dend = d + esl;
			if (dend > n - 4) break;
			switch (st) {
			case 0x01: case 0x02: case 0x10: case 0x1b: case 0x20: case 0x24: case 0x33: case 0x42: case 0xd1: case 0xea:
				v = 1; break;
			case 0x03: case 0x04: case 0x0f: case 0x11: case 0x1c: case 0x2d: case 0x81: case 0x87:
				a = 1; break;
			case 0x06:
				/* AC-3, E-AC-3, DTS, AAC, extension (AC-4, DTS-HD) descriptors */
				while (d + 2 <= dend) {
					int tag = s[d];
					if (tag == 0x6a || tag == 0x7a || tag == 0x7b || tag == 0x7c || tag == 0x7f) { a = 1; break; }
					d += 2 + s[d + 1];
				}
				break;
			}
			p = dend;
		}
		g->has_video = v;
		g->has_audio = a;
		g->pmt_seen = g->pmt_new = 1;
	}
	else if (tid == 0x42) {
		/* SDT of this transport stream (0x46 = other streams: skip) */
		int p = 11;
		g->sdt_seen = g->sdt_new = 1;
		while (p + 5 <= n - 4) {
			int sid = (s[p] << 8) | s[p + 1];
			int dl = ((s[p + 3] & 0x0f) << 8) | s[p + 4];
			int d = p + 5, dend = d + dl;
			if (dend > n - 4) break;
			while (d + 2 <= dend) {
				int tag = s[d], len = s[d + 1];
				if (d + 2 + len > dend) break;
				if (tag == 0x48 && len >= 3) {
					int st = s[d + 2], pl = s[d + 3];
					int nl = (4 + pl < len + 2) ? s[d + 4 + pl] : 0;
					if (5 + pl + nl <= len + 2) {
						char name[sizeof(g->svc[0].name)];
						dvb_text(s + d + 5 + pl, nl, name, sizeof(name));
						clean_name(name);
						if (*name) {
							int i;
							for (i = 0; i < g->nsvc; i++)
								if (g->svc[i].sid == sid) break;
							if (i == g->nsvc && g->nsvc < MAX_SVC) g->nsvc++;
							/* the table is full (the SDT of a whole transponder kept
							 * on one channel): the PAT's own service goes first */
							if (i == MAX_SVC && in_pat(g, sid))
								for (i = 0; i < MAX_SVC && in_pat(g, g->svc[i].sid); i++);
							if (i < g->nsvc) {
								struct service *sv = &g->svc[i];
								sv->sid = sid;
								sv->type = st;
								sv->fresh = 1;
								strcpy(sv->name, name);
								dvb_text(s + d + 4, pl, sv->provider, sizeof(sv->provider));
								clean_name(sv->provider);
							}
						}
					}
				}
				d += 2 + len;
			}
			p = dend;
		}
	}
	/* done only with both tables read again: on a refresh the PAT (sent
	 * every 100 ms) comes long before the SDT (every 2 s), and the service
	 * known from the last read matched it at once, so a renamed channel
	 * kept its old name for good */
	/* (the service itself, not only the SDT: it may be in a later section) */
	/* (and the PMT read again: what the stream carries is wanted too) */
	if (g->pat_new && g->sdt_new && g->nsvc && (g->pmt_new || !g->pmt_pid)) {
		for (int i = 0; i < g->npat; i++)
			for (int j = 0; j < g->nsvc; j++)
				if (g->svc[j].sid == g->pat[i] && g->svc[j].fresh) { g->psi_done = 1; return; }
	}
}

static void psi_drain(struct group *g, struct psibuf *st)
{
	while (st->len >= 3) {
		if (st->data[0] == 0xff) { st->len = -1; break; }
		int sl = (((st->data[1] & 0x0f) << 8) | st->data[2]) + 3;
		if (sl > PSI_MAX) { st->len = -1; break; }
		if (st->len < sl) break;
		parse_section(g, st->data, sl);
		if (st->len > sl) {
			memmove(st->data, st->data + sl, st->len - sl);
			st->len -= sl;
		}
		else
			st->len = -1;
	}
}

static void psi_add(struct psibuf *st, const uint8_t *p, int n)
{
	if (st->len < 0 || n <= 0) return;
	if (st->len + n > (int)sizeof(st->data)) { st->len = -1; return; }
	memcpy(st->data + st->len, p, n);
	st->len += n;
}

/* collect PSI sections of PID 0 / 0x11 / the PMT from one TS packet */
static void psi_packet(struct group *g, int pid, const uint8_t *q, int x1, int afc)
{
	struct psibuf *st = &g->psi[pid == 0 ? 0 : pid == 0x11 ? 1 : 2];
	int off = 4, end = 188;
	if (afc & 2) off += 1 + q[4];
	if (off >= end) return;

	if (x1 & 0x40) {
		int ptr = q[off++];
		if (st->len >= 0 && off + ptr <= end)
			psi_add(st, q + off, ptr);
		psi_drain(g, st);
		off += ptr;
		if (off < end) {
			st->len = 0;
			psi_add(st, q + off, end - off);
		}
		else
			st->len = -1;
	}
	else if (st->len >= 0)
		psi_add(st, q + off, end - off);
	else
		return;
	psi_drain(g, st);
}

/* the service this stream carries: the one the PAT names, else the only one */
static const struct service *group_service(const struct group *g)
{
	for (int i = 0; i < g->npat; i++)
		for (int j = 0; j < g->nsvc; j++)
			if (g->svc[j].sid == g->pat[i]) return &g->svc[j];
	return (g->nsvc == 1) ? &g->svc[0] : NULL;
}

/* ------------------------------------------------------------ groups */

static void psi_reset(struct group *g)
{
	g->psi_done = 0;
	g->pat_new = g->sdt_new = g->pmt_new = 0;
	for (int i = 0; i < g->nsvc; i++) g->svc[i].fresh = 0;
	g->psi[0].len = g->psi[1].len = g->psi[2].len = -1;
}

static void cc_reset(struct group *g)
{
	memset(g->last_cc, CC_NONE, sizeof(g->last_cc));
	memset(g->dup, 0, sizeof(g->dup));
	g->rtp_seq = -1;
	g->rtp_back = 0;
	g->tei_open = 0;
	g->npcr = 0;             /* a new time base: its first PCR has none before it */
	g->npr = 0;
	g->pe_d = g->pe_n = 0;
	g->ev = 0;
}

/* the last report sent towards the ISP per group, kept apart from the
 * streams: a join report comes before the channel's first packet, and a
 * stream is forgotten after GROUP_IDLE s without data */
#define MAX_REPS 64
static struct { uint32_t addr; double t; } reps[MAX_REPS];

static void rep_note(uint32_t addr, double t)
{
	int slot = 0;
	for (int i = 0; i < MAX_REPS; i++) {
		if (reps[i].addr == addr) { slot = i; break; }
		if (reps[i].t < reps[slot].t || (!reps[i].addr && reps[slot].addr)) slot = i;
	}
	reps[slot].addr = addr;
	reps[slot].t = t;
}

static double rep_last(uint32_t addr)
{
	for (int i = 0; i < MAX_REPS; i++)
		if (reps[i].addr == addr) return reps[i].t;
	return -1;
}

static struct group *group_get(uint32_t addr, double t)
{
	struct group *free_g = NULL, *oldest = NULL;
	for (int i = 0; i < MAX_GROUPS; i++) {
		struct group *g = &groups[i];
		if (g->used && g->addr == addr) return g;
		if (!g->used && !free_g) free_g = g;
		if (g->used && (!oldest || g->t_last < oldest->t_last)) oldest = g;
	}
	struct group *g = free_g ? free_g : oldest;
	while (g->nhold) free(g->hold[--g->nhold].ts);
	memset(g, 0, sizeof(*g));
	g->used = 1;
	g->addr = addr;
	g->id = next_id++;
	g->t_first = g->t_psi = g->rep_t = t;
	g->t_last = g->t_done = -1; /* no datagram yet */
	g->t_frep = g->q_t = g->q_dl = -1;
	g->t_rep = rep_last(addr);
	g->t_pat = g->t_pmt = -1;
	g->vb_skip = 2;
	g->win_t = t;
	memset(g->vb_lo, 0xff, sizeof(g->vb_lo));
	cc_reset(g);
	psi_reset(g);
	return g;
}

static void groups_expire(double t)
{
	for (int i = 0; i < MAX_GROUPS; i++)
		if (groups[i].used && groups[i].t_last >= 0 && t - groups[i].t_last > GROUP_IDLE)
			groups[i].used = 0;
	for (int i = 0; i < MAX_NONTS; i++)
		if (nonts[i].addr && t - nonts[i].t_last > GROUP_IDLE)
			nonts[i].addr = 0;
}

/* --------------------------------------------------- one datagram */

/* a datagram of addr that is not MPEG-TS (its group is not counted as a
 * stream); a group that carries TS is never listed here */
static void nonts_note(uint32_t addr, double t)
{
	int free_i = -1, old_i = 0;
	for (int i = 0; i < MAX_GROUPS; i++)
		if (groups[i].used && groups[i].addr == addr && groups[i].ts_pkts) return;
	for (int i = 0; i < MAX_NONTS; i++) {
		if (nonts[i].addr == addr) { nonts[i].t_last = t; return; }
		if (!nonts[i].addr) { if (free_i < 0) free_i = i; }
		else if (nonts[i].t_last < nonts[old_i].t_last) old_i = i;
	}
	int i = free_i >= 0 ? free_i : old_i;
	nonts[i].addr = addr;
	nonts[i].t_last = t;
}

/* the group carries TS after all (its first datagram was an FEC or a damaged
 * one): no "data" group any more, at once and not after half a minute */
static void nonts_drop(uint32_t addr)
{
	for (int i = 0; i < MAX_NONTS; i++)
		if (nonts[i].addr == addr) nonts[i].addr = 0;
}

static inline unsigned be16(const uint8_t *p) { return (p[0] << 8) | p[1]; }

/* IGMPv3 (RFC 3376 4.2.12): a host in INCLUDE mode (source-specific
 * multicast) leaves with BLOCK_OLD_SOURCES (6), not with an empty INCLUDE.
 * With another record of the group in the same report (ALLOW, EXCLUDE...) it
 * only changed its sources */
static int v3_block_leave(const uint8_t *g, int n, uint32_t grp)
{
	int nrec = be16(g + 6), p = 8, other_rec = 0, block = 0;
	for (int r = 0; r < nrec && p + 8 <= n; r++) {
		uint32_t a;
		memcpy(&a, g + p + 4, 4);
		if (a == grp) {
			if (g[p] == 6 && be16(g + p + 2) > 0) block = 1;
			else other_rec = 1;
		}
		p += 8 + 4 * be16(g + p + 2) + 4 * g[p + 1];
	}
	return block && !other_rec;
}

/* BOOTP/DHCP reply (server port 67 -> client port 68), b = UDP payload */
static void dhcp_frame(const uint8_t *b, int n)
{
	if (n < 240 || b[0] != 2 || b[1] != 1 || b[2] != 6) return;
	if (b[236] != 0x63 || b[237] != 0x82 || b[238] != 0x53 || b[239] != 0x63) return;
	struct dhcp_ev e;
	memset(&e, 0, sizeof(e));
	for (int p = 240; p < n; ) {
		int code = b[p];
		if (code == 0) { p++; continue; }
		if (code == 255 || p + 1 >= n) break;
		int len = b[p + 1];
		const uint8_t *v = b + p + 2;
		if (p + 2 + len > n) break;
		if (code == 53 && len >= 1) e.type = v[0];
		else if (code == 51 && len >= 4) e.lease = ((uint32_t)v[0] << 24) | (v[1] << 16) | (v[2] << 8) | v[3];
		else if (code == 58 && len >= 4) e.t1 = ((uint32_t)v[0] << 24) | (v[1] << 16) | (v[2] << 8) | v[3];
		else if (code == 54 && len >= 4) memcpy(&e.server, v, 4);
		else if (code == 1 && len >= 4) memcpy(&e.mask, v, 4);
		else if (code == 3 && len >= 4) memcpy(&e.router, v, 4);
		p += 2 + len;
	}
	if (e.type != 2 && e.type != 5 && e.type != 6) return;
	memcpy(e.mac, b + 28, 6);
	memcpy(&e.ip, b + 16, 4);
	/* the server copies ciaddr from the REQUEST (RFC 2131, table 3): only a
	 * client that still holds its address and renews it sets it */
	e.renew = (b[12] | b[13] | b[14] | b[15]) != 0;
	e.seq = ++dhcp_seq;
	e.wall = (long long)time(NULL);
	dhcp_ring[e.seq % DHCP_RING] = e;
}

static struct mem_host *mem_get(const uint8_t *mac, double t)
{
	struct mem_host *free_h = NULL, *oldest = NULL;
	for (int i = 0; i < MEM_HOSTS; i++) {
		struct mem_host *h = &members[i];
		if (h->used && !memcmp(h->mac, mac, 6)) return h;
		if (!h->used && !free_h) free_h = h;
		if (h->used && (!oldest || h->t_last < oldest->t_last)) oldest = h;
	}
	struct mem_host *h = free_h ? free_h : oldest;
	memset(h, 0, sizeof(*h));
	h->used = 1;
	h->num = ++mem_next;
	memcpy(h->mac, mac, 6);
	h->t_leave = -1;
	for (int i = 0; i < MEM_GROUPS; i++) h->t_grp[i] = -1;
	h->t_last = t;
	return h;
}

/* 224.0.0.x (all hosts, all routers, IGMPv3 reports...) is no channel, nor
 * SSDP / SLP (239.255.255.250 / .253), which decoders join and leave on their
 * own: such a leave took the place of the leave of the channel (only the last
 * one is kept), and while it watched the decoder looked switched off */
static int mem_skip(uint32_t grp)
{
	uint32_t a = ntohl(grp);
	return (a & 0xffffff00) == 0xe0000000 || (a & 0xf0000000) != 0xe0000000 ||
		a == 0xeffffffa || a == 0xeffffffd;
}

static void mem_join(struct mem_host *h, uint32_t grp, double t)
{
	int slot = -1, old = 0;
	if (mem_skip(grp)) return;
	for (int i = 0; i < MEM_GROUPS; i++) {
		if (h->t_grp[i] >= 0 && h->grp[i] == grp) { slot = i; break; }
		if (slot < 0 && h->t_grp[i] < 0) slot = i;
		if (h->t_grp[i] < h->t_grp[old]) old = i;
	}
	if (slot < 0) slot = old;
	h->grp[slot] = grp;
	h->t_grp[slot] = t;
}

static void mem_leave(struct mem_host *h, uint32_t grp, double t)
{
	if (mem_skip(grp)) return;
	for (int i = 0; i < MEM_GROUPS; i++)
		if (h->t_grp[i] >= 0 && h->grp[i] == grp) h->t_grp[i] = -1;
	h->leave_grp = grp;
	h->t_leave = t;
	h->leaves++;
}

/* a decoder's own message: v1/v2 report, v2 leave, v3 report (RFC 3376
 * 4.2: group records; INCLUDE with no source = leave, EXCLUDE = join) */
static void member_frame(const uint8_t *g, int n, const uint8_t *src, const uint8_t *mac, double t)
{
	if (n < 8 || (g[0] != 0x12 && g[0] != 0x16 && g[0] != 0x17 && g[0] != 0x22)) return;
	uint32_t grp;
	/* a message about no channel at all (SSDP / SLP of a TV, a phone or
	 * the decoder's UPnP stack) is no sign of a decoder: it took one of the
	 * MEM_HOSTS places (pushing out a decoder silent by report suppression),
	 * counted as one of its reports and kept a forgotten host alive */
	if (g[0] == 0x22) {
		int nrec = be16(g + 6), p = 8, any = 0;
		for (int r = 0; r < nrec && p + 8 <= n; r++) {
			memcpy(&grp, g + p + 4, 4);
			if (!mem_skip(grp)) { any = 1; break; }
			p += 8 + 4 * be16(g + p + 2) + 4 * g[p + 1];
		}
		if (!any) return;
	}
	else {
		memcpy(&grp, g + 4, 4);
		if (mem_skip(grp)) return;
	}
	struct mem_host *h = mem_get(mac, t);
	memcpy(&h->ip, src, 4);
	h->t_last = t;
	if (g[0] == 0x22) {
		int nrec = be16(g + 6), p = 8;
		int joins = 0;
		h->ver = 3;
		for (int r = 0; r < nrec && p + 8 <= n; r++) {
			int type = g[p], aux = g[p + 1], ns = be16(g + p + 2);
			memcpy(&grp, g + p + 4, 4);
			if (type == 2 || type == 4 || type == 5 || ((type == 1 || type == 3) && ns > 0)) { mem_join(h, grp, t); joins += !mem_skip(grp); }
			else if (((type == 1 || type == 3) && ns == 0) || (type == 6 && v3_block_leave(g, n, grp))) mem_leave(h, grp, t);
			p += 8 + 4 * ns + 4 * aux;
		}
		if (joins) h->reports++;
		return;
	}
	memcpy(&grp, g + 4, 4);
	if (g[0] == 0x17) { mem_leave(h, grp, t); return; }
	h->ver = (g[0] == 0x12) ? 1 : 2;
	h->reports++;
	mem_join(h, grp, t);
}

static void members_expire(double t)
{
	for (int i = 0; i < MEM_HOSTS; i++) {
		struct mem_host *h = &members[i];
		if (!h->used) continue;
		if (t - h->t_last > MEM_HOST_KEEP) { h->used = 0; continue; }
		for (int j = 0; j < MEM_GROUPS; j++)
			if (h->t_grp[j] >= 0 && t - h->t_grp[j] > MEM_KEEP) h->t_grp[j] = -1;
	}
}

/* the followed group of addr, NULL = no stream of it */
static struct group *group_find(uint32_t addr)
{
	for (int i = 0; i < MAX_GROUPS; i++)
		if (groups[i].used && groups[i].addr == addr) return &groups[i];
	return NULL;
}

/* a query of g with no answer yet: judged once its time is over (force: a
 * new query came, the old one is judged now or dropped) */
static void ans_settle(struct group *g, double t, int force)
{
	if (g->q_t < 0) return;
	if (!force && t < g->q_dl + ANS_WAIT) return;
	/* not due yet, or the stream stopped before it was: nothing to judge */
	if (t > g->q_dl && g->t_last >= g->q_dl) {
		if (g->q_other) ans.other++;
		else { ans.miss++; ans.miss_grp = g->addr; ans.t_miss = g->q_dl; }
	}
	g->q_t = -1;
}

/* a general query came in: every group flowing now waits for its answer */
static void ans_query(double t, double max_resp)
{
	for (int i = 0; i < MAX_GROUPS; i++) {
		struct group *g = &groups[i];
		if (!g->used || g->t_last < 0 || t - g->t_last > 2.0) continue;
		ans_settle(g, t, 1);
		g->q_t = t;
		g->q_dl = t + max_resp + ANS_GRACE;
		g->q_other = 0;
	}
}

/* a report for grp: out = sent towards the ISP by a decoder here, else
 * another subscriber's coming in (a shared VLAN) */
static void ans_report(uint32_t grp, double t, int out)
{
	if (out) rep_note(grp, t);
	struct group *g = group_find(grp);
	if (!g) return;
	if (!out) { g->t_frep = t; if (g->q_t >= 0 && t >= g->q_t) g->q_other = 1; return; }
	g->t_rep = t;
	if (g->q_t < 0 || t < g->q_t) return;
	unsigned ms = (unsigned)((t - g->q_t) * 1000 + 0.5);
	if (t <= g->q_dl) ans.ok++; else ans.late++;
	ans.lat_ms = ms;
	if (ms > ans.lat_max_ms) ans.lat_max_ms = ms;
	g->q_t = -1;
}

/* the groups an IGMP report or leave is about, for the answers (-Q) */
static void ans_frame(const uint8_t *g, int n, double t, int out)
{
	uint32_t grp;
	if (n < 8) return;
	if (g[0] == 0x12 || g[0] == 0x16) { memcpy(&grp, g + 4, 4); ans_report(grp, t, out); return; }
	if (g[0] == 0x17 && out) {
		/* the decoder left it: no answer is due any more */
		memcpy(&grp, g + 4, 4);
		struct group *x = group_find(grp);
		if (x) x->q_t = -1;
		return;
	}
	if (g[0] != 0x22 || !out) return;    /* IGMPv3 has no report suppression */
	int nrec = be16(g + 6), p = 8;
	for (int r = 0; r < nrec && p + 8 <= n; r++) {
		int type = g[p], aux = g[p + 1], ns = be16(g + p + 2);
		memcpy(&grp, g + p + 4, 4);
		if (type == 2 || type == 4 || ((type == 1 || type == 3 || type == 5) && ns > 0)) ans_report(grp, t, 1);
		else if (((type == 1 || type == 3) && ns == 0) || (type == 6 && v3_block_leave(g, n, grp))) {
			struct group *x = group_find(grp);
			if (x) x->q_t = -1;
		}
		p += 8 + 4 * ns + 4 * aux;
	}
}

/* queries whose answer is over due are judged (once a second) */
static void ans_expire(double t)
{
	for (int i = 0; i < MAX_GROUPS; i++)
		if (groups[i].used) ans_settle(&groups[i], t, 0);
}

/*
 * The IGMP journal (-Q / -M): every IGMP message on the ISP-side port, both
 * ways, with its time - kept for JRN_KEEP s and handed to the collector.
 * The counters above say how often; a freeze needs the order: did a leave
 * for the channel go out before it stopped (a decoder here left it: a
 * channel change, standby), did the ISP ask about that one group just
 * before (it got a leave - from here, or from someone else on its side), was
 * the last report long ago (nothing here asked for it any more). Only that
 * order tells the operator's fault from the home side's.
 *   G general query in   Q group-specific query in   r another subscriber's report in
 *   R report out (join or refresh)   L leave out
 * h = the number of the decoder that sent it, mr = a query's max response time (1/10 s)
 */
#define JRN_RING 96
#define JRN_KEEP 180.0
struct jrn_ev {
	unsigned seq;
	double t;                /* monotonic */
	double wall;             /* realtime, s with ms */
	char k;
	uint32_t grp;            /* 0 = general query */
	int host;                /* number (members[].num) of the decoder that sent it, -1 = not known */
	unsigned mr;             /* a query's max response time, 1/10 s */
	int own;                 /* sent by the port itself (isp-tester-igmp), not passed on for a decoder */
};
/* the address of the port listened on, for jrn_ev.own; all zero = not known */
static uint8_t port_mac[6];
static struct jrn_ev jrn[JRN_RING];
static unsigned jrn_seq;

static double wall_now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

/*
 * When a datagram came: the kernel's stamp of each one (SO_TIMESTAMPNS), not the
 * moment it was read. Up to RX_BATCH were read at once and all got that one time:
 * on a busy router a pause and a DF that were not there, and an answer to a
 * query that looked faster than it was.
 * The stamps are of the wall clock, which may be set at any time; the rest here
 * counts by the monotonic one. off = wall - monotonic now, off_was = before the
 * last step, step_t = when that was noticed.
 */
#define STEP_S 0.005         /* s: more than this between two readings is a step, not NTP's slewing */
#define STAMP_OLD 5.0        /* s a datagram may have waited to be read */
static struct { int on; double off, off_was, step_t, delay; } rx = { .step_t = -1 };

static void rx_clock(double mono, double wall)
{
	double off = wall - mono, d = off - rx.off;
	if (rx.on && (d > STEP_S || d < -STEP_S)) { rx.off_was = rx.off; rx.step_t = mono; }
	rx.off = off;
	rx.on = 1;
}

/* the monotonic time of a stamp, now = when it was read. One from before a step
 * fits the offset of before: of two that are possible the later one (the other
 * would lie the whole step back) */
static double rx_time(double stamp, double now)
{
	double t = stamp - rx.off, u;
	int ok = t <= now + 0.001 && t >= now - STAMP_OLD;
	if (rx.step_t >= 0 && now - rx.step_t < STAMP_OLD) {
		u = stamp - rx.off_was;
		if (u <= now + 0.001 && u >= now - STAMP_OLD && (!ok || u > t)) { t = u; ok = 1; }
	}
	if (!ok || t > now) return now;
	if (now - t > rx.delay) rx.delay = now - t;
	return t;
}

/* in a capture the frame's own time is all there is (its wall clock too) */
static double jrn_wall(double t)
{
	return pcap_mode ? t : rx.on ? t + rx.off : wall_now();
}

static int host_num(const uint8_t *mac)
{
	if (!mac) return -1;
	for (int i = 0; i < MEM_HOSTS; i++)
		if (members[i].used && !memcmp(members[i].mac, mac, 6)) return (int)members[i].num;
	return -1;
}

static void jrn_add(char k, uint32_t grp, double t, const uint8_t *mac, unsigned mr)
{
	if (grp && mem_skip(grp)) return;
	struct jrn_ev *e = &jrn[++jrn_seq % JRN_RING];
	e->seq = jrn_seq;
	e->t = t;
	e->wall = jrn_wall(t);
	e->k = k;
	e->grp = grp;
	e->host = host_num(mac);
	e->own = mac && (port_mac[0] | port_mac[1] | port_mac[2] | port_mac[3] | port_mac[4] | port_mac[5]) && !memcmp(mac, port_mac, 6);
	e->mr = mr;
}

/*
 * How long the ISP takes to start a channel asked for: from a report sent
 * out for a group that does not flow (a join) to its first datagram. The
 * operator's multicast replication, not anything at home: a zap that takes
 * 5 s, or a channel that comes only at the next query, is its side.
 * JOIN_WAIT s without data: no answer (ms = -1) - outside the subscription,
 * or not sent. A ring of the last results.
 */
#define JOIN_PEND 8
#define JOIN_RING 16
#define JOIN_WAIT 15.0
#define JOIN_PMT  5.0       /* s after the first datagram to wait for the PMT */
/* data_ms >= 0: the first datagram came, the PMT is awaited (the decoder
 * can show the picture only after it: the time of a channel change) */
static struct { uint32_t grp; double t, wall, t_data; int data_ms; } join_pend[JOIN_PEND];
static int join_wait_pmt;  /* joins waiting for their PMT: the TS loop looks only then */
struct join_res { unsigned seq; uint32_t grp; int ms, pmt_ms; double wall; };
static struct join_res join_ring[JOIN_RING];
static unsigned join_seq;

static void join_done(int i, int ms, int pmt_ms)
{
	struct join_res *r = &join_ring[++join_seq % JOIN_RING];
	r->seq = join_seq;
	r->grp = join_pend[i].grp;
	r->ms = ms;
	r->pmt_ms = pmt_ms;
	r->wall = join_pend[i].wall;
	if (join_pend[i].data_ms >= 0 && join_wait_pmt > 0) join_wait_pmt--;
	join_pend[i].grp = 0;
}

/* a report out for grp: a join when the group does not flow now */
static void join_note(uint32_t grp, double t)
{
	if (mem_skip(grp)) return;
	struct group *g = group_find(grp);
	if (g && g->t_last >= 0 && t - g->t_last <= 2.0) return;
	int free_i = -1;
	for (int i = 0; i < JOIN_PEND; i++) {
		if (join_pend[i].grp == grp) return;     /* the first report counts */
		if (!join_pend[i].grp && free_i < 0) free_i = i;
	}
	if (free_i < 0) return;
	join_pend[free_i].grp = grp;
	join_pend[free_i].t = t;
	join_pend[free_i].wall = jrn_wall(t);
	join_pend[free_i].data_ms = -1;
}

/* a leave out for grp before its data came: nobody waits for it any more.
 * Kept, a channel zapped past and come back to a few seconds later was
 * timed from the first join - "the ISP took 8 s to start it" */
static void join_left(uint32_t grp)
{
	for (int i = 0; i < JOIN_PEND; i++)
		if (join_pend[i].grp == grp && join_pend[i].data_ms < 0) join_pend[i].grp = 0;
}

/* the first datagram of addr since it was asked for */
static void join_data(uint32_t addr, double t)
{
	for (int i = 0; i < JOIN_PEND; i++)
		if (join_pend[i].grp == addr && join_pend[i].data_ms < 0) {
			double d = t - join_pend[i].t;
			join_pend[i].data_ms = d < 0 ? 0 : (int)(d * 1000 + 0.5);
			join_pend[i].t_data = t;
			join_wait_pmt++;
			return;
		}
}

/* the first PMT of addr after its first datagram */
static void join_pmt(uint32_t addr, double t)
{
	for (int i = 0; i < JOIN_PEND; i++)
		if (join_pend[i].grp == addr && join_pend[i].data_ms >= 0) {
			double d = t - join_pend[i].t;
			join_done(i, join_pend[i].data_ms, d < 0 ? 0 : (int)(d * 1000 + 0.5));
			return;
		}
}

static void join_expire(double t)
{
	for (int i = 0; i < JOIN_PEND; i++) {
		if (!join_pend[i].grp) continue;
		/* data, but no PMT (not a TV stream, or the PAT / PMT is missing) */
		if (join_pend[i].data_ms >= 0) { if (t - join_pend[i].t_data > JOIN_PMT) join_done(i, join_pend[i].data_ms, -1); }
		else if (t - join_pend[i].t > JOIN_WAIT) join_done(i, -1, -1);
	}
}

/*
 * A decoder here left a channel and asked for it again soon after (zapped away
 * and back): the ISP stops sending it for a moment and the counters start
 * over, as after GAP_RESET - compared with those from before, every such zap
 * was up to 15 packets "lost" per PID and a pause of seconds. Only when nobody
 * else here watched it at the leave (-M): with another decoder on it the
 * stream has no reason to stop, and what it misses is a loss.
 */
#define REJOIN_MAX  16
#define REJOIN_GAP  0.1      /* s: the stream really stopped */
#define REJOIN_TAIL 5.0      /* s the ISP may go on sending after a leave */
#define REJOIN_WAIT 5.0      /* s from the report to the data */
#define REJOIN_FLOW 1.5      /* s the old data may still flow after the report */
#define WATCH_KEEP  260.0    /* s a report counts as watching (IGMPv2 membership) */
static struct { uint32_t addr; double t_lv, t_rj; } rejoin[REJOIN_MAX];

static void rejoin_leave(uint32_t grp, double t)
{
	if (mem_skip(grp)) return;
	int slot = 0;
	for (int i = 0; i < REJOIN_MAX; i++) {
		if (rejoin[i].addr == grp) { slot = i; break; }
		if (rejoin[i].t_lv < rejoin[slot].t_lv) slot = i;
	}
	/* (its own place in members[] was cleared before, see handle_frame) */
	for (int i = 0; i < MEM_HOSTS; i++)
		for (int j = 0; members[i].used && j < MEM_GROUPS; j++)
			if (members[i].t_grp[j] >= 0 && members[i].grp[j] == grp && t - members[i].t_grp[j] <= WATCH_KEEP) {
				if (rejoin[slot].addr == grp) rejoin[slot].addr = 0;
				return;
			}
	rejoin[slot].addr = grp;
	rejoin[slot].t_lv = t;
	rejoin[slot].t_rj = -1;
}

static void rejoin_report(uint32_t grp, double t)
{
	for (int i = 0; i < REJOIN_MAX; i++)
		if (rejoin[i].addr == grp && rejoin[i].t_rj < 0) rejoin[i].t_rj = t;
}

/* the data of addr goes on at t after a pause that began at t_last: because it
 * was left and asked for again? */
static int rejoined(uint32_t addr, double t_last, double t)
{
	if (t - t_last < REJOIN_GAP) return 0;
	for (int i = 0; i < REJOIN_MAX; i++) {
		if (rejoin[i].addr != addr || rejoin[i].t_rj < 0) continue;
		int yes = t_last - rejoin[i].t_lv <= REJOIN_TAIL && t - rejoin[i].t_rj <= REJOIN_WAIT &&
			t_last - rejoin[i].t_rj <= REJOIN_FLOW;
		rejoin[i].addr = 0;
		return yes;
	}
	return 0;
}

/* a decoder's own message going out: the journal and the join timer */
static void jrn_out(const uint8_t *g, int n, const uint8_t *mac, double t)
{
	uint32_t grp;
	if (n < 8) return;
	if (g[0] == 0x12 || g[0] == 0x16 || g[0] == 0x17) {
		memcpy(&grp, g + 4, 4);
		jrn_add(g[0] == 0x17 ? 'L' : 'R', grp, t, mac, 0);
		if (g[0] != 0x17) { join_note(grp, t); rejoin_report(grp, t); }
		else { join_left(grp); rejoin_leave(grp, t); }
		return;
	}
	if (g[0] != 0x22) return;
	int nrec = be16(g + 6), p = 8;
	for (int r = 0; r < nrec && p + 8 <= n; r++) {
		int type = g[p], aux = g[p + 1], ns = be16(g + p + 2);
		memcpy(&grp, g + p + 4, 4);
		if (type == 2 || type == 4 || type == 5 || ((type == 1 || type == 3) && ns > 0)) {
			jrn_add('R', grp, t, mac, 0);
			join_note(grp, t);
			rejoin_report(grp, t);
		}
		else if (((type == 1 || type == 3) && ns == 0) || (type == 6 && v3_block_leave(g, n, grp))) { jrn_add('L', grp, t, mac, 0); join_left(grp); rejoin_leave(grp, t); }
		p += 8 + 4 * ns + 4 * aux;
	}
}

/* the max response time of a query, 1/10 s: IGMPv3's code is floating point
 * from 128 on (RFC 3376 4.1.1); IGMPv1 has none, its hosts take 10 s */
static unsigned igmp_max_resp(const uint8_t *g, int n)
{
	unsigned mr = g[1];
	if (n >= 12 && mr >= 128) mr = ((mr & 0x0f) | 0x10) << (((mr >> 4) & 7) + 3);
	return mr || n >= 12 ? mr : 100;
}

/* IGMP membership query (type 0x11), g = IGMP message, n bytes of it, src = the IP source */
static void igmp_frame(const uint8_t *g, int n, const uint8_t *src, double t)
{
	if (!want_igmp || n < 8) return;
	/* a report coming in: another subscriber answered (not in a capture,
	 * where the decoders' own come this way too) */
	if (g[0] != 0x11) {
		if (!both_ways || pcap_in) {
			ans_frame(g, n, t, 0);
			if (g[0] == 0x12 || g[0] == 0x16) { uint32_t rg; memcpy(&rg, g + 4, 4); jrn_add('r', rg, t, NULL, 0); }
		}
		return;
	}
	uint32_t grp;
	memcpy(&grp, g + 4, 4);
	jrn_add(grp ? 'Q' : 'G', grp, t, NULL, igmp_max_resp(g, n));
	igmpq.total++;
	igmpq.t_any = t;
	if (grp) return;                   /* group-specific: sent after a leave, not the periodic one */
	igmpq.general++;
	igmpq.t_gen = t;
	memcpy(&igmpq.src, src, 4);
	if (n >= 12) {
		/* IGMPv3: max response code and QQIC are floating point when >= 128 */
		unsigned q = g[9];
		if (q >= 128) q = ((q & 0x0f) | 0x10) << (((q >> 4) & 7) + 3);
		igmpq.ver = 3;
		igmpq.max_resp_ds = igmp_max_resp(g, n);
		igmpq.qqic = q;
		igmpq.qrv = g[8] & 7;
	}
	else {
		igmpq.ver = g[1] ? 2 : 1;
		igmpq.max_resp_ds = g[1];
		igmpq.qqic = 0;
		igmpq.qrv = 0;
	}
	/* IGMPv1 has no max response time: 10 s */
	ans_query(t, igmpq.max_resp_ds ? igmpq.max_resp_ds / 10.0 : 10.0);
}

/* did a decoder leave the channel since then? */
static int jrn_left(uint32_t grp, double since)
{
	for (unsigned s = jrn_seq; s && s + JRN_RING > jrn_seq; s--) {
		const struct jrn_ev *e = &jrn[s % JRN_RING];
		if (e->t < since) break;
		if (e->k == 'L' && e->grp == grp) return 1;
	}
	return 0;
}

/* ------------------------------------------------------- the losses */

/*
 * Every loss and pause with its own time, for the collector: it saw only that
 * the counters had grown since its last reading, up to 10 s late, and matched
 * that with a CRC error or a busy processor of half a minute around.
 *   L lost packets   G a pause   S possibly a loss the counters do not show
 * What follows within LOSS_JOIN s in the same stream is one loss.
 */
#define LOSS_RING 64
#define LOSS_KEEP 180.0
#define LOSS_JOIN 0.25
struct loss_ev {
	unsigned seq;
	char k;
	uint32_t grp;
	double t, t_end;         /* the last datagram before it, the first after it */
	unsigned n, rtp;         /* packets by the 4 bit counters, datagrams by the RTP numbers */
	int sn;                  /* the first RTP number that is missing, -1 = none */
	unsigned lo, hi;         /* packets by the stream's clock and usual rate, 0 = not known */
	unsigned n_est;          /* of n: already in lo and hi */
	int pid[8], npid;        /* where the counters jumped */
	unsigned delay_ms;       /* how late it was read */
};
static struct loss_ev losses[LOSS_RING];
static unsigned loss_seq;

static struct loss_ev *loss_get(unsigned seq)
{
	struct loss_ev *e = &losses[seq % LOSS_RING];
	return seq && e->seq == seq ? e : NULL;
}

static void cap_trigger(char why, uint32_t grp, double t);
static struct loss_ev *loss_note(struct group *g, char k, double from, double to)
{
	for (unsigned s = loss_seq; s && s + 8 > loss_seq; s--) {
		struct loss_ev *e = loss_get(s);
		if (!e || e->grp != g->addr || e->k != k || from - e->t_end > LOSS_JOIN) continue;
		if (to > e->t_end) e->t_end = to;
		return e;
	}
	struct loss_ev *e = &losses[++loss_seq % LOSS_RING];
	*e = (struct loss_ev){ .seq = loss_seq, .k = k, .grp = g->addr, .sn = -1, .t = from, .t_end = to, .delay_ms = (unsigned)(rx.delay * 1000 + 0.5) };
	cap_trigger(k, g->addr, to);
	return e;
}

static void loss_pid(struct group *g, int pid, unsigned n, double t)
{
	struct loss_ev *e = loss_note(g, 'L', g->t_done, t);
	int i;
	for (i = 0; i < e->npid && e->pid[i] != pid; i++);
	if (i == e->npid && i < 8) e->pid[e->npid++] = pid;
	e->n += n;
	g->ev = e->seq;
}

/*
 * How much is missing between two PCRs (d ticks apart, n packets came): what the
 * intervals before carried in that time. The counters have 4 bits: 21 packets
 * lost showed as 5, 112 as none. On a variable rate this is a range.
 */
static int loss_range(const struct group *g, uint64_t d, uint64_t n, unsigned *lo, unsigned *hi)
{
	double a = 0, b = 0;
	if (g->npr < PR_N / 2 || !d || d > 10ULL * 27000000) return 0;
	for (unsigned i = 0; i < PR_N && i < g->npr; i++) {
		double x = (double)g->pr[i].n / (double)g->pr[i].d;
		if (!i || x < a) a = x;
		if (!i || x > b) b = x;
	}
	a = a * (double)d - (double)n; b = b * (double)d - (double)n;
	*lo = a > 0 ? (unsigned)(a + 0.5) : 0;
	*hi = b > 0 ? (unsigned)(b + 0.5) : 0;
	return 1;
}

/* a PCR has come, d ticks after the last one */
static void loss_pcr(struct group *g, uint64_t d, uint64_t pos, double t, int lossy)
{
	uint64_t n = pos - g->pr_pos;
	unsigned lo, hi;
	double ia = g->ia_max;
	g->pr_pos = pos;
	g->ia_max = 0;
	/* (the loss right before this packet is found after it) */
	if (lossy) { g->pe_d += d; g->pe_n += n; return; }
	if (g->pe_d || !d || d > 10ULL * 27000000) { g->pe_d = g->pe_n = 0; return; }
	/* no counter shows a loss of 16 datagrams (or 32): the stream's clock went
	 * on, not half of the least that ever came in such a time did, and it was
	 * silent for as long. Possible, not proven: a quiet scene is like it */
	if (g->npr >= PR_N && loss_range(g, d, n, &lo, &hi) && lo >= 2 * 7 && n < lo && ia * 27e6 >= 0.5 * (double)d) {
		struct loss_ev *e = loss_note(g, 'S', t - ia, t);
		e->lo += lo; e->hi += hi;
	}
	g->pr[g->npr % PR_N].d = d;
	g->pr[g->npr++ % PR_N].n = (unsigned)n;
}

/* the datagram with the PCR after a loss is through: what was missing? */
static void loss_settle(struct group *g)
{
	unsigned lo, hi;
	struct loss_ev *e = loss_get(g->ev);
	if (e && loss_range(g, g->pe_d, g->pe_n, &lo, &hi)) {
		/* never less than the counters say */
		if (lo < e->n - e->n_est) lo = e->n - e->n_est;
		if (hi < lo) hi = lo;
		e->n_est = e->n;
		e->lo += lo; e->hi += hi;
		g->est_lo += lo; g->est_hi += hi;
	}
	g->pe_d = g->pe_n = 0;
	g->ev = 0;
}

/*
 * A PCR of the group's programme (TR 101 290 P2): the gap to the previous
 * one in stream time (> 100 ms: PCR_repetition), and the accuracy
 * (PCR_accuracy, > 500 ns): the PCR against the value the byte position of
 * its packet gives on a constant-rate line.
 *
 * TR 101 290 5.3.2.6: the accuracy "can be calculated for constant bitrate
 * TS, the measurement may not produce meaningful results in variable
 * bitrate TS". IPTV operators mostly send a variable-rate stream (the null
 * packets of the broadcast multiplex cut out): there every PCR is off the
 * line of the bytes by far more than 500 ns, and the old check (two rates
 * within 0.5 %, i.e. ~200 us at a 40 ms PCR interval) counted nearly every
 * PCR of such a stream as an error. Now (as a CBR analyser does) the line
 * is learned from an anchor PCR: the stream counts as constant-rate only
 * when for PCR_CBR_LEARN of stream time every PCR stays within half a
 * packet of the line AND it carries null packets (PID 0x1FFF, the padding
 * that keeps a rate constant). Only then is the accuracy judged, against
 * the line through the anchor and the previous good PCR (a baseline that
 * grows, so the rate gets ever more exact). A PCR off by a packet or more
 * three times in a row means the rate is not constant: the stream is
 * variable-rate (pcr_mode "vbr", accuracy not applicable, never counted).
 * A packet lost, a discontinuity or a new stream start the line again.
 */
#define PCR_WRAP (8589934592ULL * 300)   /* 2^33 x 300 */
#define PCR_CBR_LEARN (27000000ULL * 2)   /* 2 s of stream time */
#define PCR_BASE_MIN  (27000000ULL / 10)  /* 100 ms: the first baseline */
#define PCR_CBR_TOL   0.5                /* packets off the line */
#define PCR_CBR_OUT   3

static void pcr_anchor(struct group *g, uint64_t pos)
{
	g->ac_pos = pos;
	g->ac_null = g->nulls;
	g->ac_d = g->ac_pd = g->ac_pn = 0;
	g->ac_ready = 0;
	g->ac_out = 0;
}

static void pcr_accuracy(struct group *g, uint64_t d, uint64_t pos)
{
	uint64_t D = g->ac_d + d, N = pos - g->ac_pos;
	g->ac_d = D;
	if (g->ac_pd < PCR_BASE_MIN) {
		g->ac_pd = D; g->ac_pn = N;
		return;
	}
	double r = (double)g->ac_pn / (double)g->ac_pd;    /* packets per 27 MHz tick */
	double off = (double)N - r * (double)D;           /* packets off the line */
	if (r <= 0) { pcr_anchor(g, pos); return; }
	if (off >= PCR_CBR_TOL || off <= -PCR_CBR_TOL) {
		if (g->ac_ready && ++g->ac_out < PCR_CBR_OUT) return;
		/* not a constant rate: a new line from here */
		g->pcr_mode = PCRM_VBR;
		pcr_anchor(g, pos);
		return;
	}
	if (g->ac_ready) {
		/* the PCRs just before that were off by a packet or more: real errors */
		g->tr_pcr_ac += g->ac_out;
		g->ac_out = 0;
		double err_ns = ((double)D - (double)N / r) / 27.0 * 1000.0;
		if (err_ns > PCR_AC_NS || err_ns < -PCR_AC_NS) g->tr_pcr_ac++;
	}
	else if (D >= PCR_CBR_LEARN) {
		if (g->nulls > g->ac_null) { g->pcr_mode = PCRM_CBR; g->ac_ready = 1; }
		/* a steady rate without null packets: not a constant-rate TS either */
		else g->pcr_mode = PCRM_VBR;
	}
	g->ac_pd = D; g->ac_pn = N;
}

/* arrival of a PCR against its value; base = it starts a new time base */
static void pcr_arrival(struct group *g, uint64_t d, int base, double t)
{
	if (base) {
		if (g->pj_n) g->pj_bad = 1;
		g->pj_cont = 0;
		g->pj_t0 = t;
		g->pj_pcr = 0;
	}
	else g->pj_pcr += d;
	double x = (t - g->pj_t0) - (double)g->pj_pcr / 27e6;
	if (!g->pj_n) g->pj_lo = g->pj_hi = g->pj_cont ? g->pj_prev : x;
	if (x < g->pj_lo) g->pj_lo = x;
	if (x > g->pj_hi) g->pj_hi = x;
	if (!g->pj_n++) g->pj_first = t;
	g->pj_prev = x;
	g->pj_cont = 1;
	g->pj_last = t;
}

static void pcr_note(struct group *g, const uint8_t *q, int pid, double t)
{
	/* packets lost since the last PCR, a jump right at this packet included:
	 * the PCRs between them were lost on the way, not missing in the stream.
	 * Every loss and every short outage was a "PCR gap", made at the source */
	int lc = g->last_cc[pid], cc = q[3] & 15;
	int lossy = g->pcr_held || g->pcr_lost != g->lost || g->pcr_tei != g->tei ||
		(lc != CC_NONE && cc != lc && cc != ((lc + 1) & 15));
	uint64_t base = ((uint64_t)q[6] << 25) | ((uint64_t)q[7] << 17) | ((uint64_t)q[8] << 9) | ((uint64_t)q[9] << 1) | (q[10] >> 7);
	uint64_t pcr = base * 300 + (((q[10] & 1) << 8) | q[11]);
	uint64_t pos = g->ts_pkts;
	/* discontinuity indicator: a new time base */
	if (q[5] & 0x80) g->npcr = 0;
	if (g->npcr >= 1) {
		uint64_t d = (pcr + PCR_WRAP - g->pcr_last) % PCR_WRAP;
		g->tr_pcr_n++;
		if (d > PCR_GAP && d < PCR_WRAP / 2 && !lossy) g->tr_pcr_gap++;
		/* (lossy: also packets lost right before this one - a constant-rate
		 * stream still being learned was called variable-rate) */
		loss_pcr(g, d < PCR_WRAP / 2 ? d : 0, pos, t, lossy);
		if (lossy || !d || d >= PCR_WRAP / 2 || pos <= g->ac_pos) pcr_anchor(g, pos);
		else pcr_accuracy(g, d, pos);
		/* (a step of more than 10 s, or backwards: another time base) */
		pcr_arrival(g, d, d > 10ULL * 27000000, t);
	}
	else {
		pcr_anchor(g, pos);
		pcr_arrival(g, 0, 1, t);
		g->pr_pos = pos;
	}
	g->pcr_last = pcr;
	g->pcr_lost = g->lost;
	g->pcr_tei = g->tei;
	g->pcr_held = 0;
	g->npcr = 1;
}

static void mdi_put(struct group *g, unsigned df, unsigned mlr)
{
	unsigned k = g->mdi_n++ % MDI_N;
	g->df_ms[k] = df;
	g->mlr[k] = mlr;
}

static void ts_datagram(uint32_t addr, const uint8_t *ts, int tlen, int rtp, int seq, int wirelen, double t);

/* length of the RTP header at r (n bytes there, at least 12) */
static int rtp_hdr(const uint8_t *r, int n)
{
	int hdr = 12 + 4 * (r[0] & 15);
	if ((r[0] & 0x10) && n >= hdr + 4)
		hdr += 4 + 4 * be16(r + hdr + 2);
	return hdr;
}

/* ------------------------------------------- the capture (-P DIR) */

/*
 * What came just before and after a freeze, as evidence: the last CAP_BEFORE s
 * are kept in RAM, and when something is lost, pauses or stops they go to a file,
 * with the CAP_AFTER s that follow. Of every datagram only what tells where a
 * packet is missing: the headers (Ethernet, VLAN, IP, UDP, RTP) and the 4 byte
 * header of each TS packet, one after the other where the picture and sound
 * were; IGMP whole. "orig_len" is the real length, so a reader knows it is cut.
 *   DIR/<time>.pcap   DIR/<time>.json: why, the channel, and the packets this
 * program itself did not keep up with then - with any the file proves no loss
 */
#define CAP_BEFORE 10.0
#define CAP_AFTER  10.0
#define CAP_PAUSE  60.0                 /* s between two files */
#define CAP_SNAP   256
#define CAP_RING   (3u << 20)           /* 10 s of 25 Mbit/s */
#define CAP_ONE    (4u << 20)
#define CAP_ALL    (8u << 20)
#define CAP_FILES  5
struct cap_rec { double t; uint16_t cap; uint32_t orig; };
static struct {
	const char *dir;
	uint8_t *ring;
	size_t head, tail, wrap;            /* wrap: end of the records before the ring began anew, 0 = it did not */
	int vid;                            /* the tag the kernel took off, 0 = none */
	FILE *f;
	char name[1100];
	double t, t_first, end;
	long long id;
	char why;
	uint32_t grp;
	unsigned n, bytes, skipped, files;
	uint64_t drops[12], drops0;         /* the socket's lost packets, second by second */
	unsigned dn;
	int cut;
	double nstop;
} cap;

static double jrn_wall(double t);

static void cap_header(FILE *f)
{
	uint32_t h[6] = { 0xa1b2c3d4, 0x00040002, 0, 0, CAP_SNAP, 1 };
	uint16_t v[2] = { 2, 4 };
	memcpy(&h[1], v, 4);
	fwrite(h, 1, sizeof(h), f);
}

static void cap_write(FILE *f, const struct cap_rec *r, const uint8_t *p)
{
	double w = jrn_wall(r->t);
	uint32_t s = (uint32_t)w, h[4] = { s, (uint32_t)((w - s) * 1e6), r->cap, r->orig };
	fwrite(h, 1, sizeof(h), f);
	fwrite(p, 1, r->cap, f);
}

/* is one of our files: only digits before the dot */
static long long cap_id(const char *n, const char *ext)
{
	char *e;
	if (*n < '0' || *n > '9') return 0;
	long long id = strtoll(n, &e, 10);
	return strcmp(e, ext) ? 0 : id;
}

/* the oldest ones go until there are at most n files of size bytes together */
static void cap_prune(unsigned n, unsigned size)
{
	for (;;) {
		DIR *d = opendir(cap.dir);
		struct dirent *e;
		long long old = 0, id;
		unsigned files = 0;
		off_t sum = 0;
		char p[1100];
		if (!d) return;
		while ((e = readdir(d))) {
			struct stat st;
			if (!(id = cap_id(e->d_name, ".pcap"))) continue;
			snprintf(p, sizeof(p), "%s/%lld.pcap", cap.dir, id);
			if (stat(p, &st)) continue;
			files++;
			sum += st.st_size;
			if (!old || id < old) old = id;
		}
		closedir(d);
		if (!old || (files <= n && sum <= (off_t)size)) return;
		snprintf(p, sizeof(p), "%s/%lld.pcap", cap.dir, old);
		if (unlink(p)) return;
		snprintf(p, sizeof(p), "%s/%lld.json", cap.dir, old);
		unlink(p);
	}
}

/* the packets the socket has lost since about 10 s ago */
static uint64_t cap_drops_before(void) { return cap.dn < 12 ? cap.drops[0] : cap.drops[cap.dn % 12]; }

static void cap_finish(double t)
{
	char p[1100], ip[16];
	if (!cap.f) return;
	int ok = !ferror(cap.f);
	if (fclose(cap.f)) ok = 0;
	cap.f = NULL;
	snprintf(p, sizeof(p), "%s/%lld.pcap", cap.dir, cap.id);
	if (!ok || rename(cap.name, p)) { unlink(cap.name); cap.skipped++; return; }
	inet_ntop(AF_INET, &cap.grp, ip, sizeof(ip));
	snprintf(p, sizeof(p), "%s/%lld.json", cap.dir, cap.id);
	FILE *o = fopen(p, "w");
	if (o) {
		fprintf(o, "{\"v\":1,\"id\":%lld,\"ts\":%.3f,\"why\":\"%c\",\"grp\":%s%s%s,\"before\":%.1f,\"after\":%.1f,\"n\":%u,\"bytes\":%u,\"drops\":%llu,\"cut\":%d}\n",
			cap.id, jrn_wall(cap.t), cap.why, cap.grp ? "\"" : "", cap.grp ? ip : "null", cap.grp ? "\"" : "", cap.t - cap.t_first, t - cap.t,
			cap.n, cap.bytes, (unsigned long long)(sock_drops - cap.drops0), cap.cut);
		fclose(o);
	}
	cap.files++;
	cap.end = t;
	cap_prune(CAP_FILES, CAP_ALL);
}

/* L lost, S possibly, G a pause, E the channel stopped, U the user or the collector asks */
static void cap_trigger(char why, uint32_t grp, double t)
{
	if (!cap.dir || cap.f) return;
	if (cap.end && t - cap.end < CAP_PAUSE && why != 'U') { cap.skipped++; return; }
	cap_prune(CAP_FILES - 1, CAP_ALL - CAP_ONE);
	long long id = (long long)jrn_wall(t);
	if (id <= cap.id) id = cap.id + 1;
	snprintf(cap.name, sizeof(cap.name), "%s/%lld.tmp", cap.dir, id);
	int fd = open(cap.name, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
	if (fd < 0 || !(cap.f = fdopen(fd, "wb"))) { if (fd >= 0) close(fd); cap.skipped++; return; }
	cap.id = id; cap.why = why; cap.grp = grp; cap.t = cap.t_first = t;
	cap.n = cap.cut = 0; cap.bytes = 24;
	cap.drops0 = cap_drops_before();
	cap_header(cap.f);
	size_t i = cap.tail;
	while (i != cap.head) {
		struct cap_rec r;
		if (cap.wrap && i == cap.wrap) { i = 0; if (i == cap.head) break; }
		memcpy(&r, cap.ring + i, sizeof(r));
		if (r.t >= t - CAP_BEFORE) {
			if (r.t < cap.t_first) cap.t_first = r.t;
			cap_write(cap.f, &r, cap.ring + i + sizeof(r));
			cap.n++; cap.bytes += 16 + r.cap;
		}
		i += sizeof(r) + r.cap;
	}
}

static void cap_put(const uint8_t *p, int len, int orig, double t)
{
	struct cap_rec r = { .t = t, .cap = (uint16_t)len, .orig = (uint32_t)orig };
	size_t need = sizeof(r) + len;
	if (cap.f) {
		if (t - cap.t >= CAP_AFTER) cap_finish(t);
		else if (cap.bytes + 16 + len > CAP_ONE) { cap.cut = 1; cap_finish(t); }
		else { cap_write(cap.f, &r, p); cap.n++; cap.bytes += 16 + len; }
	}
	/* room for it: what is older goes. (One byte always stays free: head ==
	 * tail means empty) */
	if (cap.head + need >= CAP_RING) { cap.wrap = cap.head; cap.head = 0; if (cap.tail >= cap.wrap) cap.tail = 0; }
	while (cap.wrap && cap.tail >= cap.head && cap.tail < cap.wrap && cap.tail - cap.head <= need) {
		struct cap_rec o;
		memcpy(&o, cap.ring + cap.tail, sizeof(o));
		cap.tail += sizeof(o) + o.cap;
		if (cap.tail >= cap.wrap) { cap.tail = 0; cap.wrap = 0; }
	}
	memcpy(cap.ring + cap.head, &r, sizeof(r));
	memcpy(cap.ring + cap.head + sizeof(r), p, len);
	cap.head += need;
}

static uint16_t ip_sum(const uint8_t *p, int n)
{
	uint32_t s = 0;
	for (int i = 0; i + 1 < n; i += 2) s += be16(p + i);
	if (n & 1) s += p[n - 1] << 8;
	while (s >> 16) s = (s & 0xffff) + (s >> 16);
	return (uint16_t)~s;
}
static void wr16(uint8_t *p, unsigned v) { p[0] = v >> 8; p[1] = v; }

/* the Ethernet header, with the tag the kernel has taken off. Its length */
static int cap_eth(uint8_t *o, const uint8_t *f, int ip)
{
	if (ip != 14 || !cap.vid) { memcpy(o, f, ip); return ip; }
	memcpy(o, f, 12);
	wr16(o + 12, 0x8100);
	wr16(o + 14, cap.vid);
	wr16(o + 16, be16(f + 12));
	return 18;
}

static void cap_igmp(const uint8_t *f, int ip, int len, double t)
{
	uint8_t o[CAP_SNAP + 4];
	int e = cap_eth(o, f, ip), n = len - ip;
	if (n > CAP_SNAP - e) n = CAP_SNAP - e;
	memcpy(o + e, f + ip, n);
	cap_put(o, e + n, e + len - ip, t);
}

/* one datagram: the frame's headers up to and with UDP, r = its data (rtp: bytes
 * of the RTP header, 0 = none), n bytes */
static void cap_stream(const uint8_t *f, int ip, int ihl, const uint8_t *r, int rtp, int n, double t)
{
	uint8_t o[CAP_SNAP + 4];
	int e = cap_eth(o, f, ip), k = e + ihl + 8, tot = n;
	if (k + rtp > CAP_SNAP) return;
	memcpy(o + e, f + ip, ihl + 8);
	/* (its own length: the kernel may have joined several into one) */
	wr16(o + e + 2, ihl + 8 + tot);
	wr16(o + e + ihl + 4, 8 + tot);
	wr16(o + e + ihl + 6, 0);
	wr16(o + e + 10, 0);
	wr16(o + e + 10, ip_sum(o + e, ihl));
	memcpy(o + k, r, rtp);
	k += rtp;
	for (int i = rtp; i + 188 <= n && k + 4 <= CAP_SNAP; i += 188, k += 4) memcpy(o + k, r + i, 4);
	cap_put(o, k, e + ihl + 8 + tot, t);
}

/* once a second: channels that stopped without a decoder having left them, the
 * end of a file nothing arrives for any more, the packets lost here */
static int jrn_left(uint32_t grp, double since);
static void cap_tick(double t)
{
	if (!cap.dir) return;
	for (int i = 0; i < MAX_GROUPS; i++) {
		struct group *g = &groups[i];
		double idle = g->used && g->t_last >= 0 ? t - g->t_last : -1;
		if (idle < 1.5 || idle >= 4 || g->t_last - g->t_first < 5 || g->cap_stop == g->t_last) continue;
		g->cap_stop = g->t_last;
		if (!jrn_left(g->addr, g->t_last - 3)) cap_trigger('E', g->addr, t);
	}
	cap.drops[cap.dn++ % 12] = sock_drops;
	if (cap.f && t - cap.t >= CAP_AFTER) cap_finish(t);
}

static int cap_open(const char *dir)
{
	struct dirent *e;
	mkdir(dir, 0700);
	DIR *d = opendir(dir);
	if (!d || !(cap.ring = malloc(CAP_RING))) { if (d) closedir(d); return -1; }
	/* one that was cut short */
	while ((e = readdir(d))) if (cap_id(e->d_name, ".tmp")) unlinkat(dirfd(d), e->d_name, 0);
	closedir(d);
	cap.dir = dir;
	return 0;
}

/*
 * -W OUT: a capture with other addresses, to be passed on. The same one gets the
 * same new one all through the file: 02:00:00:00:00:N, 192.0.2.N, VLAN N; the
 * channels' groups only with -G (233.252.0.N). Kept are times, lengths, ports and
 * all counters. A frame that is no IPv4 stream or IGMP is left out
 */
#define MASK_N 250
static struct { uint8_t mac[MASK_N][6]; uint32_t ip[MASK_N], grp[MASK_N]; int vid[MASK_N], nm, ni, ng, nv; } mk;
static int mask_groups;

static void mask_mac(uint8_t *m, uint32_t grp)
{
	static const uint8_t none[6], all[6] = { 255, 255, 255, 255, 255, 255 };
	int i = 0;
	if (!memcmp(m, none, 6) || !memcmp(m, all, 6)) return;
	if (m[0] == 0x01 && m[1] == 0x00 && m[2] == 0x5e) {
		const uint8_t *g = (const uint8_t *)&grp;
		if (grp) { m[3] = g[1] & 0x7f; m[4] = g[2]; m[5] = g[3]; }
		return;
	}
	while (i < mk.nm && memcmp(mk.mac[i], m, 6)) i++;
	if (i == mk.nm && mk.nm < MASK_N) memcpy(mk.mac[mk.nm++], m, 6);
	memset(m, 0, 6);
	m[0] = 2; m[5] = i + 1;
}
static uint32_t mask_ip(uint32_t a)
{
	uint8_t *b = (uint8_t *)&a;
	int mc = (b[0] & 0xf0) == 0xe0, i = 0;
	uint32_t *l = mc ? mk.grp : mk.ip;
	int *n = mc ? &mk.ng : &mk.ni;
	if (!a || (mc && (!mask_groups || (b[0] == 224 && !b[1] && !b[2])))) return a;
	while (i < *n && l[i] != a) i++;
	if (i == *n && *n < MASK_N) l[(*n)++] = a;
	if (mc) { b[0] = 233; b[1] = 252; b[2] = 0; } else { b[0] = 192; b[1] = 0; b[2] = 2; }
	b[3] = i + 1;
	return a;
}
static void mask_at(uint8_t *p) { uint32_t a; memcpy(&a, p, 4); a = mask_ip(a); memcpy(p, &a, 4); }

/* 0 = leave it out */
static int mask_frame(uint8_t *f, int n)
{
	int ip = 14, v, i = 0;
	if (n < 14) return 0;
	if (be16(f + 12) == 0x8100 && n >= 18) {
		v = be16(f + 14) & 0xfff;
		while (i < mk.nv && mk.vid[i] != v) i++;
		if (i == mk.nv && mk.nv < MASK_N) mk.vid[mk.nv++] = v;
		wr16(f + 14, i + 1);
		ip = 18;
	}
	if (be16(f + ip - 2) != 0x0800 || n < ip + 28) return 0;
	uint8_t *h = f + ip, *g;
	int ihl = (h[0] & 15) * 4, len = n - ip - ihl;
	if ((h[0] >> 4) != 4 || ihl < 20 || len < 8 || (h[9] != 2 && h[9] != 17) || (h[9] == 17 && (h[16] & 0xf0) != 0xe0)) return 0;
	mask_at(h + 12); mask_at(h + 16);
	uint32_t dst;
	memcpy(&dst, h + 16, 4);
	mask_mac(f, dst); mask_mac(f + 6, 0);
	/* the options of IP may hold addresses (record route): only "router alert" stays */
	int keep = ihl >= 24 && h[20] == 0x94 && h[21] == 4 ? 24 : 20;
	memset(h + keep, 1, ihl - keep);
	wr16(h + 10, 0);
	wr16(h + 10, ip_sum(h, ihl));
	g = h + ihl;
	if (h[9] == 17) { wr16(g + 6, 0); return 1; }
	/* what is not known how to read is not passed on */
	int p = 8;
	if (g[0] == 0x22) {
		for (int r = 0; r < (int)be16(g + 6) && p + 8 <= len; r++) {
			int ns = be16(g + p + 2), aux = 4 * g[p + 1], q = p + 8;
			mask_at(g + p + 4);
			for (; ns && q + 4 <= len; ns--, q += 4) mask_at(g + q);
			p = q;
			if (ns) break;
			if (aux > len - p) aux = len - p;
			memset(g + p, 0, aux);
			p += aux;
		}
	}
	else if (g[0] == 0x11 || g[0] == 0x12 || g[0] == 0x16 || g[0] == 0x17) {
		mask_at(g + 4);
		if (g[0] == 0x11 && len >= 12) {
			p = 12;
			for (int n4 = be16(g + 10); n4 && p + 4 <= len; n4--, p += 4) mask_at(g + p);
		}
	}
	else return 0;
	memset(g + p, 0, len - p);
	wr16(g + 2, 0);
	/* (padding behind a short packet is no part of it) */
	int real = (int)be16(h + 2) - ihl;
	wr16(g + 2, ip_sum(g, real > 0 && real < len ? real : len));
	return 1;
}

/* the TS headers of a capture of ours put back where they were, the rest empty,
 * so it can be read like any other (-r). Its new length */
static int cap_unpack(uint8_t *f, int n, int orig, int max, unsigned serial)
{
	uint8_t h[CAP_SNAP + 4];
	int ip = n >= 18 && be16(f + 12) == 0x8100 ? 18 : 14;
	if (n >= orig || orig > max || n > (int)sizeof(h) || n < ip + 28 || be16(f + ip - 2) != 0x0800 || f[ip + 9] != 17) return n;
	int d = ip + (f[ip] & 15) * 4 + 8, real = orig - d, have = n - d, rtp = 0;
	if (d > n || real < 188) return n;
	if (real % 188 || have != real / 188 * 4) {
		if (have < 12 || (f[d] >> 6) != 2) return n;
		rtp = rtp_hdr(f + d, have);
		if (rtp > have || (real - rtp) % 188 || have - rtp != (real - rtp) / 188 * 4) return n;
	}
	memcpy(h, f, n);
	memset(f + d + rtp, 0, real - rtp);
	for (int i = 0; i < (real - rtp) / 188; i++) memcpy(f + d + rtp + i * 188, h + d + rtp + i * 4, 4);
	/* (without the picture two datagrams 16 apart look the same: no repetition) */
	memcpy(f + orig - 4, &serial, 4);
	return orig;
}

/* frame: Ethernet frame as received (VLAN tag inline or already removed by
 * the kernel), caplen bytes of it present, wirelen its real length; rev =
 * it went the other way than the stream (a decoder's IGMP towards the ISP) */
static void handle_frame(const uint8_t *f, int caplen, int wirelen, double t, int rev)
{
	if (caplen < 14 + 20 + 8) return;
	unsigned et = be16(f + 12);
	int ip = 14;
	if (et == 0x8100 || et == 0x88a8) {
		if (caplen < 18 + 20 + 8) return;
		et = be16(f + 16);
		ip = 18;
	}
	if (et != 0x0800) return;

	const uint8_t *h = f + ip;
	if ((want_igmp || want_members) && (h[0] >> 4) == 4 && h[9] == 2) {
		int l4 = (h[0] & 15) * 4, tot = (int)be16(h + 2) - l4;
		/* (a capture, and a copy of a port, show each frame to both directions) */
		if (cap.dir && l4 >= 20 && !(both_ways && rev)) cap_igmp(f, ip, caplen, t);
		if (l4 >= 20 && tot >= 8 && ip + l4 + 8 <= caplen) {
			int len = tot > caplen - ip - l4 ? caplen - ip - l4 : tot;
			/* the operator's queries come with the stream, the decoders'
			 * reports go the other way */
			if (rev) {
				if (want_members) member_frame(h + l4, len, h + 12, f + 6, t);
				if (want_igmp) ans_frame(h + l4, len, t, 1);
				jrn_out(h + l4, len, f + 6, t);
			}
			else igmp_frame(h + l4, len, h + 12, t);
		}
		return;
	}
	if (rev) return;
	if ((h[0] >> 4) != 4 || h[9] != 17) return;
	int ihl = (h[0] & 15) * 4;
	if (ihl < 20) return;
	/* fragments (MF flag or an offset) cannot be parsed without reassembly */
	if ((h[6] & 0x3f) || h[7]) { other++; return; }
	if ((h[16] & 0xf0) != 0xe0) {
		int u = ip + ihl;
		if (want_dhcp && caplen >= u + 8 && be16(f + u) == 67 && be16(f + u + 2) == 68)
			dhcp_frame(f + u + 8, caplen - u - 8);
		return;
	}

	uint32_t addr;
	memcpy(&addr, h + 16, 4);

	int plen = (int)be16(h + 2) - ihl - 8;
	int pl = ip + ihl + 8;
	if (pl + plen > caplen) plen = caplen - pl;
	if (plen < 188) { other++; nonts_note(addr, t); return; }

	/* raw TS, or RTP (version 2) carrying TS */
	const uint8_t *ts = f + pl;
	/* (one 0x47 is not enough here either: every 256th datagram of a data
	 * group begins with it, which kept the group a "stream" for good) */
	if (ts[0] != 0x47 || (plen >= 2 * 188 && ts[188] != 0x47)) {
		const uint8_t *r = ts;
		if ((r[0] >> 6) != 2) { other++; nonts_note(addr, t); return; }
		int hdr = rtp_hdr(r, plen);
		/* the kernel joins datagrams that arrive together into one (GRO,
		 * for UDP on by default since OpenWrt 24.10): all but the last of
		 * the same length, the RTP header of each in the middle of the
		 * data. Read as one, everything after the first was "lost" */
		int dl = hdr;
		while (dl + 188 <= plen && r[dl] == 0x47) dl += 188;
		if (dl <= hdr || dl + 12 > plen || (r[dl] >> 6) != 2 || (r[dl + 1] & 0x7f) != (r[1] & 0x7f) || memcmp(r + dl + 8, r + 8, 4))
			dl = plen;
		/* (one 0x47 is not enough: every 256th packet of the stream's error
		 * correction (FEC, the same group on another port) begins its data
		 * with it, and its own sequence numbers made a restart and thousands
		 * of "lost" packets) */
		if (plen <= hdr || r[hdr] != 0x47 || (dl >= hdr + 2 * 188 && r[hdr + 188] != 0x47)) { other++; nonts_note(addr, t); return; }
		if (cap.dir) cap_stream(f, ip, ihl, r, hdr, dl, t);
		ts_datagram(addr, r + hdr, dl - hdr, 1, be16(r + 2), wirelen - (plen - dl), t);
		for (int o = dl; o + 12 < plen; o += dl) {
			int n = plen - o < dl ? plen - o : dl;
			/* (each its own: a header extension may come in some of them
			 * only, and the shorter one without it ends the joined frame) */
			hdr = rtp_hdr(r + o, n);
			if (n <= hdr) continue;
			if (cap.dir) cap_stream(f, ip, ihl, r + o, hdr, n, t);
			ts_datagram(addr, r + o + hdr, n - hdr, 1, be16(r + o + 2), pl + n, t);
		}
		return;
	}
	/* (joined ones without RTP are just a longer run of TS packets) */
	if (cap.dir) for (int o = 0; o < plen; o += 7 * 188) cap_stream(f, ip, ihl, ts + o, 0, plen - o > 7 * 188 ? 7 * 188 : plen - o, t);
	ts_datagram(addr, ts, plen, 0, 0, wirelen, t);
}

static void ts_content(struct group *g, const uint8_t *ts, int tlen, double t);

/* ------------------------------------------- order and repetitions */

static uint64_t ts_hash(const uint8_t *p, int n)
{
	uint64_t h = 0x9e3779b97f4a7c15ULL ^ (uint64_t)n, v;
	for (; n >= 8; p += 8, n -= 8) {
		memcpy(&v, p, 8);
		h = (h ^ v) * 0xff51afd7ed558ccdULL;
		h ^= h >> 32;
	}
	for (; n > 0; p++, n--) h = (h ^ *p) * 0x100000001b3ULL;
	return h;
}

/* nothing but padding: such datagrams are all the same */
static int ts_null_only(const uint8_t *ts, int n)
{
	for (; n >= 188; ts += 188, n -= 188)
		if ((ts[1] & 0x1f) != 0x1f || ts[2] != 0xff) return 0;
	return 1;
}

/* did this very datagram come a moment ago? The whole of it is compared: a table
 * sent again has another counter, and a repeated TS packet is allowed */
static int dup_seen(struct group *g, const uint8_t *ts, int tlen, int seq, double t)
{
	uint64_t h = ts_hash(ts, tlen) + (uint64_t)(unsigned)seq;
	for (unsigned i = 0; i < DUP_N; i++)
		if (g->seen[i].h == h && g->seen[i].t > 0 && t - g->seen[i].t <= DUP_S) return !ts_null_only(ts, tlen);
	g->seen[g->nseen % DUP_N].h = h;
	g->seen[g->nseen++ % DUP_N].t = t;
	return 0;
}

/* the counters as they would stand after some datagrams more */
struct ccs { int n, pid[16]; uint8_t cc[16]; };

/* without RTP: does the datagram go on where the counters of its PIDs stand (over:
 * after those in it)? rep: a packet sent twice, which is allowed, may be its first */
static int ts_fits(const struct group *g, const struct ccs *over, const uint8_t *ts, int tlen, int rep)
{
	int first[16], n = 0;
	if (g->tei_open) return 1;
	for (const uint8_t *q = ts; q + 188 <= ts + tlen; q += 188) {
		if (q[0] != 0x47 || (q[1] & 0x80)) return 1;
		int pid = ((q[1] & 0x1f) << 8) | q[2], afc = (q[3] >> 4) & 3, cc = q[3] & 15, i;
		if (pid == 0x1fff || !(afc & 1)) continue;
		for (i = 0; i < n && first[i] != pid; i++);
		if (i < n) continue;
		if (n < 16) first[n++] = pid;
		if ((afc & 2) && q[4] > 0 && (q[5] & 0x80)) continue;     /* the counter may jump here */
		int lc = g->last_cc[pid];
		for (i = 0; over && i < over->n; i++) if (over->pid[i] == pid) lc = over->cc[i];
		if (lc != CC_NONE && cc != ((lc + 1) & 15) && !(rep && cc == lc && !g->dup[pid])) return 0;
	}
	return 1;
}

static void ts_step(struct ccs *o, const uint8_t *ts, int tlen)
{
	for (const uint8_t *q = ts; q + 188 <= ts + tlen; q += 188) {
		int pid = ((q[1] & 0x1f) << 8) | q[2], i;
		if (pid == 0x1fff || !(q[3] & 0x10)) continue;
		for (i = 0; i < o->n && o->pid[i] != pid; i++);
		if (i == o->n) { if (o->n == 16) continue; o->pid[o->n++] = pid; }
		o->cc[i] = q[3] & 15;
	}
}

static void hold_drop(struct group *g, int i)
{
	free(g->hold[i].ts);
	g->nhold--;
	memmove(&g->hold[i], &g->hold[i + 1], sizeof(g->hold[0]) * (size_t)(g->nhold - i));
}

static void hold_clear(struct group *g) { while (g->nhold) hold_drop(g, g->nhold - 1); }

/* a datagram in its turn: what is missing before it is lost now */
static void ts_next(struct group *g, const uint8_t *ts, int tlen, int seq, double t)
{
	if (g->rtp && seq >= 0) {
		unsigned d = g->rtp_seq >= 0 ? (unsigned)(seq - g->rtp_seq) & 0xffff : 1;
		if (!d || d > 0x8000) return;    /* (its place is taken: no memory to wait) */
		if (d > 1) {
			struct loss_ev *e = loss_note(g, 'L', g->t_done, t);
			g->rtp_lost += d - 1;
			if (e->sn < 0) e->sn = (g->rtp_seq + 1) & 0xffff;
			e->rtp += d - 1;
			g->ev = e->seq;
		}
		g->rtp_seq = seq;
	}
	if (g->t_done >= 0 && t - g->t_done > g->ia_max) g->ia_max = t - g->t_done;
	ts_content(g, ts, tlen, t);
	g->t_done = t;
}

/*
 * An order in which all that wait go on without a gap -> 1. All of them: a counter
 * of 4 bits fits by chance as well (2 packets lost: the third datagram after it),
 * but then the first one after the loss does not fit behind it
 */
static int hold_order(const struct group *g, int *ord)
{
	struct ccs over = { .n = 0 };
	int used[HOLD_RTP] = { 0 };
	for (int k = 0; k < g->nhold; k++) {
		int i;
		for (i = 0; i < g->nhold; i++)
			if (!used[i] && ts_fits(g, &over, g->hold[i].ts, g->hold[i].len, 0)) break;
		if (i == g->nhold) return 0;
		used[i] = 1;
		ord[k] = i;
		ts_step(&over, g->hold[i].ts, g->hold[i].len);
	}
	return 1;
}

static void hold_take(struct group *g, int i)
{
	struct held h = g->hold[i];
	g->hold[i].ts = NULL;
	/* others came before it: it was overtaken, not lost */
	if (i > 0) g->reordered++;
	hold_drop(g, i);
	ts_next(g, h.ts, h.len, h.seq, h.t);
	free(h.ts);
}

/* all that can go on does; those that have waited long enough (all: every one)
 * go on with a loss before them, the earliest one first */
static void hold_run(struct group *g, double t, int all)
{
	int ord[HOLD_RTP];
	while (g->nhold) {
		int late = all || g->nhold >= (g->rtp ? HOLD_RTP : HOLD_UDP) || t - g->hold[0].t >= HOLD_S, i = 0;
		if (!g->rtp) {
			if (hold_order(g, ord)) {
				/* (the places move up as they are taken) */
				for (int k = 0, n = g->nhold; k < n; k++) {
					int at = ord[k];
					for (int m = 0; m < k; m++) if (ord[m] < ord[k]) at--;
					hold_take(g, at);
				}
				return;
			}
		}
		else {
			for (int k = 1; k < g->nhold; k++)
				if (((unsigned)(g->hold[k].seq - g->rtp_seq) & 0xffff) < ((unsigned)(g->hold[i].seq - g->rtp_seq) & 0xffff)) i = k;
			if (((unsigned)(g->hold[i].seq - g->rtp_seq) & 0xffff) == 1) late = 1;
		}
		if (!late) return;
		hold_take(g, i);
	}
}

/* not its turn yet: kept. 0 = no memory, it goes on as it is */
static int hold_add(struct group *g, const uint8_t *ts, int tlen, int seq, double t)
{
	uint8_t *c = malloc((size_t)tlen);
	if (!c) return 0;
	memcpy(c, ts, (size_t)tlen);
	g->hold[g->nhold++] = (struct held){ c, tlen, seq, t };
	return 1;
}

/* once a second, and at the end: what waits when nothing more comes */
static void hold_expire(double t, int all)
{
	for (int i = 0; i < MAX_GROUPS; i++)
		if (groups[i].used && groups[i].nhold && (all || t - groups[i].hold[0].t >= HOLD_S)) hold_run(&groups[i], t, 1);
}

/* one datagram of the stream addr: tlen bytes of TS, from an RTP packet with
 * the number seq (rtp); wirelen = the length of its frame */
static void ts_datagram(uint32_t addr, const uint8_t *ts, int tlen, int rtp, int seq, int wirelen, double t)
{
	struct group *g = group_get(addr, t);
	if (!g->ts_pkts) nonts_drop(addr);
	if (want_igmp || want_members) join_data(addr, t);

	/* datagram timing; a long silence is a new stream (channel changed
	 * back, decoder restarted), where the counters start over */
	double gap = (g->t_last >= 0) ? t - g->t_last : -1;
	/* a stop of the stream (a zap away and back, an outage) cuts the window
	 * it ends in and the one it goes on in: each read as a DF of hundreds of
	 * ms, two of them as "uneven delivery, no packet lost" */
	if (gap >= MDI_PAUSE) {
		g->mdi_hold = 0;
		if (g->vb_skip < 1) g->vb_skip = 1;
	}
	else if (g->mdi_hold) {
		g->mdi_hold = 0;
		mdi_put(g, g->hold_df, g->hold_mlr);
	}
	if (gap >= 0) {
		if (gap >= GAP_RESET || rejoined(addr, g->t_last, t)) {
			hold_run(g, t, 1);
			g->mdi_n = 0;    /* the delivery of the stream before */
			g->restarts++;
			cc_reset(g);
			/* another programme may come on the group now, or the same one with
			 * other PIDs: read again. Its PMT was looked for on the old PID for
			 * up to 10 min ("PMT missing"), and its content was the old one's */
			g->t_psi = t;
			psi_reset(g);
			g->vb_skip = 2;
			g->pcr_mode = PCRM_UNKNOWN;
		}
		else if (gap > 0) {
			unsigned ms = (unsigned)(gap * 1000 + 0.5);
			if (ms > g->gap_max_ms) g->gap_max_ms = ms;
			if (gap_ms && ms >= gap_ms) { g->gaps++; g->gap_last_ms = ms; loss_note(g, 'G', g->t_last, t); }
		}
	}

	/*
	 * Its turn? One that came twice is dropped, one that was overtaken is put
	 * back in its place (hold_run). Counted as it came, two datagrams that
	 * changed places were "16 packets lost" without RTP
	 */
	int again = dup_seen(g, ts, tlen, rtp ? seq : -1, t);
	if (rtp) {
		g->rtp = 1;
		if (g->rtp_seq >= 0) {
			unsigned d = (seq - g->rtp_seq) & 0xffff;
			/* repeated, or too late even for its place: not a loss again - unless
			 * it goes on: a sender that restarts its sequence (another server, a
			 * restart without a 5 s pause) would otherwise have every packet of
			 * the next ~32768 skipped as "old" and the stream look dead */
			if (d == 0 || d > 0x8000) {
				g->t_last = t;
				if (again) { g->duplicates++; return; }
				if (d == 0 || ++g->rtp_back < 32) return;
				hold_clear(g);
				cc_reset(g);
				psi_reset(g);
				g->restarts++;
			}
			/* a jump ahead by thousands within a second is no loss either: that
			 * many lost packets take seconds of stream (4096 RTP packets are
			 * 1.7 s even at 25 Mbit/s), i.e. a pause that resets the counters
			 * (GAP_RESET) - it is a sender that started a new sequence, which
			 * was counted as up to 32767 lost packets at once */
			else if (d > RTP_JUMP && gap >= 0 && gap < 1.0) {
				hold_run(g, t, 1);
				cc_reset(g);
				psi_reset(g);
				g->restarts++;
			}
			else if (again) { g->duplicates++; g->t_last = t; return; }
			g->rtp_back = 0;
		}
	}
	/* (one that goes on where the stream stands is wanted, whatever it looks like) */
	else if (again && !ts_fits(g, NULL, ts, tlen, 1)) { g->duplicates++; g->t_last = t; return; }

	/* MDI: the window's bytes before and after this datagram, per slot (the
	 * drain is applied when the window closes, see mdi_close) */
	{
		double tau = t - g->win_t;
		int k = tau <= 0 ? 0 : (int)(tau / VB_BIN);
		if (k >= VB_NB) k = VB_NB - 1;
		if (g->vb_lo[k] == UINT32_MAX) {
			g->vb_lo[k] = (uint32_t)g->win_bytes;
			g->vb_t0[k] = (float)(tau > 0 ? tau : 0);
		}
		g->win_bytes += tlen;
		g->vb_hi[k] = (uint32_t)g->win_bytes;
		g->vb_t1[k] = (float)(tau > 0 ? tau : 0);
	}
	/* a pause of the whole stream is a gap, not a missing PAT / PMT */
	if (gap > 0.2) {
		if (g->t_pat >= 0) g->t_pat = t;
		if (g->t_pmt >= 0) g->t_pmt = t;
	}
	/* nor a missing PCR: when a PCR is the first packet after an outage, the
	 * counters do not show the loss yet (never on a PID with PCRs only) */
	if (gap > 0.1) g->pcr_held = 1;

	g->t_last = t;
	g->pkts++;
	g->bytes += wirelen;

	int turn = rtp ? g->rtp_seq < 0 || ((unsigned)(seq - g->rtp_seq) & 0xffff) == 1 : ts_fits(g, NULL, ts, tlen, 1);
	if ((g->nhold || !turn) && hold_add(g, ts, tlen, rtp ? seq : -1, t)) hold_run(g, t, 0);
	else ts_next(g, ts, tlen, rtp ? seq : -1, t);
}

/* the TS packets of a datagram, in the order the ISP sent them; t = when it came */
static void ts_content(struct group *g, const uint8_t *ts, int tlen, double t)
{
	if (g->psi_done && t - g->t_psi > PSI_REFRESH) {
		g->t_psi = t;
		psi_reset(g);
	}

	/* a damaged packet without payload (or a null one) leaves no step: kept
	 * open, up to 16 of them hid as many packets really lost later */
	if (g->tei_open && t - g->t_tei > TEI_STEP) g->tei_open = 0;

	for (const uint8_t *q = ts; q + 188 <= ts + tlen; q += 188) {
		if (q[0] != 0x47) { g->sync_err++; break; }
		int x1 = q[1], x2 = q[2], x3 = q[3];
		g->ts_pkts++;
		if (x1 & 0x80) {
			/* transport error: the header itself (PID, counter) cannot be
			 * trusted - counted once here, not again as a CC error of a
			 * random PID (the collector adds the two up) */
			g->tei++;
			/* its PID's counter then jumps by one at the next good packet:
			 * that step is this packet, already counted */
			if (g->tei_open < 16) g->tei_open++;
			g->t_tei = t;
			continue;
		}
		int pid = ((x1 & 0x1f) << 8) | x2;
		if (pid == 0x1fff) { g->nulls++; continue; }
		int afc = (x3 >> 4) & 3;
		if (afc == 0) continue;
		if (pid == 0) { g->t_pat = t; g->pat_miss = 0; }
		else if (g->pmt_pid && pid == g->pmt_pid) {
			g->t_pmt = t; g->pmt_miss = 0;
			if (join_wait_pmt && (x1 & 0x40)) join_pmt(g->addr, t);
		}
		if (g->pcr_pid && pid == g->pcr_pid && (afc & 2) && q[4] >= 7 && (q[5] & 0x10))
			pcr_note(g, q, pid, t);
		/* PAT / SDT / PMT for the channel name and the content, until known */
		if (!g->psi_done && (pid == 0 || pid == 0x11 || (g->pmt_pid && pid == g->pmt_pid)) && (afc & 1))
			psi_packet(g, pid, q, x1, afc);
		int cc = x3 & 15;
		if (afc & 2) {
			/* discontinuity indicator: the counter may jump here */
			if (q[4] > 0 && (q[5] & 0x80)) {
				g->last_cc[pid] = (afc & 1) ? cc : CC_NONE;
				g->dup[pid] = 0;
				continue;
			}
		}
		/* packets without payload do not advance the counter */
		if (!(afc & 1)) continue;

		int lc = g->last_cc[pid];
		if (lc != CC_NONE) {
			int exp = (lc + 1) & 15;
			if (cc == exp)
				g->dup[pid] = 0;
			else if (cc == lc && !g->dup[pid]) {
				/* one duplicate packet in a row is allowed by the standard */
				g->dup[pid] = 1;
				continue;
			}
			else {
				/* skipped packets, less the damaged one(s) already counted as TEI */
				unsigned d = (unsigned)(cc - exp) & 15, k = g->tei_open < d ? g->tei_open : d;
				g->tei_open -= k;
				if (d > k) {
					g->cc_err++;
					g->lost += d - k;
					loss_pid(g, pid, d - k, t);
				}
				g->dup[pid] = 0;
			}
		}
		g->last_cc[pid] = cc;
	}
	if (g->pe_d && g->ev) loss_settle(g);
	/* P1: the stream flows, its PAT / PMT does not come */
	if (g->t_pat >= 0 && !g->pat_miss && t - g->t_pat > PSI_MISS) { g->tr_pat++; g->pat_miss = 1; }
	if (g->t_pmt >= 0 && !g->pmt_miss && t - g->t_pmt > PSI_MISS) {
		g->tr_pmt++;
		g->pmt_miss = 1;
		/* moved to another PID meanwhile? the PAT says so */
		if (g->psi_done) { g->t_psi = t; psi_reset(g); }
	}
}

/* ---------------------------------------------------------- output */

static void json_str(FILE *o, const char *s)
{
	fputc('"', o);
	for (; *s; s++) {
		unsigned char c = *s;
		if (c == '"' || c == '\\') fprintf(o, "\\%c", c);
		else if (c < 0x20) fprintf(o, "\\u%04x", c);
		else fputc(c, o);
	}
	fputc('"', o);
}

static void write_json(FILE *o, double t, double up, const char *dev, int vid, time_t wall)
{
	char ip[INET_ADDRSTRLEN];
	int first = 1;

	/* tsw: the same moment with its fraction (a stop is dated from "idle"),
	 * mono: by the clock nobody sets */
	fprintf(o, "{\"v\":1,");
	if (cap.dir) fprintf(o, "\"cap\":{\"busy\":%d,\"files\":%u,\"skipped\":%u},", cap.f != NULL, cap.files, cap.skipped);
	fprintf(o, "\"pid\":%d,\"ts\":%lld,\"tsw\":%.3f,\"mono\":%.3f,\"up\":%.1f,", (int)getpid(), (long long)wall, pcap_mode ? t : wall_now(), pcap_mode ? t : mono_now(), up);
	fputs("\"dev\":", o);
	json_str(o, dev ? dev : "");
	fprintf(o, ",\"vid\":%d,\"gap_ms\":%u,\"drops\":%llu,\"other\":%llu,\"delay_ms\":%u,\"groups\":[",
		vid, gap_ms, (unsigned long long)sock_drops, (unsigned long long)other, (unsigned)(rx.delay * 1000 + 0.5));

	for (int i = 0; i < MAX_GROUPS; i++) {
		struct group *g = &groups[i];
		if (!g->used || !g->ts_pkts) continue;
		inet_ntop(AF_INET, &g->addr, ip, sizeof(ip));
		fprintf(o, "%s{\"grp\":\"%s\",\"id\":%u,\"age\":%.1f,\"idle\":%.1f,\"kbps\":%u,\"pps\":%u,"
			"\"pkts\":%llu,\"ts_pkts\":%llu,\"cc\":%llu,\"lost\":%llu,\"tei\":%llu,\"sync\":%llu,"
			"\"gaps\":%llu,\"gap_last_ms\":%u,\"gap_max_ms\":%u,\"restarts\":%llu,"
			"\"rtp\":%s,\"rtp_lost\":%llu,\"reord\":%llu,\"dup\":%llu,\"est\":[%llu,%llu],\"psi\":{\"pat\":%s,\"sdt\":%s,\"pmt\":%s},\"av\":%s,\"rep_age\":%.1f,\"frep_age\":%.1f",
			first ? "" : ",", ip, g->id, t - g->t_first, g->t_last >= 0 ? t - g->t_last : 0.0,
			g->kbps, g->pps,
			(unsigned long long)g->pkts, (unsigned long long)g->ts_pkts,
			(unsigned long long)g->cc_err, (unsigned long long)g->lost,
			(unsigned long long)g->tei, (unsigned long long)g->sync_err,
			(unsigned long long)g->gaps, g->gap_last_ms, g->gap_max_ms,
			(unsigned long long)g->restarts,
			g->rtp ? "true" : "false", (unsigned long long)g->rtp_lost,
			(unsigned long long)g->reordered, (unsigned long long)g->duplicates, (unsigned long long)g->est_lo, (unsigned long long)g->est_hi,
			g->pat_seen ? "true" : "false", g->sdt_seen ? "true" : "false", g->pmt_seen ? "true" : "false",
			!g->pmt_seen ? "null" : g->has_video ? "\"video\"" : g->has_audio ? "\"audio\"" : "\"none\"",
			g->t_rep >= 0 ? t - g->t_rep : -1.0, g->t_frep >= 0 ? t - g->t_frep : -1.0);
		/* the last MDI_N windows, oldest first */
		unsigned nw = g->mdi_n < MDI_N ? g->mdi_n : MDI_N;
		fputs(",\"df\":[", o);
		for (unsigned w = 0; w < nw; w++)
			fprintf(o, "%s%u", w ? "," : "", g->df_ms[(g->mdi_n - nw + w) % MDI_N]);
		fputs("],\"mlr\":[", o);
		for (unsigned w = 0; w < nw; w++)
			fprintf(o, "%s%u", w ? "," : "", g->mlr[(g->mdi_n - nw + w) % MDI_N]);
		fprintf(o, "],\"mdi_n\":%u,\"tr\":{\"pat\":%llu,\"pmt\":%llu,\"pcr_gap\":%llu,\"pcr_ac\":%llu,\"pcr_n\":%llu,\"pcr_mode\":%s}",
			g->mdi_n, (unsigned long long)g->tr_pat, (unsigned long long)g->tr_pmt, (unsigned long long)g->tr_pcr_gap,
			(unsigned long long)g->tr_pcr_ac, (unsigned long long)g->tr_pcr_n,
			g->pcr_mode == PCRM_CBR ? "\"cbr\"" : g->pcr_mode == PCRM_VBR ? "\"vbr\"" : "null");
		const struct service *sv = group_service(g);
		if (sv) {
			fprintf(o, ",\"svc\":{\"sid\":%d,\"type\":%d,\"name\":", sv->sid, sv->type);
			json_str(o, sv->name);
			fputs(",\"provider\":", o);
			if (*sv->provider) json_str(o, sv->provider); else fputs("null", o);
			fputc('}', o);
		}
		else
			fputs(",\"svc\":null", o);
		fputc('}', o);
		first = 0;
	}
	fputs("]", o);

	/* o: not over yet, more of it may come (one still held back is not in it) */
	fprintf(o, ",\"loss_seq\":%u,\"loss\":[", loss_seq);
	first = 1;
	for (unsigned q = loss_seq > LOSS_RING ? loss_seq - LOSS_RING + 1 : 1; q <= loss_seq; q++) {
		const struct loss_ev *e = loss_get(q);
		if (!e || (!pcap_mode && t - e->t_end > LOSS_KEEP)) continue;
		inet_ntop(AF_INET, &e->grp, ip, sizeof(ip));
		fprintf(o, "%s{\"s\":%u,\"k\":\"%c\",\"grp\":\"%s\",\"w\":%.3f,\"m\":%.3f,\"ms\":%u,\"n\":%u,\"rtp\":%u,\"sn\":%d,\"lo\":%u,\"hi\":%u,\"delay\":%u%s,\"pids\":[",
			first ? "" : ",", e->seq, e->k, ip, jrn_wall(e->t), e->t, (unsigned)((e->t_end - e->t) * 1000 + 0.5), e->n, e->rtp, e->sn, e->lo, e->hi, e->delay_ms,
			!pcap_mode && t - e->t_end < LOSS_JOIN + HOLD_S + 0.1 ? ",\"o\":1" : "");
		for (int i = 0; i < e->npid; i++) fprintf(o, "%s%d", i ? "," : "", e->pid[i]);
		fputs("]}", o);
		first = 0;
	}
	fputs("]", o);

	fputs(",\"nonts\":[", o);
	first = 1;
	for (int i = 0; i < MAX_NONTS; i++) {
		if (!nonts[i].addr) continue;
		inet_ntop(AF_INET, &nonts[i].addr, ip, sizeof(ip));
		fprintf(o, "%s{\"grp\":\"%s\",\"idle\":%.1f}", first ? "" : ",", ip, t - nonts[i].t_last);
		first = 0;
	}
	fputs("]", o);

	if (want_dhcp) {
		char a[4][INET_ADDRSTRLEN];
		fprintf(o, ",\"dhcp_seq\":%u,\"dhcp\":[", dhcp_seq);
		first = 1;
		unsigned from = dhcp_seq > DHCP_RING ? dhcp_seq - DHCP_RING + 1 : 1;
		for (unsigned s = from; s <= dhcp_seq; s++) {
			const struct dhcp_ev *e = &dhcp_ring[s % DHCP_RING];
			if (e->seq != s) continue;
			inet_ntop(AF_INET, &e->ip, a[0], sizeof(a[0]));
			inet_ntop(AF_INET, &e->server, a[1], sizeof(a[1]));
			inet_ntop(AF_INET, &e->mask, a[2], sizeof(a[2]));
			inet_ntop(AF_INET, &e->router, a[3], sizeof(a[3]));
			fprintf(o, "%s{\"seq\":%u,\"t\":%lld,\"type\":%d,\"mac\":\"%02x:%02x:%02x:%02x:%02x:%02x\","
				"\"ip\":\"%s\",\"server\":\"%s\",\"mask\":\"%s\",\"router\":\"%s\",\"lease\":%u,\"t1\":%u,\"renew\":%s}",
				first ? "" : ",", e->seq, e->wall, e->type,
				e->mac[0], e->mac[1], e->mac[2], e->mac[3], e->mac[4], e->mac[5],
				a[0], a[1], a[2], a[3], e->lease, e->t1, e->renew ? "true" : "false");
			first = 0;
		}
		fputc(']', o);
	}
	if (want_igmp) {
		char a[INET_ADDRSTRLEN] = "";
		if (igmpq.src) inet_ntop(AF_INET, &igmpq.src, a, sizeof(a));
		fprintf(o, ",\"igmp\":{\"q\":%llu,\"gen\":%llu,\"gen_age\":%.1f,\"any_age\":%.1f,\"src\":\"%s\","
			"\"ver\":%d,\"max_resp\":%u,\"qqic\":%u,\"qrv\":%u",
			(unsigned long long)igmpq.total, (unsigned long long)igmpq.general,
			igmpq.t_gen >= 0 ? t - igmpq.t_gen : -1.0, igmpq.t_any >= 0 ? t - igmpq.t_any : -1.0,
			a, igmpq.ver, igmpq.max_resp_ds, igmpq.qqic, igmpq.qrv);
		/* the answers to its general queries (see ans_query) */
		char mg[INET_ADDRSTRLEN] = "";
		if (ans.t_miss >= 0) inet_ntop(AF_INET, &ans.miss_grp, mg, sizeof(mg));
		fprintf(o, ",\"ans\":{\"ok\":%llu,\"late\":%llu,\"miss\":%llu,\"other\":%llu,\"lat_ms\":%u,\"lat_max_ms\":%u,"
			"\"miss_grp\":\"%s\",\"miss_age\":%.1f}",
			(unsigned long long)ans.ok, (unsigned long long)ans.late, (unsigned long long)ans.miss, (unsigned long long)ans.other,
			ans.lat_ms, ans.lat_max_ms, mg, ans.t_miss >= 0 ? t - ans.t_miss : -1.0);
		fputc('}', o);
	}
	if (want_members) {
		char a[INET_ADDRSTRLEN];
		fputs(",\"members\":[", o);
		first = 1;
		for (int i = 0; i < MEM_HOSTS; i++) {
			const struct mem_host *h = &members[i];
			if (!h->used) continue;
			inet_ntop(AF_INET, &h->ip, a, sizeof(a));
			fprintf(o, "%s{\"mac\":\"%02x:%02x:%02x:%02x:%02x:%02x\",\"ip\":\"%s\",\"age\":%.1f,\"ver\":%d,"
				"\"reports\":%llu,\"leaves\":%llu,\"groups\":[",
				first ? "" : ",", h->mac[0], h->mac[1], h->mac[2], h->mac[3], h->mac[4], h->mac[5],
				a, t - h->t_last, h->ver, (unsigned long long)h->reports, (unsigned long long)h->leaves);
			int gf = 1;
			for (int j = 0; j < MEM_GROUPS; j++) {
				if (h->t_grp[j] < 0) continue;
				inet_ntop(AF_INET, &h->grp[j], a, sizeof(a));
				fprintf(o, "%s{\"grp\":\"%s\",\"age\":%.1f}", gf ? "" : ",", a, t - h->t_grp[j]);
				gf = 0;
			}
			fputc(']', o);
			if (h->t_leave >= 0) {
				inet_ntop(AF_INET, &h->leave_grp, a, sizeof(a));
				fprintf(o, ",\"leave\":{\"grp\":\"%s\",\"age\":%.1f}", a, t - h->t_leave);
			}
			fputc('}', o);
			first = 0;
		}
		fputc(']', o);
	}
	if (want_igmp || want_members) {
		/* the journal (oldest first) and the join times; ages from t, and the
		 * wall time of each, so the collector need not trust its own clock read */
		char a[INET_ADDRSTRLEN];
		fprintf(o, ",\"jrn_seq\":%u,\"jrn\":[", jrn_seq);
		first = 1;
		unsigned from = jrn_seq > JRN_RING ? jrn_seq - JRN_RING + 1 : 1;
		for (unsigned s = from; s <= jrn_seq; s++) {
			const struct jrn_ev *e = &jrn[s % JRN_RING];
			if (e->seq != s || t - e->t > JRN_KEEP) continue;
			if (e->grp) inet_ntop(AF_INET, &e->grp, a, sizeof(a)); else a[0] = 0;
			fprintf(o, "%s{\"s\":%u,\"w\":%.3f,\"k\":\"%c\",\"grp\":\"%s\",\"h\":%d",
				first ? "" : ",", e->seq, e->wall, e->k, a, e->host);
			if (e->k == 'G' || e->k == 'Q') fprintf(o, ",\"mr\":%u", e->mr);
			if (e->own) fputs(",\"o\":1", o);
			fputc('}', o);
			first = 0;
		}
		fprintf(o, "],\"join_seq\":%u,\"joins\":[", join_seq);
		first = 1;
		from = join_seq > JOIN_RING ? join_seq - JOIN_RING + 1 : 1;
		for (unsigned s = from; s <= join_seq; s++) {
			const struct join_res *r = &join_ring[s % JOIN_RING];
			if (r->seq != s) continue;
			inet_ntop(AF_INET, &r->grp, a, sizeof(a));
			fprintf(o, "%s{\"s\":%u,\"w\":%.3f,\"grp\":\"%s\",\"ms\":%d,\"pmt_ms\":%d}", first ? "" : ",", r->seq, r->wall, a, r->ms, r->pmt_ms);
			first = 0;
		}
		fputc(']', o);
	}
	fputs("}\n", o);
}

/*
 * The DF above is RFC 4445's: the swing of a buffer drained at the media rate,
 * taken as the window's own average. That is right for a constant rate. A
 * variable-rate channel whose rate changes within the second (3.7 to 11.7
 * Mbit/s: a cut, a sports scene) swings it although every packet came on time
 * - 0.5 s at 3 and 0.5 s at 9 Mbit/s read as 250 ms. The stream says itself
 * when its bytes are due: the PCR. The spread of (arrival - PCR) within the
 * window is the delivery's own share, whatever the rate does; a packet held
 * back for 300 ms is 300 ms there as well. Reported is the lower one: uneven
 * only if both say so (the other way round, an operator that smooths a
 * variable rate to a constant one is off its PCRs, but delivers evenly).
 * -1 = too few PCRs in the window, or none (no PMT read): only the first.
 */
static double pcr_spread(const struct group *g, double dt)
{
	if (g->pj_bad || g->pj_n < 5 || g->pj_last - g->pj_first < dt * 0.5) return -1;
	return (g->pj_hi - g->pj_lo) * 1000.0;
}

/* MDI of the window that ends: DF in ms, MLR in lost TS packets/s; not for
 * a window without a rate before it (a new or restarted stream) */
static void mdi_close(struct group *g, double t)
{
	double dt = t - g->win_t;
	if (dt < 0.5) return;
	double rate = g->win_bytes / dt;
	if (g->vb_skip > 0) g->vb_skip--;
	else if (rate > 0) {
		/* the buffer: empty at the start, empty again at the end (drained
		 * at the window's own rate); in a slot never lower than its bytes
		 * before the first datagram drained to the last one, never higher
		 * than after the last drained to the first - exact for a slot of
		 * one datagram, at most the slot's span too much otherwise */
		double lo = 0, hi = 0;
		for (int i = 0; i < VB_NB; i++) {
			if (g->vb_lo[i] == UINT32_MAX) continue;
			double a = g->vb_lo[i] - rate * g->vb_t1[i], b = g->vb_hi[i] - rate * g->vb_t0[i];
			if (a < lo) lo = a;
			if (b > hi) hi = b;
		}
		double df = (hi - lo) / rate * 1000.0, sp = pcr_spread(g, dt);
		/* (a window that ends in silence: the PCR after it shows the pause) */
		if (sp >= 0 && sp < df && t - g->t_last <= 0.1) df = sp;
		unsigned d = df > 60000 ? 60000 : (unsigned)(df + 0.5);
		unsigned m = (unsigned)((g->lost - g->win_lost) / dt + 0.5);
		/* nothing at its end: a hiccup or a stop, the next datagram tells */
		if (t - g->t_last > 0.1) { g->mdi_hold = 1; g->hold_df = d; g->hold_mlr = m; }
		else mdi_put(g, d, m);
	}
	memset(g->vb_lo, 0xff, sizeof(g->vb_lo));
	g->win_t = t;
	g->win_bytes = 0;
	g->win_lost = g->lost;
	g->pj_n = 0;
	g->pj_bad = 0;
}

/* mdi: close the MDI windows too (live, every second); not at the end of a
 * capture, whose last window is cut at its last datagram - counted at both
 * ends, it read as a swing of up to two datagrams with the delivery even */
static void update_rates(double t, int mdi)
{
	for (int i = 0; i < MAX_GROUPS; i++) {
		struct group *g = &groups[i];
		if (!g->used) continue;
		double dt = t - g->rep_t;
		if (dt < 0.5) continue;
		g->kbps = (unsigned)((g->bytes - g->rep_bytes) * 8 / dt / 1000);
		g->pps = (unsigned)((g->pkts - g->rep_pkts) / dt);
		g->rep_bytes = g->bytes;
		g->rep_pkts = g->pkts;
		g->rep_t = t;
		if (mdi) mdi_close(g, t);
	}
}

static int write_state(const char *path, double t, double up, const char *dev, int vid)
{
	char tmp[4096];
	if (snprintf(tmp, sizeof(tmp), "%s.tmp", path) >= (int)sizeof(tmp)) return -1;
	FILE *o = fopen(tmp, "w");
	if (!o) return -1;
	write_json(o, t, up, dev, vid, time(NULL));
	if (fclose(o) != 0) { unlink(tmp); return -1; }
	return rename(tmp, path);
}

/* ------------------------------------------------------- pcap file */

static uint32_t rd32(const uint8_t *p, int le)
{
	return le ? (p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24))
	          : (((uint32_t)p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3]);
}

/* ------------------------------------------------------- VLAN scan (-S) */

/*
 * -S SECS: which VLANs arrive on DEV. For SECS seconds every incoming frame
 * (nothing is filtered, the port is put in promiscuous mode for the time)
 * is counted per VLAN tag, and what the VLAN carries is noted: IPv4 / IPv6,
 * IPTV multicast, IGMP, DHCP, PPPoE, ARP. Prints one JSON object and ends.
 * The tag comes from the kernel (PACKET_AUXDATA) when the driver removed it,
 * otherwise from the frame itself; a second tag (QinQ) is noted as "inner".
 * Frames that carry no user traffic but keep the link itself (LLDP, STP,
 * LACP, loop detection...) are named ("ctl"), an EtherType not known here
 * is listed by its number ("types"); both are counted in "other" too.
 * Only headers are read (no payload kept), outgoing frames are skipped.
 */
#define VS_MAX 64
#define VS_TYPES 4
enum { CTL_STP, CTL_LLDP, CTL_CDP, CTL_LACP, CTL_OAM, CTL_CFM, CTL_LOOP, CTL_EAPOL, CTL_PAUSE, CTL_PTP, CTL_N };
static const char *const ctl_name[CTL_N] = { "stp", "lldp", "cdp", "lacp", "oam", "cfm", "loop", "eapol", "pause", "ptp" };
struct vscan {
	int vid;                 /* -1 = untagged, 0 = priority tag only */
	int inner;               /* QinQ inner VID, -1 = none */
	uint64_t frames, bytes, bcast, mcast, ipv4, ipv6, arp, pppoe, dhcp, igmp, iptv, other;
	uint64_t ctl[CTL_N];
	struct { unsigned et; uint64_t n; } types[VS_TYPES];   /* et: EtherType, or VS_LLC | DSAP */
};
#define VS_LLC 0x10000
static struct vscan vs[VS_MAX];
static int vs_n;
static uint64_t vs_over;     /* frames of VLANs beyond VS_MAX */
static int scan_mode;

static struct vscan *vs_get(int vid, int inner)
{
	for (int i = 0; i < vs_n; i++)
		if (vs[i].vid == vid && vs[i].inner == inner) return &vs[i];
	if (vs_n >= VS_MAX) return NULL;
	struct vscan *v = &vs[vs_n++];
	memset(v, 0, sizeof(*v));
	v->vid = vid;
	v->inner = inner;
	return v;
}

/* link control protocol of a frame that is no IP / ARP / PPPoE, -1 = none
 * known (*id: what it is by number). p = after the EtherType, n bytes */
static int vs_ctl(unsigned et, const uint8_t *p, int n, unsigned *id)
{
	*id = et;
	if (et < 0x600) {        /* a length: 802.3 with an LLC header */
		*id = VS_LLC | (n > 0 ? p[0] : 0);
		if (n >= 3 && p[0] == 0x42 && p[1] == 0x42) return CTL_STP;
		if (n >= 8 && p[0] == 0xaa && p[1] == 0xaa && p[3] == 0 && p[4] == 0 && p[5] == 0x0c) {
			unsigned pid = be16(p + 6);
			if (pid == 0x010b) return CTL_STP;       /* PVST+ */
			if (pid == 0x2000 || pid == 0x2003 || pid == 0x2004 || pid == 0x0111) return CTL_CDP;   /* CDP, VTP, DTP, UDLD */
		}
		return -1;
	}
	switch (et) {
	case 0x88cc: return CTL_LLDP;
	case 0x8809: return n > 0 && p[0] == 3 ? CTL_OAM : n > 0 && p[0] <= 2 ? CTL_LACP : -1;
	case 0x8902: return CTL_CFM;
	case 0x9000: case 0x8899: return CTL_LOOP;   /* loopback test; Realtek's (cheap switches) */
	case 0x888e: return CTL_EAPOL;
	case 0x8808: return CTL_PAUSE;
	case 0x88f7: return CTL_PTP;
	}
	return -1;
}

static int is_vlan_type(unsigned et)
{
	return et == 0x8100 || et == 0x88a8 || et == 0x9100;
}

/* f = frame as read, len = bytes read, wire = its length on the wire,
 * tag = VID the kernel took out of the frame, -1 = none */
static void vscan_frame(const uint8_t *f, int len, int wire, int tag)
{
	if (len < 14) return;
	int off = 12, vid = tag, inner = -1;
	unsigned et = be16(f + off);
	if (is_vlan_type(et) && len >= off + 6) {
		int v = be16(f + off + 2) & 0xfff;
		if (vid < 0) vid = v; else inner = v;
		off += 4;
		et = be16(f + off);
		if (inner < 0 && is_vlan_type(et) && len >= off + 6) {
			inner = be16(f + off + 2) & 0xfff;
			off += 4;
			et = be16(f + off);
		}
	}
	struct vscan *v = vs_get(vid, inner);
	if (!v) { vs_over++; return; }
	v->frames++;
	v->bytes += (uint64_t)wire;
	static const uint8_t bc[6] = { 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
	if (!memcmp(f, bc, 6)) v->bcast++;
	else if (f[0] & 1) v->mcast++;

	const uint8_t *p = f + off + 2;
	int n = len - off - 2;
	switch (et) {
	case 0x0800: {
		v->ipv4++;
		if (n < 20 || (p[0] >> 4) != 4) break;
		int ihl = (p[0] & 15) * 4;
		if (p[9] == 2) { v->igmp++; break; }
		if (p[9] != 17 || n < ihl + 8) break;
		/* UDP to a multicast group outside 224.0.0.x: a stream (SSDP, the
		 * devices' search for each other, is none) */
		if (p[16] >= 224 && p[16] <= 239 && !(p[16] == 224 && p[17] == 0 && p[18] == 0)) {
			static const uint8_t ssdp[4] = { 239, 255, 255, 250 };
			if (memcmp(p + 16, ssdp, 4)) v->iptv++;
			break;
		}
		if (be16(p + 6) & 0x1fff) break;     /* a later fragment has no ports */
		unsigned sp = be16(p + ihl), dp = be16(p + ihl + 2);
		if ((sp == 67 && dp == 68) || (sp == 68 && dp == 67)) v->dhcp++;
		break;
	}
	case 0x86dd: v->ipv6++; break;
	case 0x0806: v->arp++; break;
	case 0x8863: case 0x8864: v->pppoe++; break;
	default: {
		v->other++;
		unsigned id;
		int c = vs_ctl(et, p, n, &id);
		if (c >= 0) { v->ctl[c]++; break; }
		for (int i = 0; i < VS_TYPES; i++) {
			if (v->types[i].n && v->types[i].et != id) continue;
			v->types[i].et = id;
			v->types[i].n++;
			break;
		}
	}
	}
}

static int vs_cmp(const void *a, const void *b)
{
	const struct vscan *x = a, *y = b;
	if (x->vid != y->vid) return x->vid - y->vid;
	return x->inner - y->inner;
}

static void vscan_json(FILE *o, const char *dev, double secs, uint64_t drops, int promisc)
{
	qsort(vs, vs_n, sizeof(vs[0]), vs_cmp);
	fputs("{\"dev\":", o);
	json_str(o, dev ? dev : "");
	fprintf(o, ",\"seconds\":%.1f,\"drops\":%llu,\"promisc\":%s,\"over\":%llu,\"vlans\":[",
		secs, (unsigned long long)drops, promisc ? "true" : "false", (unsigned long long)vs_over);
	for (int i = 0; i < vs_n; i++) {
		struct vscan *v = &vs[i];
		fprintf(o, "%s{\"vid\":", i ? "," : "");
		if (v->vid < 0) fputs("null", o); else fprintf(o, "%d", v->vid);
		if (v->inner >= 0) fprintf(o, ",\"inner\":%d", v->inner);
		fprintf(o, ",\"frames\":%llu,\"bytes\":%llu,\"bcast\":%llu,\"mcast\":%llu,\"ipv4\":%llu,"
			"\"ipv6\":%llu,\"arp\":%llu,\"pppoe\":%llu,\"dhcp\":%llu,\"igmp\":%llu,\"iptv\":%llu,\"other\":%llu",
			(unsigned long long)v->frames, (unsigned long long)v->bytes, (unsigned long long)v->bcast,
			(unsigned long long)v->mcast, (unsigned long long)v->ipv4, (unsigned long long)v->ipv6,
			(unsigned long long)v->arp, (unsigned long long)v->pppoe, (unsigned long long)v->dhcp,
			(unsigned long long)v->igmp, (unsigned long long)v->iptv, (unsigned long long)v->other);
		int k = 0;
		for (int c = 0; c < CTL_N; c++)
			if (v->ctl[c]) fprintf(o, "%s\"%s\":%llu", k++ ? "," : ",\"ctl\":{", ctl_name[c], (unsigned long long)v->ctl[c]);
		if (k) fputc('}', o);
		k = 0;
		for (int c = 0; c < VS_TYPES && v->types[c].n; c++)
			fprintf(o, "%s\"%s0x%0*x\":%llu", k++ ? "," : ",\"types\":{", v->types[c].et & VS_LLC ? "LLC " : "",
				v->types[c].et & VS_LLC ? 2 : 4, v->types[c].et & 0xffff, (unsigned long long)v->types[c].n);
		if (k) fputc('}', o);
		fputc('}', o);
	}
	fputs("]}\n", o);
}

#define VS_BATCH 32
static int run_vscan(const char *dev, int secs)
{
	unsigned ifindex = if_nametoindex(dev);
	if (!ifindex) die(3, "no such device: %s", dev);
	/* protocol 0: nothing is received until bind(). With ETH_P_ALL here the
	 * socket took frames of every interface until then, and those (a few,
	 * from the LAN ports or the switch's CPU port) were listed as arriving
	 * on DEV, mostly as "no tag" */
	int fd = socket(AF_PACKET, SOCK_RAW, 0);
	if (fd < 0) die(4, "packet socket: %s", strerror(errno));
	int one = 1;
	if (setsockopt(fd, SOL_PACKET, PACKET_AUXDATA, &one, sizeof(one)) < 0)
		die(4, "auxdata: %s", strerror(errno));
#ifdef PACKET_IGNORE_OUTGOING
	/* what the router sends is not wanted: the kernel need not queue it (4.20+) */
	setsockopt(fd, SOL_PACKET, PACKET_IGNORE_OUTGOING, &one, sizeof(one));
#endif
	int rcv = 2 * 1024 * 1024;
	if (setsockopt(fd, SOL_SOCKET, SO_RCVBUFFORCE, &rcv, sizeof(rcv)) < 0)
		setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));
	struct sockaddr_ll sll = { .sll_family = AF_PACKET, .sll_protocol = htons(ETH_P_ALL), .sll_ifindex = ifindex };
	if (bind(fd, (struct sockaddr *)&sll, sizeof(sll)) < 0)
		die(4, "bind %s: %s", dev, strerror(errno));
	/* VLANs the router has not set up are dropped by the port otherwise;
	 * the membership ends with the socket */
	struct packet_mreq mr = { .mr_ifindex = ifindex, .mr_type = PACKET_MR_PROMISC };
	int promisc = setsockopt(fd, SOL_PACKET, PACKET_ADD_MEMBERSHIP, &mr, sizeof(mr)) == 0;
	{
		struct tpacket_stats ps;
		socklen_t pl = sizeof(ps);
		getsockopt(fd, SOL_PACKET, PACKET_STATISTICS, &ps, &pl);
	}

	/* headers only: MSG_TRUNC gives the real length */
	static uint8_t buf[VS_BATCH][128];
	static union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(struct tpacket_auxdata))]; } cbuf[VS_BATCH];
	static struct sockaddr_ll from[VS_BATCH];
	static struct iovec iov[VS_BATCH];
	static struct mmsghdr mm[VS_BATCH];
	double t0 = mono_now(), end = t0 + secs;
	uint64_t drops = 0;
	while (!stop) {
		double now = mono_now();
		if (now >= end) break;
		struct pollfd pfd = { .fd = fd, .events = POLLIN };
		int r = poll(&pfd, 1, (int)((end - now) * 1000) + 1);
		if (r < 0) { if (errno == EINTR) continue; die(5, "poll: %s", strerror(errno)); }
		if (r == 0) continue;
		if (pfd.revents & (POLLHUP | POLLNVAL)) die(6, "%s: device went away", dev);
		int got = 0;
		for (int burst = 0; burst < 4096 / VS_BATCH; burst++) {
			for (int i = 0; i < VS_BATCH; i++) {
				iov[i] = (struct iovec){ buf[i], sizeof(buf[i]) };
				mm[i].msg_hdr = (struct msghdr){ .msg_name = &from[i], .msg_namelen = sizeof(from[i]),
					.msg_iov = &iov[i], .msg_iovlen = 1, .msg_control = &cbuf[i], .msg_controllen = sizeof(cbuf[i]) };
				mm[i].msg_len = 0;
			}
			got = recvmmsg(fd, mm, VS_BATCH, MSG_DONTWAIT | MSG_TRUNC, NULL);
			if (got < 0) {
				if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) break;
				if (errno == ENETDOWN) { usleep(200000); break; }
				die(6, "recv: %s", strerror(errno));
			}
			for (int m = 0; m < got; m++) {
				if (from[m].sll_pkttype == PACKET_OUTGOING || from[m].sll_ifindex != (int)ifindex) continue;
				int n = (int)mm[m].msg_len, tag = -1, wire = n;
				struct msghdr *mh = &mm[m].msg_hdr;
				for (struct cmsghdr *c = CMSG_FIRSTHDR(mh); c; c = CMSG_NXTHDR(mh, c)) {
					if (c->cmsg_level != SOL_PACKET || c->cmsg_type != PACKET_AUXDATA) continue;
					struct tpacket_auxdata aux;
					memcpy(&aux, CMSG_DATA(c), sizeof(aux));
					if (aux.tp_vlan_tci || (aux.tp_status & TP_STATUS_VLAN_VALID)) {
						tag = aux.tp_vlan_tci & 0xfff;
						wire += 4;
					}
				}
				vscan_frame(buf[m], n > (int)sizeof(buf[m]) ? (int)sizeof(buf[m]) : n, wire, tag);
			}
			if (got < VS_BATCH) break;
		}
		/* the queue is empty: let frames gather for 5 ms instead of waking up
		 * for each one (the buffer holds far more, also at 1 Gbit/s) */
		if (got < VS_BATCH) usleep(5000);
	}
	struct tpacket_stats ps;
	socklen_t pl = sizeof(ps);
	if (getsockopt(fd, SOL_PACKET, PACKET_STATISTICS, &ps, &pl) == 0) drops = ps.tp_drops;
	close(fd);
	vscan_json(stdout, dev, mono_now() - t0, drops, promisc);
	return 0;
}

static void read_port_mac(const char *dev)
{
	char path[80];
	snprintf(path, sizeof(path), "/sys/class/net/%s/address", dev);
	FILE *af = fopen(path, "re");
	if (af) {
		if (fscanf(af, "%2hhx:%2hhx:%2hhx:%2hhx:%2hhx:%2hhx", &port_mac[0], &port_mac[1], &port_mac[2], &port_mac[3], &port_mac[4], &port_mac[5]) != 6)
			memset(port_mac, 0, sizeof(port_mac));
		fclose(af);
	}
}

/* ------------------------------------------ single frames in a silence (-K) */

/*
 * -K FILE: what still arrives on DEV while next to nothing does. Every frame
 * from outside is counted by VLAN and kind (the counters of the VLAN scan)
 * and the seconds in which one came are noted: one whole frame proves that
 * the cable, the port and the driver received at that moment. No content and
 * no address is kept. Frames of the port's own MAC that come back (a loop
 * behind the port) are no proof of anybody else and are counted apart.
 * The one address that matters - who sends LLDP / STP, i.e. which device the
 * cable ends in - goes out as a hash with the salt from TSMON_SALT, so it can
 * be compared before and after an outage and tells nothing else. With -k only
 * those link control frames (01:80:c2:00:00:0x) pass the filter: listening
 * for them costs nothing beside full traffic.
 * Started for a silence only. When the traffic is back (STRAY_BUSY frames in
 * a second) there is nothing left to count one by one: it says so and ends.
 */
#define STRAY_TIMES 48
#define STRAY_BUSY  3000
static long long stray_t[STRAY_TIMES];
static unsigned stray_tn;
static uint64_t stray_frames, stray_own, stray_ctl_hash;
static long long stray_last;

/* FNV-1a over salt, address, salt */
static uint64_t salted(const uint8_t *mac)
{
	const char *salt = getenv("TSMON_SALT");
	if (!salt || !*salt) return 0;
	uint64_t h = 0xcbf29ce484222325ULL;
	for (int r = 0; r < 2; r++) {
		for (const char *c = salt; *c; c++) { h ^= (uint8_t)*c; h *= 0x100000001b3ULL; }
		if (r) break;
		for (int i = 0; i < 6; i++) { h ^= mac[i]; h *= 0x100000001b3ULL; }
	}
	return h ? h : 1;
}

static void stray_frame(const uint8_t *f, int len, int wire, int tag, long long wall)
{
	static const uint8_t none[6], ctl[5] = { 0x01, 0x80, 0xc2, 0x00, 0x00 };
	if (len < 14) return;
	if (memcmp(port_mac, none, 6) && !memcmp(f + 6, port_mac, 6)) { stray_own++; return; }
	stray_frames++;
	stray_last = wall;
	if (!stray_tn || stray_t[(stray_tn - 1) % STRAY_TIMES] != wall) stray_t[stray_tn++ % STRAY_TIMES] = wall;
	unsigned et = be16(f + 12), id;
	if (!memcmp(f, ctl, 5)) {
		int k = vs_ctl(et, f + 14, len - 14, &id);
		if (k == CTL_STP || k == CTL_LLDP) stray_ctl_hash = salted(f + 6);
	}
	vscan_frame(f, len, wire, tag);
}

static int stray_write(const char *path, const char *dev, double up, int only_ctl, int busy)
{
	char tmp[4096];
	if (snprintf(tmp, sizeof(tmp), "%s.tmp", path) >= (int)sizeof(tmp)) return -1;
	FILE *o = fopen(tmp, "w");
	if (!o) return -1;
	fputs("{\"dev\":", o);
	json_str(o, dev);
	fprintf(o, ",\"pid\":%d,\"ts\":%lld,\"up\":%.1f,\"ctl_only\":%s,\"busy\":%s,\"frames\":%llu,\"own\":%llu,\"last\":", (int)getpid(),
		(long long)time(NULL), up, only_ctl ? "true" : "false", busy ? "true" : "false",
		(unsigned long long)stray_frames, (unsigned long long)stray_own);
	if (stray_frames) fprintf(o, "%lld", stray_last); else fputs("null", o);
	if (stray_ctl_hash) fprintf(o, ",\"ctl\":\"%016llx\"", (unsigned long long)stray_ctl_hash);
	fputs(",\"times\":[", o);
	unsigned n = stray_tn < STRAY_TIMES ? stray_tn : STRAY_TIMES;
	for (unsigned i = 0; i < n; i++) fprintf(o, "%s%lld", i ? "," : "", stray_t[(stray_tn - n + i) % STRAY_TIMES]);
	fputs("],\"vlans\":[", o);
	for (int i = 0; i < vs_n; i++) {
		struct vscan *v = &vs[i];
		uint64_t link = 0;
		for (int c = 0; c < CTL_N; c++) link += v->ctl[c];
		uint64_t mc = v->bcast + v->mcast, known = v->arp + v->dhcp + v->igmp + link;
		fprintf(o, "%s{\"vid\":", i ? "," : "");
		if (v->vid < 0) fputs("null", o); else fprintf(o, "%d", v->vid);
		fprintf(o, ",\"frames\":%llu,\"arp\":%llu,\"dhcp\":%llu,\"igmp\":%llu,\"ctl\":%llu,\"mcast\":%llu}",
			(unsigned long long)v->frames, (unsigned long long)v->arp, (unsigned long long)v->dhcp,
			(unsigned long long)v->igmp, (unsigned long long)link, (unsigned long long)(mc > known ? mc - known : 0));
	}
	fputs("]}\n", o);
	if (fclose(o) != 0) { unlink(tmp); return -1; }
	return rename(tmp, path);
}

static int run_stray(const char *dev, const char *path, int only_ctl)
{
	unsigned ifindex = if_nametoindex(dev);
	if (!ifindex) die(3, "no such device: %s", dev);
	read_port_mac(dev);
	int fd = socket(AF_PACKET, SOCK_RAW, 0);
	if (fd < 0) die(4, "packet socket: %s", strerror(errno));
	int one = 1;
	if (setsockopt(fd, SOL_PACKET, PACKET_AUXDATA, &one, sizeof(one)) < 0) die(4, "auxdata: %s", strerror(errno));
#ifdef PACKET_IGNORE_OUTGOING
	setsockopt(fd, SOL_PACKET, PACKET_IGNORE_OUTGOING, &one, sizeof(one));
#endif
	if (only_ctl) {
		struct sock_filter ins[] = {
			{ BPF_LD | BPF_W | BPF_ABS, 0, 0, 0 },
			{ BPF_JMP | BPF_JEQ | BPF_K, 0, 3, 0x0180c200 },
			{ BPF_LD | BPF_B | BPF_ABS, 0, 0, 4 },
			{ BPF_JMP | BPF_JEQ | BPF_K, 0, 1, 0 },
			{ BPF_RET | BPF_K, 0, 0, 128 },
			{ BPF_RET | BPF_K, 0, 0, 0 },
		};
		struct sock_fprog fp = { .len = sizeof(ins) / sizeof(ins[0]), .filter = ins };
		if (setsockopt(fd, SOL_SOCKET, SO_ATTACH_FILTER, &fp, sizeof(fp)) < 0) die(4, "attach filter: %s", strerror(errno));
	}
	struct sockaddr_ll sll = { .sll_family = AF_PACKET, .sll_protocol = htons(ETH_P_ALL), .sll_ifindex = ifindex };
	if (bind(fd, (struct sockaddr *)&sll, sizeof(sll)) < 0) die(4, "bind %s: %s", dev, strerror(errno));
	/* the link control addresses are taken by the port only when asked for */
	struct packet_mreq mr = { .mr_ifindex = ifindex, .mr_type = PACKET_MR_ALLMULTI };
	setsockopt(fd, SOL_PACKET, PACKET_ADD_MEMBERSHIP, &mr, sizeof(mr));

	double t0 = mono_now(), next = t0;
	uint64_t sec_n = 0;
	int busy = 0;
	while (!stop && !busy) {
		double t = mono_now();
		if (t >= next) {
			if (if_nametoindex(dev) != ifindex) die(6, "%s: device went away", dev);
			if (stray_write(path, dev, t - t0, only_ctl, 0) < 0) die(7, "cannot write %s: %s", path, strerror(errno));
			if (getppid() == 1) break;
			next = t + 1.0;
			sec_n = 0;
		}
		struct pollfd pfd = { .fd = fd, .events = POLLIN };
		int r = poll(&pfd, 1, (int)((next - t) * 1000) + 1);
		if (r < 0) { if (errno == EINTR) continue; die(5, "poll: %s", strerror(errno)); }
		if (r == 0) continue;
		if (pfd.revents & (POLLHUP | POLLNVAL)) die(6, "%s: device went away", dev);
		for (;;) {
			uint8_t buf[128];
			union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(struct tpacket_auxdata))]; } cb;
			struct sockaddr_ll from;
			struct iovec iov = { buf, sizeof(buf) };
			struct msghdr mh = { .msg_name = &from, .msg_namelen = sizeof(from), .msg_iov = &iov, .msg_iovlen = 1,
				.msg_control = &cb, .msg_controllen = sizeof(cb) };
			ssize_t n = recvmsg(fd, &mh, MSG_DONTWAIT | MSG_TRUNC);
			if (n < 0) {
				if (errno == EINTR) continue;
				/* the link went down: it may come back within the silence */
				if (errno == ENETDOWN) { usleep(200000); break; }
				if (errno == EAGAIN || errno == EWOULDBLOCK) break;
				die(6, "recv: %s", strerror(errno));
			}
			if (from.sll_pkttype == PACKET_OUTGOING || from.sll_ifindex != (int)ifindex) continue;
			int tag = -1, wire = (int)n;
			for (struct cmsghdr *c = CMSG_FIRSTHDR(&mh); c; c = CMSG_NXTHDR(&mh, c)) {
				if (c->cmsg_level != SOL_PACKET || c->cmsg_type != PACKET_AUXDATA) continue;
				struct tpacket_auxdata aux;
				memcpy(&aux, CMSG_DATA(c), sizeof(aux));
				if (aux.tp_vlan_tci || (aux.tp_status & TP_STATUS_VLAN_VALID)) { tag = aux.tp_vlan_tci & 0xfff; wire += 4; }
			}
			stray_frame(buf, n > (ssize_t)sizeof(buf) ? (int)sizeof(buf) : (int)n, wire, tag, (long long)time(NULL));
			if (++sec_n >= STRAY_BUSY) { busy = 1; break; }
		}
	}
	close(fd);
	/* the file stays: the last count is read after this process has ended */
	stray_write(path, dev, mono_now() - t0, only_ctl, busy);
	return 0;
}

/* ------------------------------------------------- strangers at home (-X) */

/*
 * -X FILE [-a IP,IP]: on every interface, answers of a DHCP server that is not
 * this router (its own ones go out, these come in) and ARP frames in which
 * somebody else uses one of this router's addresses (-a). Counted per port,
 * with the time of the last one; whose they are is not kept. The filter drops
 * everything else in the kernel.
 */
#define LANW_IFS 24
#define LANW_IPS 8
#define LANW_MACS 48
static struct { int ifindex; uint64_t dhcp, arp; long long last; } lanw[LANW_IFS];
static int lanw_n, lanw_nip, lanw_nmac;
static uint32_t lanw_ip[LANW_IPS];
static uint8_t lanw_mac[LANW_MACS][6];

static void lanw_macs(void)
{
	struct if_nameindex *l = if_nameindex();
	lanw_nmac = 0;
	for (struct if_nameindex *i = l; i && i->if_index && lanw_nmac < LANW_MACS; i++) {
		read_port_mac(i->if_name);
		memcpy(lanw_mac[lanw_nmac++], port_mac, 6);
	}
	if (l) if_freenameindex(l);
}

static void lanw_frame(const uint8_t *f, int n, int ifindex, long long wall)
{
	unsigned et = n >= 14 ? be16(f + 12) : 0;
	int arp = 0;
	if (et == 0x0806 && n >= 42) {
		uint32_t spa;
		memcpy(&spa, f + 28, 4);
		int ours = 0;
		for (int i = 0; i < lanw_nip; i++) if (lanw_ip[i] == spa) ours = 1;
		for (int i = 0; i < lanw_nmac; i++) if (!memcmp(lanw_mac[i], f + 22, 6)) ours = 0;
		if (!ours) return;
		arp = 1;
	}
	else if (et == 0x0800 && n >= 42) {
		const uint8_t *p = f + 14;
		int ihl = (p[0] & 15) * 4;
		if (p[9] != 17 || (be16(p + 6) & 0x1fff) || n < 14 + ihl + 9) return;
		/* a server's answer: port 67 -> 68, BOOTREPLY */
		if (be16(p + ihl) != 67 || be16(p + ihl + 2) != 68 || p[ihl + 8] != 2) return;
	}
	else return;
	int i = 0;
	while (i < lanw_n && lanw[i].ifindex != ifindex) i++;
	if (i == lanw_n) {
		if (lanw_n == LANW_IFS) return;
		lanw[lanw_n++].ifindex = ifindex;
	}
	if (arp) lanw[i].arp++; else lanw[i].dhcp++;
	lanw[i].last = wall;
}

static int run_lanw(const char *path, char *ips)
{
	for (char *t = ips ? strtok(ips, ",") : NULL; t && lanw_nip < LANW_IPS; t = strtok(NULL, ","))
		if (inet_pton(AF_INET, t, &lanw_ip[lanw_nip]) == 1) lanw_nip++;
	int fd = socket(AF_PACKET, SOCK_RAW, 0);
	if (fd < 0) die(4, "packet socket: %s", strerror(errno));
	struct sock_filter ins[] = {
		{ BPF_LD | BPF_B | BPF_ABS, 0, 0, (uint32_t)(SKF_AD_OFF + SKF_AD_PKTTYPE) },
		{ BPF_JMP | BPF_JEQ | BPF_K, 10, 0, PACKET_OUTGOING },
		{ BPF_LD | BPF_H | BPF_ABS, 0, 0, 12 },
		{ BPF_JMP | BPF_JEQ | BPF_K, 7, 0, 0x0806 },
		{ BPF_JMP | BPF_JEQ | BPF_K, 0, 7, 0x0800 },
		{ BPF_LD | BPF_B | BPF_ABS, 0, 0, 23 },
		{ BPF_JMP | BPF_JEQ | BPF_K, 0, 5, 17 },
		{ BPF_LDX | BPF_B | BPF_MSH, 0, 0, 14 },
		{ BPF_LD | BPF_W | BPF_IND, 0, 0, 14 },
		{ BPF_JMP | BPF_JEQ | BPF_K, 1, 2, (67u << 16) | 68 },
		{ BPF_RET | BPF_K, 0, 0, 0 },
		{ BPF_RET | BPF_K, 0, 0, 128 },
		{ BPF_RET | BPF_K, 0, 0, 0 },
	};
	struct sock_fprog fp = { .len = sizeof(ins) / sizeof(ins[0]), .filter = ins };
	if (setsockopt(fd, SOL_SOCKET, SO_ATTACH_FILTER, &fp, sizeof(fp)) < 0) die(4, "attach filter: %s", strerror(errno));
	struct sockaddr_ll sll = { .sll_family = AF_PACKET, .sll_protocol = htons(ETH_P_ALL) };
	if (bind(fd, (struct sockaddr *)&sll, sizeof(sll)) < 0) die(4, "bind: %s", strerror(errno));
	double next = 0, macs = 0;
	while (!stop) {
		double t = mono_now();
		if (t >= macs) { lanw_macs(); macs = t + 60; }
		if (t >= next) {
			char tmp[4096];
			if (snprintf(tmp, sizeof(tmp), "%s.tmp", path) >= (int)sizeof(tmp)) die(7, "path too long");
			FILE *o = fopen(tmp, "w");
			if (!o) die(7, "cannot write %s: %s", path, strerror(errno));
			fprintf(o, "{\"pid\":%d,\"ts\":%lld,\"ports\":[", (int)getpid(), (long long)time(NULL));
			int k = 0;
			for (int i = 0; i < lanw_n; i++) {
				char dev[IF_NAMESIZE];
				if (!if_indextoname(lanw[i].ifindex, dev)) continue;
				fputs(k++ ? ",{\"dev\":" : "{\"dev\":", o);
				json_str(o, dev);
				fprintf(o, ",\"dhcp\":%llu,\"arp\":%llu,\"last\":%lld}", (unsigned long long)lanw[i].dhcp, (unsigned long long)lanw[i].arp, lanw[i].last);
			}
			fputs("]}\n", o);
			if (fclose(o) != 0 || rename(tmp, path) < 0) die(7, "cannot write %s: %s", path, strerror(errno));
			if (getppid() == 1) break;
			next = t + 10;
		}
		struct pollfd pfd = { .fd = fd, .events = POLLIN };
		int r = poll(&pfd, 1, (int)((next - t) * 1000) + 1);
		if (r < 0) { if (errno == EINTR) continue; die(5, "poll: %s", strerror(errno)); }
		if (r == 0) continue;
		uint8_t buf[128];
		struct sockaddr_ll from;
		socklen_t fl = sizeof(from);
		ssize_t n = recvfrom(fd, buf, sizeof(buf), MSG_DONTWAIT, (struct sockaddr *)&from, &fl);
		/* (one interface that goes down flags the socket; the others go on) */
		if (n < 0) { if (errno == ENETDOWN) usleep(200000); continue; }
		if (from.sll_pkttype != PACKET_OUTGOING) lanw_frame(buf, (int)n, from.sll_ifindex, (long long)time(NULL));
	}
	close(fd);
	unlink(path);
	return 0;
}

/* -r FILE -W OUT: see mask_frame */
static int run_mask(const char *file, const char *out)
{
	FILE *f = fopen(file, "rb"), *o;
	uint8_t hdr[24], rec[16];
	static uint8_t buf[262144];
	unsigned n = 0, gone = 0;
	if (!f) die(1, "cannot open %s: %s", file, strerror(errno));
	if (fread(hdr, 1, 24, f) != 24 || (rd32(hdr, 1) != 0xa1b2c3d4 && rd32(hdr, 0) != 0xa1b2c3d4)) die(1, "%s: not a pcap file", file);
	int le = rd32(hdr, 1) == 0xa1b2c3d4, fd = open(out, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
	if (fd < 0 || !(o = fdopen(fd, "wb"))) die(1, "cannot write %s: %s", out, strerror(errno));
	fwrite(hdr, 1, 24, o);
	while (fread(rec, 1, 16, f) == 16) {
		uint32_t incl = rd32(rec + 8, le);
		if (incl > sizeof(buf) || fread(buf, 1, incl, f) != incl) break;
		if (!mask_frame(buf, (int)incl)) { gone++; continue; }
		fwrite(rec, 1, 16, o);
		fwrite(buf, 1, incl, o);
		n++;
	}
	fclose(f);
	int bad = ferror(o);
	if (fclose(o)) bad = 1;
	if (bad) { unlink(out); die(1, "cannot write %s", out); }
	printf("{\"n\":%u,\"left_out\":%u}\n", n, gone);
	return 0;
}

static int run_pcap(const char *file)
{
	FILE *f = fopen(file, "rb");
	if (!f) die(1, "cannot open %s: %s", file, strerror(errno));
	uint8_t hdr[24], rec[16];
	static uint8_t buf[262144];
	unsigned serial = 0;
	double t_cap = -1;
	pcap_mode = both_ways = 1;
	if (fread(hdr, 1, 24, f) != 24) die(1, "%s: not a pcap file", file);
	int le = 0;
	double tdiv = 1e6;
	if (hdr[0] == 0xd4 && hdr[1] == 0xc3 && hdr[2] == 0xb2 && hdr[3] == 0xa1) le = 1;
	else if (hdr[0] == 0xa1 && hdr[1] == 0xb2 && hdr[2] == 0xc3 && hdr[3] == 0xd4) le = 0;
	else if (hdr[0] == 0x4d && hdr[1] == 0x3c && hdr[2] == 0xb2 && hdr[3] == 0xa1) { le = 1; tdiv = 1e9; }
	else if (hdr[0] == 0xa1 && hdr[1] == 0xb2 && hdr[2] == 0x3c && hdr[3] == 0x4d) { le = 0; tdiv = 1e9; }
	else die(1, "%s: not a pcap file", file);
	if (rd32(hdr + 20, le) != 1) die(1, "%s: not an Ethernet capture", file);

	double t0 = -1, t = 0;
	while (fread(rec, 1, 16, f) == 16) {
		uint32_t incl = rd32(rec + 8, le), orig = rd32(rec + 12, le);
		if (incl > sizeof(buf)) break;
		if (fread(buf, 1, incl, f) != incl) break;
		t = rd32(rec, le) + rd32(rec + 4, le) / tdiv;
		if (t0 < 0) t0 = t;
		if (scan_mode) { vscan_frame(buf, (int)incl, (int)orig, -1); continue; }
		incl = (uint32_t)cap_unpack(buf, (int)incl, (int)orig, (int)sizeof(buf), ++serial);
		if (t_cap < 0) t_cap = t;
		for (; t - t_cap >= 1; t_cap += 1) cap_tick(t_cap + 1);
		/* no direction in a capture: queries and reports are told by type */
		const char *in = getenv("TSMON_PCAP_IN");
		char mac[18] = "";
		if (in && incl >= 12)
			snprintf(mac, sizeof(mac), "%02x:%02x:%02x:%02x:%02x:%02x", buf[6], buf[7], buf[8], buf[9], buf[10], buf[11]);
		pcap_in = in && !strcasecmp(in, mac);
		/* the MDI's 1 s windows, as live */
		for (int i = 0; i < MAX_GROUPS; i++)
			if (groups[i].used && t - groups[i].win_t >= 1.0) mdi_close(&groups[i], t);
		handle_frame(buf, incl, orig, t, 0);
		if ((want_members || want_igmp) && !pcap_in) handle_frame(buf, incl, orig, t, 1);
	}
	fclose(f);
	if (scan_mode) {
		vscan_json(stdout, file, t0 >= 0 ? t - t0 : 0, 0, 0);
		return 0;
	}
	/* rates over the whole file */
	for (int i = 0; i < MAX_GROUPS; i++)
		if (groups[i].used) groups[i].rep_t = groups[i].t_first;
	hold_expire(t, 1);
	cap_finish(t);
	members_expire(t);
	ans_expire(t);
	join_expire(t);
	/* the capture ended: a join with data whose PMT did not come in it */
	for (int i = 0; i < JOIN_PEND; i++)
		if (join_pend[i].grp && join_pend[i].data_ms >= 0) join_done(i, join_pend[i].data_ms, -1);
	update_rates(t, 0);
	write_json(stdout, t, t0 >= 0 ? t - t0 : 0, file, 0, time(NULL));
	return 0;
}

/* --------------------------------------- bridge per-VLAN counters (-B) */

static const char *vs_path;      /* -B FILE */
static int vs_vid, vs_fd = -1;
static unsigned vs_seq;

/* one line per device that carries the VLAN: "dev rx_bytes rx_packets
 * tx_bytes tx_packets" */
static void vs_attrs(FILE *o, const char *dev, struct rtattr *a, int len, int depth)
{
	for (; RTA_OK(a, len); a = RTA_NEXT(a, len)) {
		int type = a->rta_type & NLA_TYPE_MASK;
		if (depth == 0 && (type == IFLA_STATS_LINK_XSTATS || type == IFLA_STATS_LINK_XSTATS_SLAVE))
			vs_attrs(o, dev, RTA_DATA(a), RTA_PAYLOAD(a), 1);
		else if (depth == 1 && type == LINK_XSTATS_TYPE_BRIDGE)
			vs_attrs(o, dev, RTA_DATA(a), RTA_PAYLOAD(a), 2);
		else if (depth == 2 && type == BRIDGE_XSTATS_VLAN && RTA_PAYLOAD(a) >= sizeof(struct bridge_vlan_xstats)) {
			struct bridge_vlan_xstats v;
			memcpy(&v, RTA_DATA(a), sizeof(v));
			if (v.vid == vs_vid)
				fprintf(o, "%s %llu %llu %llu %llu\n", dev, (unsigned long long)v.rx_bytes, (unsigned long long)v.rx_packets,
					(unsigned long long)v.tx_bytes, (unsigned long long)v.tx_packets);
		}
	}
}

/* the messages of one recv(): 1 = the dump ended (*ok: without an error) */
static int vs_msgs(FILE *o, char *buf, ssize_t n, unsigned seq, int *ok)
{
	for (struct nlmsghdr *h = (struct nlmsghdr *)buf; NLMSG_OK(h, (unsigned)n); h = NLMSG_NEXT(h, n)) {
		if (h->nlmsg_seq != seq) continue;
		if (h->nlmsg_type == NLMSG_DONE) { *ok = 1; return 1; }
		if (h->nlmsg_type == NLMSG_ERROR) return 1;
		if (h->nlmsg_type != RTM_NEWSTATS || h->nlmsg_len < NLMSG_LENGTH(sizeof(struct if_stats_msg))) continue;
		struct if_stats_msg *sm = NLMSG_DATA(h);
		char dev[IF_NAMESIZE];
		if (!if_indextoname(sm->ifindex, dev)) continue;
		struct rtattr *a = (struct rtattr *)((char *)sm + NLMSG_ALIGN(sizeof(*sm)));
		vs_attrs(o, dev, a, h->nlmsg_len - NLMSG_LENGTH(sizeof(*sm)), 0);
	}
	return 0;
}

/* tests (TSMON_NL_REPLAY): the dump answer from a file, sequence 0 */
static int vs_parse_file(const char *path)
{
	static char buf[65536];
	FILE *f = fopen(path, "rb");
	if (!f) return -1;
	ssize_t n = (ssize_t)fread(buf, 1, sizeof(buf), f);
	fclose(f);
	FILE *o = fopen(vs_path, "w");
	if (!o) return -1;
	fprintf(o, "ts %lld\n", (long long)time(NULL));
	int ok = 0;
	vs_msgs(o, buf, n, 0, &ok);
	fclose(o);
	return ok ? 0 : -1;
}

/* dump the stats of all devices (the kernel sends the bridge's own VLAN
 * counters with XSTATS, a port's with XSTATS_SLAVE) and write the file
 * atomically; 0 = written */
static int vs_write(void)
{
	/* tests: a captured netlink answer instead of the kernel's */
	const char *replay = getenv("TSMON_NL_REPLAY");
	if (replay) return vs_parse_file(replay);
	if (vs_fd < 0) {
		vs_fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
		if (vs_fd < 0) return -1;
		struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
		struct timeval tv = { .tv_sec = 0, .tv_usec = 500000 };
		setsockopt(vs_fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
		if (bind(vs_fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) { close(vs_fd); vs_fd = -1; return -1; }
	}
	struct { struct nlmsghdr n; struct if_stats_msg s; } req;
	memset(&req, 0, sizeof(req));
	req.n.nlmsg_len = NLMSG_LENGTH(sizeof(struct if_stats_msg));
	req.n.nlmsg_type = RTM_GETSTATS;
	req.n.nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP;
	req.n.nlmsg_seq = ++vs_seq;
	req.s.family = AF_UNSPEC;
	req.s.filter_mask = IFLA_STATS_FILTER_BIT(IFLA_STATS_LINK_XSTATS) | IFLA_STATS_FILTER_BIT(IFLA_STATS_LINK_XSTATS_SLAVE);
	if (send(vs_fd, &req, req.n.nlmsg_len, 0) < 0) { close(vs_fd); vs_fd = -1; return -1; }

	char tmp[4096];
	if (snprintf(tmp, sizeof(tmp), "%s.tmp", vs_path) >= (int)sizeof(tmp)) return -1;
	FILE *o = fopen(tmp, "w");
	if (!o) return -1;
	fprintf(o, "ts %lld\n", (long long)time(NULL));
	static char buf[65536];
	int done = 0, ok = 0;
	while (!done) {
		ssize_t n = recv(vs_fd, buf, sizeof(buf), 0);
		if (n <= 0) break;
		done = vs_msgs(o, buf, n, vs_seq, &ok);
	}
	if (fclose(o) != 0 || !ok) {
		unlink(tmp);
		/* a broken answer: the next try opens the socket again */
		if (!ok && vs_fd >= 0) { close(vs_fd); vs_fd = -1; }
		return -1;
	}
	return rename(tmp, vs_path);
}

static int write_state(const char *path, double t, double up, const char *dev, int vid);

/* -B with nothing to capture: only the counters, once a second (and the
 * state file without groups, so the collector sees the helper alive) */
static int run_vstats(const char *state, const char *dev, int vid)
{
	double t0 = mono_now();
	while (!stop) {
		vs_write();
		double t = mono_now();
		if (state && write_state(state, t, t - t0, dev, vid) < 0)
			die(7, "cannot write %s: %s", state, strerror(errno));
		if (getppid() == 1) break;
		usleep(1000000);
	}
	unlink(vs_path);
	if (state) unlink(state);
	return 0;
}

/* ----------------------------------------------------------- live */

struct prog {
	struct sock_filter ins[128];
	int n;
	/* jumps to fix up: index, target for jt, target for jf (-1 = keep) */
	int fix_jt[128], fix_jf[128];
};

#define L_ACCEPT 1000
#define L_DROP   1001

static int emit(struct prog *p, uint16_t code, uint32_t k, int jt, int jf)
{
	if (p->n >= (int)(sizeof(p->ins) / sizeof(p->ins[0])))
		die(1, "internal error: filter too long");
	int i = p->n++;
	p->ins[i] = (struct sock_filter){ code, 0, 0, k };
	p->fix_jt[i] = jt;
	p->fix_jf[i] = jf;
	return i;
}

/* IPv4 header at base: UDP, to 224.0.0.0/4 but not 224.0.0.0/24; with -D
 * also unfragmented UDP from port 67 to port 68 (DHCP server replies); with
 * -Q / -M also IGMP (protocol 2), alone with -I */
static void emit_ipcheck(struct prog *p, int base)
{
	int next, j_mc;
	emit(p, BPF_LD | BPF_B | BPF_ABS, base + 9, 0, 0);
	if (!want_stream) {
		/* IGMP only (-I) */
		emit(p, BPF_JMP | BPF_JEQ | BPF_K, 2, L_ACCEPT, L_DROP);
		return;
	}
	if (want_igmp || want_members) {
		/* UDP continues below; IGMP (protocol 2) is passed as it is */
		emit(p, BPF_JMP | BPF_JEQ | BPF_K, 17, p->n + 2, p->n + 1);
		emit(p, BPF_JMP | BPF_JEQ | BPF_K, 2, L_ACCEPT, L_DROP);
	}
	else {
		next = p->n + 1;
		emit(p, BPF_JMP | BPF_JEQ | BPF_K, 17, next, L_DROP);
	}
	emit(p, BPF_LD | BPF_W | BPF_ABS, base + 16, 0, 0);
	emit(p, BPF_ALU | BPF_AND | BPF_K, 0xf0000000, 0, 0);
	next = p->n + 1;
	j_mc = emit(p, BPF_JMP | BPF_JEQ | BPF_K, 0xe0000000, next, want_dhcp ? -2 : L_DROP);  /* jf fixed below */
	emit(p, BPF_LD | BPF_W | BPF_ABS, base + 16, 0, 0);
	emit(p, BPF_ALU | BPF_AND | BPF_K, 0xffffff00, 0, 0);
	emit(p, BPF_JMP | BPF_JEQ | BPF_K, 0xe0000000, L_DROP, L_ACCEPT);
	if (!want_dhcp) return;
	p->fix_jf[j_mc] = p->n;
	emit(p, BPF_LD | BPF_H | BPF_ABS, base + 6, 0, 0);
	emit(p, BPF_JMP | BPF_JSET | BPF_K, 0x1fff, L_DROP, p->n + 1);
	emit(p, BPF_LDX | BPF_B | BPF_MSH, base, 0, 0);
	emit(p, BPF_LD | BPF_H | BPF_IND, base, 0, 0);
	emit(p, BPF_JMP | BPF_JEQ | BPF_K, 67, p->n + 1, L_DROP);
	emit(p, BPF_LD | BPF_H | BPF_IND, base + 2, 0, 0);
	emit(p, BPF_JMP | BPF_JEQ | BPF_K, 68, L_ACCEPT, L_DROP);
}

static void build_filter(struct prog *p, int vid)
{
	int accept, drop, i;
	p->n = 0;
	if (!vid) {
		emit(p, BPF_LD | BPF_H | BPF_ABS, 12, 0, 0);
		emit(p, BPF_JMP | BPF_JEQ | BPF_K, 0x0800, p->n + 1, L_DROP);
		emit_ipcheck(p, 14);
	}
	else {
		/* the tag is usually moved out of the frame by the kernel (ancillary
		 * data); handle a tag left inline too */
		int j_inline;
		emit(p, BPF_LD | BPF_W | BPF_ABS, SKF_AD_OFF + SKF_AD_VLAN_TAG_PRESENT, 0, 0);
		j_inline = emit(p, BPF_JMP | BPF_JEQ | BPF_K, 1, p->n + 1, -2);  /* jf fixed below */
		emit(p, BPF_LD | BPF_W | BPF_ABS, SKF_AD_OFF + SKF_AD_VLAN_TAG, 0, 0);
		emit(p, BPF_ALU | BPF_AND | BPF_K, 0x0fff, 0, 0);
		emit(p, BPF_JMP | BPF_JEQ | BPF_K, vid, p->n + 1, L_DROP);
		emit(p, BPF_LD | BPF_H | BPF_ABS, 12, 0, 0);
		emit(p, BPF_JMP | BPF_JEQ | BPF_K, 0x0800, p->n + 1, L_DROP);
		emit_ipcheck(p, 14);
		p->fix_jf[j_inline] = p->n;
		emit(p, BPF_LD | BPF_H | BPF_ABS, 12, 0, 0);
		int j_q = emit(p, BPF_JMP | BPF_JEQ | BPF_K, 0x8100, p->n + 1, untagged ? -2 : L_DROP);  /* jf fixed below */
		emit(p, BPF_LD | BPF_H | BPF_ABS, 14, 0, 0);
		emit(p, BPF_ALU | BPF_AND | BPF_K, 0x0fff, 0, 0);
		emit(p, BPF_JMP | BPF_JEQ | BPF_K, vid, p->n + 1, L_DROP);
		emit(p, BPF_LD | BPF_H | BPF_ABS, 16, 0, 0);
		emit(p, BPF_JMP | BPF_JEQ | BPF_K, 0x0800, p->n + 1, L_DROP);
		emit_ipcheck(p, 18);
		if (untagged) {
			/* no tag at all (-u): a frame of the port's PVID, i.e. of the
			 * VLAN; A still holds the EtherType at offset 12. Without -u such
			 * frames were dropped, and on a port where the IPTV VLAN is
			 * untagged the helper saw nothing (no picture quality, no
			 * operator queries, no decoders' IGMP) */
			p->fix_jf[j_q] = p->n;
			emit(p, BPF_JMP | BPF_JEQ | BPF_K, 0x0800, p->n + 1, L_DROP);
			emit_ipcheck(p, 14);
		}
	}
	accept = emit(p, BPF_RET | BPF_K, 0x40000, 0, 0);
	drop = emit(p, BPF_RET | BPF_K, 0, 0, 0);
	for (i = 0; i < p->n; i++) {
		if (BPF_CLASS(p->ins[i].code) != BPF_JMP) continue;
		int tt = p->fix_jt[i] == L_ACCEPT ? accept : p->fix_jt[i] == L_DROP ? drop : p->fix_jt[i];
		int tf = p->fix_jf[i] == L_ACCEPT ? accept : p->fix_jf[i] == L_DROP ? drop : p->fix_jf[i];
		if (tt <= i || tf <= i || tt - i - 1 > 255 || tf - i - 1 > 255)
			die(1, "internal error: filter jump");
		p->ins[i].jt = tt - i - 1;
		p->ins[i].jf = tf - i - 1;
	}
}

static void on_signal(int sig) { (void)sig; stop = 1; }
/* SIGUSR1: capture now ("TV froze now") */
static volatile sig_atomic_t cap_ask;
static void on_ask(int sig) { (void)sig; cap_ask = 1; }

/* datagrams per recvmmsg (at 20 Mbit/s ~1900 a second); RX_SNAP holds the
 * longest IP packet whole: datagrams joined by the kernel (GRO, see
 * handle_frame) come as one of up to 64 kB, and a cut one would lose TS
 * packets and their counters would look like a loss (9 kB did, from 7
 * datagrams on). Static: only the part really written takes memory */
#define RX_BATCH 16
#define RX_SNAP  (65536 + 64)
static uint8_t rx_buf[RX_BATCH][RX_SNAP];
static struct iovec rx_iov[RX_BATCH];
static struct sockaddr_ll rx_from[RX_BATCH];
static struct mmsghdr rx_mm[RX_BATCH];
static union { char b[CMSG_SPACE(sizeof(struct timespec)) + 64]; struct cmsghdr align; } rx_ctl[RX_BATCH];

/* the kernel's stamp of a message, -1 = none */
static double rx_stamp(struct msghdr *m)
{
	for (struct cmsghdr *c = CMSG_FIRSTHDR(m); c; c = CMSG_NXTHDR(m, c))
		if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_TIMESTAMPNS && c->cmsg_len >= CMSG_LEN(sizeof(struct timespec))) {
			struct timespec ts;
			memcpy(&ts, CMSG_DATA(c), sizeof(ts));
			return ts.tv_sec + ts.tv_nsec / 1e9;
		}
	return -1;
}

static int run_live(const char *dev, int vid, int dir_out, const char *state)
{
	struct prog prog;
	unsigned ifindex = if_nametoindex(dev);
	if (!ifindex) die(3, "no such device: %s", dev);
	read_port_mac(dev);

	/* protocol 0: the socket receives nothing until bind() below, so no
	 * unfiltered packet is queued while the filter is being attached */
	int fd = socket(AF_PACKET, SOCK_RAW, 0);
	if (fd < 0) die(4, "packet socket: %s", strerror(errno));

	/* filter first, then bind: no unfiltered packet is ever queued */
	build_filter(&prog, vid);
	struct sock_fprog fp = { .len = prog.n, .filter = prog.ins };
	if (setsockopt(fd, SOL_SOCKET, SO_ATTACH_FILTER, &fp, sizeof(fp)) < 0)
		die(4, "attach filter: %s", strerror(errno));

	/* SO_RCVBUF is capped by net.core.rmem_max (about 200 kB on OpenWrt);
	 * as root the force variant gives the full size, so bursts are not dropped */
	int rcv = 2 * 1024 * 1024;
	if (setsockopt(fd, SOL_SOCKET, SO_RCVBUFFORCE, &rcv, sizeof(rcv)) < 0)
		setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));

	int one = 1;
	setsockopt(fd, SOL_SOCKET, SO_TIMESTAMPNS, &one, sizeof(one));

	struct sockaddr_ll sll = { .sll_family = AF_PACKET, .sll_protocol = htons(ETH_P_ALL), .sll_ifindex = ifindex };
	if (bind(fd, (struct sockaddr *)&sll, sizeof(sll)) < 0)
		die(4, "bind %s: %s", dev, strerror(errno));

	/* multicast the device has not joined itself (e.g. a decoder's
	 * channels on a bridge port) must reach the socket too */
	struct packet_mreq mr = { .mr_ifindex = ifindex, .mr_type = PACKET_MR_ALLMULTI };
	setsockopt(fd, SOL_PACKET, PACKET_ADD_MEMBERSHIP, &mr, sizeof(mr));

	/* drop what was queued before the filter took effect */
	{
		uint8_t junk[64];
		while (recv(fd, junk, sizeof(junk), MSG_DONTWAIT) > 0);
		struct tpacket_stats ps;
		socklen_t pl = sizeof(ps);
		getsockopt(fd, SOL_PACKET, PACKET_STATISTICS, &ps, &pl);
	}

	double t_start = mono_now(), next_rep = t_start + 1.0;
	/* (packets are counted by the monotonic clock, see rx_time: a clock step
	 * (NTP) is never taken for a pause) */
	rx_clock(t_start, wall_now());
	write_state(state, t_start, 0, dev, vid);

	while (!stop) {
		double nowm = mono_now();
		int timeout = (int)((next_rep - nowm) * 1000);
		if (timeout < 0) timeout = 0;
		struct pollfd pfd = { .fd = fd, .events = POLLIN };
		int r = poll(&pfd, 1, timeout);
		if (r < 0 && errno != EINTR) die(5, "poll: %s", strerror(errno));
		if (r > 0 && (pfd.revents & (POLLHUP | POLLNVAL)))
			die(6, "%s: device went away", dev);
		if (r > 0 && (pfd.revents & POLLERR)) {
			/* the link went down (cable, the ONT, the switch restarting): the
			 * kernel flags the socket with ENETDOWN and passes packets again
			 * when it comes back. That is exactly a moment worth measuring
			 * through - ending here made every short link drop a "helper
			 * failed" with a restart delay and lost counters. Only a device
			 * that is gone or was created anew (other index) ends it. */
			int err = 0;
			socklen_t el = sizeof(err);
			getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el);
			if (if_nametoindex(dev) != ifindex)
				die(6, "%s: device went away", dev);
			if (err != ENETDOWN && err != 0)
				die(6, "%s: %s", dev, strerror(err));
			if (!(pfd.revents & POLLIN)) {
				usleep(200000);
				r = 0;
			}
		}

		/* read what is queued, but report at least once a second: up to
		 * RX_BATCH datagrams per system call (recvmmsg), the clocks read once
		 * per batch - at 20 Mbit/s about 1900 datagrams a second, one syscall
		 * and one clock_gettime each before */
		for (int burst = 0; r > 0 && burst < 4096 / RX_BATCH; burst++) {
			for (int i = 0; i < RX_BATCH; i++) {
				rx_iov[i] = (struct iovec){ rx_buf[i], sizeof(rx_buf[i]) };
				rx_mm[i].msg_hdr = (struct msghdr){ .msg_name = &rx_from[i], .msg_namelen = sizeof(rx_from[i]),
					.msg_iov = &rx_iov[i], .msg_iovlen = 1, .msg_control = &rx_ctl[i], .msg_controllen = sizeof(rx_ctl[i]) };
				rx_mm[i].msg_len = 0;
			}
			int got = recvmmsg(fd, rx_mm, RX_BATCH, MSG_DONTWAIT | MSG_TRUNC, NULL);
			if (got < 0) {
				if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) break;
				if (errno == ENETDOWN) { usleep(200000); break; }
				die(6, "recv: %s", strerror(errno));
			}
			double tread = mono_now();
			rx_clock(tread, wall_now());
			for (int i = 0; i < got; i++) {
				double stamp = rx_stamp(&rx_mm[i].msg_hdr), tnow = stamp >= 0 ? rx_time(stamp, tread) : tread;
				/* MSG_TRUNC: msg_len is the frame's real length */
				ssize_t n = rx_mm[i].msg_len;
				int outgoing = rx_from[i].sll_pkttype == PACKET_OUTGOING;
				int rev = outgoing != dir_out;
				/* (a copy of a port: nothing is sent there) */
				if (both_ways && outgoing) continue;
				if (rev && !want_members && !want_igmp) continue;
				int caplen = (n > (ssize_t)sizeof(rx_buf[i])) ? (int)sizeof(rx_buf[i]) : (int)n;
				int wire = (int)n;
				/* the kernel removed the VLAN tag: count it in the length */
				if (vid && !untagged && caplen >= 14 && be16(rx_buf[i] + 12) != 0x8100) wire += 4;
				handle_frame(rx_buf[i], caplen, wire, tnow, rev);
				if (both_ways && (want_members || want_igmp)) handle_frame(rx_buf[i], caplen, wire, tnow, 1);
			}
			if (got < RX_BATCH) break;
		}

		nowm = mono_now();
		if (nowm >= next_rep) {
			struct tpacket_stats ps;
			socklen_t pl = sizeof(ps);
			if (getsockopt(fd, SOL_PACKET, PACKET_STATISTICS, &ps, &pl) == 0)
				sock_drops += ps.tp_drops;
			hold_expire(nowm, 0);
			if (cap_ask) { cap_ask = 0; cap_trigger('U', 0, nowm); }
			cap_tick(nowm);
			ans_expire(nowm);
			join_expire(nowm);
			groups_expire(nowm);
			members_expire(nowm);
			update_rates(nowm, 1);
			/* deleted after it was set down (a network restart): the kernel
			 * reports only the "down", which looks like a link drop above.
			 * The socket stayed bound to nothing, the state file fresh: no
			 * stream and no operator's query until the collector restarted */
			if (if_nametoindex(dev) != ifindex)
				die(6, "%s: device went away", dev);
			if (write_state(state, nowm, nowm - t_start, dev, vid) < 0)
				die(7, "cannot write %s: %s", state, strerror(errno));
			rx.delay = 0;
			if (vs_path) vs_write();
			next_rep += 1.0;
			if (next_rep < nowm) next_rep = nowm + 1.0;
			/* the collector is gone (PDEATHSIG covers it, this is a backstop) */
			if (getppid() == 1) break;
		}
	}
	close(fd);
	if (cap.f) cap_finish(mono_now());
	unlink(state);
	if (vs_path) unlink(vs_path);
	return 0;
}

__attribute__((noreturn))
static void usage(void)
{
	fprintf(stderr,
		"usage: isp-tester-tsmon -i DEV [-v VID [-u]] [-d in|out] -o STATE.json [-g GAP_MS] [-D] [-Q] [-M] [-I] [-B FILE] [-P DIR] [-m]\n"
		"       isp-tester-tsmon -r CAPTURE.pcap [-g GAP_MS] [-D] [-Q] [-M]\n"
		"       isp-tester-tsmon -r CAPTURE.pcap -W OUT.pcap [-G]\n"
		"       isp-tester-tsmon -i DEV -S SECS     (or -r CAPTURE.pcap -S 0)\n"
		"       isp-tester-tsmon -i DEV -K FILE [-k]\n"
		"       isp-tester-tsmon -X FILE [-a IP,IP]\n"
		"  -D  also note the DHCP server's replies (lease of the decoders)\n"
		"  -Q  also note the IGMP queries of the operator (time since the last general query)\n"
		"  -M  also note the decoders' own IGMP reports and leaves, per MAC address\n"
		"  -I  with -Q / -M: only IGMP, do not look at the IPTV streams\n"
		"  -u  with -v: VID is the port's PVID, also take its untagged frames\n"
		"  -B  with -v: write the bridge's counters of VLAN VID per device to FILE once a second\n"
		"  -P  keep the headers of the last 10 s, and write them and the next 10 s to DIR when packets are lost (or at SIGUSR1)\n"
		"  -W  write the capture with other addresses and VLAN numbers, -G: and other groups\n"
		"  -m  DEV is a copy of another port (port mirroring): both directions arrive on it\n"
		"  -S  only list the VLANs arriving on DEV for SECS seconds (1-60), print JSON and end\n"
		"  -K  count the frames that still arrive on DEV while it is silent, by VLAN and kind, to FILE\n"
		"  -k  with -K: only link control frames (LLDP, STP)\n"
		"  -X  count answers of other DHCP servers (and use of the addresses -a by others) per port, to FILE\n");
	exit(2);
}

int main(int argc, char **argv)
{
	const char *dev = NULL, *state = NULL, *pcap = NULL, *stray = NULL, *lan = NULL;
	const char *cap_dir = NULL, *mask_out = NULL;
	char *ips = NULL;
	int vid = 0, dir_out = 0, scan_secs = 0, only_ctl = 0, c;

	while ((c = getopt(argc, argv, "i:v:d:o:g:r:S:B:K:X:a:P:W:GkmhDQMIu")) != -1) {
		switch (c) {
		case 'D': want_dhcp = 1; break;
		case 'Q': want_igmp = 1; break;
		case 'M': want_members = 1; break;
		case 'I': want_stream = 0; break;
		case 'u': untagged = 1; break;
		case 'B': vs_path = optarg; break;
		case 'K': stray = optarg; break;
		case 'k': only_ctl = 1; break;
		case 'X': lan = optarg; break;
		case 'a': ips = optarg; break;
		case 'P': cap_dir = optarg; break;
		case 'W': mask_out = optarg; break;
		case 'G': mask_groups = 1; break;
		case 'm': both_ways = 1; break;
		case 'i': dev = optarg; break;
		case 'v': vid = atoi(optarg); if (vid < 1 || vid > 4094) usage(); break;
		case 'd':
			if (!strcmp(optarg, "out")) dir_out = 1;
			else if (!strcmp(optarg, "in")) dir_out = 0;
			else usage();
			break;
		case 'o': state = optarg; break;
		case 'g': gap_ms = (unsigned)atoi(optarg); break;
		case 'r': pcap = optarg; break;
		case 'S':
			scan_mode = 1;
			scan_secs = atoi(optarg);
			if (scan_secs < 0 || scan_secs > 60) usage();
			break;
		default: usage();
		}
	}
	if (!want_stream && !want_igmp && !want_members && !vs_path) usage();
	crc_init();
	if (mask_out) {
		if (!pcap) usage();
		return run_mask(pcap, mask_out);
	}
	/* (no room for it: all else goes on, and the state file has no "cap") */
	if (cap_dir && (strlen(cap_dir) > 1000 || cap_open(cap_dir))) fprintf(stderr, "isp-tester-tsmon: no capture in %s: %s\n", cap_dir, strerror(errno));
	if (pcap) return run_pcap(pcap);
	if (scan_mode) {
		if (!dev || strlen(dev) >= IFNAMSIZ || scan_secs < 1) usage();
		signal(SIGTERM, on_signal);
		signal(SIGINT, on_signal);
		return run_vscan(dev, scan_secs);
	}
	if (stray || lan) {
		if (!lan && (!dev || strlen(dev) >= IFNAMSIZ)) usage();
		prctl(PR_SET_PDEATHSIG, SIGTERM);
		if (getppid() == 1) return 0;
		signal(SIGTERM, on_signal);
		signal(SIGINT, on_signal);
		return lan ? run_lanw(lan, ips) : run_stray(dev, stray, only_ctl);
	}
	if (vs_path && !vid) usage();
	vs_vid = vid;
	if (!untagged) cap.vid = vid;
	signal(SIGUSR1, on_ask);
	prctl(PR_SET_PDEATHSIG, SIGTERM);
	if (getppid() == 1) return 0;
	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);
	signal(SIGPIPE, SIG_IGN);
	/* only the counters: no capture socket at all */
	if (vs_path && !want_stream && !want_igmp && !want_members) return run_vstats(state, dev, vid);
	if (!dev || !state || strlen(dev) >= IFNAMSIZ) usage();
	return run_live(dev, vid, dir_out, state);
}
