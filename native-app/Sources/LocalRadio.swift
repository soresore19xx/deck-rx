import Foundation

/// The app's own receiver: SpyServer in, spectrum frames out.
///
/// Phase 1 of docs/standalone-app-port.md. This is the spectrum path only —
/// no demodulation, no audio. It exists so the app can draw a live spectrum
/// with the plugin stopped, and so the FFT size stops being capped by what a
/// 200x100 LCD needed.
///
/// Emits `SpectrumFeed.Frame`, the same shape the plugin's socket delivers, so
/// the view does not know or care which source it is looking at. That is what
/// makes the two comparable side by side while both exist.
final class LocalRadio {

    /// The IQ source in force. A `SpyClient` unless the config asks for the
    /// USB device, and swapped in `openConnection` rather than at construction
    /// so the setting can be changed without a relaunch.
    private var client: IQSource = SpyClient()
    /// `client` for the diagnostics timer, which runs on `auxQueue` while
    /// `client` is replaced on the main thread. Set with it, under the lock.
    private var diagClient: IQSource?
    private let diagClientLock = NSLock()
    private var fft: FFTPipeline?
    private let am = AMDemod()
    private let other = Demods()
    /// Steady tones out of AM and USB/LSB (spyService.ts, the same switch).
    private let autoNotch = AutoNotch()
    /// Then the hiss, AM / USB / LSB / CW (spyService.ts, after the notch).
    private let audioNr = AudioNr()
    private var audioNrOn = false
    private let sink = AudioSink()
    private let leveler = OutputLeveler()
    /// Output is silenced until this instant. The plugin keeps the same window
    /// (spyService.ts:362) and opens it around anything that steps the signal —
    /// a gain change, a retune, a mode change — because the step itself is
    /// louder than the programme. Nothing here had it.
    private var muteUntil = Date.distantPast
    /// The pending gain apply, so a run of taps becomes one apply.
    private var gainApply: DispatchWorkItem?

    // Automatic per-station gain (GainSearch.swift; spyService.ts runGainSearch).
    /// The gain in force for this station when it is not the band's: the one
    /// the search chose, the one saved for it, or one turned by hand with auto
    /// gain on. Never written into `config`, which would file it as the band's.
    /// Main thread.
    private(set) var stationGain: UInt32?
    /// Bumped by every landing and every hand-set gain; a search that sees it
    /// move stops. Read across threads, so under `gainLock`.
    private var gainToken = 0
    private var gainDwell: DispatchWorkItem?
    private let gainQueue = DispatchQueue(label: "deck-rx.localradio.gainsearch", qos: .utility)
    private let gainLock = NSLock()
    /// The gain index last sent to the server, by anyone (gainLock).
    private var lastSentGain: UInt32?
    /// Whole-band power of the newest packet and when it arrived (gainLock).
    private var packetPowerDb = -120.0
    private var packetPowerAt = Date.distantPast
    /// Sees every packet while a search measures (gainLock).
    private var gainTap: ((Data) -> Void)?
    /// WFM's quiet sums over the step gain search is measuring (Demods.wfmQuietSum).
    private var quietAcc: (quiet: Double, total: Double)?
    /// The last search, as the log line has it, for /autogain.
    private(set) var lastGainSearch = ""
    /// The spectrum stands still while a search steps the gain, and until the
    /// chosen gain has reached the IQ (gainLock). Each test step moves the
    /// whole trace by its gain, so drawn live the display swung up and down
    /// through every step (user, 2026-10-10). spyService.ts spectrumHeld().
    private var gainSearching = false
    private var spectrumHoldEnd = Date.distantPast
    let gainMemory = GainMemory.shared

    /// Longest gap between two IQ packets in the last ten seconds, in ms.
    ///
    /// This is what separates the two causes of an output underrun. IQ arrives
    /// continuously while the stream runs, so a large gap means the samples
    /// were late — the network or the server. A small gap with drops climbing
    /// means they arrived on time and this end could not keep up. Without it,
    /// "the audio breaks up" is a description that fits both.
    private(set) var maxPacketGapMs: Double = 0
    private var lastPacketAt = Date.distantPast
    private var gapWindowStart = Date.distantPast
    private let iqnr = IqNr()
    /// Fax capture. Its own shifter rather than the audio path's: `IQShift` is
    /// phase-continuous, so running one instance twice per packet would advance
    /// its phase twice and tear the audio. Two consumers, two oscillators.
    private var faxShifter = IQShift()
    private var faxBuffer: Data?
    private var faxWantBytes = 0
    private var faxDone: ((WefaxImage?) -> Void)?
    /// 0...1 while a capture runs, nil when idle. Read from any thread.
    private(set) var faxProgress: Double?
#if DRM_ENABLED
    /// The DRM decoder, when one is running. Its own resampler carries its own
    /// oscillator, for the same reason the fax capture does.
    let drm = DrmSession()
#endif
    /// Persisted settings. The app owns this; the plugin's config seeds it on a
    /// first run and is never written back to.
    var config = RadioConfig.load() {
        didSet { applyConfig(changedFrom: oldValue) }
    }
    /// Audio only, and at a priority that says so. Demodulating a packet and
    /// handing it to the sink is the one thing here with a deadline.
    private let queue = DispatchQueue(label: "deck-rx.localradio", qos: .userInitiated)
    /// The spectrum and the meters. Both were on the audio queue, which meant
    /// every packet paid for a 456 kHz RMS pass and a `Data` head-removal
    /// before the next one could be demodulated, and the 30 Hz FFT could land
    /// between a packet and its audio. None of that has a deadline; audio does.
    private let auxQueue = DispatchQueue(label: "deck-rx.localradio.display", qos: .utility)

    private(set) var isConnected = false
    /// Signal meters, measured from the IQ the demodulator just saw. dBFS
    /// against int16 full scale, so they read the same as the plugin's.
    /// SpyServer takes several clients at once, but only the first one may
    /// steer the device. A later client's retune is accepted and ignored — no
    /// error, no reply, the frequency simply does not move. Reported so the
    /// window can say so instead of looking broken.
    private(set) var canControl = true
    /// Where this receiver has been *told* to be, which is not always where it
    /// is: while another client owns the device our retunes are dropped and the
    /// readout follows the device instead. Kept so that the moment control
    /// arrives we can go where we were always meant to be, rather than sitting
    /// on someone else's frequency until a human notices.
    private var wantedFrequency: UInt32 = 0
    /// What the server says the device is actually tuned to. When we cannot
    /// control it, this is where the radio really is, and the frequency we
    /// asked for is fiction.
    private(set) var deviceFreq: UInt32 = 0
    private(set) var rssiDbfs: Double = -120
    private(set) var snrDb: Double = 0
    private(set) var lastError: String?
    private(set) var deviceInfo: SpyClient.DeviceInfo?
    /// Which entry in `config.devices` the settings in force belong to. Set on
    /// connect, cleared on disconnect, so nothing is filed under the wrong
    /// receiver while the app sits unconnected.
    private(set) var activeDeviceKey: String?
    /// Guards the `config.devices` write in applyConfig against the `didSet`
    /// that write itself fires.
    private var isCapturingProfile = false

    var onFrame: ((SpectrumFeed.Frame) -> Void)?
    var onState: (() -> Void)?

    // Settings the caller drives. All three live in the config: they are
    // ridden constantly and were rebuilt from scratch on every launch, which is
    // the same reason the dB window is kept.
    /// The size the display asks for while the setting says auto. Not
    /// persisted: it follows the zoom, and the zoom is persisted already.
    ///
    /// Zooming does not add bins — it shows fewer of them across the same
    /// width — so past a few times magnification the trace runs out of them and
    /// the drawing interpolates, which is what reads as a coarse, stepped
    /// waveform. Frame smoothing cannot help with that: it averages in time,
    /// and this is a shortage in frequency.
    var autoFftSize = 4096 {
        didSet { if config.spectrumFftSize == 0 { syncPipeline() } }
    }

    /// 0 in the setting means auto; anything else is the size the user pinned.
    var fftSize: Int {
        get { config.spectrumFftSize > 0 ? config.spectrumFftSize : autoFftSize }
        set {
            guard newValue != config.spectrumFftSize else { return }
            config.spectrumFftSize = newValue
            config.save()
            syncPipeline()
        }
    }

    /// One place decides what the transform's size actually is, so the auto
    /// path and the pinned path cannot disagree about it.
    private var pipelineSize = 0
    private func syncPipeline() {
        let want = fftSize
        guard want != pipelineSize else { return }
        pipelineSize = want
        auxQueue.async { self.fft = FFTPipeline(want) }
    }
    /// Restarted on a change, or the new rate would not arrive until the next
    /// connection: the timer's period is read when it is scheduled. That is
    /// what made the Mac's RATE dropdown look inert.
    var fps: Int {
        get { config.spectrumFps }
        set {
            let v = max(1, min(120, newValue))
            guard v != config.spectrumFps else { return }
            config.spectrumFps = v
            config.save()
            // On the queue that owns the timer, so a rate change during a
            // connect cannot leave two of them running.
            if isConnected { auxQueue.async { self.startFrameTimer() } }
        }
    }
    /// Frame-to-frame averaging as SDR++ states it: a *speed*, where larger
    /// follows the trace faster and therefore smooths less. Clamped the way the
    /// plugin clamps it (spectrumFeed.ts:75).
    var smoothSpeed: Double {
        get { config.spectrumSmoothSpeed }
        set {
            let v = min(1000, max(1, newValue))
            guard v != config.spectrumSmoothSpeed else { return }
            config.spectrumSmoothSpeed = v
            config.save()
        }
    }

    /// The coefficient the transform actually applies, normalised by the frame
    /// rate — spectrumFeed.ts:172, exactly. Normalising is the part that
    /// matters: it keeps the averaging window fixed in seconds, so changing the
    /// rate changes how often the trace is drawn, not how smooth it is.
    private var smoothAlpha: Float {
        Float(min(1, smoothSpeed / (Double(max(1, fps)) * 10)))
    }

    /// How far behind the live IQ the spectrum is drawn, in seconds.
    ///
    /// The sound being heard left the demodulator a ring's depth ago, while the
    /// transform has always been taken over the newest samples in hand — so a
    /// signal appeared on the waterfall a fifth of a second before it could be
    /// heard, and on Bluetooth headphones rather longer. Drawing the instant
    /// the speaker is playing means transforming samples that old instead.
    ///
    /// Smoothed, because the ring's depth breathes around its target and a
    /// display whose time axis jittered with it would be worse than one that is
    /// honestly early. Zero when there is no audio to be late for.
    private(set) var displayDelaySeconds: Double = 0
    /// Offset from the device's MinimumIQDecimation, matching SDR++'s srId.
    /// 1 puts an Airspy HF+ at about 456 kHz, which is the plugin's default and
    /// the reason far-adjacent FM stations stopped aliasing into baseband.
    var decimationOffset: UInt32 { config.iqDecimation }
    /// The device's own ceiling, and the gain index in force for each demod
    /// family. Resolved the way the plugin resolves it (spyService.ts:469-472):
    /// the stored index when there is one, the device's maximum when there is
    /// not, clamped to that maximum either way. 8 stands in until the first
    /// DeviceInfo arrives — the ceiling both options panels are built around.
    var maxGainIndex: UInt32 { deviceInfo?.maxGainIndex ?? 8 }

    /// What the header calls the thing on the other end: the kind of link and
    /// the receiver behind it. A SpyServer reports the receiver's type; an
    /// RTL-SDR is as far as it goes (it does not say which dongle).
    var deviceLabel: String {
        guard let info = deviceInfo else { return "" }
        if config.source == "usb" { return "Airspy HF+ (USB)" }
        if config.source == "rtltcp" { return "rtl_tcp (RTL-SDR)" }
        if config.source == "rtlusb" { return "RTL-SDR (USB)" }
        // By name. A SpyServer says what it is serving in its device info;
        // shown as "type 3" it took knowing the protocol to tell the HF+'s
        // server from the V4's (user, 2026-11-15).
        return "SpyServer · \(Self.deviceName(type: info.deviceType))"
    }
    /// The receiver behind a link, by the type number the server reports.
    static func deviceName(type: UInt32) -> String {
        switch SpyClient.DeviceType(rawValue: type) {
        case .airspyOne: return "Airspy"
        case .airspyHF:  return "Airspy HF+"
        case .rtlsdr:    return "RTL-SDR"
        case nil:        return "type \(type)"
        }
    }
    var amGainIndex: UInt32 { min(config.amGain ?? maxGainIndex, maxGainIndex) }
    var fmGainIndex: UInt32 { min(config.fmGain ?? maxGainIndex, maxGainIndex) }
    /// What the server is told to use. AM is the split, exactly as
    /// spyService.ts:1214 draws it — every other mode takes the FM value.
    var gain: UInt32 { stationGain.map { min($0, maxGainIndex) } ?? (mode == 2 ? amGainIndex : fmGainIndex) }
    /// How the IQ becomes a channel and the channel becomes audio, derived
    /// from the IQ rate, the mode and its bandwidth (ChannelPlan in
    /// Demods.swift has why). `config.audioDecimate` is still read from and
    /// written to the file, for the plugin's sake, and no longer decides
    /// anything here: a stored divisor was a guess made for one IQ rate.
    private(set) var plan = ChannelPlan(decimation: 1, channelRate: 0, passHz: 0, protectHz: 0, audioDecimation: 1)
    private let channel = Channelizer()
    /// Channel samples per audio sample.
    var audioDecimate: Int { plan.audioDecimation }

    var bandwidthHz: Double { config.bandwidth(for: mode) }
    /// Demod mode. The numbering is not ours to choose: SDR++ assigns it, the
    /// plugin follows it, and it travels inside every preset and bookmark —
    /// `MODE_NAMES` in Receiver.swift is the same list.
    ///   0 NFM, 1 WFM, 2 AM, 3 DSB, 4 USB, 5 CW, 6 LSB, 7 RAW
    var mode: Int = 2 {
        // Persisted so the app comes back where it was left, not where the
        // plugin last happened to be.
        didSet {
            guard mode != oldValue else { return }
            config.mode = mode
            config.save()
#if AIRSPYHF_PATCHED
            // The HF+'s zero-IF IQ correction is heard as noise on broadcast
            // FM (rtlusb/airspyhf.patch); it stays on for everything else,
            // where it keeps strong stations' images down. A switch inside
            // the library, so it applies whichever rate the device runs at.
            // The same switch has the library remove the HF+'s constant
            // offset slowly instead (rtlusb/deckrx_dc.h): the correction was
            // the only thing taking it out at 912 kHz, and nothing took it
            // out at the low-IF rates.
            AirspyDevice.skipIqCorrection(mode == 1)
#endif
            // spyService.ts:1135 and :1168. Crossing the AM boundary changes
            // the gain the server is holding as well as the detector, and that
            // transient is the loudest in the system.
            let crossesAM = (mode == 2) != (oldValue == 2)
            muteUntil = max(muteUntil, Date().addingTimeInterval(crossesAM ? 0.25 : 0.1))
            // A wider passband may no longer fit where the narrow one did —
            // AM at +180 kHz has room that WFM does not. Re-tuning to where we
            // already are recentres the device when that happens, and does
            // nothing when it does not.
            if abs(vfoOffsetHz) > maxVfoOffsetHz { setFrequency(frequency) }
            queue.async {
                self.configureDemods()
                // Crossing the boundary changes which of the two gain indices
                // is in force, so the server has to be told
                // (spyService.ts:1164). Without this the AM value stayed on
                // the device through an FM session and back. On the queue, as
                // applyConfig sends it: it resets both demodulators.
                if crossesAM { self.sendGain() }
                self.applyNrMode()
                // Channel count is a property of the graph, so a mode change
                // that crosses mono/stereo has to rebuild it.
                if self.audioEnabled { self.restartAudio() }
            }
            restartIfRateChanged()
            onGainLanding("mode")
        }
    }

    /// The IQ rate is resolved per mode (WFM needs 200 kS/s, the rest 96), but
    /// only in `start(with:)`. A connection that came up in AM kept the AM rate
    /// through a switch to WFM: on the V4 that is 150 kS/s, too narrow for a
    /// broadcast FM signal, and it was heard as a harsh buzz whatever the gain
    /// (2026-09-24, iPad). Restart the stream when the mode now wants a
    /// different rate (spyService.ts restartIfRateChanged). Streaming is
    /// stopped first: servers have been seen to ignore a decimation sent while
    /// they stream.
    /// rtl_tcp and the USB dongle carry no serial, so one key covers both —
    /// and the SpyServer that serves the same V4 (RtlTcpTests checks it).
    static let rtlProfileKey = RadioConfig.deviceKey(type: SpyClient.DeviceType.rtlsdr.rawValue,
                                                     serial: 0)

    /// The IQ menu for the receiver connected now; empty without one.
    var iqChoices: [IqChoice] {
        guard let info = deviceInfo else { return [] }
        return IqChoice.list(topRate: info.maxSampleRate >> info.minIQDecimation,
                             decimationStages: info.decimationStages,
                             anyRate: RadioConfig.takesAnyRate(config.source))
    }

    /// Take a line of the IQ menu. Filed under the receiver's own profile as
    /// well as the top level: the profile is what the resolver reads first,
    /// so a pick made with the link down was otherwise lost on the connect.
    /// The rate is fixed when a stream starts, hence the reconnect. The
    /// demodulators' own rate does not follow it: ChannelPlan derives that
    /// from the mode, whatever the IQ width.
    func chooseIq(_ c: IqChoice) {
        var cfg = config
        cfg.iqDecimation = c.stage
        if let base = c.rtlBase { cfg.rtlSampleRate = base }
        let key = activeDeviceKey ?? (RadioConfig.takesAnyRate(cfg.source) ? Self.rtlProfileKey : nil)
        if let key, cfg.devices[key] != nil {
            cfg.devices[key]?.iqDecimation = c.stage
            if let base = c.rtlBase { cfg.devices[key]?.rtlSampleRate = base }
        }
        config = cfg
        config.save()
        if isConnected { disconnect(); connect() }
    }

    private func restartIfRateChanged() {
        guard isConnected, let info = deviceInfo else { return }
        let want = DeviceSettingsResolver.resolve(info: info, config: config,
                                                  mode: mode, freqHz: Double(frequency))
        guard want.iqRate != iqRate else { return }
        client.stopStreaming()
        start(with: info)
    }
    var audioEnabled = false {
        didSet { if !audioEnabled { sink.stop() } else { restartAudio() } }
    }
    /// Master trim on top of the per-mode makeup, matching cfg.audioGain.
    var audioGain: Double { config.audioGain }
    /// IF noise reduction, FM modes only. Off by default, as on the deck.
    var iqNrEnabled = false { didSet { queue.async { self.applyNrMode() } } }
    /// Adaptive output AGC. Off by default: the static per-mode makeup is the
    /// leveller, and this one's level-riding is audible.
    var levelingEnabled: Bool {
        get { leveler.config.enabled }
        set {
            leveler.config.enabled = newValue
            if !newValue { leveler.reset() }
            config.levelingEnabled = newValue
            config.save()
        }
    }
    var volume: Double {
        get { sink.volume }
        set { sink.volume = newValue; config.volume = newValue; saveLevelSoon() }
    }
    var muted: Bool {
        get { sink.muted }
        set { sink.muted = newValue; config.muted = newValue; saveLevelSoon() }
    }
    /// The level takes effect at once and reaches the disk 300 ms after the
    /// last change, as in the plugin (docs/architecture.md, "Volume"). A drag
    /// along the bar is a setter call per mouse event, and each one used to
    /// encode the whole config and rewrite the file.
    /// Counts the changes, so only the timer of the last one writes. The
    /// setters are reached from the window and from the control server's
    /// queue (the knob), hence the lock.
    private var levelSaveSeq = 0
    private var levelSavePending = false
    private let levelSaveLock = NSLock()
    private func saveLevelSoon() {
        levelSaveLock.lock()
        levelSaveSeq += 1
        levelSavePending = true
        let seq = levelSaveSeq
        levelSaveLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.levelSaveLock.lock()
            let due = self.levelSavePending && self.levelSaveSeq == seq
            if due { self.levelSavePending = false }
            self.levelSaveLock.unlock()
            if due { self.config.save() }
        }
    }
    /// Writes a level change still waiting out its 300 ms. For a quit.
    private func flushLevelSave() {
        levelSaveLock.lock()
        let due = levelSavePending
        levelSavePending = false
        levelSaveLock.unlock()
        if due { config.save() }
    }
    private(set) var audioRate: Double = 0

    /// Tune step for tick-based control. Follows the mode so a knob click
    /// means the same thing it does on the deck.
    var tuneStepHz: Double { config.step(for: mode, hz: Double(frequency)) }

    /// Remember the step against the band it was chosen in, the way the plugin
    /// does on a band crossing (spyService.ts:1091), so moving away and back
    /// returns the step the user set there.
    func setTuneStep(_ hz: Double) {
        guard hz > 0 else { return }
        config.tuneStepByMode[RadioConfig.stepKey(mode: mode, hz: Double(frequency))] = hz
        config.tuneStepHz = hz
        config.save()
    }
    private(set) var frequency: UInt32 = 1_134_000

    /// Where the *device* is tuned, which stops being the same thing as
    /// `frequency` as soon as the demodulator moves inside the window. Keeping
    /// the device still is the whole point: the spectrum is drawn around this,
    /// so a tune that moves it makes the display jump, and a display that jumps
    /// on every tune cannot be aimed with.
    private(set) var deviceCenterHz: UInt32 = 1_134_000
    /// The demodulator's offset from that centre, in Hz. Zero on the Mac unless
    /// something tunes inside the window, and the signal path is bit-identical
    /// to before while it is zero.
    private(set) var vfoOffsetHz: Double = 0
    private var shifter = IQShift()
    /// Where a SpyServer will accept an IQ centre for the current stream, or
    /// nil when nothing is known or the source is not a SpyServer. See
    /// `iqCenterRange`.
    private var iqCenterLimits: ClosedRange<UInt32>?

    /// How far from the centre the demodulator may sit.
    ///
    /// The decimated stream is not flat to its own edges — the server's
    /// half-band chain rolls off before them — so the outer 8% at each end is
    /// left alone, and the passband has to fit inside what is left. On an
    /// Airspy HF+ at 456 kHz that is ±187 kHz for a 9 kHz AM channel and
    /// ±116 kHz for a 150 kHz FM one. Past it the device retunes and the
    /// window moves once, which is what moving it is for.
    var maxVfoOffsetHz: Double { max(0, Double(iqRate) * 0.42 - bandwidthHz / 2) }

    /// Whether an arriving sync means "go where you were told".
    ///
    /// Control arriving is that moment. SpyServer gives it to the first client
    /// and promotes whoever is left when that one goes, so this happens on its
    /// own — no reconnect, no human. Without acting on it the app keeps its own
    /// idea of the frequency, can finally act on it, and never does: it sits
    /// demodulating the piece of band the departed client left behind, which
    /// looks and sounds exactly like a receiver that has stopped working. That
    /// is what "FM stopped receiving" turned out to be, with nothing in the
    /// window to say so.
    ///
    /// Only on the edge, and only when the device is somewhere else: holding
    /// control and already being there is the ordinary case and must not
    /// re-issue anything.
    static func shouldReclaim(was: Bool, now: Bool, wanted: UInt32, deviceFreq: UInt32) -> Bool {
        !was && now && wanted > 0 && wanted != deviceFreq
    }

    /// Where a target leaves the demodulator, or nil when the device has to
    /// move to reach it. Pure, so the policy can be tested without a receiver:
    /// it is the difference between "the display holds still" and "the display
    /// jumps", and getting it wrong is invisible until someone is aiming.
    ///
    /// `recenter` is the caller saying the display is meant to arrive as well.
    /// A preset or a band button is "take me to this station", and answering it
    /// inside the window leaves the spectrum parked wherever it was last left
    /// while the marker walks off towards the edge — which reads as a display
    /// that has stopped following the receiver.
    static func vfoOffset(target: Double, center: Double, maxOffset: Double,
                          recenter: Bool = false) -> Double? {
        guard !recenter else { return nil }
        let offset = target - center
        return abs(offset) <= maxOffset ? offset : nil
    }

    /// The IQ centres a SpyServer accepts at a decimation stage.
    ///
    /// The server keeps the whole window inside [minFrequency, maxFrequency],
    /// so the centre is held half a window in from each end, and a request
    /// outside that is dropped without a word — the stream stays wherever it
    /// was. On the V4 with `minimum_frequency = 500000` the lowest centre at
    /// 300 kS/s was 625 kHz, so 594 kHz played whatever had been tuned before
    /// (2026-09-26, the same audio on 594 and 810). The window is the device
    /// bandwidth halved per stage: measured 625000 with a 500 kHz minimum and
    /// 125000 with 0, both at stage 3 of a 2 MHz device.
    static func iqCenterRange(minFrequency: UInt32, maxFrequency: UInt32,
                              maxBandwidth: UInt32, decStage: UInt32) -> ClosedRange<UInt32>? {
        let half = (decStage < 32 ? maxBandwidth >> decStage : 0) / 2
        let lo = UInt64(minFrequency) + UInt64(half)
        guard maxFrequency > half, UInt64(maxFrequency - half) > lo else { return nil }
        return UInt32(lo)...(maxFrequency - half)
    }

    /// Where the device centre goes for `target`, and what is actually heard.
    ///
    /// The centre is the target pulled into `limits`; the demodulator makes up
    /// the difference with its offset. A target further out than the offset
    /// can reach is heard at the nearest point it can, which the caller shows
    /// instead of the frequency it was asked for.
    static func placement(target: UInt32, limits: ClosedRange<UInt32>?,
                          maxOffset: Double) -> (center: UInt32, listen: UInt32) {
        guard let r = limits else { return (target, target) }
        let center = Swift.min(Swift.max(target, r.lowerBound), r.upperBound)
        let offset = Swift.max(-maxOffset, Swift.min(maxOffset, Double(target) - Double(center)))
        return (center, UInt32(Swift.max(0, (Double(center) + offset).rounded())))
    }
    private(set) var iqRate: UInt32 = 0
    var iqRateHz: UInt32 { iqRate }
    private var seq: UInt32 = 0

    /// Rolling IQ, trimmed to what the current FFT needs. Frames are built on a
    /// timer rather than per packet: packet size is the server's business, and
    /// tying the frame rate to it would make fps meaningless.
    private var iq = Data()
    private var frameTimer: DispatchSourceTimer?

    /// Reconnect state. A receiver that drops off the air and stays off is
    /// worse than one that never started: the window keeps showing the last
    /// frequency and nothing says the link is gone.
    private(set) var wantConnection = false
    private var reconnectTimer: DispatchSourceTimer?
    private var reconnectDelay: TimeInterval = 1
    private static let reconnectMax: TimeInterval = 30
    /// Armed when the socket opens, cancelled when DEVICE_INFO arrives. See
    /// `armHandshakeWatchdog`.
    private var handshakeTimer: DispatchSourceTimer?

    // MARK: control

    /// Connects using the persisted server address unless one is given. The
    /// app is meant to work with no plugin present, so the config is the source
    /// of truth for where the receiver is.
    func connect(host: String? = nil, port: UInt16? = nil, frequency freq: UInt32? = nil) {
        let host = host ?? config.host
        let port = port ?? UInt16(clamping: config.port)
        frequency = freq ?? UInt32(max(0, config.frequencyHz))
        wantedFrequency = frequency
        deviceCenterHz = frequency
        vfoOffsetHz = 0
        sink.volume = config.volume
        sink.muted = config.muted
        leveler.config.enabled = config.levelingEnabled
        iqNrEnabled = config.fmIfnr
        connectHost = host
        connectPort = port
        wantConnection = true
        reconnectDelay = 1
        openConnection()
    }

    private var connectHost = ""
    private var connectPort: UInt16 = 8888
    /// Whether the RtlTcpClient in place reads the USB driver rather than a socket.
    private var rtlClientIsUsb = false

    /// Puts the source the config asks for in place. Called on every connection
    /// attempt, so changing the setting takes effect on the next dial rather
    /// than on the next launch — and a reconnect after an unplug re-opens the
    /// device through the same path a first connection takes.
    ///
    /// Without the USB source compiled in, the setting is accepted and ignored:
    /// a config shared with a machine that has the library says "usb" on one
    /// that does not, and a receiver that refuses to start over a spelling is
    /// worse than one that connects to the server it also knows about.
    private func selectSource() {
        // rtl_tcp is a second network protocol, not a device on this machine,
        // so it needs no library and is in every build (src/iqClient.ts's
        // `source: 'rtltcp'`, the same spelling the plugin writes).
        // The two RTL-SDR sources share one client and differ in what it reads
        // from, so switching between them has to replace it too.
        if config.source == "rtltcp" || config.source == "rtlusb" {
            let usb = config.source == "rtlusb"
            if !(client is RtlTcpClient) || usb != rtlClientIsUsb {
#if RTLUSB_ENABLED
                replaceClient(with: usb ? RtlTcpClient(link: { RtlUsbLink() }) : RtlTcpClient())
#else
                if usb, lastError == nil {
                    lastError = "built without the RTL-SDR USB driver - using RTL-TCP"
                }
                replaceClient(with: RtlTcpClient())
#endif
                rtlClientIsUsb = usb
            }
            return
        }
        if client is RtlTcpClient { replaceClient(with: SpyClient()) }
        let wantDevice = config.source == "usb"
#if AIRSPYHF_ENABLED
        if wantDevice, !(client is AirspyDevice) {
            replaceClient(with: AirspyDevice())
        } else if !wantDevice, !(client is SpyClient) {
            replaceClient(with: SpyClient())
        }
#else
        if wantDevice, lastError == nil {
            lastError = "built without USB device support - using the server"
        }
#endif
    }

    /// Retire the source in force and put `new` in its place. The old one is
    /// deafened before it is closed: its queue can still hand up a packet, a
    /// sync or a disconnect after this returns — the rtl_tcp client's pacer
    /// holds up to half a second of IQ — and those belong to a connection that
    /// no longer describes the receiver. A late disconnect from it would even
    /// start a reconnect of the new one.
    private func replaceClient(with new: IQSource) {
        let old = client
        old.onIQ = nil
        old.onSync = nil
        old.onDeviceInfo = nil
        old.onDisconnect = nil
        old.onError = nil
        old.disconnect()
        client = new
        diagClientLock.lock(); diagClient = new; diagClientLock.unlock()
    }

    /// The connection attempt itself, separated from `connect` so a retry does
    /// not re-run the setup — and so the address it dials is the one recorded,
    /// not whatever the config says now.
    private func openConnection() {
        let host = connectHost
        let port = connectPort
        // The error is NOT cleared here. Each retry used to blank it, so a
        // receiver that had been failing for an hour showed nothing at all
        // between attempts. It clears when a connection actually succeeds.
        pipelineSize = 0
        syncPipeline()
        selectSource()
        // The rate the handshake will report as the maximum, so the resolver
        // halves from the one chosen. Before `open`: the header is answered
        // from it.
        if let rtl = client as? RtlTcpClient {
            rtl.baseRate = config.devices[Self.rtlProfileKey]?.rtlSampleRate ?? config.rtlSampleRate
        }

        client.onDeviceInfo = { [weak self] info in
            guard let self else { return }
            // Cancelled here rather than at the end of `start`, which sends a
            // handful of settings before it sets `isConnected`. Cancelling there
            // left a window where the watchdog could fire on a handshake that
            // had in fact arrived, and tear down a connection that was coming
            // up. That is not theoretical: it is what happened on 2026-09-11.
            self.handshakeTimer?.cancel(); self.handshakeTimer = nil
            self.start(with: info)
        }
        client.onIQ = { [weak self] pkt in self?.absorb(pkt) }
        client.onSync = { [weak self] sync in
            guard let self else { return }
            let was = self.canControl
            self.canControl = sync.canControl
            self.deviceFreq = sync.iqCenterFreq
            // Follow the device when we cannot steer it, or the readout claims
            // a frequency the receiver is not on.
            if !sync.canControl, sync.iqCenterFreq > 0, self.frequency != sync.iqCenterFreq {
                self.frequency = sync.iqCenterFreq
                // Someone else's centre, so there is no offset to hold either.
                self.deviceCenterHz = sync.iqCenterFreq
                self.setVfo(0)
            }
            if Self.shouldReclaim(was: was, now: sync.canControl,
                                  wanted: self.wantedFrequency,
                                  deviceFreq: sync.iqCenterFreq) {
                self.setFrequency(self.wantedFrequency, recenter: true)
            }
            if was != sync.canControl { DispatchQueue.main.async { self.onState?() } }
        }
        client.onDisconnect = { [weak self] in
            guard let self else { return }
            self.isConnected = false
            self.stopFrameTimer()
            DispatchQueue.main.async { self.onState?() }
            self.scheduleReconnect()
        }
        client.onError = { [weak self] e in
            guard let self else { return }
            self.lastError = e.localizedDescription
            DispatchQueue.main.async { self.onState?() }
        }

        client.open(host: host, port: port) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                self.lastError = e.localizedDescription
                self.isConnected = false
                DispatchQueue.main.async { self.onState?() }
                self.scheduleReconnect()
            case .success:
                self.armHandshakeWatchdog(host: host, port: port)
            }
        }
    }

    /// A socket that opens and then says nothing is not a SpyServer, and until
    /// this existed it looked exactly like a server that was down: the retry
    /// loop overwrote whatever had been reported with "reconnecting...", and the
    /// window sat there indefinitely.
    ///
    /// That is not hypothetical. On 2026-09-10 a config lost its host, fell back
    /// to the loopback default, and reached the nginx this machine runs on 8888.
    /// The TCP connect succeeded, no DEVICE_INFO ever came, and the app reported
    /// nothing but that it was reconnecting — to an address the user had not
    /// chosen and could not see was wrong.
    ///
    /// `isConnected` is only set once DEVICE_INFO has been decoded, so it is the
    /// flag to test. Ten seconds, not five: the server is a Pi, and five put the
    /// timeout close enough to a real handshake to fire on one.
    ///
    /// The teardown owns every piece of state itself, because `client.disconnect`
    /// is the *intentional* close — it suppresses `onDisconnect`, which is where
    /// `isConnected` would otherwise be cleared and the retry scheduled. Calling
    /// it without doing that work left the app claiming a connection it did not
    /// have, with no socket and no retry: the window kept the last station name
    /// and meters, POWER saw `isConnected` and turned the audio off instead of
    /// reconnecting, and the app went quiet with a 54 dB signal on the screen.
    private func armHandshakeWatchdog(host: String, port: UInt16) {
        handshakeTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 10)
        t.setEventHandler { [weak self] in
            guard let self, self.wantConnection, !self.isConnected else { return }
            self.lastError = "\(host):\(port) accepted the connection but did not "
                           + "answer as a SpyServer - wrong host or port?"
            self.isConnected = false
            self.stopFrameTimer()
            self.client.disconnect()
            DispatchQueue.main.async { self.onState?() }
            self.scheduleReconnect()
        }
        handshakeTimer = t
        t.resume()
    }

    /// Backs off to `reconnectMax` and stays there. The server being down for
    /// an hour is normal; hammering it every second for that hour is not, and
    /// giving up entirely means noticing by ear that the radio went quiet.
    private func scheduleReconnect() {
        guard wantConnection else { return }
        reconnectTimer?.cancel()
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, Self.reconnectMax)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + delay)
        t.setEventHandler { [weak self] in
            guard let self, self.wantConnection, !self.isConnected else { return }
            self.lastError = "reconnecting..."
            DispatchQueue.main.async { self.onState?() }
            self.openConnection()
        }
        reconnectTimer = t
        t.resume()
    }

    func disconnect() {
        wantConnection = false
        // Asked for, so there is nothing to report. Any error still in flight
        // describes the connection we are closing on purpose.
        lastError = nil
        reconnectTimer?.cancel(); reconnectTimer = nil
        handshakeTimer?.cancel(); handshakeTimer = nil
        sink.stop()
        client.stopStreaming()
        client.disconnect()
        isConnected = false
        // Settings changed while nothing is connected belong to no receiver in
        // particular, so stop filing them under the one that just left.
        activeDeviceKey = nil
        stopFrameTimer()
        iq.removeAll(keepingCapacity: false)
        DispatchQueue.main.async { self.onState?() }
    }

    // MARK: audio capture

    private var tapFd: Int32 = -1
    private var tapBytes = 0
    private var tapPath = ""
    private var tapLastCheck = Date.distantPast

    /// The IQ as it arrived, packet by packet: `touch <tapDir>deck-rx-solo-iq-record`
    /// to start, remove it to stop. Each packet is written as a little-endian
    /// UInt32 byte count and its int16 IQ, to `deck-rx-solo-iq-<rate>-<stamp>.bin`,
    /// so a fault can be replayed offline through the same demodulator with
    /// the same packet boundaries (2026-10-25: the HF+ at 912 kHz, where
    /// recording the audio twice only ever compared two different minutes of
    /// programme). About 3.6 MB a second at 912 kHz: remove the flag.
    private var iqTapFd: Int32 = -1
    private var iqTapLastCheck = Date.distantPast

    /// On the audio queue.
    private func tapIQ(_ body: Data) {
        let now = Date()
        if now.timeIntervalSince(iqTapLastCheck) > 0.5 {
            iqTapLastCheck = now
            let wanted = FileManager.default.fileExists(atPath: Self.tapDir + "deck-rx-solo-iq-record")
            if wanted, iqTapFd < 0 {
                let stamp = ISO8601DateFormatter().string(from: now)
                    .replacingOccurrences(of: ":", with: "-")
                    .replacingOccurrences(of: "T", with: "-")
                    .replacingOccurrences(of: "Z", with: "")
                let path = Self.tapDir + "deck-rx-solo-iq-\(iqRate)-\(stamp).bin"
                iqTapFd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                if iqTapFd >= 0 { appLog("[tap] iq → \(path)") }
            } else if !wanted, iqTapFd >= 0 {
                close(iqTapFd); iqTapFd = -1
                appLog("[tap] iq closed")
            }
        }
        guard iqTapFd >= 0 else { return }
        var n = UInt32(body.count).littleEndian
        _ = withUnsafeBytes(of: &n) { write(iqTapFd, $0.baseAddress, 4) }
        _ = body.withUnsafeBytes { write(iqTapFd, $0.baseAddress, $0.count) }
    }

    /// Flag-gated WAV of the audio this receiver is producing — the same idiom
    /// as the plugin's `/tmp/deck-rx-audio-record` and the fax IQ dump:
    /// `touch /tmp/deck-rx-solo-audio-record` to start, `rm` it to stop.
    ///
    /// Its own flag, not the plugin's, so both can be captured at once and
    /// compared: with the plugin running there are two receivers on this
    /// machine, and a shared flag would make the two WAVs impossible to tell
    /// apart. Written after levelling and the mute window, before the sink —
    /// at `audioRate`, and **before both the volume control and the limiter**,
    /// which live in the sink.
    ///
    /// That is the trap when comparing the two: the plugin's tap is taken
    /// *after* its volume and its limiter (`spyService.ts`, right below the
    /// ramp loop), so a WAV from here and a WAV from there differ by the
    /// plugin's volume setting before either receiver has done anything
    /// differently. Divide it back out — or the same 7.6 dB that is really one
    /// knob at 0.41 gets written down as a demodulator difference, which is
    /// what happened on 2026-09-10. Use
    /// `/tmp/deck-rx-solo-postmix-record` against the plugin's tap instead:
    /// that one is downstream of both, so the two are comparable as they are.
    /// A peak past full scale here is the makeup's headroom, not clipping —
    /// the ceiling is downstream of this file.
    ///
    /// The float samples are the sink's own domain (-1..1); they go out as
    /// int16 because that is what every analysis tool reads.
    /// Where the flag and the recording live.
    ///
    /// `/tmp` is the Mac's answer and not the iPad's: an app there cannot write
    /// outside its container, so the tap was silently dead on iOS — which is
    /// the one platform where the audio cannot be listened to from here. The
    /// sandbox's own tmp is reachable both ways:
    ///
    ///   xcrun devicectl device copy to --device <id> \
    ///     --domain-type appDataContainer --domain-identifier com.hogehoge.deckrx.ipad \
    ///     --source /dev/null --destination tmp/deck-rx-solo-audio-record
    ///   ... and `copy from` with tmp/deck-rx-solo-audio-<stamp>.wav to fetch it.
    static let tapDir: String = {
#if os(iOS)
        NSTemporaryDirectory()
#else
        "/tmp/"
#endif
    }()

    private func tapAudio(_ pcm: [Float]) {
        let now = Date()
        if now.timeIntervalSince(tapLastCheck) > 0.5 {
            tapLastCheck = now
            let wanted = FileManager.default
                .fileExists(atPath: Self.tapDir + "deck-rx-solo-audio-record")
            if wanted, tapFd < 0 {
                let stamp = ISO8601DateFormatter().string(from: now)
                    .replacingOccurrences(of: ":", with: "-")
                    .replacingOccurrences(of: "T", with: "-")
                    .replacingOccurrences(of: "Z", with: "")
                let path = Self.tapDir + "deck-rx-solo-audio-\(stamp).wav"
                let ch = isStereoMode ? 2 : 1
                let rate = Int(audioRate)
                var h = Data(count: 44)
                func put32(_ off: Int, _ v: Int) {
                    var le = UInt32(truncatingIfNeeded: v).littleEndian
                    withUnsafeBytes(of: &le) { h.replaceSubrange(off..<off+4, with: $0) }
                }
                func put16(_ off: Int, _ v: Int) {
                    var le = UInt16(truncatingIfNeeded: v).littleEndian
                    withUnsafeBytes(of: &le) { h.replaceSubrange(off..<off+2, with: $0) }
                }
                h.replaceSubrange(0..<4, with: Array("RIFF".utf8))
                put32(4, 36)
                h.replaceSubrange(8..<12, with: Array("WAVE".utf8))
                h.replaceSubrange(12..<16, with: Array("fmt ".utf8))
                put32(16, 16); put16(20, 1); put16(22, ch); put32(24, rate)
                put32(28, rate * ch * 2); put16(32, ch * 2); put16(34, 16)
                h.replaceSubrange(36..<40, with: Array("data".utf8))
                put32(40, 0)
                let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                if fd >= 0 {
                    _ = h.withUnsafeBytes { write(fd, $0.baseAddress, 44) }
                    tapFd = fd; tapBytes = 0; tapPath = path
                    appLog("[tap] audio → \(path) (\(rate) Hz x \(ch) ch)")
                }
            } else if !wanted, tapFd >= 0 {
                closeTap()
            }
        }
        guard tapFd >= 0 else { return }
        var pcm16 = [Int16](repeating: 0, count: pcm.count)
        for i in 0..<pcm.count {
            let v = max(-1, min(1, Double(pcm[i]))) * 32767
            pcm16[i] = Int16(v.rounded())
        }
        pcm16.withUnsafeBytes { _ = write(tapFd, $0.baseAddress, $0.count) }
        tapBytes += pcm.count * 2
    }

    /// Patches the RIFF sizes so the file is playable, then lets go of it.
    private func closeTap() {
        guard tapFd >= 0 else { return }
        var riff = UInt32(36 + tapBytes).littleEndian
        var data = UInt32(tapBytes).littleEndian
        withUnsafeBytes(of: &riff) { _ = pwrite(tapFd, $0.baseAddress, 4, 4) }
        withUnsafeBytes(of: &data) { _ = pwrite(tapFd, $0.baseAddress, 4, 40) }
        close(tapFd)
        appLog("[tap] audio closed: \(tapPath) (\(tapBytes) bytes)")
        tapFd = -1; tapBytes = 0
    }

    /// Put the radio down for good: audio off, stream stopped, device closed,
    /// and all of it finished before this returns.
    ///
    /// What quitting has to release is held by this process, not by the window:
    /// the output device, the SpyServer's single control slot, and — on the USB
    /// source — the Airspy itself. Exiting without this leaves them held until
    /// something else notices, which is what "the plugin cannot take the device
    /// back after Solo quits" looks like from the other side.
    func shutdown() {
        flushLevelSave()
        closeTap()
        audioEnabled = false
        wantConnection = false
        reconnectTimer?.cancel(); reconnectTimer = nil
        handshakeTimer?.cancel(); handshakeTimer = nil
        sink.stop()
        client.stopStreaming()
        client.shutdown()
        isConnected = false
        stopFrameTimer()
    }

    /// Pick up the gains filed for the band `frequency` is now in, when a
    /// retune has crossed out of the band `old` was in (spyService.ts
    /// applyBandGains). Assigning `config` sends the gain through its didSet.
    /// A band with nothing filed resolves to what is in force now, so crossing
    /// into it changes nothing.
    private func followBand(from old: UInt32) {
        guard let info = deviceInfo,
              GainBand.of(Double(old)) != GainBand.of(Double(frequency)) else { return }
        let g = DeviceSettingsResolver.bandGains(info: info, config: config,
                                                 freqHz: Double(frequency))
        guard g.am != config.amGain || g.fm != config.fmGain else { return }
        var c = config
        c.amGain = g.am
        c.fmGain = g.fm
        config = c
    }

    func tune(ticks: Int) {
        let delta = Double(ticks) * tuneStepHz
        let next = max(0, Double(frequency) + delta)
        setFrequency(UInt32(next))
    }

    /// `recenter` is for a tune that is a jump rather than a step: the preset
    /// list, the band buttons, the knob's preset walk. Everything that aims —
    /// the digits, a tap on the trace, the tune buttons — leaves it false,
    /// because a window that moves under the finger cannot be aimed with.
    /// The tuning range the device reports, applied to anything asked of it.
    ///
    /// The spectrum legitimately shows more band than the receiver can tune to:
    /// the IQ window is 456 kHz wide, so near the bottom of the band its left
    /// edge falls below the device's minimum and a pointer can aim there. Taking
    /// that aim at face value walked the receiver down a window's width per
    /// click until the readout said 0 kHz and the frequency axis ran negative
    /// (2026-09-11, reported as "HW の限度超えてる"). A frequency the hardware
    /// cannot reach is clamped, not obeyed.
    static func clampToDevice(_ hz: UInt32, min lo: UInt32, max hi: UInt32) -> UInt32 {
        guard hi > lo else { return hz }
        return Swift.min(Swift.max(hz, lo), hi)
    }

    func setFrequency(_ hz: UInt32, recenter: Bool = false) {
        var hz = deviceInfo.map {
            Self.clampToDevice(hz, min: $0.minFrequency, max: $0.maxFrequency)
        } ?? hz
        // Near the ends of the range the centre cannot follow the target; what
        // the offset cannot reach either is not promised in the readout.
        if iqRate > 0 {
            hz = Self.placement(target: hz, limits: iqCenterLimits,
                                maxOffset: maxVfoOffsetHz).listen
        }
        // Where we were asked to go, recorded before the refusal below: a tune
        // made while another client owns the device is not forgotten, it is
        // owed. `onSync` pays it back the moment control arrives.
        wantedFrequency = hz
        // Refuse rather than pretend. A second client's retune is dropped by
        // the server without a word, so accepting it here would leave the
        // window showing a frequency nothing is receiving.
        guard canControl else { return }
        let was = frequency
        frequency = hz
        // Before the frequency is written: that write reconciles the profile
        // against `frequency`, and must not file the old band's gains under
        // the new band.
        followBand(from: was)
        config.frequencyHz = Double(hz)
        config.save()
        // A jump (preset, band) searches at once; a step waits for the dial
        // to stop.
        onGainLanding("tune", immediate: recenter)
        guard isConnected else { deviceCenterHz = hz; setVfo(0); return }
        // spyService.ts:789. `resetForRetune()` zeroes the AM DC and carrier
        // AGC, which then needs 150-200 ms to re-converge on the new station's
        // level; the FM modes settle in half that. Without the window the
        // residual level step is audible as a click on every retune.
        muteUntil = max(muteUntil, Date().addingTimeInterval(mode == 2 ? 0.2 : 0.1))
        am.resetForRetune()
        other.resetForRetune()
        autoNotch.reset()     // another station, other whistles, another noise floor
        audioNr.reset()
        // Inside the window the device does not move — only the demodulator's
        // offset from the centre does. No round trip, no re-centred spectrum,
        // and the IQ already in hand still describes the same piece of band, so
        // it is kept and the trace carries on without a gap.
        if iqRate > 0, let offset = Self.vfoOffset(target: Double(hz),
                                                   center: Double(deviceCenterHz),
                                                   maxOffset: maxVfoOffsetHz,
                                                   recenter: recenter) {
            setVfo(offset)
            return
        }
        let place = Self.placement(target: hz, limits: iqCenterLimits,
                                   maxOffset: maxVfoOffsetHz)
        deviceCenterHz = place.center
        setVfo(Double(hz) - Double(place.center))
        client.setFrequency(place.center)
        // The bins are about to describe a different part of the spectrum; the
        // old ones are not a smaller version of the new ones.
        auxQueue.async { self.iq.removeAll(keepingCapacity: true) }
    }

    /// Slide the window sideways without changing what is being listened to,
    /// as far as that is possible.
    ///
    /// This is the one thing tuning inside the window cannot do: it moves the
    /// window itself, so it is a device retune and the display does move — that
    /// being the point of the gesture. The demodulator has to stay inside the
    /// window, so a pan that would leave it behind drags it along at the edge,
    /// which is what SDR++ does with its VFO and the only thing the hardware
    /// allows. Clamped to what the device can tune to, so dragging off the end
    /// of the band stops there instead of asking the server for a frequency it
    /// would refuse without a word.
    /// `persist` is false for the steps of a drag. A pan issues these several
    /// times a second, and encoding and atomically rewriting the settings file
    /// on each one — then rebuilding every filter through `config`'s didSet —
    /// is work the gesture does not need. The frequency that matters is the one
    /// it ends on, and that call persists.
    func setDeviceCenter(_ hz: Double, persist: Bool = true) {
        guard canControl, isConnected, iqRate > 0 else { return }
        var center = hz
        if let r = iqCenterLimits {
            center = min(max(center, Double(r.lowerBound)), Double(r.upperBound))
        } else if let info = deviceInfo, info.maxFrequency > info.minFrequency {
            center = min(max(center, Double(info.minFrequency)), Double(info.maxFrequency))
        }
        center = max(0, center.rounded())
        guard UInt32(center) != deviceCenterHz else { return }
        let limit = maxVfoOffsetHz
        let listen = UInt32(max(0, min(max(Double(frequency), center - limit),
                                       center + limit).rounded()))
        deviceCenterHz = UInt32(center)
        if listen != frequency {
            let was = frequency
            frequency = listen
            followBand(from: was)
            if persist {
                config.frequencyHz = Double(listen)
                config.save()
            }
        }
        // The stream is about to describe a different piece of band, so the
        // detectors are as stale as they are after any retune.
        muteUntil = max(muteUntil, Date().addingTimeInterval(mode == 2 ? 0.2 : 0.1))
        am.resetForRetune()
        other.resetForRetune()
        autoNotch.reset()
        audioNr.reset()
        setVfo(Double(frequency) - center)
        client.setFrequency(deviceCenterHz)
        auxQueue.async { self.iq.removeAll(keepingCapacity: true) }
        DispatchQueue.main.async { self.onState?() }
    }

    /// The offset, and the mixer that carries it. On the audio queue, which is
    /// where the shifter is read.
    private func setVfo(_ offset: Double) {
        vfoOffsetHz = offset
        queue.async { self.applyVfo() }
    }

    private func applyVfo() {
        shifter.setShift(hz: -vfoOffsetHz, sampleRate: Double(iqRate))
        faxShifter.setShift(hz: -vfoOffsetHz, sampleRate: Double(iqRate))
#if DRM_ENABLED
        drm.setShift(hz: -vfoOffsetHz)
#endif
    }

#if DRM_ENABLED
    // MARK: - DRM

    /// True while the DRM decoder owns the output. The ordinary demodulator
    /// keeps running — the spectrum and the meters are drawn from it — but its
    /// audio does not reach the sink, because DRM is what the user asked to
    /// hear.
    private(set) var drmAudioActive = false

    /// Start decoding DRM at the current VFO. The receiver stays where it is:
    /// the decoder gets its own copy of the same packets, resampled to the
    /// 12 kHz the standard is defined at.
    func startDrm() {
        queue.async {
            guard self.iqRate > 0 else { return }
            self.drm.onAudio = { [weak self] pcm in
                guard let self, self.drmAudioActive else { return }
                self.sink.write(pcm)
            }
            self.drm.start(inRate: Double(self.iqRate), shiftHz: -self.vfoOffsetHz)
            self.drmAudioActive = true
            // DRM audio is 48 kHz stereo whatever the receiver was doing.
            do { try self.sink.start(sourceRate: 48000, channels: 2) }
            catch { self.lastError = "audio: \(error.localizedDescription)" }
        }
    }

    func stopDrm() {
        queue.async {
            self.drm.stop()
            self.drm.onAudio = nil
            guard self.drmAudioActive else { return }
            self.drmAudioActive = false
            self.restartAudio()
        }
    }

    /// Called on the audio queue with one packet. Cheap while idle.
    private func feedDrm(_ rawBody: Data) {
        guard drm.isRunning else { return }
        drm.feed(rawBody)
    }
#endif

    // MARK: - weather fax

    /// Collect `seconds` of IQ at the current VFO and decode it as an HF fax.
    ///
    /// Recording and then decoding, rather than drawing as it arrives: the line
    /// period is found by correlating whole lines against each other, which
    /// needs the picture to exist first. A JMH chart takes about ten minutes at
    /// 120 LPM, so that is the natural capture length.
    func startFaxCapture(seconds: Double, completion: @escaping (WefaxImage?) -> Void) {
        queue.async {
            guard self.iqRate > 0 else { completion(nil); return }
            self.faxWantBytes = Int(seconds * Double(self.iqRate)) * 4
            self.faxBuffer = Data(capacity: self.faxWantBytes)
            self.faxDone = completion
            self.faxProgress = 0
        }
    }

    func cancelFaxCapture() {
        queue.async {
            self.faxBuffer = nil
            self.faxWantBytes = 0
            self.faxProgress = nil
            let done = self.faxDone
            self.faxDone = nil
            if let done { DispatchQueue.main.async { done(nil) } }
        }
    }

    /// Called on the audio queue with one packet. Cheap while idle.
    private func feedFax(_ rawBody: Data) {
        guard faxBuffer != nil, faxWantBytes > 0 else { return }
        let centred = faxShifter.isIdentity ? rawBody : faxShifter.process(rawBody)
        faxBuffer!.append(centred)
        faxProgress = min(1, Double(faxBuffer!.count) / Double(faxWantBytes))
        guard faxBuffer!.count >= faxWantBytes else { return }

        let iq = faxBuffer!
        let rate = Double(iqRate)
        let done = faxDone
        faxBuffer = nil
        faxWantBytes = 0
        faxProgress = nil
        faxDone = nil
        // Decoding walks every sample twice; not on the queue that owes the
        // sink a buffer every few milliseconds.
        auxQueue.async {
            // `touch /tmp/deck-rx-fax-dump` and the captured IQ lands next to
            // the picture, in the same int16 interleaved layout the offline
            // tools read. The first live capture came out slanted and
            // over-contrasted where the same decoder had been clean on a
            // recording; without the input there is no way to tell the capture
            // apart from the decode, and guessing between them is how a whole
            // day gets spent. Same flag idiom as the LCD dumps.
            // Written where the other taps go (`tapDir`), not to a folder of
            // the developer's: a released build runs on other people's Macs.
            if FileManager.default.fileExists(atPath: Self.tapDir + "deck-rx-fax-dump") {
                let name = "deck-rx-fax-\(Int(rate))Hz-\(Int(Date().timeIntervalSince1970)).s16"
                try? iq.write(to: URL(fileURLWithPath: Self.tapDir + name))
                print("[fax] dumped \(iq.count / 4) samples @ \(Int(rate)) Hz -> \(Self.tapDir)\(name)")
            }
            let img = WefaxDecoder().decode(int16IQ: iq, iqRate: rate)
            DispatchQueue.main.async { done?(img) }
        }
    }

    // MARK: start-up

    // Settings that depend on which receiver is connected now live in
    // DeviceSettings.swift, resolved without sockets or app state so they can
    // be tested exhaustively.

    private func start(with info: SpyClient.DeviceInfo) {
        deviceInfo = info
        // This receiver's own settings, READ but not yet written back. Writing
        // to `config` here fires its didSet, and applyConfig then rebuilds the
        // demodulators from an `iqRate` this function has not computed yet —
        // which segfaulted in ComplexFirLpf on the first attempt (2026-09-21).
        // The store happens once the stream is up, at the end of this function.
        //
        // Why per receiver at all: `iqDecimation` is a number of halvings, so
        // one value means different rates on different frontends. The HF+'s 0
        // is 912 kHz there and 2.4 MHz on an RTL-SDR Blog V4, where the server
        // then never tunes and the band is silent.
        activeDeviceKey = RadioConfig.deviceKey(type: info.deviceType, serial: info.deviceSerial)
        // The gain an 8 bit front end can stand depends on the band, not on the
        // demod mode: mediumwave saturates it and shortwave does not.
        let settings = DeviceSettingsResolver.resolve(info: info, config: config,
                                                      mode: mode,
                                                      freqHz: Double(frequency))
        // A new stream is centred on where we are listening, as far as the
        // server allows; any offset the last one ended on belongs to a window
        // that no longer exists.
        let decStage = settings.decStage
        iqRate = settings.iqRate
        // Only a SpyServer refuses a centre; rtl_tcp and the USB device tune
        // wherever they are told, so nothing is moved for them.
        iqCenterLimits = config.source == "spyserver"
            ? Self.iqCenterRange(minFrequency: info.minFrequency, maxFrequency: info.maxFrequency,
                                 maxBandwidth: info.maxBandwidth, decStage: decStage)
            : nil
        let place = Self.placement(target: frequency, limits: iqCenterLimits,
                                   maxOffset: maxVfoOffsetHz)
        if place.listen != frequency {
            frequency = place.listen
            wantedFrequency = place.listen
        }
        deviceCenterHz = place.center
        // Picked up by configureDemods below, which re-derives the mixer.
        vfoOffsetHz = Double(frequency) - Double(place.center)
        let g = settings.gainIndex
        // Safe to assign now: iqRate is already correct, so the didSet rebuilds
        // the demodulators with the rate they will actually be fed.
        // Without filing it: `activeDeviceKey` is already the new receiver's
        // while the rest of `config` is still the last one's, so the didSet's
        // reconcile wrote the previous receiver's stage into this one's profile
        // and saved it. `adopt` below files what was used. 2026-10-24: the
        // HF+'s stage 1 landed in the V4's profile and came back as 1.2 MHz.
        if settings.audioDecimate != config.audioDecimate {
            isCapturingProfile = true
            config.audioDecimate = settings.audioDecimate
            isCapturingProfile = false
        }
        let digital = computeDigitalGain(deviceType: info.deviceType, deviceGain: g,
                                         decimationStage: decStage, maxGainIndex: info.maxGainIndex)

        // SDR++'s start order (main.cpp): FORMAT, DECIMATION, FREQUENCY, MODE,
        // GAIN, DIGITAL_GAIN, ENABLED. Servers have been observed to ignore
        // settings sent after streaming starts, so the order is not cosmetic.
        client.setSetting(.iqFormat, SpyClient.IQFormat.int16.rawValue)
        client.setSetting(.iqDecimation, decStage)
        client.setSetting(.iqFrequency, deviceCenterHz)
        client.setSetting(.streamingMode, SpyClient.streamModeIQOnly)
        client.setSetting(.gain, g)
        client.setSetting(.iqDigitalGain, digital)
        client.setSetting(.streamingEnabled, 1)

        handshakeTimer?.cancel(); handshakeTimer = nil
        isConnected = true
        if RadioConfig.hasAddress(config.source) {
            RadioConfig.rememberLink(.init(source: config.source, host: config.host,
                                           port: config.port,
                                           device: Self.deviceName(type: info.deviceType)))
        }
        lastError = nil
        reconnectDelay = 1        // a good connection earns a fast first retry
        reconnectTimer?.cancel(); reconnectTimer = nil
        // On the demodulators' own queue. This runs on the IQ source's queue
        // (it is the DeviceInfo callback), and the filters it rebuilds are the
        // ones `absorb` is stepping on `queue` — with packets from the previous
        // connection still in flight. Rebuilding them from here crashed Solo on
        // the first switch from the HF+ to the V4 (2026-09-24 07:11, an index
        // out of range in ComplexFirLpf.step under processWFMStereo): the two
        // rates need different tap counts, so the arrays changed length under
        // the other thread. Sync, so the stream below starts on the new filters.
        queue.sync { self.configureDemods() }
        // Now that the stream is up and iqRate is real, it is safe to let the
        // config's didSet run. Restoring a stored profile makes the UI agree
        // with what was just sent; a receiver seen for the first time keeps
        // what is in force and is filed under its own key, so the receiver that
        // predates this feature carries on unchanged.
        //
        // What is adopted is what was USED, not what was stored: the resolver
        // may have overridden a value that could not work here, and filing the
        // old one would repeat the fallback on every connect while leaving the
        // UI disagreeing with the stream.
        let stored = config.devices[activeDeviceKey ?? ""]
        DeviceSettingsResolver.adopt(settings, into: &config, info: info, mode: mode,
                                     freqHz: Double(frequency))
        // Saved for a receiver seen for the first time, and when the resolver
        // corrected what was stored: either way nothing else would write it
        // out, and a stored value the resolver had to override is otherwise
        // read — and overridden — again on every connect.
        let filed = config.devices[activeDeviceKey ?? ""]
        if stored == nil || stored?.iqDecimation != filed?.iqDecimation
            || stored?.audioDecimate != filed?.audioDecimate { config.save() }
        // spyService.ts:1265 — covers the device's own start-up pop and the
        // demodulator's first samples (atan2 on a near-zero previous I/Q, AM's
        // DC settling).
        muteUntil = max(muteUntil, Date().addingTimeInterval(0.5))
        if audioEnabled { restartAudio() }
        startFrameTimer()
        gainLock.lock(); lastSentGain = g; gainLock.unlock()
        DispatchQueue.main.async {
            self.onGainLanding("stream start")
            self.onState?()
        }
    }

    // MARK: IQ -> frames

    /// Rebuilds every filter for the current rates and mode. Cheap enough to
    /// run on any change, and doing it in one place is what keeps the AM and
    /// non-AM paths from drifting into different ideas of the same rate.
    /// The IF width of the FM detector in use: broadcast for WFM, narrow for
    /// NFM and DSB (RadioConfig.nfmBandwidthHz). The other modes do not use
    /// the FM IF; WFM's width is kept there so nothing changes for them.
    private var fmFamilyBandwidth: Double {
        mode == 0 || mode == 3 ? config.nfmBandwidthHz : config.fmBandwidthHz
    }

    /// How many times the detectors have been rebuilt. For the tests: a
    /// rebuild is audible, so what triggers one is worth pinning down.
    private(set) var demodRebuilds = 0

    private func configureDemods() {
        guard iqRate > 0 else { return }
        demodRebuilds += 1
        // Derived here rather than at the call sites: it follows the mode as
        // well as the IQ rate, and a mode change that did not recompute it
        // left the FM detectors running at the rate AM had asked for.
        plan = ChannelPlan.make(iqRate: Double(iqRate), mode: mode,
                                fmBandwidthHz: fmFamilyBandwidth,
                                amBandwidthHz: config.amBandwidthHz,
                                ssbBandwidthHz: config.ssbBandwidthHz)
        channel.configure(inRate: Double(iqRate), plan: plan)
        let previousAudioRate = audioRate
        audioRate = plan.audioRate
        // Every detector filter below is at the rate the detectors are fed,
        // which is the channel's, not the device's.
        let iq = plan.channelRate
        am.reset()
        am.setBandwidth(audioRate: audioRate, bandwidthHz: config.amBandwidthHz, iqRate: iq)
        am.configureSync(rate: audioRate)
        // rate -> per-sample alpha at the live audio rate (spyService.ts:947).
        am.agcAttack = max(0, min(1, config.amAgcAttack / audioRate))
        am.agcDecay = max(0, min(1, config.amAgcDecay / audioRate))
        am.agcEnabled = config.amCarrierAgc
        am.syncEnabled = config.amSync
        other.reset()
        other.setWfmAudioBand(iqRate: iq)
        other.setWfmIfBandwidth(iqRate: iq, cutoffHz: fmFamilyBandwidth / 2, wide: mode == 1)
        other.setDeemphasis(audioRate: audioRate, tau: config.deemphasisTau)
        other.setupSSB(iqRate: iq, audioRate: audioRate)
        other.setupCW(iqRate: iq)
        // The plugin's own values (spyService.ts:862): the low pass is 15 kHz
        // when asked for and 0.45 of the audio rate when not — never off — and
        // the high pass is 30 Hz or nothing. Both were hard-coded to zero here,
        // so "Audio LPF" and "Audio HPF" in the options sheet did nothing at
        // all and the audio kept whatever the decimator handed over.
        let lpf = config.fmLowPass ? 15_000 : audioRate * 0.45
        let hpf = config.fmHighPass ? 30.0 : 0
        other.setAudioFilters(rate: audioRate, lowPassHz: lpf, highPassHz: hpf)
        other.setStereoAudioFilters(rate: audioRate, lowPassHz: lpf, highPassHz: hpf)
        applyNrMode()
        // The mixer's increment is a fraction of the sample rate, so it is
        // re-derived wherever that rate is settled. An offset set before the
        // first DeviceInfo would otherwise run at the wrong speed for the rest
        // of the session.
        applyVfo()
        // The FM bandwidth moves the channel rate, and with it the audio rate
        // the output graph was built for. A no-op when nothing changed.
        if audioRate != previousAudioRate, previousAudioRate > 0, audioEnabled { restartAudio() }
    }

    /// Samples the output asked for and the ring did not have. The honest
    /// measure of "the audio breaks up": it climbs only when the producer is
    /// behind, so a flat count during choppy audio points at the output side
    /// instead.
    var audioUnderruns: Int { sink.underruns }

    /// WFM is the only stereo mode, so the sink's channel count follows it.
    /// Stereo or mono is the station's own (StationMono), not a setting: the
    /// sink stays two-channel on WFM and a mono station plays both channels.
    var isStereoMode: Bool { mode == 1 }
    /// The tuned station is kept in mono (StationMono) — what the STEREO /
    /// MONO badge switches. Every station starts in stereo.
    var monoStation: Bool { StationMono.shared.isMono(freqHz: Double(frequency)) }
    /// What the badge shows: stereo here, or not.
    var stereoWanted: Bool { !monoStation }

    /// The badge's tap, on WFM: this station alone between stereo and mono
    /// (user, 2026-10-16: stereo and gain are each station's own, nothing
    /// shared across stations).
    func toggleStereoHere() {
        setStereoHere(!stereoWanted)
    }

    func setStereoHere(_ stereo: Bool) {
        guard mode == 1 else { return }
        let hz = Double(frequency)
        StationMono.shared.set(freqHz: hz, mono: !stereo)
        appLog("[stereo] \(Int(hz)) Hz: \(stereoWanted ? "stereo" : "mono")")
        onState?()
    }
    var stereoLocked: Bool { other.stereoLocked }
    var pilotMetric: Double { other.pilotMetric }

    /// Push `config` into the running receiver.
    ///
    /// Called from `config`'s own `didSet`, so it does not matter who wrote the
    /// setting — the iPad's options sheet, the control server, or a restore.
    /// Rebuilding the filters was already happening; the two things that were
    /// not are the reason the panel looked inert:
    ///
    /// - **RF gain lives on the server.** It is not a filter here, so nothing
    ///   was rebuilt and nothing was sent. The control had no effect at all.
    /// - **Stereo changes the shape of the audio graph.** Turning it off makes
    ///   the demodulator produce one channel while the sink is still wired for
    ///   two, so a mono signal is read as interleaved stereo — which is what
    ///   "the audio breaks when I turn stereo off" was.
    ///
    /// `previous` skips the parts that did not move. Passing nil applies
    /// everything, for a caller who changed something outside `config`.
    func applyConfig(changedFrom previous: RadioConfig? = nil) {
        if let p = previous, p == config { return }
        // The volume and the mute belong to the sink, which already has them
        // by the time this runs. Nothing below reads either, and all of it
        // costs audio: configureDemods resets every detector and rebuilds every
        // filter, so each step of the volume was a click and a gap, and a drag
        // along the bar was a run of them.
        if let p = previous {
            var q = p
            q.volume = config.volume
            q.muted = config.muted
            if q == config { return }
        }
        // Keep the connected receiver's profile in step with what is in force,
        // so a gain or decimation chosen here is what comes back next time this
        // receiver is selected — and is not carried onto a different one.
        if let key = activeDeviceKey, !isCapturingProfile {
            let wanted = config.profileInForce(for: key, freqHz: Double(frequency))
            if config.devices[key] != wanted {
                isCapturingProfile = true
                config.devices[key] = wanted
                isCapturingProfile = false
                // And write it out. Updating the map in memory is not enough:
                // the profile is what the resolver reads FIRST on the next
                // connect, so a gain changed while listening came back as the
                // old one and took the top-level value with it — the control
                // worked for as long as the session lasted and then undid
                // itself. Measured 2026-09-22 through Solo's control port:
                // amGain 6 on disk, profile still 0.
                //
                // Not every writer saves afterwards, and one of them saves
                // BEFORE assigning (AppServer.applyOption), so this is the only
                // place that sees the reconciled config.
                config.save()
            }
        }
        let gainChanged = previous.map {
            $0.amGain != config.amGain || $0.fmGain != config.fmGain
        } ?? true
        let graphChanged = previous.map {
            $0.fmStereo != config.fmStereo || $0.audioDecimate != config.audioDecimate
            // The output device is bound when the engine starts, so choosing a
            // different one is a graph change like the other two. Without this
            // the picker stored a name and nothing moved until the next
            // connect — which is indistinguishable from a picker that does
            // nothing, because for a whole session it was one.
            || $0.audioDevice != config.audioDevice
        } ?? true
        queue.async {
            self.configureDemods()
            if gainChanged { self.sendGain() }
            if graphChanged, self.audioEnabled { self.restartAudio() }
        }
    }

    /// The gain settings the server holds, resent at the value config now says.
    /// Same pair and the same derivation as the connect sequence, so a gain
    /// changed while running lands where a gain chosen before connecting does.
    /// The plugin's `setGainInternal` (spyService.ts:722), step for step.
    ///
    /// Sending the two settings is only part of it. Changing the gain is an
    /// amplitude step on the IQ followed by the server's own AGC settling, and
    /// the demodulator's running state then describes a signal that no longer
    /// exists. Without the mute a pop punches through; without the full reset
    /// the detectors take their own time to catch up — which is what "the gain
    /// does nothing" sounds like. The debounce groups a run of taps into one
    /// apply, and `reset()` clears state without touching the coefficients.
    private func sendGain() {
        guard isConnected, deviceInfo != nil else { return }
        muteUntil = max(muteUntil, Date().addingTimeInterval(0.2))
        am.reset()
        other.reset()
        gainApply?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isConnected, let info = self.deviceInfo else { return }
            let decStage = self.decimationOffset + info.minIQDecimation
            let g = min(self.gain, info.maxGainIndex)
            let digital = computeDigitalGain(deviceType: info.deviceType, deviceGain: g,
                                             decimationStage: decStage,
                                             maxGainIndex: info.maxGainIndex)
            // Re-muted and reset around the apply itself, so the transient is
            // covered even after the debounce window has elapsed.
            self.muteUntil = max(self.muteUntil, Date().addingTimeInterval(0.15))
            self.am.reset()
            self.other.reset()
            // Reported from the chair as "the gain does nothing", and the same
            // code demonstrably works on the Mac. Say what was sent and under
            // what authority, because a setting sent without control is
            // accepted by the socket and ignored by the server.
            appLog("[gain] sent index \(g) digital \(digital) canControl \(self.canControl)")
            self.client.setSetting(.gain, g)
            self.client.setSetting(.iqDigitalGain, digital)
            self.gainLock.lock(); self.lastSentGain = g; self.gainLock.unlock()
        }
        gainApply = work
        queue.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func applyNrMode() {
        iqnr.reset()
        iqnr.setMode(iqNrEnabled ? mode : -1)
    }

    /// Test seam. Demodulation is otherwise reachable only through a live
    /// SpyServer connection, which is exactly why the mode routing went wrong
    /// unnoticed — there was no way to ask "which detector does index 1 pick?"
    /// without a receiver on the air.
    func demodulateForTesting(_ body: Data, iqRate rate: UInt32) -> [Float] {
        // On the same queue everything else uses. Setting `mode` posts
        // configureDemods asynchronously, so calling in from a test thread
        // raced it and the result depended on which landed first — the suite
        // gave a different count on consecutive runs.
        queue.sync {
            iqRate = rate
            configureDemods()
            return demodulate(body)
        }
    }

    /// Test seam: configures once, then demodulates packet after packet with
    /// the state carrying across, as a live stream does. The single-call seam
    /// above hid every fault that lives between packets (339d897).
    func demodulatePacketsForTesting(_ packets: [Data], iqRate rate: UInt32,
                                     vfoOffsetHz offset: Double = 0,
                                     equaliser: Bool = true) -> [Float] {
        queue.sync {
            iqRate = rate
            vfoOffsetHz = offset
            configureDemods()
            other.setWfmEqualizer(equaliser)
            var out = [Float]()
            for p in packets { out += demodulate(p) }
            return out
        }
    }

    private func demodulate(_ rawBody: Data) -> [Float] {
        // NR runs on the IQ before the demodulator, which is where the FMIF
        // tracking filter belongs — after detection the noise is already mixed
        // into the audio.
        // Before the noise reduction as well as the detectors: after it, the
        // buffer means what it would have meant had the device been tuned to
        // the demodulator's own frequency, and nothing below has to know that
        // the device is somewhere else.
        let centred = shifter.isIdentity ? rawBody : shifter.process(rawBody)
        // The channel is cut out before the NR as well, which is where SDR++
        // runs its IF NR (on the VFO's output), and what keeps the NR's cost
        // from growing with the IQ width.
        let channelIQ = channel.process(centred)
        let body = iqNrEnabled ? iqnr.process(channelIQ) : channelIQ
        // The gain index as a ratio of the device's maximum, which is what the
        // plugin scales the demodulators with (spyService.ts:1349). AM detects
        // an amplitude, so the RF gain reaches its audio on its own; every
        // other mode here detects an angle and is amplitude-invariant, so the
        // RF gain moves the RSSI and nothing else. Carrying the ratio into the
        // demodulator's own output gain is what makes the Gain row an
        // attenuator for them — 8/8 full, 0/8 silent — instead of an inert
        // control. This was the whole of "FM gain does nothing".
        // No longer: the RF gain is not a volume control (spyService.ts, the
        // same change). The ratio assumed the HF+, where 8 of 8 is "no
        // attenuation" and the usual setting; on the V4's 29-step tuner gain,
        // run low to stay out of overload, it made the audio quiet or, at 0,
        // silent (2026-09-25). Gain sets sensitivity; the volume sets loudness.
        // Constants, not the gain ratio (OutputScale in Demods.swift has why).
        // The FM detectors follow the IQ rate, so their gains are scaled back
        // to the reference rate; SSB and CW are amplitudes and are not.
        let fmScale = OutputScale.fm(iqRate: plan.channelRate)
        let amScale = OutputScale.amAgcOff
        switch mode {
        // DSB (3) has no detector of its own; it falls to narrow FM, as in
        // the plugin (spyService.ts). It used to fall to WFM here.
        case 0, 3:
                 return other.processFM(int16IQ: body, decimate: audioDecimate,
                                        gain: OutputScale.nfm * fmScale)
        case 1:
                 // A station kept in mono plays the mono detector on both
                 // channels: the sink stays two-channel, so switching it per
                 // station needs no rebuild of the audio graph.
                 var out: [Float]
                 if monoStation {
                     let m = other.processWFM(int16IQ: body, decimate: audioDecimate,
                                              gain: OutputScale.wfm * fmScale)
                     out = [Float](repeating: 0, count: m.count * 2)
                     for i in 0..<m.count { out[i * 2] = m[i]; out[i * 2 + 1] = m[i] }
                 } else {
                     out = other.processWFMStereo(int16IQ: body, decimate: audioDecimate,
                                                  gain: OutputScale.wfmStereo * fmScale)
                 }
                 // For gain search, while it measures a step.
                 gainLock.lock()
                 if quietAcc != nil {
                     quietAcc!.quiet += other.wfmQuietSum
                     quietAcc!.total += other.wfmQuietCount
                 }
                 gainLock.unlock()
                 return out
        case 4:  other.setSsbAgc(config.ssbAgc, audioRate: audioRate)
                 return other.processSSB(int16IQ: body, decimate: audioDecimate,
                                         upperSideband: true, gain: OutputScale.ssb)
        case 6:  other.setSsbAgc(config.ssbAgc, audioRate: audioRate)
                 return other.processSSB(int16IQ: body, decimate: audioDecimate,
                                         upperSideband: false, gain: OutputScale.ssb)
        case 5:  return other.processCW(int16IQ: body, decimate: audioDecimate,
                                        gain: OutputScale.cw)
        // RAW (7) is SDR++'s "no demodulation": the IQ itself goes out as
        // audio, for an external decoder. Nothing here consumes that, and a
        // stand-in detector only made it sound like something it is not, so
        // it plays silence — as in the plugin.
        case 7:  return [Float](repeating: 0, count: (body.count / 4) / max(1, audioDecimate))
        default: return am.process(int16IQ: body, decimate: audioDecimate, gainScale: amScale)
        }
    }

    /// Steady tones out of AM and USB/LSB, as spyService.ts does right after
    /// demodulation. Not CW: its signal is a steady tone.
    private func applyAutoNotch(_ pcm: inout [Float]) {
        let on = (mode == 2 && config.amAutoNotch) || ((mode == 4 || mode == 6) && config.ssbAutoNotch)
        if on != autoNotch.enabled { autoNotch.reset(); autoNotch.enabled = on }
        if on, audioRate > 0 {
            autoNotch.configure(fs: audioRate)
            autoNotch.process(&pcm)
        }
        // After the notches, so a whistle is not taken for its bins' noise floor.
        let nr = (mode == 2 && config.amNr) || ((mode == 4 || mode == 5 || mode == 6) && config.ssbNr)
        if nr != audioNrOn { audioNr.reset(); audioNrOn = nr }
        if nr, audioRate > 0 {
            audioNr.configure(rate: audioRate)
            audioNr.setMaxCutDb(mode == 2 ? config.amNrDepth : config.ssbNrDepth)
            audioNr.process(&pcm)
        }
    }

    /// Makeup and the optional AGC. **The limiter is not here** — it is in the
    /// sink, after the volume, which is where the plugin has it.
    ///
    /// It used to be here, and that made the same settings sound different on
    /// the two receivers. The plugin computes `softLimit(x · volume · makeup)`:
    /// the attenuation goes in before the nonlinearity. Limiting first and
    /// attenuating after put the knee at a fixed input level instead of one that
    /// moves with the knob, so at the 0.41 both are set to this app compressed
    /// AM peaks the plugin passed through linearly — quieter by 0.9 dB where the
    /// carrier AGC's look-ahead puts peaks, and 3.5 dB at full scale, from
    /// identical config on both sides. Same numbers, different arithmetic.
    ///
    /// The samples this leaves can exceed +/-1, which is fine: nothing between
    /// here and the limiter cares, and that headroom is the makeup's whole
    /// purpose.
    private func level(_ pcm: inout [Float]) {
        let makeup = (AudioLeveling.modeMakeup[mode] ?? 1) * audioGain
        let dt = audioRate > 0 ? Double(pcm.count) / (audioRate * (isStereoMode ? 2 : 1)) : 0
        let g = leveler.observe(pcm, makeup: makeup, dt: dt) * makeup
        guard g != 1 else { return }
        let gf = Float(g)
        for i in 0..<pcm.count { pcm[i] *= gf }
    }

    private func restartAudio() {
        guard audioRate > 0 else { return }
        // The chosen output, every time the graph is built. `start` is where
        // the device is bound, so a device changed while running takes effect
        // on the restart `applyConfig` asks for below.
        sink.deviceName = config.audioDevice
        do { try sink.start(sourceRate: audioRate, channels: isStereoMode ? 2 : 1) }
        catch { lastError = "audio: \(error.localizedDescription)" }
    }

    private func absorb(_ pkt: SpyClient.IQPacket) {
        guard pkt.format == .int16 else { return }   // we asked for int16
        // Measured on arrival, before the queue: the point is when the bytes
        // reached this process, not when it got round to them.
        let now = Date()
        if lastPacketAt != .distantPast {
            let gap = now.timeIntervalSince(lastPacketAt) * 1000
            if gap > maxPacketGapMs { maxPacketGapMs = gap }
        }
        lastPacketAt = now
        // A rolling ten-second window, so the number describes now rather than
        // the worst moment since the app started.
        if now.timeIntervalSince(gapWindowStart) > 10 {
            gapWindowStart = now
            maxPacketGapMs = 0
        }
        queue.async {
            self.tapIQ(pkt.body)
            if pkt.landed {
                // The retune reached the stream here, not when it was asked
                // for: over the iPad's USB the tuner takes about 110 ms, and
                // the window started at the request ran out before the new
                // station arrived. Same settling as at the request.
                self.muteUntil = max(self.muteUntil, Date().addingTimeInterval(self.mode == 2 ? 0.2 : 0.1))
                self.am.resetForRetune()
                self.other.resetForRetune()
                self.autoNotch.reset()
                self.audioNr.reset()
            }
            // Demodulate per packet, not per display frame: audio has to be
            // continuous, and the frame timer deliberately skips samples.
#if DRM_ENABLED
            let normalAudio = self.audioEnabled && !self.drmAudioActive
#else
            let normalAudio = self.audioEnabled
#endif
            if normalAudio, self.audioRate > 0 {
                var pcm = self.demodulate(pkt.body)
                if !pcm.isEmpty {
                    self.applyAutoNotch(&pcm)
                    self.level(&pcm)
                    // Measured here, after levelling and before the sink, so
                    // it describes what was demodulated rather than what came
                    // out of the volume control.
                    var sq = 0.0
                    for v in pcm { sq += Double(v) * Double(v) }
                    self.pcmRms = (sq / Double(pcm.count)).squareRoot()
                    // spyService.ts:1418 — silence while the window is open.
                    let silent = Date() < self.muteUntil
                    if silent {
                        for i in 0..<pcm.count { pcm[i] = 0 }
                    }
                    self.tapAudio(pcm)
                    self.sink.write(pcm)
                    // What the source lost around the command is made up here,
                    // where nobody can hear it (AudioSink.padToTarget).
                    if silent { self.sink.padToTarget() }
                }
            }
            // Independent of audioEnabled: a fax capture is not listening.
            self.feedFax(pkt.body)
#if DRM_ENABLED
            self.feedDrm(pkt.body)
#endif
        }
        // Not on the audio queue: the RMS pass walks every sample in the packet
        // and the trim below is a memmove, and the audio behind them would wait
        // for both.
        auxQueue.async {
            self.measure(pkt.body, gainDb: pkt.gainDb)
            self.iq.append(pkt.body)
            // A transform's worth twice over, plus however far behind the
            // audio the display is being drawn — 0.2 s at 456 kHz is about
            // 365 kB, and without it the delayed window would run off the back
            // of the buffer. Unbounded growth here is how a receiver quietly
            // turns into a memory leak.
            let behind = Int(self.displayDelaySeconds * Double(self.iqRate)) * 4
            let need = self.fftSize * 4 * 2 + max(0, behind)
            if self.iq.count > need {
                self.iq.removeSubrange(0 ..< (self.iq.count - need))
            }
        }
    }

    /// RSSI is the packet's mean power; SNR is the peak bin over the median
    /// bin of the last spectrum frame. Median rather than mean for the floor —
    /// a strong carrier drags a mean upward and would report its own presence
    /// as a worse noise floor.
    private func measure(_ body: Data, gainDb: UInt16) {
        let n = body.count / 4
        guard n > 0 else { return }
        var sumSq = 0.0
        body.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let base = raw.baseAddress!
            for i in 0..<n {
                let I = Double(base.loadUnaligned(fromByteOffset: i * 4, as: Int16.self).littleEndian)
                let Q = Double(base.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self).littleEndian)
                sumSq += I * I + Q * Q
            }
        }
        let meanP = sumSq / Double(n)
        let db = meanP > 1 ? 10 * log10(meanP / (32767.0 * 32767.0)) : -120
        // The server reports the gain it applied in the packet header, and the
        // plugin backs it out (spyService.ts:1313) so the reading describes the
        // signal rather than the receiver's own amplification. Same smoothing
        // as there, 0.9/0.1: at 0.8/0.2 the needle chased the modulation.
        let corrected = db - Double(gainDb)
        rssiDbfs = rssiDbfs * 0.9 + corrected * 0.1
        // Uncorrected, for the gain search to see a gain step land.
        gainLock.lock()
        packetPowerDb = db
        packetPowerAt = Date()
        let tap = gainTap
        gainLock.unlock()
        tap?(body)
    }

    /// Preset stepping, shared with the control endpoint. Returns the frequency
    /// landed on, or nil when there is nothing receivable to land on — the
    /// caller turns that into a 409 rather than a silent success.
    func stepPreset(_ dir: Int) -> UInt32? {
        let presets = Receiver.presets().sorted { $0.freq < $1.freq }
        guard !presets.isEmpty else { return nil }
        let cur = Double(frequency)
        let next: Receiver.Preset?
        if dir > 0 {
            next = presets.first { $0.freq > cur + 1 } ?? presets.first
        } else {
            next = presets.last { $0.freq < cur - 1 } ?? presets.last
        }
        guard let p = next else { return nil }
        mode = p.mode
        // A preset is a jump, so the window goes with it — the same rule the
        // preset list follows, kept here so the knob and the list agree.
        setFrequency(UInt32(max(0, p.freq)), recenter: true)
        p.selectAntenna()
        return UInt32(max(0, p.freq))
    }

    /// Audio-path instrumentation, on stderr every five seconds, behind
    /// DECKRX_AUDIO_DIAG=1. Kept rather than deleted for the same reason the
    /// ASRC counters were: "the audio breaks up" and "the audio is quiet" are
    /// different faults with the same description, and these four numbers —
    /// underruns, queue depth, packet gap, PCM level — separate them without
    /// another round of guessing.
    private var diagTimer: DispatchSourceTimer?
    /// RMS of the last buffer handed to the sink, against full scale. The one
    /// number that says whether quiet audio is the demodulator's doing or
    /// something after it.
    private var pcmRms: Double = 0
    func startAudioDiag() {
        diagTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: auxQueue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let line = String(format: "[diag] iq=%d audio=%.0f dec=%d underruns=%d gapMs=%.0f queue=%.3fs pcm=%.5f (%.1f dBFS) rssi=%.1f vol=%.2f\n",
                              self.iqRate, self.audioRate, self.audioDecimate,
                              self.audioUnderruns, self.maxPacketGapMs, self.sink.latencySeconds,
                              self.pcmRms, 20 * log10(max(self.pcmRms, 1e-9)),
                              self.rssiDbfs, self.volume)
            FileHandle.standardError.write(line.data(using: .utf8)!)
            self.diagClientLock.lock()
            let source = self.diagClient
            self.diagClientLock.unlock()
            if let rtl = source as? RtlTcpClient {
                FileHandle.standardError.write("[diag] \(rtl.diagLine())\n".data(using: .utf8)!)
            }
#if AIRSPYHF_ENABLED
            if let hf = source as? AirspyDevice {
                FileHandle.standardError.write("[diag] \(hf.diagLine())\n".data(using: .utf8)!)
            }
#endif
        }
        diagTimer = t
        t.resume()
    }

    private func startFrameTimer() {
        stopFrameTimer()
        let t = DispatchSource.makeTimerSource(queue: auxQueue)
        let period = 1.0 / Double(max(1, fps))
        t.schedule(deadline: .now() + period, repeating: period, leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.buildFrame() }
        frameTimer = t
        t.resume()
    }

    private func stopFrameTimer() {
        frameTimer?.cancel()
        frameTimer = nil
    }

    private func buildFrame() {
        // Where the audio has got to. Tracked here rather than in the trim so
        // there is one place the number comes from, and eased in so a display
        // that has just started does not lurch backwards.
        let target = audioEnabled ? sink.latencySeconds : 0
        displayDelaySeconds += (target - displayDelaySeconds) * 0.1
        // A gain search is stepping the level: keep the last frame (and the
        // smoothing state) rather than draw each step.
        if spectrumHeld(delay: displayDelaySeconds) { return }
        // Clamped to what is actually in hand: after a retune the buffer starts
        // empty, so the display begins live and slides back to the ear's own
        // delay as it refills, rather than showing nothing for a fifth of a
        // second.
        let behind = min(max(0, Int(displayDelaySeconds * Double(iqRate)) * 4),
                         max(0, iq.count - fftSize * 4))
        guard let fft, iq.count >= fftSize * 4,
              let bins = fft.process(int16IQ: behind > 0 ? iq.prefix(iq.count - behind) : iq,
                                     smoothAlpha: smoothAlpha) else { return }
        seq &+= 1
        // SNR from the frame we just built: peak over median. Free here, and
        // it saves a second FFT purely for the meter.
        let sorted = bins.sorted()
        let median = Double(sorted[sorted.count / 2])
        let peak = Double(sorted[sorted.count - 1])
        // Smoothed like the plugin's (spyService.ts:1321). Unsmoothed, this is
        // one FFT frame's peak-over-median and it flickers with the modulation.
        snrDb = snrDb * 0.9 + max(0, peak - median) * 0.1
        let frame = SpectrumFeed.Frame(bins: bins, iqRate: iqRate,
                                       centerFreq: deviceCenterHz, seq: seq,
                                       rawBins: fft.lastRaw, smoothAlpha: smoothAlpha)
        DispatchQueue.main.async { self.onFrame?(frame) }
    }
}

// MARK: automatic per-station gain

/// spyService.ts's onGainLanding / runGainSearch / saveStationGain, step for
/// step and with its timings, so the app and the plugin settle a station the
/// same way.
extension LocalRadio {
    /// A preset jump waits this long for the retune to reach the server.
    private static let gainJumpDelay = 0.15
    /// A VFO step waits for the dial to stop.
    private static let gainDwell = 1.0
    /// Ceiling on the wait for a gain step to show in the IQ.
    private static let gainSettle = 0.15
    /// A jump in whole-band packet power this big means the new gain arrived.
    private static let gainStepDb = 1.5
    private static let gainMeasure = 0.06
    private static let gainSearchFft = 4096
    /// How long the spectrum stays held after a search ends: the final gain's
    /// trip to the server and its settling (sendLiveGain's 250 ms in the plugin).
    static let spectrumHoldTail = 0.25

    /// auxQueue. True while the spectrum should keep its last frame.
    /// `delay` is how far behind the live IQ the display is drawn: the steps
    /// reach the drawn window that much later, so the hold ends that much later.
    func spectrumHeld(delay: Double) -> Bool {
        gainLock.lock(); defer { gainLock.unlock() }
        return gainSearching || Date() < spectrumHoldEnd.addingTimeInterval(delay)
    }

    /// The station being heard, as GainMemory files it.
    var gainKeyNow: String? {
        guard let dk = activeDeviceKey else { return nil }
        return GainSearch.key(deviceKey: dk, freqHz: Double(frequency), mode: mode)
    }

    var autoGain: Bool {
        get { config.autoGain }
        set {
            guard newValue != config.autoGain else { return }
            var c = config
            c.autoGain = newValue
            c.save()
            config = c
            onGainLanding(newValue ? "auto on" : "auto off")
            onState?()
        }
    }

    /// Where the station's gain comes from: saved, chosen by the search, or
    /// neither (the band's).
    var stationGainSource: GainMemory.Source? {
        gainKeyNow.flatMap { gainMemory.source($0) }
    }

    /// The Gain control. A gain set by hand is the station's own and is kept
    /// at once, auto gain on or off (user, 2026-10-16: gain is each station's,
    /// independent of the others); Station gain's clear hands it back to auto
    /// or the band. Only with no station to file it under (no receiver yet)
    /// does it go to the band's gain, as before.
    func setGainByHand(_ v: UInt32) {
        onMain {
            self.cancelGainSearch()
            if let key = self.gainKeyNow, self.deviceInfo != nil {
                self.gainMemory.save(key, Int(v))
                self.setStationGain(v, why: "hand, saved", force: true)
            } else {
                self.stationGain = nil
                var c = self.config
                if self.mode == 2 { c.amGain = v } else { c.fmGain = v }
                c.save()
                self.config = c
            }
        }
    }

    /// Keep the gain in force as this station's (preset's) own.
    @discardableResult
    func saveStationGain() -> Bool {
        guard let key = gainKeyNow, deviceInfo != nil else { return false }
        gainMemory.save(key, Int(gain))
        appLog("[gain] saved \(gain) for \(key)")
        onMain { self.onState?() }
        return true
    }

    /// Drop the station's saved (and auto) gain: search again with auto on,
    /// the band's gain with it off.
    @discardableResult
    func clearStationGain() -> Bool {
        guard let key = gainKeyNow, deviceInfo != nil else { return false }
        gainMemory.forget(key)
        appLog("[gain] cleared \(key)")
        onMain { self.onGainLanding("cleared"); self.onState?() }
        return true
    }

    /// Forget this station's gain and search again now.
    @discardableResult
    func researchGain() -> Bool {
        guard let key = gainKeyNow, deviceInfo != nil else { return false }
        gainMemory.forget(key)
        onMain { self.onGainLanding("research") }
        return true
    }

    private func onMain(_ f: @escaping () -> Void) {
        if Thread.isMainThread { f() } else { DispatchQueue.main.async(execute: f) }
    }

    private func cancelGainSearch() {
        gainLock.lock(); gainToken += 1; gainLock.unlock()
        gainDwell?.cancel(); gainDwell = nil
    }

    private var currentGainToken: Int {
        gainLock.lock(); defer { gainLock.unlock() }
        return gainToken
    }

    /// Make `g` the station's gain (nil: the band's) and send it if the
    /// server holds something else.
    private func setStationGain(_ g: UInt32?, why: String, force: Bool = false) {
        stationGain = g
        gainLock.lock(); let sent = lastSentGain; gainLock.unlock()
        if force || sent != gain {
            appLog("[gain] \(why) -> \(gain)")
            queue.async { self.sendGain() }
        }
        onState?()
    }

    /// The receiver arrived somewhere (retune, mode change, stream start).
    /// A saved gain first; with auto off the band's; then a remembered auto
    /// gain; failing all, a search — at once after a jump, once the dial has
    /// stopped after a step.
    func onGainLanding(_ why: String, immediate: Bool = true) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.onGainLanding(why, immediate: immediate) }
            return
        }
        cancelGainSearch()
        guard let info = deviceInfo, let key = gainKeyNow, info.maxGainIndex > 0 else { return }
        if gainMemory.source(key) == .saved, let g = gainMemory.recall(key) {
            setStationGain(UInt32(g), why: "saved (\(why))")
            return
        }
        guard config.autoGain else { setStationGain(nil, why: "band (\(why))"); return }
        let known = gainMemory.recall(key)
        let searchable = GainSearch.measureChannel(mode: mode) != nil && isConnected && canControl
        // An old remembered gain, or one from the rule before f3898dc, is
        // measured again (reception moves); as it is only when no search can run.
        if let g = known, gainMemory.autoFresh(key) || !searchable {
            setStationGain(UInt32(g), why: "remembered (\(why))")
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.startGainSearch() }
        if immediate && searchable {
            // Silent from the switch to the result (spyService.ts: a burst of
            // the old gain, silence, then the settled sound read as wrong).
            let until = Date().addingTimeInterval(Self.gainJumpDelay + Self.gainSettle + Self.gainMeasure + 0.1)
            queue.async { self.muteUntil = max(self.muteUntil, until) }
            gainDwell = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.gainJumpDelay, execute: work)
            return
        }
        // Under a turning dial the previous station's gain (maybe a weak
        // station's high one) is not left behind.
        setStationGain(known.map { UInt32($0) },
                       why: known != nil ? "remembered, stale (\(why))" : "band (\(why))")
        guard searchable else { return }
        gainDwell = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.gainDwell, execute: work)
    }

    /// Main thread: capture what the search needs, then run it off it.
    private func startGainSearch() {
        gainDwell = nil
        guard let info = deviceInfo, let key = gainKeyNow, info.maxGainIndex > 0,
              GainSearch.measureChannel(mode: mode) != nil, iqRate > 0 else { return }
        guard isConnected, canControl else {
            appLog("[gain] search skipped: connected \(isConnected) control \(canControl)")
            return
        }
        let token = currentGainToken
        let mode = self.mode, freq = frequency, rate = Double(iqRate), offset = vfoOffsetHz
        let decStage = decimationOffset + info.minIQDecimation
        gainQueue.async {
            self.runGainSearch(token: token, info: info, key: key, mode: mode, freq: freq,
                               rate: rate, offset: offset, decStage: decStage)
        }
    }

    /// gainQueue. Each step: send the gain, wait for the whole-band power to
    /// jump (or the ceiling), then average spectra and note the IQ peak.
    private func runGainSearch(token: Int, info: SpyClient.DeviceInfo, key: String, mode: Int,
                               freq: UInt32, rate: Double, offset: Double, decStage: UInt32) {
        let n = Self.gainSearchFft
        guard let fft = FFTPipeline(n) else { return }
        let maxGain = Int(info.maxGainIndex)
        let started = Date()
        var results: [GainSearch.Result] = []
        var settle: [String] = [], peaks: [String] = []
        // Filled by the tap on auxQueue, read here: under `lock`.
        let lock = NSLock()
        var buf = Data(), acc: [Double]? = nil, frames = 0, peak = 0, nearFull = 0, samples = 0
        let tap: (Data) -> Void = { body in
            lock.lock(); defer { lock.unlock() }
            buf.append(body)
            if buf.count > n * 8 { buf.removeSubrange(0 ..< (buf.count - n * 4)) }
            guard acc != nil else { return }
            body.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let c = raw.count / 2
                for i in 0..<c {
                    let v = abs(Int(raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self).littleEndian))
                    if v > peak { peak = v }
                    if v >= 32390 { nearFull += 1 }
                }
                samples += c
            }
            guard let b = fft.process(int16IQ: buf, smoothAlpha: 1) else { return }
            for i in 0..<n { acc![i] += pow(10, Double(b[i]) / 10) }
            frames += 1
        }
        let stale = { self.currentGainToken != token }
        gainLock.lock(); gainTap = tap; gainSearching = true; gainLock.unlock()
        defer {
            gainLock.lock()
            gainTap = nil
            gainSearching = false
            // The result (or the landing that cut the search short) is sent
            // just after this; hold over its settling as well.
            spectrumHoldEnd = Date().addingTimeInterval(Self.spectrumHoldTail)
            gainLock.unlock()
        }

        func measure(_ g: Int) -> Bool {
            if stale() { return false }
            let until = Date().addingTimeInterval(Self.gainSettle + Self.gainMeasure + 0.1)
            queue.async { self.muteUntil = max(self.muteUntil, until) }
            gainLock.lock(); let base = packetPowerDb; gainLock.unlock()
            let sentAt = Date()
            let digital = computeDigitalGain(deviceType: info.deviceType, deviceGain: UInt32(g),
                                             decimationStage: decStage, maxGainIndex: info.maxGainIndex)
            client.setSetting(.gain, UInt32(g))
            client.setSetting(.iqDigitalGain, digital)
            gainLock.lock(); lastSentGain = UInt32(g); gainLock.unlock()
            lock.lock(); acc = nil; lock.unlock()
            var seen = false
            while Date().timeIntervalSince(sentAt) < Self.gainSettle {
                gainLock.lock(); let p = packetPowerDb, at = packetPowerAt; gainLock.unlock()
                if at > sentAt && abs(p - base) >= Self.gainStepDb { seen = true; break }
                usleep(5_000)
            }
            if stale() { return false }
            settle.append("\(Int(Date().timeIntervalSince(sentAt) * 1000))\(seen ? "" : "*")")
            lock.lock(); acc = [Double](repeating: 0, count: n); frames = 0
            peak = 0; nearFull = 0; samples = 0; lock.unlock()
            gainLock.lock(); quietAcc = mode == 1 ? (0, 0) : nil; gainLock.unlock()
            usleep(useconds_t(Self.gainMeasure * 1_000_000))
            gainLock.lock(); let qa = quietAcc; quietAcc = nil; gainLock.unlock()
            if stale() { return false }
            lock.lock()
            let sum = acc, fr = frames, pk = peak, nf = nearFull, sm = samples
            acc = nil
            lock.unlock()
            let quietDb = qa.flatMap { $0.total > 0 && $0.quiet > 0 ? 10 * log10($0.quiet / $0.total) : nil }
            let peakDb = pk > 0 ? 20 * log10(Double(pk) / 32767) : -120
            peaks.append(String(format: "%d:%.1f/%.2f%%", g, peakDb, Double(nf) / Double(max(1, sm)) * 100))
            guard let s = sum, fr >= 2 else { return true }
            let avg = s.map { Float(10 * log10($0 / Double(fr) + 1e-30)) }
            if let lv = GainSearch.channelLevels(bins: avg, iqRate: rate, centreOffsetHz: offset, mode: mode) {
                results.append(.init(gain: g, cn: lv.cn, peakDb: peakDb,
                                     signalDb: lv.signalDb, floorDb: lv.floorDb, quietDb: quietDb))
            }
            return true
        }

        var measured: [Int] = []
        while let g = GainSearch.nextGainToMeasure(maxGain: maxGain, measured: measured, results: results) {
            measured.append(g)
            if !measure(g) { return }
        }
        let table = { results.sorted { $0.gain < $1.gain }
                        .map { String(format: "%d:%.1f", $0.gain, $0.cn) }.joined(separator: " ") }
        let quiets = results.sorted { $0.gain < $1.gain }
            .compactMap { r in r.quietDb.map { String(format: "%d:%.1f", r.gain, $0) } }.joined(separator: " ")
        guard let best = GainSearch.pickGain(results) else {
            let line = "search \(freq) mode=\(mode): no station to judge (C/N dB \(table()))  quiet dB \(quiets) — band gain"
            appLog("[gain] \(line)")
            DispatchQueue.main.async { self.lastGainSearch = line }
            DispatchQueue.main.async {
                guard !stale() else { return }
                self.setStationGain(nil, why: "band (no station)", force: true)
            }
            return
        }
        gainMemory.remember(key, best)
        let levels = results.sorted { $0.gain < $1.gain }
            .map { String(format: "%d:%.1f/%.1f", $0.gain, $0.signalDb ?? 0, $0.floorDb ?? 0) }.joined(separator: " ")
        let line = "search \(freq) mode=\(mode) -> \(best)  (C/N dB \(table()))  quiet dB \(quiets)  sig/floor dBFS \(levels)  " +
            "\(Int(Date().timeIntervalSince(started) * 1000)) ms, settle \(settle.joined(separator: "/"))" +
            "  peak dBFS/full \(peaks.joined(separator: " "))"
        appLog("[gain] \(line)")
        DispatchQueue.main.async { self.lastGainSearch = line }
        DispatchQueue.main.async {
            guard !stale() else { return }
            self.setStationGain(UInt32(best), why: "auto", force: true)
        }
    }
}
