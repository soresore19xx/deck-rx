import Foundation

struct RadioConfig: Codable, Equatable {
    var host = "127.0.0.1"
    /// 5555, SpyServer's own default, and deliberately NOT the plugin's 8888.
    ///
    /// Aligning it to 8888 on 2026-09-10 looked tidy and was a mistake: with the
    /// default host being loopback, 8888 is a port other things on this machine
    /// answer — nginx does here — so a config that had lost its host connected
    /// to something that is not a SpyServer and sat in "reconnecting..."
    /// forever. On 5555 nothing answers, the connection is refused at once, and
    /// the failure is legible. A default that cannot work should fail fast
    /// rather than plausibly.
    ///
    /// The port only matters until it is set, and it is always set: the plugin's
    /// config seeds it when one is present, and the address field takes it
    /// otherwise.
    var port = 5555
    /// Where the IQ comes from: "spyserver" — the address above — or "usb", an
    /// Airspy HF+ on this machine's own USB. The server stays the default: it
    /// is what every existing config means, and it is the only one of the two
    /// that works with the receiver in another room.
    ///
    /// One process owns a USB device at a time. Choosing "usb" here therefore
    /// takes it from anything else holding it — the plugin's own receiver
    /// included — rather than sharing it the way a SpyServer shares a stream.
    var source = "spyserver"
    /// The address each network source was last used with, the way SDR++ keeps
    /// one per source module. `host` / `port` above are the one in force;
    /// choosing a source through `selectSource` files them here and brings that
    /// source's own back. With one address for all sources, going from the HF+
    /// (SpyServer, 8888) to the V4 (rtl_tcp, 8890) meant retyping the port each
    /// way — and a SpyServer handshake sent at rtl_tcp is not refused but read
    /// as commands, one of which retunes the device to 0 Hz.
    var sourceAddrs: [String: SourceAddr] = [:]

    struct SourceAddr: Codable, Equatable {
        var host: String
        var port: Int
    }

    /// The sources in the order a list shows them, with the names shown.
    /// "usb" needs the Airspy library and is offered only by builds that have it.
    static let sourceNames: [(id: String, name: String)] = [
        ("spyserver", "SpyServer"), ("rtltcp", "RTL-TCP"), ("usb", "Airspy HF+ (USB)"),
        ("rtlusb", "RTL-SDR (USB)"),
    ]
    /// The two device sources — the Airspy on a Mac's USB, the RTL-SDR on an
    /// iPad's — have no address; the network one stays in the fields, dormant.
    static func hasAddress(_ id: String) -> Bool { id != "usb" && id != "rtlusb" }
    /// The RTL-SDR's own sources, rtl_tcp and the dongle on this USB: the
    /// client sets the chip's sample rate itself, so any rate in its windows
    /// can be asked for — not only a SpyServer's halvings of one maximum.
    static func takesAnyRate(_ id: String) -> Bool { id == "rtltcp" || id == "rtlusb" }
    static func sourceName(_ id: String) -> String {
        sourceNames.first { $0.id == id }?.name ?? id
    }

    /// Switch source, carrying each one's address with it. A source never used
    /// before keeps the host (both receivers usually sit on the same machine)
    /// and takes its protocol's port: 8890 for rtl_tcp (`defaultPort` in
    /// src/iqClient.ts). "usb" has no address; the network one stays in the
    /// fields, dormant, for coming back to.
    mutating func selectSource(_ s: String) {
        guard s != source else { return }
        if RadioConfig.hasAddress(source) { sourceAddrs[source] = SourceAddr(host: host, port: port) }
        source = s
        guard RadioConfig.hasAddress(s) else { return }
        if let a = sourceAddrs[s] {
            host = a.host
            port = a.port
        } else if s == "rtltcp" {
            port = Int(RadioConfig.rtlTcpDefaultPort)
        }
    }

    /// Set the address of the source in force, and remember it as that
    /// source's. Every place an address is typed goes through here.
    mutating func setAddress(host h: String? = nil, port p: Int? = nil) {
        if let h { host = h }
        if let p { port = p }
        if RadioConfig.hasAddress(source) { sourceAddrs[source] = SourceAddr(host: host, port: port) }
    }

    /// rtl_tcp's port here: the V4 is served on 8890, next to the HF+'s 8888,
    /// not on rtl_tcp's own 1234.
    static let rtlTcpDefaultPort: UInt16 = 8890

    /// Links that actually came up — source, address and the device found
    /// there — newest first, so a receiver used once is a pick from a list
    /// rather than three fields typed again (asked 2026-10-23, when the V4
    /// moved between SpyServer on the server VM and rtl_tcp on the iPad itself).
    /// Kept in UserDefaults, not in this file: it is written on every connect,
    /// and a config change rebuilds the demodulators right as the stream starts.
    struct RecentLink: Codable, Equatable {
        var source: String
        var host: String
        var port: Int
        var device: String

        var label: String {
            "\(RadioConfig.sourceName(source))  \(host):\(port)" + (device.isEmpty ? "" : "  \(device)")
        }
        func sameLink(_ o: RecentLink) -> Bool {
            source == o.source && host == o.host && port == o.port
        }
    }
    static let recentLinksKey = "recentLinks"
    static let recentLinksMax = 8

    static func recentLinks() -> [RecentLink] {
        guard let d = UserDefaults.standard.data(forKey: recentLinksKey),
              let l = try? JSONDecoder().decode([RecentLink].self, from: d) else { return [] }
        return l
    }

    /// File a link that came up. The same source, host and port moves to the
    /// top and takes the device seen this time.
    static func rememberLink(_ link: RecentLink) {
        var l = recentLinks().filter { !$0.sameLink(link) }
        l.insert(link, at: 0)
        if l.count > recentLinksMax { l.removeLast(l.count - recentLinksMax) }
        if let d = try? JSONEncoder().encode(l) { UserDefaults.standard.set(d, forKey: recentLinksKey) }
    }

    /// Put a remembered link in force: its source, and that address as the
    /// source's own.
    mutating func useLink(_ link: RecentLink) {
        selectSource(link.source)
        setAddress(host: link.host, port: link.port)
    }
    var frequencyHz: Double = 1_134_000
    var mode = 2
    /// RF gain index, kept per demod family the way the plugin keeps it
    /// (spyService.ts:107). AM is usually pulled down to dodge IMD from a
    /// strong medium-wave neighbour while FM wants all of it, and one number
    /// cannot be both. nil means "never chosen here", which resolves to the
    /// device's own maxGainIndex — what the plugin seeds them with on the first
    /// DeviceInfo (spyService.ts:469).
    var amGain: UInt32?
    var fmGain: UInt32?
    var volume: Double = 0.9
    var muted = false
    /// Offset from the device's MinimumIQDecimation, SDR++'s srId.
    ///
    /// A NUMBER OF HALVINGS, not a rate — so one value means different things
    /// on different frontends: 0 is 912 kHz on an Airspy HF+ and 2.4 MHz on an
    /// RTL-SDR Blog V4. Hence `devices` below.
    var iqDecimation: UInt32 = 1
    /// The RTL2832U rate that `iqDecimation` halves from, on the RTL-SDR's own
    /// sources (`takesAnyRate`). A SpyServer reports its own maximum and this
    /// is not consulted there.
    var rtlSampleRate: UInt32 = RtlRates.defaultRate

    /// Per-receiver overrides, keyed `deviceType:deviceSerial`.
    ///
    /// SDR++ keys a `devices` map by name and serial in every source config it
    /// writes (spyserver_config.json, rtl_sdr_config.json, airspyhf_config.json).
    /// deck-rx borrowed `srId` from it but not this, and on 2026-09-21 that cost
    /// an afternoon: pointing Solo at a second SpyServer carrying a V4 reused the
    /// HF+'s `iqDecimation: 0`, asked the server for 2.4 MHz, never tuned at all
    /// (`deviceFreqHz` stayed at its default) and produced nothing but noise.
    var devices: [String: DeviceProfile] = [:]

    /// What differs per receiver. Everything absolute — frequency, bandwidth,
    /// volume — stays at the top level, because it means the same thing
    /// wherever it is applied.
    struct DeviceProfile: Codable, Equatable {
        var iqDecimation: UInt32?
        var rtlSampleRate: UInt32?
        var amGain: UInt32?
        var fmGain: UInt32?
        /// Also a divisor rather than a rate, so it travels badly for exactly
        /// the same reason `iqDecimation` does: 4 gives 228 kHz of audio on an
        /// HF+ at full rate and 37.5 kHz on a V4 at 150 kHz — and 37.5 kHz
        /// cannot carry FM stereo's 38 kHz subcarrier at all.
        var audioDecimate: Int?
        /// Gain per band (`GainBand` raw values), and within a band per AM /
        /// the rest. `amGain` / `fmGain` above stay as the fallback for a band
        /// with nothing filed yet. The plugin writes the same shape.
        var gains: [String: BandGain]?
    }

    struct BandGain: Codable, Equatable {
        var am: UInt32?
        var fm: UInt32?
    }

    /// Stable identity for a connected receiver. The type alone will not do:
    /// two RTL-SDR dongles on one host are both type 3.
    static func deviceKey(type: UInt32, serial: UInt32) -> String {
        String(format: "%u:%08X", type, serial)
    }
    /// SpyServer's device type 3, an RTL-SDR, as `deviceKey` spells it. Only
    /// these profiles carry an `rtlSampleRate`.
    static let rtlKeyPrefix = "3:"

    /// Adopt a stored profile. Returns what changed, so the caller can tell a
    /// first sighting (nothing stored) from a restore.
    mutating func applyProfile(for key: String) -> Bool {
        guard let p = devices[key] else { return false }
        if let v = p.iqDecimation  { iqDecimation = v }
        if let v = p.rtlSampleRate { rtlSampleRate = v }
        if let v = p.amGain        { amGain = v }
        if let v = p.fmGain        { fmGain = v }
        if let v = p.audioDecimate { audioDecimate = v }
        return true
    }

    /// The profile that the values in force describe.
    ///
    /// One place builds it, so that a caller comparing against what is stored
    /// cannot quietly leave a field out. LocalRadio's reconcile did exactly
    /// that — it built a profile from three of the four fields — and the
    /// `audioDecimate` that `adopt` had just filed was overwritten with
    /// nothing on the next settings change. Measured on 2026-09-21: the V4's
    /// stored profile came back as three keys, so its audio divisor was not
    /// per-receiver at all.
    ///
    /// The gains in force are filed under the band `freqHz` falls in; the other
    /// bands' slots are carried over from what is stored for `key`.
    func profileInForce(for key: String, freqHz: Double) -> DeviceProfile {
        var gains = devices[key]?.gains ?? [:]
        gains[GainBand.of(freqHz).rawValue] = BandGain(am: amGain, fm: fmGain)
        return DeviceProfile(iqDecimation: iqDecimation,
                             rtlSampleRate: key.hasPrefix(Self.rtlKeyPrefix) ? rtlSampleRate : nil,
                             amGain: amGain,
                             fmGain: fmGain, audioDecimate: audioDecimate, gains: gains)
    }

    /// Record the values in force as this receiver's profile.
    mutating func captureProfile(for key: String, freqHz: Double) {
        devices[key] = profileInForce(for: key, freqHz: freqHz)
    }

    var jpRegion = "kanto"

    var tuneStepHz: Double = 9000
    /// Per-mode step, keyed by mode index as a string — the plugin's shape, so
    /// the two files stay readable by each other.
    var tuneStepByMode: [String: Double] = [:]

    var amBandwidthHz: Double = 9000
    /// On, as DEFAULT_AM_OPTIONS has it (spyService.ts:78). Carrier AGC is what
    /// makes a weak station and a strong one arrive at the same loudness, so
    /// starting with it off meant a fresh install of this app sounded quieter
    /// and less even than the plugin on the same signal, for no stated reason.
    var amCarrierAgc = true
    /// Off, as the plugin and SDR++ both default it (spyService.ts:85).
    /// Synchronous detection is worth turning on for a fading shortwave
    /// carrier; it is not what a first run should assume.
    var amSync = false
    /// Cut steady tones (heterodyne whistles, mains hum) out of AM / of USB and
    /// LSB. Off, as the plugin has them (DEFAULT_AM_OPTIONS / DEFAULT_SSB_OPTIONS):
    /// a held note in music is a steady tone too. AutoNotch.swift.
    var amAutoNotch = false
    var ssbAutoNotch = false
    /// Audio noise reduction (AudioNr.swift) for AM / for USB, LSB and CW. Off,
    /// as in the plugin: on a weak station it dulls the treble with the hiss.
    var amNr = false
    var ssbNr = false
    /// The most the NR turns a bin down, dB. 15 is what it was before it could
    /// be chosen; shallower keeps more of the treble and more of the hiss.
    var amNrDepth: Double = 15
    var ssbNrDepth: Double = 15
    /// USB / LSB AGC (Demods.swift setSsbAgc). Off, as in the plugin: turning
    /// it on changes how loud SSB is.
    var ssbAgc = false
    /// 250 kHz: full Carson for a broadcast, which is 2 x (75 kHz deviation +
    /// 53 kHz of MPX) = 256. Narrower throws the outer sidebands away, and with
    /// them the L-R subcarrier that carries the stereo. Measured on a 75 kHz
    /// signal: 150 kHz gives 23.7 dB of separation, 200 gives 34.1, 250 gives
    /// 59.2. The old 150 was chosen for adjacent-channel rejection without
    /// anyone checking what it cost the thing FM is listened to for.
    var fmBandwidthHz: Double = 250_000
    /// Narrow FM (and DSB, which rides its path) had no width of its own and
    /// took the broadcast one: a 250 kHz IF on a 12.5 kHz channel, so a
    /// station 25 kHz off came straight through (60 dB of SINAD lost on the
    /// quality bench, 2026-10-25). 12.5 kHz is SDR++'s NFM default.
    var nfmBandwidthHz: Double = 12_500
    var fmStereo = true
    var fmIfnr = false
    /// "50us" (JP/EU) or "75us" (US). Stored as the plugin stores it, and
    /// defaulting as the plugin does (DEFAULT_FM_OPTIONS): this said "75us"
    /// until 2026-10-21, so a fresh install played Japanese FM a little dull.
    var fmDeemphasis = "50us"
    var fmHighPass = false
    var fmLowPass = false
    /// SDR++'s slider units, as the plugin stores them: attack 1..200, decay
    /// 1..20, converted to a per-sample alpha at apply time. 50 and 5 are
    /// DEFAULT_AM_OPTIONS (spyService.ts:76).
    var amAgcAttack: Double = 50
    var amAgcDecay: Double = 5
    var ssbBandwidthHz: Double = 2400
    var cwBfoHz: Double = 700
    /// "preset" walks the store; "vfo" steps by tuneStepHz. The plugin's own
    /// wording, so the two files stay readable by each other.
    /// SDR++'s centre-tuning switch — the crosshair beside its readout. On, a
    /// tune moves the receiver so the station lands in the middle of the
    /// spectrum; off, the window stays put and only the demodulator's offset
    /// inside it moves. Off is the default because a window that jumps under
    /// the pointer cannot be aimed with, which is the same reason
    /// `Receiver.tune` defaults `recenter` to false.
    var centerTuning = false

    var tuneMode = "preset"
    var autoSyncSdrpp = false
    /// Empty means the system default output. A name that no longer exists
    /// falls back to the default rather than going silent.
    var audioDevice = ""
    /// "min", "middle" or "max". Applied at construction — every constraint
    /// constant and font size is baked in when the window is built — so
    /// changing it swaps in a freshly built view rather than taking a relaunch.
    /// Read and written by both bundles: it describes the window, not the radio.
    var uiScale = "max"
    /// The sync hub(s), comma-separated: "host", "host:port" or a URL; the
    /// port defaults to 8772. Empty (the default) is no sync. See docs/sync.md.
    var syncHubs = ""
    /// The antenna selector's host(s), comma-separated like `syncHubs`; the
    /// port defaults to 8790. Empty (the default) is no selector. See
    /// docs/antenna-selector.md.
    var antselHosts = ""
    /// The selector input (1...4) a preset with none of its own switches to;
    /// 0 (the default) leaves the selector alone.
    var antselDefault = 0
    /// Fraction of the spectrum panel given to the trace; the rest is the
    /// waterfall. Dragged on the rail between the two, and kept because how
    /// much history a band is worth is a habit, not a per-session decision.
    var spectrumSplit: Double = 0.45
    /// The display's own settings: the dB window the trace is drawn in, the
    /// zoom, and how far back the waterfall reaches. Kept because they are
    /// ridden constantly and were rebuilt from scratch on every launch — a
    /// receiver that came up on a band you had already set the window for
    /// showed a flat line until you set it again. Defaults match the FFT
    /// dial's on the deck, so the two displays start out saying the same
    /// thing about the same signal.
    var spectrumDbFloor: Double = -160
    var spectrumDbCeil: Double = -1
    var spectrumZoom: Double = 1
    /// The transform itself: how big, how often, and how much frame-to-frame
    /// averaging (a divisor — 1 is off, larger is slower). The Mac's toolbar
    /// has written these since it had one; they simply had nowhere to live, so
    /// every launch started at the defaults again.
    var spectrumFftSize = 4096
    var spectrumFps = 30
    /// SDR++'s "FFT smoothing speed", and the plugin's (spectrumFeed.ts:51):
    /// **larger follows the trace faster**, which is less averaging, and the
    /// coefficient is normalised by the frame rate so changing the rate changes
    /// how often the trace is drawn rather than how smooth it is.
    /// alpha = min(1, speed / (fps * 10)).
    var spectrumSmoothSpeed: Double = 30
    var waterfallSeconds: Double = 45
    /// The IQ width the receiver last reported. Kept so the display can place
    /// the presets on a scale at startup, before any frame — and even with the
    /// plugin down, when there is no status feed to ask.
    var spectrumSpanHz: Double = 0

    var audioDecimate = 4
    var audioGain: Double = 1
    var levelingEnabled = false
    /// Automatic per-station RF gain (GainSearch.swift); the plugin's
    /// cfg.autoGain, on by default there too.
    var autoGain = true
    /// Come up receiving instead of waiting for DIRECT to be pressed. A machine
    /// whose job is to be a receiver should not need a click to become one, and
    /// it is the only way to drive the app on a box nobody sits at.
    var autoDirect = false
    /// Same for the audio path. Ignored unless autoDirect is on — there is
    /// nothing to demodulate otherwise.
    var autoAudio = false

    /// Seconds of tau for the de-emphasis IIR.
    /// Zero when the setting is "off", as the plugin has it
    /// (spyService.ts:855) — the sheet offers off / 50us / 75us and "off" has
    /// to mean off. This used to fall through to 75 µs for anything that was
    /// not "50us", so the option could not be turned off at all.
    var deemphasisTau: Double {
        switch fmDeemphasis {
        case "50us": return 50e-6
        case "75us": return 75e-6
        default:     return 0
        }
    }

    /// The band a step is filed under. AM is split because 9 kHz is the medium
    /// wave raster and 5 kHz the short-wave one; everything else has one raster
    /// per mode. spyService.ts:196.
    static func stepBand(ofHz hz: Double) -> String {
        if hz < 1_800_000 { return "mw" }      // long and medium wave
        if hz < 30_000_000 { return "sw" }     // the rest of HF
        return "vhf"
    }

    /// The key a remembered step is filed under — the plugin's own shape, so
    /// the two config files stay readable by each other. spyService.ts:233.
    static func stepKey(mode: Int, hz: Double) -> String {
        mode == 2 ? "2:\(stepBand(ofHz: hz))" : String(mode)
    }

    /// The step a band is channelised on, for when nothing has been chosen.
    /// spyService.ts:218. Japanese FM sits on a 100 kHz raster; tuning it in
    /// 9 kHz — which is what a bare `tuneStepHz` gave every mode here — takes
    /// eleven presses to reach the next station.
    static func defaultStep(mode: Int, hz: Double) -> Double? {
        switch mode {
        case 1: return 100_000                                       // WFM
        case 0: return 12_500                                        // NFM
        case 2: return stepBand(ofHz: hz) == "sw" ? 5_000 : 9_000    // AM
        case 4, 6: return 1_000                                      // USB / LSB
        case 5: return 100                                           // CW
        default: return nil
        }
    }

    /// The steps worth offering in a mode, so a picker never lists a raster the
    /// band has no use for: WFM never wants 100 Hz and CW never wants 1 MHz.
    /// spyService.ts:181-185 and :237, value for value.
    static func stepValues(for mode: Int) -> [Double] {
        switch mode {
        case 1:    return [10_000, 25_000, 50_000, 100_000, 200_000, 500_000, 1_000_000]
        case 0:    return [1_000, 5_000, 9_000, 10_000, 12_500, 25_000, 50_000, 100_000]
        case 2:    return [100, 1_000, 5_000, 9_000, 10_000, 25_000]
        case 4, 6: return [50, 100, 500, 1_000, 5_000, 10_000]
        case 5:    return [10, 50, 100, 500, 1_000]
        default:   return [10, 50, 100, 500, 1_000, 5_000, 9_000, 10_000, 12_500,
                           25_000, 50_000, 100_000, 200_000, 500_000, 1_000_000]
        }
    }

    /// What was last chosen for this mode and band, or the band's own raster,
    /// or the current step. spyService.ts:1070.
    func step(for mode: Int, hz: Double) -> Double {
        let key = Self.stepKey(mode: mode, hz: hz)
        if let v = tuneStepByMode[key], v > 0 { return v }
        // A config written before AM was split by band carries a bare "2".
        // That value was chosen on medium wave, which is where the old default
        // sat, so it belongs to that band.
        if key == "2:mw", let v = tuneStepByMode["2"], v > 0 { return v }
        if let d = Self.defaultStep(mode: mode, hz: hz) { return d }
        return tuneStepHz
    }

    /// 0 NFM and 1 WFM are the FM family; 3 DSB rides the NFM path, as it
    /// does in the plugin.
    func bandwidth(for mode: Int) -> Double {
        switch mode {
        case 1:       return fmBandwidthHz
        case 0, 3:    return nfmBandwidthHz
        case 4, 5, 6: return ssbBandwidthHz   // USB CW LSB, as statusFeed.ts has it
        default:      return amBandwidthHz
        }
    }


    /// Declaring any initialiser suppresses the implicit one, and every
    /// property already carries its default.
    init() {}

    /// The single `gain` this file carried before AM and FM were told apart.
    /// Not a property any more, so the synthesised keys no longer name it.
    private enum LegacyKeys: String, CodingKey { case gain, spectrumSmooth }

    /// Decoded key by key, each falling back to its default.
    ///
    /// The synthesised initialiser treats a missing key as an error, so adding
    /// one field made every older file fail to decode as a whole and fall back
    /// to defaults — silently, and for every setting at once. On a machine with
    /// no plugin to seed from, that turned autoDirect off and the receiver
    /// simply never connected, with the file on disk still saying it should.
    init(from decoder: Decoder) throws {
        let d = RadioConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = (try? c.decodeIfPresent(String.self, forKey: .host)) .flatMap { $0 } ?? d.host
        port = (try? c.decodeIfPresent(Int.self, forKey: .port)) .flatMap { $0 } ?? d.port
        source = (try? c.decodeIfPresent(String.self, forKey: .source)) .flatMap { $0 } ?? d.source
        sourceAddrs = (try? c.decodeIfPresent([String: SourceAddr].self, forKey: .sourceAddrs)) .flatMap { $0 } ?? d.sourceAddrs
        frequencyHz = (try? c.decodeIfPresent(Double.self, forKey: .frequencyHz)) .flatMap { $0 } ?? d.frequencyHz
        mode = (try? c.decodeIfPresent(Int.self, forKey: .mode)) .flatMap { $0 } ?? d.mode
        // A file written before AM and FM were told apart carries one `gain`.
        // It belongs to AM: that is the mode it would have been lowered in.
        // Same migration as spyService.ts:626.
        let legacyGain: UInt32? = (try? decoder.container(keyedBy: LegacyKeys.self))
            .flatMap { (try? $0.decodeIfPresent(UInt32.self, forKey: .gain)) ?? nil }
        amGain = (try? c.decodeIfPresent(UInt32.self, forKey: .amGain)) .flatMap { $0 } ?? legacyGain
        fmGain = (try? c.decodeIfPresent(UInt32.self, forKey: .fmGain)) .flatMap { $0 }
        volume = (try? c.decodeIfPresent(Double.self, forKey: .volume)) .flatMap { $0 } ?? d.volume
        muted = (try? c.decodeIfPresent(Bool.self, forKey: .muted)) .flatMap { $0 } ?? d.muted
        iqDecimation = (try? c.decodeIfPresent(UInt32.self, forKey: .iqDecimation)) .flatMap { $0 } ?? d.iqDecimation
        rtlSampleRate = (try? c.decodeIfPresent(UInt32.self, forKey: .rtlSampleRate)) .flatMap { $0 } ?? d.rtlSampleRate
        devices = (try? c.decodeIfPresent([String: DeviceProfile].self, forKey: .devices)) .flatMap { $0 } ?? d.devices
        jpRegion = (try? c.decodeIfPresent(String.self, forKey: .jpRegion)) .flatMap { $0 } ?? d.jpRegion
        tuneStepHz = (try? c.decodeIfPresent(Double.self, forKey: .tuneStepHz)) .flatMap { $0 } ?? d.tuneStepHz
        tuneStepByMode = (try? c.decodeIfPresent([String: Double].self, forKey: .tuneStepByMode)) .flatMap { $0 } ?? d.tuneStepByMode
        amBandwidthHz = (try? c.decodeIfPresent(Double.self, forKey: .amBandwidthHz)) .flatMap { $0 } ?? d.amBandwidthHz
        amCarrierAgc = (try? c.decodeIfPresent(Bool.self, forKey: .amCarrierAgc)) .flatMap { $0 } ?? d.amCarrierAgc
        amSync = (try? c.decodeIfPresent(Bool.self, forKey: .amSync)) .flatMap { $0 } ?? d.amSync
        amAutoNotch = (try? c.decodeIfPresent(Bool.self, forKey: .amAutoNotch)) .flatMap { $0 } ?? d.amAutoNotch
        ssbAutoNotch = (try? c.decodeIfPresent(Bool.self, forKey: .ssbAutoNotch)) .flatMap { $0 } ?? d.ssbAutoNotch
        amNr = (try? c.decodeIfPresent(Bool.self, forKey: .amNr)) .flatMap { $0 } ?? d.amNr
        ssbNr = (try? c.decodeIfPresent(Bool.self, forKey: .ssbNr)) .flatMap { $0 } ?? d.ssbNr
        amNrDepth = (try? c.decodeIfPresent(Double.self, forKey: .amNrDepth)) .flatMap { $0 } ?? d.amNrDepth
        ssbNrDepth = (try? c.decodeIfPresent(Double.self, forKey: .ssbNrDepth)) .flatMap { $0 } ?? d.ssbNrDepth
        ssbAgc = (try? c.decodeIfPresent(Bool.self, forKey: .ssbAgc)) .flatMap { $0 } ?? d.ssbAgc
        fmBandwidthHz = (try? c.decodeIfPresent(Double.self, forKey: .fmBandwidthHz)) .flatMap { $0 } ?? d.fmBandwidthHz
        nfmBandwidthHz = (try? c.decodeIfPresent(Double.self, forKey: .nfmBandwidthHz)) .flatMap { $0 } ?? d.nfmBandwidthHz
        fmStereo = (try? c.decodeIfPresent(Bool.self, forKey: .fmStereo)) .flatMap { $0 } ?? d.fmStereo
        fmIfnr = (try? c.decodeIfPresent(Bool.self, forKey: .fmIfnr)) .flatMap { $0 } ?? d.fmIfnr
        fmDeemphasis = (try? c.decodeIfPresent(String.self, forKey: .fmDeemphasis)) .flatMap { $0 } ?? d.fmDeemphasis
        fmHighPass = (try? c.decodeIfPresent(Bool.self, forKey: .fmHighPass)) .flatMap { $0 } ?? d.fmHighPass
        fmLowPass = (try? c.decodeIfPresent(Bool.self, forKey: .fmLowPass)) .flatMap { $0 } ?? d.fmLowPass
        amAgcAttack = (try? c.decodeIfPresent(Double.self, forKey: .amAgcAttack)) .flatMap { $0 } ?? d.amAgcAttack
        amAgcDecay = (try? c.decodeIfPresent(Double.self, forKey: .amAgcDecay)) .flatMap { $0 } ?? d.amAgcDecay
        ssbBandwidthHz = (try? c.decodeIfPresent(Double.self, forKey: .ssbBandwidthHz)) .flatMap { $0 } ?? d.ssbBandwidthHz
        cwBfoHz = (try? c.decodeIfPresent(Double.self, forKey: .cwBfoHz)) .flatMap { $0 } ?? d.cwBfoHz
        centerTuning = (try? c.decodeIfPresent(Bool.self, forKey: .centerTuning)) .flatMap { $0 } ?? d.centerTuning
        tuneMode = (try? c.decodeIfPresent(String.self, forKey: .tuneMode)) .flatMap { $0 } ?? d.tuneMode
        autoSyncSdrpp = (try? c.decodeIfPresent(Bool.self, forKey: .autoSyncSdrpp)) .flatMap { $0 } ?? d.autoSyncSdrpp
        audioDevice = (try? c.decodeIfPresent(String.self, forKey: .audioDevice)) .flatMap { $0 } ?? d.audioDevice
        uiScale = (try? c.decodeIfPresent(String.self, forKey: .uiScale)) .flatMap { $0 } ?? d.uiScale
        syncHubs = (try? c.decodeIfPresent(String.self, forKey: .syncHubs)) .flatMap { $0 } ?? d.syncHubs
        antselHosts = (try? c.decodeIfPresent(String.self, forKey: .antselHosts)) .flatMap { $0 } ?? d.antselHosts
        antselDefault = (try? c.decodeIfPresent(Int.self, forKey: .antselDefault)) .flatMap { $0 } ?? d.antselDefault
        spectrumSplit = (try? c.decodeIfPresent(Double.self, forKey: .spectrumSplit)) .flatMap { $0 } ?? d.spectrumSplit
        spectrumDbFloor = (try? c.decodeIfPresent(Double.self, forKey: .spectrumDbFloor)) .flatMap { $0 } ?? d.spectrumDbFloor
        spectrumDbCeil = (try? c.decodeIfPresent(Double.self, forKey: .spectrumDbCeil)) .flatMap { $0 } ?? d.spectrumDbCeil
        spectrumZoom = (try? c.decodeIfPresent(Double.self, forKey: .spectrumZoom)) .flatMap { $0 } ?? d.spectrumZoom
        spectrumFftSize = (try? c.decodeIfPresent(Int.self, forKey: .spectrumFftSize)) .flatMap { $0 } ?? d.spectrumFftSize
        spectrumFps = (try? c.decodeIfPresent(Int.self, forKey: .spectrumFps)) .flatMap { $0 } ?? d.spectrumFps
        // The old key held a divisor — alpha = 1 / value — which ran the other
        // way: larger meant smoother. Converted at the frame rate it was stored
        // with, so a file written under the old meaning keeps the trace it had.
        if let sp = (try? c.decodeIfPresent(Double.self, forKey: .spectrumSmoothSpeed)) .flatMap({ $0 }) {
            spectrumSmoothSpeed = sp
        } else if let old = (try? decoder.container(keyedBy: LegacyKeys.self))
            .flatMap({ (try? $0.decodeIfPresent(Double.self, forKey: .spectrumSmooth)) ?? nil }), old > 0 {
            spectrumSmoothSpeed = min(1000, max(1, (1 / old) * Double(spectrumFps) * 10))
        } else {
            spectrumSmoothSpeed = d.spectrumSmoothSpeed
        }
        waterfallSeconds = (try? c.decodeIfPresent(Double.self, forKey: .waterfallSeconds)) .flatMap { $0 } ?? d.waterfallSeconds
        spectrumSpanHz = (try? c.decodeIfPresent(Double.self, forKey: .spectrumSpanHz)) .flatMap { $0 } ?? d.spectrumSpanHz
        audioDecimate = (try? c.decodeIfPresent(Int.self, forKey: .audioDecimate)) .flatMap { $0 } ?? d.audioDecimate
        audioGain = (try? c.decodeIfPresent(Double.self, forKey: .audioGain)) .flatMap { $0 } ?? d.audioGain
        levelingEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .levelingEnabled)) .flatMap { $0 } ?? d.levelingEnabled
        autoGain = (try? c.decodeIfPresent(Bool.self, forKey: .autoGain)) .flatMap { $0 } ?? d.autoGain
        autoDirect = (try? c.decodeIfPresent(Bool.self, forKey: .autoDirect)) .flatMap { $0 } ?? d.autoDirect
        autoAudio = (try? c.decodeIfPresent(Bool.self, forKey: .autoAudio)) .flatMap { $0 } ?? d.autoAudio
    }

    // MARK: persistence

    /// `DECK_RX_RECEIVER_CONFIG` redirects this file, and the test runner sets it.
    ///
    /// Without it the runner wrote the user's live settings: it builds these
    /// sources into a plain binary, several tests construct a `LocalRadio`, and
    /// the config's `didSet` reaches a `save()`. On 2026-09-10 that replaced a
    /// working `host` with the loopback default twice in one evening, and the app
    /// then sat reconnecting against a machine with no SpyServer on it. A test
    /// run must not be able to touch what the user is listening with.
    private static let ownPath: String = {
        if let p = ProcessInfo.processInfo.environment["DECK_RX_RECEIVER_CONFIG"],
           !p.isEmpty {
            let dir = URL(fileURLWithPath: p).deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return p
        }
        let dir = Plat.appSupport.appendingPathComponent("deck-rx")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("receiver.json").path
    }()

    /// Whether `ownPath` is a file the caller named, which is the caller's to
    /// write whatever this process is (`Plat.writesUserFiles`).
    private static let ownPathIsCallers =
        !(ProcessInfo.processInfo.environment["DECK_RX_RECEIVER_CONFIG"] ?? "").isEmpty

    private static var pluginPath: String {
        Receiver.pluginDir.appendingPathComponent("config.json").path
    }

    /// The app's own file wins when it exists — it is the record of what the
    /// user did here. The plugin's config is the seed for a first run, so a
    /// machine that has both does not start from scratch.
    static func load() -> RadioConfig {
        var c = loadOwn() ?? loadFromPlugin() ?? RadioConfig()
        // A launch from another machine (devicectl, the deploy script) passes
        // DECKRX_LAUNCH_MUTED=1 and comes up muted, and stays so until someone
        // in the room unmutes. The stored mute is not a safe guess about a
        // device nobody is next to: on 2026-10-10 it had been cleared since it
        // was last read, and a remote relaunch played at full volume.
        if ProcessInfo.processInfo.environment["DECKRX_LAUNCH_MUTED"] == "1", !c.muted {
            c.muted = true
            c.save()
        }
        return c
    }

    private static func loadOwn() -> RadioConfig? {
        guard let d = FileManager.default.contents(atPath: ownPath) else { return nil }
        return try? JSONDecoder().decode(RadioConfig.self, from: d)
    }

    /// Reads the plugin's config by hand rather than through Codable: its shape
    /// is the plugin's to change, and a decoding failure there must not stop the
    /// app from starting.
    static func loadFromPlugin() -> RadioConfig? {
        guard let d = FileManager.default.contents(atPath: pluginPath),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        var c = RadioConfig()
        if let v = j["host"] as? String, !v.isEmpty { c.host = v }
        if let v = j["port"] as? Int, v > 0 { c.port = v }
        if let v = j["lastFrequency"] as? Double, v > 0 { c.frequencyHz = v }
        if let v = j["demodMode"] as? Int { c.mode = v }
        if let v = j["gain"] as? Int { c.amGain = UInt32(max(0, v)) }   // pre-split files
        if let v = j["amGain"] as? Int { c.amGain = UInt32(max(0, v)) }
        if let v = j["fmGain"] as? Int { c.fmGain = UInt32(max(0, v)) }
        if let v = j["volume"] as? Double { c.volume = v }
        if let v = j["muted"] as? Bool { c.muted = v }
        if let v = j["iqDecimation"] as? Int { c.iqDecimation = UInt32(max(0, v)) }
        if let v = j["jpRegion"] as? String { c.jpRegion = v }
        if let v = j["tuneStepHz"] as? Double { c.tuneStepHz = v }
        if let v = j["tuneStepByMode"] as? [String: Any] {
            for (k, raw) in v {
                if let d = raw as? Double { c.tuneStepByMode[k] = d }
                else if let i = raw as? Int { c.tuneStepByMode[k] = Double(i) }
            }
        }
        if let v = j["audioDecimate"] as? Int, v > 0 { c.audioDecimate = v }
        if let v = j["audioGain"] as? Double { c.audioGain = v }
        if let v = j["audioLeveling"] as? Bool { c.levelingEnabled = v }
        if let v = j["autoGain"] as? Bool { c.autoGain = v }
        if let v = j["tuneMode"] as? String { c.tuneMode = v }
        if let v = j["autoSyncSdrpp"] as? Bool { c.autoSyncSdrpp = v }
        if let nd = j["naudiodon"] as? [String: Any], let v = nd["deviceName"] as? String {
            c.audioDevice = v
        }
        if let am = j["am"] as? [String: Any] {
            if let v = am["bandwidth"] as? Double { c.amBandwidthHz = v }
            if let v = am["carrierAgc"] as? Bool { c.amCarrierAgc = v }
            if let v = am["sync"] as? Bool { c.amSync = v }
            if let v = am["autoNotch"] as? Bool { c.amAutoNotch = v }
            if let v = am["nr"] as? Bool { c.amNr = v }
            if let v = am["nrDepth"] as? Double { c.amNrDepth = v }
            if let v = am["agcAttack"] as? Double { c.amAgcAttack = v }
            if let v = am["agcDecay"] as? Double { c.amAgcDecay = v }
        }
        if let ssb = j["ssb"] as? [String: Any] {
            if let v = ssb["bandwidthHz"] as? Double { c.ssbBandwidthHz = v }
            if let v = ssb["bfoPitchHz"] as? Double { c.cwBfoHz = v }
            if let v = ssb["autoNotch"] as? Bool { c.ssbAutoNotch = v }
            if let v = ssb["nr"] as? Bool { c.ssbNr = v }
            if let v = ssb["nrDepth"] as? Double { c.ssbNrDepth = v }
            if let v = ssb["agc"] as? Bool { c.ssbAgc = v }
        }
        if let fm = j["fm"] as? [String: Any] {
            if let v = fm["highPass"] as? Bool { c.fmHighPass = v }
            if let v = fm["lowPass"] as? Bool { c.fmLowPass = v }
            if let v = fm["bandwidth"] as? Double { c.fmBandwidthHz = v }
            if let v = fm["stereo"] as? Bool { c.fmStereo = v }
            if let v = fm["ifnr"] as? Bool { c.fmIfnr = v }
            if let v = fm["deemphasis"] as? String { c.fmDeemphasis = v }
        }
        return c
    }

    /// Best-effort. Losing a setting is worth less than crashing on a full disk
    /// or a read-only home.
    func save() {
        guard Self.ownPathIsCallers || Plat.writesUserFiles else { return }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let d = try? e.encode(self) else { return }
        try? d.write(to: URL(fileURLWithPath: Self.ownPath), options: .atomic)
    }
}

/// The bands a gain is kept for (`gainBand` in src/deviceSettings.ts).
///
/// Here rather than in DeviceSettings.swift because `RadioConfig` files profiles
/// by band, and this file is also built into the front-end app, which has no
/// resolver.
///
/// What overloads a front end is what the antenna delivers, so the band decides
/// the gain, not the demod mode: on 2026-09-23 the V4 behind a 6 dB pad wanted
/// index 3 on mediumwave (intermod at 1026 kHz appears from 6 up), while
/// shortwave wants it far higher. With one value per mode, mediumwave and
/// shortwave AM fought over `amGain`, and SSB on mediumwave borrowed the FM
/// value. AM and the rest stay apart inside a band because the non-AM value is
/// also the post-demod level for FM, SSB and CW (LocalRadio's fmScale).
enum GainBand: String, CaseIterable {
    case mw, hf, vhf

    /// Where mediumwave stops: below it sit the local transmitters that
    /// saturate an 8 bit front end.
    static let mediumwaveTopHz: Double = 2_000_000
    /// Top of shortwave. Above it: VHF, FM broadcast and up.
    static let hfTopHz: Double = 30_000_000

    /// An unknown frequency counts as mediumwave: overload is the worse mistake.
    static func isMediumwave(_ freqHz: Double) -> Bool { !(freqHz >= mediumwaveTopHz) }

    /// mw below 2 MHz (and when the frequency is unknown), hf to 30 MHz, vhf above.
    static func of(_ freqHz: Double) -> GainBand {
        if isMediumwave(freqHz) { return .mw }
        return freqHz < hfTopHz ? .hf : .vhf
    }
}

/// The rates an RTL2832U is asked for directly (rtl_tcp, or the dongle on this
/// machine's USB). Here rather than with the client because the IQ menus are
/// built from it, and the front-end that draws one has no client.
enum RtlRates {
    /// What the client claimed before the rate could be chosen, and where a
    /// receiver with nothing stored starts.
    static let defaultRate: UInt32 = 2_400_000
    /// SDR++'s RTL-SDR source list (rtl_sdr_source), less its 250 k: the
    /// lower window lurches through rtl_tcp (RtlTcpClient.minDeviceRate).
    static let deviceRates: [UInt32] = [3_200_000, 2_880_000, 2_560_000, 2_400_000, 2_160_000,
                                        2_048_000, 1_920_000, 1_792_000, 1_536_000, 1_024_000]
    /// A stored rate the chip will take; anything else falls back.
    static func valid(_ hz: UInt32?) -> UInt32 {
        guard let hz, deviceRates.contains(hz) else { return defaultRate }
        return hz
    }
}

/// One line of an IQ width menu: the rate it gives, and how it is asked for.
struct IqChoice: Equatable {
    var rateHz: UInt32
    /// Halvings from the base, as `RadioConfig.iqDecimation` counts them.
    var stage: UInt32
    /// The RTL2832U rate to halve from; nil on a source that reports its own.
    var rtlBase: UInt32?

    /// Narrowest a menu offers. The modes' own floors are 96 and 200 kHz
    /// (DeviceSettingsResolver.minIQRate); below 100 k nothing is gained.
    static let menuFloor: Double = 100_000

    /// Widest a halving menu offers, and the resolver's ceiling for those
    /// sources (`DeviceSettingsResolver.maxAutoIQRate` is this value). Kept
    /// here because this file is built into the front-end too, which has no
    /// resolver. The resolver replaces anything wider on connect with the
    /// narrowest rate the mode allows, so a wider line was a choice that
    /// silently did not happen: 2026-11-08, the V4 through its SpyServer
    /// offered 2400k and 1200k, both of which ran at 150k while the menu
    /// still said 2400k. The plugin's menu has had this ceiling since it was
    /// written (`iqChoices` in src/deviceSettings.ts).
    static let ladderCeiling: Double = 1_000_000

    /// What a receiver can be set to, widest first.
    ///
    /// A SpyServer (and the HF+ on USB, for now) halves one maximum: that is
    /// its protocol, and the lines stop at `ladderCeiling`. The RTL-SDR's own
    /// sources take any rate in the chip's windows, so they offer SDR++'s list
    /// and then the 2.4 MHz halvings below it — before this, they offered only
    /// 2.4 / 1.2 / 0.6 MHz.
    ///
    /// `topRate` is the rate at offset 0: the device maximum after its own
    /// `minIQDecimation`. Unused when `anyRate`.
    static func list(topRate: UInt32, decimationStages: UInt32,
                     anyRate: Bool) -> [IqChoice] {
        if anyRate {
            var out = RtlRates.deviceRates.map { IqChoice(rateHz: $0, stage: 0, rtlBase: $0) }
            var st: UInt32 = 1
            while st <= decimationStages {
                let r = RtlRates.defaultRate >> st
                if Double(r) < menuFloor { break }
                if !out.contains(where: { $0.rateHz == r }) {
                    out.append(IqChoice(rateHz: r, stage: st, rtlBase: RtlRates.defaultRate))
                }
                st += 1
            }
            return out.sorted { $0.rateHz > $1.rateHz }
        }
        guard topRate > 0 else { return [] }
        var out: [IqChoice] = []
        var st: UInt32 = 0
        while st <= decimationStages {
            let r = topRate >> st
            if Double(r) < menuFloor { break }
            if Double(r) <= ladderCeiling {
                out.append(IqChoice(rateHz: r, stage: st, rtlBase: nil))
            }
            st += 1
        }
        return out
    }
}
