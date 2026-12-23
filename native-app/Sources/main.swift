import AppKit

// Deck RX — a native front-end over the receiver core, laid out to the "D"
// design: preset table on the left, spectrum + waterfall in the middle,
// receiver state on the right, transport along the bottom.
//
// It owns no receiver state. Reads come from the plugin's status feed and the
// spectrum socket; writes go to the control endpoint. Anything the feed does
// not publish yet is drawn as "—" rather than invented.

// MARK: - palette (the design's, matching the deck's own LCDs)

/// The names this file has always used, forwarding to the one place the values
/// are written down. `Pal` is in Platform.swift because the iPad needs the same
/// palette; `P` stays because every view in this file reads it, and a rename
/// across them would be churn for nothing. The comments explaining why a shade
/// is what it is moved with the values.
enum P {
    static let bg      = Pal.bg
    static let panel   = Pal.panel
    static let sunken  = Pal.sunken
    static let rule    = Pal.rule
    static let band    = Pal.band
    static let line    = Pal.line
    static let text    = Pal.text
    static let dim     = Pal.dim
    static let faint   = Pal.faint
    static let accent  = Pal.accent
    static let blue    = Pal.blue
    static let warn    = Pal.warn
}

func mono(_ size: CGFloat, _ w: NSFont.Weight = .regular) -> NSFont {
    // Floor at 9 pt: below that the monospaced faces stop being readable and a
    // smaller number on screen is worth nothing.
    NSFont.monospacedSystemFont(ofSize: max(9, (size * UI.scale).rounded()), weight: w)
}
/// AppKit draws its own controls at fixed sizes; these are the ones nearest the
/// three display scales.
func controlSizeForScale() -> NSControl.ControlSize {
    UI.scale < 0.8 ? .mini : UI.scale < 1 ? .small : .regular
}
func label(_ text: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
    let f = NSTextField(labelWithString: text)
    f.font = font; f.textColor = color; f.backgroundColor = .clear; f.isBezeled = false
    return f
}
/// A value that is also its own menu: click it and pick. BW and STEP under
/// the readout are these, so the two settings that describe the tuned channel
/// are changed in the one place that shows them, and nowhere else: the second
/// STEP in the toolbar and the second BW in the options pane are gone.
final class PickLabel: NSTextField {
    /// The choices at the moment of the click: title, whether it is the one in
    /// force, and what picking it does. Empty: nothing to pick, no menu.
    var choices: (() -> [(title: String, on: Bool, pick: () -> Void)])?
    private var live: [Pick] = []
    private final class Pick: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func fire() { run() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseDown(with event: NSEvent) {
        guard let list = choices?(), !list.isEmpty else { return }
        let menu = NSMenu()
        live = []
        for c in list {
            let t = Pick(c.pick)
            live.append(t)
            let item = NSMenuItem(title: c.title, action: #selector(Pick.fire), keyEquivalent: "")
            item.target = t
            item.state = c.on ? .on : .off
            menu.addItem(item)
        }
        menu.font = font
        // Below the text in either coordinate system.
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.height + 4 : -4), in: self)
    }
}
func pickLabel(_ text: String, _ font: NSFont, _ color: NSColor) -> PickLabel {
    let f = PickLabel(labelWithString: text)
    f.font = font; f.textColor = color; f.backgroundColor = .clear; f.isBezeled = false
    return f
}
func panelView(_ color: NSColor = P.panel) -> NSView {
    let v = NSView(); v.wantsLayer = true; v.layer?.backgroundColor = color.cgColor
    return v
}

// MARK: - preset table

/// A container whose origin is top-left, so a scroll view built on it opens at
/// the first row instead of the last.
private final class FlippedStack: NSStackView {
    override var isFlipped: Bool { true }
}

final class PresetList: NSView {
    private let stack = FlippedStack()
    private let scroll = NSScrollView()
    private var rows: [(row: NSView, bar: NSView, freq: NSTextField, name: NSTextField, preset: Receiver.Preset)] = []
    private var presets: [Receiver.Preset] = []
    var onPick: ((Receiver.Preset) -> Void)?
    /// The iPad's two buttons, on the Mac. Add takes what is tuned; Edit turns
    /// a click on a row into an edit sheet instead of a retune, until Done.
    /// The list does not know the receiver, so the window answers both.
    var onAdd: (() -> Void)?
    var onEdit: ((Receiver.Preset) -> Void)?
    private(set) var editing = false
    private let editButton = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = P.panel.cgColor
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        // A real preset store runs to dozens of entries — more than fits. The
        // rows live in a clipping scroll view so the list can never draw over
        // the transport bar below it.
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = stack
        // The heading row: PRESET on the left, the two actions on the right —
        // the same line the iPad puts them on, so the two lists read alike.
        let title = label("PRESET", mono(13, .bold), P.faint)
        title.attributedStringValue = NSAttributedString(
            string: "PRESET", attributes: [.font: mono(13, .bold), .foregroundColor: P.faint, .kern: 1.2])
        let addButton = NSButton()
        for (b, t, sel) in [(addButton, "+ Add", #selector(addTapped)),
                            (editButton, "Edit", #selector(editTapped))] {
            b.isBordered = false
            b.target = self
            b.action = sel
            b.setButtonType(.momentaryChange)
            Self.title(b, t)
            b.translatesAutoresizingMaskIntoConstraints = false
            b.setContentHuggingPriority(.required, for: .horizontal)
        }
        title.translatesAutoresizingMaskIntoConstraints = false
        addSubview(title); addSubview(addButton); addSubview(editButton); addSubview(scroll)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: S(10)),
            title.topAnchor.constraint(equalTo: topAnchor, constant: S(8)),
            editButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: S(-20)),
            editButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            addButton.trailingAnchor.constraint(equalTo: editButton.leadingAnchor, constant: S(-12)),
            addButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: S(4)),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Blue text, no border: an action in the heading, not a key on the panel.
    private static func title(_ b: NSButton, _ t: String) {
        b.attributedTitle = NSAttributedString(
            string: t, attributes: [.font: mono(13, .medium), .foregroundColor: P.blue])
    }

    @objc private func addTapped() { onAdd?() }

    @objc private func editTapped() {
        editing.toggle()
        Self.title(editButton, editing ? "Done" : "Edit")
        // The rows say which mode they are in: dimmed a little while a click
        // edits rather than tunes, so the list does not look the same in two
        // states that answer a click differently.
        stack.alphaValue = editing ? 0.75 : 1
    }

    /// One colour per band, on the heading only. The rows are a dense column of
    /// numbers; colouring every one of them turns the list into confetti, and
    /// the three colours already in use on the spectrum — amber for presets,
    /// red for tuned, blue for the trace — would start meaning two things.
    static func bandColor(_ band: String) -> NSColor {
        switch band {
        case "MW":  return NSColor(red: 0.878, green: 0.639, blue: 0.290, alpha: 1)
        case "SW":  return NSColor(red: 0.435, green: 0.659, blue: 0.863, alpha: 1)
        case "FM":  return NSColor(red: 0.498, green: 0.796, blue: 0.561, alpha: 1)
        default:    return P.faint
        }
    }

    /// Heading for a band group: the name, and a rule in the band's colour
    /// running to the edge so the group reads as a block rather than as one
    /// more row that happens to be small.
    ///
    /// The unit is here, once, rather than on every row: it is the same for the
    /// whole group, and the width it took came out of the station names.
    private func groupHeader(_ band: String, unit: String) -> NSView {
        let host = NSView()
        host.translatesAutoresizingMaskIntoConstraints = false
        let c = Self.bandColor(band)
        // Bigger than the 17 pt frequency under it, not merely bigger than the
        // 13 pt station name. 11 lost to everything it was heading and 15 was
        // still not winning: a heading is read before the rows, so it has to be
        // the largest thing in the column, not something in between.
        let f = mono(19, .bold)
        let l = label(band, f, c)
        l.attributedStringValue = NSAttributedString(
            string: band,
            attributes: [.font: f, .foregroundColor: c, .kern: 1.6])
        l.translatesAutoresizingMaskIntoConstraints = false
        // Two rules: one across the full width above the name, which is the
        // break between one band and the next, and one running out from the
        // name to the edge, which ties the name to the group under it. The
        // second alone left the groups touching — the last row of MW sat
        // directly on SW's heading with nothing between them.
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = c.withAlphaComponent(0.55).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        let rule = NSView()
        rule.wantsLayer = true
        rule.layer?.backgroundColor = c.withAlphaComponent(0.30).cgColor
        rule.translatesAutoresizingMaskIntoConstraints = false
        // As large and as bright as the frequencies it belongs to (user, 2026-12-23:
        // small and faint here, it could not be read).
        let u = label(unit, mono(17, .medium), P.text)
        u.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(divider); host.addSubview(l); host.addSubview(u); host.addSubview(rule)
        NSLayoutConstraint.activate([
            host.heightAnchor.constraint(equalToConstant: S(42)),
            divider.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            divider.topAnchor.constraint(equalTo: host.topAnchor, constant: S(7)),
            divider.heightAnchor.constraint(equalToConstant: 2),
            l.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: S(10)),
            l.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: S(5)),
            u.leadingAnchor.constraint(equalTo: l.trailingAnchor, constant: S(6)),
            u.firstBaselineAnchor.constraint(equalTo: l.firstBaselineAnchor),
            rule.leadingAnchor.constraint(equalTo: u.trailingAnchor, constant: S(8)),
            rule.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: S(-20)),
            rule.centerYAnchor.constraint(equalTo: l.centerYAnchor),
            rule.heightAnchor.constraint(equalToConstant: 1),
        ])
        return host
    }

    func reload() {
        presets = Receiver.presets()
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        rows.removeAll()
        var band = ""
        for p in presets {
            let b = Receiver.bandName(ofHz: p.freq)
            if b != band {
                band = b
                let h = groupHeader(b, unit: formatFreq(p.freq).1)
                stack.addArrangedSubview(h)
                NSLayoutConstraint.activate([
                    h.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
                    h.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
                ])
            }
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            let num = formatFreq(p.freq).0
            // Sized against the options panel across the window: 21/18 beside
            // a 13 pt panel read as two unrelated designs. The frequency stays
            // the largest thing in the list, by less.
            let f = label(num, mono(17, .light), P.text)
            f.alignment = .right   // digits line up under one another
            // A name too long for one line takes a second instead of ending in
            // "…": what was cut off was the part that told two stations apart.
            let n = NSTextField(wrappingLabelWithString: p.name)
            n.font = mono(13); n.textColor = P.dim; n.isSelectable = false
            n.maximumNumberOfLines = 2
            n.cell?.truncatesLastVisibleLine = true
            n.preferredMaxLayoutWidth = S(Self.nameWidth)
            n.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            n.toolTip = p.name
            let m = label(p.mode == Receiver.usualMode(b) ? "" : modeName(p.mode), mono(11), P.faint)
            m.setContentHuggingPriority(.required, for: .horizontal)
            // Selection marker: a solid accent bar down the leading edge. A
            // background tint alone was nearly invisible against the panel.
            let bar = NSView()
            bar.wantsLayer = true
            bar.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(bar)
            for v in [f, n, m] { v.translatesAutoresizingMaskIntoConstraints = false; row.addSubview(v) }
            NSLayoutConstraint.activate([
                // Every one of these was a fixed constant, so the list kept its
                // full row height and column widths at any scale while the
                // panel around it shrank.
                row.heightAnchor.constraint(greaterThanOrEqualToConstant: S(29)),
                row.heightAnchor.constraint(greaterThanOrEqualTo: n.heightAnchor, constant: S(8)),
                bar.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                bar.topAnchor.constraint(equalTo: row.topAnchor),
                bar.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                bar.widthAnchor.constraint(equalToConstant: S(4)),
                f.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: S(6)),
                f.widthAnchor.constraint(equalToConstant: S(62)),
                f.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                n.leadingAnchor.constraint(equalTo: f.trailingAnchor, constant: S(12)),
                n.trailingAnchor.constraint(lessThanOrEqualTo: m.leadingAnchor),
                n.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                // -24, not -10: the vertical scroller overlays the row's
                // trailing edge and would clip the mode column to "A" / "WF".
                m.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: S(-20)),
                m.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
            row.wantsLayer = true
            stack.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            ])
            rows.append((row, bar, f, n, p))
        }
    }

    /// Highlight whichever row the receiver is actually on. Frequency is the
    /// identity here: the plugin may have been retuned by a dial or a knob.
    private var lastMarked: Double = -1

    /// The pane, and what is left of it for a name after the frequency column
    /// and the scroller.
    static let paneWidth: CGFloat = 332
    private static let nameWidth: CGFloat = paneWidth - 10 - 62 - 8 - 20

    /// Alternating row tint. A dense list of numbers is hard to track across
    /// horizontally — the eye loses the line between a frequency and its
    /// station name — and a stripe is cheaper than a rule for that.
    private static let stripe = NSColor(white: 1, alpha: 0.085)

    func markCurrent(freqHz: Double) {
        // Bring the tuned row into view when it changes. The marker is useless
        // if the row is scrolled off — which it usually is, since the store
        // runs from medium wave to FM and the window shows a dozen entries.
        if freqHz != lastMarked {
            lastMarked = freqHz
            if let r = rows.first(where: { abs($0.preset.freq - freqHz) < 1 }) {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.scroll.contentView.scrollToVisible(r.row.frame.insetBy(dx: 0, dy: -60))
                }
            }
        }
        for (i, r) in rows.enumerated() {
            let on = abs(r.preset.freq - freqHz) < 1
            r.row.layer?.backgroundColor = on
                ? NSColor(red: 0.129, green: 0.239, blue: 0.161, alpha: 1).cgColor
                : (i % 2 == 1 ? Self.stripe.cgColor : NSColor.clear.cgColor)
            r.bar.layer?.backgroundColor = on ? P.accent.cgColor : NSColor.clear.cgColor
            // Lift the text too: on a dark panel a background change alone is
            // easy to miss, and this row answers "what am I listening to?".
            r.freq.textColor = on ? .white : P.text
            r.name.textColor = on ? .white : P.dim
        }
    }

    override func mouseDown(with event: NSEvent) {
        let inStack = stack.convert(event.locationInWindow, from: nil)
        for r in rows where r.row.frame.contains(inStack) {
            if editing { onEdit?(r.preset) } else { onPick?(r.preset) }
            return
        }
    }
}

// MARK: - window

final class MainView: NSView {
    let spectrum = SpectrumView(frame: .zero)
    let presetList = PresetList(frame: .zero)
    let options = OptionsPanel(frame: .zero)

    // 22, above the 17 of the rest of the bar, and meant to be: the clocks were
    // brought up to this on request (2026-08-20, the time was too small to
    // read). A tidy-up on 2026-12-23 levelled them with the bar; that is undone.
    private let clockJST = label("—", mono(22), P.text)
    private let clockUTC = label("—", mono(22), P.dim)
    // The top bar reads as tag / value pairs, as JST and UTC always have: a
    // faint tag names what the brighter value after it is. It used to open
    // with a "deck" wordmark and a 6 pt dot with no word to say the dot was the
    // link lamp, and the address beside them read ":0" in Solo.
    private let sourceTag = label("SOURCE", mono(17), P.faint)
    private let linkLabel = label("—", mono(19), P.dim)
    private let deviceLabel = label("—", mono(17), P.dim)
    private let iqTag = label("IQ", mono(17), P.faint)
    private let iqLabel = label("—", mono(17), P.dim)
    private let audioTag = label("AUDIO", mono(17), P.faint)
    private let outLabel = label("—", mono(17), P.dim)
    private let dropsLabel = label("—", mono(17), P.faint)

    private let stationLabel = label("—", .systemFont(ofSize: max(11, UI.H(26))), P.text)
    private let freqView = FreqView(frame: .zero)
    private let modeChip = label("—", mono(22, .medium), P.text)
    /// FM stereo pilot lock, drawn as the deck's LCD draws it: a red outlined
    /// badge, shown only while the pilot is actually locked AND the output is
    /// really stereo. Pilot detection keeps running in other modes, so a badge
    /// lit over a mono output would be a lie.
    /// In Solo it is also the STEREO / MONO switch while on WFM (`onClick`).
    lazy var stereoBadge = BadgeView(text: "STEREO", font: mono(17, .black), color: stereoRed)
    private let stereoRed = NSColor(red: 1.0, green: 0.25, blue: 0.25, alpha: 1)
    private let bwLabel = pickLabel("—", mono(17), P.text)
    private let stepLabel = pickLabel("—", mono(17), P.text)

    private let sBar = SignalMeter(); private let sNum = label("—", mono(21), P.text)
    private let nBar = SignalMeter(); private let nNum = label("—", mono(21), P.text)

    private let bandBar = panelView()
    private let volBar = VolumeBar()
    private let volLabel = label("—", mono(18), P.dim)

    // Spectrum display controls. FFT size / framerate / averaging live on the
    // receiver (the deck's FFT dial shares that pipeline), so those three are
    // pushed to /spectrum; peak hold and the dB window are this app's own view
    // of the same data and stay local.
    /// The IQ width the receiver runs at, as SDR++ offers it: the device's
    /// maximum, halved by each decimation stage. The standalone bundle sets
    /// its own receiver's; the front-end sets the plugin's through `/iq`
    /// (2026-10-25 — until then the plugin had no such setting and the
    /// dropdown was left out of this bundle).
    private let iqPop = NSPopUpButton()
    /// The menu last built, so it is rebuilt when the device changes rather
    /// than on every status tick.
    private var iqLadder: [IqChoice] = []
    /// Whether the IQ menu is on screen, so the status tick does not reselect
    /// under the pointer.
    private let iqMenuWatch = MenuOpenWatch()
    /// A pick the receiver has not reached yet. The stream restarts to apply
    /// it, and until then the status still carries the old rate; without this
    /// the menu would flick back to it for a tick. Dropped once the rate
    /// arrives or the deadline passes, whichever comes first — so a pick the
    /// receiver overrides (a width the mode cannot use) reads as what it runs
    /// at within seconds, not forever.
    private var iqPending: (rateHz: UInt32, until: Date)?
    private let fftPop = NSPopUpButton()
    private let fpsPop = NSPopUpButton()
    private let avgLabel = label("(0.3s)", mono(15), P.faint)
    private let smoothField = NSTextField(string: "30")
    private let smoothStepper = NSStepper()
    /// Filled in by syncRange() as soon as the rail is built. The text here is
    /// only what the field is sized against; it used to be a plausible-looking
    /// "-100 / -20 dB" that nothing ever replaced until a slider was touched,
    /// so the readout spent every session until then describing a window the
    /// spectrum was not using.
    private let dbLabel = label("MIN ----  MAX ---- dB", mono(17), P.dim)
    private var modePads: [TogglePad] = []
    private var mutePad: TogglePad!
    private var powerPad: TogglePad!
    private var holdPad: TogglePad!
    /// Spectrum source: the plugin's socket, or the app's own SpyServer
    /// connection. Both exist while the standalone port is in progress —
    /// switching between them on one screen is how parity gets checked.
#if STANDALONE
    var onSourceToggle: (() -> Void)?
    var onAudioToggle: (() -> Void)?
    /// Returns true when the direct path took the change, so it is not also
    /// sent to the plugin.
    var onFftSize: ((Int) -> Bool)?
    /// RATE and SMOOTH on the same terms as FFT. Without them, in DIRECT the two
    /// went to the plugin only: the toolbar showed the plugin's answer while the
    /// window's own receiver kept running at its saved 30 fps / speed 30, and
    /// nothing was written to receiver.json (2026-10-06).
    var onFps: ((Int) -> Bool)?
    /// STEP on the same terms. It was the one toolbar control still going to
    /// the plugin's port alone: a pick in Solo changed the *plugin's* step,
    /// the menu showed the plugin's ladder and value, and the receiver in this
    /// window kept the step it had — "STEP 9 kHz" under the readout beside a
    /// menu reading 1 kHz (user, 2026-11-15).
    var onStep: ((Int) -> Bool)?
    /// The steps worth offering in the mode this window's receiver is in.
    var stepChoices: (() -> [Int])?
    var onSmooth: ((Int) -> Bool)?
    /// Display settings go through the window's own receiver's config when it
    /// has one, so a later save of that config cannot write back stale values
    /// (MIN / MAX / zoom were being lost that way). nil: load, edit, save.
    var commitDisplay: ((_ edit: (inout RadioConfig) -> Void) -> Void)?
    /// A line of the IQ dropdown. Returns true when the bundle's own receiver
    /// took it.
    var onIqChoice: ((IqChoice) -> Bool)?
    lazy var srcAudioPad: TogglePad = TogglePad("AUDIO", font: mono(13), momentary: false) {
        [weak self] in self?.onAudioToggle?()
    }
    var onImportPresets: (() -> Void)?
    lazy var importPad: TogglePad = TogglePad("IMPORT", font: mono(13), momentary: true) {
        [weak self] in self?.onImportPresets?()
    }
    var onNrToggle: (() -> Void)?
    var onLevelToggle: (() -> Void)?
    var onCenterToggle: (() -> Void)?
    /// SDR++'s centre-tuning switch, in the place SDR++ puts it: against the
    /// right of the readout, drawn as the same crosshair.
    lazy var centerPad: CrosshairPad = CrosshairPad {
        [weak self] in self?.onCenterToggle?()
    }
    /// Shows and hides the left pane alone (presets and BAND JUMP). H still
    /// moves both sides.
    lazy var leftPanePad: SidebarPad = SidebarPad {
        [weak self] in self?.toggleLeftPane()
    }
    lazy var nrPad: TogglePad = TogglePad("NR", font: mono(13), momentary: false) {
        [weak self] in self?.onNrToggle?()
    }
    lazy var levelPad: TogglePad = TogglePad("LVL", font: mono(13), momentary: false) {
        [weak self] in self?.onLevelToggle?()
    }
    lazy var srcPad: TogglePad = TogglePad("DIRECT", font: mono(13), momentary: false) {
        [weak self] in self?.onSourceToggle?()
    }
    let srcLabel = label("via plugin", mono(13), P.faint)
#endif
    private let zoomSlider = NSSlider()
    private let wfSlider = NSSlider()
    private let wfLabel = label("--", mono(14), P.dim)
    private let maxSlider = NSSlider()
    private let minSlider = NSSlider()
    private let zoomLabel = label("1×", mono(14), P.dim)
    private var stepValues: [Int] = []
    private let muteLabel = label("", mono(18, .medium), P.warn)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = P.bg.cgColor
        nBar.tint = P.blue
        sBar.tint = P.accent
        // The scales the two values are actually mapped onto below: S is dBFS
        // over -100..-10, N is signal-to-noise in dB over 0..60. Written here
        // beside the tints so the labels and the mapping cannot drift apart.
        sBar.ticks = [(0, "-100"), (2.0 / 9, "-80"), (4.0 / 9, "-60"),
                      (6.0 / 9, "-40"), (8.0 / 9, "-20")]
        nBar.ticks = [(0, "0"), (0.25, "15"), (0.5, "30"), (0.75, "45"), (1, "60")]
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        // top bar
        let top = panelView()
        // The bar the layout asked for: what the receiver is, how wide its IQ is,
        // how hard it is decimating, whether the sink is losing buffers, and
        // where the audio goes — the questions you ask when something sounds
        // wrong, answered without opening a log.
        func sep() -> NSView { label("|", mono(15), P.line) }
        var topViews: [NSView] = [
            sourceTag, linkLabel, deviceLabel,
            sep(), iqTag, iqLabel,
            sep(), audioTag, outLabel, dropsLabel,
            NSView(),
            label("JST", mono(17), P.faint), clockJST,
            label("UTC", mono(17), P.faint), clockUTC,
        ]
#if STANDALONE
        // First in the bar, above the pane it moves: the bar spans the window,
        // so the switch is still there to bring the pane back.
        leftPanePad.toolTip = "Show / hide the preset pane"
        leftPanePad.isOn = true
        topViews.insert(leftPanePad, at: 0)
#endif
        let topRow = NSStackView(views: topViews)
        topRow.orientation = .horizontal
        topRow.spacing = S(8)
        topRow.alignment = .centerY
        // Let the status text give way when the window is narrowed. Every label
        // here defends its full width by default, and their sum became the
        // window's minimum — the window could not be resized at all, measured
        // pinned at 1930 px wide. These are status readouts: truncating one is
        // a far smaller loss than a window that will not move.
        for v in [linkLabel, deviceLabel, iqLabel, dropsLabel, outLabel, stationLabel] {
            v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            v.lineBreakMode = .byTruncatingTail
            v.cell?.usesSingleLineMode = true
        }
        for (views, tip) in [
            ([sourceTag, linkLabel, deviceLabel],
             "Where the IQ comes from: the server's address and what it serves, or USB. Shown in the warning colour while the link is down."),
            ([iqTag, iqLabel],
             "The IQ rate the receiver works at, and the device's rate it is decimated from."),
            ([audioTag, outLabel, dropsLabel],
             "Where the sound goes, and how many times the output has run dry since launch."),
        ] as [([NSView], String)] {
            for v in views { v.toolTip = tip }
        }
        embed(topRow, in: top, inset: S(12))

        // frequency header
        let header = panelView(NSColor(red: 0.082, green: 0.086, blue: 0.102, alpha: 1))
        // Recentring follows the CTR switch: on, the receiver moves so the new
        // frequency lands in the middle; off, only the offset inside the window
        // moves and the spectrum stays where it was put. The switch is Solo's:
        // the plugin's control server has no notion of recentring.
#if STANDALONE
        freqView.onTune = { [weak self] hz in
            Receiver.tune(hz: Int(hz), recenter: self?.centerPad.isOn ?? false)
        }
#else
        freqView.onTune = { hz in Receiver.tune(hz: Int(hz)) }
#endif
        freqView.translatesAutoresizingMaskIntoConstraints = false
        // FreqView derives its digit height from its own bounds, so this one
        // constant sizes the whole readout.
        freqView.heightAnchor.constraint(equalToConstant: UI.H(96)).isActive = true
        stereoBadge.isHidden = true
        stereoBadge.translatesAutoresizingMaskIntoConstraints = false
#if STANDALONE
        centerPad.toolTip = "Centre tuning: keep the tuned frequency in the middle"
        let freqRow = NSStackView(views: [freqView, centerPad, modeChip, stereoBadge])
#else
        // The plugin's control server has no notion of recentring, so the
        // switch would be a light that does nothing on the front-end.
        let freqRow = NSStackView(views: [freqView, modeChip, stereoBadge])
#endif
        freqRow.orientation = .horizontal; freqRow.alignment = .centerY; freqRow.spacing = S(10)
        let meters = NSStackView(views: [meterRow("S", sBar, sNum), meterRow("N", nBar, nNum)])
        meters.orientation = .vertical; meters.spacing = S(6); meters.alignment = .leading
        let detail = NSStackView(views: [
            label("BW", mono(17), P.faint), bwLabel,
            label("STEP", mono(17), P.faint), stepLabel,
        ])
        detail.orientation = .horizontal; detail.spacing = S(6); detail.alignment = .firstBaseline
        detail.setCustomSpacing(S(18), after: bwLabel)
        bwLabel.toolTip = "Click to change the bandwidth"
        stepLabel.toolTip = "Click to change the tuning step"
        bwLabel.choices = { [weak self] in
            guard let self, let c = Receiver.bandwidthChoices(mode: self.currentMode) else { return [] }
            let now = Int(self.currentBandwidthHz)
            return c.values.map { hz in
                (formatStep(Double(hz)), hz == now, {
                    Receiver.options(set: c.key, value: String(hz)) { [weak self] _ in self?.refresh() }
                })
            }
        }
        stepLabel.choices = { [weak self] in
            guard let self else { return [] }
            return self.stepValues.map { hz in
                (formatStep(Double(hz)), hz == self.currentStepHz, { [weak self] in
                    guard let self else { return }
#if STANDALONE
                    if let set = self.onStep, set(hz) { return }
#endif
                    Receiver.step(hz: hz) { step, values in self.adoptStep(step, values) }
                })
            }
        }
        let left = NSStackView(views: [stationLabel, freqRow, detail])
        left.orientation = .vertical; left.alignment = .leading; left.spacing = S(4)
        // A spacer between them again, now that the meter has a ceiling: what
        // is left over after both have taken their width goes here rather than
        // stretching the meter across the window.
        let headerRow = NSStackView(views: [left, NSView(), meters])
        headerRow.orientation = .horizontal; headerRow.alignment = .centerY; headerRow.spacing = S(24)
        left.setContentHuggingPriority(.required, for: .horizontal)
        // The readout used to start a third of the way in, behind three dim
        // zeros. With those gone it sits against the panel edge, which reads as
        // crowded — the indent gives the whole left block, name and all, the
        // margin the zeros used to provide.
        headerRow.edgeInsets = NSEdgeInsets(top: 0, left: S(16), bottom: 0, right: 0)
        embed(headerRow, in: header, inset: S(14))

        // bottom transport
        let bottom = panelView()
        let f = mono(16)
        let volDown = TogglePad("VOL −", font: f, momentary: true) { Receiver.volume(delta: -3) }
        let volUp   = TogglePad("VOL +", font: f, momentary: true) { Receiver.volume(delta: 3) }
        let prev    = TogglePad("◀ PRESET", font: f, momentary: true) { Receiver.preset(step: -1) }
        let next    = TogglePad("PRESET ▶", font: f, momentary: true) { Receiver.preset(step: 1) }
        let down    = TogglePad("− TUNE", font: f, momentary: true) { [weak self] in self?.tuneStep(-1) }
        let up      = TogglePad("TUNE +", font: f, momentary: true) { [weak self] in self?.tuneStep(1) }
        mutePad  = TogglePad("MUTE", font: f, onColor: P.warn) { Receiver.toggleMute() }
        powerPad = TogglePad("POWER", font: f) { Receiver.togglePower() }
        modePads = ["WFM", "NFM", "AM", "USB", "LSB", "CW"].map { name in
            let m = MODE_NAMES.firstIndex(of: name) ?? 1
            return TogglePad(name, font: f) { Receiver.mode(m) }
        }
        let modeRow = NSStackView(views: modePads)
        modeRow.orientation = .horizontal; modeRow.spacing = S(2)
        volBar.onSet = { level in Receiver.volume(level: level) }
        volBar.translatesAutoresizingMaskIntoConstraints = false
        let bottomRow = NSStackView(views: [prev, next, down, up, modeRow, NSView(),
                                            volDown, volBar, volUp, volLabel, mutePad, powerPad])
        bottomRow.orientation = .horizontal; bottomRow.spacing = S(4); bottomRow.alignment = .centerY
        // The volume bar gives way before the buttons do: a shorter bar is
        // still a usable volume control, a clipped button is not.
        volBar.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        volBar.widthAnchor.constraint(greaterThanOrEqualToConstant: S(90)).isActive = true
        // Measured at 1162 px once the toolbar was dealt with, which then set
        // the minimum on its own. The percentage readout gives before the
        // buttons do; a clipped button is not a button.
        volLabel.setContentCompressionResistancePriority(.init(2), for: .horizontal)
        volLabel.lineBreakMode = .byTruncatingTail
        // As wide as "100%" whatever it reads. Sized to its text, the label
        // changed width at 9 → 10 and 99 → 100, and everything to its left in
        // this row — VOL −, the bar, VOL + — moved under the pointer that was
        // clicking it. Below required, so it still gives before the buttons.
        volLabel.alignment = .right
        let volLabelWidth = volLabel.widthAnchor.constraint(equalToConstant: ceil(
            ("100%" as NSString).size(withAttributes: [.font: volLabel.font as Any]).width) + 4)
        volLabelWidth.priority = .init(251)
        volLabelWidth.isActive = true
        embed(bottomRow, in: bottom, inset: S(12))

        // display toolbar, between the header and the spectrum
        let bar = panelView(P.sunken)
        // 65536 is what SDR++ runs here — worth 12 dB of noise floor against
        // 4096. The plugin used to stop at 4096; since 2026-10-08 it paces its
        // JS transform (fft.ts processPaced) and takes the same ladder.
        fftPop.addItems(withTitles: ["256", "512", "1024", "2048", "4096",
                                     "8192", "16384", "32768", "65536"])
        fftPop.font = mono(16)
        fftPop.target = ButtonBox.shared
        fftPop.action = #selector(ButtonBox.fire(_:))
        ButtonBox.shared.actions[ObjectIdentifier(fftPop)] = { [weak self] in
            guard let self, let t = self.fftPop.titleOfSelectedItem, let v = Int(t) else { return }
#if STANDALONE
            if let set = self.onFftSize, set(v) { return }   // handled by the direct path
#endif
            Receiver.spectrum(fft: v) { size, rate, avg in self.adoptSpectrum(size, rate, avg) }
        }
        iqPop.font = mono(16)
        iqPop.target = ButtonBox.shared
        iqPop.action = #selector(ButtonBox.fire(_:))
        iqPop.menu?.delegate = iqMenuWatch
        ButtonBox.shared.actions[ObjectIdentifier(iqPop)] = { [weak self] in
            guard let self, let item = self.iqPop.selectedItem else { return }
            let picked = self.iqPop.indexOfSelectedItem
            if picked >= 0, picked < self.iqLadder.count {
                self.iqPending = (self.iqLadder[picked].rateHz, Date().addingTimeInterval(5))
            }
#if STANDALONE
            let i = self.iqPop.indexOfSelectedItem
            if i >= 0, i < self.iqLadder.count, let set = self.onIqChoice, set(self.iqLadder[i]) { return }
#endif
            // The plugin's receiver: its `/iq`, by the offset the item carries.
            Receiver.iq(offset: item.tag)
        }
        fpsPop.addItems(withTitles: ["5", "10", "16", "24", "30", "60"])
        fpsPop.font = mono(16)
        fpsPop.target = ButtonBox.shared
        fpsPop.action = #selector(ButtonBox.fire(_:))
        ButtonBox.shared.actions[ObjectIdentifier(fpsPop)] = { [weak self] in
            guard let self, let t = self.fpsPop.titleOfSelectedItem, let v = Int(t) else { return }
#if STANDALONE
            if let set = self.onFps, set(v) { return }   // handled by the direct path
#endif
            Receiver.spectrum(fps: v) { size, rate, avg in self.adoptSpectrum(size, rate, avg) }
        }
        holdPad = TogglePad("HOLD", font: mono(16), onColor: P.warn) { [weak self] in
            guard let self else { return }
            self.spectrum.holdEnabled.toggle()
            self.holdPad.isOn = self.spectrum.holdEnabled
        }
        // Smoothing as a number you can type, with ±1 steps — the ladder of
        // preset values was too coarse to find the point where the noise
        // settles without smearing a signal. Same shape SDR++ uses.
        smoothField.font = mono(16)
        smoothField.alignment = .right
        smoothField.isBezeled = true
        smoothField.drawsBackground = true
        smoothField.translatesAutoresizingMaskIntoConstraints = false
        smoothField.widthAnchor.constraint(equalToConstant: S(62)).isActive = true
        smoothField.target = ButtonBox.shared
        smoothField.action = #selector(ButtonBox.fire(_:))
        ButtonBox.shared.actions[ObjectIdentifier(smoothField)] = { [weak self] in
            guard let self, let v = Int(self.smoothField.stringValue) else { return }
            // Only a value that differs from the one in force. A field sends
            // its action when it loses the focus as well as on Return, and at
            // launch AppKit focuses this one — the first text field — before
            // the receiver's value has been seeded into it. Dropping that focus
            // then "committed" the placeholder 30 over whatever had been saved,
            // on every launch (user, 2026-11-15: the setting did not stick).
            guard v != self.smoothSpeed else { return }
#if STANDALONE
            if let set = self.onSmooth, set(v) { self.smoothStepper.integerValue = v; return }
#endif
            Receiver.spectrum(smooth: v) { s, r, a in self.adoptSpectrum(s, r, a) }
        }
        smoothStepper.minValue = 1
        smoothStepper.maxValue = 1000
        smoothStepper.increment = 1
        smoothStepper.integerValue = smoothSpeed
        smoothStepper.valueWraps = false
        smoothStepper.target = ButtonBox.shared
        smoothStepper.action = #selector(ButtonBox.fire(_:))
        ButtonBox.shared.actions[ObjectIdentifier(smoothStepper)] = { [weak self] in
            guard let self else { return }
            let v = self.smoothStepper.integerValue
#if STANDALONE
            if let set = self.onSmooth, set(v) { self.smoothField.stringValue = String(v); return }
#endif
            Receiver.spectrum(smooth: v) { s, r, a in
                self.adoptSpectrum(s, r, a)
            }
        }

        // Built as a list rather than a literal, so the standalone-only
        // controls below can be appended under a compile-time branch.
        let barItems: [NSView] = [
            label("IQ", mono(14), P.faint), iqPop,
            label("FFT", mono(14), P.faint), fftPop,
            label("RATE", mono(14), P.faint), fpsPop, label("fps", mono(14), P.faint),
            label("SMOOTH", mono(14), P.faint), smoothField, smoothStepper, avgLabel,
            holdPad,
            NSView(),
            dbLabel,
        ]
        let barRow = NSStackView(views: barItems)
#if STANDALONE
        // The receiver controls exist only in the standalone build. Deck RX is
        // a front-end onto the plugin's receiver and has nothing to point them
        // at; showing dead buttons would be worse than not having them.
        for v in [srcPad, srcAudioPad, nrPad, levelPad, importPad] { barRow.addArrangedSubview(v) }
        barRow.addArrangedSubview(srcLabel)
#endif
        barRow.orientation = .horizontal
        barRow.spacing = S(4)
        // A pop-up's or a stepper's box is the size of its control size, not of
        // its font: at min they stood as tall as at max around smaller text.
        for c in [iqPop, fftPop, fpsPop, smoothField, smoothStepper] as [NSControl] {
            c.controlSize = controlSizeForScale()
        }
        barRow.alignment = .centerY
        // Same for the display toolbar: the source label carries an error
        // message that can be arbitrarily long.
#if STANDALONE
        srcLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        srcLabel.lineBreakMode = .byTruncatingTail
        srcLabel.cell?.usesSingleLineMode = true
#endif
        dbLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        // Measured: this row wanted 1106 px and, with the 606 px of fixed
        // panels beside it, set the window's whole minimum. The captions are
        // the give: a popup has to stay legible, the word in front of it does
        // not. avgLabel is a derived readout and goes first.
        avgLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        for v in barRow.arrangedSubviews {
            guard let t = v as? NSTextField, !t.isEditable else { continue }
            t.setContentCompressionResistancePriority(.init(2), for: .horizontal)
            t.lineBreakMode = .byTruncatingTail
            t.cell?.usesSingleLineMode = true
        }
        // The two derived readouts leave a narrow window whole rather than
        // stay as "MAX…": the first says what the sliders say, the second what
        // the SMOOTH field does.
        for (v, p) in [(dbLabel, 800), (avgLabel, 900)] as [(NSTextField, Float)] {
            v.setContentCompressionResistancePriority(.init(740), for: .horizontal)
            barRow.setVisibilityPriority(.init(p), for: v)
        }
        barRow.setClippingResistancePriority(.init(730), for: .horizontal)
        embed(barRow, in: bar, inset: S(12))

        // Zoom and the dB window as continuous vertical sliders down the right
        // edge, the way SDR++ presents them: these are the three you ride while
        // watching the waterfall, so they want a handle rather than a menu.
        let rail = panelView(P.panel)
        // Seeded from the saved display settings, not from the view's defaults:
        // these are ridden constantly and used to be rebuilt from scratch on
        // every launch.
        let saved = RadioConfig.load()
        spectrum.dbFloor = Float(saved.spectrumDbFloor)
        spectrum.dbCeil = Float(saved.spectrumDbCeil)
        spectrum.zoom = saved.spectrumZoom
        spectrum.wfTargetSeconds = saved.waterfallSeconds
        // Enough to place the presets on a scale straight away, before a frame
        // and before the status feed — the last frequency and the last IQ
        // width the receiver reported.
        spectrum.idleCenterHz = saved.frequencyHz
        spectrum.idleSpanHz = saved.spectrumSpanHz
        zoomSlider.minValue = 0; zoomSlider.maxValue = 5
        zoomSlider.doubleValue = max(0, min(5, log2(saved.spectrumZoom)))
        // Waterfall depth in seconds. The scale is log so the short end, where
        // a few seconds either way is the whole picture, gets as much travel as
        // the long end where it is a rounding error.
        wfSlider.minValue = log(5.0); wfSlider.maxValue = log(600.0)
        wfSlider.doubleValue = max(wfSlider.minValue, min(wfSlider.maxValue, log(spectrum.wfTargetSeconds)))
        // Both travel the whole 0 .. -160 dB, as SDR++'s MAX / MIN do
        // (main_window.cpp VSliderFloat(&fftMax / &fftMin, 0.0, -160.0)), kept
        // 10 dB apart by the handlers. Split at -60 until 2026-10-06, which
        // stopped the window narrowing anywhere but around -60.
        maxSlider.minValue = -160; maxSlider.maxValue = 0; maxSlider.doubleValue = Double(spectrum.dbCeil)
        minSlider.minValue = -160; minSlider.maxValue = 0; minSlider.doubleValue = Double(spectrum.dbFloor)
        for sl in [zoomSlider, wfSlider, maxSlider, minSlider] {
            sl.isVertical = true
            sl.controlSize = controlSizeForScale()
            sl.target = ButtonBox.shared
            sl.action = #selector(ButtonBox.fire(_:))
            sl.translatesAutoresizingMaskIntoConstraints = false
            // A vertical NSSlider's intrinsic height is tiny; without this the
            // three of them collapse into a stack of dots at one end of the rail.
            sl.heightAnchor.constraint(greaterThanOrEqualToConstant: S(120)).isActive = true
            sl.setContentHuggingPriority(.defaultLow, for: .vertical)
        }
        ButtonBox.shared.actions[ObjectIdentifier(zoomSlider)] = { [weak self] in
            guard let self else { return }
            self.spectrum.zoom = pow(2, self.zoomSlider.doubleValue)
            self.zoomLabel.stringValue = String(format: "%.0f×", pow(2, self.zoomSlider.doubleValue))
            self.saveDisplaySoon()
        }
        ButtonBox.shared.actions[ObjectIdentifier(wfSlider)] = { [weak self] in
            guard let self else { return }
            self.spectrum.wfTargetSeconds = exp(self.wfSlider.doubleValue)
            self.syncWaterfallSpan()
            self.saveDisplaySoon()
        }
        ButtonBox.shared.actions[ObjectIdentifier(maxSlider)] = { [weak self] in
            guard let self else { return }
            // Keep at least 10 dB of window: a collapsed range paints a flat
            // block and looks like a dead receiver.
            self.spectrum.dbCeil = Float(max(self.maxSlider.doubleValue, Double(self.spectrum.dbFloor) + 10))
            self.syncRange()
            self.saveDisplaySoon()
        }
        ButtonBox.shared.actions[ObjectIdentifier(minSlider)] = { [weak self] in
            guard let self else { return }
            self.spectrum.dbFloor = Float(min(self.minSlider.doubleValue, Double(self.spectrum.dbCeil) - 10))
            self.syncRange()
            self.saveDisplaySoon()
        }
        // MAX above MIN, because the axis they act on runs that way: the dB
        // scale down the left of the trace has the ceiling at the top and the
        // floor at the bottom. With MIN on top the pair moved against the
        // numbers beside it — pushing up the upper handle pulled the bottom of
        // the window, which reads as a control wired backwards.
        let railStack = NSStackView(views: [
            label("ZOOM", mono(13), P.faint), zoomSlider, zoomLabel,
            label("MAX", mono(13), P.faint), maxSlider,
            label("MIN", mono(13), P.faint), minSlider,
            label("TIME", mono(13), P.faint), wfSlider, wfLabel,
        ])
        railStack.orientation = .vertical
        railStack.alignment = .centerX
        railStack.spacing = S(4)
        railStack.distribution = .fill
        // Say what the sliders are actually set to, before anyone touches one.
        syncRange()
        zoomLabel.stringValue = String(format: "%.0f×", pow(2, zoomSlider.doubleValue))
        syncWaterfallSpan()
        railStack.translatesAutoresizingMaskIntoConstraints = false
        rail.addSubview(railStack)
        NSLayoutConstraint.activate([
            railStack.topAnchor.constraint(equalTo: rail.topAnchor, constant: S(8)),
            railStack.bottomAnchor.constraint(equalTo: rail.bottomAnchor, constant: -S(8)),
            railStack.centerXAnchor.constraint(equalTo: rail.centerXAnchor),
        ])

        // Band shortcuts. Scrolling a store that runs from medium wave to FM to
        // reach the next band is the motion this removes.
        let bandGrid = NSGridView()
        bandGrid.rowSpacing = S(3)
        bandGrid.columnSpacing = S(3)
        bandGrid.translatesAutoresizingMaskIntoConstraints = false
        let pads = Receiver.bands.map { b in
            TogglePad(b.name, font: mono(14), momentary: true) { Receiver.jump(to: b) }
        }
        bandGrid.addRow(with: Array(pads[0..<4]))
        bandGrid.addRow(with: Array(pads[4...]) + [NSView()])
        let bandTitle = label("BAND JUMP", mono(13), P.faint)
        bandTitle.translatesAutoresizingMaskIntoConstraints = false
        bandBar.addSubview(bandTitle)
        bandBar.addSubview(bandGrid)
        NSLayoutConstraint.activate([
            bandTitle.topAnchor.constraint(equalTo: bandBar.topAnchor, constant: S(6)),
            bandTitle.leadingAnchor.constraint(equalTo: bandBar.leadingAnchor, constant: S(10)),
            bandGrid.topAnchor.constraint(equalTo: bandTitle.bottomAnchor, constant: S(4)),
            bandGrid.leadingAnchor.constraint(equalTo: bandBar.leadingAnchor, constant: S(10)),
            // The panel's height comes from what is in it. It used to be a flat
            // 76 pt, which the heading plus two rows of pads overran: the second
            // row hung past the bottom of its own panel and sat against the
            // transport bar, so the whole left column read as pushed down into
            // the edge of the window. A constant cannot be right here anyway —
            // the pads carry a scaled font, so the content is a different height
            // at each of the three display scales.
            bandGrid.bottomAnchor.constraint(equalTo: bandBar.bottomAnchor, constant: -S(10)),
        ])

        // The rail is added after the options pane so it sits above it: hiding
        // the pane (H) slides it right, under the rail, instead of over it.
        for (n, v) in [("top", top), ("header", header), ("bottom", bottom),
                       ("presetList", presetList), ("spectrum", spectrum), ("bar", bar),
                       ("options", options), ("rail", rail), ("bandBar", bandBar)] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
            debugPanelRefs.append((n, v))
        }
        presetLeadingC = presetList.leadingAnchor.constraint(equalTo: leadingAnchor)
        bandBarLeadingC = bandBar.leadingAnchor.constraint(equalTo: leadingAnchor)
        optionsTrailingC = options.trailingAnchor.constraint(equalTo: rail.leadingAnchor)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: topAnchor),
            top.leadingAnchor.constraint(equalTo: leadingAnchor),
            top.trailingAnchor.constraint(equalTo: trailingAnchor),

            top.heightAnchor.constraint(equalToConstant: S(58)),

            presetList.topAnchor.constraint(equalTo: top.bottomAnchor),
            presetLeadingC,
            presetList.widthAnchor.constraint(equalToConstant: S(PresetList.paneWidth)),
            presetList.bottomAnchor.constraint(equalTo: bandBar.topAnchor),

            bandBarLeadingC,
            bandBar.widthAnchor.constraint(equalTo: presetList.widthAnchor),
            bandBar.bottomAnchor.constraint(equalTo: bottom.topAnchor),

            header.topAnchor.constraint(equalTo: top.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: presetList.trailingAnchor),
            header.trailingAnchor.constraint(equalTo: rail.leadingAnchor),
            // Tall enough for the 68 pt readout plus the station line above it
            // and the BW / STEP line below; at 118 the last line was clipped.
            header.heightAnchor.constraint(equalToConstant: UI.H(168)),

            bar.topAnchor.constraint(equalTo: header.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: presetList.trailingAnchor),
            // Over the options pane as well: short of it, the bar ran out of
            // room and cut its own text beside an empty strip.
            bar.trailingAnchor.constraint(equalTo: rail.leadingAnchor),
            bar.heightAnchor.constraint(equalToConstant: S(50)),

            spectrum.topAnchor.constraint(equalTo: bar.bottomAnchor),
            spectrum.leadingAnchor.constraint(equalTo: presetList.trailingAnchor),
            spectrum.trailingAnchor.constraint(equalTo: options.leadingAnchor),

            options.topAnchor.constraint(equalTo: bar.bottomAnchor),
            optionsTrailingC,
            options.bottomAnchor.constraint(equalTo: bottom.topAnchor),
            options.widthAnchor.constraint(equalToConstant: S(228)),

            rail.topAnchor.constraint(equalTo: top.bottomAnchor),
            rail.trailingAnchor.constraint(equalTo: trailingAnchor),
            rail.bottomAnchor.constraint(equalTo: bottom.topAnchor),
            rail.widthAnchor.constraint(equalToConstant: S(72)),
            spectrum.bottomAnchor.constraint(equalTo: bottom.topAnchor),

            bottom.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottom.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottom.heightAnchor.constraint(equalToConstant: S(64)),
        ])

        // Mode first, then frequency — the order the dial's preset cycle uses.
        // Sending the frequency alone put the receiver on an FM channel while
        // still demodulating AM, which is silence.
        // `recenter`: a preset is "take me to this station", so the window
        // arrives with the receiver. Answered inside the IQ window instead —
        // which is what the two presets either side of the centre would get —
        // the spectrum stays parked and only the marker moves, so switching
        // presets looked like a display that followed some of them and not
        // others. The iPad already asked for this; the Mac lost it by routing
        // through the same call the digits and the trace click use.
        presetList.onPick = { p in
            Receiver.mode(p.mode)
            Receiver.tune(hz: Int(p.freq), recenter: true)
            p.selectAntenna()
        }
        // Add what is tuned, named from the station line when the database
        // knows the frequency — the same rule the iPad uses, so a station
        // added on either device gets the same name.
        presetList.onAdd = { [weak self] in
            guard let self, self.currentFreqHz > 0 else { return }
            let name = self.currentStation.isEmpty
                ? String(format: "%.0f kHz", self.currentFreqHz / 1000) : self.currentStation
            try? PresetStore.add(name: name, frequency: self.currentFreqHz, mode: self.currentMode,
                                 bandwidth: self.bandwidthForPreset(mode: self.currentMode))
            self.presetsChanged()
        }
        presetList.onEdit = { [weak self] p in self?.editPreset(p) }
        // Label stations on the trace. The names come from the receiver's own
        // JP DB lookup rather than from the preset text, so a label on the
        // spectrum reads the same as the station line above the frequency.
        Receiver.stations { [weak self] list in self?.spectrum.markers = list; self?.spectrum.needsDisplay = true }
    }

    /// What a preset records for its mode: the receiver's own bandwidth when
    /// the status carries one for that mode, else the config's default — the
    /// same 9 kHz / 200 kHz the receiver itself starts from.
    private func bandwidthForPreset(mode: Int) -> Double {
        if mode == currentMode, currentBandwidthHz > 0 { return currentBandwidthHz }
        return RadioConfig().bandwidth(for: mode)
    }

    /// The list and the labels on the trace both come from the store, so a
    /// change to it is answered in both places at once.
    private func presetsChanged() {
        presetList.reload()
        presetList.markCurrent(freqHz: currentFreqHz)
        Receiver.stations { [weak self] list in self?.spectrum.markers = list; self?.spectrum.needsDisplay = true }
    }

    /// One sheet for everything Edit can do to a row: rename, move it, change
    /// its mode, or delete it — the iPad's long-press dialog and its swipe to
    /// delete, in the one place a Mac puts such things.
    private func editPreset(_ p: Receiver.Preset) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Edit preset"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        let nameField = NSTextField(string: p.name)
        let khzField = NSTextField(string: formatKHz(p.freq))
        let modeField = NSTextField(string: p.mode < MODE_NAMES.count ? MODE_NAMES[p.mode] : "WFM")
        modeField.placeholderString = MODE_NAMES.joined(separator: " / ")
        // The antenna selector input this station switches to
        // (docs/antenna-selector.md): only with a selector configured, and only
        // at 30 MHz and up, where the selector is in the signal path. Item n
        // is ANT n; item 0 is the default.
        let (antHosts, antDefault) = AntennaSelector.configured()
        let showAntenna = !antHosts.isEmpty && p.freq >= AntennaSelector.minHz
        let antPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        antPopup.addItems(withTitles: [antDefault > 0 ? "Default (ANT \(antDefault))" : "Default (no switch)",
                                       "ANT 1", "ANT 2", "ANT 3", "ANT 4"])
        antPopup.selectItem(at: AntennaSelector.valid(p.antenna) ?? 0)
        var rows: [[NSView]] = [
            [label("Name", mono(12), P.dim), nameField],
            [label("kHz", mono(12), P.dim), khzField],
            [label("Mode", mono(12), P.dim), modeField],
        ]
        if showAntenna { rows.append([label("Antenna", mono(12), P.dim), antPopup]) }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 6
        grid.columnSpacing = 8
        grid.column(at: 1).width = 240
        grid.frame = NSRect(x: 0, y: 0, width: 300, height: showAntenna ? 122 : 90)
        alert.accessoryView = grid
        alert.window.initialFirstResponder = nameField
        // The store keeps a bandwidth per entry; a rename must not reset it to
        // whatever the receiver happens to be on. A stored 0 is not a
        // bandwidth, though — an entry written before the status carried one.
        let stored = PresetStore.load().values.compactMap { $0[p.name] }.first?.bandwidth ?? 0
        let kept: Double? = stored > 0 ? stored : nil
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
                let khz = Double(khzField.stringValue) ?? (p.freq / 1000)
                let mode = MODE_NAMES.firstIndex(of: modeField.stringValue.uppercased()) ?? p.mode
                // Row not shown: the entry keeps what it had.
                let antenna = showAntenna ? AntennaSelector.valid(antPopup.indexOfSelectedItem) : p.antenna
                try? PresetStore.update(oldName: p.name, name: name.isEmpty ? p.name : name,
                                        frequency: khz * 1000, mode: mode,
                                        bandwidth: mode == p.mode ? (kept ?? self.bandwidthForPreset(mode: mode))
                                                                  : self.bandwidthForPreset(mode: mode),
                                        antenna: antenna)
                // The station being listened to: its new antenna applies now,
                // not at the next time it is chosen.
                if (khz * 1000).rounded() == self.currentFreqHz.rounded() {
                    AntennaSelector.shared.reapply(freqHz: self.currentFreqHz, mode: self.currentMode)
                }
            case .alertSecondButtonReturn:
                try? PresetStore.remove(name: p.name)
            default:
                return
            }
            self.presetsChanged()
        }
    }

    private var smoothSpeed = 30
    private var currentStepHz = 0
    private var currentFreqHz: Double = 0
    /// What Add writes: the last status the window drew. The list does not
    /// know the receiver, and this window already knows everything it needs.
    private var currentMode = 1
    private var currentStation = ""
    private var currentBandwidthHz: Double = 0

    /// Step the VFO, snapping onto the step's grid first when the receiver is
    /// off it. Japanese medium wave sits on multiples of 9 kHz, so a receiver
    /// parked on 960 kHz (left there by a coarser step) walks 969, 978, … and
    /// never lands on a station. A real radio snaps to the channel grid on the
    /// first press; this does the same, in the direction of travel.
    private func tuneStep(_ dir: Int) {
        let step = Double(currentStepHz)
        guard step > 0, currentFreqHz > 0 else { Receiver.tune(ticks: dir); return }
        let offGrid = currentFreqHz.truncatingRemainder(dividingBy: step) != 0
        if offGrid {
            let snapped = dir > 0 ? (currentFreqHz / step).rounded(.up) * step
                                  : (currentFreqHz / step).rounded(.down) * step
            Receiver.tune(hz: Int(snapped))
        } else {
            Receiver.tune(ticks: dir)
        }
    }

    /// Keep the ladder STEP's menu is opened from. It lives on the receiver (the
    /// deck's dial reads the same value) and is taken from what /step reports
    /// rather than from a list here that would drift.
    func adoptStep(_ stepHz: Int, _ values: [Int]) {
        if !values.isEmpty { stepValues = values }
        // A step the mode's ladder does not list (a band default, or one kept
        // from another mode) is still offered, so the menu can tick it.
        if stepHz > 0, !stepValues.contains(stepHz) { stepValues.append(stepHz) }
    }

    /// Render the controls from what the receiver reports, not from what we
    /// asked for: the endpoint clamps, and the deck's FFT dial can change these
    /// too.
    /// The IQ dropdown, from what the receiver reports it is running at. The
    /// ladder is the device's maximum halved per stage, so a device with a
    /// different maximum offers its own rates rather than a hard-coded list.
    ///
    /// The selection describes the receiver being *displayed*; changing it
    /// applies to the one this bundle *owns*. Those are the same receiver
    /// whenever Solo is in DIRECT, which is the case this control is for.
    ///
    /// `choices` is the owned receiver's own menu (IqChoice.list), which on
    /// the RTL-SDR's own sources is not a ladder at all; the plugin's is still
    /// rebuilt from the rate and stage.
    func adoptIqLadder(rateHz: Double, stage: Int, choices: [IqChoice] = []) {
        guard rateHz > 0, stage >= 0 else { return }
        let list = choices.isEmpty
            ? IqChoice.list(topRate: UInt32(rateHz * pow(2, Double(stage))), decimationStages: 4,
                            anyRate: false)
            : choices
        if list != iqLadder {
            iqLadder = list
            iqPop.removeAllItems()
            for c in list {
                iqPop.addItem(withTitle: String(format: "%gk", Double(c.rateHz) / 1000))
                iqPop.lastItem?.tag = Int(c.stage)
            }
        }
        // Not while the menu is open: reselecting under the pointer is how a
        // dropdown throws away the choice being made in it. Asked of the menu's
        // delegate: `highlightedItem` stays set after the menu closes, so this
        // guard used to hold for good once anything had been picked, and the
        // menu went on showing the pick rather than the rate in force
        // (2026-11-08: 2400k shown, 150k running).
        guard !iqMenuWatch.isOpen else { return }
        if let p = iqPending {
            if UInt32(rateHz) == p.rateHz || Date() > p.until { iqPending = nil } else { return }
        }
        // By the rate in force: on an RTL-SDR source several lines share stage 0.
        if let i = list.firstIndex(where: { Double($0.rateHz) == rateHz }), iqPop.indexOfSelectedItem != i {
            iqPop.selectItem(at: i)
        }
    }

    func adoptSpectrum(_ size: Int, _ rate: Int, _ speed: Int) {
        fftPop.selectItem(withTitle: String(size))
        fpsPop.selectItem(withTitle: String(rate))
        smoothSpeed = speed
        // SDR++'s units: the averaging window is 10 / speed seconds, so a
        // SMALLER number is smoother. The seconds sit next to the field so that
        // is not a riddle. Don't fight the user mid-edit.
        if window?.firstResponder !== smoothField.currentEditor() {
            smoothField.stringValue = String(speed)
        }
        smoothStepper.integerValue = speed
        avgLabel.stringValue = String(format: "(%.2fs)", 10.0 / Double(max(1, speed)))
    }

    /// Panels in layout order, for the debug dump. Captured at layout time —
    /// they are locals in the setup, not properties.
    private(set) var debugPanelRefs: [(String, NSView)] = []

    // MARK: side panes (H)
    // H slides the preset list off to the left and the options pane off to the
    // right, and back; the spectrum and the bars take the room. Moved by
    // position, not hidden, the way clip-search's H does it (RootView.layoutPane:
    // 0.18 s ease-out), so the panes keep their layout while out of sight.
    private var presetLeadingC: NSLayoutConstraint!
    private var bandBarLeadingC: NSLayoutConstraint!
    private var optionsTrailingC: NSLayoutConstraint!
    private(set) var leftPaneShown = true
    private(set) var rightPaneShown = true

    /// H: both out, or both back. With one side already put away by its own
    /// switch, H puts the other away too, and the next H brings back both.
    func toggleSidePanes() {
        let show = !(leftPaneShown || rightPaneShown)
        setSidePanes(left: show, right: show)
    }
    /// The left pane on its own — the switch at the left of the top bar.
    func toggleLeftPane() {
        setSidePanes(left: !leftPaneShown, right: rightPaneShown)
    }
    private func setSidePanes(left: Bool, right: Bool) {
        leftPaneShown = left
        rightPaneShown = right
#if STANDALONE
        leftPanePad.isOn = left
#endif
        let leftC = left ? 0 : -presetList.frame.width
        let rightC = right ? 0 : options.frame.width
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            presetLeadingC.animator().constant = leftC
            bandBarLeadingC.animator().constant = leftC
            optionsTrailingC.animator().constant = rightC
            layoutSubtreeIfNeeded()
        }
    }
    func debugPanels() -> [(String, NSView)] { debugPanelRefs }

    private var displaySaveTimer: Timer?
    /// Writes the display settings a beat after the last change. The sliders
    /// are continuous so the trace follows the drag, which would otherwise be
    /// a file write per mouse event.
    private func saveDisplaySoon() {
        displaySaveTimer?.invalidate()
        displaySaveTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            guard let self else { return }
            let edit: (inout RadioConfig) -> Void = { c in
                c.spectrumDbFloor = Double(self.spectrum.dbFloor)
                c.spectrumDbCeil = Double(self.spectrum.dbCeil)
                c.spectrumZoom = self.spectrum.zoom
                c.waterfallSeconds = self.spectrum.wfTargetSeconds
                if self.spectrum.idleSpanHz > 0 { c.spectrumSpanHz = self.spectrum.idleSpanHz }
                // Where the receiver was, so the waiting display places the presets
                // around it rather than around whatever the config was seeded with.
                if self.spectrum.idleCenterHz > 0 { c.frequencyHz = self.spectrum.idleCenterHz }
            }
#if STANDALONE
            if let commit = self.commitDisplay { commit(edit); return }
#endif
            var c = RadioConfig.load()
            edit(&c)
            c.save()
        }
    }

    private func syncRange() {
        // Named: "-101 / -31 dB" on its own did not say it was the MIN and MAX
        // sliders' window (user, 2026-11-15).
        dbLabel.stringValue = String(format: "MIN %.0f  MAX %.0f dB", spectrum.dbFloor, spectrum.dbCeil)
        spectrum.needsDisplay = true
    }

    /// Depth readout. Shown in seconds because that is what the user is asking
    /// for when they reach for this; a dash until enough frames have arrived to
    /// time the feed, rather than a made-up number from a nominal rate.
    func syncWaterfallSpan() {
        let secs = spectrum.wfSpanSeconds
        wfLabel.stringValue = secs > 0
            ? (secs < 60 ? String(format: "%.0fs", secs)
                         : String(format: "%.0fm%02ds", secs / 60, Int(secs) % 60))
            : "--"
    }

    private func meterRow(_ name: String, _ bar: SignalMeter, _ num: NSTextField) -> NSStackView {
        bar.translatesAutoresizingMaskIntoConstraints = false
        // Room for the bar and the scale under it.
        bar.heightAnchor.constraint(equalToConstant: S(30)).isActive = true
        // Wide enough to read a level off, bounded so it stays a meter. Letting
        // it take every spare point made it run the whole width of the header,
        // which reads as a progress bar rather than an instrument. It still
        // stretches into the space the readout leaves — the readout's width
        // changes with the frequency — but only up to the ceiling.
        bar.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        // A definite width rather than "whatever is spare". Left to stretch it
        // ran the whole header and read as a progress bar; left to hug, the
        // spacer took everything instead and the scale under it collapsed into
        // overlapping numbers. This is wide enough for five of them to breathe.
        let wide = bar.widthAnchor.constraint(equalToConstant: S(430))
        wide.priority = .defaultHigh
        wide.isActive = true
        bar.widthAnchor.constraint(greaterThanOrEqualToConstant: S(140)).isActive = true
        let row = NSStackView(views: [label(name, mono(18), P.faint), bar, num])
        row.orientation = .horizontal; row.spacing = S(8); row.alignment = .centerY
        return row
    }

    private func button(_ title: String, _ action: @escaping () -> Void) -> NSButton {
        let b = NSButton(title: title, target: ButtonBox.shared, action: #selector(ButtonBox.fire(_:)))
        b.bezelStyle = .rounded
        b.font = mono(16)
        ButtonBox.shared.actions[ObjectIdentifier(b)] = action
        return b
    }

    private func embed(_ inner: NSView, in outer: NSView, inset: CGFloat) {
        inner.translatesAutoresizingMaskIntoConstraints = false
        outer.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: outer.leadingAnchor, constant: inset),
            inner.trailingAnchor.constraint(equalTo: outer.trailingAnchor, constant: -inset),
            inner.centerYAnchor.constraint(equalTo: outer.centerYAnchor),
        ])
    }

    // MARK: refresh

    private static let jst: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone(identifier: "Asia/Tokyo"); return f
    }()
    private static let utc: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone(identifier: "UTC"); return f
    }()

    func refresh() {
        let now = Date()
        clockJST.stringValue = Self.jst.string(from: now)
        clockUTC.stringValue = Self.utc.string(from: now)

        let s = Receiver.status()
        let live = s.fresh && s.connected && s.enabled
        linkLabel.stringValue = s.fresh
            ? (s.connected ? (s.host.isEmpty ? "USB" : "\(s.host):\(s.port)") : "link down")
            : "receiver not running"
        linkLabel.textColor = s.fresh && s.connected ? P.dim : P.warn
        deviceLabel.stringValue = s.connected ? s.device : ""
        // "600k of 2400k" rather than "600k DEC 2": the stage is the power of
        // two the device rate is divided by, which nobody reads at a glance.
        iqLabel.stringValue = s.iqRateHz > 0
            ? String(format: "%.0fk of %.0fk", s.iqRateHz / 1000,
                     s.iqRateHz * pow(2, Double(s.decStage)) / 1000)
            : "—"
        adoptIqLadder(rateHz: s.iqRateHz, stage: s.decStage, choices: s.iqChoices)
        // Shown while the receiver runs, 0 included: with nothing at 0, "no
        // drops" and "the reading is gone" look the same, which is what was
        // asked to be put right on 2026-10-25. A non-zero count is the
        // audible-glitch signature, so it leaves the grey the moment it moves.
        dropsLabel.stringValue = s.iqRateHz > 0 ? "drops \(s.audioDrops)" : ""
        dropsLabel.textColor = s.audioDrops > 0 ? P.warn : P.faint
        switch s.audioSink {
        case "icecast":
            outLabel.stringValue = "Icecast"
            outLabel.textColor = P.accent
        case "off":
            outLabel.stringValue = "off"
            outLabel.textColor = P.dim
        default:
            // Empty is the system's default output, as the options panel says.
            outLabel.stringValue = s.audioDevice.isEmpty ? "system default" : s.audioDevice
            outLabel.textColor = P.dim
        }

        freqView.set(freqHz: s.freqHz)
        modeChip.stringValue = modeName(s.mode)
        if let on = s.stereoSwitch {
            // Solo's WFM: the badge stays up and is the switch. Red while the
            // pilot is locked, grey while stereo is allowed but not locked,
            // MONO while this station (or Options) keeps it mono.
            stereoBadge.isHidden = false
            stereoBadge.text = on ? "STEREO" : "MONO"
            stereoBadge.color = on && s.stereo ? stereoRed : P.faint
        } else {
            stereoBadge.isHidden = !s.stereo
            stereoBadge.text = "STEREO"
            stereoBadge.color = stereoRed
        }
        for (i, pad) in modePads.enumerated() {
            let name = ["WFM", "NFM", "AM", "USB", "LSB", "CW"][i]
            pad.isOn = (MODE_NAMES.firstIndex(of: name) ?? -1) == s.mode
        }
        mutePad.isOn = s.muted
        powerPad.isOn = s.enabled
        stationLabel.stringValue = s.station.isEmpty ? "—" : s.station

        sBar.value = live ? max(0, min(1, (s.rssiDbfs + 100) / 90)) : 0
        nBar.value = live ? max(0, min(1, s.snrDb / 60)) : 0
        sNum.stringValue = live ? String(format: "%.0f dBFS", s.rssiDbfs) : "—"
        nNum.stringValue = live ? String(format: "%.0f dB", s.snrDb) : "—"

        currentFreqHz = s.freqHz
        currentMode = s.mode
        currentStation = s.station
        currentBandwidthHz = s.bandwidthHz
        // Where the demodulator is, which is the middle of the window only
        // until something tunes inside it.
        spectrum.vfoHz = s.freqHz
        spectrum.bandwidthHz = s.bandwidthHz
        // Where the receiver is and how wide its window is, so the spectrum can
        // place the presets before the first frame arrives. The header already
        // says both; the panel below it used to sit blank anyway.
        if s.freqHz > 0, s.freqHz != spectrum.idleCenterHz {
            spectrum.idleCenterHz = s.freqHz
            saveDisplaySoon()
        }
        if s.iqRateHz > 0, s.iqRateHz != spectrum.idleSpanHz {
            spectrum.idleSpanHz = s.iqRateHz
            saveDisplaySoon()
        }
        // "▾" where a click opens a menu; a mode with no bandwidth setting
        // (NFM, DSB) shows the number alone.
        let bwPick = Receiver.bandwidthChoices(mode: s.mode) != nil ? " ▾" : ""
        bwLabel.stringValue = s.bandwidthHz > 0
            ? formatStep(s.bandwidthHz) + bwPick
            : "—"
#if STANDALONE
        // The ladder follows the mode, so it is asked for with the step.
        let stepLadder = stepChoices?() ?? stepValues
#else
        let stepLadder = stepValues
#endif
        if s.tuneStepHz > 0, Int(s.tuneStepHz) != currentStepHz || stepLadder != stepValues {
            currentStepHz = Int(s.tuneStepHz)
            adoptStep(currentStepHz, stepLadder)
        }
        stepLabel.stringValue = s.tuneStepHz > 0
            ? formatStep(s.tuneStepHz) + " ▾"
            : "—"

        volBar.level = s.volume
        volBar.muted = s.muted
        volLabel.stringValue = String(format: "%.0f%%", s.volume * 100)
        volLabel.textColor = s.muted ? P.warn : P.dim
        muteLabel.stringValue = ""
        presetList.markCurrent(freqHz: s.freqHz)
    }
}

/// NSButton needs a target/action pair; this keeps the closures alive without
/// one subclass per button.
final class ButtonBox: NSObject {
    static let shared = ButtonBox()
    var actions: [ObjectIdentifier: () -> Void] = [:]
    @objc func fire(_ sender: NSButton) { actions[ObjectIdentifier(sender)]?() }
}

/// Whether a menu is on screen. `NSMenu.highlightedItem` is not that: it keeps
/// the last line the pointer was on after the menu has closed.
final class MenuOpenWatch: NSObject, NSMenuDelegate {
    private(set) var isOpen = false
    func menuWillOpen(_ menu: NSMenu) { isOpen = true }
    func menuDidClose(_ menu: NSMenu) { isOpen = false }
}

/// A button that shows its state in its colour.
///
/// AppKit's stock button gives a system-tinted "on" that is nearly invisible on
/// a dark panel, so which demod mode is live, whether the output is muted and
/// whether the receiver is powered were all invisible until you read the state
/// somewhere else on screen. This draws itself: filled and dark-on-accent when
/// on, outlined and dim when off.
/// A square latching pad that draws a mark instead of a word.
///
/// SDR++ puts its centre-tuning switch to the right of the readout as a
/// crosshair, and that is the shape being matched here — a row of lettered pads
/// is the right idiom along the bottom, but this one sits against the digits
/// where a word would read as part of the frequency.
///
/// The colours are the ones the palette added for being seen. The first cut
/// filled it with `P.panel` and outlined it in `P.line` — the same shade as the
/// header it sits on — and it did not read as a button at all. The palette
/// already carries that lesson twice over, in the comments on `rule` and
/// `band`: a thing nobody can see is not there. So the plate is `band`, a step
/// up from every panel behind it, the outline is `rule`, and the mark is full
/// `text`. A pointer over it turns into a hand, which is the plainest statement
/// that something is clickable that macOS has.
final class CrosshairPad: NSView {
    private let action: () -> Void
    private var pressed = false
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    var isOn = false { didSet { if isOn != oldValue { needsDisplay = true } } }

    init(action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: S(36), height: S(36)) }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func mouseDown(with event: NSEvent) { pressed = true; needsDisplay = true }
    override func mouseUp(with event: NSEvent) {
        pressed = false; needsDisplay = true
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let box = bounds.insetBy(dx: 1, dy: 1)
        let plate = CGPath(roundedRect: box, cornerWidth: 6, cornerHeight: 6, transform: nil)
        let fill: NSColor = pressed ? P.accent.withAlphaComponent(0.5)
                          : isOn    ? P.accent
                          : hovered ? P.rule
                          : P.band
        ctx.addPath(plate)
        ctx.setFillColor(fill.cgColor)
        ctx.fillPath()
        ctx.addPath(plate)
        ctx.setStrokeColor((isOn ? P.accent : P.rule).cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()

        // The mark: a ring, a dot at dead centre, and four ticks breaking the
        // ring at the cardinals — a target, which is what centre tuning does.
        let ink: NSColor = isOn ? NSColor(white: 0.05, alpha: 1) : P.text
        ctx.setStrokeColor(ink.cgColor)
        ctx.setFillColor(ink.cgColor)
        ctx.setLineWidth(1.6)
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let r = min(bounds.width, bounds.height) * 0.24
        ctx.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        ctx.strokePath()
        let gap = r * 1.15, tick = r * 0.7
        for (dx, dy) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
            ctx.move(to: CGPoint(x: c.x + dx * gap, y: c.y + dy * gap))
            ctx.addLine(to: CGPoint(x: c.x + dx * (gap + tick), y: c.y + dy * (gap + tick)))
        }
        ctx.strokePath()
        let d = r * 0.32
        ctx.fillEllipse(in: CGRect(x: c.x - d, y: c.y - d, width: d * 2, height: d * 2))
    }
}

/// The left-pane switch: a window outline with its left column, filled while
/// the pane is on screen.
final class SidebarPad: NSView {
    private let action: () -> Void
    private var pressed = false
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    var isOn = false { didSet { if isOn != oldValue { needsDisplay = true } } }

    init(action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: S(38), height: S(30)) }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func mouseDown(with event: NSEvent) { pressed = true; needsDisplay = true }
    override func mouseUp(with event: NSEvent) {
        pressed = false; needsDisplay = true
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let plate = CGPath(roundedRect: bounds.insetBy(dx: 1, dy: 1),
                           cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.addPath(plate)
        ctx.setFillColor((pressed ? P.accent.withAlphaComponent(0.35) : hovered ? P.rule : P.band).cgColor)
        ctx.fillPath()
        ctx.addPath(plate)
        ctx.setStrokeColor(P.rule.cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()

        // The glyph: the window, and the column that is the pane.
        // Grey, not the accent (user, 2026-11-15): it is a layout switch, not
        // a receiver state, and a lit green key in the corner read as one.
        let ink = isOn ? P.dim : P.faint
        let g = bounds.insetBy(dx: S(9), dy: S(8))
        let colW = (g.width * 0.36).rounded()
        if isOn {
            ctx.setFillColor(ink.withAlphaComponent(0.55).cgColor)
            ctx.fill(NSRect(x: g.minX, y: g.minY, width: colW, height: g.height))
        }
        ctx.setStrokeColor(ink.cgColor)
        ctx.setLineWidth(1.5)
        ctx.addPath(CGPath(roundedRect: g, cornerWidth: 2, cornerHeight: 2, transform: nil))
        ctx.strokePath()
        ctx.move(to: CGPoint(x: g.minX + colW, y: g.minY))
        ctx.addLine(to: CGPoint(x: g.minX + colW, y: g.maxY))
        ctx.strokePath()
    }
}

final class TogglePad: NSView {
    /// Settable for a pad that names what a press does next — the options
    /// panel's CONNECT / DISCONNECT.
    var title: String {
        didSet { if title != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } }
    }
    private let font: NSFont
    private let onColor: NSColor
    private let action: () -> Void
    /// Momentary controls (tune, volume, preset stepping) have no lasting
    /// state — they flash on press and never latch.
    private let momentary: Bool
    private var pressed = false

    var isOn = false { didSet { if isOn != oldValue { needsDisplay = true } } }

    init(_ title: String, font: NSFont, onColor: NSColor = P.accent,
         momentary: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.font = font; self.onColor = onColor
        self.momentary = momentary; self.action = action
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let w = (title as NSString).size(withAttributes: [.font: font]).width
        return NSSize(width: ceil(w) + S(22), height: S(34))
    }

    override func mouseDown(with event: NSEvent) { pressed = true; needsDisplay = true }
    override func mouseUp(with event: NSEvent) {
        pressed = false; needsDisplay = true
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let box = bounds.insetBy(dx: 0.75, dy: 0.75)
        let path = CGPath(roundedRect: box, cornerWidth: 5, cornerHeight: 5, transform: nil)
        let lit = isOn && !momentary
        // A lit green key takes a fraction of the accent over the panel, as the
        // iPad's keys do — a key filled with #59D973 is a traffic light, not a
        // state. The warning colour (MUTE, HOLD) stays solid: it is meant to shout.
        let soft = onColor == P.accent
        let litFill = soft ? (onColor.blended(withFraction: 0.62, of: P.panel) ?? onColor) : onColor
        ctx.addPath(path)
        ctx.setFillColor(pressed ? onColor.withAlphaComponent(0.45).cgColor
                                 : (lit ? litFill.cgColor : P.panel.cgColor))
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(lit ? (soft ? onColor.withAlphaComponent(0.7) : onColor).cgColor : P.line.cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()

        let color: NSColor = lit && !soft ? NSColor(white: 0.05, alpha: 1) : P.text
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: CGPoint(x: (bounds.width - size.width) / 2,
                                             y: (bounds.height - size.height) / 2),
                                 withAttributes: attrs)
    }
}

/// Text in a rounded outline, centred on both axes.
///
/// An NSTextField in a fixed-height box sits on its baseline, which leaves the
/// glyphs riding high inside the border — visible immediately on a two-colour
/// badge like this one. Drawing the string ourselves puts it where the box says.
final class BadgeView: NSView {
    var text: String { didSet { if text != oldValue { needsDisplay = true } } }
    var color: NSColor { didSet { if color != oldValue { needsDisplay = true } } }
    private let font: NSFont
    /// The width is the first text's, so swapping STEREO for the shorter MONO
    /// does not shuffle the row beside it.
    private let sizingText: String

    init(text: String, font: NSFont, color: NSColor) {
        self.text = text; self.font = font; self.color = color; self.sizingText = text
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let s = (sizingText as NSString).size(withAttributes: [.font: font])
        return NSSize(width: ceil(s.width) + S(18), height: ceil(s.height) + S(10))
    }

    /// Set when the badge is also a switch; a plain badge ignores clicks.
    var onClick: (() -> Void)? { didSet { window?.invalidateCursorRects(for: self) } }
    override func mouseDown(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseDown(with: event) }
    }
    /// A click with the window behind another app's switches at once instead
    /// of only bringing the window forward — a lost first click read as a
    /// switch that does nothing.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { onClick != nil }
    override func resetCursorRects() {
        if onClick != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let box = bounds.insetBy(dx: 0.75, dy: 0.75)
        let path = CGPath(roundedRect: box, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(path)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()

        // Negative strokeWidth means "fill AND stroke", which thickens the
        // glyphs beyond what the font's heaviest weight gives — monospaced
        // system faces top out well short of a badge's worth of weight.
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .strokeColor: color,
            .strokeWidth: -4.0,
        ]
        let size = (text as NSString).size(withAttributes: [.font: font])
        (text as NSString).draw(at: CGPoint(x: (bounds.width - size.width) / 2,
                                            y: (bounds.height - size.height) / 2),
                                withAttributes: attrs)
    }
}

/// Volume as a bar you can click and drag, not just a number and two buttons.
final class VolumeBar: NSView {
    var level: Double = 0 { didSet { if level != oldValue { needsDisplay = true } } }
    var muted = false { didSet { if muted != oldValue { needsDisplay = true } } }
    var onSet: ((Double) -> Void)?

    override var intrinsicContentSize: NSSize { NSSize(width: S(190), height: S(22)) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(mainStateChanged), name: name, object: window)
        }
    }
    @objc private func mainStateChanged() { needsDisplay = true }

    private func apply(_ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        onSet?(max(0, min(1, Double(x / max(1, bounds.width)))))
    }
    override func mouseDown(with event: NSEvent) { apply(event) }
    override func mouseDragged(with event: NSEvent) { apply(event) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let h: CGFloat = S(10)
        let y = (bounds.height - h) / 2
        let track = CGRect(x: 0, y: y, width: bounds.width, height: h)
        ctx.addPath(CGPath(roundedRect: track, cornerWidth: h / 2, cornerHeight: h / 2, transform: nil))
        ctx.setFillColor(NSColor(red: 0.137, green: 0.149, blue: 0.169, alpha: 1).cgColor)
        ctx.fillPath()

        let w = bounds.width * CGFloat(max(0, min(1, level)))
        if w > 1 {
            let fill = CGRect(x: 0, y: y, width: w, height: h)
            ctx.addPath(CGPath(roundedRect: fill, cornerWidth: min(w, h) / 2, cornerHeight: min(w, h) / 2, transform: nil))
            // Blue in both states (user, 2026-11-15: not the yellow). Muted
            // output still has a level, so the bar keeps its length and only
            // dims — "this is where it will come back to"; the MUTE key and
            // the percentage carry the warning colour.
            // The same accent as the four sliders on the right edge, and grey
            // with them while the window is behind another.
            let fillColor = window?.isMainWindow == true ? NSColor.controlAccentColor : NSColor(white: 0.294, alpha: 1)
            ctx.setFillColor((muted ? fillColor.withAlphaComponent(0.45) : fillColor).cgColor)
            ctx.fillPath()
        }
    }
}


final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var view: MainView!
    private var feed: SpectrumFeed?
#if STANDALONE
    private let radio = LocalRadio()
    private lazy var server = AppServer(radio: radio)
#if STANDALONE
    /// Always true here. The standalone bundle *is* the receiver: there is no
    /// front-end mode to fall back to, no plugin to read, and nothing that
    /// reaches over the loopback. The pad on the bar connects and disconnects
    /// its own receiver, which is all it ever meant once the window stopped
    /// borrowing the plugin's.
    private let direct = true
#else
    private var direct = false
#endif
    private var lastLabelledFreq: Double = -1
    /// JP region for the station database. Follows the plugin's setting when
    /// the feed is up, so the two do not disagree about which 関東 is meant.
    private var region: StationLabel.Region {
        StationLabel.Region(rawValue: radio.config.jpRegion) ?? .kanto
    }
#endif
    private var timer: Timer?
    private var aliveTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
#if STANDALONE
        Receiver.seedData()
        // Before the view exists: it asks for the trace's labels as it is
        // built, and until this is set the answer comes from the loopback
        // port — the plugin's list, whenever the deck is running.
        Receiver.localStations = { [weak self] in self?.server.stationsList() ?? [] }
#endif
        // Before the view is built: every constraint constant and font size is
        // captured at construction, so a later change rebuilds the view.
        // Both bundles read it. The scale belongs to the window, not to the
        // receiver behind it, and the front-end has a window of its own — it
        // used to skip this line and come up at max whatever the file said.
        UI.scale = UI.from(RadioConfig.load().uiScale)
        Receiver.touchAlive()
        view = makeView()
        window = NSWindow(contentRect: view.frame,
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        // The two bundles share this window, so the title has to say which one
        // is in front: Solo drives its own receiver, the front-end drives the
        // plugin's.
#if STANDALONE
        window.title = "Deck RX Solo"
#else
        window.title = "Deck RX"
#endif
        window.contentView = view
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        // A floor rather than a wall: below this the spectrum is too narrow to
        // read and the preset list crowds it out. Above it the window is free.
        window.contentMinSize = NSSize(width: S(1040), height: S(700))
        // DECK_RX_LAYOUT_DEBUG=1 prints what each panel insists on. Which row
        // sets the window's minimum is not guessable from the constraint list —
        // two attempts at narrowing it changed nothing because they targeted
        // the wrong row.
        if ProcessInfo.processInfo.environment["DECK_RX_LAYOUT_DEBUG"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                // stderr, not print: stdout is buffered and the dump was lost
                // every time the process was killed to read it.
                var out = ""
                for (name, v) in self.view.debugPanels() {
                    let f = v.fittingSize
                    out += String(format: "panel %-12@ fitting %.0f x %.0f\n", name as NSString, f.width, f.height)
                }
                out += String(format: "UI.scale %.2f\n", UI.scale)
                let w = self.window.frame.size
                out += String(format: "window %.0f x %.0f  min %.0f x %.0f\n", w.width, w.height,
                              self.window.contentMinSize.width, self.window.contentMinSize.height)
                FileHandle.standardError.write(Data(out.utf8))
            }
        }
        window.setFrameAutosaveName("deckRxReceiver")
        window.makeKeyAndOrderFront(nil)
        // H (no modifiers) slides the side panes out and back. Not while text is
        // being typed: a field's editor is an NSText, and its H is a letter.
        // ⌘H stays Hide.
        // Start with no field focused: AppKit hands the first text field the
        // focus on its own, and while it holds it H is a letter, so H did
        // nothing from launch (user, 2026-10-06).
        window.makeFirstResponder(nil)
        // A click anywhere that is not a control takes the focus out of a
        // field, so H works again after editing one.
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
            guard let self, e.window === self.window,
                  self.window.firstResponder is NSText else { return e }
            // hitTest takes a point in the superview's coordinates.
            let p = self.view.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow
            if !(self.view.hitTest(p) is NSControl) { self.window.makeFirstResponder(nil) }
            return e
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.window, !e.isARepeat,
                  e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  (e.charactersIgnoringModifiers ?? "").lowercased() == "h",
                  !(self.window.firstResponder is NSText) else { return e }
            self.view.toggleSidePanes()
            return nil
        }
        buildMenu()
#if STANDALONE
        // `open -a "Deck RX Solo" --args -direct` comes up already on its own
        // receiver. Scripting the DIRECT pad instead meant hunting its pixel
        // position on every launch, which broke whenever the window moved or
        // the UI scale changed — and a missed click looks exactly like a
        // receiver that simply did not connect.
        if CommandLine.arguments.contains("-direct"), !direct {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.toggleSource()
            }
        }
#if DRM_ENABLED
        // -drm opens the DRM window on launch, for the same reason -direct
        // exists: driving a menu from a script needs Accessibility, which is a
        // permission prompt in the middle of a build check. This asks for
        // nothing and proves the same thing.
        if CommandLine.arguments.contains("-drm") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.showDrm()
            }
        }
#endif
#endif
        NSApp.activate(ignoringOtherApps: true)

#if !STANDALONE
        // The plugin's spectrum socket. The standalone bundle draws its own
        // receiver's frames (below) and never reads this one.
        feed = SpectrumFeed { [weak self] frame in
            self?.view.spectrum.accept(frame)
        }
        feed?.start()
#endif

#if STANDALONE
        radio.onFrame = { [weak self] frame in
            guard let self, self.direct else { return }
            self.view.spectrum.accept(frame)
            // Republish for anything reading the socket — the deck, an external
            // knob, whatever else speaks it. Free when nobody is connected.
            self.server.publish(frame)
        }
        server.onStateChange = { [weak self] in self?.syncSource() }
        server.onUiScaleChanged = { [weak self] in self?.rebuildForScale() }
        server.onPresetsChanged = { [weak self] in self?.view.presetList.reload() }
        radio.onState = { [weak self] in self?.syncSource() }
        wire(view)
#endif
        // Seed the display controls from the receiver's live settings.
        seedSpectrumControls()
#if !STANDALONE
        Receiver.step { [weak self] step, values in self?.view.adoptStep(step, values) }
#endif

        view.refresh()
        var tick = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.view.refresh()
            // The options panel polls the receiver over HTTP, so it runs at
            // 1 Hz rather than with the 4 Hz status read — nothing in it moves
            // on its own, it only has to notice a change made from the deck.
            tick += 1
            if tick % 4 == 0 { self.view.options.refresh() }
            // The station names were fetched once, at startup, and a request
            // that found nobody home left the trace unlabelled for the life of
            // the window — which is what happens when the app comes up while
            // the plugin is restarting. Asked for again, every eight seconds,
            // until there is an answer.
            if tick % 32 == 0, self.view.spectrum.markers.isEmpty {
                Receiver.stations { [weak self] list in
                    guard let self, !list.isEmpty else { return }
                    self.view.spectrum.markers = list
                    self.view.spectrum.needsDisplay = true
                }
            }
            // Depth in seconds moves with the measured frame rate and with the
            // window height, so it is refreshed rather than set once.
            self.view.syncWaterfallSpan()
        }
        view.options.refresh()
#if STANDALONE
        // Its own receiver, and audible, from the moment the window is up.
        // Started after the view exists so a failure to connect appears in the
        // label rather than before there is anywhere to show it.
        //
        // The audio used to wait for `autoAudio`, on the reasoning that two
        // receivers on one machine playing at once is a surprise. It is a
        // worse surprise to open a radio and have it sit there silent with
        // nothing saying why — which is the same friction as the DIRECT press
        // this bundle just stopped needing. It comes up on the volume and the
        // mute state it was left on; the AUDIO pad still stops it.
        installDirectControl()
        server.start()
        // Presets and per-station gains in step with the plugin and the iPad
        // through the sync hub (Options, Sync hub); the local files are the cache (Sync.swift).
        SyncClient.shared.onPresetsChanged = { [weak self] in self?.view.presetList.reload() }
        SyncClient.shared.start()
        // The saved demod mode, before the link comes up. `connect()` takes the
        // frequency from the config but never touched the mode, and the source
        // switch that used to do it — `radio.mode = config.mode` on the way
        // into DIRECT — went with the switch. `LocalRadio` starts at 2, so
        // every launch came up in AM: an FM station demodulated by the AM
        // detector, mono, through the AM channel filter. It sounds like a
        // receiver that has lost its sensitivity, which is what it was
        // reported as.
        radio.mode = radio.config.mode
        radio.connect()
        radio.audioEnabled = true
        view.srcAudioPad.isOn = true
        syncSource()
#else
        // The plugin only publishes the status feed while this flag is fresh.
        // Only a front-end needs it: this bundle is the thing the feed
        // describes.
        aliveTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in Receiver.touchAlive() }
#endif
    }

#if STANDALONE
    /// The receiver's own link, up or down. It used to be a source switch —
    /// off meant the window became a front-end onto the plugin — and that is
    /// what made "Solo" confusing: the bundle that exists to be independent
    /// came up borrowing another receiver's numbers, and closing its window
    /// therefore did not stop the sound, because the sound was never its own.
    ///
    /// Down means down now. Nothing is borrowed and nothing falls back;
    /// `Receiver.direct` stays installed so every control keeps addressing this
    /// receiver whether the link is up or not.
    private func toggleSource() {
        // Lit while a connection is wanted, up or still retrying, and a press
        // then always disconnects. Keyed on `isConnected` it showed off during
        // a retry and a press dialled again instead, so there was no way to
        // stop it and get at the address, which is locked while it is on.
        if radio.wantConnection {
            radio.audioEnabled = false
            view.srcAudioPad.isOn = false
            radio.disconnect()
        } else {
            radio.connect()
            // Audible again, the way a launch comes up. Turning the link off
            // turns the audio off with it — which is right, there is nothing to
            // hear — but turning it back on used to leave the audio off, and
            // nothing said so: the link reconnected, the meters moved, the
            // station name came back, and the app was silent — reported as
            // "no sound any more" with a 54 dB signal on the screen.
            radio.audioEnabled = true
            view.srcAudioPad.isOn = true
        }
        syncSource()
        // The address rows lock and unlock with this; not on the next poll.
        view.options.refresh()
    }

    /// Routes control and the status readout at the app's own receiver, so the
    /// window shows what it is actually doing rather than the last thing the
    /// plugin said before it was stopped.
    private func installDirectControl() {
        Receiver.direct = Receiver.DirectControl(
            status: { [weak self] in
                guard let self else { return Receiver.Status() }
                // Built from this receiver alone. It used to start from the
                // plugin's status file to borrow a station name; an
                // independent app has no business reading another receiver's
                // feed, and every field that mattered was overwritten below
                // anyway.
                var s = Receiver.Status()
                s.connected = self.radio.isConnected
                s.enabled = self.radio.isConnected
                s.fresh = true
                s.freqHz = Double(self.radio.frequency)
                s.mode = self.radio.mode
                // The bandwidth in force: the readout's "BW" line and what
                // Add writes into a preset both read it from here, and both
                // were showing nothing.
                s.bandwidthHz = self.radio.config.bandwidth(for: self.radio.mode)
                s.iqRateHz = Double(self.radio.iqRateHz)
                // The decimation in force, as the IQ menu counts it: the
                // offset the menu's tags set (`/spectrum?decimation=`). Left at
                // 0, the menu's ladder was built from the current rate as if it
                // were the device's maximum — a receiver on 456k offered
                // 456 / 228 / 114 and no way up to 912.
                s.decStage = Int(self.radio.config.iqDecimation)
                s.iqChoices = self.radio.iqChoices
                s.tuneStepHz = self.radio.tuneStepHz
                s.volume = self.radio.volume
                s.muted = self.radio.muted
                s.device = self.radio.deviceInfo != nil ? self.radio.deviceLabel : ""
                // The address the top bar names. It came with the plugin's feed
                // until this status was built from the receiver alone (020b3c4),
                // and from then on the bar read ":0". A USB source has no
                // address; the bar says so instead.
                if RadioConfig.hasAddress(self.radio.config.source) {
                    s.host = self.radio.config.host
                    s.port = self.radio.config.port
                }
                // The output this receiver plays to, for the bar's AUDIO.
                s.audioDevice = self.radio.config.audioDevice
                s.audioSink = self.radio.audioEnabled ? "local" : "off"
                // The meters and the drop count are this receiver's own while
                // it is running. They were left at whatever the plugin's feed
                // said, so a standalone window showed the plugin's signal and
                // the plugin's drops — or dashes, with the plugin stopped —
                // while its own receiver was working perfectly well.
                if self.radio.isConnected {
                    s.rssiDbfs = self.radio.rssiDbfs
                    s.snrDb = self.radio.snrDb
                    s.audioDrops = self.radio.audioUnderruns
                }
                // The badge too, and for the same reason: it was reporting
                // whether the *plugin* had a pilot lock — false whenever the
                // plugin is not running, which is the normal case for Solo. Its
                // own receiver can be decoding stereo perfectly and the window
                // would still say nothing. `AppServer` already answers this
                // question about the same receiver; this is the same line.
                s.stereo = self.radio.isConnected && self.radio.isStereoMode && !self.radio.monoStation
                    && self.radio.stereoLocked
                s.stereoSwitch = self.radio.isConnected && self.radio.mode == 1
                    ? self.radio.stereoWanted : nil
                // Label the frequency ourselves — the feed's station name is
                // whatever the plugin last tuned, which is not where we are.
                if let name = StationLabel.lookup(freqHz: s.freqHz, region: self.region) {
                    s.station = name
                } else if s.station.isEmpty == false, self.lastLabelledFreq != s.freqHz {
                    s.station = ""
                }
                self.lastLabelledFreq = s.freqHz
                return s
            },
            tuneHz: { [weak self] hz, recenter in
                self?.radio.setFrequency(UInt32(max(0, hz)), recenter: recenter)
            },
            tuneTicks: { [weak self] t in self?.radio.tune(ticks: t) },
            mode: { [weak self] m in self?.radio.mode = m },
            volume: { [weak self] v in self?.radio.volume = v },
            toggleMute: { [weak self] in
                guard let self else { return }
                self.radio.muted.toggle()
            },
            // The settings pages, answered by this bundle's own receiver
            // instead of over the loopback — which is the plugin's whenever the
            // plugin is up.
            options: { [weak self] set, value in
                guard let self else { return [:] }
                return self.server.optionsDirect(set: set, value: value)
            },
            receiver: { [weak self] set, value, action in
                guard let self else { return [:] }
                return self.server.receiverDirect(set: set, value: value, action: action)
            },
            // POWER and the preset pads. Without these two they went out over
            // the loopback and toggled the *plugin's* receiver while this
            // window drove its own — the power pad in particular looked dead,
            // because the thing it stopped was not the thing being heard.
            togglePower: { [weak self] in self?.toggleSource() },
            presetStep: { [weak self] dir in _ = self?.radio.stepPreset(dir) })
    }

    private func syncSource() {
        view.srcPad.isOn = radio.wantConnection
        if !radio.wantConnection {
            view.srcLabel.stringValue = "disconnected"
            view.srcLabel.textColor = P.faint
        } else if let e = radio.lastError {
            view.srcLabel.stringValue = e
            view.srcLabel.textColor = P.warn
        } else if radio.isConnected {
            let a = radio.audioEnabled ? String(format: " audio %.1f k", radio.audioRate / 1000) : ""
            // SpyServer hands control to the first client only. Without this
            // the window looks fine and tuning simply does nothing.
            let ctl = radio.canControl ? "" : " · LISTEN ONLY (another client has the device)"
            // The port is worth naming: on a machine where the plugin holds 8771
            // this app answers somewhere else, and whatever drives it — a knob,
            // a script — has to be told where.
            let srv = server.isServing
                ? (server.portBusy ? " serving :\(server.servingPort)" : " serving")
                : (server.portBusy ? " (no control port)" : "")
            let r = radio.deviceInfo.map { "IQ \(Int(Double($0.maxSampleRate) / 1000)) k max" } ?? ""
            // The strip carries only the warning that tuning is not ours. The
            // control port is for whoever points a knob or a script at this
            // window: it is in DIRECT's tooltip, not on screen all day.
            view.srcLabel.stringValue = radio.canControl ? "" : "LISTEN ONLY"
            let tip = (radio.canControl
                ? "The HTTP control port a knob or a script drives this window on. "
                : "Another client has the device: this window hears it but cannot tune it. ")
                + "\(r)\(a)\(srv)".trimmingCharacters(in: .whitespaces)
            view.srcLabel.toolTip = tip
            view.srcPad.toolTip = tip
            // Was set to the warning colour and then straight back to dim on
            // the next line, so LISTEN ONLY never showed as a warning.
            view.srcLabel.textColor = radio.canControl ? P.dim : P.warn
        } else {
            view.srcLabel.stringValue = "connecting..."
            view.srcLabel.textColor = P.faint
        }
    }

#endif

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    /// Closing the main window takes the tool windows with it, so the rule above
    /// can do its job.
    ///
    /// The fax and DRM windows are windows of their own — they have to be, since
    /// a chart wants to be sized and scrolled while the receiver is used for
    /// something else — and each is kept alive across opens. That left one of
    /// them enough to keep the app from being on its last window, so the red
    /// button on the radio put the radio away and left the process running with
    /// no obvious way back to it.
    ///
    /// Closing them rather than calling `terminate` keeps a single exit path:
    /// each goes through its own `windowWillClose`, which is what stops its
    /// capture, and the last close then reaches the rule above.
    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
#if STANDALONE
        wefax?.window?.close()
#if DRM_ENABLED
        drmWindow?.window?.close()
#endif
#endif
    }

    /// Quitting hands back what this process was holding, rather than dropping
    /// it and letting something else find out.
    ///
    /// Only the standalone bundle holds anything: the output device, the
    /// SpyServer's control slot — it is given to the first client and the
    /// plugin cannot steer the radio until it is free — and, on the USB source,
    /// the Airspy itself. `radio.shutdown()` waits for the close; `disconnect()`
    /// would not, and at quit "later" never comes.
    ///
    /// Cmd-W lands here too, by way of the delegate above.
    func applicationWillTerminate(_ notification: Notification) {
#if STANDALONE
        radio.shutdown()
        server.stop()
#endif
    }

    /// The window's contents, built fresh. Fonts and constraint constants are
    /// captured here from `UI.scale`, which is why a scale change needs a new
    /// one rather than a redraw.
    private func makeView() -> MainView {
        let v = MainView(frame: NSRect(x: 0, y: 0, width: S(1440), height: S(860)))
        wire(v)
        return v
    }

    /// Everything hung off the view. Split out so rebuilding it re-attaches
    /// the same callbacks instead of leaving a live view wired to a dead one.
    /// FFT / RATE / SMOOTH in the toolbar from the receiver that actually runs
    /// the transform: this window's own in the standalone bundle (it used to
    /// show the plugin's numbers there), the plugin's otherwise.
    private func seedSpectrumControls() {
#if STANDALONE
        view.adoptSpectrum(radio.fftSize, radio.fps, Int(radio.smoothSpeed))
#else
        Receiver.spectrum { [weak self] size, rate, avg in self?.view.adoptSpectrum(size, rate, avg) }
#endif
    }

    private func wire(_ v: MainView) {
#if STANDALONE
        v.onSourceToggle = { [weak self] in self?.toggleSource() }
        v.onImportPresets = { [weak self] in self?.importPresets() }
        v.onNrToggle = { [weak self] in self?.toggleNr() }
        v.onLevelToggle = { [weak self] in self?.toggleLeveling() }
#if STANDALONE
        v.stereoBadge.toolTip = "Click: keep this station in mono, or back to stereo"
        v.stereoBadge.onClick = { [weak self] in self?.radio.toggleStereoHere() }
        v.centerPad.isOn = radio.config.centerTuning
        v.onCenterToggle = { [weak self] in
            guard let self else { return }
            self.radio.config.centerTuning.toggle()
            self.radio.config.save()
            self.view.centerPad.isOn = self.radio.config.centerTuning
            // SDR++ moves the moment the switch goes on, and that is the point
            // of it: tuned into the corner of the window with the marker out by
            // the edge, switching on brings the marker to the middle and the
            // spectrum with it. Acting only on the next tune would leave the
            // switch looking like it had done nothing.
            self.view.spectrum.centerLocked = self.radio.config.centerTuning
            if self.radio.config.centerTuning {
                self.radio.setFrequency(self.radio.frequency, recenter: true)
            }
        }
#endif
        v.onFftSize = { [weak self] size in
            guard let self, self.direct else { return false }
            self.radio.fftSize = size
            return true
        }
        // RATE / SMOOTH to this window's own receiver (it saves them), and the
        // toolbar shows what it now runs at. Receiver.spectrum would send them
        // to the plugin's port 8771 instead.
        v.onFps = { [weak self, weak v] rate in
            guard let self, self.direct else { return false }
            self.radio.fps = rate
            v?.adoptSpectrum(self.radio.fftSize, self.radio.fps, Int(self.radio.smoothSpeed))
            return true
        }
        v.onStep = { [weak self] hz in
            guard let self, self.direct else { return false }
            self.radio.setTuneStep(Double(hz))
            self.view.refresh()
            return true
        }
        v.stepChoices = { [weak self] in
            guard let self else { return [] }
            return RadioConfig.stepValues(for: self.radio.mode).map { Int($0) }
        }
        v.onSmooth = { [weak self, weak v] speed in
            guard let self, self.direct else { return false }
            self.radio.smoothSpeed = Double(speed)
            v?.adoptSpectrum(self.radio.fftSize, self.radio.fps, Int(self.radio.smoothSpeed))
            return true
        }
        // MIN / MAX / zoom / TIME saved through the receiver's in-memory config,
        // so its own later saves (volume, frequency ...) carry them instead of
        // writing back the values it loaded at launch.
        v.commitDisplay = { [weak self] edit in
            guard let self else { return }
            var c = self.radio.config
            edit(&c)
            self.radio.config = c
            c.save()
        }
        // Audio-path instrumentation, off unless asked for.
        if ProcessInfo.processInfo.environment["DECKRX_AUDIO_DIAG"] == "1" {
            radio.startAudioDiag()
        }
        // The rate is fixed when the stream starts, so it takes a reconnect —
        // the same thing the control endpoint does for it (LocalRadio.chooseIq).
        v.onIqChoice = { [weak self] c in
            guard let self else { return false }
            self.radio.chooseIq(c)
            return true
        }
        v.onAudioToggle = { [weak self] in self?.toggleAudio() }
#endif
        // Both bundles. The display scale does not travel over the control
        // endpoint: it is this window's size, and the endpoint may belong to
        // the plugin, which has nothing to say about it.
        v.options.onUiScaleChanged = { [weak self] name in self?.applyUiScale(name) }
        // Same for the trace/waterfall split, restored here rather than in the
        // view so a rebuilt view comes back at the split it was dragged to.
        v.spectrum.spectrumFraction = CGFloat(currentConfig.spectrumSplit)
        v.spectrum.onSplitChanged = { [weak self] f in self?.applySpectrumSplit(f) }
#if STANDALONE
        // The wheel past the end of the IQ window moves the receiver, so the
        // band carries on to the top and bottom of what the hardware can tune
        // rather than stopping at the edge of one 456 kHz view. `setDeviceCenter`
        // clamps to the device's range and keeps the station being listened to
        // where it is for as long as it fits in the window.
        v.spectrum.centerLocked = radio.config.centerTuning
        v.spectrum.onPanBeyond = { [weak self] hz in
            guard let self else { return }
            if self.radio.config.centerTuning {
                // The marker is pinned to the middle, so the wheel is a tuning
                // control: the receiver and what is being listened to move
                // together and the station stays under the centre line.
                self.radio.setFrequency(UInt32(max(0, hz.rounded())), recenter: true)
            } else {
                // Only the window moves; the station stays where it was left,
                // for as long as it still fits inside the span.
                self.radio.setDeviceCenter(hz)
            }
        }
#endif
        // Tuning by pointer, the way SDR++ does it and the way the iPad's tap
        // already did. Routed through `Receiver.tune` like every other control
        // here, so the front-end drives the plugin and Solo drives its own
        // receiver with the same line.
        v.spectrum.onTune = { [weak self] hz in
            guard let self else { return }
            // Snapped to the step in force, as the iPad's tap is: a pointer is
            // not worth better than the raster the band is on, and without it
            // a click next to 954 kHz lands on 953.7 and receives nothing.
            // From the receiver this window is driving — which in the
            // standalone bundle is the plugin's whenever Solo is a front-end
            // onto it. See `Receiver.tuneStepInForce`.
#if STANDALONE
            let step = Receiver.tuneStepInForce(localStep: self.radio.tuneStepHz)
#else
            let step = Receiver.tuneStepInForce(localStep: 0)
#endif
            let target = step > 0 ? snapToStep(hz, step: step) : hz
            // Same switch the readout obeys: CTR on recentres the window on
            // what was clicked, off leaves the spectrum where it is so the next
            // click can be aimed from the same picture.
#if STANDALONE
            Receiver.tune(hz: Int(max(0, target.rounded())),
                          recenter: self.view.centerPad.isOn)
#else
            Receiver.tune(hz: Int(max(0, target.rounded())))
#endif
        }
    }

    /// The config as it stands, from whichever copy is authoritative in this
    /// bundle. The standalone app holds one in memory; the front-end has only
    /// the file.
    private var currentConfig: RadioConfig {
#if STANDALONE
        return radio.config
#else
        return RadioConfig.load()
#endif
    }

    /// Persists the split a drag just settled on. No rebuild: the view has
    /// already drawn itself at the new fraction, which is what makes the drag
    /// follow the pointer.
    private func applySpectrumSplit(_ f: CGFloat) {
        var c = currentConfig
        c.spectrumSplit = Double(f)
        c.save()
#if STANDALONE
        radio.config = c
#endif
    }

    /// Persists the scale the panel just picked, then rebuilds at it.
    ///
    /// The write belongs here rather than in the panel because the standalone
    /// app holds the config in memory as well as on disk: a panel that wrote
    /// only the file would have that copy overwrite the new scale the next time
    /// anything else saved a setting.
    private func applyUiScale(_ name: String) {
        var c = currentConfig
        c.uiScale = name
        c.save()
#if STANDALONE
        radio.config = c
#endif
        rebuildForScale()
    }

#if STANDALONE
    private func importPresets() {
        do {
            let r = try PresetStore.importFromSdrpp()
            view.srcLabel.stringValue = "import +\(r.added) skip \(r.skipped) dedup \(r.migrated)"
            view.srcLabel.textColor = P.dim
            view.presetList.reload()
        } catch {
            view.srcLabel.stringValue = "import failed: \(error.localizedDescription)"
            view.srcLabel.textColor = P.warn
        }
    }

    private func toggleNr() {
        guard direct else { view.nrPad.isOn = false; return }
        radio.iqNrEnabled.toggle()
        view.nrPad.isOn = radio.iqNrEnabled
        radio.config.fmIfnr = radio.iqNrEnabled
        radio.config.save()
    }

    private func toggleLeveling() {
        guard direct else { view.levelPad.isOn = false; return }
        radio.levelingEnabled.toggle()
        view.levelPad.isOn = radio.levelingEnabled
    }

    private func toggleAudio() {
        // Audio only means anything on the app's own connection; through the
        // plugin the plugin owns the sound card.
        guard direct else { view.srcAudioPad.isOn = false; return }
        radio.audioEnabled.toggle()
        view.srcAudioPad.isOn = radio.audioEnabled
        syncSource()
    }

#endif

    /// Swaps in a freshly built view at the new scale. The alternative was a
    /// relaunch, which is a poor answer to a three-way picker.
    ///
    /// The waterfall's history does not survive: it is a bitmap sized to the
    /// old panel, and there is no honest way to rescale one — stretching it
    /// would put frames at times they did not happen. Everything else is read
    /// back from the receiver on the next tick, so it returns on its own.
    ///
    /// Both bundles: the view being rebuilt is the same view, and only the
    /// source of the new value differs.
    private func rebuildForScale() {
#if STANDALONE
        // From memory, not disk. The endpoint has already applied and saved
        // it; re-reading the file only added a race to lose.
        let wanted = UI.from(radio.config.uiScale)
#else
        // The front-end holds no config in memory — it has no receiver to hold
        // one for. The panel wrote the file a moment ago; this reads back what
        // it wrote.
        let wanted = UI.from(RadioConfig.load().uiScale)
#endif
        guard wanted != UI.scale else { return }
        let ratio = wanted / UI.scale
        UI.scale = wanted

#if STANDALONE
        let wasConnected = radio.wantConnection
#endif
        let content = window.contentRect(forFrameRect: window.frame).size
        let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        let fresh = makeView()
        view = fresh
        window.contentView = fresh
        window.contentMinSize = NSSize(width: S(1040), height: S(700))
        // The window goes with its contents, from the same top-left corner: the
        // three sizes are one layout at three sizes. Left at its old size it
        // kept max's width around min's controls, and the header and the bars
        // came apart into gaps. No larger than the screen it is on.
        let room = (window.screen ?? NSScreen.main)?.visibleFrame
        var f = window.frameRect(forContentRect: NSRect(
            x: 0, y: 0,
            width: max((content.width * ratio).rounded(), window.contentMinSize.width),
            height: max((content.height * ratio).rounded(), window.contentMinSize.height)))
        if let room {
            f.size.width = min(f.width, room.width)
            f.size.height = min(f.height, room.height)
        }
        f.origin = NSPoint(x: topLeft.x, y: topLeft.y - f.height)
        if let room {
            f.origin.x = max(room.minX, min(f.minX, room.maxX - f.width))
            f.origin.y = max(room.minY, min(f.minY, room.maxY - f.height))
        }
        window.setFrame(f, display: true)

        // Restore what the new view cannot know about itself. All of it is the
        // app's own receiver state, so the front-end has nothing to restore:
        // its pads are read-only there and its readings arrive on the next tick.
#if STANDALONE
        fresh.srcPad.isOn = wasConnected
        fresh.srcAudioPad.isOn = radio.audioEnabled
        fresh.nrPad.isOn = radio.iqNrEnabled
        fresh.levelPad.isOn = radio.levelingEnabled
        syncSource()
#endif
        fresh.refresh()
        fresh.options.refresh()
        if ProcessInfo.processInfo.environment["DECK_RX_LAYOUT_DEBUG"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                let h = self.view.debugPanels().first { $0.0 == "header" }?.1.fittingSize ?? .zero
                FileHandle.standardError.write(Data(String(
                    format: "rebuilt: UI.scale %.2f header %.0f x %.0f min %.0f x %.0f\n",
                    UI.scale, h.width, h.height,
                    self.window.contentMinSize.width, self.window.contentMinSize.height).utf8))
            }
        }
        seedSpectrumControls()
#if !STANDALONE
        Receiver.step { [weak self] step, values in self?.view.adoptStep(step, values) }
#endif
        Receiver.stations { [weak self] list in
            self?.view.spectrum.markers = list
            self?.view.spectrum.needsDisplay = true
        }
    }

    /// Built by hand: there is no nib, so without this the app has no menu bar
    /// at all — no About, and no Cmd-Q either. The Quit item is the one that
    /// matters; an app you can only close by killing the process is not
    /// finished.
    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)

        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Deck RX"
        let appMenu = NSMenu(title: name)
        appMenu.addItem(withTitle: "\(name) について",
                        action: #selector(showAbout), keyEquivalent: "")
            .target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "\(name) を隠す",
                        action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = appMenu.addItem(withTitle: "ほかを隠す",
                                     action: #selector(NSApplication.hideOtherApplications(_:)),
                                     keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "すべてを表示",
                        action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "\(name) を終了",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // Window menu, so close and minimise have their usual keys. Cmd-W
        // closes the only window, which terminates the app — see
        // applicationShouldTerminateAfterLastWindowClosed above.
#if STANDALONE
        // Only Solo has a receiver of its own to capture from.
        let toolsItem = NSMenuItem()
        main.addItem(toolsItem)
        let toolsMenu = NSMenu(title: "ツール")
        toolsMenu.addItem(withTitle: "気象ファクス…",
                          action: #selector(showWefax), keyEquivalent: "f")
            .target = self
#if DRM_ENABLED
        toolsMenu.addItem(withTitle: "DRM (短波デジタル)…",
                          action: #selector(showDrm), keyEquivalent: "d")
            .target = self
#endif
        toolsItem.submenu = toolsMenu
#endif

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "ウインドウ")
        windowMenu.addItem(withTitle: "しまう",
                           action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "閉じる",
                           action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }

    /// Says what this build is and what it is talking to. The receiver's
    /// address is the useful half: with two bundles installed and a config
    /// seeded from several places, "which one is this and where is it pointed"
    /// is a real question.
#if STANDALONE
    private var wefax: WefaxWindowController?

    /// Kept alive across opens: the window holds the capture's completion
    /// handler, so letting it deallocate mid-capture would drop the picture on
    /// the floor after ten minutes of waiting for it.
    @objc private func showWefax() {
        if wefax == nil { wefax = WefaxWindowController(radio: radio) }
        wefax?.showWindow(nil)
        wefax?.window?.makeKeyAndOrderFront(nil)
    }

#if DRM_ENABLED
    private var drmWindow: DrmWindowController?

    /// Kept alive across opens for the same reason the fax window is: it holds
    /// the callback the decoder reports its state through, and a decode runs
    /// for as long as the user leaves it running.
    @objc private func showDrm() {
        if drmWindow == nil { drmWindow = DrmWindowController(radio: radio) }
        drmWindow?.showWindow(nil)
        drmWindow?.window?.makeKeyAndOrderFront(nil)
    }
#endif
#endif

    @objc private func showAbout() {
        let info = Bundle.main.infoDictionary ?? [:]
        let name = info["CFBundleName"] as? String ?? "Deck RX"
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let arch: String
#if arch(arm64)
        arch = "arm64"
#else
        arch = "x86_64"
#endif
        var lines = ["\(name) \(version) (build \(build), \(arch))"]
#if STANDALONE
        let s = Receiver.status()
        lines.append("Standalone receiver — connects to SpyServer itself")
        lines.append("Server: \(s.host.isEmpty ? "—" : "\(s.host):\(s.port)")")
        lines.append(s.connected ? "Connected" : "Not connected")
#else
        lines.append("Front-end — drives the Stream Deck plugin's receiver")
#endif
        lines.append("Settings: ~/Library/Application Support/deck-rx/")

        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: name,
            .applicationVersion: "\(version) (\(arch))",
            .credits: NSAttributedString(
                string: lines.dropFirst().joined(separator: "\n"),
                attributes: [.font: NSFont.systemFont(ofSize: 11),
                             .foregroundColor: NSColor.labelColor]),
        ])
        NSApp.activate(ignoringOtherApps: true)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
