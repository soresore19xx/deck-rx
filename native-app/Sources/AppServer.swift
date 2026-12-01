import Foundation
import Network

/// Serves the three interfaces the plugin's own core serves, so a front-end can
/// talk to this app exactly as it talks to the plugin: the loopback control
/// endpoint, the status feed file, and the spectrum socket.
///
/// This is what inverts the dependency. The app already consumes these when the
/// plugin is running; producing them is what lets the deck — and any external
/// client of the control endpoint, such as a knob's daemon — drive the app
/// instead.
///
/// **Only one process can own these at a time.** Every binding is attempted and
/// allowed to fail: with the plugin running it owns them, and this stays quiet
/// rather than fighting over a port. `isServing` says which way round it ended
/// up, and it is checked, not assumed.
final class AppServer {

    private let radio: LocalRadio
    private var listener: NWListener?
    private var spectrumFd: Int32 = -1
    private var spectrumSource: DispatchSourceRead?
    private var spectrumClients: [Int32] = []
    private var statusTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "deck-rx.appserver")

    private(set) var isServing = false
    private(set) var lastError: String?

    /// Set when the control port is already taken — which means the plugin is
    /// up. Not an error: it is the normal state on this machine.
    private(set) var portBusy = false

    var onStateChange: (() -> Void)?
    /// The display scale changed. The window has to be rebuilt for it, which
    /// only the delegate can do — and it has to fire here rather than in the
    /// options panel, or the same change made over the endpoint (by curl, by
    /// another machine) would set the value and leave the screen alone.
    var onUiScaleChanged: (() -> Void)?
    /// The preset store changed under the window (the Antenna row kept a
    /// station's antenna): its preset list holds the antennas and is read again.
    var onPresetsChanged: (() -> Void)?

    private let controlPort: UInt16
    private let spectrumPath: String
    private let statusPath: String

    init(radio: LocalRadio,
         controlPort: UInt16 = 8771,
         spectrumPath: String = "/tmp/deck-rx-spectrum.sock",
         statusPath: String = Receiver.statusPath) {
        self.radio = radio
        self.controlPort = controlPort
        self.spectrumPath = spectrumPath
        self.statusPath = statusPath
    }

    // MARK: lifecycle

    func start() {
        startControl()
        startSpectrum()
        startStatus()
    }

    func stop() {
        listener?.cancel(); listener = nil
        statusTimer?.cancel(); statusTimer = nil
        spectrumSource?.cancel(); spectrumSource = nil
        for c in spectrumClients { close(c) }
        spectrumClients.removeAll()
        // Only the owner removes it. The socket path is shared with the
        // plugin, and this used to unlink it unconditionally — so quitting an
        // app that had never opened it pulled the plugin's socket out from
        // under it, which the plugin logs as "socket file gone from under us"
        // and recovers from by re-listening. A quit should not cost anyone
        // else a reconnect.
        if spectrumFd >= 0 {
            close(spectrumFd); spectrumFd = -1
            unlink(spectrumPath)
        }
        isServing = false
        DispatchQueue.main.async { self.onStateChange?() }
    }

    // MARK: control endpoint

    /// The port the control endpoint actually came up on. Not always
    /// `controlPort`: when the plugin holds that one this app takes the next,
    /// so it is still reachable. Without it a script that wants this receiver
    /// to let go of the SpyServer has nothing to ask — which is how an
    /// unattended probe ended up recording whatever this app was tuned to.
    private(set) var servingPort: UInt16 = 0

    /// How far past the canonical port to look for a free one. The plugin owns
    /// 8771 whenever it is up, and anything else on the machine may have taken
    /// the next one — this app gave up after a single try and then had no
    /// control endpoint at all, which is silent: the window works, and nothing
    /// outside it can drive the receiver. A knob, a script or a second machine
    /// all arrive through this door.
    private static let portScanRange: UInt16 = 10

    private func startControl() { startControl(on: controlPort, isFallback: false) }

    private func startControl(on rawPort: UInt16, isFallback: Bool) {
        guard let port = NWEndpoint.Port(rawValue: rawPort) else { return }
        // Listens on every interface, deliberately. requiredInterfaceType was
        // set here once and had no effect anyway — the socket came up on
        // *:8771 regardless — but the reachable version is the useful one:
        // another machine can drive this receiver over the LAN, which is the
        // whole point of an app that copies between Macs.
        let params = NWParameters.tcp
        // Deliberately not reusing the address. If something else holds this
        // port it is the plugin, and quietly sharing it would give two
        // receivers answering the same requests at random.
        guard let l = try? NWListener(using: params, on: port) else {
            portBusy = true
            lastError = "control port \(rawPort) busy"
            if rawPort &- controlPort < Self.portScanRange {
                startControl(on: rawPort &+ 1, isFallback: true)
            } else {
                lastError = "no free control port in \(controlPort)-\(controlPort &+ Self.portScanRange)"
            }
            return
        }
        l.newConnectionHandler = { [weak self] conn in self?.serve(conn) }
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.isServing = true
                self.servingPort = rawPort
                self.portBusy = isFallback
                DispatchQueue.main.async { self.onStateChange?() }
            case .failed(let e):
                self.portBusy = true
                self.lastError = e.localizedDescription
                self.listener = nil
                if rawPort &- self.controlPort < Self.portScanRange {
                    self.startControl(on: rawPort &+ 1, isFallback: true)
                }
                DispatchQueue.main.async { self.onStateChange?() }
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    private func serve(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let head = String(data: data, encoding: .utf8) else {
                conn.cancel(); return
            }
            let line = head.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = line.split(separator: " ")
            guard parts.count >= 2 else { conn.cancel(); return }
            let (status, body) = self.handle(String(parts[1]))
            let resp = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\n"
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    /// The plugin's paths and semantics, including the ones that exist for a
    /// reason worth keeping: `/preset` answers 409 when there is nothing to
    /// land on, so a dead control path cannot be mistaken for a working one.
    private func handle(_ target: String) -> (String, String) {
        let comps = URLComponents(string: "http://x" + target)
        let path = comps?.path ?? target
        var q: [String: String] = [:]
        for item in comps?.queryItems ?? [] { q[item.name] = item.value }

        func ok(_ extra: String = "") -> (String, String) {
            ("200 OK", extra.isEmpty ? "{\"ok\":true}" : "{\"ok\":true,\(extra)}")
        }
        func bad(_ why: String) -> (String, String) {
            ("400 Bad Request", "{\"ok\":false,\"error\":\"\(why)\"}")
        }

        switch path {
        case "/health":
            // Enough to diagnose a receiver that came up but is not receiving,
            // without needing the window in front of you. A machine nobody sits
            // at has no other way to say what went wrong.
            let err = radio.lastError.map { "\"\($0)\"" } ?? "null"
            return ok("\"receiver\":\"native-app\",\"connected\":\(radio.isConnected)"
                + ",\"host\":\"\(radio.config.host)\",\"port\":\(radio.config.port)"
                + ",\"syncHubs\":\"\(radio.config.syncHubs.replacingOccurrences(of: "\"", with: ""))\""
                + ",\"antselHosts\":\"\(radio.config.antselHosts.replacingOccurrences(of: "\"", with: ""))\""
                + ",\"antselDefault\":\(radio.config.antselDefault)"
                + ",\"autoDirect\":\(radio.config.autoDirect)"
                + ",\"autoAudio\":\(radio.config.autoAudio)"
                + ",\"audio\":\(radio.audioEnabled)"
                + ",\"iqRateHz\":\(radio.iqRate)"
                + ",\"canControl\":\(radio.canControl)"
                + ",\"deviceFreqHz\":\(radio.deviceFreq)"
                + ",\"stereo\":\(radio.stereoLocked)"
                + ",\"pilot\":\(String(format: "%.6f", radio.pilotMetric))"
                + ",\"lastError\":\(err)")

        case "/tune":
            // 409 rather than a silent 200: a caller that cannot steer the
            // device has to be able to tell that from one that can.
            guard radio.canControl else {
                return ("409 Conflict",
                        "{\"ok\":false,\"error\":\"another client owns the device\""
                        + ",\"deviceFreqHz\":\(radio.deviceFreq)}")
            }
            if let hz = q["hz"].flatMap(Double.init) {
                // `recenter=1` is a front-end saying this is a jump (a preset,
                // a band button), not an aim: the window moves with the
                // receiver instead of the demodulator sliding inside it.
                radio.setFrequency(UInt32(max(0, hz)), recenter: q["recenter"] == "1")
                return ok("\"freqHz\":\(Int(hz))")
            }
            if let t = q["ticks"].flatMap(Int.init) {
                radio.tune(ticks: t)
                return ok("\"freqHz\":\(radio.frequency)")
            }
            return bad("need hz or ticks")

        case "/volume":
            if let v = q["v"].flatMap(Double.init) {
                radio.volume = min(max(v, 0), 1)
            } else if let d = q["d"].flatMap(Int.init) {
                radio.volume = min(max(radio.volume + Double(d) * Receiver.volumeStep, 0), 1)
            } else {
                return bad("need v or d")
            }
            return ok("\"volume\":\(radio.volume)")

        case "/mute":
            radio.muted.toggle()
            return ok("\"muted\":\(radio.muted)")

        case "/power":
            // On the wish, not the link, the same as the window's switch: a
            // link still retrying is on, and a press stops it rather than
            // dialling again.
            if radio.wantConnection { radio.disconnect() } else { radio.connect() }
            return ok("\"enabled\":\(radio.wantConnection)")

        case "/stereo":
            // The STEREO / MONO badge: `toggle=1` switches the tuned WFM
            // station, as a click on the badge does; without it, a reading.
            if q["toggle"] == "1" {
                guard radio.mode == 1 else { return bad("stereo is WFM only") }
                radio.toggleStereoHere()
            }
            return ok("\"stereo\":\(radio.stereoWanted),\"monoStation\":\(radio.monoStation)"
                      + ",\"freqHz\":\(radio.frequency),\"mode\":\(radio.mode)")

        case "/mode":
            guard let m = q["m"].flatMap(Int.init) else { return bad("need m") }
            radio.mode = m
            return ok("\"mode\":\(m)")

        case "/preset":
            guard let d = q["d"].flatMap(Int.init), d != 0 else { return bad("need d") }
            guard let landed = radio.stepPreset(d > 0 ? 1 : -1) else {
                // 409, not a silent 200. A control path with nothing to land on
                // must not look identical to a working one from the far side.
                return ("409 Conflict", "{\"ok\":false,\"error\":\"no receivable preset\"}")
            }
            return ok("\"freqHz\":\(landed)")

        case "/step":
            if let hz = q["hz"].flatMap(Double.init), hz > 0 {
                // Through the receiver, which files it under the band's key
                // ("2:mw" / "2:sw" for AM). Written here under the bare mode
                // number it was never read back on AM once a band key existed.
                radio.setTuneStep(hz)
            }
            return ok("\"tuneStepHz\":\(Int(radio.tuneStepHz))")

        case "/spectrum":
            // The toolbar's FFT / RATE / SMOOTH. Missing until now, so those
            // three dropdowns did nothing at all on the standalone build.
            if let v = q["fft"].flatMap(Int.init) { radio.fftSize = v }
            if let v = q["fps"].flatMap(Int.init) { radio.fps = max(1, min(120, v)) }
            if let v = q["smooth"].flatMap(Double.init) { radio.smoothSpeed = v }
            if let v = q["decimation"].flatMap(UInt32.init) {
                // The one setting that actually moves the CPU: everything
                // downstream runs per IQ sample, so halving the rate halves the
                // work. Needs a reconnect — the server is told at stream start.
                var c = radio.config
                c.iqDecimation = min(v, 8)
                c.save()
                radio.config = c
                if radio.isConnected { radio.disconnect(); radio.connect() }
            }
            return ("200 OK", json(["size": radio.fftSize, "fps": radio.fps,
                                    "smooth": Int(radio.smoothSpeed),
                                    "decimation": Int(radio.config.iqDecimation),
                                    "iqRateHz": Int(radio.iqRate)]))

        case "/options":
            // The demod's own settings, mode-scoped and flat — fm.stereo,
            // am.sync, ssb.bandwidth, gain — because a checkbox changes exactly
            // one of them and a GET anyone can type beats a tidy document.
            if let set = q["set"], let raw = q["value"] {
                if !applyOption(set, raw) { return bad("unknown option \(set)") }
            }
            return ("200 OK", optionsJSON())

        case "/autogain":
            // The plugin's endpoint, same parameters and answer.
            if let a = q["auto"], a == "0" || a == "1" { onMainSync { self.radio.autoGain = a == "1" } }
            var ok = true
            onMainSync {
                if q["research"] == "1" { ok = ok && self.radio.researchGain() }
                if q["save"] == "1" { ok = ok && self.radio.saveStationGain() }
                if q["clear"] == "1" { ok = ok && self.radio.clearStationGain() }
            }
            if !ok { return ("409 Conflict", "no receiver") }
            return ("200 OK", json(["auto": radio.autoGain, "gain": Int(radio.gain),
                                    "station": (radio.stationGainSource?.rawValue as Any?) ?? NSNull(),
                                    // The last search's table, as the log has it.
                                    "lastSearch": radio.lastGainSearch]))

        case "/receiver":
            // Receiver-wide settings, including the server address. Without
            // this the window can drive the radio but not configure it, and on
            // a machine with no plugin there is nowhere else to set the host.
            if q["action"] == "importSdrpp" {
                guard let r = try? PresetStore.importFromSdrpp() else {
                    return ("500 Internal Server Error", "{\"ok\":false,\"error\":\"import failed\"}")
                }
                return ("200 OK", "{\"added\":\(r.added),\"skipped\":\(r.skipped)"
                    + ",\"migrated\":\(r.migrated),\"lists\":\(r.lists)}")
            }
            if let set = q["set"], let raw = q["value"] {
                if let e = addressLocked(set) {
                    return ("409 Conflict", "{\"ok\":false,\"error\":\"\(e)\"}")
                }
                if !applyReceiver(set, raw) { return bad("unknown setting \(set)") }
            }
            return ("200 OK", receiverJSON())

        case "/stations":
            // Names for the frequencies a front-end is about to label on its
            // spectrum, resolved through the same lookup that names the station
            // above the readout, so the two can never disagree.
            return ("200 OK", stationsJSON(from: q["from"].flatMap(Double.init),
                                           to: q["to"].flatMap(Double.init)))

        default:
            return ("404 Not Found", "{\"ok\":false,\"error\":\"unknown path\"}")
        }
    }

    // MARK: settings

    private func json(_ o: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }

    private func optionsJSON() -> String { json(optionsDict()) }

    /// The same answer the endpoint gives, as a dictionary. Split out so the
    /// standalone window can ask its own receiver directly: it shares a process
    /// with it, and the loopback endpoint may belong to the plugin — which is
    /// how the window came to show the plugin's gain and AGC while driving its
    /// own receiver.
    func optionsDict() -> [String: Any] {
        let c = radio.config
        return [
            "mode": radio.mode,
            "fm": ["bandwidth": c.fmBandwidthHz, "deemphasis": c.fmDeemphasis,
                   "ifnr": c.fmIfnr, "highPass": c.fmHighPass, "lowPass": c.fmLowPass,
                   // The tuned station's, as the badge shows it.
                   "stereo": radio.stereoWanted],
            "am": ["bandwidth": c.amBandwidthHz, "carrierAgc": c.amCarrierAgc,
                   "agcAttack": c.amAgcAttack, "agcDecay": c.amAgcDecay, "sync": c.amSync,
                   "autoNotch": c.amAutoNotch, "nr": c.amNr, "nrDepth": c.amNrDepth],
            "ssb": ["bandwidthHz": c.ssbBandwidthHz, "bfoPitchHz": c.cwBfoHz, "autoNotch": c.ssbAutoNotch,
                    "nr": c.ssbNr, "nrDepth": c.ssbNrDepth, "agc": c.ssbAgc],
            // Two, as the plugin has them (spyService.ts:107): AM wants the
            // gain pulled down to dodge IMD from a strong medium-wave
            // neighbour, FM wants all of it. Reported resolved rather than as
            // stored, so a value the receiver has never been given reads as
            // the device maximum it is actually running at.
            // The live mode's entry is the gain in force, which with auto
            // gain is the station's rather than the band's.
            "gain": ["am": Int(radio.mode == 2 ? radio.gain : radio.amGainIndex),
                     "fm": Int(radio.mode != 2 ? radio.gain : radio.fmGainIndex),
                     "max": Int(radio.maxGainIndex)],
            // Automatic per-station gain, and where this station's gain comes
            // from: "saved", "auto" or null (the band's).
            "autoGain": ["auto": radio.autoGain,
                         "station": (radio.stationGainSource?.rawValue as Any?) ?? NSNull()],
        ]
    }

    private func receiverJSON() -> String { json(receiverDict()) }

    func receiverDict() -> [String: Any] {
        let c = radio.config
        // "usb" is offered only by a build that can actually open the device,
        // so the row never lists a source that would be silently ignored.
        // rtl_tcp is a network protocol like SpyServer and needs no library,
        // so every build offers it.
#if AIRSPYHF_ENABLED
        let sources = ["spyserver", "rtltcp", "usb"]
#else
        let sources = ["spyserver", "rtltcp"]
#endif
        return [
            "tuneMode": c.tuneMode,
            "jpRegion": c.jpRegion,
            "regions": StationLabel.Region.allCases.map(\.rawValue),
            "autoSyncSdrpp": c.autoSyncSdrpp,
            "audioDevice": c.audioDevice,
            "audioDevices": AudioSink.outputDeviceNames(),
            // The icecast path is the plugin's; this receiver only has a local
            // sink, so it says so rather than offering a mode it cannot enter.
            "audioSink": "local",
            "source": c.source,
            "sources": sources,
            // Links that came up before (RadioConfig.RecentLink), by label;
            // "recent" is the one in force, so the menu can tick it.
            "recent": RadioConfig.recentLinks()
                .first { $0.source == c.source && $0.host == c.host && $0.port == c.port }?.label ?? "",
            "recents": RadioConfig.recentLinks().map(\.label),
            "host": c.host,
            "port": c.port,
            // Connect is on (up, or retrying). The address and the source are
            // locked while it is: Disconnect, change them, then Connect.
            "connected": radio.wantConnection,
            "uiScale": c.uiScale,
            "uiScales": UI.names,
            // The SERVER group's Sync hub, Antenna sel and Default ANT rows
            // show only when these are here. The Sync hub row had been in the
            // panel since the hub became a setting, with nothing here to make
            // it appear.
            "syncHubs": c.syncHubs,
            "antselHosts": c.antselHosts,
            "antselDefault": c.antselDefault == 0 ? "off" : String(c.antselDefault),
        ].merging(antennaRow(c)) { a, _ in a }
    }

    /// The RF group's Antenna row: the selector's input now, picked by hand.
    /// Only with a selector configured; asks the selector again every few
    /// seconds, since its own buttons and the other apps move it too.
    private func antennaRow(_ c: RadioConfig) -> [String: Any] {
        guard !c.antselHosts.trimmingCharacters(in: .whitespaces).isEmpty else { return [:] }
        AntennaSelector.shared.refresh()
        return ["antenna": AntennaSelector.shared.current.map { "ANT \($0)" } ?? "—"]
    }

    /// Apply-and-report, for the in-process path. Mirrors the endpoint's two
    /// cases exactly; an unknown name is reported the way the endpoint reports
    /// it, so a caller cannot tell the two paths apart.
    func optionsDirect(set: String?, value: String?) -> [String: Any] {
        if let set, let value, !applyOption(set, value) {
            return ["ok": false, "error": "unknown option \(set)"]
        }
        return optionsDict()
    }

    func receiverDirect(set: String?, value: String?, action: String?) -> [String: Any] {
        if action == "importSdrpp" {
            guard let r = try? PresetStore.importFromSdrpp() else {
                return ["ok": false, "error": "import failed"]
            }
            return ["added": r.added, "skipped": r.skipped,
                    "migrated": r.migrated, "lists": r.lists]
        }
        if let set, let e = addressLocked(set) { return ["ok": false, "error": e] }
        if let set, let value, !applyReceiver(set, value) {
            return ["ok": false, "error": "unknown setting \(set)"]
        }
        return receiverDict()
    }

    /// The labels as data, for the window that shares this process.
    func stationsList(from: Double? = nil, to: Double? = nil) -> [(freq: Double, name: String)] {
        let region = StationLabel.Region(rawValue: radio.config.jpRegion) ?? .kanto
        return Receiver.presets()
            .filter { (from == nil || $0.freq >= from!) && (to == nil || $0.freq <= to!) }
            .map { p in (freq: p.freq, name: StationLabel.lookup(freqHz: p.freq, region: region) ?? p.name) }
    }

    private func stationsJSON(from: Double?, to: Double?) -> String {
        let list = stationsList(from: from, to: to).map { ["freq": $0.freq, "name": $0.name] as [String: Any] }
        // A bare array, which is the shape the plugin's endpoint answers in and
        // the only shape `Receiver.stations` parses. Wrapped in an object, the
        // parse failed silently and the standalone build drew a spectrum with
        // no station names on it at all.
        guard let d = try? JSONSerialization.data(withJSONObject: list, options: [.sortedKeys]),
              let out = String(data: d, encoding: .utf8) else { return "[]" }
        return out
    }

    /// Returns false for a name it does not know, so the caller answers 400
    /// rather than reporting success for a setting that went nowhere.
    private func applyOption(_ name: String, _ raw: String) -> Bool {
        let b = raw == "1" || raw == "true"
        let n = Double(raw) ?? 0
        var c = radio.config
        switch name {
        case "fm.bandwidth":   c.fmBandwidthHz = n
        case "fm.deemphasis":  c.fmDeemphasis = raw
        case "fm.ifnr":        c.fmIfnr = b; radio.iqNrEnabled = b
        case "fm.highPass":    c.fmHighPass = b
        case "fm.lowPass":     c.fmLowPass = b
        // Stereo is each station's own: this sets the tuned one, as the badge.
        case "fm.stereo":      onMainSync { self.radio.setStereoHere(b) }
                               return true
        case "am.bandwidth":   c.amBandwidthHz = n
        case "am.carrierAgc":  c.amCarrierAgc = b
        case "am.agcAttack":   c.amAgcAttack = n
        case "am.agcDecay":    c.amAgcDecay = n
        case "am.sync":        c.amSync = b
        case "am.autoNotch":   c.amAutoNotch = b
        case "ssb.autoNotch":  c.ssbAutoNotch = b
        case "am.nr":          c.amNr = b
        case "ssb.nr":         c.ssbNr = b
        case "am.nrDepth":     guard n >= 3, n <= 30 else { return false }; c.amNrDepth = n
        case "ssb.nrDepth":    guard n >= 3, n <= 30 else { return false }; c.ssbNrDepth = n
        case "ssb.agc":        c.ssbAgc = b
        case "ssb.bandwidth", "ssb.bandwidthHz": c.ssbBandwidthHz = n
        case "ssb.bfo", "ssb.bfoPitchHz":        c.cwBfoHz = n
        // One control, routed to the value the live mode actually uses — which
        // is the AM/non-AM split the demodulator itself makes
        // (spyService.ts:1214), not the narrower `mode 0 or 1` test the
        // plugin's own control server writes through. Under that test a gain
        // set while listening to SSB edited a number SSB never reads.
        // A turned gain is kept as the station's own, never the band's;
        // LocalRadio.setGainByHand draws that line.
        case "gain":           let v = UInt32(max(0, min(n, 64)))
                               onMainSync { self.radio.setGainByHand(v) }
                               return true
        case "autoGain":       onMainSync { self.radio.autoGain = b }
                               return true
        // 1 keeps the gain in force as the station's own, 0 drops it.
        case "gainSave":       onMainSync { if b { self.radio.saveStationGain() } else { self.radio.clearStationGain() } }
                               return true
        default: return false
        }
        c.save()
        radio.config = c
        return true
    }

    /// The receiver's gain state belongs to the main thread; this server runs
    /// on its own queue, and the answer must describe the change just made.
    private func onMainSync(_ f: () -> Void) {
        if Thread.isMainThread { f() } else { DispatchQueue.main.sync(execute: f) }
    }

    /// The server address and the kind of server are changed with the link
    /// off: Disconnect, change, Connect. Changing them under a live link
    /// dropped it mid-listen, and a field that merely gained and lost the
    /// focus was enough to do that. A link still retrying counts as on — it
    /// is what Connect asked for, and Disconnect is what stops it.
    private func addressLocked(_ name: String) -> String? {
        guard name == "host" || name == "port" || name == "source", radio.wantConnection else { return nil }
        return "disconnect before changing \(name)"
    }

    private func applyReceiver(_ name: String, _ raw: String) -> Bool {
        var c = radio.config
        // Set by the uiScale case and acted on after the save below. Notifying
        // from inside the case fired before c.save() had run, so the rebuild
        // read the previous value back off disk — which worked for two of the
        // three transitions and not the third.
        var scaleChanged = false, syncChanged = false, antselChanged = false
        switch name {
        case "tuneMode":      c.tuneMode = raw
        case "jpRegion":      c.jpRegion = raw
        case "autoSyncSdrpp": c.autoSyncSdrpp = (raw == "1" || raw == "true")
        case "audioDevice":   c.audioDevice = raw
        case "uiScale":
            guard UI.names.contains(raw) else { return false }
            c.uiScale = raw
            scaleChanged = true
        case "source":
            guard raw == "spyserver" || raw == "rtltcp" || raw == "usb" else { return false }
            // Each source brings its own address back (RadioConfig.sourceAddrs).
            c.selectSource(raw)
        case "recent":
            guard let link = RadioConfig.recentLinks().first(where: { $0.label == raw }) else { return false }
            c.useLink(link)
        case "host":
            let h = raw.trimmingCharacters(in: .whitespaces)
            guard !h.isEmpty else { return false }
            c.setAddress(host: h)
        case "port":
            guard let p = Int(raw), p > 0, p < 65536 else { return false }
            c.setAddress(port: p)
        case "syncHubs":
            // Empty is allowed: it turns sync off.
            c.syncHubs = raw.trimmingCharacters(in: .whitespaces)
            syncChanged = true
        case "antselHosts":
            // Empty is allowed: no antenna selector. Read per preset choice,
            // so there is nothing to restart.
            c.antselHosts = raw.trimmingCharacters(in: .whitespaces)
            antselChanged = true
        case "antselDefault":
            // "off" is what the row shows for 0.
            let v = raw.trimmingCharacters(in: .whitespaces)
            guard let n = v == "off" ? 0 : Int(v), (0...4).contains(n) else { return false }
            c.antselDefault = n
            antselChanged = true
        case "antenna":
            // Picked by hand in the Antenna row: switch now, and on a preset
            // keep it as that station's antenna (AntennaSelector.pickByHand).
            // No config change, so nothing below applies.
            let v = raw.replacingOccurrences(of: "ANT", with: "").trimmingCharacters(in: .whitespaces)
            guard let n = Int(v), AntennaSelector.valid(n) != nil else { return false }
            if AntennaSelector.shared.pickByHand(n, freqHz: Double(radio.frequency), mode: radio.mode) {
                DispatchQueue.main.async { self.onPresetsChanged?() }
            }
            return true
        default: return false
        }
        c.save()
        radio.config = c
        if syncChanged { SyncClient.shared.start() }
        // A new default or a new host applies to the station on air now (the
        // selector reads the saved config, so after the save above).
        if antselChanged { AntennaSelector.shared.reapply(freqHz: Double(radio.frequency), mode: radio.mode) }
        if scaleChanged { DispatchQueue.main.async { self.onUiScaleChanged?() } }
        // No dialling from here: the address is only accepted with the link
        // off (addressLocked), and the link comes up when Connect is pressed.
        // This used to disconnect and reconnect on every host/port/source set,
        // and a field that merely gained and lost the focus sent one.
        return true
    }

    // MARK: status feed

    /// 4 Hz, the rate the plugin publishes at, so a reader's freshness window
    /// means the same thing whichever receiver is behind it.
    private func startStatus() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 0.25)
        t.setEventHandler { [weak self] in self?.writeStatus() }
        statusTimer = t
        t.resume()
    }

    private func writeStatus() {
        // The feed is one shared file, and the canonical port is what says who
        // owns it. Serving on a scanned-for port means something else holds
        // 8771 — the plugin — so it holds the feed too, and two writers would
        // hand every reader a mixture of two receivers.
        guard isServing, isServingCandidate else { return }
        let live = radio.isConnected
        let name = StationLabel.lookup(freqHz: Double(radio.frequency),
                                       region: StationLabel.Region(rawValue: radio.config.jpRegion) ?? .kanto)
        var o: [String: Any] = [
            "ts": Date().timeIntervalSince1970 * 1000,
            "connected": radio.isConnected,
            "enabled": radio.isConnected,
            "audio": radio.audioEnabled,
            "freqHz": Double(radio.frequency),
            "mode": radio.mode,
            "volume": radio.volume,
            "muted": radio.muted,
            "station": name ?? "",
            "bandwidthHz": radio.bandwidthHz,
            "stereo": live && radio.isStereoMode && !radio.monoStation && radio.stereoLocked,
            "tuneStepHz": radio.tuneStepHz,
            "device": radio.deviceLabel,
            "iqRateHz": Double(radio.iqRate),
            "audioSink": radio.audioEnabled ? "local" : "off",
            "source": radio.config.source,
            "host": radio.config.host,
            "port": radio.config.port,
            "canControl": radio.canControl,
        ]
        // Null rather than a stale number when nothing is live — the same
        // choice the plugin makes, and the reason its meters blank instead of
        // freezing at the last value.
        o["rssiDbfs"] = live ? radio.rssiDbfs : NSNull()
        o["snrDb"] = live ? radio.snrDb : NSNull()
        guard let d = try? JSONSerialization.data(withJSONObject: o) else { return }
        let tmp = statusPath + ".tmp"
        try? d.write(to: URL(fileURLWithPath: tmp), options: .atomic)
        _ = try? FileManager.default.replaceItemAt(URL(fileURLWithPath: statusPath),
                                                   withItemAt: URL(fileURLWithPath: tmp))
    }

    // MARK: spectrum socket

    /// Wire format is the plugin's: 24-byte header ('DRXS', version 1, bin
    /// count, IQ rate, centre frequency, sequence) then binCount float32.
    private static let magic: UInt32 = 0x53585244

    private func startSpectrum() {
        guard isServingCandidate else { return }
        // sun_path is 104 bytes and bind fails silently past it. Say so rather
        // than leaving a reader to wonder why nothing ever connects.
        let maxPath = MemoryLayout<sockaddr_un>.size - MemoryLayout<sa_family_t>.size
        guard spectrumPath.utf8.count < maxPath else {
            lastError = "spectrum path too long (\(spectrumPath.utf8.count) >= \(maxPath))"
            return
        }
        unlink(spectrumPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { lastError = "spectrum socket(): errno \(errno)"; return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        // Build the path bytes separately: writing into sun_path while also
        // reading its size through the same struct is an exclusivity violation.
        var pathBytes = Array(spectrumPath.utf8.prefix(cap - 1)).map { CChar($0) }
        pathBytes.append(0)
        withUnsafeMutablePointer(to: &addr.sun_path) { p in
            p.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                for (i, c) in pathBytes.enumerated() { dst[i] = c }
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard bound == 0 else { lastError = "spectrum bind: errno \(errno)"; close(fd); return }
        guard listen(fd, 4) == 0 else { lastError = "spectrum listen: errno \(errno)"; close(fd); return }
        spectrumFd = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let c = accept(self.spectrumFd, nil, nil)
            if c >= 0 { self.spectrumClients.append(c) }
        }
        spectrumSource = src
        src.resume()
    }

    /// The control listener decides who owns the interfaces; the socket follows
    /// it so the two can never end up split between processes.
    private var isServingCandidate: Bool { !portBusy }

    /// Called from the radio's frame callback. Drops for a reader that has
    /// fallen behind rather than queueing: a late spectrum frame is worthless.
    func publish(_ frame: SpectrumFeed.Frame) {
        queue.async {
            guard !self.spectrumClients.isEmpty else { return }
            var buf = Data(capacity: 24 + frame.bins.count * 4)
            func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { buf.append(contentsOf: $0) } }
            put32(Self.magic)
            buf.append(1); buf.append(0); buf.append(0); buf.append(0)   // version, flags
            put32(UInt32(frame.bins.count))
            put32(frame.iqRate)
            put32(frame.centerFreq)
            put32(frame.seq)
            frame.bins.withUnsafeBufferPointer { p in
                buf.append(UnsafeRawBufferPointer(p).bindMemory(to: UInt8.self))
            }
            var dead: [Int32] = []
            buf.withUnsafeBytes { raw in
                for c in self.spectrumClients {
                    let n = send(c, raw.baseAddress, raw.count, Int32(MSG_DONTWAIT))
                    if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK { dead.append(c) }
                }
            }
            for c in dead {
                close(c)
                self.spectrumClients.removeAll { $0 == c }
            }
        }
    }
}
