// === Claude origin ===
// Created/placed by Anthropic Claude Code at: 2026-10-10-020000
// Presets and per-station gains kept in step with the plugin and the other
// devices through the sync hub (src/syncHub.ts): a port of src/syncCore.ts +
// syncClient.ts.
// ====================
import Foundation

/// The rules, as `src/syncCore.ts` states them; the tests on both sides run
/// the same cases. The local files are the cache: a sync compares them with
/// what the hub last confirmed, sends what differs, and folds in the answer.
/// An edit made while the hub is out of reach is still a difference next time.
enum SyncCore {
    /// A preset ({frequency, bandwidth, mode}) or a gain index.
    enum Value: Codable, Equatable {
        case num(Double)
        case obj([String: Double])

        init(from d: Decoder) throws {
            let c = try d.singleValueContainer()
            if let n = try? c.decode(Double.self) { self = .num(n); return }
            self = .obj(try c.decode([String: Double].self))
        }
        func encode(to e: Encoder) throws {
            var c = e.singleValueContainer()
            switch self {
            case .num(let n): try c.encode(n)
            case .obj(let o): try c.encode(o)
            }
        }
    }

    struct Record: Codable, Equatable {
        var c: String
        var k: String
        var v: Value?
        var t: Double
        var s: Int?

        private enum Keys: String, CodingKey { case c, k, v, t, s }
        // A deletion must go out as `"v": null`: the synthesized encoder would
        // leave the key out, and the hub turns a record without one away.
        func encode(to e: Encoder) throws {
            var x = e.container(keyedBy: Keys.self)
            try x.encode(c, forKey: .c)
            try x.encode(k, forKey: .k)
            if let v { try x.encode(v, forKey: .v) } else { try x.encodeNil(forKey: .v) }
            try x.encode(t, forKey: .t)
            try x.encodeIfPresent(s, forKey: .s)
        }
    }

    struct BaseEntry: Codable, Equatable { var v: Value?; var t: Double }
    typealias Snapshot = [String: [String: Value]]
    typealias Base = [String: [String: BaseEntry]]

    static let presets = "preset", gainAuto = "gainAuto", gainSaved = "gainSaved"
    /// Stations kept in mono (StationMono). Solo and the iPad only.
    static let mono = "mono"
    /// A preset's antenna selector input: `list::name` → 1...4. Kept in the
    /// preset file next to the station but synced as a collection of its own:
    /// a version that predates it ignores a collection it does not keep, where
    /// an extra field in the preset record would be dropped on its next write
    /// and sent back stripped. (`PRESET_ANT` in syncCore.ts.)
    static let presetAnt = "presetAnt"

    /// This side's changes since the hub last confirmed (`diffLocal`). Only
    /// the collections in `local`: one this side does not keep is not a
    /// deletion of it.
    static func diff(local: Snapshot, base: Base, t: [String: Double], first: Bool) -> [Record] {
        var out: [Record] = []
        for c in local.keys.sorted() {
            let lc = local[c] ?? [:], bc = base[c] ?? [:]
            for k in Set(lc.keys).union(bc.keys).sorted() {
                let lv = lc[k], bv = bc[k]?.v
                if lv == bv { continue }
                out.append(Record(c: c, k: k, v: lv, t: first ? 0 : (t[c] ?? 0)))
            }
        }
        return out
    }

    /// Fold the hub's answer in (`applyRemote`); the collections that changed.
    @discardableResult
    static func apply(local: inout Snapshot, base: inout Base, remote: [Record]) -> Set<String> {
        var changed = Set<String>()
        for r in remote {
            base[r.c, default: [:]][r.k] = BaseEntry(v: r.v, t: r.t)
            if local[r.c]?[r.k] == r.v { continue }
            local[r.c, default: [:]][r.k] = r.v
            changed.insert(r.c)
        }
        return changed
    }

    /// `list::name` → {frequency, bandwidth, mode}.
    static func snapshot(of lists: [String: [String: PresetStore.Entry]]) -> [String: Value] {
        var out: [String: Value] = [:]
        for (list, entries) in lists {
            for (name, e) in entries {
                out["\(list)::\(name)"] = .obj(["frequency": e.frequency, "bandwidth": e.bandwidth,
                                                 "mode": Double(e.mode)])
            }
        }
        return out
    }

    /// `list::name` → antenna, for the entries that have one.
    static func antennas(of lists: [String: [String: PresetStore.Entry]]) -> [String: Value] {
        var out: [String: Value] = [:]
        for (list, entries) in lists {
            for (name, e) in entries {
                if let a = AntennaSelector.valid(e.antenna) { out["\(list)::\(name)"] = .num(Double(a)) }
            }
        }
        return out
    }

    /// Apply preset and antenna records onto `lists`. A preset record leaves
    /// the entry's antenna alone (it travels on its own); an antenna record
    /// for a preset this side does not hold is dropped.
    static func applyPresets(_ remote: [Record], to lists: inout [String: [String: PresetStore.Entry]]) {
        func split(_ k: String) -> (String, String)? {
            guard let sep = k.range(of: "::") else { return nil }
            return (String(k[..<sep.lowerBound]), String(k[sep.upperBound...]))
        }
        for r in remote where r.c == presets {
            guard let (list, name) = split(r.k) else { continue }
            if case .obj(let o)? = r.v, let f = o["frequency"] {
                lists[list, default: [:]][name] = PresetStore.Entry(
                    frequency: f, bandwidth: o["bandwidth"] ?? 0, mode: Int(o["mode"] ?? 1),
                    antenna: lists[list]?[name]?.antenna)
            } else {
                lists[list]?[name] = nil
            }
        }
        for r in remote where r.c == presetAnt {
            guard let (list, name) = split(r.k), lists[list]?[name] != nil else { continue }
            if case .num(let n)? = r.v { lists[list]?[name]?.antenna = AntennaSelector.valid(Int(n)) }
            else { lists[list]?[name]?.antenna = nil }
        }
    }
}

/// The app's side of sync, on a timer. `onChange` runs on the main thread
/// when another device's change has been written into the local files.
final class SyncClient {
    static let shared = SyncClient()

    var onPresetsChanged: (() -> Void)?
    /// The hubs to try, in order: `DECK_RX_SYNC_HUBS` if set, else the
    /// config's `syncHubs`. Read on every start, so a hub entered in Options
    /// takes effect without a relaunch.
    private var hubs: [String] = []

    /// "host", "host:port" or a URL, comma-separated; the port defaults to 8772.
    static func parseHubs(_ s: String) -> [String] {
        s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .map { h in
                let u = h.contains("://") ? h : "http://\(h)"
                let afterScheme = u.components(separatedBy: "://")[1]
                return afterScheme.contains(":") ? u : "\(u):8772"
            }
    }

    private static func configuredHubs() -> [String] {
        if let e = ProcessInfo.processInfo.environment["DECK_RX_SYNC_HUBS"] { return parseHubs(e) }
#if targetEnvironment(simulator)
        // A simulator is a test bench, not a device: on 2026-10-14 one used for
        // a layout check pushed its stale presets into the live hub. It syncs
        // only when DECK_RX_SYNC_HUBS names a hub on purpose.
        return []
#else
        return parseHubs(RadioConfig.load().syncHubs)
#endif
    }
    private let queue = DispatchQueue(label: "deck-rx.sync", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var running = false
    private var lastHub: String?
    private(set) var lastResult = "not yet"

    /// `antennas`: set once this side has synced `SyncCore.presetAnt`; until
    /// then its antennas go up at t 0 (see syncOnce).
    private struct State: Codable { var seq: Int; var base: SyncCore.Base; var antennas: Bool? }

    private var statePath: String {
        if let p = ProcessInfo.processInfo.environment["DECK_RX_SYNC_STATE"], !p.isEmpty { return p }
        return Plat.appSupport.appendingPathComponent("deck-rx/sync-state.json").path
    }
    /// The caller's own file, or the app's own from the app (`Plat.writesUserFiles`).
    private var mayWriteState: Bool {
        !(ProcessInfo.processInfo.environment["DECK_RX_SYNC_STATE"] ?? "").isEmpty || Plat.writesUserFiles
    }

    /// Every 30 s from now, the first after 2 s. Again on a later call only
    /// restarts the timer (the iPad calls this on becoming active).
    func start() {
        let h = Self.configuredHubs()
        guard !h.isEmpty else {
            appLog("[sync] no hub configured — sync disabled")
            queue.async { self.timer?.cancel(); self.timer = nil; self.hubs = [] }
            return
        }
        queue.async {
            if h != self.hubs { self.lastHub = nil }
            self.hubs = h
            self.timer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 2, repeating: 30)
            t.setEventHandler { [weak self] in self?.syncOnce() }
            t.resume()
            self.timer = t
        }
    }

    /// The iPad stops while in the background; what changed meanwhile goes
    /// up on the next start.
    func stop() {
        queue.async { self.timer?.cancel(); self.timer = nil }
    }

    private func loadState() -> State {
        if let d = FileManager.default.contents(atPath: statePath),
           let s = try? JSONDecoder().decode(State.self, from: d) { return s }
        return State(seq: 0, base: [:], antennas: nil)
    }

    private static func mtimeMs(_ path: String) -> Double {
        let a = try? FileManager.default.attributesOfItem(atPath: path)
        return ((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000
    }

    private struct Answer: Codable { var seq: Int; var records: [SyncCore.Record] }
    private struct Request: Codable { var since: Int; var records: [SyncCore.Record]; var who: String }

    private func post(_ hub: String, _ req: Request) -> Answer? {
        guard let url = URL(string: "\(hub)/sync"), let body = try? JSONEncoder().encode(req) else { return nil }
        var r = URLRequest(url: url, timeoutInterval: 5)
        r.httpMethod = "POST"
        r.httpBody = body
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let sem = DispatchSemaphore(value: 0)
        var out: Answer?
        URLSession.shared.dataTask(with: r) { data, resp, _ in
            defer { sem.signal() }
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data else { return }
            out = try? JSONDecoder().decode(Answer.self, from: data)
        }.resume()
        _ = sem.wait(timeout: .now() + 7)
        return out
    }

    /// One round, on `queue`.
    private func syncOnce() {
        guard !running else { return }
        running = true
        defer { running = false }
        var state = loadState()
        let gm = GainMemory.shared
        let maps = gm.maps()
        let presetLists = PresetStore.load()
        var local: SyncCore.Snapshot = [
            SyncCore.presets: SyncCore.snapshot(of: presetLists),
            SyncCore.presetAnt: SyncCore.antennas(of: presetLists),
            SyncCore.gainAuto: maps.gains.mapValues { .num(Double($0)) },
            SyncCore.gainSaved: maps.saved.mapValues { .num(Double($0)) },
            SyncCore.mono: StationMono.shared.map().mapValues { .num(Double($0)) },
        ]
        let first = state.seq == 0 && state.base.isEmpty
        let presetsT = Self.mtimeMs(PresetStore.storePath)
        // The first round that keeps antennas sends them at t 0, like a first
        // sync: a version without them may have pulled the collection into
        // `base` with nothing behind it in the file, and at the file's time
        // those would go up as deletions and win. At t 0 they are turned down
        // and the hub answers with what stands, which then lands in the file.
        let t = [SyncCore.presets: presetsT,
                 SyncCore.presetAnt: state.antennas == true ? presetsT : 0,
                 SyncCore.gainAuto: gm.mtimeMs, SyncCore.gainSaved: gm.mtimeMs,
                 SyncCore.mono: StationMono.shared.mtimeMs]
        let recs = SyncCore.diff(local: local, base: state.base, t: t, first: first)
#if os(iOS)
        let who = "ipad"
#else
        let who = "solo"
#endif
        let order = lastHub.map { h in [h] + hubs.filter { $0 != h } } ?? hubs
        var answer: Answer?
        for hub in order {
            if let a = post(hub, Request(since: state.seq, records: recs, who: who)) {
                answer = a; lastHub = hub; break
            }
        }
        guard let answer else {
            if lastResult != "offline" { appLog("[sync] hub out of reach, working from the local files") }
            lastResult = "offline"
            return
        }
        let changed = SyncCore.apply(local: &local, base: &state.base, remote: answer.records)
        if changed.contains(SyncCore.presets) || changed.contains(SyncCore.presetAnt) {
            // Re-read just before writing: only the keys the hub sent change.
            var lists = PresetStore.load()
            SyncCore.applyPresets(answer.records, to: &lists)
            try? PresetStore.save(lists)
            DispatchQueue.main.async { self.onPresetsChanged?() }
        }
        if changed.contains(SyncCore.gainAuto) || changed.contains(SyncCore.gainSaved) {
            var g: [String: Int?] = [:], s: [String: Int?] = [:]
            for r in answer.records {
                var v: Int? = nil
                if case .num(let n)? = r.v { v = Int(n) }
                if r.c == SyncCore.gainAuto { g[r.k] = .some(v) }
                if r.c == SyncCore.gainSaved { s[r.k] = .some(v) }
            }
            gm.apply(gains: g, saved: s)
        }
        if changed.contains(SyncCore.mono) {
            var m: [String: Int?] = [:]
            for r in answer.records where r.c == SyncCore.mono {
                if case .num(let n)? = r.v { m[r.k] = .some(Int(n)) } else { m[r.k] = .some(nil) }
            }
            // The demodulator reads the store per packet, and the badge on
            // its next refresh: nothing to tell.
            StationMono.shared.apply(m)
        }
        state.seq = answer.seq
        state.antennas = true
        if mayWriteState, let d = try? JSONEncoder().encode(state) {
            try? d.write(to: URL(fileURLWithPath: statePath), options: .atomic)
        }
        if !recs.isEmpty || !changed.isEmpty || lastResult != "synced" {
            appLog("[sync] \(lastHub ?? ""): sent \(recs.count), took in \(changed.sorted().joined(separator: ",")) (seq \(answer.seq))")
        }
        lastResult = "synced"
    }
}
