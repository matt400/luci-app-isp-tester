/* What a capture cannot show: the kernel's time stamps (rx_time). The helper is
 * taken in whole. Build and run: gcc -o unit tests/tsmon/unit.c && ./unit */
#define main tsmon_main
#include "../../tsmon/src/tsmon.c"
#undef main

static int bad;
static void eq(const char *name, double got, double want)
{
	if (got - want > 0.0005 || want - got > 0.0005) { printf("FAIL %s: %.4f, not %.4f\n", name, got, want); bad++; }
}

/* datagrams that came 10 ms apart, read together half a second later */
static unsigned late_batch(int stamped)
{
	memset(groups, 0, sizeof(groups));
	double wall = 1.7e9, mono = 500;
	uint8_t ts[188 * 7];
	int cc = 0;
	rx_clock(mono, wall);
	gap_ms = 200;
	for (int b = 0; b < 4; b++)
		for (int i = 0; i < 50; i++) {
			double came = mono + b * 0.5 + i * 0.01, read = mono + (b + 1) * 0.5;
			for (int k = 0; k < 7; k++) {
				memset(ts + k * 188, b * 50 + i, 188);
				memcpy(ts + k * 188, (uint8_t []){ 0x47, 0x01, 0x00, (uint8_t)(0x10 | (cc++ & 15)) }, 4);
			}
			rx_clock(read, wall + read - mono);
			ts_datagram(1, ts, sizeof(ts), 0, 0, 1400, stamped ? rx_time(wall + came - mono, read) : read);
		}
	return (unsigned)groups[0].gaps;
}

int main(void)
{
	/* 1 h forward and back: a datagram from before the step and one after it */
	for (int back = 0; back < 2; back++) {
		double w = 1.7e9, by = back ? -3600 : 3600;
		memset(&rx, 0, sizeof(rx)); rx.step_t = -1;
		rx_clock(100, w);
		eq("read at once", rx_time(w - 0.02, 100), 99.98);
		rx_clock(101, w + 1 + by);
		eq("from before the step", rx_time(w + 0.7, 101), 100.7);
		eq("from after it", rx_time(w + 0.99 + by, 101), 100.99);
		rx_clock(110, w + 10 + by);
		eq("later", rx_time(w + 9.9 + by, 110), 109.9);
	}
	/* half a second: the wrong offset would still look possible */
	memset(&rx, 0, sizeof(rx)); rx.step_t = -1;
	rx_clock(100, 1000); rx_clock(100.1, 1000.6);
	eq("a small step forward, before", rx_time(1000.05, 100.1), 100.05);
	eq("... after", rx_time(1000.59, 100.1), 100.09);
	eq("a stamp of nowhere: the time of reading", rx_time(5, 100.1), 100.1);
	memset(&rx, 0, sizeof(rx)); rx.step_t = -1;
	eq("read late, without stamps: pauses that were not there", late_batch(0), 3);
	memset(&rx, 0, sizeof(rx)); rx.step_t = -1;
	eq("... with them: none", late_batch(1), 0);
	eq("... and how late is known", rx.delay, 0.5);
	puts(bad ? "unit: failed" : "unit: all passed");
	return bad != 0;
}
