// === Claude origin ===
// Created/placed by Anthropic Claude Code at: 2026-11-30-200219
// The antenna selector (AntennaSelector.swift), the antenna field of the preset
// store and its sync, against fake selector servers.
// ====================
//
// The rule cases are the ones test/antennaSelector.test.ts and
// test/syncCore.test.ts run against the plugin.

import Foundation
import Network

/// A fake selector server: `connected` and `input` as /state reports them, and
/// every request it saw.
private final class FakeSelector {
    private let lock = NSLock()
    private var connected: Bool
    private var input: Int
    private var seen: [String] = []
    private let listener: NWListener
    private let q = DispatchQueue(label: "fake-antsel")

    init(connected: Bool, input: Int) {
        self.connected = connected
        self.input = input
        listener = try! NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] c in self?.serve(c) }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: q)
        _ = ready.wait(timeout: .now() + 2)
    }

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var log: [String] { lock.lock(); defer { lock.unlock() }; return seen }
    func stop() { listener.cancel() }

    private func serve(_ c: NWConnection) {
        c.start(queue: q)
        var buf = Data()
        func readMore() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, err in
                guard let self else { return }
                if let data { buf.append(data) }
                if let req = Self.parse(buf) { self.answer(c, req); return }
                if done || err != nil { c.cancel(); return }
                readMore()
            }
        }
        readMore()
    }

    /// Method, path and body, once the headers and Content-Length of body are in.
    private static func parse(_ d: Data) -> (method: String, path: String, body: String)? {
        guard let s = String(data: d, encoding: .utf8), let r = s.range(of: "\r\n\r\n") else { return nil }
        let lines = s[..<r.lowerBound].components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var len = 0
        for l in lines.dropFirst() where l.lowercased().hasPrefix("content-length:") {
            len = Int(l.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        let body = String(s[r.upperBound...])
        guard body.utf8.count >= len else { return nil }
        return (String(first[0]), String(first[1]), body)
    }

    private func answer(_ c: NWConnection, _ req: (method: String, path: String, body: String)) {
        lock.lock()
        seen.append("\(req.method) \(req.path)" + (req.body.isEmpty ? "" : " \(req.body)"))
        if req.method == "POST", req.path == "/select",
           let j = try? JSONSerialization.jsonObject(with: Data(req.body.utf8)) as? [String: Any],
           let n = j["input"] as? Int { input = n }
        let body = "{\"connected\":\(connected),\"input\":\(connected ? String(input) : "null")}"
        lock.unlock()
        let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        c.send(content: Data(resp.utf8), completion: .contentProcessed { _ in c.cancel() })
    }
}

func runAntennaSelectorTests() {
    section("antenna selector")
    typealias A = AntennaSelector

    check("antsel: below 30 MHz never switches",
          A.antenna(forFreq: 954_000, own: 2, default: 4) == nil && A.antenna(forFreq: 29_999_999, own: nil, default: 4) == nil)
    check("antsel: the preset's own input wins over the default", A.antenna(forFreq: 80_400_000, own: 2, default: 4) == 2)
    check("antsel: without one the default; default 0 leaves the box alone",
          A.antenna(forFreq: 80_000_000, own: nil, default: 4) == 4 && A.antenna(forFreq: 80_000_000, own: nil, default: 0) == nil)
    check("antsel: an out-of-range input counts as none",
          A.antenna(forFreq: 80_000_000, own: 5, default: 4) == 4 && A.antenna(forFreq: 80_000_000, own: 0, default: 0) == nil)
    // The log lines: a preset name in the text is not a format.
    check("appLog: interpolated text with no arguments is taken as it is",
          appLogText("[antsel] ANT2 for 100%@ FM", []) == "[antsel] ANT2 for 100%@ FM")
    check("appLog: with arguments it formats as NSLog did",
          appLogText("[ui] %@ = %.2f, %d", ["scale", 1.5, 3]) == "[ui] scale = 1.50, 3")
    check("antsel hosts: empty, a bare host, a port and a URL",
          A.parseHosts(" , ").isEmpty && A.parseHosts("box.local") == ["http://box.local:8790"]
          && A.parseHosts("10.0.0.5:9000, http://h:8790") == ["http://10.0.0.5:9000", "http://h:8790"],
          "\(A.parseHosts("10.0.0.5:9000, http://h:8790"))")

    // The store: the field is written only when set, and never below 30 MHz.
    let dir = NSTemporaryDirectory() + "antsel-tests-\(getpid())"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = dir + "/presets.json"
    try? PresetStore.save(["General": [
        "FM TOKYO FM": .init(frequency: 80_000_000, bandwidth: 200_000, mode: 1),
        "MW TBS": .init(frequency: 954_000, bandwidth: 9000, mode: 2),
    ]], path: path)
    try? PresetStore.update(oldName: "FM TOKYO FM", name: "FM TOKYO FM (CATV)", frequency: 80_400_000, mode: 1,
                            bandwidth: 200_000, antenna: 2, path: path)
    check("store: an FM preset keeps its antenna through a rename",
          PresetStore.load(path: path)["General"]?["FM TOKYO FM (CATV)"]?.antenna == 2)
    try? PresetStore.update(oldName: "MW TBS", name: "MW TBS", frequency: 954_000, mode: 2,
                            bandwidth: 9000, antenna: 2, path: path)
    check("store: medium wave keeps none", PresetStore.load(path: path)["General"]?["MW TBS"]?.antenna == nil)
    try? PresetStore.update(oldName: "FM TOKYO FM (CATV)", name: "FM TOKYO FM (CATV)", frequency: 80_400_000, mode: 1,
                            bandwidth: 200_000, antenna: nil, path: path)
    let raw = (try? Data(contentsOf: URL(fileURLWithPath: path)))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let bms = ((raw?["lists"] as? [String: Any])?["General"] as? [String: Any])?["bookmarks"] as? [String: Any]
    check("store: cleared, the field is gone from the file",
          bms?["FM TOKYO FM (CATV)"] != nil && (bms?["FM TOKYO FM (CATV)"] as? [String: Any])?["antenna"] == nil)
    try? FileManager.default.removeItem(atPath: dir)

    // Sync: antennas travel as their own collection.
    var lists: [String: [String: PresetStore.Entry]] = ["General": [
        "FM TOKYO FM (CATV)": .init(frequency: 80_400_000, bandwidth: 200_000, mode: 1, antenna: 2),
        "FM J-WAVE": .init(frequency: 81_300_000, bandwidth: 200_000, mode: 1),
    ]]
    check("sync: the preset record carries no antenna",
          SyncCore.snapshot(of: lists)["General::FM TOKYO FM (CATV)"]
              == .obj(["frequency": 80_400_000, "bandwidth": 200_000, "mode": 1]))
    check("sync: antennas are their own collection",
          SyncCore.antennas(of: lists) == ["General::FM TOKYO FM (CATV)": .num(2)])
    SyncCore.applyPresets([
        .init(c: SyncCore.presets, k: "General::FM TOKYO FM (CATV)",
              v: .obj(["frequency": 80_400_000, "bandwidth": 180_000, "mode": 1]), t: 900, s: 1),
        .init(c: SyncCore.presetAnt, k: "General::FM J-WAVE", v: .num(4), t: 900, s: 2),
        .init(c: SyncCore.presetAnt, k: "General::nope", v: .num(3), t: 900, s: 3),
    ], to: &lists)
    check("sync: a preset record leaves the antenna alone",
          lists["General"]?["FM TOKYO FM (CATV)"]?.antenna == 2 && lists["General"]?["FM TOKYO FM (CATV)"]?.bandwidth == 180_000)
    check("sync: an antenna record lands on its preset, and on nothing else",
          lists["General"]?["FM J-WAVE"]?.antenna == 4 && lists["General"]?["nope"] == nil)
    SyncCore.applyPresets([.init(c: SyncCore.presetAnt, k: "General::FM J-WAVE", v: nil, t: 950, s: 4)], to: &lists)
    check("sync: a deleted antenna clears", lists["General"]?["FM J-WAVE"]?.antenna == nil)
    // Pulled into base while still on a version without antennas: the first
    // round that keeps them must not send that as a deletion that can win.
    var base: SyncCore.Base = [:]
    var old: SyncCore.Snapshot = [SyncCore.presets: [:]]
    SyncCore.apply(local: &old, base: &base, remote: [.init(c: SyncCore.presetAnt, k: "General::X", v: .num(2), t: 500, s: 1)])
    let recs = SyncCore.diff(local: [SyncCore.presets: [:], SyncCore.presetAnt: [:]], base: base,
                             t: [SyncCore.presets: 900, SyncCore.presetAnt: 0], first: false)
    check("sync: new to antennas, a base-only one goes up at t 0 (turned down by the hub)",
          recs.count == 1 && recs[0].v == nil && recs[0].t == 0, "\(recs)")

    // Against fake servers: only the one with the box is switched.
    let away = FakeSelector(connected: false, input: 0), home = FakeSelector(connected: true, input: 4)
    setenv("DECK_RX_ANTSEL_HOSTS", "127.0.0.1:\(away.port), 127.0.0.1:\(home.port)", 1)
    A.shared.reset()
    A.shared.select(preset: "FM TOKYO FM (CATV)", freq: 80_400_000, antenna: 2)
    A.shared.waitIdle()
    check("antsel: every host is asked, the one with the box is switched",
          away.log == ["GET /state"] && home.log == ["GET /state", "POST /select {\"input\":2}"],
          "\(away.log) \(home.log)")
    // A quick run of choices sends only the last; the default comes from the
    // config (the test run's own, never the user's).
    var c = RadioConfig.load()
    c.antselDefault = 4
    c.save()
    A.shared.select(preset: "a", freq: 80_400_000, antenna: 3)
    A.shared.select(preset: "b", freq: 81_300_000, antenna: nil)
    A.shared.waitIdle()
    check("antsel: a quick run sends only the last, and no input means the default",
          home.log.suffix(2) == ["GET /state", "POST /select {\"input\":4}"] && home.log.count == 4, "\(home.log)")
    A.shared.select(preset: "c", freq: 81_300_000, antenna: 4)
    A.shared.waitIdle()
    check("antsel: already on the input, nothing is sent", home.log.count == 5 && home.log.last == "GET /state", "\(home.log)")
    A.shared.select(preset: "MW", freq: 954_000, antenna: 2)
    A.shared.waitIdle()
    check("antsel: medium wave never asks", home.log.count == 5, "\(home.log)")
    // An edit to the station on air (its antenna, the default) applies at
    // once; off a preset nothing happens.
    let onAir: [Receiver.Preset] = [.init(name: "FM X", freq: 81_300_000, mode: 1, antenna: 3)]
    A.shared.reapply(freqHz: 81_300_000, mode: 1, presets: onAir)
    A.shared.waitIdle()
    check("antsel: reapply on a preset switches to its antenna",
          home.log.count == 7 && home.log.last == "POST /select {\"input\":3}", "\(home.log)")
    A.shared.reapply(freqHz: 81_350_000, mode: 1, presets: onAir)
    A.shared.waitIdle()
    check("antsel: off a preset, reapply does nothing", home.log.count == 7, "\(home.log)")
    // The Antenna row: switches, and on a preset keeps the pick as the
    // station's antenna (2026-12-02: ANT 2 on 77.5 MHz went back to ANT 4 at
    // the next choice of the preset, since the pick was never stored).
    let hdir = NSTemporaryDirectory() + "antsel-hand-\(getpid())"
    try? FileManager.default.createDirectory(atPath: hdir, withIntermediateDirectories: true)
    let hpath = hdir + "/presets.json"
    try? PresetStore.save(["General": [
        "NHK-FM JOXU-FM": .init(frequency: 77_500_000, bandwidth: 250_000, mode: 1),
        "77.5 NFM": .init(frequency: 77_500_000, bandwidth: 12_500, mode: 0),
        "FM CATV": .init(frequency: 80_400_000, bandwidth: 200_000, mode: 1, antenna: 2),
        "MW TBS": .init(frequency: 954_000, bandwidth: 9000, mode: 2),
    ]], path: hpath)
    func ant(_ name: String) -> Int? { PresetStore.load(path: hpath)["General"]?[name]?.antenna }
    let kept = A.shared.pickByHand(2, freqHz: 77_500_000, mode: 1, path: hpath)
    A.shared.waitIdle()
    check("antsel hand: on a preset the pick switches and is kept by that station",
          kept && ant("NHK-FM JOXU-FM") == 2 && home.log.last == "POST /select {\"input\":2}", "\(home.log)")
    check("antsel hand: the same frequency in another mode is left alone", ant("77.5 NFM") == nil)
    let again = A.shared.pickByHand(2, freqHz: 77_500_000, mode: 1, path: hpath)
    A.shared.waitIdle()
    check("antsel hand: the same pick again writes nothing", !again && ant("NHK-FM JOXU-FM") == 2)
    A.shared.pickByHand(4, freqHz: 80_400_000, mode: 1, path: hpath)
    A.shared.waitIdle()
    check("antsel hand: the default's own number is kept as no antenna of its own",
          ant("FM CATV") == nil && home.log.last == "POST /select {\"input\":4}", "\(home.log)")
    let off = A.shared.pickByHand(3, freqHz: 77_550_000, mode: 1, path: hpath)
    A.shared.waitIdle()
    check("antsel hand: off a preset it only switches",
          !off && home.log.last == "POST /select {\"input\":3}" && ant("NHK-FM JOXU-FM") == 2, "\(home.log)")
    let mw = A.shared.pickByHand(2, freqHz: 954_000, mode: 2, path: hpath)
    A.shared.waitIdle()
    check("antsel hand: below 30 MHz nothing is kept", !mw && ant("MW TBS") == nil)
    // With no own preset in the tuned mode, the entries at the frequency take it.
    _ = try? PresetStore.setAntenna(3, freqHz: 77_500_000, mode: 2, path: hpath)
    check("store: no entry in the mode, every entry at the frequency takes it",
          ant("NHK-FM JOXU-FM") == 3 && ant("77.5 NFM") == 3)
    try? FileManager.default.removeItem(atPath: hdir)
    c.antselDefault = 0
    c.save()
    unsetenv("DECK_RX_ANTSEL_HOSTS")
    away.stop(); home.stop()
}
