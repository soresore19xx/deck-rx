#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Spectrum + waterfall, drawn from the plugin's live FFT frames.
///
/// Palette follows the design the receiver's LCDs already use: near-black
/// surfaces, a blue trace, a green centre marker for the tuned frequency.
final class SpectrumView: XView {
    /// dBFS window. Matches the FFT dial's default floor/ceiling so the same
    /// signal looks the same on the deck and on screen.
    /// The waterfall shares this window with the trace, as SDR++ does
    /// (main_window.cpp sets fftMin/Max and waterfallMin/Max to the same values):
    /// MIN / MAX set both, and moving either recolours the whole history from the
    /// stored dB rows (SDR++ WaterFall::updateWaterfallFb). Until 2026-10-05 the
    /// waterfall tracked its own window from the noise floor and ignored MIN/MAX;
    /// changed at the user's request to match SDR++.
    var dbFloor: Float = -160 { didSet { if dbFloor != oldValue { repaintWaterfall(); redraw() } } }
    var dbCeil: Float = -1 { didSet { if dbCeil != oldValue { repaintWaterfall(); redraw() } } }

    /// Waterfall history depth, asked for in seconds. Frames per row is the
    /// mechanism, but it is the wrong thing to set: it makes the time on screen
    /// depend on the frame rate, so changing RATE silently changes how far back
    /// the waterfall reaches. Holding seconds and deriving the divider keeps the
    /// history put when the rate moves.
    ///
    /// At 60 fps a full-height waterfall is about 6 seconds with one row per
    /// frame — the whole picture gone before a slow fade has finished. Hence a
    /// default well above the floor.
    var wfTargetSeconds: Double = 45 { didSet { wfSkipCount = 0 } }
    /// Frames merged into the next row, derived from the target and the
    /// measured rate. At least 1.
    private var wfFrameSkip: Int {
        guard frameInterval > 0, fallHeight > 0 else { return 1 }
        let rows = wfTargetSeconds / (frameInterval * Double(fallHeight))
        return max(1, min(400, Int(rows.rounded())))
    }
    private var wfSkipCount = 0
    /// Frames are merged, not dropped, while waiting for the next row: the peak
    /// of each bin over the interval. Dropping is simpler and loses exactly what
    /// a waterfall is watched for — a burst shorter than the interval would
    /// leave no mark at all.
    private var wfAccum: [Float] = []
    /// Measured seconds between frames, so the depth can be reported in time
    /// rather than in frames the user never sees.
    private var frameInterval: Double = 0

    /// Seconds of history currently on screen. 0 until frames have been timed.
    var wfSpanSeconds: Double {
        guard frameInterval > 0, fallHeight > 0 else { return 0 }
        return frameInterval * Double(wfFrameSkip) * Double(fallHeight)
    }

    /// Fraction of the height given to the spectrum; the rest is waterfall.
    ///
    /// Dragged, not fixed: how much trace against how much history is the one
    /// split that changes with what is being listened to — a crowded broadcast
    /// band wants the trace, a slow chase across a quiet band wants the history.
    /// The scale rail between the two is the grab handle.
    var spectrumFraction: CGFloat = 0.45 {
        didSet {
            // Clamped here rather than at each caller: a restored config and a
            // drag both arrive through this one door. Assigning inside didSet
            // does not re-enter it.
            spectrumFraction = min(0.85, max(0.15, spectrumFraction))
            // ensureFall re-allocates on a size change, so the history is
            // dropped rather than stretched over times it did not happen.
            redraw()
            invalidateCursors()
        }
    }
    /// Called when a drag settles, so the split can be persisted. Not on every
    /// dragged pixel: that would be a file write per mouse event.
    var onSplitChanged: ((CGFloat) -> Void)?

    /// Peak hold, the way SDR++'s "FFT Hold" works: keep the highest value each
    /// bin has reached and decay it slowly, so a brief signal stays visible
    /// long enough to read.
    var holdEnabled = false { didSet { hold = []; colHold = []; redraw() } }
    private var hold: [Float] = []
    private let holdDecayDbPerFrame: Float = 0.35

    /// Demodulated bandwidth in Hz, drawn as the passband over the trace. 0
    /// hides it — better than inventing a width the receiver never reported.
    var bandwidthHz: Double = 0
    /// Presets that fall inside the visible span, labelled on the trace the way
    /// SDR++ labels bookmarks.
    var markers: [(freq: Double, name: String)] = []

    /// Display zoom. 1 shows the receiver's whole IQ span; higher values show a
    /// centred slice of it. Zooming is done here rather than on the receiver
    /// because every frame already carries all the bins — asking for a narrower
    /// FFT would cost resolution, which is the opposite of what zooming is for.
    var zoom: Double = 1 { didSet { hold = []; panBins = 0; repaintWaterfall(); redraw() } }

    /// How far the window is panned from the receiver's centre, in bins.
    ///
    /// Panning lives here for the same reason zooming does: the frame already
    /// carries every bin, so sliding the window across them costs nothing.
    /// Asking the receiver to move its centre instead — `setDeviceCenter`, what
    /// the iPad's drag does — is a retune, and a retune per notch of the wheel
    /// would mute the audio and blank the band all the way across.
    ///
    /// The consequence is that at zoom 1 there is nothing to pan: the whole span
    /// is already on screen. Zooming re-centres, which is why the setter above
    /// clears this.
    /// A pan within the IQ span re-samples the stored history at the new view,
    /// as SDR++ does when its view offset changes. A retune does not (the rows
    /// stay where they are).
    private var panBins = 0 { didSet { if panBins != oldValue { repaintWaterfall() } } }

    /// Fractional notches not yet spent. A precise device sends many small
    /// deltas and a wheel sends whole lines; carrying the remainder makes one
    /// physical notch move one step on either.
    private var panAccum: Double = 0

    /// The bin window currently on screen, and the frequencies it spans.
    private func visible(_ count: Int) -> (start: Int, end: Int, lo: Double, span: Double) {
        let z = max(1, min(64, zoom))
        let width = max(16, Int(Double(count) / z))
        let centred = max(0, (count - width) / 2)
        // Clamped here as well as where the wheel moves it: `count` can change
        // between frames, and a window that fell off the end would draw nothing.
        let start = max(0, min(max(0, count - width), centred + panBins))
        let end = min(count, start + width)
        let span = Double(iqRate) * Double(end - start) / Double(max(1, count))
        // The window's own centre, which is the receiver's only while unpanned.
        let mid = Double(centerFreq) + Double(iqRate)
                * (Double(start + end) / 2 - Double(count) / 2) / Double(max(1, count))
        return (start, end, mid - span / 2, span)
    }

    /// Left gutter for the dB scale, and the strip under the trace that carries
    /// the frequency scale. Both the trace and the waterfall start after the
    /// gutter so the two line up column for column.
    private let gutter: CGFloat = S(62)
    /// The scales' type. Not under 9: smaller than that it cannot be read.
    private static var axisSize: CGFloat { max(9, S(13)) }

    /// The window the last draw put on screen, so a touch can be turned back
    /// into a frequency. Recorded rather than recomputed: the mapping depends
    /// on whether a frame has arrived, and a second derivation of it would be
    /// a second thing to keep in step with the drawing.
    private(set) var visibleLoHz: Double = 0
    private(set) var visibleSpanHz: Double = 0

    /// The window the user is looking at, when that is not the receiver's own.
    /// 0 means "wherever the receiver is", which is the resting state.
    ///
    /// A dragged spectrum moves at the speed of the finger; the receiver
    /// follows a few times a second, because each step of it is a retune. Both
    /// are true at once during a drag, so the view is held in absolute
    /// frequency rather than as an offset in points: the data is translated by
    /// whatever is left between the two, and that difference closes on its own
    /// as the receiver arrives. Cleared in `accept` once it has.
    var viewCenterHz: Double = 0 { didSet { if viewCenterHz != oldValue { redraw() } } }

    /// Whether an override on the window is finished, given the frame that has
    /// just arrived and the centre the one before it carried.
    ///
    /// It is done when the receiver arrives where the view is waiting —
    /// compared against the frame rather than against what was asked for, so a
    /// centre the device clamped still resolves. It is equally done when the
    /// receiver lands somewhere else instead, which is what choosing a preset
    /// while a pan is still settling does: the centre the view is holding is
    /// then one nothing will ever report again, and without this the window
    /// stays parked on a piece of band nothing is receiving.
    static func overrideDone(target: Double, previous: UInt32, frame: UInt32) -> Bool {
        if UInt32(max(0, target.rounded())) == frame { return true }
        return previous != 0 && frame != previous
    }

    /// The width a frequency span is drawn across. The gutter down the left
    /// carries the dB scale and belongs to no frequency, so a caller turning a
    /// drag into hertz needs this rather than the view's own width.
    var plotWidth: CGFloat { max(0, bounds.width - gutter) }

    /// The frequency under a point, or nil outside the trace. The gutter on the
    /// left carries the dB scale and belongs to no frequency.
    func frequency(atX x: CGFloat) -> Double? {
        let plotW = bounds.width - gutter
        guard plotW > 0, visibleSpanHz > 0, x >= gutter else { return nil }
        let f = Double(min(max(0, (x - gutter) / plotW), 1))
        // Zoomed out near the bottom of the band, the IQ window reaches below
        // 0 Hz; there is nothing there to aim at or tune to.
        let hz = visibleLoHz + visibleSpanHz * f
        return hz > 0 ? hz : nil
    }

    /// Where a touch says the receiver would go, drawn while the finger is
    /// still down. A tap is over before anything could be drawn for it, so
    /// without a mark taken from the touch itself the only feedback is the jump
    /// at the end, and the tap cannot be aimed.
    var aimHz: Double? { didSet { if aimHz != oldValue { redraw() } } }

    /// Where the pointer says to tune. SDR++'s mapping: press anywhere on the
    /// band and the receiver goes there, and it keeps following while the
    /// button is held. The iPad has tuned by tap since it shipped and the
    /// mapping it uses (`frequency(atX:)`) was already here — the Mac simply
    /// had nothing wired to it, so the window could show a station it could
    /// not be asked to tune. nil leaves the pointer alone.
    var onTune: ((Double) -> Void)?

    /// Asked for when the wheel reaches the end of the IQ window and is still
    /// turning: the receiver's own centre has to move for the band to carry on.
    /// Given an absolute centre in hertz. Unlike panning inside the window this
    /// is a retune — the audio mutes for a moment and the demodulators reset —
    /// so it only happens at the edge, never while there are bins left to slide
    /// across.
    var onPanBeyond: ((Double) -> Void)?

    /// Centre tuning, mirrored here so the wheel knows which of two things it
    /// is doing. Locked, the marker belongs in the middle and scrolling is a
    /// retune that takes it along; unlocked, scrolling slides the window over
    /// a receiver that stays where it is. Panning the window while the marker
    /// is supposed to be pinned to the middle is the contradiction that lost a
    /// station on 2026-09-11: the centre walked off and the tuning stayed.
    var centerLocked = false { didSet { if centerLocked { clearPan() } } }

    /// Put the window back on the receiver's own centre.
    func clearPan() {
        guard panBins != 0 || panAccum != 0 else { return }
        panBins = 0; panAccum = 0
        redraw()
    }
#if !canImport(UIKit)
    private var tuningByPointer = false
    private var lastPointerTune = Date.distantPast
    /// Where the button went down, and whether the pointer has since travelled
    /// far enough to mean it.
    private var pointerDownAt: CGPoint = .zero
    private var pointerDragging = false
    /// A press is never perfectly still, and every hertz of that tremor used to
    /// become a retune — the frequency slid out from under the click. Nothing
    /// follows the pointer until it has left this radius; inside it, the tune
    /// issued on the press is the whole gesture.
    private static let dragSlop: CGFloat = 5
#endif
    private let axisStrip: CGFloat = S(24)

    /// Where the receiver is and how wide its IQ window is, from the status
    /// feed rather than from a frame. Before the first frame arrives these are
    /// all the display has, and they are enough to place the presets: the
    /// panel would otherwise sit blank next to a header that already says
    /// 810 kHz and IQ 456k.
    var idleCenterHz: Double = 0 { didSet { if bins.isEmpty { redraw() } } }

    /// Where the receiver is listening, when that is not the middle of the
    /// window. A frame carries the *device's* centre; the demodulator can sit
    /// at an offset from it, and the marker and the passband belong on the
    /// demodulator. 0 means "the centre", which is what a front-end onto the
    /// plugin reports and what a receiver tuned by moving the device does.
    var vfoHz: Double = 0 { didSet { if vfoHz != oldValue { redraw() } } }
    var idleSpanHz: Double = 0 { didSet { if bins.isEmpty { redraw() } } }

    private var bins: [Float] = []
    private var iqRate: UInt32 = 0
    private var centerFreq: UInt32 = 0
    private var lastFrameAt: Date?

    // Waterfall as a rolling RGBA buffer: one pixel row per frame, newest on
    // top. Redrawing from a bitmap keeps the cost flat no matter how much
    // history is on screen.
    private var fallWidth = 0
    private var fallHeight = 0
    private var fallPixels: [UInt8] = []

    // The drawing works top-down. UIKit's coordinates already do; AppKit's
    // start at the bottom, so only the Mac needs telling.
    #if !canImport(UIKit)
    override var isFlipped: Bool { true }
    #endif

    override init(frame frameRect: CGRect) {
        super.init(frame: frameRect)
        configureCustomDrawing()
        setBacking(XColor(red: 0.047, green: 0.051, blue: 0.059, alpha: 1))
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: the trace, in SDR++'s order
    //
    // SDR++ reduces the raw FFT to one value per pixel column first (the peak
    // of the bins under it), paints the waterfall row from that, and only then
    // smooths — the trace is the running average of those column peaks
    // (WaterFall::pushFFT: doZoom, then smoothingBuf). The trace and the
    // waterfall therefore agree about where the noise is.
    //
    // This view used to draw the trace from bins already smoothed one by one
    // in the transform and take the column peak afterwards. The peak of N
    // averaged bins sits well under the average of the peak of N raw ones — 8 dB
    // measured at 65536 bins across the window — so MIN set just under the
    // trace left the waterfall's noise that far above black, a blue ground with
    // every station pushed the same distance toward red (user, 2026-11-15).
    //
    // Used when the frame carries the raw bins and the coefficient; the
    // plugin's feed has neither and keeps the old path.
    private var colTrace: [Float] = []
    private var colHold: [Float] = []
    private var colKey = ColKey()
    private var colRaw: [Float] = []
    /// The plot's width in columns at the last draw; the smoothing is stepped
    /// once per frame, in `accept`, which has no geometry of its own.
    private var plotCols = 0
    private struct ColKey: Equatable {
        var start = 0, end = 0, count = 0
        var centre: UInt32 = 0, rate: UInt32 = 0
    }
    private func key(_ n: Int, _ count: Int) -> ColKey {
        let win = visible(n)
        return ColKey(start: win.start, end: win.end, count: count, centre: centerFreq, rate: iqRate)
    }
    /// One frame into the column trace. A change of window (zoom, pan, width,
    /// retune) starts it again from the frame in hand, as SDR++ does.
    private func stepColumnTrace(raw: [Float], alpha: Float) {
        colRaw = raw
        guard plotCols > 0 else { colTrace = []; colHold = []; return }
        let k = key(raw.count, plotCols)
        let cols = columns(from: raw, k.start, k.end, plotCols)
        let same = k == colKey && colTrace.count == cols.count
        if same, alpha > 0, alpha < 1 {
            let b = 1 - alpha
            for i in 0..<cols.count { colTrace[i] = colTrace[i] * b + cols[i] * alpha }
        } else {
            colTrace = cols
        }
        if !same { colHold = [] }
        colKey = k
        if holdEnabled {
            if colHold.count != colTrace.count { colHold = colTrace }
            for i in 0..<colTrace.count {
                colHold[i] = max(colTrace[i], colHold[i] - holdDecayDbPerFrame)
            }
        }
    }
    /// The column trace for this window, or nil when there is none to use.
    private func columnTrace(_ n: Int, _ count: Int) -> [Float]? {
        guard !colRaw.isEmpty, colRaw.count == n else { return nil }
        if colTrace.count == count, key(n, count) == colKey { return colTrace }
        // Between a window change and the next frame: the last raw frame as it
        // is, rather than a frame of the old path's lower trace.
        let win = visible(n)
        return columns(from: colRaw, win.start, win.end, count)
    }

    func accept(_ frame: SpectrumFeed.Frame) {
        bins = frame.bins
        if let raw = frame.rawBins, raw.count == bins.count, let a = frame.smoothAlpha {
            // After centerFreq / iqRate below would be tidier, but the key
            // compares them, so a retune resets the trace one frame late at
            // worst — and the row it draws is from the same frame either way.
            stepColumnTrace(raw: raw, alpha: a)
        } else {
            colRaw = []; colTrace = []; colHold = []
        }
        if holdEnabled {
            if hold.count != bins.count { hold = bins }
            for i in 0..<bins.count { hold[i] = max(bins[i], hold[i] - holdDecayDbPerFrame) }
        }
        // A retune does not move the rows already drawn: the history keeps
        // scrolling down where it is, as in every other SDR waterfall. Sliding
        // it to stay frequency-true (1f63d80) left a black staircase on every
        // preset jump (removed 2026-10-05 at the user's request).
        let previousCenter = centerFreq
        iqRate = frame.iqRate
        centerFreq = frame.centerFreq
        if viewCenterHz > 0,
           Self.overrideDone(target: viewCenterHz, previous: previousCenter,
                             frame: frame.centerFreq) {
            viewCenterHz = 0
        }
        let now = Date()
        if let prev = lastFrameAt {
            let dt = now.timeIntervalSince(prev)
            // Ignore a gap that means "the feed stalled", not "this is the rate".
            if dt > 0, dt < 2 { frameInterval = frameInterval == 0 ? dt : frameInterval * 0.9 + dt * 0.1 }
        }
        lastFrameAt = now
        // Waterfall rows come from the unsmoothed frame when there is one (SDR++
        // smooths the trace only); building them from the smoothed bins smeared
        // the waterfall in time (user, 2026-10-06).
        // When several frames go to one row (TIME), the row is the newest frame
        // as it is, the way SDR++ puts one FFT on one line. Taking each bin's
        // maximum over the skipped frames (17aeb17, so a short burst could not
        // fall between rows) painted every modulated station several dB hot and
        // saturated it red against SDR++ (user, 2026-10-06).
        wfAccum = (frame.rawBins?.count == bins.count) ? frame.rawBins! : bins
        wfSkipCount += 1
        if wfSkipCount >= wfFrameSkip {
            wfSkipCount = 0
            pushWaterfallRow()
            wfAccum = []
        }
        redraw()
    }

    /// True while frames are arriving; the view says so rather than showing a
    /// frozen spectrum that looks live.
    private var isLive: Bool {
        guard let t = lastFrameAt else { return false }
        return Date().timeIntervalSince(t) < 1.5
    }


    /// Map a bin window onto `count` output columns, the way the deck's FFT
    /// dial already does it (`src/actions/spyDialFft.ts`).
    ///
    /// The obvious loop — one bin sampled per column — silently discards every
    /// other bin under that column. At zoom 1 that is most of them, and a
    /// carrier narrower than a column vanishes or not depending purely on where
    /// it happens to land. Two regimes instead:
    ///   * a column covers >= 1 bin: take the peak, so nothing narrow is lost
    ///   * a column covers < 1 bin: interpolate, so high zoom draws a curve
    ///     rather than a staircase of repeated bin values
    private func columns(from src: [Float], _ start: Int, _ end: Int, _ count: Int) -> [Float] {
        let n = src.count
        guard n > 0, count > 0 else { return [] }
        let lo = max(0, min(n - 1, start))
        let hi = max(lo + 1, min(n, end))
        let visN = hi - lo
        var out = [Float](repeating: -200, count: count)
        if visN >= count {
            var lastEnd = lo
            for x in 0..<count {
                let s = lastEnd
                let e = min(hi, lo + (x + 1) * visN / count)
                var m = -Float.greatestFiniteMagnitude
                var k = s
                while k < e { if src[k] > m { m = src[k] }; k += 1 }
                out[x] = e > s ? m : src[min(n - 1, s)]
                lastEnd = e
            }
        } else {
            let perCol = Double(visN) / Double(count)
            for x in 0..<count {
                let f = Double(lo) + (Double(x) + 0.5) * perCol
                let i0 = max(lo, min(hi - 1, Int(f)))
                let i1 = min(hi - 1, i0 + 1)
                let t = Float(f - Double(i0))
                out[x] = src[i0] + (src[i1] - src[i0]) * t
            }
        }
        return out
    }

    private func norm(_ db: Float) -> CGFloat {
        CGFloat(max(0, min(1, (db - dbFloor) / (dbCeil - dbFloor))))
    }

    // MARK: waterfall

    private func ensureFall(width: Int, height: Int) {
        guard width > 0, height > 0, width != fallWidth || height != fallHeight else { return }
        fallWidth = width; fallHeight = height
        fallPixels = [UInt8](repeating: 0, count: width * height * 4)
        if fallRaw.count > height { fallRaw.removeLast(fallRaw.count - height) }
        repaintWaterfall()
    }

    /// The measured dB rows behind the bitmap, newest first, one per waterfall
    /// row (SDR++ keeps the same in rawFFTs). Colour is applied when a row is
    /// painted, so a MIN / MAX / zoom / pan change can repaint the whole history.
    private var fallRaw: [[Float]] = []

    private func pushWaterfallRow() {
        guard fallWidth > 0, fallHeight > 0, !bins.isEmpty else { return }
        let src = wfAccum.count == bins.count ? wfAccum : bins
        fallRaw.insert(src, at: 0)
        if fallRaw.count > fallHeight { fallRaw.removeLast(fallRaw.count - fallHeight) }
        // Scroll down by one row, then paint the new row at the top.
        let rowBytes = fallWidth * 4
        if fallHeight > 1 {
            fallPixels.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                memmove(base.advanced(by: rowBytes), base, rowBytes * (fallHeight - 1))
            }
        }
        paintFallRow(0, src)
    }

    /// One row: the visible bins mapped linearly between MIN and MAX onto the
    /// ramp, clamped at both ends (SDR++: clamp(v, min, max) - min) / range).
    /// How far above MAX the waterfall's colour range reaches, as a fraction of
    /// MAX − MIN. 0 is SDR++ exactly; with a narrow window that saturated every
    /// station red, so the colours are shifted toward the dark end by mapping
    /// MAX to 1 / (1 + this) of the ramp (user, 2026-10-06). Trace and dB scale
    /// still use MIN / MAX as they are.
    /// 0.25 at first; 0.10 after comparing with SDR++ at the same FFT size and
    /// rate (user's pick, 2026-10-06).
    static let waterfallHeadroom: Float = 0.10

    private func paintFallRow(_ y: Int, _ src: [Float]) {
        guard y < fallHeight, !src.isEmpty else { return }
        let win = visible(src.count)
        let top = max(dbFloor + 1, dbCeil)
        let lo = dbFloor, hi = top + (top - dbFloor) * Self.waterfallHeadroom
        let cols = columns(from: src, win.start, win.end, fallWidth)
        let base = y * fallWidth * 4
        for x in 0..<fallWidth {
            let t = CGFloat(max(0, min(1, (cols[x] - lo) / (hi - lo))))
            let (r, g, bl) = color(for: t)
            let o = base + x * 4
            fallPixels[o] = r; fallPixels[o + 1] = g; fallPixels[o + 2] = bl; fallPixels[o + 3] = 255
        }
    }

    /// Recolour the whole history from `fallRaw` (SDR++ updateWaterfallFb):
    /// called when MIN / MAX, the zoom or the pan change, and on a resize.
    private func repaintWaterfall() {
        guard fallWidth > 0, fallHeight > 0, fallPixels.count == fallWidth * fallHeight * 4 else { return }
        for (y, row) in fallRaw.enumerated() where y < fallHeight { paintFallRow(y, row) }
        if fallRaw.count < fallHeight {
            for i in (fallRaw.count * fallWidth * 4)..<fallPixels.count { fallPixels[i] = 0 }
        }
    }

    /// SDR++'s "Classic Green" colormap (root/res/colormaps/classic_green.json),
    /// the one the user's SDR++ is set to (config.json colorMap). Until
    /// 2026-10-06 this was a 7-stop black-blue-cyan-green-yellow-red ramp of our
    /// own, which changed colour far faster per dB than SDR++ does.
    private static let palette: [(Double, Double, Double)] = [
        (0x00, 0x00, 0x00), (0x00, 0x00, 0x30), (0x00, 0x28, 0x51), (0x00, 0x49, 0x93),
        (0x00, 0x9B, 0xE6), (0x80, 0xFF, 0x80), (0x80, 0xFF, 0x80), (0xFF, 0xA0, 0x42),
        (0xFF, 0x00, 0x00), (0xC6, 0x00, 0x00), (0x9F, 0x00, 0x00), (0x75, 0x00, 0x00),
        (0x4A, 0x00, 0x00),
    ]

    /// Same interpolation as SDR++ WaterFall::updatePallette: the 0..1 range is
    /// cut into `count` segments (not count - 1), each blending colour i into
    /// i + 1, the top segment clamped to the last colour.
    private func color(for v: CGFloat) -> (UInt8, UInt8, UInt8) {
        let p = Self.palette
        let x = Double(max(0, min(1, v))) * Double(p.count)
        let lower = max(0, min(p.count - 1, Int(x.rounded(.down))))
        let upper = max(0, min(p.count - 1, Int(x.rounded(.up))))
        let k = x - Double(lower)
        let a = p[lower], b = p[upper]
        return (UInt8(max(0, min(255, a.0 * (1 - k) + b.0 * k))),
                UInt8(max(0, min(255, a.1 * (1 - k) + b.1 * k))),
                UInt8(max(0, min(255, a.2 * (1 - k) + b.2 * k))))
    }

    /// The aim mark. Dashed and white against the tuned marker's solid red, so
    /// a glance says which line is the receiver and which is the proposal. The reading goes in the top of the waterfall well: the trace's
    /// own top corner is where the station labels stack.
    private func drawAim(_ ctx: CGContext, xOf: (Double) -> CGFloat,
                           h: CGFloat, fallTop: CGFloat) {
        guard let hz = aimHz else { return }
        let x = xOf(hz).rounded() + 0.5
        ctx.saveGState()
        ctx.setStrokeColor(XColor(white: 0.95, alpha: 0.92).cgColor)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [5, 4])
        ctx.move(to: CGPoint(x: x, y: 0))
        ctx.addLine(to: CGPoint(x: x, y: h))
        ctx.strokePath()
        ctx.restoreGState()
        let text = axisFreq(hz)
        // Flipped to the left of the line near the right edge, so the reading
        // never runs off the panel it belongs to.
        let wide = CGFloat(text.count) * S(8) + S(8)
        let tx = x + wide > bounds.width ? x - wide : x + 5
        axisLabel(text, at: CGPoint(x: tx, y: fallTop + S(4)),
                  color: XColor(white: 0.95, alpha: 0.95))
    }

    /// A coordinate on the centre of a device pixel.
    ///
    /// A half-point rule is one physical pixel on a retina screen — but only if
    /// it lands on one. Drawn at an arbitrary coordinate it is antialiased
    /// across two, and two half-lit pixels read as a wider and softer line than
    /// one lit pixel does. The graticule is placed at frequencies and at
    /// decibels, not at pixels, so every line of it was landing wherever it
    /// fell; this is why the ruling looked heavier than the half point it is
    /// drawn at.
    /// SDR++'s graticule, measured off its window: 50/255 grey.
    static let gridColor = XColor(white: 50.0 / 255.0, alpha: 1)

    /// One physical pixel.
    private var hairline: CGFloat { 1 / max(1, pixelScale) }

    private func pixelCentre(_ v: CGFloat) -> CGFloat {
        let p = 1 / max(1, pixelScale)
        return (v / p).rounded() * p + p / 2
    }

    /// SDR++ findBestRange: the first step in its 1-2-2.5-5 series that keeps
    /// `range / step` under `maxSteps`.
    static func bestStep(_ range: Double, _ maxSteps: Int) -> Double {
        // SDR++'s freq_ranges, 1 to 50 M: the frequency scale uses it too.
        let series: [Double] = (0..<8).flatMap { e in
            [1.0, 2.0, 2.5, 5.0].map { $0 * pow(10, Double(e)) }
        }
        for s in series where range / s < Double(maxSteps) { return s }
        return series[series.count - 1]
    }

    /// Fonts made once and kept. draw() runs at the frame rate and had been
    /// asking for a fresh monospaced font for every label of every frame; the
    /// Solo aborted twice inside CoreText's string sizing (2026-10-18) with a
    /// font being torn down on CoreText's own queue at the same moment.
    /// Main thread only, like draw().
    private static var fonts: [String: XFont] = [:]
    static func mono(_ size: CGFloat, _ weight: XFont.Weight) -> XFont {
        let key = "\(size)/\(weight.rawValue)"
        if let f = fonts[key] { return f }
        let f = xMono(size, weight)
        fonts[key] = f
        return f
    }

    private func axisLabel(_ text: String, at p: CGPoint, size: CGFloat = axisSize,
                           color: XColor = XColor(white: 0.68, alpha: 1)) {
        NSAttributedString(string: text, attributes: [
            .font: Self.mono(size, .regular),
            .foregroundColor: color,
        ]).draw(at: p)
    }

    /// Axis labels in the style receivers use: 440K, 9.910M. The change is above
    /// medium wave, so that band reads 990K, 1000K, 1010K and not 990K, 1.000M.
    private func axisFreq(_ hz: Double) -> String {
        if hz >= 1_800_000 { return String(format: "%.3fM", hz / 1_000_000) }
        return String(format: "%.0fK", hz / 1000)
    }

    // MARK: the split, dragged

    /// The scale rail, which doubles as the split's grab handle. One geometry,
    /// used by the drawing, the cursor rect and the hit test, so the handle
    /// cannot drift away from the line it appears to move.
    private func railRect(_ b: CGRect) -> CGRect {
        let specH = ((b.height - axisStrip) * spectrumFraction).rounded()
        return CGRect(x: 0, y: specH, width: b.width, height: axisStrip)
    }

    private var draggingSplit = false

    // Pointer-driven, so macOS only. The same split is dragged on iPad, but by
    // a gesture recogniser the view controller installs — a touch has no hover
    // and no cursor to change, and pretending otherwise is how a port grows a
    // second set of rules for the same interaction.
#if !canImport(UIKit)
    override func resetCursorRects() {
        super.resetCursorRects()
        // The plot in two pieces, above and below the rail, so the rail keeps
        // its own cursor rather than depending on which overlapping rect
        // AppKit happens to prefer.
        let rail = railRect(bounds)
        let plotX = gutter, plotW = max(0, bounds.width - gutter)
        if plotW > 0 {
            if rail.minY > 0 {
                addCursorRect(CGRect(x: plotX, y: 0, width: plotW, height: rail.minY),
                              cursor: .crosshair)
            }
            let belowY = rail.maxY, belowH = bounds.height - belowY
            if belowH > 0 {
                addCursorRect(CGRect(x: plotX, y: belowY, width: plotW, height: belowH),
                              cursor: .crosshair)
            }
        }
        addCursorRect(rail, cursor: .resizeUpDown)
    }

    /// The wheel pans the window left and right. Click-to-tune is the pointer's
    /// other job and stays on the press, so the two never fight for a gesture.
    ///
    /// A notch moves an eighth of what is on screen — a fraction rather than a
    /// number of hertz, so the step scales with the zoom the way the eye
    /// expects. Scrolling away from you goes up the band; that is one sign to
    /// flip if it reads backwards.
    override func scrollWheel(with event: NSEvent) {
        let count = bins.count
        let z = max(1, min(64, zoom))
        let width = max(16, Int(Double(count) / z))
        guard count > 0, width < count else { super.scrollWheel(with: event); return }
        if ProcessInfo.processInfo.environment["DECKRX_SCROLL_DIAG"] == "1" {
            appLog("[scroll] phase=%d momentum=%d precise=%d inverted=%d dx=%.3f dy=%.3f",
                  Int(event.phase.rawValue), Int(event.momentumPhase.rawValue),
                  event.hasPreciseScrollingDeltas ? 1 : 0,
                  event.isDirectionInvertedFromDevice ? 1 : 0,
                  event.scrollingDeltaX, event.scrollingDeltaY)
        }
        // A wheel reports lines and a trackpad reports points; both arrive here.
        // Horizontal wins where there is any, so a two-finger swipe does the
        // obvious thing on the hardware that has one.
        let raw = event.scrollingDeltaX != 0 ? -event.scrollingDeltaX : event.scrollingDeltaY
        var notches = (event.hasPreciseScrollingDeltas ? Double(raw) / 16 : Double(raw))
                    * (event.isDirectionInvertedFromDevice ? -1 : 1)
        // Momentum is the tail the hardware sends after the hand has stopped —
        // what "inertial scrolling" turns on. Dropping it outright was wrong:
        // some drivers mark every event they send that way, and the pan then
        // does nothing at all. Damped instead, so coasting drifts rather than
        // flies, and a deliberate turn still answers immediately.
        let coasting = event.momentumPhase != []
        if coasting { notches *= 0.2 }
        // No single event crosses more than a fraction of the window either: a
        // flick on a precise device can carry a very large delta, and landing
        // half a band away is the same loss of aim as coasting.
        notches = max(-2, min(2, notches))
        // Whole steps only, with the remainder carried. That is what makes a
        // wheel feel like a wheel on both kinds of hardware: a line-based
        // notch moves one step, and a precise device has to travel the same
        // distance to earn one.
        panAccum += notches
        let steps = (panAccum < 0 ? -1.0 : 1.0) * floor(abs(panAccum))
        guard steps != 0 else { return }
        panAccum -= steps
        let hzPerBin = Double(iqRate) / Double(count)
        // Coasting may slide the picture; it never moves the receiver. A flick
        // on a Magic Mouse sends momentum events for a second or more, and
        // with each of them allowed to retune, a small turn on medium wave
        // kept going after the hand had stopped and came to rest at 0 kHz —
        // the only floor the device reports. The receiver moves on the turns
        // the hand actually makes.
        // Marker pinned to the middle: there is nothing to slide, so the wheel
        // moves the receiver and the marker rides along with it.
        if centerLocked {
            guard !coasting, iqRate > 0, let beyond = onPanBeyond else { return }
            beyond(Double(centerFreq) + Double(width) / 8 * steps * hzPerBin)
            return
        }
        let centred = max(0, (count - width) / 2)
        let before = panBins
        let step = Int((Double(width) / 8 * steps).rounded())
        let loLimit = -centred, hiLimit = max(0, count - width) - centred
        panBins = max(loLimit, min(hiLimit, panBins + step))
        // Whatever the window could not absorb carries on as a move of the
        // receiver itself, so the band keeps scrolling past the edge of the IQ
        // span instead of stopping there.
        let spent = panBins - before
        let leftover = step - spent
        if leftover != 0, !coasting, iqRate > 0, count > 0, let beyond = onPanBeyond {
            beyond(Double(centerFreq) + Double(leftover) * hzPerBin)
        }
        guard panBins != before else { return }
        redraw()
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        // A few points of slop on each edge: the rail is 24 pt tall, but the
        // line the eye aims at is its border, and a handle that starts exactly
        // where the target ends is one the pointer keeps missing.
        draggingSplit = railRect(bounds).insetBy(dx: 0, dy: -4).contains(p)
        if draggingSplit { return }
        if let hz = frequency(atX: p.x), onTune != nil {
            tuningByPointer = true
            pointerDownAt = p
            pointerDragging = false
            aimHz = hz
            emitTune(hz, force: true)
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if draggingSplit {
            let usable = bounds.height - axisStrip
            guard usable > 0 else { return }
            let p = convert(event.locationInWindow, from: nil)
            // The pointer holds the middle of the rail, not its top edge, so
            // the handle does not jump under the cursor on the first movement.
            spectrumFraction = (p.y - axisStrip / 2) / usable
            return
        }
        guard tuningByPointer else { super.mouseDragged(with: event); return }
        let p = convert(event.locationInWindow, from: nil)
        if !pointerDragging {
            guard abs(p.x - pointerDownAt.x) > Self.dragSlop
                || abs(p.y - pointerDownAt.y) > Self.dragSlop else { return }
            pointerDragging = true
        }
        guard let hz = frequency(atX: p.x) else { return }
        aimHz = hz
        emitTune(hz, force: false)
    }

    override func mouseUp(with event: NSEvent) {
        if draggingSplit {
            draggingSplit = false
            onSplitChanged?(spectrumFraction)
            return
        }
        guard tuningByPointer else { super.mouseUp(with: event); return }
        tuningByPointer = false
        // A click that never became a drag has already been answered on the
        // press; sending a second tune from wherever the pointer drifted to is
        // exactly the slip this is here to stop.
        if pointerDragging {
            let p = convert(event.locationInWindow, from: nil)
            if let hz = frequency(atX: p.x) { emitTune(hz, force: true) }
        }
        pointerDragging = false
        // The mark belongs to the press. The receiver's own marker takes over
        // once the retune lands, and leaving both up draws two red lines a few
        // pixels apart.
        aimHz = nil
    }

    /// A retune resets the demodulators and restarts the transform, so issuing
    /// one per mouse-moved event would spend the drag catching up — the same
    /// reason the iPad samples its pan rather than following every touch. The
    /// press and the release always go through; what is between them is
    /// sampled.
    private func emitTune(_ hz: Double, force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastPointerTune) > 0.05 else { return }
        lastPointerTune = now
        onTune?(hz)
    }
#endif

    /// Frequency scale: ruled through the trace, labelled in the strip between
    /// trace and waterfall so both share one x mapping.
    ///
    /// Split out of draw() so the waiting display can use it. The receiver's
    /// centre and IQ width are known from the status feed before any frame
    /// arrives, and a scale drawn from those is the same scale — what is
    /// missing while waiting is the trace, not the axis.
    private func drawFrequencyScale(_ ctx: CGContext, plotX: CGFloat, plotW: CGFloat,
                                    specH: CGFloat, lo: Double, span: Double,
                                    xOf: (Double) -> CGFloat) {
        func x(forHz hz: Double) -> CGFloat { xOf(hz) }
        // The step is SDR++'s (WaterFall: range = findBestRange(viewBandwidth,
        // maxHSteps), maxHSteps = data width / (width of "000.000" + 10)): the
        // first rung of 1-2-2.5-5 that leaves fewer lines than that. Until
        // 2026-10-17 this was "the rung nearest one line per 110 px" on a
        // 1-1.25-1.5-...-8 ladder with darker minor lines between; side by
        // side over the same 912 kHz SDR++ ruled 50 kHz (18 lines) where this
        // ruled 80 kHz (11), and the minors were too dark to be seen at all.
        let labelW = NSAttributedString(string: "000.000",
                                        attributes: [.font: Self.mono(Self.axisSize, .regular)]).size().width
        let maxHSteps = max(1, Int(plotW / (labelW + 10)))
        let step = Self.bestStep(span, maxHSteps)
        // iPad: a line at every half step, labelled every other one. The plot
        // is about 690 pt wide there, so the label-limited step left 9 lines
        // about 2 cm apart, half the density SDR++ shows on the Mac (user,
        // 2026-10-17). Labels keep SDR++'s spacing; only the ruling doubles.
        #if canImport(UIKit)
        let linesPerLabel = 2
        #else
        let linesPerLabel = 1
        #endif
        let lineStep = step / Double(linesPerLabel)

        // Stroked before any label is drawn: drawing text sets the context's
        // colour to the label's, and a path still pending then went out in
        // label grey (measured 106/255 where SDR++ is 50).
        // Counted in whole steps so the labelled lines are exact multiples.
        // Never below 0 Hz: a window wider than its centre frequency (zoomed
        // out on medium wave) reached into negative labels (iPad, 2026-10-25).
        var k = Int((max(0, lo) / lineStep).rounded(.up))
        var labels: [(String, CGFloat)] = []
        ctx.setStrokeColor(Self.gridColor.cgColor)
        ctx.setLineWidth(hairline)
        while Double(k) * lineStep < lo + span {
            let f = Double(k) * lineStep
            let px = pixelCentre(x(forHz: f))
            ctx.move(to: CGPoint(x: px, y: 0)); ctx.addLine(to: CGPoint(x: px, y: specH))
            if k % linesPerLabel == 0 { labels.append((axisFreq(f), px)) }
            k += 1
        }
        ctx.strokePath()
        ctx.setLineWidth(1)
        // Centred on its line, but pulled back inside the plot at either end:
        // a label centred on a line near the edge ran past it and was cut
        // ("6.160" on the iPad, 2026-10-17). A label that would then run into
        // its neighbour is left out rather than overprinted.
        var lastRight = -CGFloat.infinity
        for (text, px) in labels {
            let w = NSAttributedString(string: text,
                                       attributes: [.font: Self.mono(Self.axisSize, .regular)]).size().width
            let tx = min(max(px - w / 2, plotX + 2), plotX + plotW - w - 2)
            if tx < lastRight + 4 { continue }
            axisLabel(text, at: CGPoint(x: tx, y: specH + S(4)))
            lastRight = tx + w
        }
    }

    /// Preset names on the trace, stacked so they never overlap.
    ///
    /// Split out of draw() so the waiting display can use it: the presets are
    /// what the panel has to show before a frame arrives, and they need an x
    /// mapping rather than a trace.
    private func drawStationLabels(_ ctx: CGContext, specH: CGFloat,
                                   lo: Double, span: Double,
                                   xOf: (Double) -> CGFloat) {
        guard span > 0 else { return }
        func x(forHz hz: Double) -> CGFloat { xOf(hz) }
    // Station labels, stacked so they never overlap.
    //
    // Medium wave puts stations 9 kHz apart; at a wide span their labels
    // are far wider than that gap, and drawn at one height they overprint
    // each other into an unreadable smear ("RKB毎日放 HBCラジオ"). Each
    // label takes the topmost row whose previous label has already ended,
    // so neighbours step down instead of colliding.
        // At the window's scale, like the text around the trace: at the
        // smallest setting every caption on the page had come down and the
        // names were still 16 points, the one thing that had not noticed.
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.mono(S(16), .semibold),
            .foregroundColor: XColor.black,
        ]
        let rowH: CGFloat = S(24)
        let maxRows = max(1, Int((specH * 0.45) / rowH))
        var rowEnds = [CGFloat](repeating: -1_000_000, count: maxRows)

        let visible = markers.filter { $0.freq > lo && $0.freq < lo + span }
                             .sorted { $0.freq < $1.freq }
        for m in visible {
            let px = x(forHz: m.freq)
            let text = m.name as NSString
            let size = text.size(withAttributes: attrs)
            let boxX = px - size.width / 2 - S(5)
            let boxW = size.width + S(5) * 2
            let boxH = size.height + 4
            // First row this label fits on. When every row is still
            // occupied at this x the label is dropped rather than drawn
            // over another one — a smeared name is worse than no name.
            guard let row = (0..<maxRows).first(where: { rowEnds[$0] < boxX - 4 }) else { continue }
            rowEnds[row] = boxX + boxW
            let y = CGFloat(row) * rowH + 1

            ctx.setStrokeColor(XColor(red: 0.949, green: 0.749, blue: 0.349, alpha: 0.55).cgColor)
            ctx.setLineWidth(1)
            ctx.move(to: CGPoint(x: px, y: y + boxH))
            ctx.addLine(to: CGPoint(x: px, y: specH))
            ctx.strokePath()

            ctx.setFillColor(XColor(red: 0.949, green: 0.808, blue: 0.349, alpha: 0.92).cgColor)
            ctx.fill(CGRect(x: boxX, y: y, width: boxW, height: boxH))
            text.draw(at: CGPoint(x: boxX + S(5), y: y + 2), withAttributes: attrs)
        }
    }

    // MARK: drawing

    override func draw(_ dirtyRect: CGRect) {
        guard let ctx = currentContext else { return }
        let w = bounds.width, h = bounds.height
        let plotX = gutter
        let plotW = max(1, w - gutter)
        let specH = ((h - axisStrip) * spectrumFraction).rounded()
        let fallTop = specH + axisStrip
        let fallH = max(1, h - fallTop)

        ctx.setFillColor(XColor(red: 0.047, green: 0.051, blue: 0.059, alpha: 1).cgColor)
        ctx.fill(bounds)

        // One hairline round the whole display, the way SDR++ frames its own:
        // the trace, the scale rail and the waterfall are one instrument, and a
        // frame round each of them left two outlines floating either side of
        // the rail with nothing to say why. The rules that already divide the
        // three are the divisions; this is the edge.
        //
        // Half a point — one physical pixel on a retina screen — because at a
        // full point an outline sits heavier than the graticule it contains.
        // Stroked on the way out, since the waterfall's bitmap fills its rect
        // exactly and would paint over it, and inset a quarter point so the
        // line lands inside the view instead of straddling its edge and losing
        // half of itself to the clip.
        defer {
            ctx.setStrokeColor(XColor(white: 0.30, alpha: 1).cgColor)
            ctx.setLineWidth(0.5)
            ctx.stroke(bounds.insetBy(dx: 0.25, dy: 0.25))
        }

        // Three surfaces rather than one flat field: the trace, the scale rail
        // under it, and the waterfall well. The display used to be a single
        // ground with the plot floating in it — running, where the spectrum
        // ended and the waterfall began was left to the eye to work out, and
        // before the first frame there was nothing on screen at all but a
        // column of dB numbers.
        ctx.setFillColor(XColor(white: 0.085, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: specH, width: w, height: axisStrip))
        ctx.setFillColor(XColor(white: 0.018, alpha: 1).cgColor)
        ctx.fill(CGRect(x: plotX, y: fallTop, width: plotW, height: fallH))

        // The frame: the two horizontal rules that divide those surfaces, and
        // the gutter's own edge. Brighter than the graticule inside the plot on
        // purpose — a frame that reads no stronger than the ruling it contains
        // is not doing a frame's job.
        // Half-pixel offsets so a 1 pt rule lands on one physical row instead
        // of straddling two and going soft.
        ctx.setStrokeColor(XColor(white: 0.20, alpha: 1).cgColor)
        ctx.setLineWidth(1)
        for y in [specH, fallTop] {
            ctx.move(to: CGPoint(x: 0, y: y + 0.5))
            ctx.addLine(to: CGPoint(x: w, y: y + 0.5))
        }
        ctx.move(to: CGPoint(x: plotX + 0.5, y: 0))
        ctx.addLine(to: CGPoint(x: plotX + 0.5, y: h))
        ctx.strokePath()

        // Grip marks, so the rail reads as something to take hold of. Drawn in
        // the gutter's width of it, which carries no frequency label and is the
        // only part of the rail that is always free.
        ctx.setStrokeColor(XColor(white: 0.34, alpha: 1).cgColor)
        ctx.setLineWidth(1)
        let gripW: CGFloat = S(18)
        let gripX = ((gutter - gripW) / 2).rounded()
        for k in -1...1 {
            let y = (specH + axisStrip / 2).rounded() + CGFloat(k) * S(4) + 0.5
            ctx.move(to: CGPoint(x: gripX, y: y))
            ctx.addLine(to: CGPoint(x: gripX + gripW, y: y))
        }
        ctx.strokePath()

        // dB scale: label every 10 dB, rule every one of them. Reading a level
        // off the trace is the point of a spectrum; without a scale it is just
        // a shape.
        // Rules are a reference, not content: dark enough that the trace and the
        // station labels sit clearly in front of them.
        ctx.setStrokeColor(Self.gridColor.cgColor)
        // One physical pixel, as SDR++ draws it: 1 pt on a Retina display is
        // two, and a fixed 0.5 pt on a 1x display is half a pixel.
        ctx.setLineWidth(hairline)
        // The step follows the MIN / MAX window the way SDR++ picks it
        // (WaterFall: vRange = findBestRange(fftMax - fftMin, maxVSteps), with
        // maxVSteps = fft height / the height of "000.000"): the first of
        // 1, 2, 2.5, 5, 10, 20 ... that leaves fewer than maxVSteps lines, so
        // narrowing the window refines the scale. It was a fixed 10 dB until
        // 2026-10-06. Lines from floor(max / step) * step down, above MIN.
        let labelH = NSAttributedString(string: "000.000",
                                        attributes: [.font: Self.mono(Self.axisSize, .regular)]).size().height
        let maxVSteps = max(1, Int(specH / max(1, labelH)))
        let dbStep = Self.bestStep(Double(dbCeil - dbFloor), maxVSteps)
        var db = (Double(dbCeil) / dbStep).rounded(.down) * dbStep
        var dbLabels: [(String, CGFloat)] = []
        while db > Double(dbFloor) {
            let y = pixelCentre(specH - norm(Float(db)) * specH)
            ctx.move(to: CGPoint(x: plotX, y: y)); ctx.addLine(to: CGPoint(x: w, y: y))
            dbLabels.append((String(Int(db)), y))
            db -= dbStep
        }
        // Before the labels, for the reason given in drawFrequencyScale.
        ctx.strokePath()
        for (text, y) in dbLabels { axisLabel(text, at: CGPoint(x: S(8), y: y - S(9))) }

        // The window on screen, from a frame when there is one and from the
        // status feed when there is not. Deriving it in both states is what
        // lets the presets be drawn while waiting: they need an x mapping, not
        // a trace.
        let liveWin = bins.isEmpty ? nil : visible(bins.count)
        let span: Double
        let rawLo: Double
        /// The frequency to mark as tuned. Frames carry it; before they do,
        /// the status feed does.
        let tunedHz: Double
        if let w = liveWin {
            span = w.span
            rawLo = w.lo
            tunedHz = vfoHz > 0 ? vfoHz : Double(centerFreq)
        } else {
            span = idleSpanHz > 0 ? idleSpanHz / max(1, zoom) : 0
            rawLo = idleCenterHz - span / 2
            tunedHz = idleCenterHz
        }
        // The window on screen, and how far the data has to move to stay under
        // the frequencies it belongs to. Applied to the window, so the scale,
        // the station labels and the marker all follow it for free.
        let lo = viewCenterHz > 0 ? viewCenterHz - span / 2 : rawLo
        let panPixels: CGFloat = span > 0 ? CGFloat((rawLo - lo) / span) * plotW : 0
        visibleLoHz = lo
        visibleSpanHz = span
        func x(forHz hz: Double) -> CGFloat {
            guard span > 0 else { return plotX }
            return plotX + CGFloat((hz - lo) / span) * plotW
        }

        if bins.isEmpty || !isLive {
            // The notice goes in the waterfall's well while waiting, and over
            // the trace only when a live feed has stalled. At the top of the
            // plot it collided with the station labels, which start in that
            // same corner — and the labels are the thing worth reading.
            let noticeAt = bins.isEmpty
                ? CGPoint(x: plotX + 10, y: fallTop + 14)
                : CGPoint(x: plotX + 8, y: 8)
            axisLabel(bins.isEmpty ? "waiting for the receiver" : "feed stalled",
                      at: noticeAt, size: max(9, S(15)),
                      color: XColor(white: 0.66, alpha: 1))
            if bins.isEmpty, span > 0 {
                // The receiver's frequency and IQ width are known before any
                // frame is, so the scale and the presets can be drawn now.
                // What is missing is the trace, and only the trace.
                drawFrequencyScale(ctx, plotX: plotX, plotW: plotW, specH: specH,
                                   lo: lo, span: span, xOf: x(forHz:))
                ctx.setStrokeColor(XColor(red: 0.96, green: 0.24, blue: 0.24, alpha: 1).cgColor)
                ctx.setLineWidth(0.5)
                let cx = pixelCentre(x(forHz: tunedHz))
                ctx.move(to: CGPoint(x: cx, y: 0)); ctx.addLine(to: CGPoint(x: cx, y: h))
                ctx.strokePath()
                drawStationLabels(ctx, specH: specH, lo: lo, span: span, xOf: x(forHz:))
                drawAim(ctx, xOf: x(forHz:), h: h, fallTop: fallTop)
                return
            }
            if bins.isEmpty {
                // An even graticule while there is nothing to draw, so an idle
                // receiver reads as an instrument waiting for a signal rather
                // than as an empty panel. Deliberately unlabelled: with no
                // frame there is no span, and a frequency scale drawn over
                // nothing would be a number the receiver never reported.
                //
                // Carried through the waterfall well too, which is the larger
                // half of the display and otherwise sits there as a void. Once
                // frames arrive the bitmap covers it and the graticule belongs
                // to the trace alone, as it does on any receiver.
                // A step brighter than the live ruling: with nothing drawn over
                // it there is no trace for it to stay behind, and at the live
                // value it was invisible.
                ctx.setStrokeColor(XColor(white: 0.085, alpha: 1).cgColor)
                ctx.setLineWidth(0.5)
                let cols = 12
                for i in 1..<cols {
                    let px = pixelCentre(plotX + plotW * CGFloat(i) / CGFloat(cols))
                    ctx.move(to: CGPoint(x: px, y: 0))
                    ctx.addLine(to: CGPoint(x: px, y: specH))
                    ctx.move(to: CGPoint(x: px, y: fallTop))
                    ctx.addLine(to: CGPoint(x: px, y: h))
                }
                ctx.strokePath()
                return
            }
        }

        let n = bins.count
        let win = liveWin!

        if span > 0 {
            drawFrequencyScale(ctx, plotX: plotX, plotW: plotW, specH: specH,
                               lo: lo, span: span, xOf: x(forHz:))
        }

        // waterfall
        // The waterfall is a bitmap, so unlike every vector element around it
        // it has a resolution of its own. Sizing it in points meant a 2x display
        // stretched each pixel over four, and the waterfall alone looked soft
        // against crisp text and rules. Size it in device pixels instead; the
        // buffer is a few MB either way.
        let scale = max(1, Int(pixelScale.rounded()))
        ensureFall(width: max(1, Int(plotW) * scale), height: max(1, Int(fallH) * scale))
        if fallWidth > 0, fallHeight > 0 {
            fallPixels.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress,
                      let provider = CGDataProvider(dataInfo: nil, data: base,
                                                    size: fallWidth * fallHeight * 4,
                                                    releaseData: { _, _, _ in }) else { return }
                if let img = CGImage(width: fallWidth, height: fallHeight, bitsPerComponent: 8,
                                     bitsPerPixel: 32, bytesPerRow: fallWidth * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: false,
                                     intent: .defaultIntent) {
                    // This view is flipped (origin top-left) and CGImage drawing
                    // is not: without un-mirroring, the waterfall grows upward
                    // from the bottom edge instead of scrolling down from under
                    // the trace.
                    ctx.saveGState()
                    ctx.translateBy(x: 0, y: fallTop + fallH)
                    ctx.scaleBy(x: 1, y: -1)
                    // Pixel-for-pixel at this point, so any smoothing is loss
                    // with no upside.
                    ctx.interpolationQuality = .none
                    // Each row was captured at the frequencies it was captured
                    // at, so a pan carries the history with it. Clipped, or it
                    // would slide over the dB gutter.
                    ctx.clip(to: CGRect(x: plotX, y: 0, width: plotW, height: fallH))
                    ctx.draw(img, in: CGRect(x: plotX + panPixels, y: 0,
                                             width: plotW, height: fallH))
                    ctx.restoreGState()
                }
            }
        }

        // passband, before the trace so the trace stays readable on top of it.
        // Clipped to the plot the same way the trace and the waterfall are: the
        // band is a width in Hz, so zooming in widens it in pixels until it runs
        // off both ends — over the dB gutter on the left and past the right edge.
        // Spectrum only (height specH): shading the waterfall too hid the rows
        // under the tuned signal (user, 2026-10-05).
        if bandwidthHz > 0, span > 0 {
            let half = bandwidthHz / 2
            let r = CGRect(x: x(forHz: tunedHz - half), y: 0,
                           width: max(2, x(forHz: tunedHz + half) - x(forHz: tunedHz - half)),
                           height: specH)
            ctx.saveGState()
            ctx.clip(to: CGRect(x: plotX, y: 0, width: plotW, height: h))
            ctx.setFillColor(XColor(red: 0.85, green: 0.35, blue: 0.30, alpha: 0.16).cgColor)
            ctx.fill(r)
            ctx.restoreGState()
        }

        // trace + fill. Drawn from bin columns rather than from frequencies,
        // so the pan is applied here as a translation instead.
        ctx.saveGState()
        ctx.clip(to: CGRect(x: plotX, y: 0, width: plotW, height: h))
        ctx.translateBy(x: panPixels, y: 0)
        let path = CGMutablePath()
        plotCols = max(1, Int(plotW))
        let viaColumns = columnTrace(n, plotCols)
        let traceCols = viaColumns ?? columns(from: bins, win.start, win.end, plotCols)
        for px in 0..<Int(plotW) {
            let b = traceCols[px]
            let p = CGPoint(x: plotX + CGFloat(px), y: specH - norm(b) * specH)
            if px == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        let fill = path.mutableCopy()!
        fill.addLine(to: CGPoint(x: w, y: specH))
        fill.addLine(to: CGPoint(x: plotX, y: specH))
        fill.closeSubpath()
        // As SDR++ draws it with the user's theme (Army Green, PlotLines
        // #B1D7F2): a 1 pt trace, and under it the same colour at 20 %, flat.
        // Until 2026-10-17 a brighter 1.2 pt trace over a 30 % -> 2 % gradient
        // of another blue, which read as glaring over a fill that faded out.
        let traceColor = XColor(red: 177 / 255.0, green: 215 / 255.0, blue: 242 / 255.0, alpha: 1)
        ctx.addPath(fill)
        ctx.setFillColor(traceColor.withAlphaComponent(0.2).cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(traceColor.cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()

        // The hold in the same domain as the trace it holds, or it would sit
        // under it in the noise.
        let columnHold = viaColumns != nil && colHold.count == plotCols
        if holdEnabled, columnHold || (viaColumns == nil && hold.count == n) {
            let hp = CGMutablePath()
            let holdCols = columnHold ? colHold
                                      : columns(from: hold, win.start, win.end, plotCols)
            for px in 0..<Int(plotW) {
                let v = holdCols[px]
                let p = CGPoint(x: plotX + CGFloat(px), y: specH - norm(v) * specH)
                if px == 0 { hp.move(to: p) } else { hp.addLine(to: p) }
            }
            ctx.addPath(hp)
            ctx.setStrokeColor(XColor(red: 0.949, green: 0.749, blue: 0.349, alpha: 0.8).cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()
        }
        ctx.restoreGState()

        // Tuned marker, full height so it ties trace and waterfall together.
        // Red, and the only red on the display: the preset labels and their
        // lines are amber, so "where am I listening" never competes with
        // "what else is here".
        // Half a point, on a pixel centre: one lit physical pixel, which is as
        // thin as a line gets. It can be this thin because it is not the only
        // thing saying where the receiver is — the passband is shaded behind
        // it, and it is the only red on the display.
        // Clipped for the same reason the passband is: zoomed in far enough,
        // or panned off it, the tuned frequency is outside the plot and the
        // line would be drawn over the dB gutter instead of nowhere.
        ctx.saveGState()
        ctx.clip(to: CGRect(x: plotX, y: 0, width: plotW, height: h))
        ctx.setStrokeColor(XColor(red: 0.96, green: 0.24, blue: 0.24, alpha: 1).cgColor)
        ctx.setLineWidth(0.5)
        let cx = pixelCentre(x(forHz: tunedHz))
        ctx.move(to: CGPoint(x: cx, y: 0)); ctx.addLine(to: CGPoint(x: cx, y: h))
        ctx.strokePath()
        ctx.restoreGState()

        drawStationLabels(ctx, specH: specH, lo: lo, span: span, xOf: x(forHz:))
        drawAim(ctx, xOf: x(forHz:), h: h, fallTop: fallTop)
    }

}
