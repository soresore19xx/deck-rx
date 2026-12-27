/*
 * === Claude origin ===
 * Created/placed by Anthropic Claude Code at: 2026-12-27-160500
 * Slow DC removal for the Airspy HF+'s stream on broadcast FM. Compiled into
 * libairspyhf by rtlusb/airspyhf.patch; tested on its own by Tests/dc_test.c.
 * ====================
 *
 * The HF+ leaves a constant offset in the samples it sends. At the low-IF
 * rates (456 kHz and below) it lands on the tuned frequency itself; at
 * 912 kHz, zero IF, libairspyhf's fine-tune shift moves it 5 kHz up. The
 * library removes it at zero IF only, and only as the first step of its IQ
 * correction: a one-pole high-pass, 14.5 Hz wide at 912 kHz. That is right
 * for a carrier and wrong for a wide FM signal, which sweeps through the
 * notch all the time and comes out with bursts in it.
 *
 * With that correction skipped for broadcast FM (airspyhf.patch) the offset
 * stayed in: a steady carrier 22 dB under a strong station, 5 kHz off its
 * centre at 912 kHz, beating with the programme and heard as crackle.
 * Measured 2026-12-27, HF+ R5.0.1, attenuator at 30 dB: 253 counts of 32767
 * at 912 kHz, 125 at 456 kHz, 67 at 228 kHz, the station 22 dB above each.
 *
 * So the offset is tracked slowly instead and subtracted: the mean of each
 * block, kept as a running mean until that is as slow as DECKRX_DC_TAU_S and
 * as a one-pole of that time constant from there on. An FM signal has next to
 * nothing within a twentieth of a hertz of any one frequency, so what the
 * estimate holds is the offset. On the recordings above the audio then
 * matches the same recording with the line subtracted exactly, to -54 dB or
 * better; the library's own fast high-pass, tried the same way, left it at
 * -33 to -40 dB with new bursts of its own.
 *
 * Not for the narrow modes at the low-IF rates: there the offset sits on the
 * station's own carrier, and anything that removes one removes the other.
 */
#ifndef DECKRX_DC_H
#define DECKRX_DC_H

#include <stdint.h>

#define DECKRX_DC_TAU_S 3.0

typedef struct {
	double re, im;      /* the estimate, in the stream's own units */
	uint32_t blocks;    /* blocks since the last restart; 0 = start over */
	uint32_t rate;      /* the sample rate the estimate belongs to */
} deckrx_dc_t;

/* Start the estimate over with the next block. */
static inline void deckrx_dc_restart(deckrx_dc_t *s)
{
	s->blocks = 0;
}

/* Remove the offset from count complex samples (interleaved re, im) at rate
 * samples a second. A change of rate starts the estimate over: the offset
 * scales with the rate's own gain. Within a block the subtracted value runs
 * in a straight line from the old estimate to the new one, so no step is
 * left at the block's edge. */
static inline void deckrx_dc_cancel(deckrx_dc_t *s, float *iq, int count, uint32_t rate)
{
	double sum_re = 0, sum_im = 0;
	double a, slow, new_re, new_im, cur_re, cur_im, step_re, step_im;
	int i;

	if (count <= 0)
	{
		return;
	}
	if (rate != s->rate)
	{
		s->rate = rate;
		s->blocks = 0;
	}
	for (i = 0; i < count; i++)
	{
		sum_re += iq[2 * i];
		sum_im += iq[2 * i + 1];
	}
	if (s->blocks == 0)
	{
		s->re = 0;
		s->im = 0;
	}
	if (s->blocks < 0x7fffffff)
	{
		s->blocks++;
	}
	slow = rate > 0 ? (double) count / ((double) rate * DECKRX_DC_TAU_S) : 1.0;
	a = 1.0 / (double) s->blocks;
	if (a < slow)
	{
		a = slow;
	}
	if (a > 1.0)
	{
		a = 1.0;
	}
	new_re = s->re + a * (sum_re / count - s->re);
	new_im = s->im + a * (sum_im / count - s->im);
	step_re = (new_re - s->re) / count;
	step_im = (new_im - s->im) / count;
	cur_re = s->re;
	cur_im = s->im;
	for (i = 0; i < count; i++)
	{
		cur_re += step_re;
		cur_im += step_im;
		iq[2 * i] -= (float) cur_re;
		iq[2 * i + 1] -= (float) cur_im;
	}
	s->re = new_re;
	s->im = new_im;
}

#endif /* DECKRX_DC_H */
