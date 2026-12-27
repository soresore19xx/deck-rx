/*
 * === Claude origin ===
 * Created/placed by Anthropic Claude Code at: 2026-12-27-160500
 * Tests rtlusb/deckrx_dc.h, the slow DC removal libairspyhf is patched to run
 * on broadcast FM. Plain C, because the code under test is compiled into a C
 * library; run-tests.sh builds and runs it.
 * ====================
 */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

#include "deckrx_dc.h"

#define BLOCK 4096

static int failures = 0;

static void check(int ok, const char *what, double got, double limit)
{
	printf("  %s %s (%.4g, limit %.4g)\n", ok ? "ok  " : "FAIL", what, got, limit);
	if (!ok)
	{
		failures++;
	}
}

/* A broadcast-like FM signal: a carrier `offset` Hz off the centre, swept by
 * low-passed noise of `dev` Hz rms (never a tone: a tone's sidebands are lines,
 * one of them lands on the offset, and no programme does that), with a 19 kHz
 * pilot on top, plus a constant offset. Runs the canceller over it block by
 * block. Returns the error of the estimate over the last `tail` seconds (its
 * largest distance from the truth) and the mean of what came out over the
 * same stretch, both relative to the offset (to the signal when there is no
 * offset). */
static void run(double rate, double secs, double tail, double amp, double offset,
                double dev, double dc_re, double dc_im,
                double *est_err, double *left)
{
	uint32_t seed = 0x2545f491u;
	double prog = 0;
	/* One pole at 5 kHz; the gain that brings uniform noise through it to
	 * unit rms. */
	const double k = 1.0 - exp(-6.283185307179586 * 5000.0 / rate);
	const double norm = sqrt((2.0 - k) / k) * sqrt(3.0);
	deckrx_dc_t s = {0};
	float *buf = malloc(sizeof(float) * 2 * BLOCK);
	long total = (long) (rate * secs), done = 0, tail_from = (long) (rate * (secs - tail));
	double ph = 0, worst = 0, sum_re = 0, sum_im = 0, dc = hypot(dc_re, dc_im);
	long n_tail = 0;
	const double two_pi = 6.283185307179586;

	while (done + BLOCK <= total)
	{
		int i;
		for (i = 0; i < BLOCK; i++)
		{
			double t = (double) (done + i) / rate;
			double u, f;
			seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5;
			u = (double) seed / 4294967296.0 * 2.0 - 1.0;
			prog += k * (u - prog);
			f = offset + dev * norm * prog + 0.09 * 75000.0 * sin(two_pi * 19000.0 * t);
			ph += two_pi * f / rate;
			if (ph > two_pi) ph -= two_pi;
			if (ph < -two_pi) ph += two_pi;
			buf[2 * i] = (float) (amp * cos(ph) + dc_re);
			buf[2 * i + 1] = (float) (amp * sin(ph) + dc_im);
		}
		deckrx_dc_cancel(&s, buf, BLOCK, (uint32_t) rate);
		if (done >= tail_from)
		{
			double e = hypot(s.re - dc_re, s.im - dc_im);
			if (e > worst) worst = e;
			for (i = 0; i < BLOCK; i++)
			{
				sum_re += buf[2 * i];
				sum_im += buf[2 * i + 1];
			}
			n_tail += BLOCK;
		}
		done += BLOCK;
	}
	free(buf);
	*est_err = dc > 0 ? worst / dc : worst / amp;
	*left = (dc > 0 ? 1.0 / dc : 1.0 / amp) * hypot(sum_re, sum_im) / (double) (n_tail > 0 ? n_tail : 1);
}

int main(void)
{
	double err, left;

	/* The figures are the 2026-12-27 measurement's: the station at 0.1 of
	 * full scale, the offset 22 dB under it. */
	const double amp = 0.1, dc_re = 0.0049, dc_im = -0.0062;

	printf("dc: low IF, the offset on the station's centre\n");
	run(228000, 20, 5, amp, 37, 25000, dc_re, dc_im, &err, &left);
	check(err < 0.10, "estimate within 10% of the offset", err, 0.10);
	check(left < 0.05, "what is left is under 5% of it", left, 0.05);

	printf("dc: zero IF, the station 5 kHz from the offset\n");
	run(912000, 14, 4, amp, -5000 + 37, 25000, dc_re, dc_im, &err, &left);
	check(err < 0.10, "estimate within 10% of the offset", err, 0.10);
	check(left < 0.05, "what is left is under 5% of it", left, 0.05);

	/* Dead air on a station 30 Hz off tune: a carrier that close to the
	 * offset must not be taken for it. */
	printf("dc: a bare carrier 30 Hz from the offset\n");
	run(228000, 20, 5, amp, 30, 0, dc_re, dc_im, &err, &left);
	check(err < 0.20, "estimate within 20% of the offset", err, 0.20);

	/* No offset at all: nothing may be invented. Relative to the signal. */
	printf("dc: no offset\n");
	run(456000, 14, 4, amp, 37, 25000, 0, 0, &err, &left);
	check(err < 0.01, "estimate under 1% of the signal", err, 0.01);

	/* The first block after a restart, and after a change of rate, takes its
	 * own mean: nothing is carried over from an estimate that no longer
	 * applies. */
	printf("dc: restart\n");
	{
		deckrx_dc_t s = {0};
		float buf[2 * 64];
		int i;
		for (i = 0; i < 64; i++) { buf[2 * i] = 0.25f; buf[2 * i + 1] = -0.5f; }
		deckrx_dc_cancel(&s, buf, 64, 228000);
		check(fabs(s.re - 0.25) < 1e-6 && fabs(s.im + 0.5) < 1e-6, "first block takes its mean", s.re, 0.25);
		check(fabs(buf[2 * 63]) < 1e-6 && fabs(buf[2 * 63 + 1]) < 1e-6, "and ends the block at zero", buf[2 * 63], 1e-6);
		for (i = 0; i < 64; i++) { buf[2 * i] = -0.125f; buf[2 * i + 1] = 0.0625f; }
		deckrx_dc_cancel(&s, buf, 64, 456000);
		check(s.blocks == 1 && fabs(s.re + 0.125) < 1e-6, "a new rate starts over", s.re, -0.125);
		for (i = 0; i < 64; i++) { buf[2 * i] = 0.5f; buf[2 * i + 1] = 0.5f; }
		deckrx_dc_restart(&s);
		deckrx_dc_cancel(&s, buf, 64, 456000);
		check(s.blocks == 1 && fabs(s.re - 0.5) < 1e-6, "so does a restart", s.re, 0.5);
	}

	if (failures)
	{
		printf("dc: %d FAILED\n", failures);
		return 1;
	}
	printf("dc: all passed\n");
	return 0;
}
