// The rtl_tcp client, without a server.
//
// The same cases and the same numbers as test/rtlTcp.test.ts: the two clients
// share no code, so they share these instead. The client runs `inline` here —
// every entry point on the caller's thread — and its commands go to a recorder
// instead of a socket.

import Foundation

/// A client wired to a command recorder.
private final class Rig {
    let c: RtlTcpClient
    var sent = [Data]()
    var infos = [SpyClient.DeviceInfo]()
    var syncs = [SpyClient.SyncInfo]()
    var packets = [SpyClient.IQPacket]()
    var errors = [Error]()

    init(settle: TimeInterval = 0, link: Bool = false) {
        c = RtlTcpClient(rateSettle: settle, inline: true,
                         link: link ? { NullLink() } : nil)
        c.send = { [unowned self] d in self.sent.append(d) }
        c.onDeviceInfo = { [unowned self] in self.infos.append($0) }
        c.onSync = { [unowned self] in self.syncs.append($0) }
        c.onIQ = { [unowned self] in self.packets.append($0) }
        c.onError = { [unowned self] in self.errors.append($0) }
    }

    /// The 5-byte commands sent so far, decoded.
    var cmds: [(cmd: UInt8, param: UInt32)] {
        sent.filter { $0.count == 5 }.map { d in
            let b = [UInt8](d)
            return (b[0], UInt32(b[1]) << 24 | UInt32(b[2]) << 16 | UInt32(b[3]) << 8 | UInt32(b[4]))
        }
    }
    func last(_ cmd: UInt8) -> UInt32? { cmds.last { $0.cmd == cmd }?.param }

    static func header(tuner: UInt32, gains: UInt32) -> Data {
        var d = Data("RTL0".utf8)
        for v in [tuner, gains] {
            var be = v.bigEndian
            Swift.withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
        }
        return d
    }
    /// R828D, 29 gain steps — the Blog V4.
    func handshake() { c.feed(Rig.header(tuner: 6, gains: 29)) }

    /// All emitted IQ as int16 values, I and Q interleaved.
    var samples: [Int16] {
        packets.flatMap { p in
            p.body.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        }
    }
}

/// Stands in for the USB link only so the client knows commands report done;
/// the tests call `commandDone` themselves.
private final class NullLink: RtlByteLink {
    func start(queue: DispatchQueue, onBytes: @escaping (Data) -> Void) -> Error? { nil }
    func command(_ d: Data, done: @escaping (UInt8) -> Void) {}
    func close() {}
}

func runRtlTcpTests() {
    print("\nrtl_tcp — sample-rate windows and planning")

    check("accepts only the two windows librtlsdr supports",
          !RtlTcpClient.isValidRate(225_000) && RtlTcpClient.isValidRate(250_000)
            && RtlTcpClient.isValidRate(300_000) && !RtlTcpClient.isValidRate(600_000)
            && !RtlTcpClient.isValidRate(900_000) && RtlTcpClient.isValidRate(1_200_000)
            && RtlTcpClient.isValidRate(2_400_000) && !RtlTcpClient.isValidRate(3_300_000))

    let p300 = RtlTcpClient.planRate(300_000)
    // Not natively: at 300 kS/s rtl_tcp's 256 KB buffers came as one 0.44 s
    // lurch every 0.44 s (2026-09-24). The device runs in the upper window.
    check("meets 300 kS/s from 1.2 MS/s, not natively",
          p300.deviceRate == 1_200_000 && p300.decimation == 4)

    var everyStage = true
    var plans = [Int: (deviceRate: UInt32, decimation: Int)]()
    for stage in 0...7 {
        let target = (Double(RtlTcpClient.maxSampleRate) / pow(2, Double(stage))).rounded()
        let p = RtlTcpClient.planRate(target)
        plans[stage] = p
        let exact = Double(p.deviceRate) / Double(p.decimation) == target
        let pow2 = p.decimation > 0 && (p.decimation & (p.decimation - 1)) == 0
        if !(RtlTcpClient.isValidRate(Double(p.deviceRate)) && exact && pow2) { everyStage = false }
    }
    check("covers every decimation stage the client advertises", everyStage)
    check("rates in the gap between the windows are reached from above",
          plans[2]! == (1_200_000, 2) && plans[4]! == (1_200_000, 8),
          "stage 2 \(plans[2]!) stage 4 \(plans[4]!)")
    check("takes the lowest rate in the upper window",
          RtlTcpClient.planRate(150_000).deviceRate == 1_200_000)
    check("never runs the device below the upper window",
          plans.values.allSatisfy { Double($0.deviceRate) >= RtlTcpClient.minDeviceRate })
    let big = RtlTcpClient.planRate(4_000_000)
    check("clamps above the device maximum", big.deviceRate == 3_200_000 && big.decimation == 1)

    print("\nrtl_tcp — handshake")

    do {
        let r = Rig()
        r.handshake()
        let i = r.infos.first
        check("synthesises a DeviceInfo", i != nil)
        if let i {
            check("whose profile key matches the SpyServer one",
                  RadioConfig.deviceKey(type: i.deviceType, serial: i.deviceSerial) == "3:00000000")
            check("with 29 gain steps as index 0-28", i.maxGainIndex == 28)
            check("and no decimation floor, at 2.4 MS/s",
                  i.minIQDecimation == 0 && i.maxSampleRate == RtlTcpClient.maxSampleRate)
        }
        check("names tuner 6 R828D", RtlTcpClient.tunerNames[6] == "R828D")
    }
    do {
        // The IQ menu's chip rate: reported as the maximum, and streamed at.
        let r = Rig()
        r.c.baseRate = 2_048_000
        r.handshake()
        check("reports a chosen chip rate as the maximum",
              r.infos.first?.maxSampleRate == 2_048_000)
        r.c.setSetting(.iqDecimation, 0)
        r.c.setSetting(.streamingEnabled, 1)
        check("and asks the chip for it at stage 0",
              r.last(RtlTcpClient.cmdSetSampleRate) == 2_048_000,
              "\(String(describing: r.last(RtlTcpClient.cmdSetSampleRate)))")
        let s = Rig()
        s.c.baseRate = 3_200_000
        s.handshake()
        s.c.setSetting(.iqDecimation, 2)
        s.c.setSetting(.streamingEnabled, 1)
        check("halves from it, running the chip in its upper window (800 kHz from 1.6 MHz)",
              s.last(RtlTcpClient.cmdSetSampleRate) == 1_600_000)
        let t = Rig()
        t.c.baseRate = 1_000_000
        t.handshake()
        check("a rate the chip does not take is refused for 2.4 MHz",
              t.infos.first?.maxSampleRate == 2_400_000)
        check("emits a sync that grants control — rtl_tcp has no exclusive owner",
              r.syncs.first?.canControl == true)
    }
    do {
        let r = Rig()
        r.c.feed(Data("HTTP".utf8) + Data(count: 8))
        check("reports an error rather than decoding garbage when the magic is wrong",
              r.errors.count == 1 && r.infos.isEmpty
                && (r.errors.first?.localizedDescription.contains("not an rtl_tcp server") ?? false),
              "\(r.errors)")
    }
    do {
        // The header can arrive in pieces like anything else on TCP.
        let r = Rig()
        let h = Rig.header(tuner: 6, gains: 29)
        r.c.feed(h.prefix(5))
        check("waits for the whole 12-byte header", r.infos.isEmpty)
        r.c.feed(h.dropFirst(5))
        check("and then takes it", r.infos.count == 1)
    }

    print("\nrtl_tcp — settings translation")

    do {
        // This is the whole reason the V4 moved off SpyServer: librtlsdr
        // ignores a gain unless gain mode is manual first, and rtl_tcp's own
        // `-g 0` startup flag means *automatic*.
        let r = Rig()
        r.handshake()
        r.sent = []
        r.c.setSetting(.gain, 12)
        let cmds = r.cmds
        let modeAt = cmds.firstIndex { $0.cmd == RtlTcpClient.cmdSetGainMode }
        let gainAt = cmds.firstIndex { $0.cmd == RtlTcpClient.cmdSetTunerGainIndex }
        check("leaves the tuner AGC before setting a gain index",
              modeAt != nil && gainAt != nil && gainAt! > modeAt!
                && cmds[modeAt!].param == 1
                && r.last(RtlTcpClient.cmdSetAgcMode) == 0
                && r.last(RtlTcpClient.cmdSetTunerGainIndex) == 12,
              "\(cmds)")
    }
    do {
        let r = Rig()
        r.handshake()
        r.c.setSetting(.gain, 99)
        check("clamps a gain index to what the device reported",
              r.last(RtlTcpClient.cmdSetTunerGainIndex) == 28)
    }
    do {
        let r = Rig()
        r.handshake()
        r.c.setSetting(.iqDecimation, 3)       // 2.4 MS/s >> 3 = 300 kS/s
        r.c.setSetting(.iqFrequency, 810_000)
        r.c.setSetting(.streamingEnabled, 1)
        check("turns a decimation stage into a device sample rate on stream start",
              r.last(RtlTcpClient.cmdSetSampleRate) == 1_200_000
                && r.last(RtlTcpClient.cmdSetFreq) == 810_000)
    }
    do {
        let r = Rig()
        r.handshake()
        r.c.setSetting(.iqFrequency, 954_000)
        r.c.setSetting(.gain, 7)
        r.sent = []
        r.c.setSetting(.streamingEnabled, 1)
        check("re-asserts frequency and gain on stream start, for reconnects",
              r.last(RtlTcpClient.cmdSetFreq) == 954_000
                && r.last(RtlTcpClient.cmdSetTunerGainIndex) == 7)
    }
    do {
        let r = Rig()
        r.handshake()
        r.c.setFrequency(594_000)
        check("a retune is reported back as the sync's centre",
              r.syncs.last?.iqCenterFreq == 594_000)
    }

    print("\nrtl_tcp — IQ conversion")

    func stream(_ stage: UInt32, _ digitalDb: UInt32, _ body: [UInt8]) -> Rig {
        let r = Rig()
        r.handshake()
        r.c.setSetting(.iqDecimation, stage)
        r.c.setSetting(.iqDigitalGain, digitalDb)
        r.c.setSetting(.streamingEnabled, 1)
        r.c.feed(Data(body))
        return r
    }

    do {
        let r = stream(1,0, [255, 0, 128, 127])
        let v = r.samples
        check("maps 8-bit unsigned to int16, centred and scaled",
              r.packets.count == 1 && r.packets[0].format == .int16
                && v == [Int16((127.5 * 256).rounded()), Int16((-127.5 * 256).rounded()), 128, -128],
              "\(v)")
    }
    do {
        let plain = Double(stream(1,0, [140, 128]).samples[0])
        let lifted = Double(stream(1,9, [140, 128]).samples[0])
        check("applies the same decimation digital gain SpyServer would have",
              abs(lifted / plain - pow(10, 9.0 / 20)) < 0.01, "\(lifted / plain)")
    }
    do {
        let v = stream(1,20, [255, 0]).samples
        check("clamps rather than wrapping when the digital gain overdrives int16",
              v == [32767, -32768], "\(v)")
    }
    do {
        // A TCP read can end between the I and the Q byte. Losing that byte
        // would swap I and Q for the rest of the stream.
        let r = Rig()
        r.handshake()
        r.c.setSetting(.iqDecimation, 1)      // 1.2 MS/s, native: no filter
        r.c.setSetting(.iqDigitalGain, 0)
        r.c.setSetting(.streamingEnabled, 1)
        r.c.feed(Data([255]))
        r.c.feed(Data([0, 128, 128]))
        let v = r.samples
        check("carries a split IQ pair across chunk boundaries",
              v.count == 4 && v[0] == Int16((127.5 * 256).rounded())
                && v[1] == Int16((-127.5 * 256).rounded()),
              "\(v)")
    }
    do {
        let r = Rig()
        r.handshake()
        r.c.feed(Data([255, 0, 128, 128]))
        check("emits nothing while streaming is off", r.packets.isEmpty)
    }
    do {
        // Stage 4 is 150 kS/s, reached from 300 kS/s by halving once, so half
        // as many pairs come out as go in.
        let body = [UInt8](repeating: 128, count: 4096)
        let r = stream(4, 0, body)
        let pairsOut = r.samples.count / 2
        check("decimates by the planned factor", pairsOut == body.count / 2 / 8, "\(pairsOut)")
    }
    do {
        // Bytes that arrive together with the header are IQ, not lost.
        let r = Rig()
        r.c.setSetting(.iqDecimation, 1)      // 1.2 MS/s, native: no filter
        r.c.setSetting(.streamingEnabled, 1)
        r.c.feed(Rig.header(tuner: 6, gains: 29) + Data([255, 0]))
        check("keeps IQ that arrives in the same read as the header", r.samples.count == 2)
    }

    print("\nrtl_tcp — rate-change settling")

    do {
        let r = Rig(settle: 10)
        r.handshake()
        r.c.setSetting(.iqDecimation, 1)      // 1.2 MS/s, native: no filter
        r.c.setSetting(.streamingEnabled, 1)
        r.c.feed(Data([255, 0, 128, 128]))
        check("drops the samples still in flight at the previous rate", r.packets.isEmpty)
    }
    do {
        let r = Rig(settle: 0)
        r.handshake()
        r.c.setSetting(.iqDecimation, 1)      // 1.2 MS/s, native: no filter
        r.c.setSetting(.streamingEnabled, 1)
        r.c.stopStreaming()
        r.sent = []
        r.c.setSetting(.streamingEnabled, 1)
        check("does not resend the rate when it has not changed",
              r.last(RtlTcpClient.cmdSetSampleRate) == nil)
        r.c.feed(Data([255, 0, 128, 128]))
        check("and streams straight away on restart", r.packets.count == 1)
    }

    print("\nrtl_tcp — over a link that says when a command is done")
    do {
        let r = Rig(link: true)
        r.handshake()
        r.c.setSetting(.iqDecimation, 1)      // 1.2 MS/s, native: one pair in, one out
        r.c.setSetting(.streamingEnabled, 1)
        r.c.commandDone(RtlTcpClient.cmdSetSampleRate)
        r.c.commandDone(RtlTcpClient.cmdSetFreq)
        let settle = RtlTcpClient.linkSettleBytes
        r.c.feed(Data(repeating: 200, count: settle))
        r.packets = []
        r.c.feed(Data(repeating: 200, count: 400))
        check("streams real samples once the start-up commands are done",
              r.samples.count == 400 && r.samples.allSatisfy { $0 != 0 })

        r.packets = []
        r.c.setFrequency(81_300_000)
        r.c.feed(Data(repeating: 200, count: 4000))
        check("while the tuner is still moving the stream keeps its length, as silence",
              r.samples.count == 4000 && r.samples.allSatisfy { $0 == 0 }
                && !r.packets.contains { $0.landed })
        r.packets = []
        r.c.commandDone(RtlTcpClient.cmdSetFreq)
        r.c.feed(Data(repeating: 200, count: settle + 400))
        let s = r.samples
        check("and one more driver transfer after it lands is silence too",
              s.count == settle + 400 && s.prefix(settle).allSatisfy { $0 == 0 }
                && s.suffix(400).allSatisfy { $0 != 0 }, "\(s.count)")
        check("the packet where the new station starts says so, once",
              r.packets.filter { $0.landed }.count == 1)

        r.packets = []
        r.c.setFrequency(80_000_000)
        r.c.setFrequency(82_500_000)
        r.c.commandDone(RtlTcpClient.cmdSetFreq)
        r.c.feed(Data(repeating: 200, count: settle + 400))
        check("two retunes in a row wait for the second",
              r.samples.allSatisfy { $0 == 0 } && !r.packets.contains { $0.landed })

        r.packets = []
        r.c.commandDone(RtlTcpClient.cmdSetFreq)
        r.c.setSetting(.iqDecimation, 3)      // another rate
        r.c.setSetting(.streamingEnabled, 1)
        r.c.feed(Data(repeating: 200, count: 4000))
        check("a rate change drops samples until the device has changed rate",
              r.packets.isEmpty)
        r.c.commandDone(RtlTcpClient.cmdSetSampleRate)
        r.c.feed(Data(repeating: 200, count: settle))
        check("and for one transfer after", r.packets.isEmpty)
    }

    print("\nrtl_tcp — pacing the lurches")

    // What the server actually does at 300 kS/s: 256 KB every 0.437 s, which is
    // 131072 pairs, halved to 65536 at 150 kS/s. Driven with a clock of our own.
    do {
        let rate = 150_000.0, lurch = 65536, period = Double(lurch) / rate
        let p = IQPacer()
        p.rate = rate
        let block = [Int16](repeating: 1, count: lurch * 2)
        var t = 0.0, nextLurch = 0.0, releasedAfterStart = 0, ticks = 0, emptyTicks = 0
        var startedAt: Double?
        p.push(block, now: 0); nextLurch = period
        // Seed the observed gap the way a live stream does before release.
        while t < 20 {
            t += 0.010
            if t >= nextLurch { p.push(block, now: nextLurch); nextLurch += period }
            let got = p.take(now: t).count / 2
            if startedAt == nil, got > 0 { startedAt = t }
            if startedAt != nil {
                ticks += 1
                releasedAfterStart += got
                if got == 0 { emptyTicks += 1 }
            }
        }
        let expected = rate * (t - (startedAt ?? t))
        check("releases at the rate the samples represent",
              abs(Double(releasedAfterStart) - expected) / expected < 0.02,
              "released \(releasedAfterStart) expected \(Int(expected))")
        check("a steady stream: no empty ticks once released, no underruns",
              emptyTicks == 0 && p.underruns == 0,
              "empty \(emptyTicks)/\(ticks) underruns \(p.underruns)")
        check("learns the delivery gap and prefills a little more than it",
              abs(p.maxGap - period) < 0.001 && p.prefill > period && p.prefill < period * 1.3,
              "gap \(p.maxGap) prefill \(p.prefill)")
        check("latency stays bounded", Double(p.held) / rate <= p.prefill + 1.0,
              "held \(Double(p.held) / rate) s")
    }
    do {
        // One long stall early on must not hold the prefill up for good: it is
        // paid again on every retune.
        let p = IQPacer()
        p.rate = 1000
        var t = 0.0
        p.push([0, 0], now: t); t += 3; p.push([0, 0], now: t)      // a 3 s stall
        let afterStall = p.prefill
        for _ in 0..<20 { t += 0.11; p.push([0, 0], now: t) }       // then 1.2 MS/s lurches
        check("forgets an old stall once recent deliveries are regular",
              afterStall == 0.5 && abs(p.prefill - 0.1375) < 0.001,
              "after stall \(afterStall) now \(p.prefill)")
    }
    do {
        // A device clock faster than ours, or a stall followed by a flood:
        // the store is cut back rather than let latency creep.
        let p = IQPacer()
        p.rate = 1000
        p.push([Int16](repeating: 0, count: 200), now: 0)
        p.push([Int16](repeating: 0, count: 200), now: 0.1)
        p.push([Int16](repeating: 0, count: 5000 * 2), now: 0.2)
        check("cuts a runaway store back to the prefill",
              p.trims == 1 && abs(Double(p.held) / 1000 - p.prefill) < 0.01,
              "held \(p.held) prefill \(p.prefill)")
    }
    do {
        let p = IQPacer()
        p.rate = 1000
        p.push([Int16](repeating: 7, count: 2000), now: 0)
        p.clear()
        check("clear drops what is held (a retune makes it the wrong station)", p.held == 0)
        check("and nothing is released until a new prefill is held",
              p.take(now: 1).isEmpty && p.take(now: 2).isEmpty)
    }
    do {
        // A retune: the held IQ is the old station, but the stream must not
        // lose its length. Dropping it cost the audio sink 60 ms per retune and
        // ten quick +1 taps ran it dry (2026-10-25).
        let p = IQPacer()
        p.rate = 1000
        var t = 0.0, released = 0
        for _ in 0..<50 {                       // 10 ms deliveries, released every 10 ms
            p.push([Int16](repeating: 7, count: 20), now: t)
            released += p.take(now: t).count / 2
            t += 0.010
        }
        let heldBefore = p.held
        p.silenceHeld()
        check("a retune keeps the held count", p.held == heldBefore && heldBefore > 0)
        var firstAfter = [Int16]()
        var gapTicks = 0
        for _ in 0..<50 {
            p.push([Int16](repeating: 7, count: 20), now: t)
            let got = p.take(now: t)
            if got.isEmpty { gapTicks += 1 }
            if firstAfter.isEmpty { firstAfter = got }
            released += got.count / 2
            t += 0.010
        }
        check("releases the old station as silence", !firstAfter.isEmpty && firstAfter.allSatisfy { $0 == 0 })
        check("with no gap and no underrun across the retune",
              gapTicks == 0 && p.underruns == 0, "empty ticks \(gapTicks) underruns \(p.underruns)")
    }

    print("\nrtl_tcp — source selection")
    check("default port is 8890, the V4's, not rtl_tcp's own 1234",
          RtlTcpClient.defaultPort == 8890)

    // Each source keeps its own address, the way SDR++ keeps one per source.
    var c = RadioConfig()
    c.setAddress(host: "192.0.2.43", port: 8888)
    c.selectSource("rtltcp")
    check("a source never used keeps the host and takes rtl_tcp's port",
          c.source == "rtltcp" && c.host == "192.0.2.43" && c.port == 8890,
          "\(c.host):\(c.port)")
    c.selectSource("spyserver")
    check("going back brings SpyServer's own address back",
          c.host == "192.0.2.43" && c.port == 8888, "\(c.host):\(c.port)")
    c.setAddress(port: 5555)
    c.selectSource("rtltcp")
    c.selectSource("spyserver")
    check("an address typed while on a source is that source's",
          c.port == 5555 && c.sourceAddrs["rtltcp"]?.port == 8890)
    c.selectSource("usb")
    check("usb has no address and leaves the network one in place",
          c.source == "usb" && c.port == 5555)
    c.selectSource("rtltcp")
    check("and coming back from usb restores that source's",
          c.port == 8890)
    // The runner itself is a plain binary, not the app: it writes the settings,
    // the gain memory and the sync state only where an environment variable
    // names a file (`Plat.writesUserFiles`; run-tests.sh names them all).
    check("the test runner is not the app and may not write the app's own files",
          !Plat.writesUserFiles)
    let enc = try? JSONEncoder().encode(c)
    let dec = enc.flatMap { try? JSONDecoder().decode(RadioConfig.self, from: $0) }
    check("the addresses survive a save and load",
          dec?.sourceAddrs == c.sourceAddrs && dec?.source == "rtltcp")
    check("a config from before this reads with no addresses filed",
          (try? JSONDecoder().decode(RadioConfig.self,
                                     from: Data(#"{"host":"h","port":8888}"#.utf8)))?.sourceAddrs == [:])

    print("\nrecent links")
    let saved = UserDefaults.standard.data(forKey: RadioConfig.recentLinksKey)
    UserDefaults.standard.removeObject(forKey: RadioConfig.recentLinksKey)
    let hf = RadioConfig.RecentLink(source: "spyserver", host: "h", port: 8888, device: "Airspy HF+")
    let v4 = RadioConfig.RecentLink(source: "rtltcp", host: "127.0.0.1", port: 1234, device: "RTL-SDR")
    RadioConfig.rememberLink(hf)
    RadioConfig.rememberLink(v4)
    check("newest first", RadioConfig.recentLinks() == [v4, hf])
    RadioConfig.rememberLink(hf)
    check("the same link moves to the top, not in twice", RadioConfig.recentLinks() == [hf, v4])
    for p in 1...10 {
        RadioConfig.rememberLink(.init(source: "rtltcp", host: "x", port: p, device: ""))
    }
    check("at most \(RadioConfig.recentLinksMax) kept",
          RadioConfig.recentLinks().count == RadioConfig.recentLinksMax
          && RadioConfig.recentLinks().first?.port == 10)
    var u = RadioConfig()
    u.setAddress(host: "h", port: 8888)
    u.useLink(v4)
    check("a picked link sets source, host and port, and files them as that source's",
          u.source == "rtltcp" && u.host == "127.0.0.1" && u.port == 1234
          && u.sourceAddrs["rtltcp"]?.port == 1234 && u.sourceAddrs["spyserver"]?.port == 8888)
    if let saved { UserDefaults.standard.set(saved, forKey: RadioConfig.recentLinksKey) }
    else { UserDefaults.standard.removeObject(forKey: RadioConfig.recentLinksKey) }
}
