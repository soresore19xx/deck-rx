import { Biquad, CmaEqualizer, ComplexFirLpf } from './dspFilters.js';

// AM AGC tuning constants (SDR++ port). Equivalents of dsp::demod::AM init
// args: setPoint (target |IQ|), maxGain (cap), maxOutputAmp (look-ahead
// trigger threshold). Output threshold is 10× setPoint to mirror SDR++'s
// (setPoint=1.0, maxOutputAmp=10.0) ratio — anything tighter would fire the
// O(N) look-ahead scan on every modulation peak of a typical broadcast AM
// (peak ≈ setPoint·1.8 at 80 % modulation), spiking CPU and producing
// audible glitches.
const AM_AGC_SET_POINT  = 16000;
const AM_AGC_MAX_GAIN   = 1e6;
const AM_AGC_MAX_OUTPUT = 160000;
// Look-ahead horizon — bounded so even if the threshold is mis-tuned the
// scan never grows beyond a fixed cost. 256 decimated samples ≈ 4.5 ms at
// 57 kHz audio rate, plenty to catch any imminent peak that matters.
const AM_AGC_LOOK_AHEAD_SAMPLES = 256;

// CW AGC. The audio output of processCW is a tone at the BFO pitch whose
// envelope tracks the RF signal amplitude. Without AGC, weak CW signals
// sit barely above the noise floor and the user has to crank Vol >100 %
// to hear them; with AGC, the BFO tone is normalised to a comfortable
// level regardless of signal strength.
//
// SET_POINT is chosen well below int16 saturation so a clipped peak
// (large gain × strong tone) reduces to a faint harmonic, not a click.
// MAX_GAIN bounds how loud quiet bands get — without a ceiling, an empty
// CW channel would amplify the noise floor to full-scale screaming.
// ATTACK is fast (~30 ms) so a new station snaps to level; DECAY is
// slow (~500 ms) so the gain doesn't pump up during the natural key-up
// gaps in CW telegraphy.
const CW_AGC_SET_POINT = 12000;
const CW_AGC_MAX_GAIN  = 5000;

// SSB AGC (2026-10-21; OnAir has one on by default, this receiver had a fixed
// gain). Short-wave SSB fades and stations differ by tens of dB, so a fixed
// gain is either too loud on one or lost under the noise on the next. The
// envelope is the Weaver baseband's magnitude — the RF amplitude in the
// passband — followed fast up (2 ms, so a syllable's first word is not
// blasted) and slowly down (0.5 s, so the gaps between words do not pump up
// the hiss). The set point is CW's; the ceiling is 50 x the fixed SSB_GAIN
// (+34 dB), so an empty channel is lifted no further than that.
const SSB_AGC_SET_POINT = 12000;
const SSB_AGC_ATTACK_S = 0.002;
const SSB_AGC_DECAY_S = 0.5;
const SSB_AGC_MAX_GAIN = 50 * (24000 / 16000);

/**
 * The output scales the service hands the demodulators. Kept here, next to
 * what they scale, so test/audioLevels.test.ts checks the values the app
 * actually uses (the demodulator tests pass scales of their own, which is how
 * c8314d9's AM clipping got past them). None of these follow the RF gain any
 * more (0ee600c): the gain is sensitivity, the volume control is loudness.
 *
 * Each is set so a very strong signal — an IQ amplitude of 16000, 6 dB above
 * what the strong locals measure at (RMS -12 to -14 dBFS, 2026-09-24/25) —
 * does not reach the rail. The first values after 0ee600c did not: AM with its
 * AGC off at 32x (scale 1) clipped a local on the V4, and at 4x still clipped
 * 57% of that test input; SSB at 48000 and CW (AGC off) at 96000 clipped
 * 53-78% of it. A weak station comes out quieter and the volume control lifts
 * it; a clipped one cannot be fixed downstream.
 *
 * AM_AGC_OFF_SCALE: with the carrier AGC off, processAM runs 32 x this (2x).
 * SSB_GAIN: the level SSB had on the HF+ at fmGain 4 of 8.
 * CW_GAIN: used with the CW AGC off only; with it on, the set point decides.
 */
export const AM_AGC_OFF_SCALE = 1 / 16;
export const SSB_GAIN = 24000;
export const CW_GAIN = 24000;

/**
 * FM output gains, at FM_REFERENCE_IQ_RATE. The discriminator returns the
 * phase step per IQ sample, 2*pi*deviation/iqRate, so the same deviation comes
 * out louder the lower the IQ rate runs. With fixed gains the Mac app at
 * iqDecimation 2 (228 kHz on the HF+) played FM 6-8 dB above AM at the same
 * modulation depth (2026-09-30), where the plugin at 456 kHz sits 0-3 dB
 * apart; the makeup (MODE_MAKEUP) was set against the plugin's rate.
 * fmOutputScale() brings every rate back to the reference, so the loudness of
 * FM no longer depends on the decimation or the receiver.
 */
export const WFM_GAIN = 3000;
export const WFM_STEREO_GAIN = 2000;
export const NFM_GAIN = 6000;
/** The HF+ at the plugin's default decimation offset: 912 kHz / 2. */
export const FM_REFERENCE_IQ_RATE = 456_000;
export function fmOutputScale(iqRate: number): number {
  return iqRate > 0 ? iqRate / FM_REFERENCE_IQ_RATE : 1;
}

/** The FM IF cutoff in force for a requested one: wide FM is held at 30 kHz
 *  or more (the 19 kHz pilot stays in the passband), narrow FM is not. */
export function ifCutoff(hz: number, wide: boolean): number { return Math.max(hz, wide ? 30_000 : 1_500); }
/** The FM IF FIR's transition band: 25 % of the cutoff, at least 5 kHz. */
export function ifTransition(fc: number): number { return Math.max(5000, fc * 0.25); }

/** The equaliser's gate (Demodulator `updateEqGate`), judged on
 *  EQ_GATE_SECONDS of signal. What the IF filter removed is a neighbour where
 *  it leans to one side of the channel: shut above -28 dB of lean, open again
 *  below -30 (it reads 1 to 3 dB under the removed share for one station),
 *  and only where the lean is a quarter of that share or more (under 0.18 to
 *  open): one station alone reads 0.7 to 0.8, the unevenest noise seen 0.12.
 *  Whatever its side, more than -12 dB removed shuts it too (open again
 *  below -14): a neighbour at -10 dB on each side reads -10.6 dB, the
 *  noisiest station the equaliser was seen to help -15 dB. */
const EQ_GATE_CLOSE = Math.pow(10, -28 / 10);
const EQ_GATE_OPEN = Math.pow(10, -30 / 10);
const EQ_GATE_ONE_SIDED = 0.25;
const EQ_GATE_ONE_SIDED_OVER = 0.18;
const EQ_GATE_FLOOD = Math.pow(10, -12 / 10);
const EQ_GATE_FLOOD_OVER = Math.pow(10, -14 / 10);
const EQ_GATE_SECONDS = 0.1;

export class Demodulator {
  private prevI = 0;
  private prevQ = 0;
  private amDc = 0;
  // De-emphasis IIR state (WFM)
  private deempY = 0;
  private deempL = 0;
  private deempR = 0;
  private deempAlpha = 1;
  // Audio band filters (apply at output rate, after de-emphasis).
  // Separate L/R instances — sharing one Biquad across stereo channels would
  // mix internal state z1/z2 between channels and destroy separation.
  private lpfL = new Biquad();
  private hpfL = new Biquad();
  private lpfR = new Biquad();
  private hpfR = new Biquad();
  private lpfEnabled = false;
  private hpfEnabled = false;
  // AM-specific bandwidth filter (post-envelope, before user LPF/HPF).
  // 4 cascaded biquads → 8th-order Butterworth at the audio bandwidth limit.
  // A single biquad let 9 kHz heterodyne beats (from 9 kHz-offset neighbours
  // surviving the IF stage at very low level) bleed into the audio, even
  // after the IF LPF cleaned up the I/Q.
  private amLpf: Biquad[] = Array.from({ length: 4 }, () => new Biquad());
  private amLpfEnabled = false;
  // Complex IF filter applied to I/Q BEFORE envelope detection.
  // 8 cascaded biquads → 16th-order Butterworth (~−96 dB/oct stopband).
  // The earlier 8th-order version still let 9 kHz-offset neighbour stations
  // through at ~−48 dB (one octave above 4.5 kHz cutoff), which the AM
  // envelope detector's nonlinearity demodulated as audible cross-talk
  // (e.g. 1305/1323 kHz audible while tuned to defunct 1314 kHz).
  private amIfLpfI: Biquad[] = Array.from({ length: 8 }, () => new Biquad());
  private amIfLpfQ: Biquad[] = Array.from({ length: 8 }, () => new Biquad());
  private amIfRate = 0;
  // WFM complex IF LPF on the IQ stream BEFORE the atan2 discriminator.
  // FIR via Blackman-windowed sinc — linear phase, ~−74 dB stopband
  // attenuation reached just past the cutoff. The earlier 8th-order
  // Butterworth IIR had only a −24 dB/oct skirt, so the 100-kHz-spaced
  // JP-FM adjacent (≈ 1 octave past the BW=110 k cutoff) sat near
  // −24 dB even at the highest cycle setting; the sinc FIR delivers
  // > −60 dB at the same point.
  //
  // SDR++'s BroadcastFM demodulator design also uses FIR (Hamming /
  // Blackman) taps — IIR Butterworth in the IF path was deck-rx's
  // particular shortcut, not industry practice.
  private wfmIfLpf: ComplexFirLpf = new ComplexFirLpf();
  // Multipath equaliser between the IF LPF and the discriminator (WFM only).
  // See CmaEqualizer: echoes are what make stereo much noisier than mono.
  private wfmEq = new CmaEqualizer();
  private wfmEqOn = true;
  // Post-IF-LPF mean power (I²+Q² averaged over the most recent processed
  // buffer). spyService uses this to compute an in-band-only RSSI instead
  // of the raw-IQ-stream power that was inflating the S meter with energy
  // from strong neighbours sitting inside the SpyServer's wider baseband.
  private wfmInBandMeanP = 0;
  private wfmIfRate = 0;
  // Independent IF LPF copy used only by diagnostics so the production
  // filter state isn't disturbed by spectrum measurements.
  private diagIfLpfI: Biquad[] = Array.from({ length: 8 }, () => new Biquad());
  private diagIfLpfQ: Biquad[] = Array.from({ length: 8 }, () => new Biquad());
  // AM Carrier AGC — SDR++ port (dsp::loop::AGC + dsp::demod::AM CARRIER mode).
  // Tracks |IQ| amplitude with asymmetric attack/decay EWMA, applies
  // gain = setPoint/amp to the complex IQ stream BEFORE envelope detection.
  // Look-ahead clipping prevention scans the remainder of the buffer when
  // gain*amp would exceed AM_AGC_MAX_OUTPUT (e.g. AGC tracker far behind a
  // sudden peak), then snaps amp to the upcoming max and recomputes gain.
  private amAgcEnabled = false;
  private amAgcAmp = 0;          // EWMA-tracked input |IQ|; 0 ⇒ first sample triggers look-ahead
  private amAgcAttack = 50 / 57000;  // α per-sample at 57 kHz, default = SDR++ slider 50 (rate Hz)
  private amAgcDecay  = 5  / 57000;  // default = SDR++ slider 5
  // Synchronous AM detection (DSB sync). When enabled, a 2-nd order PLL
  // tracks the AM carrier phase and we de-rotate the IQ stream to recover
  // (1 + m(t))·amp directly on the I axis instead of the noisy
  // |I + jQ| envelope. Eliminates selective-fading distortion (carrier
  // dropout doesn't smear into the audio) and tolerates carrier-frequency
  // offsets — critical for HF/SW listening. Default OFF; envelope detect
  // remains the original path.
  private amSyncEnabled = false;
  private amSyncPhase = 0;       // PLL phase (rad)
  private amSyncFreq  = 0;       // PLL freq offset (rad/sample)
  private amSyncAlpha = 0;       // proportional loop coefficient (set per audioRate)
  private amSyncBeta  = 0;       // integral loop coefficient
  // Smoothed cos(phaseErr) for lock detection. 1 = perfectly locked, 0 = mid
  // acquisition, near-0 = unlocked. Used to gate the audio output during
  // pull-in so the loud carrier-baseband beat doesn't blast the speaker.
  private amSyncCos = 0;
  // Stereo decode filters (run at IQ rate)
  // L+R / L−R audio LPFs — 8th-order Butterworth (4 cascaded biquads) at
  // 15 kHz. Single-biquad 2nd-order wasn't tight enough: at 15 kHz cutoff,
  // a 2nd-order LPF only attenuates the 19 kHz pilot by ~2 dB and the
  // 23-53 kHz (L-R) DSB-SC subcarrier residue by ~5-9 dB. With ffmpeg ↓
  // audiotoolbox the resampler's own 24 kHz LPF cleaned that up; the
  // naudiodon path streams the raw 114 kHz audio to CoreAudio HAL, so
  // any high-frequency residue plays back as audible 19+ kHz whine /
  // subcarrier ghost ("distortion"). 8th-order puts the subcarrier well
  // below audibility, but NOT the pilot: 19 kHz is only 1.27x the cutoff,
  // where an 8th-order Butterworth is down about 16 dB (this comment said
  // −48 dB until 2026-10-21, when the pilot was measured in the output at
  // −20 dB under the programme). The notches below take it out.
  private lprLpf: Biquad[] = Array.from({ length: 4 }, () => new Biquad());
  private lmrLpf: Biquad[] = Array.from({ length: 4 }, () => new Biquad());
  // 19 kHz notches after the 15 kHz LPFs. The L−R one is needed too: the
  // 38 kHz mix puts the pilot back at 19 kHz (and 57 kHz).
  private lprNotch = new Biquad();
  private lmrNotch = new Biquad();
  private pilotBpf = new Biquad();  // 19 kHz pilot bandpass (PLL pre-filter)
  private stereoConfigured = false;
  // PLL state (Costas-style, locks to 19 kHz pilot, generates 38 kHz reference)
  private pllPhase = 0;
  private pllFreqOffset = 0;
  private pllPdI = 0;
  private pllPdQ = 0;
  private pllNominalDelta = 0;
  /** Undoes the discriminator's droop at the 38 kHz subcarrier: the phase
   *  step between two samples is the frequency averaged over a sample, a
   *  sinc(f / fs) response, so L-R comes out smaller than L+R and separation
   *  is capped at 20 log(2 / error) — 45 dB at 456 kHz, 40 dB at 343 kHz.
   *  Measured and explained in native-app (Demods.swift `lmrDroop`). */
  private lmrDroop = 1;
  private pllAlpha = 0;
  private pllBeta = 0;
  private pllPdLpfAlpha = 0;
  // Pilot lock indicator (magnitude of phase-detector DC components)
  private pilotPower = 0;  // PLL lock magnitude (smoothed)
  private pllLocked = false;  // hysteresis state
  private stereoGate = 0;     // smoothed L−R audio gate (0..1, ramped from pllLocked)
  /** Linear power of 19 kHz pilot, smoothed. ~10x larger when stereo broadcast. */
  getPilotPower(): number { return this.pilotPower; }
  /** True iff the FM stereo PLL has hysteretic lock on the 19 kHz pilot.
   *  Used internally to gate L−R into the audio path. Thresholds (lock
   *  >0.0008 / unlock <0.0003) are intentionally LOW so weak / fluctuating
   *  pilots still produce audible stereo when present. NOT suitable for
   *  the STEREO badge — noise floor at 19 kHz alone can sustain pilot
   *  power above 0.0008 on a quiet channel, falsely tripping the lock.
   *  Use `getStereoBadgeLock()` for the dial's badge instead. */
  getPllLocked(): boolean { return this.pllLocked; }
  /** Stricter hysteretic lock (lock >0.005 / unlock <0.002) for the
   *  STEREO badge — well above the typical noise-floor pilot power on
   *  empty channels but below the bottom of the "actually receiving
   *  stereo" range (~0.001-0.05 per architecture.md). 5:2 hysteresis
   *  prevents flap; reset() clears so a freq / mode change starts at
   *  unlocked. */
  getStereoBadgeLock(): boolean { return this.stereoBadgeLocked; }
  private stereoBadgeLocked = false;
  // Diagnostic — RMS of IQ before/after the production IF LPF for one packet.
  private amDiagPreRms = 0;
  private amDiagPostRms = 0;
  // Last packet's post-IF-LPF I/Q (for diagnostic spectrum analysis from outside).
  private amDiagPostI: Float64Array = new Float64Array(0);
  private amDiagPostQ: Float64Array = new Float64Array(0);

  // SSB demod state (Weaver method). One shared Mix oscillator at f_off
  // (audio mid-band, default 1500 Hz) handles both the down-mix and up-mix
  // stages; the LPFs limit the audio bandwidth to ±f_off around the
  // suppressed carrier (so total audio band ≈ 0..3 kHz with the default).
  private ssbPhase = 0;
  private ssbPhaseInc = 0;
  private ssbLpfI: Biquad[] = Array.from({ length: 2 }, () => new Biquad());
  private ssbLpfQ: Biquad[] = Array.from({ length: 2 }, () => new Biquad());
  private ssbConfiguredIqRate = 0;
  private ssbConfiguredAudioRate = 0;
  private ssbConfiguredOffset = 0;
  getAmDiag(): { pre: number; post: number } {
    return { pre: this.amDiagPreRms, post: this.amDiagPostRms };
  }
  /** Single-bin DFT of the production-IF-LPF output captured during the
   *  most recent processAM() call. dBFS relative to int16 full-scale. */
  measurePostIfChannelPowers(iqRate: number, offsetsHz: number[]): number[] {
    const N = this.amDiagPostI.length;
    if (N === 0) return offsetsHz.map(() => -120);
    const out: number[] = [];
    for (const f of offsetsHz) {
      const w = 2 * Math.PI * f / iqRate;
      let accI = 0, accQ = 0;
      for (let n = 0; n < N; n++) {
        const c = Math.cos(w * n);
        const s = Math.sin(w * n);
        accI += this.amDiagPostI[n] * c + this.amDiagPostQ[n] * s;
        accQ += this.amDiagPostQ[n] * c - this.amDiagPostI[n] * s;
      }
      const meanSq = (accI * accI + accQ * accQ) / (N * N);
      const dbfs = meanSq > 1 ? 10 * Math.log10(meanSq / (32767 * 32767)) : -120;
      out.push(dbfs);
    }
    return out;
  }

  /** Lightweight reset for a preset-style freq jump — clears only the
   *  state that would otherwise produce an audible click/thump:
   *
   *   - prevI / prevQ: atan2 of (old-station IQ vs new-station IQ) wraps
   *     the phase by a large random amount → big click on the first
   *     post-tune sample. Zeroing makes the first sample's demod = 0.
   *   - amDc / amAgcAmp / amSyncPhase: AM DC tracker + AGC + sync PLL
   *     are calibrated to the old station's amplitude / carrier, so
   *     they output a level step (heard as a thump) on the new station
   *     until they re-converge. Resetting puts them in fresh-start
   *     state which converges within ~50 ms of the new IQ arriving.
   *
   *  FIR buffers, EWMA de-emph, audio LPF / HPF biquads, lpr / lmr
   *  filter state are LEFT INTACT — these all decay or self-flush
   *  naturally and zeroing them just creates a different transient
   *  (e.g. wiped EWMA = no audio for ~1 ms). Targeted reset = less
   *  click without the audio-chain dropout we removed from VFO
   *  rotate. */
  resetForRetune(): void {
    this.prevI = 0; this.prevQ = 0;
    // Another station has other echoes; start the equaliser from a pass-through.
    this.wfmEq.reset();
    this.restartEqGate();
    this.amDc = 0;
    this.amAgcAmp = 0;
    this.amSyncPhase = 0;
    this.amSyncFreq = 0;
    this.amSyncCos = 0;
  }

  /** Reset ONLY the AM sync lock gate (amSyncCos → 0). Called on
   *  smooth AM retune so the lockGate snaps closed immediately
   *  (mutes audio), then re-opens fast (5 ms attack) once the PLL
   *  re-acquires. Without this the falling time constant on the
   *  lock-loss side is 500 ms, so the PLL's phase-error noise
   *  bled into audio for half a second after each dial click.
   *  PLL phase + freq are NOT reset — they keep tracking from the
   *  previous freq's lock state, re-acquire fast on the new
   *  carrier offset. */
  resetAmSyncGate(): void { this.amSyncCos = 0; }

  /** Input samples to skip before the next one kept, carried across packets.
   *  Each detector kept sample i when i % decimate === 0 within its own
   *  packet and dropped the remainder, so a packet that was not a multiple of
   *  the divisor broke the time base at every packet — rtl_tcp's reads are any
   *  length. Measured in native-app (Demods.swift `pickPhase`): a 1 kHz WFM
   *  tone at 13 dB SINAD instead of 93 with 16384-sample packets at /9. */
  private pickPhase = 0;

  /** How many samples of `n` to keep at `d`, and the index of the first. */
  private takePicks(n: number, d: number): [number, number] {
    const first = this.pickPhase;
    const count = n > first ? Math.floor((n - first - 1) / d) + 1 : 0;
    this.pickPhase = first + count * d - n;
    return [count, first];
  }

  reset(): void {
    this.pickPhase = 0;
    this.prevI = 0; this.prevQ = 0;
    this.amDc = 0;
    this.amAgcAmp = 0;  // 0 ⇒ first sample of new station triggers look-ahead, normalises immediately
    this.amSyncPhase = 0;
    this.amSyncFreq = 0;
    this.amSyncCos = 0;
    this.deempY = this.deempL = this.deempR = 0;
    this.lpfL.reset(); this.hpfL.reset();
    this.lpfR.reset(); this.hpfR.reset();
    for (const b of this.amLpf) b.reset();
    for (const b of this.amIfLpfI) b.reset();
    for (const b of this.amIfLpfQ) b.reset();
    this.wfmIfLpf.reset();
    this.wfmEq.reset();
    this.restartEqGate();
    for (const b of this.lprLpf) b.reset();
    for (const b of this.lmrLpf) b.reset();
    this.lprNotch.reset();
    this.lmrNotch.reset();
    this.pilotBpf.reset();
    this.pilotPower = 0;
    this.pllPhase = 0;
    this.pllFreqOffset = 0;
    this.pllPdI = 0;
    this.pllPdQ = 0;
    this.pllLocked = false;
    this.stereoGate = 0;
    this.stereoBadgeLocked = false;
    this.ssbPhase = 0;
    this.ssbAgcAmp = 0;
    for (const b of this.ssbLpfI) b.reset();
    for (const b of this.ssbLpfQ) b.reset();
    this.cwPhase = 0;
    for (const b of this.cwLpf) b.reset();
    this.cwAgcAmp = 0;
  }

  /** Configure CW AGC. Attack/decay are per-sample IIR factors at audioRate
   *  (typically 114 kHz). Conversion from SDR++-style "rate Hz" is α = rate/fs.
   *  enabled=false disables AGC entirely; the fixed gain in processCW is used
   *  instead. */
  setCwAgc(enabled: boolean, attack?: number, decay?: number): void {
    this.cwAgcEnabled = enabled;
    if (typeof attack === 'number') this.cwAgcAttack = Math.max(0, Math.min(1, attack));
    if (typeof decay  === 'number') this.cwAgcDecay  = Math.max(0, Math.min(1, decay));
    if (!enabled) this.cwAgcAmp = 0;
  }

  /** SSB AGC on/off at this audio rate. Idempotent per (enabled, rate). */
  setSsbAgc(enabled: boolean, audioRate: number): void {
    if (enabled !== this.ssbAgcEnabled) this.ssbAgcAmp = 0;
    this.ssbAgcEnabled = enabled;
    if (audioRate > 0 && audioRate !== this.ssbAgcRate) {
      this.ssbAgcRate = audioRate;
      this.ssbAgcAttack = 1 - Math.exp(-1 / (SSB_AGC_ATTACK_S * audioRate));
      this.ssbAgcDecay = 1 - Math.exp(-1 / (SSB_AGC_DECAY_S * audioRate));
    }
  }

  /** Configure the SSB Weaver oscillator + LPF. Idempotent — re-applies
   *  only when the (iqRate, audioRate, fOffset) triple changes. */
  setupSsb(iqRate: number, audioRate: number, fOffsetHz = 1500): void {
    if (this.ssbConfiguredIqRate === iqRate &&
        this.ssbConfiguredAudioRate === audioRate &&
        this.ssbConfiguredOffset === fOffsetHz) return;
    this.ssbPhaseInc = 2 * Math.PI * fOffsetHz / iqRate;
    // 4th-order Butterworth LPF (2 cascaded biquads). Q values:
    //   Q_k = 1/(2·sin((2k−1)·π/8)),  k=1..2  →  0.5412, 1.3066
    const Q4 = [0.5411961001, 1.3065629649];
    for (let k = 0; k < 2; k++) {
      this.ssbLpfI[k].setLowPass(audioRate, fOffsetHz, Q4[k]);
      this.ssbLpfQ[k].setLowPass(audioRate, fOffsetHz, Q4[k]);
    }
    this.ssbConfiguredIqRate = iqRate;
    this.ssbConfiguredAudioRate = audioRate;
    this.ssbConfiguredOffset = fOffsetHz;
  }

  // CW demod state — direct frequency-shift (NOT the Weaver path SSB takes).
  // CW receives an *unsuppressed* carrier (DC after direct conversion); the
  // BFO oscillator simply rotates the complex IQ by +f_bfo so the carrier
  // appears as an audible f_bfo tone. Weaver-style up/down mix would null
  // the DC out — wrong shape for CW.
  private cwPhase = 0;
  private cwPhaseInc = 0;
  private cwConfiguredIqRate = 0;
  private cwConfiguredBfo = 0;
  // Audio LPF for CW: 4th-order Butterworth (2 cascaded biquads) running
  // at iqRate BEFORE decimation. Doubles as anti-alias for the upcoming
  // decimation (cutoff at audioBwHz gives -113 dB by 57 kHz decimation
  // Nyquist) and as the final audio band limit. Without this the BFO
  // mixer's broadband output aliases HF noise onto the CW tone when
  // a non-anti-aliasing output stage (CoreAudio HAL at 114 kHz via
  // naudiodon) downsamples to the device rate.
  private cwLpf: Biquad[] = Array.from({ length: 2 }, () => new Biquad());
  private cwConfiguredAudioRate = 0;
  private cwConfiguredAudioBw = 0;
  // CW AGC state — see CW_AGC_* constants above. Enabled by default.
  // amp = EWMA tracker of |filt| (peak follower for the BFO tone envelope).
  // Reset via reset() / resetForRetune() so a new station starts from a
  // fresh tracker (otherwise the previous station's amplitude history bias
  // the gain for the first few seconds).
  // SSB AGC (off by default): see SSB_AGC_SET_POINT.
  private ssbAgcEnabled = false;
  private ssbAgcAmp = 0;
  private ssbAgcAttack = 0;
  private ssbAgcDecay = 0;
  private ssbAgcRate = 0;
  private cwAgcEnabled = true;
  private cwAgcAmp = 0;
  private cwAgcAttack = 30 / 114000;  // SDR++-style rate / fs at audioRate 114 kHz
  private cwAgcDecay  = 2  / 114000;

  /** Configure for CW reception. f_bfo (default 700 Hz) is the audible
   *  pitch the unmodulated carrier will be shifted to. Pre-tune the
   *  receiver so the CW signal sits exactly on the suppressed-carrier
   *  reference (= IQ DC); the BFO mix lifts it into the audio band. */
  setupCw(iqRate: number, audioRate: number, bfoHz = 700, audioBwHz = 2400): void {
    if (this.cwConfiguredIqRate !== iqRate || this.cwConfiguredBfo !== bfoHz) {
      this.cwPhaseInc = 2 * Math.PI * bfoHz / iqRate;
      this.cwConfiguredIqRate = iqRate;
      this.cwConfiguredBfo = bfoHz;
    }
    if (this.cwConfiguredAudioRate !== iqRate || this.cwConfiguredAudioBw !== audioBwHz) {
      // 4th-order Butterworth at iqRate, cutoff = audioBwHz. Provides
      // both anti-alias (for the upcoming decimation by audioDecimate)
      // and audio band-limit in a single cascade.
      const Q4 = [0.5411961001, 1.3065629649];
      for (let k = 0; k < 2; k++) {
        this.cwLpf[k].setLowPass(iqRate, audioBwHz, Q4[k]);
      }
      this.cwConfiguredAudioRate = iqRate;
      this.cwConfiguredAudioBw = audioBwHz;
    }
  }

  /** CW demodulator: rotate the complex IQ stream by +f_bfo so the
   *  unmodulated carrier (DC at direct-conversion baseband) becomes an
   *  audible tone at f_bfo. Output = real part of the rotated stream. */
  // CW direct-shift demod produces audio at the BFO tone amplitude, which
  // for typical 国内 amateur signals lands well below AM envelope levels.
  // Same 4x boost (12000 → 48000) as processSSB above for matching
  // output loudness.
  // When AGC is enabled (default), the `gain` parameter is ignored — the
  // AGC normalises the BFO tone envelope to CW_AGC_SET_POINT regardless
  // of signal strength. When AGC is off, `gain` is applied directly
  // (legacy fixed-gain path); the 96000 default matches what the loud-
  // ness-compensated fixed-gain mode was using.
  processCW(iq: Buffer, decimate: number, gain = 96000): Int16Array {
    const inSamples = iq.length >> 2;
    const [outSamples, firstPick] = this.takePicks(inSamples, decimate);
    let nextPick = firstPick;
    const out = new Int16Array(outSamples * 2);
    const agcOn = this.cwAgcEnabled;
    const atk = this.cwAgcAttack;
    const dec = this.cwAgcDecay;
    const invAtk = 1 - atk;
    const invDec = 1 - dec;
    let oi = 0;
    for (let i = 0; i < inSamples; i++) {
      const I = iq.readInt16LE(i * 4);
      const Q = iq.readInt16LE(i * 4 + 2);
      const c = Math.cos(this.cwPhase);
      const s = Math.sin(this.cwPhase);
      // Rotate IQ by +f_bfo: new_I = I·cos − Q·sin, new_Q = I·sin + Q·cos.
      // Audio = real part = new_I.
      const audio = I * c - Q * s;
      this.cwPhase += this.cwPhaseInc;
      if (this.cwPhase > 2 * Math.PI) this.cwPhase -= 2 * Math.PI;
      // LPF cascade at iqRate — runs on EVERY input sample (not just the
      // emitted ones). This both anti-aliases the upcoming decimation and
      // limits the audio band.
      const filt = this.cwLpf[1].step(this.cwLpf[0].step(audio));
      if (i !== nextPick || oi >= outSamples) continue;
      nextPick += decimate;
      let v: number;
      if (agcOn) {
        // Peak-follower on |filt|: rising amplitude tracked with attack α,
        // falling with decay α. Decay deliberately slow so the gain stays
        // up during key-up gaps in CW telegraphy instead of pumping up
        // every dot/dash pause.
        const absFilt = filt < 0 ? -filt : filt;
        if (absFilt > this.cwAgcAmp) {
          this.cwAgcAmp = this.cwAgcAmp * invAtk + absFilt * atk;
        } else {
          this.cwAgcAmp = this.cwAgcAmp * invDec + absFilt * dec;
        }
        const agcGain = Math.min(
          CW_AGC_SET_POINT / Math.max(this.cwAgcAmp, 1e-3),
          CW_AGC_MAX_GAIN,
        );
        v = filt * agcGain;
      } else {
        v = (filt * gain) / 16000;
      }
      const sample = v >= 32767 ? 32767 : v <= -32767 ? -32767 : (v | 0);
      out[oi * 2] = sample;
      out[oi * 2 + 1] = sample;
      oi++;
    }
    return out;
  }

  /**
   * Single-sideband demodulator using the Weaver method.
   *
   *   Stage 1: mix the IQ stream down by f_off (audio mid-band)
   *      I'(t) =  I·cos(ω·t) + Q·sin(ω·t)
   *      Q'(t) = -I·sin(ω·t) + Q·cos(ω·t)
   *   Stage 2: low-pass filter both at f_off → keeps ±f_off → 0..2·f_off
   *            after the up-mix (typical voice band 0..3 kHz with f_off=1.5 k)
   *   Stage 3: mix back up by f_off
   *      USB(t) = I'·cos(ω·t) − Q'·sin(ω·t)
   *
   * LSB shares the USB code path by flipping the sign of the input Q before
   * mixing — equivalent to running Weaver against the conjugate IQ stream,
   * which inverts which sideband survives the LPF stage.
   *
   * Output is stereo-interleaved Int16 (L = R = audio).
   * Caller must invoke setupSsb() once after constructing the demodulator
   * (or whenever iqRate / audioRate / fOffset change).
   */
  // SSB Weaver demod outputs roughly 4x quieter audio than AM envelope
  // detection for the same input IQ level (narrow 2.4 kHz audio band +
  // demod path divides energy across in-phase / quadrature). With the
  // earlier `gain = 12000` default, 国内 ham QSOs at typical signal
  // strength were barely audible even at SDR RF gain 8/8 — bumped to
  // 48000 (4x) so signals come out at ~AM listening level.
  processSSB(iq: Buffer, decimate: number, sideBand: 'USB' | 'LSB', gain = 48000): Int16Array {
    const inSamples = iq.length >> 2;
    const [outSamples, firstPick] = this.takePicks(inSamples, decimate);
    let nextPick = firstPick;
    const out = new Int16Array(outSamples * 2);
    const qSign = sideBand === 'USB' ? 1 : -1;
    let oi = 0;
    for (let i = 0; i < inSamples; i++) {
      const I =          iq.readInt16LE(i * 4);
      const Q = qSign * iq.readInt16LE(i * 4 + 2);
      const c = Math.cos(this.ssbPhase);
      const s = Math.sin(this.ssbPhase);
      const Ip =  I * c + Q * s;   // mix-down I  (rotate IQ by −ω·t)
      const Qp = -I * s + Q * c;   // mix-down Q
      this.ssbPhase += this.ssbPhaseInc;
      if (this.ssbPhase > 2 * Math.PI) this.ssbPhase -= 2 * Math.PI;
      if (i !== nextPick || oi >= outSamples) continue;
      nextPick += decimate;
      // LPF runs at audio rate (post-decimation).
      let lpI = Ip;
      for (const b of this.ssbLpfI) lpI = b.step(lpI);
      let lpQ = Qp;
      for (const b of this.ssbLpfQ) lpQ = b.step(lpQ);
      // Up-mix (USB convention; the Q-sign flip above gives us LSB for free).
      const audio = lpI * c - lpQ * s;
      let v: number;
      if (this.ssbAgcEnabled && this.ssbAgcRate > 0) {
        const m = Math.sqrt(lpI * lpI + lpQ * lpQ);
        this.ssbAgcAmp += (m > this.ssbAgcAmp ? this.ssbAgcAttack : this.ssbAgcDecay) * (m - this.ssbAgcAmp);
        v = audio * Math.min(SSB_AGC_SET_POINT / Math.max(this.ssbAgcAmp, 1e-3), SSB_AGC_MAX_GAIN);
      } else {
        v = (audio * gain) / 16000;
      }
      const sample = v >= 32767 ? 32767 : v <= -32767 ? -32767 : (v | 0);
      out[oi * 2] = sample;
      out[oi * 2 + 1] = sample;
      oi++;
    }
    return out;
  }

  setDeemphasis(audioRate: number, tau: number): void {
    if (tau <= 0) { this.deempAlpha = 1; return; }
    const dt = 1 / audioRate;
    this.deempAlpha = dt / (tau + dt);
  }

  /**
   * AM bandwidth — sets BOTH the post-envelope audio LPF (audioRate) AND the
   * pre-envelope complex IF LPF on I/Q (iqRate). The complex IF filter is the
   * critical one: without it, off-center stations bleed through the envelope
   * detector regardless of tuned frequency.
   */
  setAmBandwidth(audioRate: number, bwHz: number, iqRate?: number): void {
    // Post-envelope audio LPF: 8th-order Butterworth via 4 cascaded biquads.
    // Per-stage Q for true Butterworth: Q_k = 1/(2·sin((2k−1)π/16)), k=1..4.
    // Cut at HALF the figure, for the same reason the IF filter below halves
    // it: bwHz is the width of the RF channel, so the audio carried inside it
    // only reaches half that. Cutting the audio at the full 9 kHz left the
    // 4.5-9 kHz octave — which on a 9 kHz channel raster holds nothing but the
    // neighbours' splatter and noise — riding on the IF filter's skirt alone,
    // about 25 dB down where SDR++ is 85 dB down. Measured on 594 kHz; see
    // docs/solo.md "The AM channel filter". The native app halves it the same
    // way (AMDemod.swift setBandwidth) and adds a linear-phase FIR on top,
    // which is not affordable here — 2433 taps at 114 kHz is 2.8e8 MAC/s.
    const audioCut = bwHz / 2;
    if (audioCut > 0 && audioCut < audioRate * 0.45) {
      const Q4 = [0.5097955791, 0.6013447997, 0.9000000000, 2.5629154497];
      for (let k = 0; k < 4; k++) this.amLpf[k].setLowPass(audioRate, audioCut, Q4[k]);
      this.amLpfEnabled = true;
    } else {
      this.amLpfEnabled = false;
    }
    // IF LPF on I/Q at half bandwidth (complex bandwidth = 2× real BW).
    // 16th-order Butterworth via 8 cascaded biquads. Per-stage Q values for
    // a true Butterworth response: Q_k = 1/(2·sin((2k−1)π/32)), k=1..8.
    if (typeof iqRate === 'number' && iqRate > 0 && bwHz > 0) {
      this.amIfRate = iqRate;
      const cutoff = bwHz / 2;
      const Q8 = [
        0.5024193, 0.5226258, 0.5669004, 0.6471488,
        0.7881546, 1.0606777, 1.7224471, 5.1011487,
      ];
      for (let k = 0; k < 8; k++) {
        this.amIfLpfI[k].setLowPass(iqRate, cutoff, Q8[k]);
        this.amIfLpfQ[k].setLowPass(iqRate, cutoff, Q8[k]);
      }
    }
  }
  /** Carrier AGC for AM. Attack/decay are per-sample IIR factors α (0..1).
   *  Convert from SDR++ rate (1/τ_seconds) at the caller via α = rate / fs. */
  setAmAgc(enabled: boolean, attack?: number, decay?: number): void {
    this.amAgcEnabled = enabled;
    if (typeof attack === 'number') this.amAgcAttack = Math.max(0, Math.min(1, attack));
    if (typeof decay  === 'number') this.amAgcDecay  = Math.max(0, Math.min(1, decay));
    if (!enabled) this.amAgcAmp = 0;
  }

  /** Synchronous AM detection. Configures a 2-nd order PLL with critically
   *  damped 10 Hz natural frequency (slow enough to ignore audio modulation
   *  > 50 Hz, fast enough for SW propagation drift). audioRate is the rate
   *  at which processAM is called per output sample (i.e. the decimated
   *  audio rate). */
  setAmSync(enabled: boolean, audioRate: number): void {
    const wasEnabled = this.amSyncEnabled;
    this.amSyncEnabled = enabled;
    if (audioRate > 0) {
      // 150 Hz natural freq: pulls in ±1 kHz offsets in ~200 ms,
      // matching the VFO retune mute. 150 Hz is still below the
      // 200-Hz lower edge of typical AM voice content (and well
      // above the user's 30 Hz audio HPF), so the loop won't
      // significantly track baseband audio. Previous 80 Hz was
      // chosen for a 400 ms mute compromise; user asked for a
      // shorter mute, so we trade a bit more risk of sub-150 Hz
      // distortion (bass-heavy SW broadcasts, drum-heavy music)
      // for faster lock acquisition on VFO sweep.
      const wn = 2 * Math.PI * 150 / audioRate;  // rad/sample
      const zeta = 0.707;
      this.amSyncAlpha = 2 * zeta * wn;
      this.amSyncBeta  = wn * wn;
    }
    if (!wasEnabled && enabled) {
      this.amSyncPhase = 0;
      this.amSyncFreq = 0;
      this.amSyncCos = 0;
    }
  }

  setAudioFilters(audioRate: number, lpfHz: number, hpfHz: number): void {
    if (lpfHz > 0 && lpfHz < audioRate * 0.45) {
      this.lpfL.setLowPass(audioRate, lpfHz);
      this.lpfR.setLowPass(audioRate, lpfHz);
      this.lpfEnabled = true;
    } else {
      this.lpfEnabled = false;
    }
    if (hpfHz > 0) {
      this.hpfL.setHighPass(audioRate, hpfHz);
      this.hpfR.setHighPass(audioRate, hpfHz);
      this.hpfEnabled = true;
    } else {
      this.hpfEnabled = false;
    }
  }

  /** Configure stereo decode filters and PLL for given IQ rate. */
  setStereo(iqRate: number): void {
    // 8th-order Butterworth Q values, k=1..4 of cascade:
    // Q_k = 1 / (2·sin((2k−1)·π/16)) = 0.5098, 0.6013, 0.9000, 2.5629
    const Q8 = [0.5097955791, 0.6012682811, 0.8999762110, 2.5629154802];
    for (let k = 0; k < 4; k++) {
      this.lprLpf[k].setLowPass(iqRate, 15000, Q8[k]);
      this.lmrLpf[k].setLowPass(iqRate, 15000, Q8[k]);
    }
    // q 4: about 4.8 kHz wide, all of it above the 15 kHz audio band.
    this.lprNotch.setNotch(iqRate, 19000, 4);
    this.lmrNotch.setNotch(iqRate, 19000, 4);
    this.pilotBpf.setBandPass(iqRate, 19000, 30);
    // PLL coefficients: standard 2nd-order PLL with damping = 1/√2,
    // loop bandwidth ~50 Hz (FM stereo industry typical 30-100 Hz).
    this.pllNominalDelta = 2 * Math.PI * 19000 / iqRate;
    const x = Math.PI * 38000 / iqRate;
    this.lmrDroop = x > 0 ? x / Math.sin(x) : 1;
    const bwHz = 50;
    const damp = Math.SQRT1_2;
    const omegaN = 2 * Math.PI * bwHz;
    this.pllAlpha = 2 * damp * omegaN / iqRate;
    this.pllBeta = (omegaN * omegaN) / (iqRate * iqRate);
    // Phase-detector LPF cutoff at 5x loop BW for stable PD output
    this.pllPdLpfAlpha = Math.min(1, 2 * Math.PI * (bwHz * 5) / iqRate);
    // WFM IF LPF cutoff is configured separately via setWfmIfBandwidth so
    // the cutoff can change at runtime when the user picks a different
    // FM bandwidth (Mode preset BW row in FM Options). Default cutoff is
    // installed lazily here only when no bandwidth has been set yet, so
    // upgrade flows from before the BW selector existed get the previous
    // 80 kHz default.
    if (this.wfmIfRate === 0) this.setWfmIfBandwidth(iqRate, 80000);
    this.stereoConfigured = true;
  }

  /** Configure the WFM complex IF LPF (linear-phase windowed-sinc FIR).
   *  Called when the user changes FM bandwidth or when iqRate changes.
   *  Transition bandwidth is 25 % of the cutoff: gives a tight skirt but
   *  bounded tap count (≈ 22·fs/fc taps with Blackman). */
  setWfmIfBandwidth(iqRate: number, cutoffHz: number, wide = true): void {
    // Clamp to a sane range: lower bound keeps the 19 kHz pilot inside the
    // passband (wide FM only: narrow FM is a 12.5 kHz channel); upper bound
    // stays under Nyquist so the FIR doesn't alias the stopband ripple back in.
    const minCut = ifCutoff(0, wide);
    const maxCut = Math.max(minCut + 1, iqRate * 0.45);
    const fc = Math.max(minCut, Math.min(maxCut, cutoffHz));
    const transBw = ifTransition(fc);
    this.wfmIfLpf.setLowPass(iqRate, fc, transBw);
    if (this.wfmIfRate !== iqRate) this.wfmEq.configure(iqRate);
    this.wfmIfRate = iqRate;
  }

  /** The equaliser assumes one constant-modulus signal; a second station
   *  breaks that (a neighbour 200 kHz off, even 20 dB down, took a lone tone
   *  from 93 to about 50 dB SINAD). An echo is the station itself and stays
   *  in its band; a neighbour brings power the IF filter then removes. So the
   *  equaliser waits while the IF removes more than -26 dB of what it is
   *  handed, and resumes below -28 dB (a lone station measured at most -30.2
   *  dB, a -20 dB neighbour -22 dB). Measured in native-app (Demods.swift
   *  `updateEqGate`, 2026-10-25).
   *
   *  The two powers are summed over EQ_GATE_SECONDS of signal before the
   *  gate judges, however short the buffers: the IF filter's output runs its
   *  group delay behind its input, so one buffer's two sums cover different
   *  stretches of signal, and where the envelope ripples (an echo, the very
   *  thing the equaliser is for) they differ by what happened at the
   *  buffer's two ends. On 2048-sample buffers a lone station read anything
   *  up to -21 dB "outside" and the gate went one way or the other 97 times
   *  a second (native-app, 2026-12-27). What the ends leave does not grow
   *  with the stretch. And the gate only says whether the equaliser learns:
   *  the signal goes through it either way (`CmaEqualizer.step`). Stepped
   *  around while shut and reset on shutting, each change moved the signal
   *  three samples in time, and that station crackled. */
  private eqGateOpen = true;
  private eqGateChannel = 0;
  private eqGateInBand = 0;
  private eqGateTilt = 0;
  private eqGateSamples = 0;
  /** The channel side of those sums for the last samples of a buffer, which
   *  the IF filter's output only reaches in the next one (its group delay). */
  private eqGateTailP = 0;
  private eqGateTailTilt = 0;
  private eqGatePrevI = 0;
  private eqGatePrevQ = 0;
  /** The first stretch after a start or a retune is not judged: the filters
   *  are filling and the tuner is settling, and neither is the channel. */
  private eqGateSettling = true;
  /** Nothing is learnt before the channel has been judged once. Left to
   *  learn on a neighbour the equaliser turns part of it down, the share it
   *  leaves for the IF filter drops under the gate's level within 0.1 s, and
   *  the gate never finds out. */
  private eqGateJudged = false;
  /** Noise is not a neighbour. A weak station's noise past the IF filter is
   *  power the filter takes away too, and the share alone shut the gate on
   *  it: on 80.0 MHz it read -15 to -18 dB with no station near, the equaliser
   *  never ran, and with the gate held open the same recordings came out 5 to
   *  6 dB quieter under the pilot (2026-12-27, native-app; a clean station
   *  with noise added to the same share lost 0.2 dB at most). What tells them
   *  apart is the side: noise lies on both sides of the channel alike, a
   *  neighbour on one. The imaginary part of the lag-1 product, summed, is
   *  the power weighted by the sine of its frequency, so the channel's sum
   *  less the IF output's (`tilt`) is that of what the filter removed:
   *  nothing for noise, most of its power for a station on one side. The gate
   *  judges that lean, and the bare share only where it is so large that
   *  nothing is left to equalise - a neighbour on each side cancels in the
   *  first and shows in the second. A real receiver's noise is not quite even
   *  either, so the lean also has to be a fair part of the share: a neighbour
   *  that does not stand out of the noise is let be. The channel's sums are
   *  held back by the filter's group delay, so both cover the same stretch:
   *  the wanted station's own lean swings with its modulation and would not
   *  cancel otherwise. */
  private updateEqGate(inBand: number, channel: number, tilt: number, samples: number): void {
    this.eqGateChannel += channel; this.eqGateInBand += inBand; this.eqGateTilt += tilt; this.eqGateSamples += samples;
    if (!(this.wfmIfRate > 0) || this.eqGateSamples < EQ_GATE_SECONDS * this.wfmIfRate) return;
    const all = this.eqGateChannel, kept = this.eqGateInBand, leanP = Math.abs(this.eqGateTilt);
    this.eqGateChannel = 0; this.eqGateInBand = 0; this.eqGateTilt = 0; this.eqGateSamples = 0;
    if (this.eqGateSettling) { this.eqGateSettling = false; return; }
    if (all <= 0) return;
    const outside = Math.max(0, 1 - kept / all);
    const lean = leanP / all;
    if (this.eqGateOpen) {
      const neighbour = lean > EQ_GATE_CLOSE && lean > outside * EQ_GATE_ONE_SIDED;
      if (neighbour || outside > EQ_GATE_FLOOD) this.eqGateOpen = false;
    } else {
      const neighbour = lean > EQ_GATE_OPEN && lean > outside * EQ_GATE_ONE_SIDED_OVER;
      if (!neighbour && outside < EQ_GATE_FLOOD_OVER) this.eqGateOpen = true;
    }
    this.eqGateJudged = true;
  }
  /** Another station, or a new start: judged on its own, from an open gate. */
  private restartEqGate(): void {
    this.eqGateChannel = 0; this.eqGateInBand = 0; this.eqGateTilt = 0; this.eqGateSamples = 0;
    this.eqGateTailP = 0; this.eqGateTailTilt = 0; this.eqGatePrevI = 0; this.eqGatePrevQ = 0;
    this.eqGateOpen = true; this.eqGateSettling = true; this.eqGateJudged = false;
  }

  /** Multipath equaliser on/off (WFM). On by default. */
  setWfmEqualizer(on: boolean): void {
    if (on && !this.wfmEqOn) this.wfmEq.reset();
    this.wfmEqOn = on;
  }
  isStereoConfigured(): boolean { return this.stereoConfigured; }

  /** Mean (I²+Q²) over the most recent processed buffer measured AFTER the
   *  WFM IF LPF. Used by spyService for an in-band-only RSSI: the raw IQ
   *  power includes energy from strong neighbours sitting inside the
   *  SpyServer baseband (±228 kHz at iqRate=456 kHz) and pegs the S-meter
   *  on supposedly empty channels next to dense broadcast allotments. */
  getWfmInBandMeanP(): number { return this.wfmInBandMeanP; }

  // FM discriminator — for NFM (no de-emphasis, narrower deviation). Mono PCM out.
  processFM(iq: Buffer, decimate: number, gain = 6000): Int16Array {
    const inSamples = iq.length >> 2;
    const [outSamples, firstPick] = this.takePicks(inSamples, decimate);
    let nextPick = firstPick;
    const out = new Int16Array(outSamples * 2);
    let oi = 0;
    let inBandSumP = 0;
    for (let i = 0; i < inSamples; i++) {
      let I = iq.readInt16LE(i * 4);
      let Q = iq.readInt16LE(i * 4 + 2);
      // Complex IF LPF — bandlimit IQ to ±90 kHz before the discriminator
      // so wide-band noise can't click the atan2 output. No-op (passthrough)
      // when the filters haven't been configured yet (iqRate unknown).
      if (this.wfmIfRate > 0) {
        this.wfmIfLpf.step(I, Q);
        I = this.wfmIfLpf.lastI;
        Q = this.wfmIfLpf.lastQ;
      }
      inBandSumP += I * I + Q * Q;
      const denom = I * this.prevI + Q * this.prevQ;
      const numer = Q * this.prevI - I * this.prevQ;
      let r = 0;
      if (Math.abs(denom) + Math.abs(numer) > 1) r = Math.atan2(numer, denom);
      this.prevI = I;
      this.prevQ = Q;
      if (i === nextPick && oi < outSamples) {
        nextPick += decimate;
        let v = r;
        if (this.lpfEnabled) v = this.lpfL.step(v);
        if (this.hpfEnabled) v = this.hpfL.step(v);
        v *= gain;
        const s = v >= 32767 ? 32767 : v <= -32767 ? -32767 : (v | 0);
        out[oi * 2] = s; out[oi * 2 + 1] = s;
        oi++;
      }
    }
    this.wfmInBandMeanP = inSamples > 0 ? inBandSumP / inSamples : 0;
    return out;
  }

  // WFM mono — discriminator + L+R LPF + de-emphasis IIR + audio filters.
  // Stereo-interleaved out (L=R).
  //
  // The lprLpf (15 kHz LPF on the post-discriminator signal) used to be
  // stereo-only. Without it, a strong-signal mono listening tune carries
  // pilot tone (19 kHz) and stereo subcarrier sidebands (23-53 kHz) all
  // the way through the gentle de-emph IIR — audible high-frequency
  // noise, MORE than the stereo path produces. Running lprLpf at IQ rate
  // before decimation cleans the demod signal to the broadcast audio
  // band before further filtering, restoring the expected mono-quieter-
  // than-stereo behaviour.
  processWFM(iq: Buffer, decimate: number, gain = 3000): Int16Array {
    const inSamples = iq.length >> 2;
    const [outSamples, firstPick] = this.takePicks(inSamples, decimate);
    let nextPick = firstPick;
    const out = new Int16Array(outSamples * 2);
    let oi = 0;
    const a = this.deempAlpha;
    const beta = 0.001;
    let inBandSumP = 0;
    let inBandTilt = 0;
    // The gate's sums on the channel side (see `updateEqGate`): the last
    // samples of this buffer go to the next one's.
    let chanSumP = this.eqGateTailP, chanTilt = this.eqGateTailTilt;
    let tailSumP = 0, tailTilt = 0;
    let chanI = this.eqGatePrevI, chanQ = this.eqGatePrevQ;
    const gateSplit = Math.max(0, inSamples - Math.max(0, (this.wfmIfLpf.tapCount - 1) >> 1));
    const eqActive = this.wfmEqOn && this.wfmIfRate > 0;
    const eqLearns = this.eqGateOpen && this.eqGateJudged;   // see `updateEqGate`
    for (let i = 0; i < inSamples; i++) {
      let I = iq.readInt16LE(i * 4);
      let Q = iq.readInt16LE(i * 4 + 2);
      // The multipath equaliser ahead of the IF filter, as OnAir runs it on
      // the channel (see `eqGateOpen`). Behind the IF it "corrected" the IF's
      // trim into L-R: 10.6 dB of separation on a clean signal (native-app,
      // 2026-10-25).
      if (eqActive) {
        this.wfmEq.step(I, Q, eqLearns);
        I = this.wfmEq.lastI;
        Q = this.wfmEq.lastQ;
      }
      if (i < gateSplit) { chanSumP += I * I + Q * Q; chanTilt += Q * chanI - I * chanQ; }
      else { tailSumP += I * I + Q * Q; tailTilt += Q * chanI - I * chanQ; }
      chanI = I; chanQ = Q;
      // Complex IF LPF — bandlimit IQ to ±90 kHz before the discriminator
      // so wide-band noise can't click the atan2 output. No-op (passthrough)
      // when the filters haven't been configured yet (iqRate unknown).
      if (this.wfmIfRate > 0) {
        this.wfmIfLpf.step(I, Q);
        I = this.wfmIfLpf.lastI;
        Q = this.wfmIfLpf.lastQ;
      }
      inBandSumP += I * I + Q * Q;
      const denom = I * this.prevI + Q * this.prevQ;
      const numer = Q * this.prevI - I * this.prevQ;
      inBandTilt += numer;
      let r = 0;
      if (Math.abs(denom) + Math.abs(numer) > 1) r = Math.atan2(numer, denom);
      this.prevI = I;
      this.prevQ = Q;
      // Pilot tracking (always-on while WFM)
      if (this.stereoConfigured) {
        const p = this.pilotBpf.step(r);
        this.pilotPower = (1 - beta) * this.pilotPower + beta * p * p;
      }
      // L+R-band LPF cuts the pilot + stereo subcarrier + above-band noise
      // before decimation. Falls through to the raw discriminator signal
      // when stereo isn't configured (e.g., before startAudio has set
      // iqRate).
      const lpr = this.stereoConfigured
        ? this.lprNotch.step(this.lprLpf[3].step(this.lprLpf[2].step(this.lprLpf[1].step(this.lprLpf[0].step(r)))))
        : r;
      if (i === nextPick && oi < outSamples) {
        nextPick += decimate;
        this.deempY = a * lpr + (1 - a) * this.deempY;
        let v = this.deempY;
        if (this.lpfEnabled) v = this.lpfL.step(v);
        if (this.hpfEnabled) v = this.hpfL.step(v);
        v *= gain;
        const s = v >= 32767 ? 32767 : v <= -32767 ? -32767 : (v | 0);
        out[oi * 2] = s; out[oi * 2 + 1] = s;
        oi++;
      }
    }
    this.wfmInBandMeanP = inSamples > 0 ? inBandSumP / inSamples : 0;
    this.eqGateTailP = tailSumP; this.eqGateTailTilt = tailTilt; this.eqGatePrevI = chanI; this.eqGatePrevQ = chanQ;
    this.updateEqGate(inBandSumP, chanSumP, chanTilt - inBandTilt, inSamples);
    return out;
  }

  // WFM stereo — pilot-tone stereo decoding at IQ rate, then decimate.
  // Pipeline: FM-demod → [L+R LPF] [pilot → PLL → 38kHz ref → L-R mix → LPF]
  // → de-emph → matrix (lpr ± lmr) → output L,R interleaved.
  processWFMStereo(iq: Buffer, decimate: number, gain = 2000): Int16Array {
    if (!this.stereoConfigured) return this.processWFM(iq, decimate, gain);
    const inSamples = iq.length >> 2;
    const [outSamples, firstPick] = this.takePicks(inSamples, decimate);
    let nextPick = firstPick;
    const out = new Int16Array(outSamples * 2);
    let oi = 0;
    const a = this.deempAlpha;
    let inBandSumP = 0;
    let inBandTilt = 0;
    // The gate's sums on the channel side (see `updateEqGate`): the last
    // samples of this buffer go to the next one's.
    let chanSumP = this.eqGateTailP, chanTilt = this.eqGateTailTilt;
    let tailSumP = 0, tailTilt = 0;
    let chanI = this.eqGatePrevI, chanQ = this.eqGatePrevQ;
    const gateSplit = Math.max(0, inSamples - Math.max(0, (this.wfmIfLpf.tapCount - 1) >> 1));
    const eqActive = this.wfmEqOn && this.wfmIfRate > 0;
    const eqLearns = this.eqGateOpen && this.eqGateJudged;   // see `updateEqGate`
    for (let i = 0; i < inSamples; i++) {
      let I = iq.readInt16LE(i * 4);
      let Q = iq.readInt16LE(i * 4 + 2);
      // The multipath equaliser ahead of the IF filter, as OnAir runs it on
      // the channel (see `eqGateOpen`). Behind the IF it "corrected" the IF's
      // trim into L-R: 10.6 dB of separation on a clean signal (native-app,
      // 2026-10-25).
      if (eqActive) {
        this.wfmEq.step(I, Q, eqLearns);
        I = this.wfmEq.lastI;
        Q = this.wfmEq.lastQ;
      }
      if (i < gateSplit) { chanSumP += I * I + Q * Q; chanTilt += Q * chanI - I * chanQ; }
      else { tailSumP += I * I + Q * Q; tailTilt += Q * chanI - I * chanQ; }
      chanI = I; chanQ = Q;
      // Complex IF LPF — bandlimit IQ to ±90 kHz before the discriminator
      // so wide-band noise can't click the atan2 output. No-op (passthrough)
      // when the filters haven't been configured yet (iqRate unknown).
      if (this.wfmIfRate > 0) {
        this.wfmIfLpf.step(I, Q);
        I = this.wfmIfLpf.lastI;
        Q = this.wfmIfLpf.lastQ;
      }
      inBandSumP += I * I + Q * Q;
      const denom = I * this.prevI + Q * this.prevQ;
      const numer = Q * this.prevI - I * this.prevQ;
      inBandTilt += numer;
      let demod = 0;
      if (Math.abs(denom) + Math.abs(numer) > 1) demod = Math.atan2(numer, denom);
      this.prevI = I;
      this.prevQ = Q;

      // L+R baseband from FM-demodulated signal
      const lpr = this.lprNotch.step(this.lprLpf[3].step(this.lprLpf[2].step(this.lprLpf[1].step(this.lprLpf[0].step(demod)))));
      // Pilot extraction (narrow BPF for clean 19 kHz tone)
      const pilot = this.pilotBpf.step(demod);
      // ── PLL ── lock VCO phase to pilot ──────────────────────────────
      const cosV = Math.cos(this.pllPhase);
      const sinV = Math.sin(this.pllPhase);
      // Phase detector: mix pilot with quadrature VCO, LPF to DC components
      const ie = pilot * cosV;
      const qe = pilot * sinV;
      this.pllPdI += this.pllPdLpfAlpha * (ie - this.pllPdI);
      this.pllPdQ += this.pllPdLpfAlpha * (qe - this.pllPdQ);
      // Phase error (signed). For pilot = A·cos(ωt+φ), pdI ≈ A/2·cos(φ), pdQ ≈ -A/2·sin(φ)
      const phaseErr = -Math.atan2(this.pllPdQ, this.pllPdI);
      // PI loop filter (clamp integrator: ±0.05 rad/sample ≈ ±1.8 kHz freq offset
      // at 228 kHz IQ rate — far more than any FM stereo pilot drift, prevents
      // unbounded windup if a non-pilot signal is mistakenly tracked).
      this.pllFreqOffset += this.pllBeta * phaseErr;
      if (this.pllFreqOffset >  0.05) this.pllFreqOffset =  0.05;
      else if (this.pllFreqOffset < -0.05) this.pllFreqOffset = -0.05;
      const freqAdj = this.pllAlpha * phaseErr + this.pllFreqOffset;
      // Advance VCO phase, wrap to (-π, π]
      this.pllPhase += this.pllNominalDelta + freqAdj;
      while (this.pllPhase >  Math.PI) this.pllPhase -= 2 * Math.PI;
      while (this.pllPhase < -Math.PI) this.pllPhase += 2 * Math.PI;
      // Lock indicator (smoothed) — needs to discriminate "locked to a real
      // pilot" from "PLL latched onto a noise burst" since the PLL tries
      // to lock onto the strongest in-band signal regardless of what it is.
      //
      // For a real pilot at lock: pdI ≈ A/2, pdQ ≈ 0 (clean phase).
      // For PLL latched to noise: BOTH pdI and pdQ have similar magnitude
      // (random phase, no preferred direction). Magnitude `sqrt(pdI²+pdQ²)`
      // is positive in both cases (Rayleigh-biased on noise), and signed
      // pdI alone gets a noise-floor positive bias too because the PLL
      // tracks correlated phase even on noise.
      //
      // Phase-coherence test: `pdI − |pdQ|`. Real lock → A/2 − 0 = A/2.
      // Noise lock → both random with similar variance → averages to ~0
      // (or negative). This cleanly separates "phase coherent on a real
      // 19 kHz tone" from "PLL is just stalking RF noise."
      //
      // Threshold hysteresis below works unchanged: real-pilot pdI−|pdQ|
      // is the same magnitude as before, but noise-floor reading drops
      // toward 0 instead of positive bias.
      const lockMetric = this.pllPdI - Math.abs(this.pllPdQ);
      this.pilotPower = 0.999 * this.pilotPower + 0.001 * lockMetric;
      // 38 kHz reference: phase-locked, unit amplitude.
      //
      // Two things have to be right here, and the second one was wrong from the
      // day the PLL was written (2026-05-03) until 2026-09-12.
      //
      // 1. Take the phase the pilot was MEASURED against (cosV / sinV), not
      //    `this.pllPhase` — the loop above has already advanced that by one
      //    sample, and one sample is a real angle: 15 deg at 19 kHz on a
      //    456 kHz stream, doubled to 30 deg at 38 kHz. A flat gain error in
      //    one arm of the channel matrix is all the separation there is.
      // 2. Double the phase with SINE, not cosine. The broadcast standard
      //    (Zenith-GE, ITU-R BS.450 / 47 CFR 73.322) puts the pilot and the
      //    suppressed subcarrier in the composite as sin(psi) and sin(2·psi):
      //    both cross zero going positive at the same instant. Our PLL locks
      //    cosV onto the pilot, so at lock cosV = sin(psi), i.e.
      //    phase = psi − 90 deg. The reference we need is
      //    sin(2·psi) = sin(2·phase + 180 deg) = −sin(2·phase)
      //               = −2·sinV·cosV.
      //    `cos(2·phase)` — what this line used to compute — is exactly in
      //    quadrature with that, so the coherent L−R recovered was ZERO and
      //    every broadcast came out mono. It survived so long because the
      //    synthetic test signal was generated with cos for BOTH the pilot and
      //    the subcarrier: self-consistent, and therefore blind to the error.
      //    Measured on a standard-compliant signal: cos form 0.0 dB of
      //    separation (mono), this form 48 dB. The sign is not cosmetic —
      //    +2·sinV·cosV separates just as well but delivers L and R swapped.
      const ref38 = -2 * sinV * cosV;
      // Recover L−R baseband: mix demod with 38 kHz reference (×2 to compensate for
      // the cos·cos averaging factor of 1/2), then LPF
      const lmrIn = demod * ref38 * 2 * this.lmrDroop;
      const lmr = this.lmrNotch.step(this.lmrLpf[3].step(this.lmrLpf[2].step(this.lmrLpf[1].step(this.lmrLpf[0].step(lmrIn)))));

      if (i === nextPick && oi < outSamples) {
        nextPick += decimate;
        // Hysteresis: typical stereo broadcasts give pilotPower ~0.001-0.05
        // depending on signal strength (we observed 0.0007 on weak signals).
        if (this.pllLocked) {
          if (this.pilotPower < 0.0003) this.pllLocked = false;
        } else {
          if (this.pilotPower > 0.0008) this.pllLocked = true;
        }
        // Separate hysteretic state with stricter thresholds for the
        // dial's STEREO badge — the L−R audio gate above wants to capture
        // weak stereo (low thresholds), but the badge should only show
        // when we're confidently above noise-floor pilot power on a quiet
        // channel.
        if (this.stereoBadgeLocked) {
          if (this.pilotPower < 0.002) this.stereoBadgeLocked = false;
        } else {
          if (this.pilotPower > 0.005) this.stereoBadgeLocked = true;
        }
        // Pass L-R through unconditionally — match SDR++ behaviour. Earlier
        // we gated lmr → 0 when pilotPower was below threshold so an empty
        // channel produced clean mono, but a Vector Audio Scope comparison
        // at 70 MHz (pure noise) showed the cost: deck-rx's correlation
        // pinned at +1.00 (L = R = mono noise, Lissajous collapsed to a
        // line) while SDR++ showed a proper uncorrelated cloud because
        // its L-R subcarrier demod ran unconditionally and contributed
        // an independent noise stream (the IF energy near 38 kHz) to the
        // R channel. Removing the gate restores SDR++-equivalent stereo
        // image on noise; on real broadcasts the gate was always fully
        // open above pilotPower 0.005 anyway, so no change there.
        const lmrUsed = lmr;
        this.deempL = a * lpr + (1 - a) * this.deempL;
        this.deempR = a * lmrUsed + (1 - a) * this.deempR;
        let L = this.deempL + this.deempR;
        let R = this.deempL - this.deempR;
        if (this.lpfEnabled) { L = this.lpfL.step(L); R = this.lpfR.step(R); }
        if (this.hpfEnabled) { L = this.hpfL.step(L); R = this.hpfR.step(R); }
        L *= gain; R *= gain;
        out[oi * 2]     = L >= 32767 ? 32767 : L <= -32767 ? -32767 : (L | 0);
        out[oi * 2 + 1] = R >= 32767 ? 32767 : R <= -32767 ? -32767 : (R | 0);
        oi++;
      }
    }
    this.wfmInBandMeanP = inSamples > 0 ? inBandSumP / inSamples : 0;
    this.eqGateTailP = tailSumP; this.eqGateTailTilt = tailTilt; this.eqGatePrevI = chanI; this.eqGatePrevQ = chanQ;
    this.updateEqGate(inBandSumP, chanSumP, chanTilt - inBandTilt, inSamples);
    return out;
  }

  /**
   * Diagnostic: same single-bin DFT as measureChannelPowers, but applied
   * AFTER pushing the IQ stream through an independent copy of the IF LPF
   * (configured to the supplied bandwidth). Compare bin-by-bin against the
   * raw measurement to verify the IF LPF is delivering its theoretical
   * −96 dB/oct rolloff in practice.
   */
  measureFilteredChannelPowers(iq: Buffer, iqRate: number, bwHz: number, offsetsHz: number[]): number[] {
    const N = iq.length >> 2;
    if (N === 0 || iqRate <= 0 || bwHz <= 0) return offsetsHz.map(() => -120);
    // Configure + reset the diagnostic filter chain (16th-order Butterworth)
    const cutoff = bwHz / 2;
    const Q = [
      0.5024193, 0.5226258, 0.5669004, 0.6471488,
      0.7881546, 1.0606777, 1.7224471, 5.1011487,
    ];
    for (let k = 0; k < 8; k++) {
      this.diagIfLpfI[k].setLowPass(iqRate, cutoff, Q[k]);
      this.diagIfLpfQ[k].setLowPass(iqRate, cutoff, Q[k]);
      this.diagIfLpfI[k].reset();
      this.diagIfLpfQ[k].reset();
    }
    // Filter the whole buffer into temp arrays (Float64 to keep precision
    // since high-Q biquad outputs span a wide dynamic range).
    const Ifilt = new Float64Array(N);
    const Qfilt = new Float64Array(N);
    for (let n = 0; n < N; n++) {
      let I = iq.readInt16LE(n * 4);
      let Q2 = iq.readInt16LE(n * 4 + 2);
      for (let k = 0; k < 8; k++) {
        I  = this.diagIfLpfI[k].step(I);
        Q2 = this.diagIfLpfQ[k].step(Q2);
      }
      Ifilt[n] = I;
      Qfilt[n] = Q2;
    }
    // Skip the first chunk of samples to let the high-Q stages settle.
    const skip = Math.min(N - 1, Math.round(iqRate * 0.005)); // 5 ms warmup
    const useN = N - skip;
    const out: number[] = [];
    for (const f of offsetsHz) {
      const w = 2 * Math.PI * f / iqRate;
      let accI = 0, accQ = 0;
      for (let n = skip; n < N; n++) {
        const c = Math.cos(w * n);
        const s = Math.sin(w * n);
        accI += Ifilt[n] * c + Qfilt[n] * s;
        accQ += Qfilt[n] * c - Ifilt[n] * s;
      }
      const meanSq = (accI * accI + accQ * accQ) / (useN * useN);
      // Same int16 full-scale reference as measureChannelPowers (so the
      // two outputs can be subtracted directly to read filter attenuation).
      const dbfs = meanSq > 1 ? 10 * Math.log10(meanSq / (32767 * 32767)) : -120;
      out.push(dbfs);
    }
    return out;
  }

  /**
   * Diagnostic: power at each requested baseband-frequency offset, computed
   * from the raw IQ stream by single-bin DFT (Goertzel-style). Returns dBFS
   * (relative to int16 full-scale carrier). Useful to spot which neighbour
   * station is bleeding into the AM demodulator.
   */
  measureChannelPowers(iq: Buffer, iqRate: number, offsetsHz: number[]): number[] {
    const N = iq.length >> 2;
    if (N === 0 || iqRate <= 0) return offsetsHz.map(() => -120);
    const out: number[] = [];
    for (const f of offsetsHz) {
      const w = 2 * Math.PI * f / iqRate;
      let accI = 0, accQ = 0;
      // (I + jQ) · exp(−jωt)  =  (I + jQ)(cos ωt − j sin ωt)
      //                      =  (I·cos + Q·sin) + j(Q·cos − I·sin)
      for (let n = 0; n < N; n++) {
        const I = iq.readInt16LE(n * 4);
        const Q = iq.readInt16LE(n * 4 + 2);
        const c = Math.cos(w * n);
        const s = Math.sin(w * n);
        accI += I * c + Q * s;
        accQ += Q * c - I * s;
      }
      // Mean-square magnitude, normalised to int16 full-scale carrier (32767²).
      const meanSq = (accI * accI + accQ * accQ) / (N * N);
      const dbfs = meanSq > 1 ? 10 * Math.log10(meanSq / (32767 * 32767)) : -120;
      out.push(dbfs);
    }
    return out;
  }

  // AM envelope detector. Pipeline (with AGC ON):
  //   IQ → 16-th order IF LPF → CARRIER AGC (gain to normalise |IQ|) →
  //   envelope detect → DC blocker → AM LPF → user LPF/HPF → Int16
  // The AGC runs BEFORE envelope detection (matching SDR++ CARRIER mode);
  // operating on the complex amplitude makes weak/strong stations come out
  // at the same loudness AND avoids the audio-domain clipping that the
  // previous post-envelope AGC suffered from (initial overshoot when
  // amAgcGain started at 1.0 → first big sample produced gain ≈ 10000).
  // gainScale (0..1) lets the AGC OFF path act as a proper volume control
  // off the user's amGain ratio. With AGC ON this parameter is ignored
  // (the AGC normalises to setPoint regardless of input amplitude).
  processAM(iq: Buffer, decimate: number, gainScale = 1): Int16Array {
    const inSamples = iq.length >> 2;
    const [outSamples, firstPick] = this.takePicks(inSamples, decimate);
    let nextPick = firstPick;
    const out = new Int16Array(outSamples * 2);
    const alphaDc = 0.001;
    // AGC OFF path uses a fixed gain after envelope detection, scaled by
    // the user's RF-gain ratio so the gain dial functions as a volume
    // control (Airspy HF+ has on-chip AGC that smooths over LNA changes,
    // so without this scaling the dial would have ~no audible effect).
    // ×32 at full gain lands AM at roughly WFM loudness for a single
    // Volume setting. Strong stations may clip on peaks — that's the
    // intentional trade-off for "no AGC".
    const gs = gainScale < 0 ? 0 : gainScale > 1 ? 1 : gainScale;
    const fixedGain = this.amAgcEnabled ? 1 : 32 * gs;
    const ifFilter = this.amIfRate > 0;
    if (this.amDiagPostI.length !== inSamples) {
      this.amDiagPostI = new Float64Array(inSamples);
      this.amDiagPostQ = new Float64Array(inSamples);
    }

    // Pass 1: IF LPF and population of amDiagPostI/Q. This must run in full
    // before pass 2 because the AGC look-ahead in pass 2 reads forward into
    // amDiagPostI/Q to pre-empt clipping when the tracker is far behind.
    let preSumSq = 0, postSumSq = 0;
    for (let i = 0; i < inSamples; i++) {
      const Iraw = iq.readInt16LE(i * 4);
      const Qraw = iq.readInt16LE(i * 4 + 2);
      let I = Iraw, Q = Qraw;
      preSumSq += Iraw * Iraw + Qraw * Qraw;
      if (ifFilter) {
        for (let k = 0; k < 8; k++) {
          I = this.amIfLpfI[k].step(I);
          Q = this.amIfLpfQ[k].step(Q);
        }
      }
      this.amDiagPostI[i] = I;
      this.amDiagPostQ[i] = Q;
      postSumSq += I * I + Q * Q;
    }
    this.amDiagPreRms  = Math.sqrt(preSumSq  / Math.max(1, inSamples));
    this.amDiagPostRms = Math.sqrt(postSumSq / Math.max(1, inSamples));

    // Pass 2: AGC + envelope detect at the decimated audio rate.
    const atk = this.amAgcAttack;
    const dec = this.amAgcDecay;
    const invAtk = 1 - atk;
    const invDec = 1 - dec;
    let oi = 0;
    for (let i = nextPick; i < inSamples && oi < outSamples; i += decimate) {
      let I = this.amDiagPostI[i];
      let Q = this.amDiagPostQ[i];

      if (this.amAgcEnabled) {
        const carrierAmp = Math.sqrt(I * I + Q * Q);
        if (carrierAmp !== 0) {
          this.amAgcAmp = (carrierAmp > this.amAgcAmp)
            ? this.amAgcAmp * invAtk + carrierAmp * atk
            : this.amAgcAmp * invDec + carrierAmp * dec;
        }
        let agcGain = Math.min(
          AM_AGC_SET_POINT / Math.max(this.amAgcAmp, 1e-3),
          AM_AGC_MAX_GAIN,
        );
        // Look-ahead clipping prevention. When the tracker is behind reality
        // (initial state, sudden amplitude jump), gain·carrierAmp can exceed
        // the safe output ceiling. Scan a bounded window of upcoming samples
        // to find the next peak, snap amAgcAmp to it, and recompute gain.
        if (carrierAmp * agcGain > AM_AGC_MAX_OUTPUT) {
          let maxAmp = carrierAmp;
          const limit = Math.min(
            inSamples,
            i + AM_AGC_LOOK_AHEAD_SAMPLES * decimate,
          );
          for (let j = i + decimate; j < limit; j += decimate) {
            const Ij = this.amDiagPostI[j];
            const Qj = this.amDiagPostQ[j];
            const a = Math.sqrt(Ij * Ij + Qj * Qj);
            if (a > maxAmp) maxAmp = a;
          }
          this.amAgcAmp = maxAmp;
          agcGain = Math.min(
            AM_AGC_SET_POINT / Math.max(maxAmp, 1e-3),
            AM_AGC_MAX_GAIN,
          );
        }
        I *= agcGain;
        Q *= agcGain;
      }

      let v: number;
      if (this.amSyncEnabled) {
        // PLL-driven sync detection: rotate IQ by -syncPhase to bring carrier
        // to true 0 Hz, then take I (= (1 + m(t))·carrierAmp). amDc still
        // tracks the carrier DC offset for subtraction.
        const c = Math.cos(this.amSyncPhase);
        const s = Math.sin(this.amSyncPhase);
        const dI = I * c + Q * s;
        const dQ = -I * s + Q * c;
        const phaseErr = Math.atan2(dQ, dI);
        this.amSyncFreq  += this.amSyncBeta * phaseErr;
        this.amSyncPhase += this.amSyncFreq + this.amSyncAlpha * phaseErr;
        if (this.amSyncPhase > Math.PI) this.amSyncPhase -= 2 * Math.PI;
        else if (this.amSyncPhase < -Math.PI) this.amSyncPhase += 2 * Math.PI;
        // Lock indicator: smoothed cos(phaseErr) with asymmetric attack/
        // release. Rising (locking) follows fast (~5 ms TC) so the gate
        // opens promptly once PLL acquires. Falling (unlocking) follows
        // slowly (~500 ms TC) so a momentary phase wobble during SW
        // selective fading doesn't drop the gate — audio keeps playing
        // through brief fades and only mutes if the unlock persists.
        const mag = Math.sqrt(dI * dI + dQ * dQ);
        const cosErr = mag > 1e-3 ? dI / mag : 0;
        const lockAlpha = cosErr > this.amSyncCos ? 0.0035 : 3.51e-5;
        this.amSyncCos = (1 - lockAlpha) * this.amSyncCos + lockAlpha * cosErr;
        const lockGate = Math.max(0, Math.min(1, (this.amSyncCos - 0.3) / 0.5));
        this.amDc = this.amDc * (1 - alphaDc) + dI * alphaDc;
        v = (dI - this.amDc) * fixedGain * lockGate;
      } else {
        const mag = Math.sqrt(I * I + Q * Q);
        this.amDc = this.amDc * (1 - alphaDc) + mag * alphaDc;
        v = (mag - this.amDc) * fixedGain;
      }

      if (this.amLpfEnabled) {
        v = this.amLpf[0].step(v);
        v = this.amLpf[1].step(v);
        v = this.amLpf[2].step(v);
        v = this.amLpf[3].step(v);
      }
      if (this.lpfEnabled) v = this.lpfL.step(v);
      if (this.hpfEnabled) v = this.hpfL.step(v);

      const s = v >= 32767 ? 32767 : v <= -32767 ? -32767 : (v | 0);
      out[oi * 2] = s; out[oi * 2 + 1] = s;
      oi++;
    }
    return out;
  }
}
