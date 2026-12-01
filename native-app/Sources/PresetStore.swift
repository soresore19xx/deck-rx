import Foundation

/// The deck-rx-owned preset store, and the SDR++ import that fills it.
///
/// Port of `src/presets.ts`. Two rules come across with it and neither is
/// negotiable:
///
///   * **SDR++'s `frequency_manager_config.json` is read-only.** Its parser is
///     strict — indent 4, float bandwidths, ASCII or Latin-1 names — and any
///     in-place rewrite, a plain JSON round-trip included, breaks SDR++ on its
///     next launch.
///   * **The deck-rx store is UTF-8 clean**, which is why it exists separately:
///     Japanese broadcaster names round-trip here and would not there.
enum PresetStore {

    struct Entry: Codable {
        var frequency: Double
        var bandwidth: Double
        var mode: Int
        /// The antenna selector input (1...4) this station is received on;
        /// nil means the configured default (AntennaSelector).
        var antenna: Int? = nil
    }

    struct ImportResult {
        var added = 0
        var skipped = 0
        var migrated = 0
        var lists = 0
    }

    static var storePath: String { Receiver.presetsPath }

    /// Where SDR++ keeps its bookmarks. Only ever read, never written — see
    /// CLAUDE.md. On iOS there is no SDR++ to read from and the path resolves
    /// to a container file that does not exist; the importer reports "no such
    /// file" the same way it does on a Mac without SDR++ installed.
    static var sdrppPath: String {
        Plat.appSupport
            .appendingPathComponent("sdrpp/frequency_manager_config.json")
            .path
    }

    // MARK: load / save

    /// Missing or unreadable returns empty rather than throwing: a machine with
    /// no presets yet is the normal first run, not a failure.
    static func load(path: String? = nil) -> [String: [String: Entry]] {
        guard let d = FileManager.default.contents(atPath: path ?? storePath),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let lists = root["lists"] as? [String: Any] else { return [:] }
        var out: [String: [String: Entry]] = [:]
        for (listName, listAny) in lists {
            guard let list = listAny as? [String: Any],
                  let bms = list["bookmarks"] as? [String: Any] else { continue }
            var entries: [String: Entry] = [:]
            for (name, e) in bms {
                guard let d = e as? [String: Any],
                      let f = num(d["frequency"]) else { continue }
                entries[name] = Entry(frequency: f,
                                      bandwidth: num(d["bandwidth"]) ?? 0,
                                      mode: d["mode"] as? Int ?? 1,
                                      antenna: AntennaSelector.valid(d["antenna"] as? Int))
            }
            out[listName] = entries
        }
        return out
    }

    private static func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        return nil
    }

    /// The list a new bookmark goes into: the one that already holds the most,
    /// or a new one if the store is empty. Picking the busiest rather than
    /// making a second list keeps an imported set and the user's own additions
    /// in one place, which is where the preset list reads them from anyway.
    static func defaultListName(_ lists: [String: [String: Entry]]) -> String {
        lists.max(by: { $0.value.count < $1.value.count })?.key ?? "deck-rx"
    }

    /// Add or replace a bookmark by name. Returns the name actually used: a
    /// second station on the same name would silently overwrite the first, so
    /// a suffix is added instead.
    @discardableResult
    static func add(name: String, frequency: Double, mode: Int,
                    bandwidth: Double, path: String? = nil) throws -> String {
        var lists = load(path: path)
        let key = defaultListName(lists)
        var list = lists[key] ?? [:]
        var unique = name.isEmpty ? String(format: "%.0f kHz", frequency / 1000) : name
        if list[unique] != nil {
            var n = 2
            while list["\(unique) (\(n))"] != nil { n += 1 }
            unique = "\(unique) (\(n))"
        }
        list[unique] = Entry(frequency: frequency, bandwidth: bandwidth, mode: mode)
        lists[key] = list
        try save(lists, path: path)
        return unique
    }

    /// Remove by name, from whichever list holds it.
    static func remove(name: String, path: String? = nil) throws {
        var lists = load(path: path)
        for (key, var list) in lists where list[name] != nil {
            list.removeValue(forKey: name)
            lists[key] = list
        }
        try save(lists, path: path)
    }

    /// Rename and/or re-point a bookmark. The name is the key, so a rename is a
    /// remove and an insert; doing both here keeps it one write. `antenna` is
    /// what the entry is to hold, nil for the default; below
    /// `AntennaSelector.minHz` none is kept (the selector is not in that path).
    static func update(oldName: String, name: String, frequency: Double, mode: Int,
                       bandwidth: Double, antenna: Int?, path: String? = nil) throws {
        var lists = load(path: path)
        let ant = frequency >= AntennaSelector.minHz ? AntennaSelector.valid(antenna) : nil
        var done = false
        for (key, var list) in lists where list[oldName] != nil {
            list.removeValue(forKey: oldName)
            list[name] = Entry(frequency: frequency, bandwidth: bandwidth, mode: mode, antenna: ant)
            lists[key] = list
            done = true
        }
        if !done {
            let key = defaultListName(lists)
            var list = lists[key] ?? [:]
            list[name] = Entry(frequency: frequency, bandwidth: bandwidth, mode: mode, antenna: ant)
            lists[key] = list
        }
        try save(lists, path: path)
    }

    /// Give the station the receiver is on the antenna `antenna` (nil for the
    /// default): every entry at `freqHz`, only those in `mode` when there are
    /// any — the station `AntennaSelector.reapply` would find, whichever of
    /// them it finds. Below `AntennaSelector.minHz`, on no entry, or already
    /// so, nothing is written (a write moves the file's time, which sync reads
    /// as an edit). Returns whether the store changed.
    @discardableResult
    static func setAntenna(_ antenna: Int?, freqHz: Double, mode: Int, path: String? = nil) throws -> Bool {
        guard freqHz >= AntennaSelector.minHz else { return false }
        var lists = load(path: path)
        let f = freqHz.rounded()
        let at = lists.flatMap { list in
            list.value.filter { $0.value.frequency.rounded() == f }.map { (list: list.key, name: $0.key, mode: $0.value.mode) }
        }
        let inMode = at.filter { $0.mode == mode }
        let ant = AntennaSelector.valid(antenna)
        var changed = false
        for e in (inMode.isEmpty ? at : inMode) where lists[e.list]?[e.name]?.antenna != ant {
            lists[e.list]?[e.name]?.antenna = ant
            changed = true
        }
        if changed { try save(lists, path: path) }
        return changed
    }

    static func save(_ lists: [String: [String: Entry]], path: String? = nil) throws {
        var root: [String: Any] = [:]
        var out: [String: Any] = [:]
        for (listName, entries) in lists {
            var bms: [String: Any] = [:]
            for (name, e) in entries {
                var b: [String: Any] = ["frequency": e.frequency, "bandwidth": e.bandwidth, "mode": e.mode]
                if let a = AntennaSelector.valid(e.antenna) { b["antenna"] = a }
                bms[name] = b
            }
            out[listName] = ["bookmarks": bms]
        }
        root["lists"] = out
        let d = try JSONSerialization.data(withJSONObject: root,
                                           options: [.prettyPrinted, .sortedKeys])
        try d.write(to: URL(fileURLWithPath: path ?? storePath), options: .atomic)
    }

    // MARK: import

    private static func isAscii(_ s: String) -> Bool { s.allSatisfy { $0.isASCII } }

    /// Collapses entries that share a frequency. Identity is the frequency, not
    /// the name: the same station arriving twice under two spellings is one
    /// station. The JP DB's name wins when it knows the frequency; failing
    /// that, a non-ASCII name beats an ASCII one, because the ASCII one is the
    /// SDR++ placeholder.
    static func dedupeByFrequency(_ bookmarks: [String: Entry]) -> ([String: Entry], Int) {
        var byFreq: [Int: [(String, Entry)]] = [:]
        for (name, e) in bookmarks {
            byFreq[Int(e.frequency.rounded()), default: []].append((name, e))
        }
        var result: [String: Entry] = [:]
        var removed = 0
        for (freq, entries) in byFreq {
            if entries.count == 1 {
                result[entries[0].0] = entries[0].1
                continue
            }
            let jp = StationLabel.rawName(freqHz: Double(freq))
            var pick: (String, Entry)
            if let jp {
                pick = entries.first { $0.0 == jp } ?? (jp, entries[0].1)
            } else {
                pick = entries.first { !isAscii($0.0) } ?? entries[0]
            }
            result[pick.0] = pick.1
            removed += entries.count - 1
        }
        return (result, removed)
    }

    /// Merges SDR++'s bookmarks into the deck-rx store. Never writes to SDR++.
    /// The region is not a parameter: naming here is region-less on purpose,
    /// so a bookmarked out-of-region station keeps its real name.
    static func importFromSdrpp(sdrPath: String? = nil,
                                storePath: String? = nil) throws -> ImportResult {
        let src = load(path: sdrPath ?? Self.sdrppPath)
        var dst = load(path: storePath)
        var r = ImportResult()

        for (listName, srcEntries) in src {
            let isNewList = dst[listName] == nil
            var dstEntries = dst[listName] ?? [:]
            let (cleaned, removed) = dedupeByFrequency(dstEntries)
            dstEntries = cleaned
            r.migrated += removed
            var changed = removed > 0

            var existingByFreq: [Int: String] = [:]
            for (n, e) in dstEntries { existingByFreq[Int(e.frequency.rounded())] = n }

            // Sorted by frequency, not by whatever order the JSON happened to
            // be in. The plugin iterates file order, which decides an outcome
            // it should not: a simulcast broadcaster is one name at two
            // frequencies (NHK at 594 kHz and 82.5 MHz), the store is
            // name-keyed, so whichever is seen first wins and the other is
            // dropped. That made the result depend on the order SDR++ happened
            // to write its file. Ascending frequency keeps the MW entry, which
            // is the one whose name came from the MW table.
            for (bmName, bm) in srcEntries.sorted(by: { $0.value.frequency < $1.value.frequency }) {
                let freq = Int(bm.frequency.rounded())
                // The bookmark's own name, as the user wrote it in SDR++. The
                // station database names the LCD's station line and the labels
                // on the trace; a preset is the user's wording for their own
                // entry, and overwriting it with the broadcaster's official
                // name lost the distinction they made.
                let finalName = bmName
                // Frequency is identity, so a frequency already present is a
                // skip regardless of what it is called.
                if existingByFreq[freq] != nil { r.skipped += 1; continue }
                // A different frequency already under this name is also a skip:
                // the store is name-keyed, so adding would overwrite whatever
                // the user put there by hand.
                if dstEntries[finalName] != nil { r.skipped += 1; continue }
                dstEntries[finalName] = Entry(frequency: Double(freq),
                                              bandwidth: bm.bandwidth, mode: bm.mode)
                existingByFreq[freq] = finalName
                r.added += 1
                changed = true
            }
            if isNewList && changed { r.lists += 1 }
            dst[listName] = dstEntries
        }
        try save(dst, path: storePath)
        return r
    }
}
