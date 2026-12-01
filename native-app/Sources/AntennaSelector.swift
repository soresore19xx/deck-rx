// === Claude origin ===
// Created/placed by Anthropic Claude Code at: 2026-11-30-200219
// Switches the external antenna selector when a preset is chosen: a port of
// src/antennaSelector.ts.
// ====================
import Foundation

/// The antenna selector: an external box that picks which of four antennas
/// feeds the receivers, driven over a small HTTP API (docs/antenna-selector.md).
/// A preset may name the input its station is received on; choosing that
/// preset switches the box.
///
/// The box hangs off one of possibly several computers, each running the same
/// server, and only the one it is plugged into answers `"connected": true`. So
/// every configured host is asked and the connected one is used — first in
/// line next time.
///
/// Fire-and-forget and latest-wins: a fast run through the presets asks for
/// several inputs in a row, only the last of which matters, and a tune never
/// waits for the box. The rule (`antenna(forFreq:own:default:)`) and the host
/// parsing run the same cases as the plugin's tests.
final class AntennaSelector {
    static let shared = AntennaSelector()

    static let port = 8790
    /// Below this the selector is not in the signal path: medium and short
    /// wave come in on an antenna of their own, so a preset there never switches.
    static let minHz = 30_000_000.0
    /// Requests this close together are one.
    private static let settle = 0.1

    /// 1...4, or nil for anything else.
    static func valid(_ v: Int?) -> Int? {
        guard let v, (1...4).contains(v) else { return nil }
        return v
    }

    /// The input choosing a preset selects: its own, else the configured
    /// default (0 = none). Nil leaves the box where it is.
    static func antenna(forFreq freq: Double, own: Int?, default def: Int) -> Int? {
        guard freq >= minHz else { return nil }
        return valid(own) ?? valid(def)
    }

    /// "host", "host:port" or a URL, comma-separated; the port defaults to 8790.
    static func parseHosts(_ s: String) -> [String] {
        s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .map { h in
                let u = h.contains("://") ? h : "http://\(h)"
                let afterScheme = u.components(separatedBy: "://")[1]
                return afterScheme.contains(":") ? u : "\(u):\(port)"
            }
    }

    /// The config's `antselHosts` / `antselDefault`, read per call so an edit in
    /// Options takes effect at once. `DECK_RX_ANTSEL_HOSTS` overrides the hosts.
    /// A simulator is a test bench: it reaches a box only when the variable
    /// names one (the sync client's rule, for the same reason).
    static func configured() -> (hosts: [String], def: Int) {
        let c = RadioConfig.load()
        let def = valid(c.antselDefault) ?? 0
        if let e = ProcessInfo.processInfo.environment["DECK_RX_ANTSEL_HOSTS"] { return (parseHosts(e), def) }
#if targetEnvironment(simulator)
        return ([], def)
#else
        return (parseHosts(c.antselHosts), def)
#endif
    }

    private let queue = DispatchQueue(label: "deck-rx.antsel", qos: .userInitiated)
    private let lock = NSLock()
    private var wanted: (n: Int, hosts: [String], why: String)?
    private var busy = false
    private var lastHost: String?
    private var known: Int?
    private var knownAt = Date.distantPast

    /// The input the selector was last seen on: nil when no listed host has it
    /// or nobody has asked yet. Refreshed by `refresh()` and by every request.
    var current: Int? { lock.lock(); defer { lock.unlock() }; return known }

    /// Ask the hosts for the selector's input, in the background, at most
    /// every `minInterval` seconds. The front buttons and the other apps move
    /// it too, so a display of it has to ask again from time to time.
    func refresh(minInterval: TimeInterval = 3, then: (() -> Void)? = nil) {
        lock.lock()
        let due = Date().timeIntervalSince(knownAt) >= minInterval
        if due { knownAt = Date() }
        lock.unlock()
        guard due else { return }
        let (hosts, _) = Self.configured()
        guard !hosts.isEmpty else { return }
        queue.async {
            let order = self.order(hosts)
            for h in order {
                let st = self.request("\(h)/state")
                guard st.code == 200, st.json?["connected"] as? Bool == true else { continue }
                self.lock.lock(); self.lastHost = h; self.known = st.json?["input"] as? Int; self.lock.unlock()
                if let then { DispatchQueue.main.async(execute: then) }
                return
            }
            self.lock.lock(); self.known = nil; self.lock.unlock()
            if let then { DispatchQueue.main.async(execute: then) }
        }
    }

    /// Switch to input `n` now, whatever is tuned: the Options row that picks
    /// the antenna by hand. Same queue as the preset switches, so the later of
    /// the two wins.
    func selectNow(_ n: Int) {
        let (hosts, _) = Self.configured()
        guard !hosts.isEmpty, let n = Self.valid(n) else { return }
        lock.lock()
        wanted = (n, hosts, "the Antenna row")
        known = n
        let start = !busy
        busy = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    /// The Antenna row's pick: switch to `n` now and, when the receiver sits on
    /// a preset at 30 MHz and up, keep `n` as that station's antenna, so
    /// choosing the station again comes back to it. A pick that only switched
    /// was undone by the next choice of the preset (2026-12-02: ANT 2 picked
    /// on 77.5 MHz went back to the default ANT 4). The default's own number
    /// is kept as no antenna of its own, as the Edit sheet's "Default" is.
    /// Returns whether the preset store changed: the caller's preset list
    /// holds each preset's antenna and has to be read again.
    @discardableResult
    func pickByHand(_ n: Int, freqHz: Double, mode: Int, path: String? = nil) -> Bool {
        guard let n = Self.valid(n) else { return false }
        selectNow(n)
        let (hosts, def) = Self.configured()
        guard !hosts.isEmpty else { return false }
        return (try? PresetStore.setAntenna(n == def ? nil : n, freqHz: freqHz, mode: mode, path: path)) ?? false
    }

    private func order(_ hosts: [String]) -> [String] {
        lock.lock(); let last = lastHost; lock.unlock()
        return last.flatMap { l in hosts.contains(l) ? [l] + hosts.filter { $0 != l } : nil } ?? hosts
    }

    /// Switch the box for a preset just chosen. Returns at once; `name` is for
    /// the log. Nothing happens without a configured host.
    func select(preset name: String, freq: Double, antenna: Int?) {
        let (hosts, def) = Self.configured()
        guard !hosts.isEmpty, let n = Self.antenna(forFreq: freq, own: antenna, default: def) else { return }
        lock.lock()
        wanted = (n, hosts, name)
        let start = !busy
        busy = true
        lock.unlock()
        if start { queue.asyncAfter(deadline: .now() + Self.settle) { self.drain() } }
    }

    /// After an edit that changes what the tuned station selects (its antenna,
    /// the default, the hosts): switch now if the receiver sits on a preset, as
    /// choosing it again would. Off a preset nothing happens — tuning by hand
    /// never switches.
    func reapply(freqHz: Double, mode: Int, presets: [Receiver.Preset]? = nil) {
        let list = presets ?? Receiver.presets()
        let f = freqHz.rounded()
        guard let p = list.first(where: { $0.freq.rounded() == f && $0.mode == mode })
                ?? list.first(where: { $0.freq.rounded() == f }) else { return }
        p.selectAntenna()
    }

    /// Blocks until every queued request has been sent. For tests.
    func waitIdle() {
        while true {
            lock.lock(); let b = busy; lock.unlock()
            if !b { return }
            usleep(20_000)
        }
    }

    /// Forget the host that answered last. For tests.
    func reset() { lock.lock(); lastHost = nil; lock.unlock() }

    private func drain() {
        while true {
            lock.lock()
            guard let w = wanted else { busy = false; lock.unlock(); return }
            wanted = nil
            lock.unlock()
            selectOnce(w.n, hosts: w.hosts, why: w.why)
        }
    }

    private func selectOnce(_ n: Int, hosts: [String], why: String) {
        var missed: [String] = []
        for h in order(hosts) {
            let st = request("\(h)/state")
            guard st.code == 200, st.json?["connected"] as? Bool == true else {
                missed.append("\(h): \(st.error ?? "no box")")
                continue
            }
            lock.lock(); lastHost = h; known = st.json?["input"] as? Int; lock.unlock()
            // Already there: the front buttons and the other apps move it too.
            if st.json?["input"] as? Int == n {
                appLog("[antsel] ANT\(n) for \(why): already there (\(h))")
                return
            }
            let r = request("\(h)/select", body: ["input": n])
            if r.code == 200 {
                lock.lock(); known = n; lock.unlock()
                appLog("[antsel] ANT\(n) for \(why) (\(h))")
            } else {
                appLog("[antsel] ANT\(n) for \(why): \(h) answered \(r.error ?? "HTTP \(r.code)") \(r.json?["error"] as? String ?? "")")
            }
            return
        }
        lock.lock(); known = nil; lock.unlock()
        appLog("[antsel] ANT\(n) for \(why): no selector connected (\(missed.joined(separator: "; ")))")
    }

    private func request(_ url: String, body: [String: Any]? = nil) -> (code: Int, json: [String: Any]?, error: String?) {
        guard let u = URL(string: url) else { return (0, nil, "bad address") }
        var r = URLRequest(url: u, timeoutInterval: 2)
        if let body {
            r.httpMethod = "POST"
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let sem = DispatchSemaphore(value: 0)
        var out: (code: Int, json: [String: Any]?, error: String?) = (0, nil, "no answer")
        URLSession.shared.dataTask(with: r) { data, resp, err in
            defer { sem.signal() }
            if let err { out = (0, nil, err.localizedDescription); return }
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            out = ((resp as? HTTPURLResponse)?.statusCode ?? 0, json, nil)
        }.resume()
        _ = sem.wait(timeout: .now() + 3)
        return out
    }
}
