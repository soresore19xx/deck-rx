import AVFoundation
import Foundation

// Test runner for the standalone receiver.
//
// Deliberately not XCTest: the app is built with a bare `swiftc` invocation and
// nothing else, and a test target that needs a different toolchain than the
// thing it tests is a second build to keep working.
//
// What belongs here is behaviour that is cheap to get wrong and silent when it
// is. The mode-index mapping is the case in point — SDR++ assigns those numbers,
// every preset carries one, and getting them wrong demodulates FM as narrow FM
// with no error anywhere. It cost a round of deploying to two machines and
// listening. One assertion would have caught it before the first build.

var failures = 0
var checks = 0

func check(_ name: String, _ cond: @autoclosure () -> Bool, _ detail: @autoclosure () -> String = "") {
    checks += 1
    if cond() {
        print("  ok   \(name)")
    } else {
        failures += 1
        let d = detail()
        print("  FAIL \(name)\(d.isEmpty ? "" : "  — \(d)")")
    }
}

func near(_ a: Double, _ b: Double, _ tol: Double) -> Bool { abs(a - b) <= tol }

func section(_ s: String) { print("\n== \(s) ==") }

// MARK: synthetic signals

/// Interleaved int16 LE IQ. `mpx` is evaluated per sample and frequency-
/// modulates the carrier; `amAmp` amplitude-modulates it instead when given.
func makeIQ(rate: Double, count: Int,
            carrierOffsetHz: Double = 0,
            deviationHz: Double = 0,
            amplitude: Double = 0.4,
            noise: Double = 0.002,
            mpx: ((Double) -> Double)? = nil,
            am: ((Double) -> Double)? = nil) -> Data {
    var d = Data(capacity: count * 4)
    var seed: UInt64 = 0x5150
    func rnd() -> Double {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Double(Int64(bitPattern: seed >> 11)) / Double(1 << 53) - 0.5
    }
    var phase = 0.0
    for i in 0..<count {
        let t = Double(i) / rate
        var I: Double, Q: Double
        if let am {
            let a = amplitude * (1 + 0.6 * am(t))
            let ph = 2 * Double.pi * carrierOffsetHz * t
            I = a * cos(ph); Q = a * sin(ph)
        } else {
            let m = mpx?(t) ?? 0
            phase += 2 * Double.pi * (carrierOffsetHz + deviationHz * m) / rate
            I = amplitude * cos(phase); Q = amplitude * sin(phase)
        }
        I += noise * rnd(); Q += noise * rnd()
        func s(_ v: Double) -> Int16 { Int16(max(-32768, min(32767, (v * 32767).rounded()))) }
        withUnsafeBytes(of: s(I).littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: s(Q).littleEndian) { d.append(contentsOf: $0) }
    }
    return d
}

func rms(_ a: [Float]) -> Double {
    a.isEmpty ? 0 : (a.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(a.count)).squareRoot()
}

// MARK: mode indices

// The numbering is SDR++'s and travels inside every preset. Named here so a
// test reads as intent rather than as a magic number.
let NFM = 0, WFM = 1, AM = 2, DSB = 3, USB = 4, CW = 5, LSB = 6, RAW = 7

section("the readout groups in threes, read as kHz")
// The digits are dotted in threes and the unit label says kHz, so the last
// group is the fraction of a kilohertz: 000.954.000 is 954.000 kHz. Labelling
// the same digits Hz made that group read as a fraction of the wrong unit.
// The decades below are in Hz regardless — the unit is a label, and the tuning
// arithmetic underneath it never changes.
do {
    let (t, w) = FreqView.render(954_000)
    check("954 kHz groups as 000.954.000", t == "000.954.000", t)
    check("the unit label is kHz", FreqView.unit == "kHz", FreqView.unit)
    check("one weight per character", w.count == t.count, "\(w.count) vs \(t.count)")
    check("separators carry no decade", w[3] == 0 && w[7] == 0, "\(w[3]), \(w[7])")
    check("first digit is the 100 MHz decade", w[0] == 100_000_000, "\(w[0])")
    check("last digit is the 1 Hz decade", w.last == 1, "\(w.last ?? -1)")
    check("1134 kHz groups as 001.134.000", FreqView.render(1_134_000).0 == "001.134.000",
          FreqView.render(1_134_000).0)
    check("the top of the range still fits", FreqView.render(999_999_999).0 == "999.999.999",
          FreqView.render(999_999_999).0)
    check("zero reads as all zeros", FreqView.render(0).0 == "000.000.000", FreqView.render(0).0)
}

// The leading zeros are dropped from the layout, not dimmed, so the frequency
// starts at the readout's left edge under the station name.
do {
    check("954 kHz starts at the 100 kHz digit",
          FreqView.significantStart("000.954.000") == 4, "\(FreqView.significantStart("000.954.000"))")
    check("9740 kHz keeps one more digit",
          FreqView.significantStart("009.740.000") == 2, "\(FreqView.significantStart("009.740.000"))")
    check("100 MHz drops nothing",
          FreqView.significantStart("100.000.000") == 0, "\(FreqView.significantStart("100.000.000"))")
    check("a separator alone is never the start",
          FreqView.significantStart("000.000.001") == 10, "\(FreqView.significantStart("000.000.001"))")
    check("all zeros keep the last digit",
          FreqView.significantStart("000.000.000") == 10, "\(FreqView.significantStart("000.000.000"))")
    check("the placeholder survives", FreqView.significantStart("—") == 0,
          "\(FreqView.significantStart("—"))")
}

section("the preset list groups by band")
// Coarse on purpose: metre-band grouping fragments a real store into almost as
// many headings as entries, because half of what is worth listening to on HF
// sits between the broadcast bands.
check("medium wave", Receiver.bandName(ofHz: 594_000) == "MW")
check("the top of the JP MW band", Receiver.bandName(ofHz: 1_602_000) == "MW")
check("160 m is already short wave", Receiver.bandName(ofHz: 1_800_000) == "SW")
check("49 m", Receiver.bandName(ofHz: 6_055_000) == "SW")
check("between the bands is still short wave", Receiver.bandName(ofHz: 9_975_000) == "SW")
check("the top of HF", Receiver.bandName(ofHz: 29_999_999) == "SW")
check("30 MHz is FM's group", Receiver.bandName(ofHz: 30_000_000) == "FM")
check("FM broadcast", Receiver.bandName(ofHz: 80_000_000) == "FM")
check("above the FM band", Receiver.bandName(ofHz: 145_000_000) == "VHF")

section("mode indices agree with SDR++ and the plugin")
check("MODE_NAMES order", MODE_NAMES == ["NFM", "WFM", "AM", "DSB", "USB", "CW", "LSB", "RAW"],
      "got \(MODE_NAMES)")
check("modeName(1) is WFM", modeName(WFM) == "WFM")

section("per-mode makeup is keyed by the same indices")
// Values from src/audioLeveling.ts MODE_MAKEUP. WFM louder than NFM is the
// tell: swapping the two indices swaps these and nothing else complains.
check("NFM makeup 5", AudioLeveling.modeMakeup[NFM] == 5, "\(AudioLeveling.modeMakeup[NFM] ?? -1)")
check("WFM makeup 10", AudioLeveling.modeMakeup[WFM] == 10, "\(AudioLeveling.modeMakeup[WFM] ?? -1)")
check("AM makeup 1.5", AudioLeveling.modeMakeup[AM] == 1.5)
check("CW below unity", (AudioLeveling.modeMakeup[CW] ?? 9) < 1)
check("LSB and USB match", AudioLeveling.modeMakeup[LSB] == AudioLeveling.modeMakeup[USB])

section("bandwidth follows the FM family")
var cfg = RadioConfig()
cfg.fmBandwidthHz = 150_000
cfg.amBandwidthHz = 9_000
// NFM and DSB have a width of their own since 2026-10-25: on the broadcast one
// a station 25 kHz off came straight through.
check("NFM uses the narrow FM bandwidth", cfg.bandwidth(for: NFM) == cfg.nfmBandwidthHz && cfg.nfmBandwidthHz == 12_500)
check("WFM uses FM bandwidth", cfg.bandwidth(for: WFM) == 150_000)
check("DSB uses the narrow FM bandwidth", cfg.bandwidth(for: DSB) == cfg.nfmBandwidthHz)
check("AM uses AM bandwidth", cfg.bandwidth(for: AM) == 9_000)
check("SSB and CW use the SSB bandwidth", [USB, LSB, CW].allSatisfy { cfg.bandwidth(for: $0) == cfg.ssbBandwidthHz }
      && cfg.ssbBandwidthHz == 2_400)

section("IF noise reduction is FM-only, with the right bin count")
// SDR++ restricts FMIF to the FM demodulators; 32 bins for broadcast, 16 for
// narrow. Feeding a signal through and seeing whether it changes is the only
// way to observe `active` from outside.
let nrRate = 456_000.0
let nrIQ = makeIQ(rate: nrRate, count: 4096, carrierOffsetHz: -30_000,
                  deviationHz: 5_000, mpx: { sin(2 * .pi * 1000 * $0) })
for (m, name, shouldFilter) in [(NFM, "NFM", true), (WFM, "WFM", true),
                                (AM, "AM", false), (USB, "USB", false), (CW, "CW", false)] {
    let nr = IqNr()
    nr.setMode(m)
    let out = nr.process(nrIQ)
    let changed = out != nrIQ
    check("NR \(shouldFilter ? "runs" : "bypasses") for \(name)", changed == shouldFilter)
}
// Bin count is the other half of setMode and active/bypass cannot see it.
// 32 bins for broadcast against 16 for narrow is a different filter, so the
// same input must come out different — swapping the two indices is otherwise
// silent.
let nrW = IqNr(); nrW.setMode(WFM)
let nrN = IqNr(); nrN.setMode(NFM)
check("WFM and NFM use different bin counts", nrW.process(nrIQ) != nrN.process(nrIQ))
// "Different" passes just as happily when the two are swapped, which is the
// bug. Pin the actual sizes: SDR++'s broadcast preset is 32 taps and its voice
// preset 15, rounded to 16 for a power-of-two transform.
check("WFM selects 32 bins", nrW.bins == 32, "\(nrW.bins)")
check("NFM selects 16 bins", nrN.bins == 16, "\(nrN.bins)")

section("demod routing sends each mode to the right detector")
// A signal that is unambiguously wideband FM: 50 kHz deviation. Narrow FM will
// produce something, but wide FM produces far more of it. Routing WFM into the
// narrow path — the bug this catches — leaves the output an order of magnitude
// down, so the check is a level ratio rather than an exact match.
let rate = 456_000.0
let wideIQ = makeIQ(rate: rate, count: 45_600, deviationHz: 75_000,
                    mpx: { sin(2 * .pi * 440 * $0) })
// The plugin's own config: audioDecimate 4 over a 456 kHz IQ rate = 114 kHz.
let audioDec = 4
let audioRate = rate / Double(audioDec)

/// Filter settings must match whatever the caller's config yields, or a
/// comparison against LocalRadio measures the settings rather than the routing.
/// The detector is fed what LocalRadio feeds it: the channel ChannelPlan cuts
/// out of the IQ, at the plan's rates.
func demodOutput(mode: Int, iq wide: Data,
                 ifCutoff: Double = 75_000, tau: Double = 75e-6) -> [Float] {
    let c = RadioConfig()
    let p = ChannelPlan.make(iqRate: rate, mode: mode == DSB ? NFM : mode, fmBandwidthHz: ifCutoff * 2,
                             amBandwidthHz: c.amBandwidthHz, ssbBandwidthHz: c.ssbBandwidthHz)
    let ch = Channelizer()
    ch.configure(inRate: rate, plan: p)
    let body = ch.process(wide)
    let dec = p.audioDecimation
    let aRate = p.audioRate
    let r = p.channelRate
    let d = Demods()
    d.setWfmAudioBand(iqRate: r)
    d.setWfmIfBandwidth(iqRate: r, cutoffHz: ifCutoff, wide: mode == WFM)
    d.setDeemphasis(audioRate: aRate, tau: tau)
    d.setupSSB(iqRate: r, audioRate: aRate)
    d.setupCW(iqRate: r)
    let fm = OutputScale.fm(iqRate: r)
    let iq = body
    switch mode {
    case NFM: return d.processFM(int16IQ: iq, decimate: dec, gain: OutputScale.nfm * fm)
    case WFM: return d.processWFM(int16IQ: iq, decimate: dec, gain: OutputScale.wfm * fm)
    // At the gains LocalRadio passes, so the comparison is about routing and
    // not about which default a caller happened to use.
    case USB: return d.processSSB(int16IQ: iq, decimate: dec, upperSideband: true, gain: OutputScale.ssb)
    case LSB: return d.processSSB(int16IQ: iq, decimate: dec, upperSideband: false, gain: OutputScale.ssb)
    case CW:  return d.processCW(int16IQ: iq, decimate: dec, gain: OutputScale.cw)
    default:  return []
    }
}
let wfmOut = demodOutput(mode: WFM, iq: wideIQ)
let nfmOut = demodOutput(mode: NFM, iq: wideIQ)
check("WFM produces audio", rms(wfmOut) > 0.001, "rms \(rms(wfmOut))")
check("NFM produces audio", rms(nfmOut) > 0.001, "rms \(rms(nfmOut))")
check("WFM and NFM are not the same path",
      abs(rms(wfmOut) - rms(nfmOut)) / max(rms(wfmOut), rms(nfmOut)) > 0.2,
      "wfm \(rms(wfmOut)) nfm \(rms(nfmOut))")

section("LocalRadio routes each mode index to the right demodulator")
// The routing that was wrong. Comparing LocalRadio's output against the
// demodulator called directly is what pins index to detector — the level
// checks above prove the detectors work, not that the right one is picked.
var lrCfg = RadioConfig()
lrCfg.audioDecimate = 4
// Mono is a station's own (StationMono): WFM here is the tuned station kept in
// mono, played on both channels, so the comparison takes the left one.
func monoLeft(_ lr: LocalRadio, _ out: [Float]) -> [Float] {
    guard lr.mode == WFM else { return out }
    return stride(from: 0, to: out.count, by: 2).map { out[$0] }
}
for (m, name) in [(NFM, "NFM"), (WFM, "WFM"), (USB, "USB"), (LSB, "LSB"), (CW, "CW")] {
    // A fresh receiver per mode: filter state carries across a mode change in
    // real use too, but a test that depends on the order it ran in is a test
    // that will lie eventually.
    let lr = LocalRadio()
    lr.config = lrCfg
    lr.mode = m
    StationMono.shared.set(freqHz: Double(lr.frequency), mono: true)
    let viaRadio = monoLeft(lr, lr.demodulateForTesting(wideIQ, iqRate: UInt32(rate)))
    StationMono.shared.set(freqHz: Double(lr.frequency), mono: false)
    let direct = demodOutput(mode: m, iq: wideIQ,
                             ifCutoff: lrCfg.bandwidth(for: m) / 2, tau: lrCfg.deemphasisTau)
    let n = min(viaRadio.count, direct.count)
    let same = n > 0 && zip(viaRadio.prefix(n), direct.prefix(n)).allSatisfy { abs($0 - $1) < 1e-6 }
    check("mode \(m) routes to \(name)", same,
          "radio rms \(rms(viaRadio)) vs \(name) rms \(rms(direct))")
}
// DSB and RAW have no detector of their own. DSB falls to narrow FM, as in the
// plugin (it fell to WFM here until 2026-09-30); RAW, SDR++'s "no
// demodulation", plays silence rather than a stand-in detector.
do {
    let lr = LocalRadio()
    lr.config = lrCfg
    lr.mode = DSB
    let viaRadio = lr.demodulateForTesting(wideIQ, iqRate: UInt32(rate))
    let direct = demodOutput(mode: NFM, iq: wideIQ,
                             ifCutoff: lrCfg.nfmBandwidthHz / 2, tau: lrCfg.deemphasisTau)
    let n = min(viaRadio.count, direct.count)
    check("mode \(DSB) (DSB) routes to NFM",
          n > 0 && zip(viaRadio.prefix(n), direct.prefix(n)).allSatisfy { abs($0 - $1) < 1e-6 },
          "radio rms \(rms(viaRadio)) vs NFM rms \(rms(direct))")

    let raw = LocalRadio()
    raw.config = lrCfg
    raw.mode = RAW
    let rawOut = raw.demodulateForTesting(wideIQ, iqRate: UInt32(rate))
    check("mode \(RAW) (RAW) plays silence, one sample per decimated IQ sample",
          rawOut.count == (wideIQ.count / 4) / raw.plan.decimation / raw.audioDecimate
            && rawOut.allSatisfy { $0 == 0 },
          "count \(rawOut.count) rms \(rms(rawOut))")
}

section("FM audio comes back at the frequency it went in at")
// The bug this catches: FM ran at the AM audio rate (9.5 kHz) while its
// anti-alias filter sat at 15 kHz, so everything above 4.75 kHz folded back
// down. A 6 kHz tone — where a sibilant keeps its energy — came out at
// 3.5 kHz, and speech sounded like it had a lisp.
//
// Goertzel rather than an FFT: two frequencies are all this asks about.
func tonePower(_ x: [Float], rate: Double, hz: Double) -> Double {
    guard rate > 0, !x.isEmpty else { return 0 }
    let k = 2 * cos(2 * Double.pi * hz / rate)
    var s1 = 0.0, s2 = 0.0
    for v in x {
        let s0 = Double(v) + k * s1 - s2
        s2 = s1; s1 = s0
    }
    return abs(s1 * s1 + s2 * s2 - k * s1 * s2)
}

let toneHz = 6_000.0
let toneIQ = makeIQ(rate: rate, count: 91_200, deviationHz: 20_000, noise: 0,
                    mpx: { sin(2 * .pi * toneHz * $0) })
var toneCfg = RadioConfig()
toneCfg.audioDecimate = 4
let toneRadio = LocalRadio()
toneRadio.config = toneCfg
toneRadio.mode = WFM
// The head carries the IF filter and the de-emphasis settling into the answer.
// Kept short enough that the old, lower rate still leaves samples to measure —
// a regression has to fail on the tone being in the wrong place, not on an
// empty array.
StationMono.shared.set(freqHz: Double(toneRadio.frequency), mono: true)
let toneOut = Array(monoLeft(toneRadio, toneRadio.demodulateForTesting(toneIQ, iqRate: UInt32(rate))).dropFirst(800))
StationMono.shared.set(freqHz: Double(toneRadio.frequency), mono: false)
let toneRate = toneRadio.audioRate
check("the audio rate leaves Nyquist above the 15 kHz anti-alias filter",
      toneRate / 2 > 15_000, "audio rate \(toneRate)")
// The stored divisor (4 here) no longer decides it: the channel plan does.
let tonePlan = ChannelPlan.make(iqRate: rate, mode: WFM, fmBandwidthHz: toneCfg.fmBandwidthHz,
                                amBandwidthHz: toneCfg.amBandwidthHz, ssbBandwidthHz: toneCfg.ssbBandwidthHz)
check("the decimation is the channel plan's, with no extra factor",
      toneRadio.audioDecimate == tonePlan.audioDecimation && toneRate == tonePlan.audioRate,
      "\(toneRadio.audioDecimate) vs \(tonePlan.audioDecimation)")
let atTone = tonePower(toneOut, rate: toneRate, hz: toneHz)
let atMirror = tonePower(toneOut, rate: toneRate, hz: 3_500)
check("a 6 kHz tone is at 6 kHz, not folded to 3.5 kHz", atTone > atMirror * 10,
      "6 kHz \(atTone) vs 3.5 kHz \(atMirror)")

section("AM detects an amplitude-modulated carrier")
let amIQ = makeIQ(rate: rate, count: 45_600, carrierOffsetHz: 2_000,
                  amplitude: 0.3, am: { sin(2 * .pi * 1000 * $0) })
let amDemod = AMDemod()
amDemod.setBandwidth(audioRate: audioRate, bandwidthHz: 9_000, iqRate: rate)
let amOut = amDemod.process(int16IQ: amIQ, decimate: audioDec, gainScale: 0.5)
check("AM produces audio", rms(amOut) > 0.01, "rms \(rms(amOut))")

section("output scales in use keep a strong signal off the rail")
// The same cases as test/audioLevels.test.ts, at the values LocalRadio hands
// over (OutputScale), not values the test picks — that gap is how c8314d9's AM
// clipping got past the suite. Amplitude 16000 is 6 dB above the strong locals.
do {
    let aRate = rate / Double(audioDec)
    func peakAndRail(_ x: [Float]) -> (Double, Double) {
        let s = x[(x.count / 2)...]
        let peak = s.map { abs(Double($0)) }.max() ?? 0
        let rail = Double(s.filter { abs($0) >= 0.98 }.count) / Double(max(1, s.count)) * 100
        return (peak, rail)
    }
    for amp in [8000.0, 16000.0] {
        let a = amp / 32767
        let am = AMDemod()
        am.setBandwidth(audioRate: aRate, bandwidthHz: 9_000, iqRate: rate)
        am.agcEnabled = false
        // makeIQ modulates at 0.6 x the closure; this asks for 80%.
        let amIn = makeIQ(rate: rate, count: 68_400, amplitude: a, am: { 0.8 / 0.6 * sin(2 * .pi * 1000 * $0) })
        let (ap, ar) = peakAndRail(am.process(int16IQ: amIn, decimate: audioDec, gainScale: OutputScale.amAgcOff))
        check("AM, carrier AGC off, amplitude \(Int(amp)): off the rail and audible",
              ar == 0 && ap > 0.05, "peak \(ap) rail \(ar)%")

        let d = Demods()
        d.setupSSB(iqRate: rate, audioRate: aRate, offsetHz: 1200)
        let ssbIn = makeIQ(rate: rate, count: 68_400, carrierOffsetHz: 1000, amplitude: a)
        let (sp, sr) = peakAndRail(d.processSSB(int16IQ: ssbIn, decimate: audioDec, upperSideband: true,
                                               gain: OutputScale.ssb))
        check("USB, amplitude \(Int(amp)): off the rail and audible",
              sr == 0 && sp > 0.05, "peak \(sp) rail \(sr)%")

        let c = Demods()
        c.setupCW(iqRate: rate, bfoHz: 700)
        c.cwAgcEnabled = false
        let cwIn = makeIQ(rate: rate, count: 68_400, carrierOffsetHz: 700, amplitude: a)
        let (cp, cr) = peakAndRail(c.processCW(int16IQ: cwIn, decimate: audioDec, gain: OutputScale.cw))
        check("CW, AGC off, amplitude \(Int(amp)): off the rail and audible",
              cr == 0 && cp > 0.05, "peak \(cp) rail \(cr)%")
    }
}

section("FM loudness does not depend on the IQ rate")
// The same cases as the block of that name in test/audioLevels.test.ts. The
// detectors return the phase step per IQ sample; at iqDecimation 2 on the HF+
// (228 kHz) this app played FM 6-8 dB above AM at the same depth (2026-09-30).
do {
    let depth = 0.5
    let amp = 8000.0 / 32767
    func db(_ x: [Float], _ makeup: Double) -> Double {
        20 * log10(max(1e-12, rms(Array(x[(x.count / 2)...])) * makeup))
    }
    func wfm(_ r: Double, stereo: Bool) -> Double {
        let dec = Int((r / 57_000).rounded())
        let d = Demods()
        d.setWfmAudioBand(iqRate: r)
        d.setWfmIfBandwidth(iqRate: r, cutoffHz: 80_000)
        d.setDeemphasis(audioRate: r / Double(dec), tau: 50e-6)
        let iq = makeIQ(rate: r, count: Int(r * 0.6), deviationHz: 75_000 * depth, amplitude: amp,
                        noise: 0, mpx: { sin(2 * .pi * 1000 * $0) })
        let s = OutputScale.fm(iqRate: r)
        return db(stereo ? d.processWFMStereo(int16IQ: iq, decimate: dec, gain: OutputScale.wfmStereo * s)
                         : d.processWFM(int16IQ: iq, decimate: dec, gain: OutputScale.wfm * s),
                  AudioLeveling.modeMakeup[WFM]!)
    }
    func nfm(_ r: Double) -> Double {
        let dec = Int((r / 57_000).rounded())
        let iq = makeIQ(rate: r, count: Int(r * 0.6), deviationHz: 2_500, amplitude: amp,
                        noise: 0, mpx: { sin(2 * .pi * 1000 * $0) })
        return db(Demods().processFM(int16IQ: iq, decimate: dec, gain: OutputScale.nfm * OutputScale.fm(iqRate: r)),
                  AudioLeveling.modeMakeup[NFM]!)
    }
    let a = AMDemod()
    a.setBandwidth(audioRate: audioRate, bandwidthHz: 9_000, iqRate: rate)
    a.agcEnabled = true
    // makeIQ modulates at 0.6 x the closure.
    let amIn = makeIQ(rate: rate, count: 68_400, amplitude: amp, noise: 0,
                      am: { depth / 0.6 * sin(2 * .pi * 1000 * $0) })
    let amDb = db(a.process(int16IQ: amIn, decimate: audioDec, gainScale: OutputScale.amAgcOff),
                  AudioLeveling.modeMakeup[AM]!)
    let refMono = wfm(456_000, stereo: false), refStereo = wfm(456_000, stereo: true), refNfm = nfm(456_000)
    for r in [228_000.0, 456_000, 600_000, 912_000] {
        let mono = wfm(r, stereo: false), st = wfm(r, stereo: true), n = nfm(r)
        check("WFM mono, stereo and NFM at \(Int(r / 1000)) kHz come out as at 456 kHz",
              abs(mono - refMono) < 0.5 && abs(st - refStereo) < 0.5 && abs(n - refNfm) < 0.5,
              "mono \(mono - refMono) stereo \(st - refStereo) nfm \(n - refNfm) dB")
        check("WFM at \(Int(r / 1000)) kHz within 5 dB of AM (carrier AGC on) at the same depth",
              abs(mono - amDb) < 5 && abs(st - amDb) < 5,
              "mono \(mono) stereo \(st) AM \(amDb) dB")
    }
}

section("FM stereo locks on a real pilot")
// 19 kHz pilot plus an L-R subcarrier at 38 kHz, which is what a stereo
// broadcast is. This is the test the live check could not settle: on air the
// station might simply be mono.
let L = { (t: Double) in sin(2 * .pi * 440 * t) }
let R = { (t: Double) in sin(2 * .pi * 880 * t) }
let stereoIQ = makeIQ(rate: rate, count: 456_000, deviationHz: 75_000, mpx: { t in
    let lpr = (L(t) + R(t)) / 2, lmr = (L(t) - R(t)) / 2
    return lpr + 0.08 * sin(2 * .pi * 19_000 * t) + lmr * sin(2 * .pi * 38_000 * t)
})
let st = Demods()
st.setWfmAudioBand(iqRate: rate)
st.setWfmIfBandwidth(iqRate: rate, cutoffHz: 80_000)
st.setDeemphasis(audioRate: audioRate, tau: 50e-6)
let stOut = st.processWFMStereo(int16IQ: stereoIQ, decimate: audioDec)
check("stereo output is interleaved", stOut.count % 2 == 0 && !stOut.isEmpty)
check("pilot locks", st.stereoLocked, "pilot never reached the badge threshold")
// L and R carry different tones, so a true stereo decode has them differ.
var l = [Float](), r = [Float]()
for i in stride(from: 0, to: stOut.count - 1, by: 2) { l.append(stOut[i]); r.append(stOut[i + 1]) }
let diff = zip(l, r).map { abs($0 - $1) }.reduce(0, +) / Float(max(1, l.count))
check("L and R differ", diff > 1e-4, "mean |L-R| = \(diff)")

// How MUCH they differ, which "they differ" does not ask. A tone in one
// channel only: whatever appears in the other is crosstalk, and the ratio is
// the separation figure a receiver is judged on. This is the check that would
// have caught the 38 kHz reference being built from the phase the PLL had
// already advanced: the decode still looked stereo by every test above while
// L-R arrived scaled by cos 30 degrees, which is 23 dB — technically stereo,
// and not what anyone would call a stereo image. Flat across audio frequency,
// which is the signature of a matrix gain error rather than a filter.
func toneAmplitude(_ x: [Float], hz: Double, rate: Double) -> Double {
    var re = 0.0, im = 0.0
    for (i, v) in x.enumerated() {
        let t = 2 * .pi * hz * Double(i) / rate
        re += Double(v) * cos(t); im += Double(v) * sin(t)
    }
    let n = Double(max(1, x.count))
    return ((re * re + im * im) / (n * n)).squareRoot()
}
for toneHz in [100.0, 1000.0, 5000.0] {
    let sepIQ = makeIQ(rate: rate, count: 456_000, deviationHz: 75_000, mpx: { t in
        // Left only: L-R and L+R carry the same tone at the same level, so a
        // reference that is off in phase or gain lands audibly in the right.
        let lpr = sin(2 * .pi * toneHz * t) / 2, lmr = lpr
        return lpr + 0.08 * sin(2 * .pi * 19_000 * t) + lmr * sin(2 * .pi * 38_000 * t)
    })
    let sd = Demods()
    sd.setWfmAudioBand(iqRate: rate)
    // 200 kHz channel. At the real 75 kHz deviation a 150 kHz channel cannot
    // reach 30 dB however good the decoder is — the sweep below measures
    // 23.6 dB there against 34.7 dB at 200 kHz and 59 dB at 250 kHz, because
    // Carson wants 2*(75+53) = 256 kHz and the outer sidebands carrying the
    // 38 kHz subcarrier are the first thing a narrow IF throws away.
    sd.setWfmIfBandwidth(iqRate: rate, cutoffHz: 100_000)
    sd.setDeemphasis(audioRate: audioRate, tau: 50e-6)
    // The matrix and the 38 kHz reference are what this asks about; the
    // multipath equaliser's own step noise costs a clean signal 3-5 dB of
    // separation in a channel this narrow and is checked on its own below.
    sd.setWfmEqualizer(false)
    let o = sd.processWFMStereo(int16IQ: sepIQ, decimate: audioDec)
    var sl = [Float](), sr = [Float]()
    for i in stride(from: 0, to: o.count - 1, by: 2) { sl.append(o[i]); sr.append(o[i + 1]) }
    let settle = sl.count / 10          // the PLL is still pulling in
    sl = Array(sl[settle...]); sr = Array(sr[settle...])
    let wanted = toneAmplitude(sl, hz: toneHz, rate: audioRate)
    let leak = toneAmplitude(sr, hz: toneHz, rate: audioRate)
    let sepDb = 20 * log10(wanted / max(1e-30, leak))
    check("separation at \(Int(toneHz)) Hz is a stereo image, not a hint",
          sepDb > 30, String(format: "%.1f dB", sepDb))
}

section("mono FM on the same signal does not claim stereo")
let mono = Demods()
mono.setWfmAudioBand(iqRate: rate)
mono.setWfmIfBandwidth(iqRate: rate, cutoffHz: 80_000)
let monoIQ = makeIQ(rate: rate, count: 456_000, deviationHz: 75_000,
                    mpx: { sin(2 * .pi * 440 * $0) })
_ = mono.processWFMStereo(int16IQ: monoIQ, decimate: audioDec)
check("no pilot, no lock", !mono.stereoLocked)

section("config round-trips and falls back")
var c = RadioConfig()
c.host = "192.0.2.42"; c.port = 8888; c.mode = WFM
c.tuneStepByMode = ["1": 100_000, "2": 9_000]
let enc = JSONEncoder()
let dec = JSONDecoder()
if let data = try? enc.encode(c), let back = try? dec.decode(RadioConfig.self, from: data) {
    check("host survives", back.host == c.host)
    check("per-mode step survives", back.step(for: WFM, hz: 80_000_000) == 100_000)
    // AM is filed by band: the bare "2" a pre-split config carries belongs to
    // medium wave, and short wave falls through to its own 5 kHz raster.
    check("a bare AM step is read as medium wave",
          back.step(for: AM, hz: 954_000) == 9_000)
    check("short wave AM takes the band's raster",
          back.step(for: AM, hz: 6_055_000) == 5_000)
    check("a mode with nothing stored takes the band raster, not the global step",
          back.step(for: CW, hz: 7_000_000) == 100)
} else {
    check("config encodes and decodes", false, "encode or decode threw")
}
check("defaults are safe with no file", RadioConfig().host == "127.0.0.1")

// A file written by an older build lacks whatever fields were added since.
// The synthesised decoder treats that as a whole-object failure, so every
// setting reverts at once — which is how a machine with autoDirect true on
// disk came up not connecting, and said nothing.
let partial = """
{"host":"192.0.2.42","port":8888,"autoDirect":true,"mode":1}
"""
if let old = try? dec.decode(RadioConfig.self, from: Data(partial.utf8)) {
    check("known keys survive a file missing newer ones", old.host == "192.0.2.42" && old.port == 8888,
          "host \(old.host) port \(old.port)")
    check("autoDirect survives", old.autoDirect)
    check("absent keys take their default", old.jpRegion == "kanto" && old.audioDecimate == 4,
          "region \(old.jpRegion) dec \(old.audioDecimate)")
} else {
    check("a partial config still decodes", false, "decode threw on missing keys")
}
// Every stored property must survive a round trip. The decoder is written by
// hand so that a file missing newer keys still loads, and the cost of that is
// a key list someone has to remember to extend — uiScale was added and not
// added there, so the setting was written to disk, read back as the default,
// and silently did nothing.
//
// No field list here either: encode a default, mutate the JSON generically,
// and require the re-encoded result to match. A dropped key shows up as a
// value that reverted.
if let baseline = try? enc.encode(RadioConfig()),
   var obj = try? JSONSerialization.jsonObject(with: baseline) as? [String: Any] {
    for (k, v) in obj {
        // `as? Bool` is not a type test here: JSONSerialization hands back
        // NSNumber for everything, so a numeric 1 matched Bool and got flipped
        // to false. CFBoolean is the only reliable way to tell them apart, and
        // getting it wrong made the check fail on fields that were fine.
        if CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() {
            obj[k] = !((v as? Bool) ?? false)
        } else if let n = v as? NSNumber {
            obj[k] = n.doubleValue + 7
        } else if let str = v as? String {
            obj[k] = str + "-x"
        }
        // dictionaries stay as they are
    }
    if let mutated = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
       let decoded = try? dec.decode(RadioConfig.self, from: mutated),
       let again = try? enc.encode(decoded),
       let back = try? JSONSerialization.jsonObject(with: again) as? [String: Any] {
        // Compared by type, not by description: JSONSerialization gives back
        // NSNumber for both Int and Double, so 12 and 12.0 stringify
        // differently while meaning the same thing. The first version of this
        // check failed on 25 fields for that reason alone.
        func same(_ a: Any?, _ b: Any?) -> Bool {
            guard let a, let b else { return false }
            let aBool = CFGetTypeID(a as CFTypeRef) == CFBooleanGetTypeID()
            let bBool = CFGetTypeID(b as CFTypeRef) == CFBooleanGetTypeID()
            if aBool != bBool { return false }
            if aBool { return (a as? Bool) == (b as? Bool) }
            if let x = a as? NSNumber, let y = b as? NSNumber { return x.doubleValue == y.doubleValue }
            if let x = a as? String, let y = b as? String { return x == y }
            if let x = a as? [String: Any], let y = b as? [String: Any] { return x.count == y.count }
            return false
        }
        var lost: [String] = []
        for (k, want) in obj where !same(back[k], want) { lost.append(k) }
        check("every field survives a round trip", lost.isEmpty,
              "not decoded: \(lost.sorted().joined(separator: ", "))")
    } else {
        check("mutated config re-encodes", false)
    }
} else {
    check("a default config encodes", false)
}

// And an outright broken file must not take the app down with it.
check("garbage does not decode", (try? dec.decode(RadioConfig.self, from: Data("not json".utf8))) == nil)

section("a touch lands on the band's own raster")
// One pixel of an unzoomed 456 kHz window is half a kilohertz, so a frequency
// read off a finger is between channels every time. 954 kHz is the case that
// proves it: a receiver that cannot snap to the 9 kHz raster cannot reach it.
check("medium wave lands on the 9 kHz raster", snapToStep(956_120, step: 9_000) == 954_000)
check("FM lands on the 100 kHz raster", snapToStep(82_461_000, step: 100_000) == 82_500_000)
check("it rounds, not truncates", snapToStep(80_049_000, step: 100_000) == 80_000_000)
check("short wave takes its own 5 kHz raster", snapToStep(6_053_400, step: 5_000) == 6_055_000)
check("no step means no snap", snapToStep(6_053_400, step: 0) == 6_053_400)
check("never below zero", snapToStep(-1, step: 9_000) == 0)

section("AM and FM keep their own RF gain")
// FM detects an angle, so the server-side gain moves the RSSI and nothing
// else; the plugin carries the index into the demodulator's output gain
// instead (spyService.ts:1349). Two values, because AM wants it pulled down
// against a strong medium-wave neighbour and FM wants all of it.
var g = RadioConfig()
g.amGain = 3
if let data = try? enc.encode(g), let back = try? dec.decode(RadioConfig.self, from: data) {
    check("a chosen AM gain survives", back.amGain == 3)
    check("an unset FM gain stays unset", back.fmGain == nil)
}
// A file written before the split carries one `gain`, chosen in AM.
if let old = try? dec.decode(RadioConfig.self, from: Data(#"{"gain":4}"#.utf8)) {
    check("a pre-split gain migrates to AM", old.amGain == 4)
    check("and leaves FM to the device maximum", old.fmGain == nil)
} else {
    check("a pre-split config decodes", false)
}
let gr = LocalRadio()
gr.config.amGain = nil; gr.config.fmGain = nil
check("an unset gain resolves to the device maximum",
      gr.amGainIndex == gr.maxGainIndex && gr.fmGainIndex == gr.maxGainIndex,
      "am \(gr.amGainIndex) fm \(gr.fmGainIndex) max \(gr.maxGainIndex)")
gr.config.amGain = 99
check("and is clamped to it", gr.amGainIndex == gr.maxGainIndex)
gr.config.amGain = 2; gr.config.fmGain = 7
gr.mode = AM
check("AM asks for the AM index", gr.gain == 2)
gr.mode = WFM
check("FM asks for the FM index", gr.gain == 7)
gr.mode = USB
check("SSB rides the FM index, as the demodulators do", gr.gain == 7)

section("the demodulator can sit inside the window")
// Tuning by moving the device re-centres the window on every tune, and a
// display that jumps cannot be aimed with. Moving the window's contents
// instead keeps the device — and the spectrum — still. A tone 10 kHz above
// the centre, brought down by 10 kHz, has to come out at DC: every sample at
// the same phase, so the vector sum is the whole run rather than a circle
// that cancels itself.
let vfoRate = 96_000.0, vfoToneHz = 10_000.0, vfoToneAmp = 12000.0
let vfoToneN = 4096
var vfoToneData = Data(count: vfoToneN * 4)
vfoToneData.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
    for i in 0..<vfoToneN {
        let ph = 2 * Double.pi * vfoToneHz * Double(i) / vfoRate
        b.storeBytes(of: Int16((cos(ph) * vfoToneAmp).rounded()).littleEndian,
                     toByteOffset: i * 4, as: Int16.self)
        b.storeBytes(of: Int16((sin(ph) * vfoToneAmp).rounded()).littleEndian,
                     toByteOffset: i * 4 + 2, as: Int16.self)
    }
}
var sh = IQShift()
let untouched = sh.process(vfoToneData)
check("no offset leaves the buffer exactly as it was", sh.isIdentity && untouched == vfoToneData)
sh.setShift(hz: -vfoToneHz, sampleRate: vfoRate)
let shifted = sh.process(vfoToneData)
var sumI = 0.0, sumQ = 0.0, magSum = 0.0
shifted.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
    for i in 0..<vfoToneN {
        let I = Double(b.loadUnaligned(fromByteOffset: i * 4, as: Int16.self).littleEndian)
        let Q = Double(b.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self).littleEndian)
        sumI += I; sumQ += Q
        magSum += (I * I + Q * Q).squareRoot()
    }
}
check("a tone brought onto the centre stops rotating",
      (sumI * sumI + sumQ * sumQ).squareRoot() > magSum * 0.999,
      "sum \((sumI * sumI + sumQ * sumQ).squareRoot()) of \(magSum)")
check("and keeps the amplitude it arrived with", near(magSum / Double(vfoToneN), vfoToneAmp, 2))

// Where a target leaves the demodulator, or nil when the device has to move.
check("a target inside the window moves the demodulator, not the device",
      LocalRadio.vfoOffset(target: 954_000, center: 1_134_000, maxOffset: 187_000) == -180_000)
check("one outside it moves the device",
      LocalRadio.vfoOffset(target: 594_000, center: 1_134_000, maxOffset: 187_000) == nil)
check("the edge itself counts as inside",
      LocalRadio.vfoOffset(target: 1_321_000, center: 1_134_000, maxOffset: 187_000) == 187_000)
// A preset is not a step along the band: the window is expected to arrive too,
// even when the demodulator alone could have reached the station. Without this
// the spectrum stays where the last pan left it while the marker walks off to
// the edge, which is what "the display stopped following the receiver" is.
check("a jump asks for the window, not only the demodulator",
      LocalRadio.vfoOffset(target: 954_000, center: 1_134_000, maxOffset: 187_000,
                           recenter: true) == nil)

section("control arriving means going where you were told")
// SpyServer gives control to the first client and drops everyone else's
// retunes without a word. The loser is not wrong about where it wants to be —
// it simply cannot get there — so the edge where control arrives is when it
// pays that back. Missing this is what "FM stopped receiving" was: the app
// kept demodulating the band the departed client had left the device on.
check("control arriving, and the device is elsewhere, reclaims",
      LocalRadio.shouldReclaim(was: false, now: true, wanted: 81_300_000, deviceFreq: 7_325_000))
check("already in control changes nothing",
      !LocalRadio.shouldReclaim(was: true, now: true, wanted: 81_300_000, deviceFreq: 7_325_000))
check("losing control does not retune",
      !LocalRadio.shouldReclaim(was: true, now: false, wanted: 81_300_000, deviceFreq: 7_325_000))
check("control arriving on the frequency we wanted re-issues nothing",
      !LocalRadio.shouldReclaim(was: false, now: true, wanted: 81_300_000, deviceFreq: 81_300_000))
check("nothing wanted yet, nothing to reclaim",
      !LocalRadio.shouldReclaim(was: false, now: true, wanted: 0, deviceFreq: 7_325_000))

section("a jump reaches the receiver as a jump")
// The rule above is only worth having if the call sites ask for it. Every
// control in the Mac window is routed through `Receiver`, so that is where the
// flag has to survive — the preset list once shared the plain tune call with
// the digits and the trace click, and the window then followed only the
// presets that happened to fall outside the IQ span.
var tuneCalls: [(hz: Int, recenter: Bool)] = []
Receiver.direct = Receiver.DirectControl(
    status: { Receiver.Status() },
    tuneHz: { hz, recenter in tuneCalls.append((hz, recenter)) },
    tuneTicks: { _ in },
    mode: { _ in },
    volume: { _ in },
    toggleMute: { })
Receiver.tune(hz: 954_000)
check("aiming leaves the window where it is", tuneCalls.last?.recenter == false)
Receiver.jump(to: Receiver.bands[0])
check("a band button brings the window along", tuneCalls.last?.recenter == true)

// And the raster a pointer tune snaps to comes from the same receiver. The
// standalone bundle owns one of its own, but it only drives it while `direct`
// is installed; as a front-end onto the plugin its own receiver is not even
// connected, and reading the step off it snapped an FM click onto the 1 kHz
// raster the config was left on.
check("the local step is used while the local receiver is the live one",
      Receiver.tuneStepInForce(localStep: 12_345) == 12_345)
Receiver.direct = nil
var askedLocal = false
_ = Receiver.tuneStepInForce(localStep: { askedLocal = true; return 12_345 }())
check("and is not even consulted when it is not", !askedLocal)

section("the window's override ends when the receiver settles anywhere")
// The view holds an absolute centre while a pan is catching up, and drops it
// when a frame arrives from there.
check("a frame from where the view is waiting ends it",
      SpectrumView.overrideDone(target: 1_134_000, previous: 954_000, frame: 1_134_000))
check("a frame from where it was does not",
      !SpectrumView.overrideDone(target: 1_134_000, previous: 954_000, frame: 954_000))
// The case that parked the window: a preset chosen while the pan was still
// settling sends the device to a third frequency, and the centre the view is
// waiting for is then one nothing will report again.
check("a frame from a third frequency ends it too",
      SpectrumView.overrideDone(target: 1_134_000, previous: 954_000, frame: 594_000))
check("the first frame of all is not a move",
      !SpectrumView.overrideDone(target: 1_134_000, previous: 0, frame: 954_000))

section("a window wider than its centre stops at 0 Hz")
// Zoomed all the way out on medium wave the IQ window reaches below 0 Hz; the
// iPad labelled that part of the scale with negative frequencies (2026-10-25).
do {
    let v = SpectrumView(frame: CGRect(x: 0, y: 0, width: 900, height: 500))
    v.idleCenterHz = 594_000
    v.idleSpanHz = 2_400_000
    let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
    v.cacheDisplay(in: v.bounds, to: rep)
    check("the drawn window does reach below 0 Hz", v.visibleLoHz < 0, "\(v.visibleLoHz)")
    check("no frequency is given for the left edge", v.frequency(atX: 63) == nil)
    let mid = v.frequency(atX: 62 + (900 - 62) / 2)
    check("the centre still maps to 594 kHz", mid.map { near($0, 594_000, 3_000) } ?? false,
          "\(String(describing: mid))")
}

section("frame smoothing actually smooths")
// The transform takes the coefficient itself, SDR++'s way: 1 follows the frame
// exactly (no averaging) and a small number barely moves. The port had this
// inverted — alpha = 1 / factor — so a larger setting meant *more* averaging
// where SDR++ and the plugin both mean less.
func iqTone(_ n: Int, amp: Double, hz: Double, rate: Double) -> Data {
    var d = Data(count: n * 4)
    d.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
        for i in 0..<n {
            let ph = 2 * Double.pi * hz * Double(i) / rate
            b.storeBytes(of: Int16((cos(ph) * amp).rounded()).littleEndian, toByteOffset: i * 4, as: Int16.self)
            b.storeBytes(of: Int16((sin(ph) * amp).rounded()).littleEndian, toByteOffset: i * 4 + 2, as: Int16.self)
        }
    }
    return d
}
let sm = FFTPipeline(1024)!
let loud = iqTone(1024, amp: 12000, hz: 10_000, rate: 96_000)
let quiet = iqTone(1024, amp: 40, hz: 10_000, rate: 96_000)
if let a = sm.process(int16IQ: loud, smoothAlpha: 0.02),
   let b = sm.process(int16IQ: quiet, smoothAlpha: 0.02),
   let raw = FFTPipeline(1024)!.process(int16IQ: quiet, smoothAlpha: 1) {
    let peak = a.firstIndex(of: a.max()!)!
    check("a loud frame is drawn as loud", a[peak] > raw[peak] + 20,
          "loud \(a[peak]) raw-quiet \(raw[peak])")
    // One frame at alpha 0.02 moves the bin a fiftieth of the way down, so it
    // must still be nearer the loud reading than the quiet one.
    check("the next frame barely moves it", abs(b[peak] - a[peak]) < abs(b[peak] - raw[peak]),
          "loud \(a[peak]) smoothed \(b[peak]) raw \(raw[peak])")
    // And with smoothing off it lands on the raw reading immediately.
    let off = FFTPipeline(1024)!
    _ = off.process(int16IQ: loud, smoothAlpha: 1)
    if let c = off.process(int16IQ: quiet, smoothAlpha: 1) {
        check("alpha 1 follows the frame", near(Double(c[peak]), Double(raw[peak]), 0.001),
              "off \(c[peak]) raw \(raw[peak])")
    }
} else {
    check("the pipeline produced frames", false)
}

section("soft limiter")
check("linear under the knee", near(AudioLeveling.softLimit(1000), 1000, 1e-9))
check("never exceeds the ceiling", AudioLeveling.softLimit(1e9) <= AudioLeveling.int16Max)
check("odd symmetry", near(AudioLeveling.softLimit(-40000), -AudioLeveling.softLimit(40000), 1e-9))

section("FFT")
if let fft = FFTPipeline(4096) {
    // A tone at exactly a bin centre, so there is no scalloping to argue about.
    let toneIQ = makeIQ(rate: 1, count: 4096, carrierOffsetHz: 0.25, amplitude: 0.5, noise: 0.001)
    if let bins = fft.process(int16IQ: toneIQ, smoothAlpha: 1) {
        var peakIdx = 0, peak = -Float.greatestFiniteMagnitude
        for (i, v) in bins.enumerated() where v > peak { peak = v; peakIdx = i }
        check("peak lands where fftshift puts it", peakIdx == 3072, "bin \(peakIdx)")
        // Power-normalised, so a tone reads 10*log10(1.5) = 1.76 dB light.
        check("tone level within the Hann ENBW offset", near(Double(peak), -7.78, 0.3),
              "\(peak) dBFS")
    } else { check("FFT produced bins", false) }
} else { check("FFT constructs at 4096", false) }
check("FFT rejects a non-power-of-two", FFTPipeline(1000) == nil)

section("preset store")
let tmp = NSTemporaryDirectory() + "drx-tests-\(getpid())"
try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: tmp) }
let src = tmp + "/sdrpp.json"
let dst = tmp + "/presets.json"
let srcJSON = """
{"lists":{"General":{"bookmarks":{
 "MW TBS":{"frequency":954000,"bandwidth":9000.0,"mode":2},
 "FM NHK":{"frequency":82500000,"bandwidth":150000.0,"mode":1}}}}}
"""
try? srcJSON.write(toFile: src, atomically: true, encoding: .utf8)
try? "{\"lists\":{}}".write(toFile: dst, atomically: true, encoding: .utf8)
if let r = try? PresetStore.importFromSdrpp(sdrPath: src, storePath: dst) {
    check("both bookmarks imported", r.added == 2, "added \(r.added)")
    let loaded = PresetStore.load(path: dst)
    let entries = loaded["General"] ?? [:]
    check("mode travels with the preset", entries.values.contains { $0.mode == WFM },
          "modes \(entries.values.map(\.mode))")
    // Re-importing must not duplicate: frequency is identity.
    if let again = try? PresetStore.importFromSdrpp(sdrPath: src, storePath: dst) {
        check("re-import adds nothing", again.added == 0 && again.skipped == 2,
              "added \(again.added) skipped \(again.skipped)")
    }
} else {
    check("import runs", false, "threw")
}

section("a dropped link is retried, and a deliberate stop is not")
// Connecting to a port nothing listens on fails, and the receiver must keep
// trying: SpyServer being down for an hour is normal, and a receiver that
// gives up means noticing by ear that the radio went quiet.
let rc = LocalRadio()
var rcCfg = RadioConfig()
rcCfg.host = "127.0.0.1"; rcCfg.port = 1        // nothing listens here
rc.config = rcCfg
rc.connect()
// Longer than the client's 5 s connect timeout: 127.0.0.1:1 is not refused
// here, it is dropped, so the failure arrives on the timeout rather than
// immediately. Waiting 1.5 s asserted against a connection still in progress.
Thread.sleep(forTimeInterval: 6.5)
check("a failed connect reports why", rc.lastError != nil, "lastError nil")
check("and is not left claiming a connection", !rc.isConnected)
rc.disconnect()
Thread.sleep(forTimeInterval: 0.3)
let errAfterStop = rc.lastError
Thread.sleep(forTimeInterval: 2.5)
// After disconnect the retry loop must be silent: an unchanged error string
// is the observable form of "no further attempts".
check("disconnect stops the retries", rc.lastError == errAfterStop,
      "error moved to \(rc.lastError ?? "nil")")

// Quitting is a stop too, and a stricter one: the audio device, the server's
// single control slot and — on the USB source — the Airspy itself are all
// held by the process, so they have to be handed back before it goes rather
// than dropped for something else to notice.
let sd = LocalRadio()
var sdCfg = RadioConfig()
sdCfg.host = "127.0.0.1"; sdCfg.port = 1
sd.config = sdCfg
sd.audioEnabled = true
sd.connect()
sd.shutdown()
check("shutdown turns the audio off", !sd.audioEnabled)
check("and leaves nothing claiming a connection", !sd.isConnected)
// The point of `shutdown` over `disconnect` is that it has finished when it
// returns; a source with nothing to wait for still has to answer it.
check("a source with no hardware to release still answers shutdown",
      { let c = SpyClient(); c.shutdown(); return true }())

section("a mute window tops the ring back up to its depth")
// SpyServer drops IQ on every setting without a sequence gap; the silence
// written in the mute window is what keeps a run of jumps from emptying it.
check("a ring short of the target gets the difference",
      AudioSink.topUpFrames(usedFrames: 1000, target: 2880) == 1880)
check("a ring at or past the target gets nothing",
      AudioSink.topUpFrames(usedFrames: 2880, target: 2880) == 0
      && AudioSink.topUpFrames(usedFrames: 5000, target: 2880) == 0)

section("the reader tracks the ring depth instead of drifting off it")
// The sender's clock and the device's differ by tens of ppm. With a fixed
// ratio the ring can only fill until it overflows or empty until it underruns;
// this loop is what holds it at the target depth instead.
check("a shallow ring slows the reader down",
      AudioSink.trackedRate(fillFrames: 100, target: 1000, current: 1) < 1)
check("a deep ring speeds it up",
      AudioSink.trackedRate(fillFrames: 5000, target: 1000, current: 1) > 1)
check("at the target it does not move",
      near(AudioSink.trackedRate(fillFrames: 1000, target: 1000, current: 1), 1, 1e-12))
// Approached, not jumped to: a ratio that steps is heard as a pitch waver.
check("one step is small",
      AudioSink.trackedRate(fillFrames: 1_000_000, target: 1000, current: 1) < 1.0002)
var tracked = 1.0
for _ in 0..<1000 {
    tracked = AudioSink.trackedRate(fillFrames: 1_000_000, target: 1000, current: tracked)
}
check("and converges inside the 0.4% cap", tracked > 1.0035 && tracked <= 1.0041,
      "settled at \(tracked)")
var starved = 1.0
for _ in 0..<1000 {
    starved = AudioSink.trackedRate(fillFrames: 0, target: 1000, current: starved)
}
check("the same cap holds on the empty side", starved < 0.9965 && starved >= 0.9959,
      "settled at \(starved)")

section("audio sink accepts the channel counts the modes need")
let sink = AudioSink()
check("mono starts", (try? sink.start(sourceRate: 9500, channels: 1)) != nil)
sink.stop()
check("stereo starts", (try? sink.start(sourceRate: 9500, channels: 2)) != nil)
sink.stop()

section("output stage, against the plugin")
// The plugin and this app run the same three stages with the same constants, so
// the two can be compared by arithmetic instead of by listening to them. The
// fixture is shared: test/audioLeveling.test.ts checks its `plugin` arrays
// against the plugin's own code, this checks its `solo` arrays against ours.
// Its comment carries the one real difference and why it is not settled here —
// the volume sits outside the limiter in this app and inside it in the plugin.
outputStageCheck: do {
    // Walk up from this file until the fixture turns up, rather than counting
    // directories: how swiftc records #filePath depends on how it was invoked,
    // and a hard-coded number of steps was already wrong once.
    let rel = "test/fixtures/audioOutputGolden.json"
    var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    var found: URL?
    for _ in 0..<6 {
        let candidate = dir.appendingPathComponent(rel)
        if FileManager.default.fileExists(atPath: candidate.path) { found = candidate; break }
        dir = dir.deletingLastPathComponent()
    }
    let fixture = found ?? URL(fileURLWithPath: rel)
    guard let data = try? Data(contentsOf: fixture),
          let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let input = root["input"] as? [Double],
          let params = root["params"] as? [String: Any],
          let mode = params["mode"] as? Int,
          let makeupExpected = params["makeup"] as? Double,
          let audioGain = params["audioGain"] as? Double,
          let cases = root["cases"] as? [[String: Any]] else {
        check("the shared output-stage fixture loads", false, fixture.path)
        break outputStageCheck
    }
    check("the fixture agrees with modeMakeup about the mode it claims",
          AudioLeveling.modeMakeup[mode] == makeupExpected,
          "\(AudioLeveling.modeMakeup[mode] ?? -1) vs \(makeupExpected)")

    // What LocalRadio.level() does, followed by what AudioSink.write() does.
    // Kept as the same two steps in the same order rather than folded into one
    // expression, because the order is the thing under test: makeup here, then
    // volume and only then the limiter — the plugin's order. Until 2026-09-10
    // the limiter was in the first step, which cost this app 0.91 dB on an AM
    // peak the plugin passed through.
    func outputStage(_ x: Double, volume: Double, makeup: Double) -> Double {
        let levelled = Float(x / 32768) * Float(makeup)              // level()
        let out = Float(AudioLeveling.softLimit(
            Double(levelled * Float(volume)) * 32768) / 32768)       // sink
        return Double(out) * 32768
    }

    for c in cases {
        guard let name = c["name"] as? String,
              let volume = c["volume"] as? Double,
              let expected = c["solo"] as? [Double] else { continue }
        let makeup = (AudioLeveling.modeMakeup[mode] ?? 1) * audioGain
        var worst = 0.0
        var worstAt = 0.0
        for (i, x) in input.enumerated() {
            let got = outputStage(x, volume: volume, makeup: makeup)
            let d = abs(got - expected[i])
            if d > worst { worst = d; worstAt = x }
        }
        // 0.05 covers the fixture carrying one decimal place, nothing more.
        check("reproduces this app's output at volume \(volume) (\(name))",
              worst <= 0.05, "worst \(worst) at input \(worstAt)")
    }

    // Both sides of the fixture, at every volume: the two now agree across the
    // whole vector rather than only below the limiter's knee.
    for c in cases {
        guard let name = c["name"] as? String,
              let plugin = c["plugin"] as? [Double],
              let solo = c["solo"] as? [Double] else { continue }
        var worst = 0.0
        var worstAt = 0.0
        for (i, p) in plugin.enumerated() {
            let d = abs(p - solo[i])
            if d > worst { worst = d; worstAt = input[i] }
        }
        // 0.5 is int16 rounding, the only difference left: the plugin returns an
        // integer from softLimit and this app stays in float.
        check("agrees with the plugin at every input (\(name))",
              worst <= 0.5, "worst \(worst) at input \(worstAt)")
    }

    // The row the regression lived on: input 24000 is AM_AGC_MAX_OUTPUT, where
    // the carrier AGC's look-ahead puts peaks. This app used to compress it to
    // 13293 while the plugin passed 14760.
    if let c = cases.first(where: { ($0["volume"] as? Double) == 0.41 }),
       let i = input.firstIndex(of: 24000) {
        let makeup = (AudioLeveling.modeMakeup[mode] ?? 1) * audioGain
        let got = outputStage(24000, volume: 0.41, makeup: makeup)
        check("the AM peak this app used to lose is back", abs(got - 14760) <= 0.5,
              "\(got), fixture says \((c["solo"] as? [Double])?[i] ?? -1)")
    } else {
        check("the fixture has the 0.41 case and its 24000 row", false)
    }
}

section("a frequency the hardware cannot reach is clamped, not obeyed")
// The spectrum shows more band than the device can tune to — the IQ window is
// wider than the gap to the bottom of its range — so a click can aim below the
// minimum. Obeying it moved the centre down a window at a time until the
// readout said 0 kHz and the axis ran negative.
do {
    let lo: UInt32 = 500_000, hi: UInt32 = 260_000_000
    check("below the bottom comes back as the bottom",
          LocalRadio.clampToDevice(366_000, min: lo, max: hi) == lo)
    check("zero is not a frequency this receiver has",
          LocalRadio.clampToDevice(0, min: lo, max: hi) == lo)
    check("above the top comes back as the top",
          LocalRadio.clampToDevice(300_000_000, min: lo, max: hi) == hi)
    check("inside the range is left alone",
          LocalRadio.clampToDevice(594_000, min: lo, max: hi) == 594_000)
    check("a device that reports no range is not second-guessed",
          LocalRadio.clampToDevice(42, min: 0, max: 0) == 42)
}

section("a centre the SpyServer would refuse is moved, and the offset makes up the rest")
// The server holds the IQ centre half a window in from its frequency limits and
// drops anything outside without a word. With the V4's old 500 kHz minimum the
// lowest centre was 625 kHz, so 594 kHz kept playing the 810 kHz tuned before
// (2026-09-26). Values are the ones the server reported for a 2 MHz device.
do {
    let old = LocalRadio.iqCenterRange(minFrequency: 500_000, maxFrequency: 1_766_000_000,
                                       maxBandwidth: 2_000_000, decStage: 3)
    check("500 kHz minimum at stage 3 starts at the 625 kHz the server reported",
          old?.lowerBound == 625_000)
    let now = LocalRadio.iqCenterRange(minFrequency: 0, maxFrequency: 1_766_000_000,
                                       maxBandwidth: 2_000_000, decStage: 3)
    check("0 minimum at stage 3 starts at the 125 kHz the server reported",
          now?.lowerBound == 125_000)
    check("a device reporting no range gives no limits",
          LocalRadio.iqCenterRange(minFrequency: 0, maxFrequency: 0,
                                   maxBandwidth: 2_000_000, decStage: 3) == nil)

    let maxOff = 300_000 * 0.42 - 9_000 / 2.0      // 121.5 kHz at 300 kS/s AM
    let p = LocalRadio.placement(target: 594_000, limits: old, maxOffset: maxOff)
    check("594 kHz sits the centre on the lowest one allowed",  p.center == 625_000)
    check("and is still what is heard",                         p.listen == 594_000)
    let far = LocalRadio.placement(target: 500_000, limits: old, maxOffset: maxOff)
    check("past the offset's reach the readout says where it really is",
          far.center == 625_000 && far.listen == 503_500)
    let inside = LocalRadio.placement(target: 810_000, limits: old, maxOffset: maxOff)
    check("inside the limits nothing moves", inside.center == 810_000 && inside.listen == 810_000)
    let none = LocalRadio.placement(target: 594_000, limits: nil, maxOffset: maxOff)
    check("with no limits (rtl_tcp, USB) the centre is the target",
          none.center == 594_000 && none.listen == 594_000)
}

section("stereo separation across the IQ rates the receiver actually runs")
// The separation checks above all run at 456 kHz, which is one of the rates the
// device offers and not the one a listener is necessarily on. A decoder whose
// pilot loop or 38 kHz reference is tuned for one rate can collapse at another,
// and that failure is invisible to a test that only ever uses the first.
do {
    let toneHz = 1000.0
    for dev in [50_000.0, 75_000.0] {
      print("  [deviation \(Int(dev/1000)) kHz]")
      let appFilters = true, noise = 0.02
      for r in [912_000.0] {
        for bw in [150_000.0, 200_000.0, 250_000.0, 300_000.0] {
            let dec = 4
            let aRate = r / Double(dec)
            let iq = makeIQ(rate: r, count: Int(r), deviationHz: dev, noise: noise, mpx: { t in
                let lpr = sin(2 * .pi * toneHz * t) / 2, lmr = lpr
                return lpr + 0.08 * sin(2 * .pi * 19_000 * t) + lmr * sin(2 * .pi * 38_000 * t)
            })
            let d = Demods()
            d.setWfmAudioBand(iqRate: r)
            d.setWfmIfBandwidth(iqRate: r, cutoffHz: bw / 2)
            d.setDeemphasis(audioRate: aRate, tau: 50e-6)
            // What `LocalRadio.configureDemods` does and this test did not: with
            // the audio low pass switched off the cutoff is 0.45 of the audio
            // rate, which at 228 kHz is 102 kHz. Leaving these out was why the
            // test read 47 dB while the receiver delivered 31 dB down.
            if appFilters {
                let lpf = aRate * 0.45
                d.setAudioFilters(rate: aRate, lowPassHz: lpf, highPassHz: 0)
                d.setStereoAudioFilters(rate: aRate, lowPassHz: lpf, highPassHz: 0)
            }
            let o = d.processWFMStereo(int16IQ: iq, decimate: dec)
            var sl = [Float](), sr = [Float]()
            for i in stride(from: 0, to: o.count - 1, by: 2) { sl.append(o[i]); sr.append(o[i + 1]) }
            guard sl.count > 100 else { print("  \(Int(r/1000))k bw \(Int(bw/1000))k: no audio"); continue }
            let settle = sl.count / 10
            sl = Array(sl[settle...]); sr = Array(sr[settle...])
            let amp = toneAmplitude(sl, hz: toneHz, rate: aRate)
            let leak = toneAmplitude(sr, hz: toneHz, rate: aRate)
            // What DigiCheck's Lissajous shows: +1 is a line at 45 degrees,
            // which is mono however loud the two channels are.
            var num = 0.0, dl = 0.0, dr = 0.0
            for i in 0..<min(sl.count, sr.count) {
                let a = Double(sl[i]), b = Double(sr[i])
                num += a * b; dl += a * a; dr += b * b
            }
            let corr = num / max(1e-30, (dl * dr).squareRoot())
            // Side against Mid, which is the shape a Lissajous draws.
            var mid = 0.0, side = 0.0
            for i in 0..<min(sl.count, sr.count) {
                let a = Double(sl[i]), b = Double(sr[i])
                mid += ((a + b) / 2) * ((a + b) / 2); side += ((a - b) / 2) * ((a - b) / 2)
            }
            let sm = 10 * log10(max(side, 1e-30) / max(mid, 1e-30))
            print(String(format: "  IQ %4dk  bw %3dk : separation %6.2f dB   Side/Mid %+6.2f dB   corr %+.4f   pilot %.4f   lock %@",
                         Int(r/1000), Int(bw/1000), 20 * log10(amp / max(1e-30, leak)),
                         sm, corr, d.pilotMetric, d.stereoLocked ? "yes" : "NO"))
        }
      }
    }
}

section("IFNR on WFM stereo: what it buys and what it costs")
// The impression to check is "the hiss goes down and the stereo image goes with
// it" — and with FM stereo the level moves too, because losing L-R changes the
// loudness and not only the width. So all of it is measured on one signal, at
// several signal strengths: noise, separation, level, and the pilot.
//
// IFNR keeps only the strongest FFT bin of the IQ per sample. At 456 kHz with
// 32 bins that quantises the instantaneous frequency to a 14.25 kHz grid, and
// the MPX components that carry the stereo — a 19 kHz pilot at 8% and an L-R
// subcarrier at 38 kHz — are small next to L+R. They are what the peak-bin
// choice throws away first. Measuring at one strength only would have told
// half the story: the filter is meant for a signal buried in hiss.
do {
    let toneHz = 1000.0
    func leftOnly(_ noise: Double) -> Data {
        makeIQ(rate: rate, count: 456_000, deviationHz: 75_000, noise: noise, mpx: { t in
            let lpr = sin(2 * .pi * toneHz * t) / 2, lmr = lpr
            return lpr + 0.08 * sin(2 * .pi * 19_000 * t) + lmr * sin(2 * .pi * 38_000 * t)
        })
    }
    func measure(_ iq: Data, nr useNr: Bool) -> (snr: Double, sep: Double, lvl: Double, locked: Bool) {
        var body = iq
        if useNr {
            let n = IqNr()
            n.setMode(1)                      // WFM
            body = n.process(iq)
        }
        let d = Demods()
        d.setWfmAudioBand(iqRate: rate)
        d.setWfmIfBandwidth(iqRate: rate, cutoffHz: 75_000)
        d.setDeemphasis(audioRate: audioRate, tau: 50e-6)
        // IFNR's cost alone; the equaliser is measured in its own section.
        d.setWfmEqualizer(false)
        let o = d.processWFMStereo(int16IQ: body, decimate: audioDec)
        var sl = [Float](), sr = [Float]()
        for i in stride(from: 0, to: o.count - 1, by: 2) { sl.append(o[i]); sr.append(o[i + 1]) }
        let settle = sl.count / 10            // the PLL is still pulling in
        sl = Array(sl[settle...]); sr = Array(sr[settle...])
        let amp = toneAmplitude(sl, hz: toneHz, rate: audioRate)
        let leak = toneAmplitude(sr, hz: toneHz, rate: audioRate)
        // toneAmplitude returns A/2 for a tone of amplitude A, so the tone's
        // own RMS is sqrt(2) times it. What is left of the total is noise.
        let lvl = rms(sl)
        let toneRms = amp * 2.0.squareRoot()
        let noiseRms = max(1e-30, lvl * lvl - toneRms * toneRms).squareRoot()
        return (20 * log10(toneRms / noiseRms),
                20 * log10(amp / max(1e-30, leak)),
                lvl, d.stereoLocked)
    }
    print("  IQ noise |        SNR off / on        |    separation off / on     | level")
    var everHelped = false
    for noise in [0.02, 0.1, 0.3, 0.6] {
        let iq = leftOnly(noise)
        let off = measure(iq, nr: false), on = measure(iq, nr: true)
        if on.snr > off.snr + 1 { everHelped = true }
        print(String(format: "  %7.2f  | %6.2f -> %6.2f dB (%+5.2f) | %6.2f -> %6.2f dB (%+6.2f) | %+5.2f dB  pilot %@/%@",
                     noise, off.snr, on.snr, on.snr - off.snr,
                     off.sep, on.sep, on.sep - off.sep,
                     20 * log10(on.lvl / max(1e-30, off.lvl)),
                     off.locked ? "ok" : "LOST", on.locked ? "ok" : "LOST"))
    }
    // What the table says, as assertions, so any of it moving shows up. Read
    // these together: the quiet IFNR delivers is bought with the image, not
    // earned by cleaning the signal. The residual it removes is largely the
    // noise that rode in on L-R, so "SNR" rises by about 9 dB while
    // separation falls by 22 dB, and at the weakest signal even that
    // dividend is gone. Measured 2026-09-12, after the 38 kHz reference was
    // corrected; the earlier readings were taken through a decoder that
    // recovered no L-R at all, so both of these once read the other way.
    _ = everHelped
    let strong = leftOnly(0.02), weak = leftOnly(0.6)
    let sOff = measure(strong, nr: false), sOn = measure(strong, nr: true)
    let wOff = measure(weak, nr: false), wOn = measure(weak, nr: true)
    check("IFNR costs the stereo image, and not a little",
          sOn.sep < sOff.sep - 20, String(format: "%.1f -> %.1f dB", sOff.sep, sOn.sep))
    check("it costs it on a weak signal too, so strength is no excuse",
          wOn.sep < wOff.sep - 20, String(format: "%.1f -> %.1f dB", wOff.sep, wOn.sep))
    check("IFNR changes the level audibly, so it is not a free switch",
          abs(20 * log10(sOn.lvl / max(1e-30, sOff.lvl))) > 2,
          String(format: "%+.2f dB", 20 * log10(sOn.lvl / max(1e-30, sOff.lvl))))
    check("the quiet IFNR buys comes out of the image, not out of the noise",
          sOn.snr > sOff.snr + 5 && sOn.sep < sOff.sep - 20,
          String(format: "SNR %.2f -> %.2f dB, separation %.1f -> %.1f dB",
                 sOff.snr, sOn.snr, sOff.sep, sOn.sep))
    check("on the weakest signal even that stops paying",
          wOn.snr < wOff.snr + 1, String(format: "%.2f -> %.2f dB", wOff.snr, wOn.snr))
    // The badge is the part a listener cannot check: the pilot still locks
    // while there is no separation left, so the display says STEREO either way.
    check("the pilot still locks with IFNR on, which is why the badge misleads",
          sOn.locked, "it did not lock - the badge story changed")
}



section("automatic gain: the same rules and numbers as test/gainSearch.test.ts")
do {
    typealias R = GainSearch.Result
    check("coarse ladder, HF+", GainSearch.coarseGains(maxGain: 8) == [0, 2, 4, 6, 8])
    check("coarse ladder, V4", GainSearch.coarseGains(maxGain: 29) == [0, 6, 12, 18, 24, 29])
    check("coarse ladder, no range", GainSearch.coarseGains(maxGain: 0) == [0])
    let c29 = GainSearch.coarseGains(maxGain: 29), c8 = GainSearch.coarseGains(maxGain: 8)
    check("refine around 12", GainSearch.refineGains(best: 12, maxGain: 29, coarse: c29) == [9, 15])
    check("refine at the bottom", GainSearch.refineGains(best: 0, maxGain: 29, coarse: c29) == [3])
    check("refine on the HF+", GainSearch.refineGains(best: 4, maxGain: 8, coarse: c8) == [3, 5])

    func spectrum(_ n: Int, _ rate: Double, _ floorDb: Float, _ sigDb: Float,
                  _ atHz: Double, _ widthHz: Double) -> [Float] {
        (0..<n).map { i in
            let f = (Double(i) - Double(n) / 2) * rate / Double(n)
            return abs(f - atHz) <= widthHz / 2 ? sigDb : floorDb
        }
    }
    let n = 4096, rate = 300_000.0
    let wfm = GainSearch.channelCnDb(bins: spectrum(n, rate, -100, -60, 0, 180_000), iqRate: rate, centreOffsetHz: 0, mode: 1)
    check("WFM channel against the floor", wfm.map { near($0, 40, 0.5) } ?? false, "\(String(describing: wfm))")
    var b = spectrum(n, rate, -100, -50, 0, 8_000)
    let nb = spectrum(n, rate, -100, -55, 27_000, 8_000)
    for i in 0..<n { b[i] = max(b[i], nb[i]) }
    let am = GainSearch.channelCnDb(bins: b, iqRate: rate, centreOffsetHz: 0, mode: 2)
    check("AM: a neighbour is floor-side", (am ?? 0) > 45, "\(String(describing: am))")
    let vfo = GainSearch.channelCnDb(bins: spectrum(n, rate, -100, -70, 40_000, 9_000), iqRate: rate, centreOffsetHz: 40_000, mode: 2)
    check("follows a VFO offset", vfo.map { near($0, 30, 0.5) } ?? false, "\(String(describing: vfo))")
    check("USB above, LSB below", (GainSearch.measureChannel(mode: 4)?.offsetHz ?? 0) > 0
          && (GainSearch.measureChannel(mode: 6)?.offsetHz ?? 0) < 0)
    check("nothing to say about RAW", GainSearch.channelCnDb(bins: [Float](repeating: 0, count: n), iqRate: rate, centreOffsetHz: 0, mode: 7) == nil)

    check("weak station: the low end of the plateau",
          GainSearch.pickGain([R(gain: 0, cn: 5), R(gain: 6, cn: 12), R(gain: 12, cn: 19.6),
                               R(gain: 18, cn: 20), R(gain: 24, cn: 19.8), R(gain: 29, cn: 15)]) == 12)
    check("strong station: the peak, not the top",
          GainSearch.pickGain([R(gain: 0, cn: 30), R(gain: 6, cn: 34), R(gain: 12, cn: 26),
                               R(gain: 18, cn: 18), R(gain: 24, cn: 12), R(gain: 29, cn: 9)]) == 6)
    check("headroom: V4 90.5 MHz gets 3, not 6",
          GainSearch.pickGain([R(gain: 0, cn: 30.3, peakDb: -17.4), R(gain: 3, cn: 39.1, peakDb: -8.6),
                               R(gain: 6, cn: 45.6, peakDb: -1.7), R(gain: 9, cn: 6.7, peakDb: 0)]) == 3)
    check("headroom everywhere: V4 79.5 MHz unaffected",
          GainSearch.pickGain([R(gain: 18, cn: 23.5, peakDb: -17.3), R(gain: 21, cn: 25.3, peakDb: -12.2),
                               R(gain: 24, cn: 26.4, peakDb: -8.7), R(gain: 27, cn: 26.5, peakDb: -5.2)]) == 24)
    check("every gain over the line: the lowest tried",
          GainSearch.pickGain([R(gain: 3, cn: 20, peakDb: -2), R(gain: 0, cn: 10, peakDb: -4)]) == 0)
    check("no station at any gain: nothing (V4 92.4 MHz)",
          GainSearch.pickGain([R(gain: 0, cn: 0.6, peakDb: -36.8), R(gain: 6, cn: 1.2, peakDb: -36.4),
                               R(gain: 12, cn: 0.9, peakDb: -19.5), R(gain: 29, cn: 1.1, peakDb: -7.4)]) == nil)
    check("nothing measured, nothing picked", GainSearch.pickGain([]) == nil)

    // With levels: stop where the floor starts to follow the gain
    // (test/gainSearch.test.ts, same numbers).
    func lv(_ g: Int, _ s: Double, _ f: Double, _ pk: Double = -30) -> R {
        R(gain: g, cn: s - f, peakDb: pk, signalDb: s, floorDb: f)
    }
    let mw = [lv(0, -70, -110), lv(6, -64, -108), lv(12, -58, -101),
              lv(18, -52, -95), lv(24, -42, -87.5), lv(29, -41, -84)]
    check("levels: medium wave stops at 6, not a lucky 24", GainSearch.pickGain(mw) == 6)
    check("levels: the old rule on the same C/N took 24",
          GainSearch.pickGain(mw.map { R(gain: $0.gain, cn: $0.cn, peakDb: $0.peakDb) }) == 24)
    check("levels: a quiet band climbs on",
          GainSearch.pickGain([lv(0, -80, -110), lv(6, -74, -110), lv(12, -68, -109.5),
                               lv(18, -62, -108), lv(24, -56, -102), lv(29, -51, -97)]) == 18)
    check("levels: overload lifts the floor",
          GainSearch.pickGain([lv(0, -40, -110), lv(6, -34, -109), lv(12, -29, -95)]) == 6)
    check("levels: signal stops rising",
          GainSearch.pickGain([lv(0, -40, -110), lv(6, -34, -109.5), lv(12, -34, -109)]) == 6)
    check("levels: climbed out of the receiver's noise",
          GainSearch.pickGain([lv(0, -108, -110), lv(6, -102, -110), lv(12, -96, -110), lv(18, -90, -105)]) == 12)
    check("levels: headroom first",
          GainSearch.pickGain([lv(0, -30, -110, -14), lv(6, -24, -110, -4), lv(12, -18, -110, -1)]) == 0)
    check("levels: measuring order does not matter",
          GainSearch.pickGain([lv(12, -58, -101), lv(0, -70, -110), lv(9, -61, -106), lv(6, -64, -108)]) == 6)
    // The search order (nextGainToMeasure in test/gainSearch.test.ts, same numbers).
    func walk(_ maxGain: Int, _ at: (Int) -> R) -> [Int] {
        var measured: [Int] = [], r: [R] = []
        while let g = GainSearch.nextGainToMeasure(maxGain: maxGain, measured: measured, results: r) {
            if measured.contains(g) { return measured + [-1] }
            measured.append(g); r.append(at(g))
        }
        return measured
    }
    let mwV4: [Int: R] = [0: lv(0, -70, -110), 3: lv(3, -67, -109.5), 6: lv(6, -64, -100),
                          12: lv(12, -58, -94), 18: lv(18, -52, -88)]
    let mwWalk = walk(29) { mwV4[$0]! }
    check("search: medium wave on the V4 ends after 0, 6 and 3", mwWalk == [0, 6, 3], "\(mwWalk)")
    check("search: settled there", GainSearch.climbSettled(mwWalk.map { mwV4[$0]! }))
    func lp(_ g: Int, _ s: Double, _ f: Double, _ pk: Double) -> R {
        R(gain: g, cn: s - f, peakDb: pk, signalDb: s, floorDb: f)
    }
    let mw954: [Int: R] = [0: lp(0, -28.5, -81.7, -16.2), 3: lp(3, -17.6, -80.9, -3.4),
                           6: lp(6, -11.7, -58.6, 0), 12: lp(12, -21.9, -40.3, 0),
                           18: lp(18, -23.5, -39.4, 0), 24: lp(24, -26, -40, 0), 29: lp(29, -25.2, -39.8, 0)]
    let w954 = walk(29) { mw954[$0]! }
    check("search: overload ends the climb (V4 954 kHz)", w954 == [0, 6, 3], "\(w954)")
    check("search: same choice as every step",
          GainSearch.pickGain(w954.map { mw954[$0]! }) == 0 && GainSearch.pickGain(Array(mw954.values)) == 0)
    let none = walk(8) { R(gain: $0, cn: 1, peakDb: -40, signalDb: -110, floorDb: -111) }
    check("search: no station takes every coarse step", none == [0, 2, 4, 6, 8], "\(none)")
    var carrier = spectrum(n, rate, -100, -80, 0, 8_000)
    carrier[n / 2] = -40
    let amLv = GainSearch.channelLevels(bins: carrier, iqRate: rate, centreOffsetHz: 0, mode: 2)
    check("levels: AM takes the carrier",
          amLv.map { near($0.signalDb, -40, 1e-4) && near($0.floorDb, -100, 1e-4) && $0.cn < 60 } ?? false)
    let wfmLv = GainSearch.channelLevels(bins: spectrum(n, rate, -100, -60, 0, 180_000), iqRate: rate, centreOffsetHz: 0, mode: 1)
    check("levels: WFM takes the channel mean", wfmLv.map { near($0.signalDb, -60, 0.5) } ?? false)

    let v4 = GainSearch.key(deviceKey: "3:00000000", freqHz: 79_500_000, mode: 1)
    check("key as the plugin writes it", v4 == "3:00000000|79500000|1", v4)
    check("key rounds to 100 Hz", GainSearch.key(deviceKey: "3:00000000", freqHz: 79_500_040, mode: 1) == v4)

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gainmem-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let path = dir.appendingPathComponent("gain-memory.json").path
    let m = GainMemory(path: path)
    let k = GainSearch.key(deviceKey: "3:00000000", freqHz: 90_500_000, mode: 1)
    m.remember(k, 3)
    check("an auto gain reads as auto", m.source(k) == .auto && m.recall(k) == 3)
    m.save(k, 9)
    m.remember(k, 6)
    check("a saved gain wins over a later search", m.recall(k) == 9 && m.source(k) == .saved)
    let m2 = GainMemory(path: path)
    check("and comes back from disk", m2.recall(k) == 9 && m2.source(k) == .saved)
    m2.forget(k)
    check("forget drops both", m2.source(k) == nil && GainMemory(path: path).recall(k) == nil)

    // The same numbers as the plugin's gain-memory tests.
    let ka = GainSearch.key(deviceKey: "3:00000000", freqHz: 1_440_000, mode: 2)
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    m2.remember(ka, 0, now: t0)
    check("an auto gain is fresh for under an hour", m2.autoFresh(ka, now: t0.addingTimeInterval(59 * 60)))
    check("and stale at an hour", !m2.autoFresh(ka, now: t0.addingTimeInterval(GainMemory.maxAge)) && m2.recall(ka) == 0)
    m2.remember(ka, 0, now: t0.addingTimeInterval(GainMemory.maxAge))
    check("the same gain measured again is fresh again, from disk too",
          GainMemory(path: path).autoFresh(ka, now: t0.addingTimeInterval(GainMemory.maxAge + 1)))
    try? #"{"version":1,"gains":{"\#(ka)":24},"saved":{}}"#.write(toFile: path, atomically: true, encoding: .utf8)
    let m3 = GainMemory(path: path)
    check("a gain filed without a time is measured again", m3.recall(ka) == 24 && !m3.autoFresh(ka))
    let kb = GainSearch.key(deviceKey: "3:00000000", freqHz: 954_000, mode: 2)
    m3.remember(ka, 0); m3.remember(kb, 6)
    m3.apply(gains: [ka: 0, kb: 12], saved: [:])
    check("sync: a changed gain loses the time, an unchanged one keeps it", m3.autoFresh(ka) && !m3.autoFresh(kb))
    try? FileManager.default.removeItem(at: dir)
}

section("sync: hub addresses, as test/syncClient.test.ts")
do {
    check("sync hubs: empty is none", SyncClient.parseHubs("").isEmpty && SyncClient.parseHubs(" , ").isEmpty)
    check("sync hubs: a bare host gets http and 8772",
          SyncClient.parseHubs("hub.local") == ["http://hub.local:8772"])
    check("sync hubs: a given port and a URL are kept",
          SyncClient.parseHubs("10.0.0.5:9000, http://h:8772") == ["http://10.0.0.5:9000", "http://h:8772"],
          "\(SyncClient.parseHubs("10.0.0.5:9000, http://h:8772"))")
}

section("automatic gain on WFM: judged by how quiet the audio is")
do {
    // The measurement: a quieted station against the same station under noise.
    func quietDb(noise: Double) -> Double {
        let iq = makeIQ(rate: rate, count: 45_600, deviationHz: 60_000, amplitude: 0.05,
                        noise: noise, mpx: { 0.9 * sin(2 * .pi * 1_000 * $0) })
        let d = Demods()
        d.setWfmAudioBand(iqRate: rate)
        d.setWfmIfBandwidth(iqRate: rate, cutoffHz: 100_000)
        _ = d.processWFM(int16IQ: iq, decimate: audioDec)
        return 10 * log10(d.wfmQuietSum / d.wfmQuietCount)
    }
    let clean = quietDb(noise: 0.002), noisy = quietDb(noise: 0.4)
    check("a quieted station reads as received", clean <= GainSearch.quietReceivedDb, "\(clean) dB")
    check("noise alone does not", noisy > GainSearch.quietReceivedDb, "\(noisy) dB")
    check("and the two are far apart", noisy - clean > 15, "\(noisy) vs \(clean)")
    let narrow = Demods()
    narrow.setWfmAudioBand(iqRate: rate)
    narrow.setWfmIfBandwidth(iqRate: rate, cutoffHz: 45_000)
    _ = narrow.processWFM(int16IQ: wideIQ, decimate: audioDec)
    check("an IF filter narrower than the band measures nothing", narrow.wfmQuietCount == 0)

    typealias R = GainSearch.Result
    // 78.9 MHz on the V4, measured 2026-10-16: the spectrum rule stopped at
    // 18; the audio quieted from 24.
    let k789 = [R(gain: 0, cn: 0.3, peakDb: -36.5, quietDb: -12.4), R(gain: 6, cn: 0.6, peakDb: -35.9, quietDb: -12.5),
                R(gain: 12, cn: 3.0, peakDb: -35.1, quietDb: -13.6), R(gain: 18, cn: 9.3, peakDb: -27.9, quietDb: -16.6),
                R(gain: 24, cn: 13.8, peakDb: -20.0, quietDb: -19.2), R(gain: 29, cn: 13.6, peakDb: -19.6, quietDb: -18.4)]
    check("WFM takes the gain where the audio quiets", GainSearch.pickGain(k789) == 24)
    check("not the noisy one under it",
          GainSearch.pickGain(Array(k789.prefix(5)) + [R(gain: 29, cn: 13, peakDb: -3, quietDb: -30)]) == 24)
    // 90.5 MHz: 6 is quieter still, but past the headroom line.
    check("the quietest gain that leaves the headroom",
          GainSearch.pickGain([R(gain: 0, cn: 28.8, peakDb: -21.1, quietDb: -41.7),
                               R(gain: 3, cn: 37.8, peakDb: -12.7, quietDb: -50.4),
                               R(gain: 6, cn: 45.1, peakDb: -5.5, quietDb: -56.1)]) == 3)
    check("the climb goes on while it is still noise", !GainSearch.climbSettled(Array(k789.prefix(4))))
    check("and stops one step past the quiet one", GainSearch.climbSettled(k789))
    // 82.5 MHz: flat from 3 up.
    let strong = [R(gain: 0, cn: 18.4, peakDb: -29.0, quietDb: -30.5), R(gain: 6, cn: 34.6, peakDb: -14.7, quietDb: -30.6)]
    check("a strong station settles low", GainSearch.climbSettled(strong) && GainSearch.pickGain(strong) == 0)
    check("its next step is a midpoint, not the coarse climb",
          GainSearch.nextGainToMeasure(maxGain: 29, measured: [0, 6], results: strong) == 3)
    let empty = [R(gain: 0, cn: 0.3, quietDb: -12.4), R(gain: 29, cn: 2, quietDb: -13)]
    check("noise at every gain is no station", GainSearch.pickGain(empty) == nil)
}

section("station mono: kept per channel, any receiver")
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deckrx-mono-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let path = dir.appendingPathComponent("station-mono.json").path
    let m = StationMono(path: path)
    check("a station starts in stereo", !m.isMono(freqHz: 79_500_000))
    m.set(freqHz: 79_500_000, mono: true)
    check("kept mono, to the 100 Hz channel", m.isMono(freqHz: 79_500_040) && !m.isMono(freqHz: 80_000_000))
    m.flush()   // written off the caller's thread
    check("and survives a reload", StationMono(path: path).isMono(freqHz: 79_500_000))
    m.apply(["79500000": nil, "82500000": 1])
    check("sync can clear and set", !m.isMono(freqHz: 79_500_000) && m.isMono(freqHz: 82_500_000))
    m.flush()
    try? FileManager.default.removeItem(at: dir)
}

section("station mono: the badge's switch on a receiver")
do {
    let lr = LocalRadio()
    lr.mode = 0                                     // NFM: no switch
    lr.toggleStereoHere()
    check("the switch does nothing off WFM", !lr.monoStation)
    lr.mode = 1
    check("WFM starts in stereo", lr.stereoWanted && !lr.monoStation && lr.isStereoMode)
    lr.toggleStereoHere()
    check("a tap keeps the station mono", lr.monoStation && !lr.stereoWanted)
    check("and files it", StationMono.shared.isMono(freqHz: Double(lr.frequency)))
    check("another station stays in stereo",
          !StationMono.shared.isMono(freqHz: Double(lr.frequency) + 1_000_000))
    lr.toggleStereoHere()
    check("a second tap brings stereo back", lr.stereoWanted && !lr.monoStation)
}

section("sync: the same rules as test/syncCore.test.ts")
do {
    typealias V = SyncCore.Value
    let tbs = V.obj(["frequency": 954_000, "bandwidth": 9000, "mode": 2])
    let qr = V.obj(["frequency": 1_134_000, "bandwidth": 9000, "mode": 2])
    var local: SyncCore.Snapshot = [SyncCore.presets: ["General::TBS": tbs, "General::QR": qr]]
    var base: SyncCore.Base = [:]
    let first = SyncCore.diff(local: local, base: base, t: [SyncCore.presets: 500], first: true)
    check("a first sync sends everything at t 0", first.count == 2 && first.allSatisfy { $0.t == 0 })
    // The hub confirms both, then another device deletes QR and edits TBS.
    SyncCore.apply(local: &local, base: &base, remote: first.enumerated().map {
        var r = $1; r.s = $0 + 1; return r })
    check("nothing left to send once confirmed",
          SyncCore.diff(local: local, base: base, t: [SyncCore.presets: 500], first: false).isEmpty)
    let tbs6 = V.obj(["frequency": 954_000, "bandwidth": 6000, "mode": 2])
    let changed = SyncCore.apply(local: &local, base: &base, remote: [
        .init(c: SyncCore.presets, k: "General::QR", v: nil, t: 900, s: 3),
        .init(c: SyncCore.presets, k: "General::TBS", v: tbs6, t: 900, s: 4)])
    check("a deletion and an edit come in", changed == [SyncCore.presets]
          && local[SyncCore.presets]?["General::QR"] == nil && local[SyncCore.presets]?["General::TBS"] == tbs6)
    // An edit made offline is still a difference on the next round.
    local[SyncCore.presets]?["General::NHK"] = .obj(["frequency": 594_000, "bandwidth": 9000, "mode": 2])
    let off = SyncCore.diff(local: local, base: base, t: [SyncCore.presets: 1000], first: false)
    check("an offline edit goes up later", off.count == 1 && off[0].k == "General::NHK" && off[0].t == 1000)
    // A local deletion goes out as an explicit null, which the hub requires.
    local[SyncCore.presets]?["General::TBS"] = nil
    let del = SyncCore.diff(local: local, base: base, t: [SyncCore.presets: 1100], first: false)
        .first { $0.k == "General::TBS" }
    let json = del.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    check("a deletion is sent as \"v\":null", json.contains("\"v\":null"), json)
    // A collection this side does not keep (the plugin has no "mono") is
    // folded into base but never goes back up as a deletion.
    var bare: SyncCore.Snapshot = [SyncCore.presets: [:]]
    var bareBase: SyncCore.Base = [:]
    SyncCore.apply(local: &bare, base: &bareBase, remote: [.init(c: SyncCore.mono, k: "79500000", v: .num(1), t: 900, s: 1)])
    check("an unkept collection is not sent back",
          SyncCore.diff(local: [SyncCore.presets: [:]], base: bareBase, t: [SyncCore.presets: 1000], first: false).isEmpty)
    // The hub's JSON, as the TS side writes it, decodes.
    let wire = #"{"seq":7,"records":[{"c":"preset","k":"General::FM BAYFM","v":{"frequency":78000000,"bandwidth":200000,"mode":1},"t":1.5,"s":7},{"c":"gainSaved","k":"3:00000000|79500000|1","v":21,"t":2,"s":6},{"c":"preset","k":"General::X","v":null,"t":3,"s":5}]}"#
    struct A: Codable { var seq: Int; var records: [SyncCore.Record] }
    let a = try? JSONDecoder().decode(A.self, from: Data(wire.utf8))
    check("the hub's answer decodes", a?.records.count == 3 && a?.records[1].v == .num(21) && a?.records[2].v == nil)
    // Presets map to list::name and back.
    var lists: [String: [String: PresetStore.Entry]] = ["General": ["FM BAYFM": .init(frequency: 78_000_000, bandwidth: 200_000, mode: 1)]]
    check("preset key is list::name", SyncCore.snapshot(of: lists).keys.sorted() == ["General::FM BAYFM"])
    SyncCore.applyPresets(a?.records ?? [], to: &lists)
    check("presets from the hub land in the lists", lists["General"]?["FM BAYFM"]?.frequency == 78_000_000
          && lists["General"]?["X"] == nil)
}

runDeviceSettingsTests()
runRtlTcpTests()
runChannelTests()
runAntennaSelectorTests()

// 2026-10-11: the server address and source are changed with the link off —
// Disconnect, change, Connect. A set never dials, and with Connect on (even
// while it is still retrying) it is refused.
do {
    let ar = LocalRadio()
    let srv = AppServer(radio: ar)
    let p0 = ar.config.port
    var j = srv.receiverDirect(set: "port", value: "9999", action: nil)
    check("address: a port is taken with the link off", (j["port"] as? Int) == 9999 && j["connected"] as? Bool == false)
    check("address: a set does not dial", !ar.wantConnection)
    ar.connect(host: "127.0.0.1", port: 1)
    j = srv.receiverDirect(set: "host", value: "10.0.0.1", action: nil)
    check("address: refused while Connect is on", (j["ok"] as? Bool) == false && ar.config.host != "10.0.0.1")
    check("address: the receiver reports Connect as on", srv.receiverDirect(set: nil, value: nil, action: nil)["connected"] as? Bool == true)
    ar.disconnect()
    _ = srv.receiverDirect(set: "port", value: String(p0), action: nil)

    // Options' SERVER rows (Sync hub, Antenna sel, Default ANT) appear only
    // when the receiver reports these, and set through the same call.
    j = srv.receiverDirect(set: "antselHosts", value: "10.0.0.5, 10.0.0.6", action: nil)
    check("options: the antenna selector hosts are reported and set",
          j["antselHosts"] as? String == "10.0.0.5, 10.0.0.6" && j["syncHubs"] is String, "\(j)")
    j = srv.receiverDirect(set: "antselDefault", value: "4", action: nil)
    check("options: the default antenna is set", j["antselDefault"] as? String == "4")
    j = srv.receiverDirect(set: "antselDefault", value: "off", action: nil)
    check("options: off is no default", j["antselDefault"] as? String == "off" && ar.config.antselDefault == 0)
    _ = srv.receiverDirect(set: "antselDefault", value: "4", action: nil)
    check("options: the Antenna row is there with a selector configured", j["antenna"] != nil)
    j = srv.receiverDirect(set: "antselDefault", value: "5", action: nil)
    check("options: an antenna out of 0-4 is refused", (j["ok"] as? Bool) == false && ar.config.antselDefault == 4)
    _ = srv.receiverDirect(set: "antselHosts", value: "", action: nil)
    _ = srv.receiverDirect(set: "antselDefault", value: "0", action: nil)
}

section("WFM pilot notch and multipath equaliser")
// The cases of test/wfmMultipath.test.ts: Zenith-GE composite, left only.
do {
    let r = 912_000.0, dec = 2
    func composite(_ seconds: Double, echoDelay: Int, echoGain: Double, rot: Double) -> Data {
        let n = Int(r * seconds)
        var i = [Double](repeating: 0, count: n), q = [Double](repeating: 0, count: n)
        var ph = 0.0
        for k in 0..<n {
            let t = Double(k) / r, psi = 2 * Double.pi * 19_000 * t
            let L = sin(2 * Double.pi * 1000 * t)
            let mpx = 0.9 * (L / 2 + (L / 2) * sin(2 * psi)) + 0.1 * sin(psi)
            ph += 2 * Double.pi * 75_000 * mpx / r
            i[k] = cos(ph); q[k] = sin(ph)
        }
        var d = Data(count: n * 4)
        let c = cos(rot) * echoGain, s = sin(rot) * echoGain
        d.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            for k in 0..<n {
                var I = i[k], Q = q[k]
                if echoDelay > 0 && k >= echoDelay {
                    let ei = i[k - echoDelay], eq = q[k - echoDelay]
                    I += ei * c - eq * s; Q += ei * s + eq * c
                }
                p.storeBytes(of: Int16((6000 * I).rounded()).littleEndian, toByteOffset: k * 4, as: Int16.self)
                p.storeBytes(of: Int16((6000 * Q).rounded()).littleEndian, toByteOffset: k * 4 + 2, as: Int16.self)
            }
        }
        return d
    }
    func decode(_ iq: Data, eq: Bool) -> [Float] {
        let d = Demods()
        d.setWfmAudioBand(iqRate: r)
        d.setWfmIfBandwidth(iqRate: r, cutoffHz: 110_000)
        d.setDeemphasis(audioRate: r / Double(dec), tau: 50e-6)
        d.setWfmEqualizer(eq)
        var out = [Float]()
        var o = 0
        while o < iq.count {
            out += d.processWFMStereo(int16IQ: iq.subdata(in: o..<min(iq.count, o + 65536)), decimate: dec, gain: 2000)
            o += 65536
        }
        return out
    }
    func tone(_ x: [Float], _ ch: Int, _ hz: Double, skip: Int) -> Double {
        var re = 0.0, im = 0.0, n = 0.0
        let ar = r / Double(dec)
        for k in skip..<(x.count / 2) {
            let w = 2 * Double.pi * hz * Double(k) / ar
            re += Double(x[k * 2 + ch]) * cos(w); im -= Double(x[k * 2 + ch]) * sin(w); n += 1
        }
        return (re * re + im * im).squareRoot() / n
    }
    func chRms(_ x: [Float], _ ch: Int, skip: Int) -> Double {
        var s = 0.0, n = 0.0
        for k in skip..<(x.count / 2) { s += Double(x[k * 2 + ch]) * Double(x[k * 2 + ch]); n += 1 }
        return (s / n).squareRoot()
    }
    let skip = Int(r / Double(dec) * 0.8)
    let clean = composite(1.5, echoDelay: 0, echoGain: 0, rot: 0)
    let cOn = decode(clean, eq: true), cOff = decode(clean, eq: false)
    let prog = tone(cOn, 0, 1000, skip: skip)
    let pilotDb = 20 * log10(max(tone(cOn, 0, 19_000, skip: skip), tone(cOn, 1, 19_000, skip: skip)) / prog)
    check("WFM: 19 kHz pilot under -60 dB in the audio", pilotDb < -60, "\(pilotDb) dB")
    let sepOn = 20 * log10(prog / chRms(cOn, 1, skip: skip))
    let sepOff = 20 * log10(tone(cOff, 0, 1000, skip: skip) / chRms(cOff, 1, skip: skip))
    check("WFM equaliser leaves a clean signal as it was", sepOn > sepOff - 1.5, "on \(sepOn) off \(sepOff) dB")
    let echo = composite(1.5, echoDelay: 8, echoGain: 0.3, rot: 1.2)
    let eOn = decode(echo, eq: true), eOff = decode(echo, eq: false)
    let gainDb = 20 * log10(chRms(eOn, 1, skip: skip) / chRms(eOff, 1, skip: skip))
    let restDb = 20 * log10(chRms(eOn, 1, skip: skip) / tone(eOn, 0, 1000, skip: skip))
    check("WFM equaliser cleans the stereo an 8.8 us echo smeared", gainDb < -15 && restDb < -35,
          "right channel \(gainDb) dB vs off, \(restDb) dB under the programme")
}

section("Auto notch: the cases of test/autoNotch.test.ts")
do {
    let fs = 57_000.0
    func voice(_ n: Int, seed: Int) -> [Double] {
        var out = [Double](repeating: 0, count: n)
        var ph = 0.0, r = seed
        func rnd() -> Double { r = (r * 16807) % 2147483647; return Double(r) / 2147483647 }
        var target = 150.0, f0 = 150.0
        let step = Int((fs * 0.12).rounded())
        for i in 0..<n {
            if i % step == 0 { target = 110 + 80 * rnd() }
            f0 += (target - f0) * 0.0005
            ph += 2 * Double.pi * f0 / fs
            let syll = 0.5 + 0.5 * sin(2 * Double.pi * 4 * Double(i) / fs)
            var s = 0.0
            for h in 1...20 { s += sin(Double(h) * ph) / Double(h) }
            out[i] = 3000 * syll * s
        }
        return out
    }
    func run(_ x: [Double]) -> [Float] {
        let an = AutoNotch(); an.configure(fs: fs); an.enabled = true
        var out = [Float]()
        var o = 0
        while o < x.count {
            var part = x[o..<min(x.count, o + 4096)].map { Float($0 / 32768) }
            an.process(&part)
            out += part
            o += 4096
        }
        return out
    }
    func amp(_ x: [Float], _ hz: Double, _ from: Int, _ to: Int) -> Double {
        var re = 0.0, im = 0.0
        for i in from..<to {
            let w = 2 * Double.pi * hz * Double(i) / fs
            re += Double(x[i]) * cos(w); im -= Double(x[i]) * sin(w)
        }
        return 2 * (re * re + im * im).squareRoot() / Double(to - from)
    }
    let n4 = Int(fs * 4), n3 = Int(fs * 3)
    var whistle = voice(n4, seed: 1)
    for i in 0..<n4 { whistle[i] += 2000 * sin(2 * Double.pi * 1000 * Double(i) / fs) }
    let wIn = whistle.map { Float($0 / 32768) }, wOut = run(whistle)
    let wDb = 20 * log10(amp(wOut, 1000, Int(fs * 2), n4) / amp(wIn, 1000, Int(fs * 2), n4))
    check("auto notch takes a whistle out of speech", wDb < -25, "\(wDb) dB")
    var hum = voice(n3, seed: 7).map { 0.3 * $0 }
    let ladder: [(Double, Double)] = [(100, 1500), (200, 1000), (300, 800), (400, 600)]
    for i in 0..<n3 { for (hz, a) in ladder { hum[i] += a * sin(2 * Double.pi * hz * Double(i) / fs) } }
    let hIn = hum.map { Float($0 / 32768) }, hOut = run(hum)
    for (hz, _) in ladder {
        let d = 20 * log10(amp(hOut, hz, Int(fs * 2), n3) / amp(hIn, hz, Int(fs * 2), n3))
        check("auto notch takes out \(Int(hz)) Hz hum", d < -25, "\(d) dB")
    }
    let v = voice(n4, seed: 3)
    let vIn = v.map { Float($0 / 32768) }, vOut = run(v)
    var e = 0.0, s = 0.0
    for i in Int(fs)..<n4 { let d = Double(vOut[i] - vIn[i]); e += d * d; s += Double(vIn[i]) * Double(vIn[i]) }
    check("auto notch leaves speech alone", 10 * log10(e / s) < -30, "\(10 * log10(e / s)) dB")
}

section("Audio NR: the cases of test/ifnr.test.ts")
do {
    // The same signals, made here: speech in syllables with silent gaps, and
    // Gaussian noise. Levels in the int16 scale the plugin's tests use, /32768.
    let fs = 48_000.0, n = Int(fs * 8)
    var r = 1, ph = 0.0, target = 150.0, f0 = 150.0
    func rnd() -> Double { r = (r * 16807) % 2147483647; return Double(r) / 2147483647 }
    var v = [Double](repeating: 0, count: n)
    for i in 0..<n {
        if i % Int((fs * 0.12).rounded()) == 0 { target = 110 + 80 * rnd() }
        f0 += (target - f0) * 0.0005
        ph += 2 * Double.pi * f0 / fs
        let s4 = sin(2 * Double.pi * 2 * Double(i) / fs)
        var s = 0.0
        for h in 1...20 { s += sin(Double(h) * ph) / Double(h) }
        v[i] = 4000 * max(0, s4) * s
    }
    var q = 9
    func u() -> Double { q = (q * 48271) % 2147483647; return Double(q) / 2147483647 }
    let w = (0..<n).map { _ in 400 * (-2 * log(max(1e-12, u()))).squareRoot() * cos(2 * Double.pi * u()) }
    let lat = 2048
    let silent = { (i: Int) -> Bool in sin(2 * Double.pi * 2 * Double(i) / fs) < -0.3 }
    func rmsOf(_ x: [Double], _ from: Int, _ to: Int, _ mask: (Int) -> Bool) -> Double {
        var s = 0.0, c = 0.0
        for i in from..<to where mask(i) { s += x[i] * x[i]; c += 1 }
        return (s / max(1, c)).squareRoot()
    }
    let nr = AudioNr(); nr.configure(rate: fs)
    var y = [Float]()
    var o = 0
    while o < n {
        var part = (o..<min(n, o + 4096)).map { Float((v[$0] + w[$0]) / 32768) }
        nr.process(&part); y += part; o += 4096
    }
    let yd = y.map { Double($0) * 32768 }
    let xd = (0..<n).map { v[$0] + w[$0] }
    let from = Int(fs * 3)
    let floorDb = 20 * log10(rmsOf(yd, from, n, { $0 >= lat && silent($0 - lat) }) / rmsOf(xd, from, n, silent))
    let speechDb = 20 * log10(rmsOf(yd, from, n, { $0 >= lat && !silent($0 - lat) }) / rmsOf(v, from, n, { !silent($0) }))
    check("audio NR takes the hiss between words down", floorDb < -10, "\(floorDb) dB")
    check("audio NR keeps the words", abs(speechDb) < 2.5, "\(speechDb) dB")

    // Consonant onsets: hiss-like bursts in 2-4.5 kHz, 10 dB over the noise,
    // 100 ms every half second; the first 43 ms of each against the clean burst.
    var c = [Double](repeating: 0, count: n)
    let amp = 408 * (2.0 / 60).squareRoot()
    var starts = [Int]()
    var s0 = Int(fs)
    while s0 + Int(fs) / 10 < n {
        starts.append(s0)
        for i in 0..<Int(fs) / 10 {
            var acc = 0.0
            for h in 0..<60 { acc += sin(2 * Double.pi * (2000 + Double(h) * 2500 / 60) * Double(s0 + i) / fs + Double(h * h)) }
            c[s0 + i] = amp * acc
        }
        s0 += Int(fs) / 2
    }
    let nr2 = AudioNr(); nr2.configure(rate: fs)
    var y2 = [Float]()
    o = 0
    while o < n {
        var part = (o..<min(n, o + 4096)).map { Float((c[$0] + w[$0]) / 32768) }
        nr2.process(&part); y2 += part; o += 4096
    }
    let head = Int((fs * 0.043).rounded())
    var eo = 0.0, ec = 0.0
    for s in starts where s >= Int(fs * 3) {
        for i in s..<(s + head) { let yv = Double(y2[i + lat - 1]) * 32768; eo += yv * yv; ec += c[i] * c[i] }
    }
    let onsetDb = 10 * log10(eo / ec)
    check("audio NR lets the start of a consonant through", onsetDb > -6.5, "\(onsetDb) dB (plugin: -5.1)")
}

section("SSB AGC: the cases of test/ssbAgc.test.ts")
do {
    let iqR = 114_000.0, dec = 2, ar = iqR / Double(dec)
    func tone(_ a: Double) -> Data {
        let n = Int(iqR * 1.2)
        var d = Data(count: n * 4)
        var r = 5
        func u() -> Double { r = (r * 48271) % 2147483647; return Double(r) / 2147483647 - 0.5 }
        d.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            for i in 0..<n {
                let w = 2 * Double.pi * 1000 * Double(i) / iqR
                p.storeBytes(of: Int16((a * cos(w) + 20 * u()).rounded()).littleEndian, toByteOffset: i * 4, as: Int16.self)
                p.storeBytes(of: Int16((a * sin(w) + 20 * u()).rounded()).littleEndian, toByteOffset: i * 4 + 2, as: Int16.self)
            }
        }
        return d
    }
    func level(_ agc: Bool, _ a: Double) -> (rms: Double, peak: Double) {
        let d = Demods()
        d.setupSSB(iqRate: iqR, audioRate: ar, offsetHz: 1200)
        d.setSsbAgc(agc, audioRate: ar)
        let o = d.processSSB(int16IQ: tone(a), decimate: dec, upperSideband: true, gain: OutputScale.ssb)
        var s = 0.0, c = 0.0, pk = 0.0
        for i in Int(ar * 0.6)..<o.count { s += Double(o[i]) * Double(o[i]); c += 1; pk = max(pk, abs(Double(o[i]))) }
        return ((s / c).squareRoot(), pk)
    }
    let w = level(true, 300), st = level(true, 12_000)
    check("SSB AGC brings weak and strong to one level", abs(20 * log10(st.rms / w.rms)) < 1.5,
          "\(20 * log10(st.rms / w.rms)) dB")
    check("SSB AGC keeps a strong station off the rail", level(true, 16_000).peak < 32767.0 / 32768)
}

section("the volume leaves the detectors alone")
do {
    // A rebuild resets every detector and filter, which is a click and a gap
    // in the audio. The volume and the mute went through `config`'s didSet and
    // caused one per change: a drag along the bar was a run of them.
    let rate = 228_000.0
    let iq = makeIQ(rate: rate, count: Int(rate * 0.2), deviationHz: 40_000) { t in
        sin(2 * Double.pi * 1000 * t)
    }
    func run(touchLevel: Bool) -> (rebuilds: Int, second: [Float]) {
        let lr = LocalRadio()
        lr.mode = 1
        _ = lr.demodulateForTesting(iq, iqRate: UInt32(rate))
        let before = lr.demodRebuilds
        if touchLevel {
            for v in stride(from: 0.9, through: 0.1, by: -0.1) { lr.volume = v }
            lr.muted = true
            lr.muted = false
        }
        // The seam runs on the receiver's queue, behind anything the setters
        // posted there, and rebuilds once itself.
        let second = lr.demodulateForTesting(iq, iqRate: UInt32(rate))
        return (lr.demodRebuilds - before, second)
    }
    let plain = run(touchLevel: false), touched = run(touchLevel: true)
    check("a volume or mute change rebuilds nothing", touched.rebuilds == plain.rebuilds,
          "\(touched.rebuilds) rebuilds against \(plain.rebuilds)")
    check("and the demodulated audio is the same", touched.second == plain.second)

    // A setting the detectors do read still gets through.
    let lr = LocalRadio()
    lr.mode = 1
    _ = lr.demodulateForTesting(iq, iqRate: UInt32(rate))
    let before = lr.demodRebuilds
    var c = lr.config
    c.fmLowPass.toggle()
    lr.config = c
    _ = lr.demodulateForTesting(iq, iqRate: UInt32(rate))
    check("a filter setting still rebuilds", lr.demodRebuilds - before == 2,
          "\(lr.demodRebuilds - before)")
}

print("\n\(checks - failures)/\(checks) passed")
if failures > 0 {
    print("\(failures) FAILED")
    exit(1)
}
print("all green")
