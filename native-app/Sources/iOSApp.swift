#if os(iOS)
import UIKit

/// Phase 0 of the iPad front end: enough window to prove the receiver runs.
///
/// The whole point of this file is that there is nothing of the receiver in it.
/// Protocol, FFT, demodulators and the audio queue are the same sources the Mac
/// app compiles — this only drives them and shows what they report. Spectrum,
/// preset list and the options panel come next; they are ports of the AppKit
/// views, not new designs, and they do not belong in a first-light build.
///
/// No tuning gesture is invented here either. The Mac reads a Stream Deck dial
/// and the iPad has no dial, so the step buttons below are a placeholder for a
/// gesture that has to be designed rather than guessed at.
@main
final class IOSAppDelegate: UIResponder, UIApplicationDelegate {

    func application(_ app: UIApplication,
                     didFinishLaunchingWithOptions opts: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Copies the station databases out of the bundle on first run. Same
        // call the standalone Mac app makes; on iOS the bundle is the only
        // source, since there is no plugin next door to seed from.
        Receiver.seedData()
        return true
    }

    func application(_ app: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let cfg = UISceneConfiguration(name: "Default", sessionRole: session.role)
        cfg.delegateClass = SceneDelegate.self
        return cfg
    }
}

/// The window is built from the scene, not from `UIScreen.main`.
///
/// The scene lifecycle is not optional the way it once was — an app linked
/// against a current SDK that still hands UIKit a screen-sized window is
/// working against the system rather than with it. It is also the only correct
/// answer on iPad, where the app can be one of several windows and Split View
/// gives it a size that has nothing to do with the screen's.
///
/// `@objc` fixes the runtime name, so the Info.plist can name the class without
/// depending on what the module ends up being called.
@objc(SceneDelegate)
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: ws)
        w.rootViewController = RadioViewController()
        w.overrideUserInterfaceStyle = .dark
        w.makeKeyAndVisible()
        window = w
    }

    // Sync only while in front: a backgrounded app is suspended anyway, and
    // what changed meanwhile is a difference the next round sends.
    func sceneDidBecomeActive(_ scene: UIScene) { SyncClient.shared.start() }
    func sceneWillResignActive(_ scene: UIScene) { SyncClient.shared.stop() }
}

final class RadioViewController: UIViewController {

    private let radio = LocalRadio()

    private let hostField = UITextField()
    private let portField = UITextField()
    /// Where the IQ comes from, picked from a list the way SDR++'s Source menu
    /// works: SpyServer (the HF+) or RTL-TCP (the V4, docs/second-receiver.md).
    /// Each source keeps its own address (RadioConfig.sourceAddrs), so picking
    /// one puts its host and port back in the boxes.
    private let sourceButton = UIButton(type: .system)
    /// What the iPad can open. "rtlusb" is an RTL-SDR on the iPad's own port,
    /// through the driver the app carries; "usb" the Airspy HF+ through the
    /// same driver and libairspyhf — each only in a build that has it
    /// (rtlusb/build-driver.sh).
#if RTLUSB_ENABLED && AIRSPYHF_ENABLED
    private static let sources = ["spyserver", "rtltcp", "rtlusb", "usb"]
#elseif RTLUSB_ENABLED
    private static let sources = ["spyserver", "rtltcp", "rtlusb"]
#else
    private static let sources = ["spyserver", "rtltcp"]
#endif
    private let connectButton = UIButton(type: .custom)
    private let statusLabel = UILabel()
    /// The same views the Mac window draws. Not UIKit copies of them: a second
    /// spectrum would quietly stop agreeing with the first about what a signal
    /// looks like, the way a second demodulator would about what one sounds
    /// like. They are one file each, with the platform seams in Platform.swift.
    /// `var`, not `let`: a scale change rebuilds the layout, and a height or
    /// a width put on a view with `constraint(equalToConstant:)` belongs to
    /// that view — it survives being taken out of the hierarchy, so the only
    /// way not to stack a second set of constants on the first is a new view.
    private var spectrum = SpectrumView(frame: .zero)
    private var freqView = FreqView(frame: .zero)
    private var sMeter = SignalMeter(frame: .zero)
    private var nMeter = SignalMeter(frame: .zero)
    private var presetTable = UITableView(frame: .zero, style: .plain)
    private let addPresetButton = UIButton(type: .system)
    private let editPresetsButton = UIButton(type: .system)
    private var presets: [Receiver.Preset] = []
    private var displaySliders: [Int: UISlider] = [:]
    private var displaySaveTimer: Timer?
    private let zoomReadout = UILabel(), timeReadout = UILabel()
    private var ceilRail = VerticalSliderHost(caption: "MAX")
    private var floorRail = VerticalSliderHost(caption: "MIN")
    private let optionsButton = UIButton(type: .system)
#if DRM_ENABLED
    private let drmButton = UIButton(type: .system)
#endif
    private let stationLabel = UILabel()
    private var bandButtons: [UIButton] = []
    private var modeButtons: [UIButton] = []
    private let stepButton = UIButton(type: .system)
    private let stereoBadge = BadgeLabel()
    private let stereoRed = XColor(red: 1.0, green: 0.25, blue: 0.25, alpha: 1)
    private let modeChip = UILabel()
    /// The bandwidth, and the menu that changes it. The only place it is set.
    private let bwButton = UIButton(type: .system)
    private var bwMenuKey = ""
    // The left pane (PRESET bar and table) slides out and back on the switch
    // at the top left, as the Mac's does. Moved by position, not hidden.
    private let panePad = UIButton(type: .custom)
    private var paneShown = true
    private var presetBarLeadingC: NSLayoutConstraint?
    private var presetTableLeadingC: NSLayoutConstraint?
    private weak var tunedStack: UIStackView?
    /// Both clocks, as on the Mac. Shortwave schedules are published in UTC —
    /// EIBI's are, and this app carries EIBI — so the receiver that is used for
    /// shortwave is the one that needs the conversion in front of it.
    private let clockJST = UILabel()
    private let clockUTC = UILabel()
    /// Mode and step as the menu was last built for them, so it is rebuilt when
    /// either moves and not four times a second.
    private var stepMenuKey = ""

    private let muteButton = UIButton(type: .custom)
    private var refreshTimer: Timer?
    /// The packet gap as it stood when the drop count last moved. A live gap
    /// says what the network is doing now; this says what it was doing at the
    /// moment the audio actually broke, which is the one that answers "was it
    /// the network or this end".
    private var lastDrops = 0
    private var gapAtDrop: Double = 0
    /// The window and the trace as last laid out, so the log gets one line
    /// per change and not one per pass. The trace is in the key because it is
    /// what moves when the keyboard comes up, and that is the pass worth
    /// seeing.
    private var laidOut = (window: CGSize.zero, trace: CGFloat(0))
    /// The block from BAND down, kept so the log can say how much of the
    /// window is spoken for by fixed heights — the number that decides
    /// whether the keyboard fits.
    private var controlsBlock: UIStackView?
    /// Rows put away while the host or port box is being typed into, so the
    /// SERVER row can sit on top of the software keyboard. With the keyboard
    /// up the column is roughly half the window, and the header, the rail and
    /// the whole block did not fit in it: UIKit broke a constraint of its own
    /// choosing and the SERVER row stayed under the keyboard, the number being
    /// typed out of sight (2026-09-25, on the iPad and in the simulator).
    private var foldedWhileTyping: [UIView] = []
    /// Folded as well on a short screen. On the iPad mini (744 pt in
    /// landscape) the readout and the trace alone left less than the keyboard
    /// does, so the SERVER row went under the keyboard with the rows above it
    /// already folded.
    private var foldedWhileTypingShort: [UIView] = []
    /// How far the docked software keyboard reaches up from the view's bottom
    /// edge, and the constraint that keeps the control block above it. Kept
    /// across a scale change, which builds the block (and the constraint) anew.
    private var keyboardLift: CGFloat = 0
    private var keyboardBottom: NSLayoutConstraint?

    /// The modes worth a segment on a receiver this size. RAW and DSB exist in
    /// the mode list but are not what anyone reaches for on an iPad, and eight
    /// segments across a phone-width layout are unreadable.
    private static let shownModes = [0, 1, 2, 4, 6, 5]  // NFM WFM AM USB LSB CW

    /// What the layout actually has to fit into. On an iPad that is not the
    /// screen: Stage Manager and Split View hand the scene a window of their
    /// own choosing, and "the port box is cut off" is a report about that
    /// window, not about the panel. Logged so the size can be read off the
    /// device instead of guessed from a description.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // A turn later: this runs when the root view's own subviews have
        // their frames, and the trace is two stacks further down, still at
        // whatever it had before. By the next turn the pass has reached it.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let size = self.view.bounds.size
            let key = (window: size, trace: self.spectrum.bounds.height)
            guard key != self.laidOut else { return }
            self.laidOut = key
            let screen = self.view.window?.windowScene?.screen.bounds.size ?? .zero
            // Everything that is not the trace has a fixed height; what the
            // trace is left with is the slack, and the keyboard has to fit
            // inside it.
            let fixed = size.height - self.spectrum.bounds.height
            appLog("[ui] window %.0f x %.0f pt (screen %.0f x %.0f), scale %@ = %.2f, fixed %.0f (controls %.0f) trace %.0f, keyboard guide top %.0f",
                  size.width, size.height, screen.width, screen.height,
                  self.radio.config.uiScale, UI.scale, fixed,
                  self.controlsBlock?.bounds.height ?? 0, self.spectrum.bounds.height,
                  self.view.keyboardLayoutGuide.layoutFrame.minY)
        }
    }

    override func viewDidLoad() {
        // Another device's preset edit, written in by sync.
        SyncClient.shared.onPresetsChanged = { [weak self] in self?.reloadPresets() }
        super.viewDidLoad()
        // Audio-path instrumentation, off unless asked for (as on the Mac).
        // Read with `devicectl device process launch --console`.
        if ProcessInfo.processInfo.environment["DECKRX_AUDIO_DIAG"] == "1" {
            radio.startAudioDiag()
        }
        if ProcessInfo.processInfo.environment["DECKRX_RETUNE_SELFTEST"] == "1" {
            retuneSelfTest()
        }
        // Before anything is built: every constant and font size below is baked
        // in at construction, the way the Mac window bakes them (main.swift:1192).
        // The iPad mini (744 pt short side) does not fit at "max": the station
        // line went off the top, the clocks off the right and STATUS off the
        // bottom (measured: fixed 524 + trace floor 220 against 744). Once,
        // on such a screen, a config still on the default steps down to
        // "middle" (fixed 480, trace 264 — everything shows). The flag keeps
        // it once: a later choice of "max" in Options stays.
        let screen = UIScreen.main.bounds.size
        if min(screen.width, screen.height) < 800,
           !UserDefaults.standard.bool(forKey: "uiScaleShortScreenApplied") {
            UserDefaults.standard.set(true, forKey: "uiScaleShortScreenApplied")
            if radio.config.uiScale == "max" {
                radio.config.uiScale = "middle"
                radio.config.save()
            }
        }
        UI.scale = UI.from(radio.config.uiScale)
        freshViews()
        // The keyboard's height comes from the system's own notice of where it
        // will be. On iPadOS 27 (iPad Pro 12.9, 2026-10-23) keyboardLayoutGuide
        // stayed on the bottom edge (top 999) while the notice put the keyboard
        // at 526, so the SERVER row was typed into from under the keyboard
        // again, as before 83e6312. Only a keyboard sitting on the bottom edge
        // lifts the block; a floating one, which ends anywhere, does not.
        for name in [UIResponder.keyboardWillChangeFrameNotification,
                     UIResponder.keyboardWillHideNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let self else { return }
                var lift: CGFloat = 0
                if n.name != UIResponder.keyboardWillHideNotification,
                   let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                    let local = self.view.convert(end, from: nil)
                    if local.maxY >= self.view.bounds.maxY - 1 {
                        lift = max(0, self.view.bounds.maxY - local.minY)
                    }
                }
                guard lift != self.keyboardLift else { return }
                self.keyboardLift = lift
                self.keyboardBottom?.constant = -lift
                UIView.animate(withDuration: 0.2) { self.view.layoutIfNeeded() }
            }
        }
        view.backgroundColor = Pal.bg
        buildUI()
        // Layout check for the software keyboard, which the simulator cannot be
        // tapped into from a script: DECK_RX_FOCUS=host|port puts the cursor in
        // that box a moment after launch, so the keyboard comes up on its own.
        if let f = ProcessInfo.processInfo.environment["DECK_RX_FOCUS"] {
            // The boxes only take a cursor with the link off (c127950), and
            // the app dials at launch, so the check disconnects first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.radio.disconnect()
                self?.refresh()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    _ = (f == "port" ? self?.portField : self?.hostField)?.becomeFirstResponder()
                }
            }
        }

        radio.onState = { [weak self] in self?.refresh() }
        // The same 4 Hz the Mac window runs on. RSSI and SNR move with the
        // signal rather than with connection state, so onState alone leaves
        // the readout frozen at the -120 it starts life with.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        // Audio is the reason the app is open. The Mac app has a switch for it
        // because it also serves a plugin that may want silence; here, a
        // receiver that has to be told to make sound is just a bug with a
        // control on it.
        // The receiver's own frames, straight into the display — the same wiring
        // the standalone Mac app uses.
        radio.onFrame = { [weak self] frame in
            DispatchQueue.main.async { self?.spectrum.accept(frame) }
        }
        rebuildMarkers()
        syncAutoFft()
        radio.audioEnabled = true
        // No slider here: the iPad's own volume buttons are the volume
        // control, so the app hands the mixer full scale and gets out of the
        // way. Two attenuators in series only cost headroom and confuse which
        // one is turned down.
        radio.volume = 1
        radio.mode = radio.config.mode
        refresh()

        // Its own receiver, from the moment there is something on screen —
        // the same rule the Mac's standalone bundle now follows. A refused
        // connection lands in the status line rather than happening before
        // there is anywhere to show it, and the CONNECT button is there to
        // drop the link. There is nothing else to be: this app has no plugin
        // to borrow a receiver from, and waiting to be asked only meant one
        // more tap before the radio worked. `autoAudio` is not consulted here
        // — audio is already on, for the reason above.
        connectNow()
    }

    // MARK: layout

    private func buildUI() {
        // Two boxes, because they are two things: an address is typed once and
        // a port almost never, and one field holding "host:port" made the pair
        // a format to obey rather than a pair of values. Sized for what goes in
        // them — the address box took every point the row had left, which on a
        // landscape iPad is most of it.
        showAddress()
        for f in [hostField, portField] {
            // Square and sunk, the height of the keys beside it: a rounded
            // system box in a row of square keys was the one thing in the
            // block from a different panel.
            f.borderStyle = .none
            f.backgroundColor = Pal.sunken
            f.layer.borderWidth = 1
            f.layer.borderColor = Pal.rule.cgColor
            f.leftView = UIView(frame: CGRect(x: 0, y: 0, width: S(8), height: 1))
            f.leftViewMode = .always
            f.heightAnchor.constraint(equalToConstant: keyH).isActive = true
            f.textColor = Pal.text
            f.font = xMono(S(15))
            f.autocapitalizationType = .none
            f.autocorrectionType = .no
            f.returnKeyType = .go
            f.clearButtonMode = .whileEditing
            f.addTarget(self, action: #selector(hostEntered), for: .editingDidEndOnExit)
            f.addTarget(self, action: #selector(serverEditing(_:)), for: .editingDidBegin)
            f.addTarget(self, action: #selector(serverEditing(_:)), for: .editingDidEnd)
        }
        // Widths come from the grid (see `gridConstraints`): the port is one
        // column, the address takes the two that are left in its frame.
        hostField.keyboardType = .URL
        hostField.setContentHuggingPriority(.init(1), for: .horizontal)
        hostField.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        // No return key on a number pad, so this one is committed by Connect.
        portField.keyboardType = .numberPad
        styleAsKey(sourceButton)
        sourceButton.showsMenuAsPrimaryAction = true
        refreshSourceMenu()
        // Return connects and puts the keyboard away, which is the whole
        // reason the field is being typed into.
        optionsButton.setTitle("Options", for: .normal)
        styleAsKey(optionsButton)
        optionsButton.addTarget(self, action: #selector(showOptions), for: .touchUpInside)

#if DRM_ENABLED
        // Beside Options because it is the same kind of thing: a panel that
        // opens over the receiver and leaves it running underneath.
        drmButton.setTitle("DRM", for: .normal)
        styleAsKey(drmButton)
        drmButton.addTarget(self, action: #selector(showDrm), for: .touchUpInside)
#endif

        connectButton.setTitle("Connect", for: .normal)
        // A key like the others, lit while the link is wanted: the toggle the
        // locked address boxes beside it wait on, first in the group.
        styleAsKey(connectButton, led: .off)
        connectButton.addTarget(self, action: #selector(toggleConnection), for: .touchUpInside)

        // The keys' size (2026-11-16): at 13 it was the smallest type in the
        // block and the one line in it that changes.
        statusLabel.font = xMono(S(15))
        statusLabel.textColor = Pal.faint
        // One line that gives up size before it gives up its end: the audio
        // key shares the row now, and a second line made the row taller than
        // the key beside it.
        statusLabel.numberOfLines = 1
        statusLabel.adjustsFontSizeToFitWidth = true
        statusLabel.minimumScaleFactor = 0.6
        statusLabel.lineBreakMode = .byTruncatingTail

        // Monospaced digits, or every tune shifts the whole readout sideways.
        stationLabel.font = .systemFont(ofSize: S(20))
        stationLabel.textColor = Pal.dim
        stationLabel.lineBreakMode = .byTruncatingTail

        bwButton.titleLabel?.font = xMono(S(17), .medium)
        bwButton.tintColor = Pal.text
        bwButton.setTitleColor(Pal.text, for: .normal)
        bwButton.setTitleColor(Pal.text, for: .disabled)
        bwButton.showsMenuAsPrimaryAction = true
        bwButton.setContentHuggingPriority(.required, for: .horizontal)
        bwButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        bwMenuKey = ""

        // The step is a control, not a caption: it says what the keys beside it
        // are multiples of, and picking a different one is the only way to
        // change what they do. The Mac has had a step control since it had a
        // toolbar; this column had the number and no way to move it.
        // A key in the row's seventh column, with the menu mark the source key
        // carries: it opens a list rather than moving the receiver.
        styleAsKey(stepButton)
        stepButton.showsMenuAsPrimaryAction = true
        stepMenuKey = ""     // the button is fresh; fill it on the next refresh

        // A speaker with or without a slash through it, rather than a word
        // that changes: the state is the icon, and the key no longer has to be
        // wide enough for the longer of two words it might be showing.
        styleAsKey(muteButton, led: .on(Self.ledGreen))
        muteButton.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: S(15), weight: .medium), forImageIn: .normal)
        muteButton.setImage(Self.speaker(muted: false), for: .normal)
        muteButton.addTarget(self, action: #selector(toggleMute), for: .touchUpInside)

        freqView.onTune = { [weak self] hz in
            guard let self else { return }
            self.radio.setFrequency(UInt32(max(0, hz)))
            self.refresh()
        }
        freqView.translatesAutoresizingMaskIntoConstraints = false
        // The digit size comes from the height, and the width follows from it.
        // At 84 the readout ran most of the way across a landscape column and
        // left the meters beside it looking like an afterthought; the iPad is
        // held landscape, so the header has to share the width rather than let
        // one thing take it.
        freqView.heightAnchor.constraint(equalToConstant: S(62)).isActive = true
        freqView.setContentHuggingPriority(.required, for: .horizontal)
        freqView.setContentCompressionResistancePriority(.required, for: .horizontal)

        spectrum.translatesAutoresizingMaskIntoConstraints = false
        // The same scale the Mac reads it on, so a signal that looks strong on
        // one looks strong on the other.
        spectrum.dbFloor = Float(radio.config.spectrumDbFloor)
        spectrum.dbCeil = Float(radio.config.spectrumDbCeil)
        spectrum.zoom = radio.config.spectrumZoom
        spectrum.wfTargetSeconds = radio.config.waterfallSeconds
        spectrum.spectrumFraction = CGFloat(radio.config.spectrumSplit)
        spectrum.idleCenterHz = radio.config.frequencyHz
        spectrum.idleSpanHz = radio.config.spectrumSpanHz
        spectrum.onSplitChanged = { [weak self] f in
            guard let self else { return }
            self.radio.config.spectrumSplit = Double(f)
            self.radio.config.save()
        }
        // Drag the rail between trace and waterfall, as on the Mac. A pan
        // recogniser rather than the view's own mouse handling: a touch has no
        // hover and no cursor, so the view leaves the gesture to whoever owns
        // the screen it is on.
        let split = UIPanGestureRecognizer(target: self, action: #selector(splitDragged(_:)))
        spectrum.addGestureRecognizer(split)
        spectrum.addGestureRecognizer(UITapGestureRecognizer(target: self,
                                                             action: #selector(spectrumTapped(_:))))
        // Touch-down, so a tap can be aimed before it is taken. It watches the
        // same touch the other two do, which needs the delegate below.
        let press = UILongPressGestureRecognizer(target: self, action: #selector(spectrumTouched(_:)))
        press.minimumPressDuration = 0
        press.delegate = self
        spectrum.addGestureRecognizer(press)

        for (m, tint) in [(sMeter, Pal.accent), (nMeter, Pal.blue)] {
            m.tint = tint
            m.translatesAutoresizingMaskIntoConstraints = false
            m.heightAnchor.constraint(equalToConstant: S(30)).isActive = true
            // A definite width, as the Mac window gives them. Left to take
            // whatever the station name does not, the meters were re-measured
            // on every refresh and their scale moved under the reading.
            let wide = m.widthAnchor.constraint(equalToConstant: S(360))
            // Below a label's own resistance to being squeezed (750): on the
            // iPad mini with the preset pane out the header is short of room,
            // and at the same priority it was the clocks that lost — their
            // seconds cut to an ellipsis — rather than the meters giving up
            // some of a scale that reads the same at any length.
            wide.priority = UILayoutPriority(700)
            wide.isActive = true
            m.widthAnchor.constraint(greaterThanOrEqualToConstant: S(160)).isActive = true
        }
        // The name is what gives way when the header is tight, not the meters
        // and not the readout.
        stationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stationLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sMeter.ticks = [(0, "-100"), (2.0 / 9, "-80"), (4.0 / 9, "-60"),
                        (6.0 / 9, "-40"), (8.0 / 9, "-20")]
        nMeter.ticks = [(0, "0"), (0.25, "15"), (0.5, "30"), (0.75, "45"), (1, "60")]

        presetTable.translatesAutoresizingMaskIntoConstraints = false
        presetTable.dataSource = self
        presetTable.delegate = self
        presetTable.addGestureRecognizer(
            UILongPressGestureRecognizer(target: self, action: #selector(presetLongPressed(_:))))
        presetTable.backgroundColor = Pal.panel
        presetTable.separatorStyle = .none
        // A fallback only; heightForRowAt gives the two kinds of row their own.
        presetTable.rowHeight = S(28)
        presetTable.register(UITableViewCell.self, forCellReuseIdentifier: "p")
        presets = Receiver.presets()

        addPresetButton.setTitle("+ Add", for: .normal)
        addPresetButton.titleLabel?.font = xMono(S(15), .medium)
        addPresetButton.addTarget(self, action: #selector(addCurrentAsPreset), for: .touchUpInside)
        editPresetsButton.setTitle("Edit", for: .normal)
        editPresetsButton.titleLabel?.font = xMono(S(15))
        editPresetsButton.addTarget(self, action: #selector(togglePresetEditing), for: .touchUpInside)

        // Left column: what to listen to. Right column: what is being heard.
        // The iPad is landscape most of the time it is a receiver, and a single
        // scrolling column would put the spectrum below the fold.
        // Header as a row, the way the Mac window has it: what is tuned on the
        // left, how well it is coming in on the right. Stacked, the readout and
        // the two meters ate a third of a landscape screen between them.
        // The pilot, when there is one to report. Outlined rather than filled,
        // and the only red in the header — the same badge the Mac window puts
        // beside its readout, for the same reason: stereo is a property of what
        // is being received, not a setting, and it belongs where the frequency
        // is rather than in a list of controls.
        stereoBadge.text = "STEREO"
        stereoBadge.sizingText = "STEREO"
        stereoBadge.font = xMono(S(15), .black)
        stereoBadge.textColor = stereoRed
        stereoBadge.layer.borderColor = stereoRed.cgColor
        // On WFM it is also the STEREO / MONO switch for the tuned station.
        stereoBadge.isUserInteractionEnabled = true
        stereoBadge.addGestureRecognizer(UITapGestureRecognizer(target: self,
                                                                action: #selector(stereoTapped)))
        stereoBadge.layer.borderWidth = 1.5
        stereoBadge.layer.cornerRadius = S(4)
        stereoBadge.isHidden = true
        stereoBadge.setContentHuggingPriority(.required, for: .horizontal)
        // Under the readout rather than beside it. The readout's width follows
        // its own digits, so a badge placed after it lands wherever the
        // frequency happens to end — half a panel away on a long one. The line
        // below it starts where the digits start, every time.
        modeChip.font = xMono(S(17), .medium)
        modeChip.textColor = Pal.text
        modeChip.setContentHuggingPriority(.required, for: .horizontal)
        // The caption at the value's own size, as the Mac has it.
        let bwCaption = sLabel("BW")
        bwCaption.font = xMono(S(17))
        let detail = row([modeChip, stereoBadge, bwCaption, bwButton])
        detail.spacing = S(6)
        let tuned = UIStackView(arrangedSubviews: [stationLabel, freqView, detail])
        tuned.axis = .vertical
        tuned.alignment = .leading
        tuned.spacing = S(2)
        // The margin is zero until the pane is put away, when it keeps the
        // readout clear of the switch that then sits over this corner.
        tuned.isLayoutMarginsRelativeArrangement = true
        tuned.directionalLayoutMargins = .zero
        tunedStack = tuned
        let meters = UIStackView(arrangedSubviews: [
            row([sLabel("S"), sMeter]),
            row([sLabel("N"), nMeter]),
        ])
        meters.axis = .vertical
        meters.spacing = S(6)
        // The clocks sit where the Mac window puts them: the right end of the
        // top row. Stacked rather than side by side, because two 19 character
        // stamps in a row would take the width the meters need on a screen this
        // shape.
        for c in [clockJST, clockUTC] {
            c.font = xMono(S(15))
            c.setContentHuggingPriority(.required, for: .horizontal)
            c.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        clockJST.textColor = Pal.text
        clockUTC.textColor = Pal.dim
        let clocks = UIStackView(arrangedSubviews: [
            row([caption("JST"), clockJST]),
            row([caption("UTC"), clockUTC]),
        ])
        clocks.axis = .vertical
        clocks.alignment = .trailing
        clocks.spacing = S(2)
        clocks.setContentHuggingPriority(.required, for: .horizontal)

        let header = UIStackView(arrangedSubviews: [tuned, meters, clocks])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = S(20)
        tuned.setContentHuggingPriority(.required, for: .horizontal)

        // MAX above MIN beside the trace, because that is how the dB scale down
        // its left runs. Horizontal, the pair moved against the numbers they
        // set — the same reason the Mac window puts them on a vertical rail.
        for (h, tag) in [(ceilRail, 2), (floorRail, 3)] {
            h.translatesAutoresizingMaskIntoConstraints = false
            h.widthAnchor.constraint(equalToConstant: S(52)).isActive = true
            h.slider.tag = tag
            h.slider.isContinuous = true
            fitFaderCap(h.slider)
            h.slider.addTarget(self, action: #selector(displayChanged(_:)), for: .valueChanged)
            displaySliders[tag] = h.slider
        }
        // Both rails travel 0 .. -160 dB as SDR++'s MAX / MIN do, kept 10 dB
        // apart by displayChanged (split at -60 until 2026-10-06).
        ceilRail.slider.minimumValue = -160; ceilRail.slider.maximumValue = 0
        ceilRail.slider.value = Float(radio.config.spectrumDbCeil)
        floorRail.slider.minimumValue = -160; floorRail.slider.maximumValue = 0
        floorRail.slider.value = Float(radio.config.spectrumDbFloor)
        let rail = UIStackView(arrangedSubviews: [ceilRail, floorRail])
        rail.axis = .vertical
        rail.distribution = .fillEqually
        rail.spacing = S(4)
        let plot = UIStackView(arrangedSubviews: [spectrum, rail])
        plot.axis = .horizontal
        plot.spacing = S(6)

        // Two stacks, not one. Everything from BAND down is a block that sits
        // on the bottom edge of the pane; the header, the trace and the display
        // rail take what is left above it. As one stack, where that block ended
        // up depended on which arranged subview the layout chose to hand the
        // spare height to — and the answer was the group boxes, a few points
        // each, which is what left the column spread out instead of packed
        // down.
        let bandBox = boxed("BAND", bandRow())
        // The keys are multiples of the step, and nothing said so: -100 on
        // medium wave is 900 kHz and on FM it is 10 MHz. The step goes in the
        // box with them, where it is the unit of what is beside it, rather than
        // under the readout where it was a number on its own.
        let tunes = tuneRow()
        tunes.addArrangedSubview(stepButton)
        let tuneBox = boxed("TUNE", tunes)
        // Seven columns down the whole block (2026-11-16). BAND fills them;
        // TUNE is six keys and the step; MODE is six keys and the audio key in
        // a frame of its own in the seventh — mute is not a seventh mode, so
        // it does not go in the MODE box; SERVER is five (the address takes
        // two) with Options and DRM in the last two.
        let modeBox = boxed("MODE", modeKeys())
        // (2026-11-17: the audio key went to the block's bottom right corner,
        // beside the status; Options took the column it left here, and DRM the
        // one below it, so the seventh column is the block's own keys.)
        let modeRow = framePair(modeBox, bare(optionsButton))
        let displayBox = boxed("DISPLAY", displayRow())
        foldedWhileTyping = [displayBox, bandBox, tuneBox, modeRow]
        let controls = UIStackView(arrangedSubviews: [
            bandBox,
            tuneBox,
            modeRow,
            serverRow(),
            // Named and framed like everything above it: it is the one thing in
            // the column that says whether any of the rest is doing anything.
            statusRow(),
        ])
        controls.axis = .vertical
        // 2026-10-13: keys 40 -> 30 (TUNE 56 -> 40) and the gaps 10 -> 6, so
        // the trace gets the height (the iPad mini had 264 pt of it at middle).
        controls.spacing = boxGap
        controls.translatesAutoresizingMaskIntoConstraints = false
        controlsBlock = controls

        foldedWhileTypingShort = [header, plot]
        let right = UIStackView(arrangedSubviews: [header, plot, displayBox])
        right.axis = .vertical
        right.spacing = S(10)
        right.translatesAutoresizingMaskIntoConstraints = false
        // The spectrum takes what the rest of the column leaves.
        spectrum.setContentHuggingPriority(.init(1), for: .vertical)
        spectrum.setContentCompressionResistancePriority(.init(200), for: .vertical)
        // And on the view the column actually holds. `right` hands its spare
        // height to whichever arranged subview hugs least, and that is `plot`,
        // not the spectrum inside it — with everything at the default 250 the
        // slack went into the group boxes, which grew a few points each rather
        // than the trace growing by all of it. The groups refuse it now and the
        // plot takes it, so the column packs down from BAND and the trace gets
        // the rest.
        plot.setContentHuggingPriority(.init(1), for: .vertical)
        plot.setContentCompressionResistancePriority(.init(200), for: .vertical)
        for v in right.arrangedSubviews where v !== plot {
            v.setContentHuggingPriority(.required, for: .vertical)
        }
        for v in controls.arrangedSubviews {
            v.setContentHuggingPriority(.required, for: .vertical)
        }
        // High, not required. The keyboard is the case: with it up the block
        // below has to rise by its height, and at the two larger scales the
        // header, the rail and the block already add up to more than the
        // screen leaves above it. Every other height in the column is a fixed
        // constant, so the trace is the one thing that can give, and a
        // required floor here meant UIKit dropped a constraint of its own
        // choosing instead — the SERVER row behind the keyboard, the port box
        // cut off while it was being typed into. With the keyboard down the
        // floor holds as before.
        let traceFloor = spectrum.heightAnchor.constraint(greaterThanOrEqualToConstant: S(220))
        traceFloor.priority = .defaultHigh
        traceFloor.isActive = true

        let presetTitle = UILabel()
        presetTitle.text = "PRESET"
        presetTitle.font = xMono(S(15), .bold)
        presetTitle.textColor = Pal.faint
        presetTitle.setContentHuggingPriority(.required, for: .horizontal)
        // In the bar rather than on a line of its own: a heading that cost a
        // row's height would undo the tightening below it.
        // The Mac's ◀ PRESET / PRESET ▶ pads, beside the heading of the list
        // they walk through rather than in the TUNE box, which has no width to
        // spare at the larger text scales.
        let presetKeys = [-1, 1].map { dir -> UIButton in
            let b = padButton(dir < 0 ? "◀" : "▶", height: S(34))
            b.tag = dir
            b.addTarget(self, action: #selector(presetStepTapped(_:)), for: .touchUpInside)
            return b
        }
        // The two keys take the bar's spare width between the heading and
        // + Add, rather than sitting at 36 pt with a gap beside them.
        let presetKeyRow = row(presetKeys)
        presetKeyRow.distribution = .fillEqually
        presetKeyRow.spacing = S(6)
        presetKeyRow.setContentHuggingPriority(.init(1), for: .horizontal)
        let presetBar = row([presetTitle, presetKeyRow, addPresetButton, editPresetsButton])
        // Tighter than the default row: with the two keys in it the heading was
        // the thing that gave, cut to "PRES…".
        presetBar.spacing = S(6)
        presetTitle.setContentCompressionResistancePriority(.required, for: .horizontal)
        for b in [addPresetButton, editPresetsButton] {
            b.setContentHuggingPriority(.required, for: .horizontal)
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        presetBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(presetBar)
        view.addSubview(presetTable)
        view.addSubview(right)
        view.addSubview(controls)
        // The pane switch: first at the top left, and it stays there when the
        // pane goes, so there is always something to bring it back with. Grey,
        // as on the Mac — it is a layout switch, not a receiver state.
        let paneW = S(40), paneGap = S(6)
        panePad.setImage(UIImage(systemName: "sidebar.left",
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: S(17), weight: .medium)),
                         for: .normal)
        panePad.backgroundColor = Pal.band
        panePad.layer.cornerRadius = S(6)
        panePad.tintColor = Pal.dim
        panePad.accessibilityIdentifier = "panePad"
        panePad.accessibilityLabel = "Show or hide the preset pane"
        panePad.addTarget(self, action: #selector(panePadTapped), for: .touchUpInside)
        panePad.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panePad)
        let g = view.safeAreaLayoutGuide
        let barLeading = presetBar.leadingAnchor.constraint(
            equalTo: g.leadingAnchor, constant: S(8) + paneW + paneGap)
        let tableLeading = presetTable.leadingAnchor.constraint(equalTo: g.leadingAnchor)
        presetBarLeadingC = barLeading
        presetTableLeadingC = tableLeading
        NSLayoutConstraint.activate([
            panePad.topAnchor.constraint(equalTo: g.topAnchor, constant: S(8)),
            panePad.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: S(8)),
            panePad.widthAnchor.constraint(equalToConstant: paneW),
            panePad.heightAnchor.constraint(equalTo: presetBar.heightAnchor),
            // And they start on the same line as well.
            presetBar.topAnchor.constraint(equalTo: g.topAnchor, constant: S(8)),
            barLeading,
            presetBar.widthAnchor.constraint(equalToConstant: S(284) - paneW - paneGap),
            presetTable.topAnchor.constraint(equalTo: presetBar.bottomAnchor, constant: S(4)),
            tableLeading,
            presetTable.bottomAnchor.constraint(equalTo: g.bottomAnchor),
            presetTable.widthAnchor.constraint(equalToConstant: S(300)),

            right.topAnchor.constraint(equalTo: g.topAnchor, constant: S(8)),
            right.leadingAnchor.constraint(equalTo: presetTable.trailingAnchor, constant: S(14)),
            right.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -S(14)),
            controls.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            // The block starts where the display rail ends, and the trace above
            // gives up whatever height that leaves.
            controls.topAnchor.constraint(equalTo: right.bottomAnchor, constant: S(10)),
        ])
        // Two bottoms: normally the safe area — flush with the preset table's
        // own bottom, since two columns ending on different lines reads as one
        // of them having been pushed up — but never under the keyboard. The
        // host field is in this block, so typing an address put the keyboard
        // straight over the characters being typed; when it is up the whole
        // block rises and the trace above gives up the height.
        let restBottom = controls.bottomAnchor.constraint(equalTo: g.bottomAnchor)
        restBottom.priority = UILayoutPriority(999)
        restBottom.isActive = true
        // Right on the keyboard, not eight points clear of it. The clearance
        // cost nothing while the keyboard was up and everything while it was
        // down: with the guide sitting on the view's bottom edge, a required
        // "eight points above it" outranks the equality that puts this block on
        // the safe-area line, and the block was lifted by the difference — the
        // step against the preset table, which has no such constraint and does
        // reach the line.
        controls.bottomAnchor.constraint(
            lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor).isActive = true
        // The same, from the keyboard notices (see viewDidLoad): the guide
        // alone no longer moves on iPadOS 27.
        keyboardBottom = controls.bottomAnchor.constraint(
            lessThanOrEqualTo: view.bottomAnchor, constant: -keyboardLift)
        keyboardBottom?.isActive = true

        // The grid, now that every key has an ancestor in common. One BAND key
        // is the column; each key that stands outside a full row of seven is
        // tied to it, and what is left in its frame (the address, the six MODE
        // keys) takes up the remainder — which is the same width by
        // construction, see `gridGap`.
        if let column = bandButtons.first {
            var cells: [UIView] = [connectButton, sourceButton, portField, muteButton, optionsButton]
#if DRM_ENABLED
            cells.append(drmButton)
#endif
            for c in cells {
                c.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            }
        }
    }

    /// The left pane out, or back. The right column is hung off the table's
    /// trailing edge, so moving the table is what hands it the width.
    @objc private func panePadTapped() {
        paneShown.toggle()
        let paneW = S(40), paneGap = S(6)
        let out = -(S(300) + S(8) + paneW + paneGap)
        presetBarLeadingC?.constant = (paneShown ? 0 : out) + S(8) + paneW + paneGap
        presetTableLeadingC?.constant = paneShown ? 0 : -S(300)
        // Hidden, the column starts S(14) in and the switch ends at S(8) + its
        // width; the readout starts a gap past that.
        tunedStack?.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: 0, leading: paneShown ? 0 : paneW + S(4), bottom: 0, trailing: 0)
        panePad.tintColor = paneShown ? Pal.dim : Pal.faint
        UIView.animate(withDuration: 0.18, delay: 0, options: .curveEaseOut) {
            self.view.layoutIfNeeded()
        }
    }

    /// One height, one typeface, one pitch for every key in the block below
    /// the trace (2026-11-16). They had grown up a row at a time — 30 and 40
    /// points tall, 15 and 18 point type, seven different widths — and the
    /// column read as five unrelated strips.
    private var keyH: CGFloat { S(32) }
    private var keyFont: XFont { xMono(S(15), .medium) }
    /// The frame's inset and the gap between two frames in a row.
    private var boxPad: CGFloat { S(5) }
    private var boxGap: CGFloat { S(6) }
    /// Between two keys. Not a number of its own: a key in a frame beside
    /// another frame is on the same seven-column grid as a row in one frame
    /// only when the pitch is the gap plus both insets.
    private var gridGap: CGFloat { boxGap + 2 * boxPad }

    /// The lamp in a key that has a state to show. BAND, MODE, Connect and the
    /// audio key carry one; a key that only does something when pressed has no
    /// slot at all, so an unlit slot always means "not this one".
    enum Led: Equatable {
        case none, off, on(XColor)
        var hasSlot: Bool { self != .none }
    }

    private static var faceCache: [String: UIImage] = [:]

    /// The face of a key, drawn rather than tinted: a domed grey cap with a
    /// lit top edge and a dark front wall, sitting in a black well cut into
    /// the panel. The state is a lamp let into the cap, not the colour of the
    /// cap — a row of grey keys with one bar of light in it, where a row with
    /// one key washed green was hard to tell from a row with none.
    ///
    /// Drawn once at 44 by 32 and stretched from the middle, so the edges, the
    /// well and the ends of the lamp keep their size at any key width. Pressed,
    /// the cap goes down into the well: the front wall all but disappears and
    /// the face darkens.
    private func keyFace(_ led: Led, pressed: Bool = false) -> UIImage {
        var key = pressed ? "p" : "u"
        switch led {
        case .none: key += "n"
        case .off: key += "o"
        case .on(let c):
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            c.getRed(&r, green: &g, blue: &b, alpha: &a)
            key += String(format: "%.3f,%.3f,%.3f", r, g, b)
        }
        if let hit = Self.faceCache[key] { return hit }
        func hex(_ v: UInt32, _ a: CGFloat = 1) -> CGColor {
            XColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                   blue: CGFloat(v & 0xFF) / 255, alpha: a).cgColor
        }
        let W: CGFloat = 44, H: CGFloat = 32
        let space = CGColorSpaceCreateDeviceRGB()
        let img = UIGraphicsImageRenderer(size: CGSize(width: W, height: H)).image { ctx in
            let c = ctx.cgContext
            // The well: black all round, and the panel's edge catching the
            // light along the bottom of it.
            c.setFillColor(hex(0x050506)); c.fill(CGRect(x: 0, y: 0, width: W, height: H))
            c.setFillColor(hex(0x3A3D45)); c.fill(CGRect(x: 0, y: H - 1, width: W, height: 1))
            let wall: CGFloat = pressed ? 1 : 3
            let top: CGFloat = pressed ? 4 : 2
            let faceR = CGRect(x: 2, y: top, width: W - 4, height: H - 2 - wall - top)
            c.saveGState()
            c.clip(to: faceR)
            // Dark enough that the lamp is the brightest thing on the key: at
            // #8A909D down to #2C2F37 the cap was lighter than the legend
            // needed and the orange had nothing to stand against.
            let stops: [UInt32] = pressed ? [0x3A3D46, 0x32353D, 0x2A2C33, 0x222429]
                                          : [0x5E636E, 0x474B55, 0x363940, 0x212329]
            if let g = CGGradient(colorsSpace: space, colors: stops.map { hex($0) } as CFArray,
                                  locations: [0, 0.22, 0.6, 1]) {
                c.drawLinearGradient(g, start: CGPoint(x: 0, y: faceR.minY),
                                     end: CGPoint(x: 0, y: faceR.maxY), options: [])
            }
            // The ends fall away, which is what makes the middle read as raised.
            for (x0, x1) in [(faceR.minX, faceR.minX + 8), (faceR.maxX, faceR.maxX - 8)] {
                if let g = CGGradient(colorsSpace: space,
                                      colors: [hex(0x000000, 0.32), hex(0x000000, 0)] as CFArray,
                                      locations: [0, 1]) {
                    c.drawLinearGradient(g, start: CGPoint(x: x0, y: 0),
                                         end: CGPoint(x: x1, y: 0), options: [])
                }
            }
            c.restoreGState()
            c.setFillColor(hex(pressed ? 0x4A4E58 : 0x8E939E))
            c.fill(CGRect(x: faceR.minX, y: faceR.minY, width: faceR.width, height: 1))
            c.setFillColor(hex(0x17181C))
            c.fill(CGRect(x: faceR.minX, y: faceR.maxY, width: faceR.width, height: wall))
            guard led.hasSlot else { return }
            // Right under the cap's top edge, which leaves the legend a clear
            // gap below it: two points lower and the glow sat on the capitals.
            let slot = CGRect(x: faceR.minX + 7, y: faceR.minY + 2, width: faceR.width - 14, height: 3)
            if case .on(let col) = led {
                // The colour itself and nothing over it. Any white worked in
                // as a highlight is what made the lamp pale; the glow is drawn
                // twice so it is the colour that spreads, not a haze of it.
                c.saveGState()
                c.setShadow(offset: .zero, blur: 5, color: col.cgColor)
                c.setFillColor(col.cgColor); c.fill(slot); c.fill(slot)
                c.restoreGState()
            } else {
                c.setFillColor(hex(0x0D0E10)); c.fill(slot)
                c.setFillColor(hex(0xFFFFFF, 0.14))
                c.fill(CGRect(x: slot.minX, y: slot.maxY, width: slot.width, height: 1))
            }
        }
        let out = img.resizableImage(withCapInsets: UIEdgeInsets(top: 13, left: 16, bottom: 8, right: 16),
                                     resizingMode: .stretch)
            .withRenderingMode(.alwaysOriginal)
        Self.faceCache[key] = out
        return out
    }

    /// `t` of `a` over `b`.
    private static func mix(_ a: XColor, _ b: XColor, _ t: CGFloat) -> XColor {
        var ra: CGFloat = 0, ga: CGFloat = 0, ba: CGFloat = 0, aa: CGFloat = 1
        var rb: CGFloat = 0, gb: CGFloat = 0, bb: CGFloat = 0, ab: CGFloat = 1
        a.getRed(&ra, green: &ga, blue: &ba, alpha: &aa)
        b.getRed(&rb, green: &gb, blue: &bb, alpha: &ab)
        return XColor(red: ra * t + rb * (1 - t), green: ga * t + gb * (1 - t),
                      blue: ba * t + bb * (1 - t), alpha: 1)
    }

    /// A key, not a pill: square corners, a cap in a well, and a shadow under
    /// it. Every key in the block takes the one height and the one typeface
    /// unless it says otherwise.
    private func styleAsKey(_ b: UIButton, led: Led = .none, height: CGFloat? = nil) {
        b.titleLabel?.font = keyFont
        // A key is as wide as its column, not as its word: on the iPad mini
        // the longest titles give up a little size rather than their ends.
        b.titleLabel?.adjustsFontSizeToFitWidth = true
        b.titleLabel?.minimumScaleFactor = 0.5
        b.titleLabel?.lineBreakMode = .byClipping
        b.setTitleColor(Pal.text, for: .normal)
        b.tintColor = Pal.text
        b.backgroundColor = .clear
        b.layer.cornerRadius = 0
        b.layer.shadowColor = XColor.black.cgColor
        b.layer.shadowOpacity = 0.7
        b.layer.shadowRadius = S(3)
        b.layer.shadowOffset = CGSize(width: 0, height: S(3))
        b.heightAnchor.constraint(equalToConstant: height ?? keyH).isActive = true
        face(b, led)
    }

    /// `.custom`, not `.system`: a system button draws its own tinted plate
    /// behind a selected key, and once the keys were made 30 pt tall that
    /// plate showed as blue above and below every lit key on the iPad Pro.
    /// The connect and mute keys are `.custom` for the same reason.
    private func padButton(_ title: String, led: Led = .none, height: CGFloat? = nil) -> UIButton {
        let b = UIButton(type: .custom)
        b.setTitle(title, for: .normal)
        styleAsKey(b, led: led, height: height)
        return b
    }

    /// Every state at once, so a key that is both lit and held still looks like
    /// a key that is held. The legend sits in what is left of the cap: clear of
    /// the front wall, and below the lamp where there is one.
    private func face(_ b: UIButton, _ led: Led) {
        let up = keyFace(led), down = keyFace(led, pressed: true)
        b.setBackgroundImage(up, for: .normal)
        b.setBackgroundImage(up, for: .selected)
        b.setBackgroundImage(down, for: .highlighted)
        b.setBackgroundImage(down, for: [.highlighted, .selected])
        let inset = UIEdgeInsets(top: led.hasSlot ? S(6) : 0, left: S(3), bottom: 0, right: S(3))
        b.titleEdgeInsets = inset
        b.imageEdgeInsets = inset
    }

    /// Lit or not. The receiver's current band, mode and link each light the
    /// lamp in their own key. `isSelected` carries the state so the work is
    /// done on a change rather than four times a second; nothing else reads it.
    private func light(_ b: UIButton, _ on: Bool, _ tint: XColor = ledGreen) {
        guard b.isSelected != on else { return }
        b.isSelected = on
        face(b, on ? .on(tint) : .off)
    }

    /// A fader cap instead of a bead.
    ///
    /// The system thumb is a circle, which reads as a toy beside a panel of
    /// rules, graticules and seven-segment digits. One image serves every
    /// slider here, the vertical rails included: they are rotated a quarter
    /// turn, so a cap that is narrow along the travel and long across it comes
    /// out the same way round on both.
    ///
    /// `.highlighted` as well as `.normal`, or UIKit puts the circle back for
    /// as long as a finger is on it — which is exactly when it is being looked
    /// at.
    private func fitFaderCap(_ s: UISlider) {
        let size = CGSize(width: S(14), height: S(28))
        let cap = UIGraphicsImageRenderer(size: size).image { ctx in
            let r = CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
            ctx.cgContext.setFillColor(Pal.text.cgColor)
            ctx.cgContext.fill(r)
            // A dark edge, so the cap reads as an object on the track rather
            // than as a gap in it.
            ctx.cgContext.setStrokeColor(Pal.bg.cgColor)
            ctx.cgContext.setLineWidth(1)
            ctx.cgContext.stroke(r)
            // The grip line down the middle, the way a real cap is moulded.
            ctx.cgContext.setStrokeColor(Pal.bg.withAlphaComponent(0.55).cgColor)
            ctx.cgContext.move(to: CGPoint(x: size.width / 2, y: r.minY + S(6)))
            ctx.cgContext.addLine(to: CGPoint(x: size.width / 2, y: r.maxY - S(6)))
            ctx.cgContext.strokePath()
        }
        s.setThumbImage(cap, for: .normal)
        s.setThumbImage(cap, for: .highlighted)
    }

    /// A one-letter caption in the meter's own rhythm.
    /// A group of controls, framed and named — a panel's silkscreen.
    ///
    /// The name sits inside the frame at the leading edge rather than on a line
    /// above it: a caption of its own costs a line, and this column spends its
    /// height on the trace. All the captions take the same width, so every
    /// group's controls start at the same place down the column.
    ///
    /// The frame is filled with the panel colour the keys used to sit on, which
    /// leaves them raised on a recess rather than floating on the page.
    private func boxed(_ title: String, _ content: UIView) -> UIView {
        let box = UIView()
        box.backgroundColor = Pal.panel
        box.layer.borderWidth = 1
        // #454952 against the #17181C it encloses: at the line colour the frame
        // was a shade of the fill and the group did not read as enclosed.
        box.layer.borderColor = Pal.rule.cgColor
        let cap = caption(title)
        cap.widthAnchor.constraint(equalToConstant: S(52)).isActive = true
        let stack = row([cap, content])
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        return frame(box, around: stack)
    }

    /// The same frame with no name in it, for a key that is its own legend —
    /// the speaker, Options, DRM. There is one column to put it in and a
    /// caption would take most of that.
    private func bare(_ content: UIView) -> UIView {
        let box = UIView()
        box.backgroundColor = Pal.panel
        box.layer.borderWidth = 1
        box.layer.borderColor = Pal.rule.cgColor
        return frame(box, around: content)
    }

    private func frame(_ box: UIView, around content: UIView) -> UIView {
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: boxPad),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -boxPad),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: boxPad),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -boxPad),
        ])
        return box
    }

    /// Two frames in one row: the first takes what the second, sized by the
    /// grid, leaves.
    private func framePair(_ wide: UIView, _ fixed: UIView) -> UIStackView {
        let r = UIStackView(arrangedSubviews: [wide, fixed])
        r.axis = .horizontal
        r.spacing = boxGap
        r.alignment = .fill
        wide.setContentHuggingPriority(.init(1), for: .horizontal)
        wide.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        fixed.setContentHuggingPriority(.required, for: .horizontal)
        return r
    }

    /// The step, and every step this mode has a use for. The ladder is the
    /// plugin's own per-mode subset (`RadioConfig.stepValues`), so a WFM
    /// receiver is not offered 100 Hz and a CW one is not offered 1 MHz.
    private func syncStepMenu() {
        let step = radio.tuneStepHz
        let key = "\(radio.mode):\(step)"
        guard key != stepMenuKey else { return }
        stepMenuKey = key
        stepButton.setTitle("\u{00D7} " + formatStep(step) + " ▾", for: .normal)
        stepButton.menu = UIMenu(children: RadioConfig.stepValues(for: radio.mode).map { v in
            UIAction(title: formatStep(v),
                     state: abs(v - step) < 0.001 ? .on : .off) { [weak self] _ in
                self?.radio.setTuneStep(v)
                self?.refresh()
            }
        })
    }

    /// The bandwidth menu, rebuilt when the mode or the width moves. A mode
    /// with one width (NFM, DSB) shows the number and opens nothing.
    private func syncBandwidthMenu() {
        let now = radio.config.bandwidth(for: radio.mode)
        let key = "\(radio.mode):\(now)"
        guard key != bwMenuKey else { return }
        bwMenuKey = key
        let choices = Receiver.bandwidthChoices(mode: radio.mode)?.values ?? []
        bwButton.setTitle(formatStep(now) + (choices.isEmpty ? "" : " ▾"), for: .normal)
        bwButton.isEnabled = !choices.isEmpty
        bwButton.menu = UIMenu(children: choices.map { hz in
            UIAction(title: formatStep(Double(hz)), state: Double(hz) == now ? .on : .off) { [weak self] _ in
                guard let self else { return }
                switch self.radio.mode {
                case 1:       self.radio.config.fmBandwidthHz = Double(hz)
                case 2:       self.radio.config.amBandwidthHz = Double(hz)
                case 4, 5, 6: self.radio.config.ssbBandwidthHz = Double(hz)
                default:      return
                }
                self.radio.config.save()
                self.refresh()
            }
        })
    }

    /// The audio key's lamp is lit in both of its states — green while the
    /// sound is on, orange while it is not — where every other lamp is dark
    /// until its key is the one selected.
    ///
    /// It is not a selection among others: BAND and MODE keys answer "which of
    /// these", and the unlit ones are the answers not chosen. This one answers
    /// "is there sound", and both of its answers are worth a colour.
    private func lightAudio(_ muted: Bool) {
        guard muteButton.isSelected != muted else { return }
        muteButton.isSelected = muted
        muteButton.setImage(Self.speaker(muted: muted), for: .normal)
        face(muteButton, .on(muted ? Self.ledOrange : Self.ledGreen))
    }

    /// The lamp of a key that is in force. A fuller green than the palette's
    /// accent (#59D973), which as a three-point bar of light came out pale
    /// against the grey of the cap.
    private static let ledGreen = XColor(red: 0.10, green: 0.90, blue: 0.28, alpha: 1)

    /// The muted lamp, and nothing else. Fuller than the palette's amber
    /// (#F2BF59) for the same reason.
    private static let ledOrange = XColor(red: 1.0, green: 0.42, blue: 0.0, alpha: 1)

    private static func speaker(muted: Bool) -> UIImage? {
        UIImage(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
    }

    /// A caption for the value beside it: smaller and dimmer than what it
    /// names, so the pair reads as one thing.
    private func caption(_ t: String) -> UILabel {
        let l = UILabel()
        l.text = t
        // Medium at 11 points, and a step brighter than faint: small type
        // needs the contrast that large type can do without, and a legend
        // nobody can read is decoration.
        l.font = xMono(S(11), .medium)
        l.textColor = Pal.dim
        l.setContentHuggingPriority(.required, for: .horizontal)
        return l
    }

    private func sLabel(_ t: String) -> UILabel {
        let l = UILabel()
        l.text = t
        l.font = xMono(S(15), .regular)
        l.textColor = Pal.faint
        l.setContentHuggingPriority(.required, for: .horizontal)
        return l
    }

    /// One gesture, two jobs, decided by where the finger lands. The rail
    /// between the trace and the waterfall is a handle; everywhere else is the
    /// band, and dragging it carries the band sideways.
    @objc private func splitDragged(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: spectrum)
        let usable = spectrum.bounds.height - 24
        guard usable > 0 else { return }
        if g.state == .began {
            let specH = ((spectrum.bounds.height - 24) * spectrum.spectrumFraction).rounded()
            draggingSplit = abs(p.y - (specH + 12)) < 26
            panning = !draggingSplit
            panFromHz = Double(radio.deviceCenterHz)
            lastPanRetune = .distantPast
            // The aim mark belongs to a tap, and this has stopped being one.
            clearAim()
        }
        if panning {
            pan(g)
            return
        }
        guard draggingSplit else { return }
        spectrum.spectrumFraction = (p.y - 12) / usable
        if g.state == .ended || g.state == .cancelled {
            draggingSplit = false
            radio.config.spectrumSplit = Double(spectrum.spectrumFraction)
            radio.config.save()
        }
    }
    private var draggingSplit = false
    private var panning = false

    /// The frequency under a point, as one the receiver could actually be on.
    ///
    /// Snapped to the band's own raster — the same `config.step(for:)` the tune
    /// buttons ride, so the spectrum lands where +1 would. Unzoomed, an Airspy
    /// HF+ window is 456 kHz across perhaps 900 points: a pixel is half a
    /// kilohertz, no finger is worth better than three of them, and a broadcast
    /// band has nothing between its channels anyway. Without the snap, tuning
    /// by touch could not reach 954 kHz at all.
    private func aimFreq(atX x: CGFloat) -> Double? {
        guard let hz = spectrum.frequency(atX: x) else { return nil }
        return snapToStep(hz, step: radio.tuneStepHz)
    }

    /// Drag the band sideways.
    ///
    /// Nothing is sent while the finger is down: the view slides and the
    /// receiver stays where it is, and one retune goes out on release. A pan is
    /// a device retune by definition — it moves the window itself, which is the
    /// one thing tuning inside the window cannot do — so it costs a round trip
    /// and a restarted trace, and doing that per touch event would spend the
    /// gesture catching up.
    private func pan(_ g: UIPanGestureRecognizer) {
        let w = spectrum.plotWidth, span = spectrum.visibleSpanHz
        guard w > 0, span > 0, panFromHz > 0 else { return }
        // The finger carries the band with it: dragging right brings lower
        // frequencies into view, so the window moves down by what the drag
        // covered. Absolute rather than incremental, so the view stays glued to
        // the finger no matter how the receiver is doing at keeping up.
        let target = max(0, panFromHz - Double(g.translation(in: spectrum).x / w) * span)
        spectrum.viewCenterHz = target
        switch g.state {
        case .ended:
            panning = false
            radio.setDeviceCenter(target)
            // Held at where the receiver was actually left — a centre it
            // clamped is still the one the view has to settle on. The view
            // clears it once a frame arrives from there.
            spectrum.viewCenterHz = Double(radio.deviceCenterHz)
            refresh()
        case .cancelled, .failed:
            panning = false
            spectrum.viewCenterHz = 0
        default:
            // The hardware follows too, or the band being dragged into stays
            // blank until the finger lifts and the drag is a picture of
            // nothing. Not per touch event, though: every one of these is a
            // round trip, a demodulator reset and a restarted transform.
            guard Date().timeIntervalSince(lastPanRetune) > 0.15 else { return }
            lastPanRetune = Date()
            radio.setDeviceCenter(target, persist: false)
        }
    }
    /// Where the window was when the finger went down, and when the receiver
    /// was last asked to follow it.
    private var panFromHz: Double = 0
    private var lastPanRetune = Date.distantPast

    /// Where a tap would land, marked from the moment the finger touches down.
    ///
    /// A tap is over before anything could be drawn for it, so the mark comes
    /// from the touch rather than from the tap recogniser — a press with no
    /// minimum duration, recognised alongside the other two. Moving turns the
    /// gesture into a pan and the mark goes away with it.
    @objc private func spectrumTouched(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began, .changed:
            guard !panning, !draggingSplit,
                  let hz = aimFreq(atX: g.location(in: spectrum).x) else { clearAim(); return }
            // Only when the channel under the finger actually changes. The snap
            // means most touch events land on the one before, and a station
            // lookup at touch rate is work nobody asked for.
            guard spectrum.aimHz != hz else { return }
            spectrum.aimHz = hz
            showFreq(hz)
        default:
            clearAim()
        }
    }

    private func clearAim() {
        guard spectrum.aimHz != nil else { return }
        spectrum.aimHz = nil
        refresh()
    }

    /// The readout alone. The meters and the status line describe the signal
    /// coming in, which is still the old one until the finger lifts.
    private func showFreq(_ hz: Double) {
        freqView.set(freqHz: hz)
        let region = StationLabel.Region(rawValue: radio.config.jpRegion) ?? .kanto
        setText(stationLabel, StationLabel.lookup(freqHz: hz, region: region) ?? " ")
    }

    private func tuneTo(_ hz: Double) {
        radio.setFrequency(UInt32(max(0, hz.rounded())))
        refresh()
    }

    /// Tapping without moving is still a tune: a pan recogniser reports began
    /// and ended with no change in between, and the frequency under the finger
    /// is the one that was asked for.
    @objc private func stereoTapped() {
        radio.toggleStereoHere()
        refresh()
    }

    @objc private func spectrumTapped(_ g: UITapGestureRecognizer) {
        guard let hz = aimFreq(atX: g.location(in: spectrum).x) else { return }
        clearAim()
        tuneTo(hz)
    }

    /// The bands worth a button, from the same table the Mac uses. Landing on
    /// a station inside the band beats landing on its edge, so a preset in
    /// range wins — the same rule as Receiver.jump, done locally because there
    /// is no control endpoint here to ask.
    private func bandRow() -> UIStackView {
        let s = row([])
        s.distribution = .fillEqually
        s.spacing = gridGap
        bandButtons = Receiver.bands.enumerated().map { i, b in
            let btn = padButton(b.name, led: .off)
            btn.tag = i
            btn.addTarget(self, action: #selector(bandTapped(_:)), for: .touchUpInside)
            s.addArrangedSubview(btn)
            return btn
        }
        return s
    }

    @objc private func bandTapped(_ sender: UIButton) { jumpToBand(sender.tag) }

    /// `DECKRX_RETUNE_SELFTEST=1`: the band buttons pressed in quick runs, as a
    /// user steps through presets, with the drop count after each run on stderr
    /// (`devicectl device process launch --console`). The device's UI tests
    /// need its passcode on every run; this needs nothing. The frequency and
    /// mode the app started on are put back at the end.
    private func retuneSelfTest() {
        func say(_ s: String) {
            fputs("[selftest] \(s) drops=\(radio.audioUnderruns) gapMs=\(Int(radio.maxPacketGapMs))\n", stderr)
        }
        let mw = Receiver.bands.firstIndex { $0.name == "MW" } ?? 0
        let sw = Receiver.bands.firstIndex { $0.name == "49m" } ?? 1
        func band(_ i: Int) {
            jumpToBand(i)
            fputs(String(format: "[selftest] jump %u at %.3f\n", radio.frequency, Date().timeIntervalSince1970), stderr)
        }
        var steps: [(Double, () -> Void)] = []
        func run(_ what: String, _ count: Int, every: Double, _ act: @escaping (Int) -> Void) {
            for i in 0..<count { steps.append((every, { act(i) })) }
            steps.append((6, { say(what) }))
        }
        var startFreq: UInt32 = 0, startMode = 0
        steps.append((0, {
            startFreq = self.radio.frequency; startMode = self.radio.mode
            say("start \(startFreq) Hz mode \(startMode)")
        }))
        steps.append((10, { say("idle 10 s") }))
        run("12 band jumps 0.3 s apart", 12, every: 0.3) { band($0 % 2 == 0 ? mw : sw) }
        run("8 band jumps 0.8 s apart", 8, every: 0.8) { band($0 % 2 == 0 ? mw : sw) }
        run("10 x +1 0.15 s apart", 10, every: 0.15) { _ in self.radio.tune(ticks: 1); self.refresh() }
        // FM: station to station inside the band, which is where an RTL-SDR
        // is mostly used, then the same steps. Each jump is logged with its
        // time so a recording of the run can be cut at the retunes.
        // The presets are read after viewDidLoad, so the pair is picked when
        // the FM runs start, not when the plan is made.
        let fmBand = Receiver.bands.first { $0.name == "FM" }
        var pair: [Receiver.Preset] = []
        func jumpFm(_ i: Int) {
            guard pair.count == 2 else { return }
            let p = pair[i % 2]
            fputs(String(format: "[selftest] jump %.0f at %.3f\n", p.freq, Date().timeIntervalSince1970), stderr)
            radio.mode = p.mode
            radio.config.mode = p.mode
            radio.setFrequency(UInt32(p.freq), recenter: true)
            refresh()
        }
        steps.append((0, {
            pair = Array(self.presets.filter { p in
                fmBand.map { p.freq >= $0.lo && p.freq <= $0.hi } ?? false
            }.prefix(2))
            if pair.count < 2 { fputs("[selftest] no two FM presets, FM runs do nothing\n", stderr) }
            jumpFm(1)
        }))
        steps.append((8, { say("FM settled") }))
        run("FM 12 station jumps 0.3 s apart", 12, every: 0.3) { jumpFm($0) }
        run("FM 8 station jumps 2 s apart", 8, every: 2) { jumpFm($0) }
        run("FM 10 x +1 0.15 s apart", 10, every: 0.15) { _ in self.radio.tune(ticks: 1); self.refresh() }
        // The STEREO / MONO badge, as a tap does, on the first FM preset: the
        // audio graph is rebuilt for one channel or two each time. The
        // station's own choice is put back afterwards.
        var monoBefore = false
        steps.append((0, {
            jumpFm(0)
            monoBefore = self.radio.monoStation
        }))
        steps.append((8, {
            fputs(String(format: "[selftest] stereo state: wanted %@ locked %@ pilot %.3f\n",
                          self.radio.stereoWanted ? "yes" : "no", self.radio.stereoLocked ? "yes" : "no",
                          self.radio.pilotMetric), stderr)
            say("FM on the first preset")
        }))
        for _ in 0..<6 {
            steps.append((1.5, {
                self.radio.toggleStereoHere()
                self.refresh()
            }))
            steps.append((1.5, {
                fputs(String(format: "[selftest] after toggle: wanted %@ locked %@ pilot %.3f\n",
                              self.radio.stereoWanted ? "yes" : "no", self.radio.stereoLocked ? "yes" : "no",
                              self.radio.pilotMetric), stderr)
            }))
        }
        steps.append((3, {
            self.radio.setStereoHere(!monoBefore)
            self.refresh()
            say("6 stereo/mono toggles 3 s apart")
        }))
        // DECKRX_RETUNE_SELFTEST_HOLD=<s>: then sit still that long, reporting
        // every minute, for drops that come with time rather than with tuning.
        let hold = Int(ProcessInfo.processInfo.environment["DECKRX_RETUNE_SELFTEST_HOLD"] ?? "") ?? 0
        for m in stride(from: 60, through: hold, by: 60) {
            steps.append((60, { say("held \(m) s") }))
        }
        steps.append((0, {
            self.radio.mode = startMode
            self.radio.config.mode = startMode
            self.radio.setFrequency(startFreq, recenter: true)
            self.radio.config.frequencyHz = Double(startFreq)
            self.radio.config.save()
            self.refresh()
        }))
        steps.append((10, { say("back, idle 10 s"); fputs("[selftest] done\n", stderr) }))
        func next(_ i: Int) {
            guard i < steps.count else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + steps[i].0) {
                steps[i].1()
                next(i + 1)
            }
        }
        // Starts once connected with control: a jump refused for want of it
        // measures nothing.
        func wait(_ tries: Int) {
            if radio.isConnected && radio.canControl {
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { next(0) }
            } else if tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { wait(tries - 1) }
            } else {
                fputs("[selftest] gave up: connected \(radio.isConnected) control \(radio.canControl)\n", stderr)
            }
        }
        wait(60)
    }

    private func jumpToBand(_ index: Int) {
        let b = Receiver.bands[index]
        let target = presets.first { $0.freq >= b.lo && $0.freq <= b.hi }
        radio.mode = target?.mode ?? b.mode
        radio.config.mode = radio.mode
        radio.setFrequency(UInt32(target?.freq ?? b.lo), recenter: true)
        radio.config.frequencyHz = Double(radio.frequency)
        radio.config.save()
        target?.selectAntenna()
        refresh()
    }

    /// Zoom, the dB window and the waterfall depth — the rail down the right of
    /// the Mac window. Horizontal here: the iPad has width to spare and no
    /// height to give a vertical rail.
    private func displayRow() -> UIStackView {
        func slide(_ caption: String, _ lo: Float, _ hi: Float, _ v: Float,
                   _ tag: Int, _ readout: UILabel) -> UIStackView {
            let s = ThinSlider()
            s.minimumValue = lo; s.maximumValue = hi; s.value = v
            s.tag = tag
            s.isContinuous = true
            // A slider has no width of its own. Left to a stack that sizes by
            // intrinsic content it collapses to nothing and the caption and
            // readout close up around it — which is what put four captions and
            // four thumbs in a heap across the band buttons.
            s.setContentHuggingPriority(.init(1), for: .horizontal)
            s.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            s.addTarget(self, action: #selector(displayChanged(_:)), for: .valueChanged)
            fitFaderCap(s)
            displaySliders[tag] = s
            let c = UILabel()
            c.text = caption; c.font = xMono(S(11)); c.textColor = Pal.faint
            c.setContentHuggingPriority(.required, for: .horizontal)
            readout.font = xMono(S(11)); readout.textColor = Pal.dim
            readout.setContentHuggingPriority(.required, for: .horizontal)
            let r = row([c, s, readout])
            r.spacing = S(6)
            return r
        }
        let c = radio.config
        let top = row([
            slide("ZOOM", 0, 5, Float(max(0, min(5, log2(c.spectrumZoom)))), 0, zoomReadout),
            slide("TIME", Float(log(5.0)), Float(log(600.0)),
                  Float(log(max(5, min(600, c.waterfallSeconds)))), 1, timeReadout),
        ])
        // Half the width each, rather than whatever their contents ask for.
        top.distribution = .fillEqually
        syncDisplayReadouts()
        return top
    }

    @objc private func displayChanged(_ sender: UISlider) {
        switch sender.tag {
        case 0: spectrum.zoom = pow(2, Double(sender.value)); syncAutoFft()
        case 1: spectrum.wfTargetSeconds = exp(Double(sender.value))
        case 2: spectrum.dbCeil = Float(max(Double(sender.value), Double(spectrum.dbFloor) + 10))
        default: spectrum.dbFloor = Float(min(Double(sender.value), Double(spectrum.dbCeil) - 10))
        }
        syncDisplayReadouts()
        // A beat after the last move, not on every one: the sliders are
        // continuous so the trace follows the drag.
        displaySaveTimer?.invalidate()
        displaySaveTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.radio.config.spectrumZoom = self.spectrum.zoom
            self.radio.config.waterfallSeconds = self.spectrum.wfTargetSeconds
            self.radio.config.spectrumDbCeil = Double(self.spectrum.dbCeil)
            self.radio.config.spectrumDbFloor = Double(self.spectrum.dbFloor)
            self.radio.config.save()
        }
    }

    /// The transform's size, when the setting says auto.
    ///
    /// Zooming shows fewer bins across the same width, so the size has to rise
    /// with it or the drawing runs out of bins and interpolates between them —
    /// a staircase, which no amount of frame smoothing can flatten because the
    /// shortage is in frequency, not in time. The smallest power of two that
    /// still gives a bin per drawn column, floored at 4096 and capped at the
    /// 65536 SDR++ runs here.
    private func syncAutoFft() {
        guard radio.config.spectrumFftSize == 0 else { return }
        // Columns, in the points the trace is actually drawn in — the drawing
        // walks `0..<Int(plotW)`, not device pixels.
        let columns = Double(max(1, spectrum.plotWidth))
        var want = 4096.0
        while want < columns * spectrum.zoom, want < 65536 { want *= 2 }
        radio.autoFftSize = Int(want)
    }

    private func syncDisplayReadouts() {
        zoomReadout.text = String(format: "%.0f×", spectrum.zoom)
        let secs = spectrum.wfTargetSeconds
        timeReadout.text = secs < 60 ? String(format: "%.0fs", secs)
                                     : String(format: "%.0fm", secs / 60)
        ceilRail.setReadout(String(format: "%.0f", spectrum.dbCeil))
        floorRail.setReadout(String(format: "%.0f", spectrum.dbFloor))
    }

    /// The server group, Connect first, across six columns (the address takes
    /// what the other three leave), and DRM in the seventh when the decoder is
    /// built in; without it the group has the whole row.
    private func serverRow() -> UIView {
        let link = row([connectButton, sourceButton, hostField, portField])
        link.spacing = gridGap
        let server = boxed("SERVER", link)
#if DRM_ENABLED
        return framePair(server, bare(drmButton))
#else
        return server
#endif
    }

    /// The status across six columns, the height of a row of keys, and the
    /// audio key in the block's bottom right corner — the one key reached for
    /// without looking, in the one place that can be found that way.
    private func statusRow() -> UIView {
        statusLabel.heightAnchor.constraint(equalToConstant: keyH).isActive = true
        return framePair(boxed("STATUS", statusLabel), bare(muteButton))
    }

    private func row(_ views: [UIView]) -> UIStackView {
        let s = UIStackView(arrangedSubviews: views)
        s.axis = .horizontal
        s.spacing = S(12)
        s.alignment = .center
        return s
    }

    /// Coarse and fine in one row. The multipliers ride on the mode's own tune
    /// step (`config.step(for:)`), so AM moves in 9 kHz and FM in 100 kHz
    /// without this row knowing anything about bands.
    private func tuneRow() -> UIStackView {
        let s = row([])
        s.distribution = .fillEqually
        s.spacing = gridGap
        for ticks in [-100, -10, -1, 1, 10, 100] {
            // Momentary, so no lamp: there is no state for a step to be in.
            let b = padButton(ticks > 0 ? "+\(ticks)" : "\(ticks)")
            b.tag = ticks
            b.addTarget(self, action: #selector(tuneTapped(_:)), for: .touchUpInside)
            s.addArrangedSubview(b)
        }
        return s
    }

    // MARK: actions

    @objc private func hostEntered() { connectNow() }

    /// The demod's settings, in a sheet rather than a permanent column. The
    /// Mac has the width to keep them on screen; an iPad held in landscape has
    /// the width spent on the spectrum, and these are set once and left.
    /// The names written along the spectrum. Rebuilt rather than set once: the
    /// FM database is regional, so changing JP region in the options has to
    /// re-label the trace as well as the readout.
    private func rebuildMarkers() {
        let region = StationLabel.Region(rawValue: radio.config.jpRegion) ?? .kanto
        spectrum.markers = Receiver.presets().map {
            ($0.freq, StationLabel.lookup(freqHz: $0.freq, region: region) ?? $0.name)
        }
    }

    /// Swaps in a freshly built layout at the scale the options sheet just
    /// picked, and does nothing at all when it did not move. The Mac window
    /// answers a scale change the same way and for the same reason
    /// (main.swift's `rebuildForScale`): a relaunch is a poor answer to a
    /// three-way picker.
    ///
    /// The waterfall's history does not survive — it is a bitmap sized to the
    /// old panel, and there is no honest way to rescale one. Everything else is
    /// read back from the receiver on the next tick.
    private func rebuildForScale() {
        let wanted = UI.from(radio.config.uiScale)
        guard wanted != UI.scale else { return }
        UI.scale = wanted
        view.subviews.forEach { $0.removeFromSuperview() }
        displaySliders.removeAll()
        freshViews()
        buildUI()
        rebuildMarkers()
    }

    /// The views that take their sizes from the scale as they are made. Made
    /// again at launch as well as on a change: the controller's own properties
    /// come before the config is read, when the scale is still 1.
    private func freshViews() {
        spectrum = SpectrumView(frame: .zero)
        freqView = FreqView(frame: .zero)
        sMeter = SignalMeter(frame: .zero)
        nMeter = SignalMeter(frame: .zero)
        presetTable = UITableView(frame: .zero, style: .plain)
        ceilRail = VerticalSliderHost(caption: "MAX")
        floorRail = VerticalSliderHost(caption: "MIN")
    }

    @objc private func showOptions() {
        let vc = OptionsViewController(radio: radio) { [weak self] in
            self?.rebuildForScale()
            self?.rebuildMarkers()
            self?.refresh()
        }
        vc.onPresetsChanged = { [weak self] in self?.reloadPresets() }
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }

#if DRM_ENABLED
    /// The decode keeps running when the sheet is dismissed — a DRM signal
    /// takes a while to lock and the receiver is meant to stay usable while it
    /// does. Reopening shows whatever state it has reached.
    @objc private func showDrm() {
        let nav = UINavigationController(rootViewController: DrmViewController(radio: radio))
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }
#endif

    /// The source list, with the one in force ticked and named on the button.
    private func refreshSourceMenu() {
        let current = radio.config.source
        sourceButton.setTitle(RadioConfig.sourceName(current) + " ▾", for: .normal)
        let kinds = Self.sources.map { id in
            UIAction(title: RadioConfig.sourceName(id),
                     state: id == current ? .on : .off) { [weak self] _ in
                self?.chooseSource(id)
            }
        }
        // The links that came up before, below the kinds: one pick sets the
        // source, the host and the port together. Read when the menu opens,
        // since a link is filed on connect, long after this was built.
        let recent = UIDeferredMenuElement.uncached { [weak self] done in
            guard let self else { done([]); return }
            let here = RadioConfig.RecentLink(source: self.radio.config.source,
                                              host: self.radio.config.host,
                                              port: self.radio.config.port, device: "")
            let items = RadioConfig.recentLinks().map { link in
                UIAction(title: link.label, state: link.sameLink(here) ? .on : .off) { [weak self] _ in
                    self?.chooseLink(link)
                }
            }
            done(items.isEmpty ? [] : [UIMenu(title: "Recent", options: .displayInline, children: items)])
        }
        sourceButton.menu = UIMenu(children: kinds + [recent])
    }

    private func chooseLink(_ link: RadioConfig.RecentLink) {
        var c = radio.config
        c.useLink(link)
        c.save()
        radio.config = c
        showAddress()
        refreshSourceMenu()
    }

    /// The boxes show the address of the source in force, and nothing at all
    /// for one that has no address (a dongle on the iPad's own USB): the
    /// server address left in the config is kept for going back to a server,
    /// but showing it beside a USB source read as if it were in use.
    private func showAddress() {
        let has = RadioConfig.hasAddress(radio.config.source)
        hostField.text = has ? radio.config.host : ""
        portField.text = has ? String(radio.config.port) : ""
        hostField.placeholder = has ? "host" : ""
        portField.placeholder = has ? "port" : ""
    }

    /// Picking a source brings its own address back, so the boxes change with
    /// it; a source never used takes rtl_tcp's port (8890) or keeps the one in
    /// the box. Only offered with the link off: Disconnect, change, Connect.
    private func chooseSource(_ id: String) {
        guard id != radio.config.source else { return }
        var c = radio.config
        c.selectSource(id)
        c.save()
        radio.config = c
        showAddress()
        refreshSourceMenu()
    }

    /// Fold the rows above SERVER while an address is typed, unfold after.
    /// Checked on the next turn of the run loop: moving from the host box to
    /// the port box ends one edit and begins the other, and the rows should
    /// not bounce in between.
    @objc private func serverEditing(_ sender: UITextField) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let typing = self.hostField.isFirstResponder || self.portField.isFirstResponder
            guard self.foldedWhileTyping.first?.isHidden != typing else { return }
            let short = self.view.bounds.height < 900
            UIView.animate(withDuration: 0.2) {
                for v in self.foldedWhileTyping { v.isHidden = typing }
                for v in self.foldedWhileTypingShort { v.isHidden = typing && short }
                self.view.layoutIfNeeded()
            }
        }
    }

    @objc private func toggleConnection() {
        // Keyed on the wish, not the link: a link still retrying showed
        // "Connect", and pressing it dialled again rather than stopping.
        guard !radio.wantConnection else { radio.disconnect(); return }
        connectNow()
    }

    private func connectNow() {
        // "host:port" pasted into the address box still works: the two boxes
        // are there to be typed into, not a format to be obeyed.
        var host = (hostField.text ?? "").trimmingCharacters(in: .whitespaces)
        var port = UInt16(portField.text ?? "")
        if let colon = host.firstIndex(of: ":") {
            port = UInt16(host[host.index(after: colon)...]) ?? port
            host = String(host[..<colon])
        }
        if host.isEmpty { host = radio.config.host }
        if port == nil { port = UInt16(clamping: radio.config.port) }
        // Persisted before connecting, not after: a server that refuses the
        // connection is still the one to try again on the next launch, and
        // retyping an address after every failure is its own punishment.
        // Filed as the address of the source in force, so choosing the other
        // source and coming back returns to it.
        radio.config.setAddress(host: host, port: port.map { Int($0) })
        radio.config.save()
        // Written back, so the boxes show what was actually used rather than
        // what was typed at them.
        showAddress()
        hostField.resignFirstResponder()
        portField.resignFirstResponder()
        radio.connect(host: host, port: port)
    }

    @objc private func tuneTapped(_ sender: UIButton) { radio.tune(ticks: sender.tag) }

    /// The next or previous preset by frequency — the Mac's preset pads and
    /// the knob, through the same `stepPreset`. Persisted like a tap on the
    /// list, so a relaunch comes back to the station it was stepped to.
    @objc private func presetStepTapped(_ sender: UIButton) {
        guard let hz = radio.stepPreset(sender.tag) else { return }
        radio.config.mode = radio.mode
        radio.config.frequencyHz = Double(hz)
        radio.config.save()
        refresh()
    }

    /// Keys rather than a segmented control, so the row reads like the band
    /// row above it and the live mode is lit rather than outlined in a shade of
    /// grey.
    private func modeKeys() -> UIStackView {
        let keys = row([])
        keys.distribution = .fillEqually
        keys.spacing = gridGap
        modeButtons = Self.shownModes.map { m in
            let b = padButton(MODE_NAMES[m], led: .off)
            b.tag = m
            b.addTarget(self, action: #selector(modeTapped(_:)), for: .touchUpInside)
            keys.addArrangedSubview(b)
            return b
        }
        return keys
    }

    @objc private func modeTapped(_ sender: UIButton) {
        radio.mode = sender.tag
        radio.config.mode = radio.mode
        radio.config.save()
        refresh()
    }

    @objc private func toggleMute() {
        radio.muted.toggle()
        refresh()
    }

    // MARK: presets

    /// Grouped by band the way the Mac list is, with the heading as its own
    /// row: a UITableView section header floats over the rows while scrolling,
    /// which on a list this short reads as a label that will not sit still.
    private enum PresetItem { case head(String), station(Receiver.Preset) }
    private var items: [PresetItem] {
        var out: [PresetItem] = []
        var band = ""
        for p in presets {
            let b = Receiver.bandName(ofHz: p.freq)
            if b != band { band = b; out.append(.head(b)) }
            out.append(.station(p))
        }
        return out
    }

    // MARK: state

    /// The same two formats the Mac window uses, so a time reads the same on
    /// both screens.
    private static let jstFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone(identifier: "Asia/Tokyo"); return f
    }()
    private static let utcFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone(identifier: "UTC"); return f
    }()

    private func refresh() {
        let now = Date()
        setText(clockJST, Self.jstFormat.string(from: now))
        setText(clockUTC, Self.utcFormat.string(from: now))
        // The pending frequency while a finger is on the spectrum; the
        // receiver's own the rest of the time.
        // The mark under a resting finger, so the digits and the station name
        // say where a tap would go; the receiver's own frequency otherwise.
        let shownHz = spectrum.aimHz ?? Double(radio.frequency)
        freqView.set(freqHz: shownHz)
        // Same call the Mac window makes, region and all: the station database
        // is regional for FM, so a lookup without one names a Tokyo station on
        // an Osaka frequency.
        let region = StationLabel.Region(rawValue: radio.config.jpRegion) ?? .kanto
        // Written only when it changes. Assigning a label's text invalidates
        // its intrinsic size even when the string is identical, and at the
        // 4 Hz this runs at that re-laid out the header continuously: the
        // meters and the readout were measured again between every pair of
        // frames, so their contents appeared to shift on each bar update.
        setText(stationLabel, StationLabel.lookup(freqHz: shownHz, region: region) ?? " ")
        syncStepMenu()
        syncBandwidthMenu()
        // The same mapping the Mac window uses, so a reading means the same
        // thing on both: -100..-10 dBFS, and 0..60 dB of signal to noise.
        let live = radio.isConnected
        sMeter.value = live ? max(0, min(1, (radio.rssiDbfs + 100) / 90)) : 0
        nMeter.value = live ? max(0, min(1, radio.snrDb / 60)) : 0
        // Same condition the status feed publishes (AppServer.swift:439): a
        // stereo mode, a locked pilot, and a live receiver.
        setText(modeChip, modeName(radio.mode))
        let stereo = live && radio.isStereoMode && !radio.monoStation && radio.stereoLocked
        // On a live WFM receiver the badge stays up and is the switch: red
        // while the pilot is locked, grey while stereo is allowed but not
        // locked, MONO while this station (or Options) keeps it mono.
        let switchable = live && radio.mode == 1
        let stereoOn = radio.stereoWanted
        let show = switchable || stereo
        if stereoBadge.isHidden == show { stereoBadge.isHidden = !show }
        setText(stereoBadge, switchable && !stereoOn ? "MONO" : "STEREO")
        let badgeColor = stereo ? stereoRed : Pal.faint
        if stereoBadge.textColor != badgeColor {
            stereoBadge.textColor = badgeColor
            stereoBadge.layer.borderColor = badgeColor.cgColor
        }
        spectrum.bandwidthHz = radio.config.bandwidth(for: radio.mode)
        // The window is drawn around the device; the marker sits where the
        // demodulator is, which is not the same place once it moves inside it.
        spectrum.idleCenterHz = Double(radio.deviceCenterHz)
        spectrum.vfoHz = Double(radio.frequency)
        if radio.iqRate > 0 { spectrum.idleSpanHz = Double(radio.iqRate) }

        let wanted = radio.wantConnection
        setTitle(connectButton, wanted ? "Disconnect" : "Connect")
        light(connectButton, wanted)
        // The address and the kind of server are changed with the link off:
        // Disconnect, change, Connect.
        // A source without an address (a dongle on the iPad's own USB) keeps
        // the boxes locked with the link off too: there is nothing to type.
        let addressOpen = !wanted && RadioConfig.hasAddress(radio.config.source)
        if hostField.isEnabled != addressOpen {
            for f in [hostField, portField] {
                f.resignFirstResponder()
                f.isEnabled = addressOpen
                f.alpha = addressOpen ? 1 : 0.45
            }
            // Locked: show the address in use, not something half typed.
            if !addressOpen { showAddress() }
        }
        if sourceButton.isEnabled == wanted {
            sourceButton.isEnabled = !wanted
            sourceButton.alpha = wanted ? 0.45 : 1
        }
        // Before `light`, which is what carries the state: only the change
        // gets the work, as everywhere else in here.
        lightAudio(radio.muted)
        // The band the receiver is in, and the mode it is in, lit.
        let atHz = Double(radio.frequency)
        for b in bandButtons {
            let band = Receiver.bands[b.tag]
            light(b, atHz >= band.lo && atHz <= band.hi)
        }
        for b in modeButtons { light(b, b.tag == radio.mode) }

        if let err = radio.lastError, !radio.isConnected {
            statusLabel.textColor = Pal.warn
            setText(statusLabel, err)
        } else if radio.isConnected && !radio.canControl {
            // The server hands control to one client. Without saying so, the
            // tune buttons look broken rather than refused — setFrequency
            // deliberately drops the call instead of showing a frequency
            // nothing is receiving.
            statusLabel.textColor = Pal.warn
            setText(statusLabel, "connected, but another client holds control of the receiver")
        } else if radio.isConnected {
            statusLabel.textColor = Pal.accent
            // The drop count is the difference between "the producer cannot
            // keep up" and "the output stopped asking": one climbs while the
            // audio breaks up, the other stays flat. Without it, choppy audio
            // is a description rather than a measurement.
            // Drops alone cannot say why. The packet gap beside them can: a
            // large gap means the IQ was late (network or server), a small one
            // with drops climbing means it arrived and this end fell behind.
            let drops = radio.audioUnderruns
            if drops > lastDrops {
                gapAtDrop = radio.maxPacketGapMs
                lastDrops = drops
            }
            // Always shown, 0 included: hidden at 0, "no drops" and "the item
            // is gone" looked the same (asked for on 2026-10-25, and put back
            // on 2026-12-23 after a tidy-up had hidden it again).
            let tail = drops > 0
                ? String(format: "  drops %d (gap was %.0fms)  gap %.0fms",
                         drops, gapAtDrop, radio.maxPacketGapMs)
                : String(format: "  drops 0  gap %.0fms", radio.maxPacketGapMs)
            // Which receiver, first: with two SpyServers on one host the
            // address alone does not say whether this is the HF+ or the V4.
            setText(statusLabel, String(format: "connected  %@  %@  RSSI %.0f dBFS  SNR %.0f dB  %.0f kHz audio%@",
                                      radio.deviceLabel, modeName(radio.mode), radio.rssiDbfs, radio.snrDb,
                                      radio.audioRate / 1000, tail))
        } else {
            statusLabel.textColor = Pal.faint
            setText(statusLabel, "not connected")
        }

        presetTable.visibleCells.forEach { markCell($0) }
    }

    /// Add what is tuned. The name comes from the station database when it
    /// knows the frequency, so the common case needs no typing at all.
    @objc private func addCurrentAsPreset() {
        let region = StationLabel.Region(rawValue: radio.config.jpRegion) ?? .kanto
        let name = StationLabel.lookup(freqHz: Double(radio.frequency), region: region)
            ?? String(format: "%.0f kHz", Double(radio.frequency) / 1000)
        try? PresetStore.add(name: name, frequency: Double(radio.frequency),
                             mode: radio.mode, bandwidth: radio.config.bandwidth(for: radio.mode))
        reloadPresets()
    }

    @objc private func togglePresetEditing() {
        presetTable.setEditing(!presetTable.isEditing, animated: true)
        setTitle(editPresetsButton, presetTable.isEditing ? "Done" : "Edit")
    }

    private func reloadPresets() {
        presets = Receiver.presets()
        presetTable.reloadData()
        rebuildMarkers()
    }

    /// Name, frequency and mode, in a sheet. Reached by a long press on a row,
    /// which leaves a plain tap meaning what it always meant: tune to this.
    @objc private func presetLongPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began,
              let ip = presetTable.indexPathForRow(at: g.location(in: presetTable)),
              case .station(let p) = items[ip.row] else { return }
        let a = UIAlertController(title: "Edit preset", message: nil, preferredStyle: .alert)
        a.addTextField { $0.text = p.name }
        a.addTextField {
            $0.text = formatKHz(p.freq)
            $0.keyboardType = .decimalPad
            $0.placeholder = "kHz"
        }
        a.addTextField {
            $0.text = p.mode < MODE_NAMES.count ? MODE_NAMES[p.mode] : "WFM"
            $0.placeholder = MODE_NAMES.joined(separator: " / ")
        }
        // The antenna selector input this station switches to
        // (docs/antenna-selector.md), typed like the mode: 1-4, empty for the
        // default. Only with a selector configured, and only at 30 MHz and up,
        // where the selector is in the signal path.
        let (antHosts, antDefault) = AntennaSelector.configured()
        let showAntenna = !antHosts.isEmpty && p.freq >= AntennaSelector.minHz
        if showAntenna {
            a.addTextField {
                $0.text = AntennaSelector.valid(p.antenna).map { String($0) } ?? ""
                $0.placeholder = antDefault > 0 ? "Antenna 1-4 (empty: ANT \(antDefault))" : "Antenna 1-4 (empty: no switch)"
                $0.keyboardType = .numberPad
            }
        }
        a.addAction(UIAlertAction(title: "Save", style: .default) { [weak self] _ in
            guard let self else { return }
            let name = a.textFields?[0].text?.trimmingCharacters(in: .whitespaces) ?? p.name
            let khz = Double(a.textFields?[1].text ?? "") ?? (p.freq / 1000)
            let modeText = (a.textFields?[2].text ?? "").uppercased()
            let mode = MODE_NAMES.firstIndex(of: modeText) ?? p.mode
            // Field not shown: the entry keeps what it had.
            let antenna = showAntenna
                ? AntennaSelector.valid(Int(a.textFields?[3].text?.trimmingCharacters(in: .whitespaces) ?? ""))
                : p.antenna
            try? PresetStore.update(oldName: p.name, name: name.isEmpty ? p.name : name,
                                    frequency: khz * 1000, mode: mode,
                                    bandwidth: self.radio.config.bandwidth(for: mode),
                                    antenna: antenna)
            // The station being listened to: its new antenna applies now.
            if (khz * 1000).rounded() == Double(self.radio.frequency) {
                AntennaSelector.shared.reapply(freqHz: Double(self.radio.frequency), mode: self.radio.mode)
            }
            self.reloadPresets()
        })
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(a, animated: true)
    }

    /// Assign only on a change. See the note in `refresh()`.
    private func setText(_ l: UILabel, _ t: String) {
        if l.text != t { l.text = t }
    }
    private func setTitle(_ b: UIButton, _ t: String) {
        if b.title(for: .normal) != t { b.setTitle(t, for: .normal) }
    }

    /// The row the receiver is actually on, by frequency: it may have been
    /// moved by the readout or a tune button rather than by picking a preset.
    private func markCell(_ cell: UITableViewCell) {
        guard let ip = presetTable.indexPath(for: cell),
              case .station(let p) = items[ip.row] else { return }
        let on = abs(p.freq - Double(radio.frequency)) < 1
        cell.contentView.backgroundColor = on
            ? Pal.accent.withAlphaComponent(0.18)
            : (ip.row % 2 == 1 ? Pal.band.withAlphaComponent(0.35) : .clear)
    }
}

extension RadioViewController: UIGestureRecognizerDelegate {
    /// The aim mark watches the same touch the pan and the tap do rather than
    /// competing with them for it.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

extension RadioViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { items.count }

    func tableView(_ t: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let cell = t.dequeueReusableCell(withIdentifier: "p", for: ip)
        cell.backgroundColor = .clear
        cell.contentView.subviews.forEach { $0.removeFromSuperview() }
        switch items[ip.row] {
        case .head(let band):
            let l = UILabel()
            l.text = band
            l.font = xMono(S(19), .bold)
            // The unit is here, once, rather than on every row: it is the same
            // for the whole group, and its column came out of the names.
            let unit = UILabel()
            if ip.row + 1 < items.count, case .station(let p) = items[ip.row + 1] {
                unit.text = formatFreq(p.freq).1
            }
            // As large and as bright as the frequencies it belongs to.
            unit.font = xMono(S(17), .medium); unit.textColor = Pal.text
            unit.translatesAutoresizingMaskIntoConstraints = false
            l.textColor = Self.bandColor(band)
            l.translatesAutoresizingMaskIntoConstraints = false
            let rule = UIView()
            rule.backgroundColor = Self.bandColor(band).withAlphaComponent(0.55)
            rule.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(rule); cell.contentView.addSubview(l)
            cell.contentView.addSubview(unit)
            NSLayoutConstraint.activate([
                rule.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor),
                rule.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor),
                rule.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 4),
                rule.heightAnchor.constraint(equalToConstant: 2),
                l.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: S(8)),
                l.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 2),
                unit.leadingAnchor.constraint(equalTo: l.trailingAnchor, constant: S(6)),
                unit.firstBaselineAnchor.constraint(equalTo: l.firstBaselineAnchor),
            ])
            cell.contentView.backgroundColor = .clear
            cell.selectionStyle = .none
        case .station(let p):
            let f = UILabel(); f.text = formatFreq(p.freq).0; f.font = xMono(S(17), .light); f.textColor = Pal.text
            // Proportional, alone in the row: a name is words, and fixed pitch
            // buys nothing for words while costing them a third of their width.
            // The frequency beside it stays monospaced, which is what keeps the
            // digits from shuffling as the list scrolls past.
            //
            // A name too long for one line takes a second instead of ending in
            // "…": what was cut off was the part that told two stations apart.
            let n = UILabel(); n.text = p.name; n.font = Self.nameFont
            n.textColor = Pal.dim
            n.numberOfLines = 2
            n.lineBreakMode = .byTruncatingTail
            // Named only when it is not what the band is normally heard in.
            let m = UILabel(); m.text = rowMode(p); m.font = Self.rowModeFont; m.textColor = Pal.faint
            f.setContentCompressionResistancePriority(.required, for: .horizontal)
            m.setContentCompressionResistancePriority(.required, for: .horizontal)
            m.setContentHuggingPriority(.required, for: .horizontal)
            n.setContentCompressionResistancePriority(.init(249), for: .horizontal)
            for v in [f, n, m] {
                v.translatesAutoresizingMaskIntoConstraints = false
                cell.contentView.addSubview(v)
            }
            NSLayoutConstraint.activate([
                // To the right, so the digits line up under one another.
                f.trailingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: Self.nameX - S(10)),
                f.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
                n.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: Self.nameX),
                n.trailingAnchor.constraint(lessThanOrEqualTo: m.leadingAnchor, constant: -S(4)),
                n.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
                m.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -S(8)),
                m.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
            ])
            cell.selectionStyle = .default
        }
        markCell(cell)
        return cell
    }

    private static var nameFont: UIFont { .systemFont(ofSize: UI.text(13)) }
    private static var rowModeFont: UIFont { xMono(UI.text(11)) }
    /// Where the names start: past the widest frequency ("100.10") at the
    /// list's own type.
    private static var nameX: CGFloat {
        S(8) + ceil(("100.10" as NSString).size(withAttributes: [.font: xMono(S(17), .light)]).width) + S(8)
    }
    private func rowMode(_ p: Receiver.Preset) -> String {
        p.mode == Receiver.usualMode(Receiver.bandName(ofHz: p.freq)) ? "" : modeName(p.mode)
    }

    /// A station is one line of text and needs the height of one, or two where
    /// its name does not fit in one. The band headings carry a rule above a
    /// 19-point name and are measured separately.
    func tableView(_ t: UITableView, heightForRowAt ip: IndexPath) -> CGFloat {
        guard case .station(let p) = items[ip.row] else { return S(32) }
        let mode = rowMode(p) as NSString
        let modeW = mode.length == 0 ? 0 : ceil(mode.size(withAttributes: [.font: Self.rowModeFont]).width)
        let room = S(300) - Self.nameX - S(4) - modeW - S(8)
        let one = ceil(Self.nameFont.lineHeight)
        let wanted = ceil((p.name as NSString).size(withAttributes: [.font: Self.nameFont]).width)
        return max(S(27), (wanted > room ? one * 2 : one) + S(8))
    }

    /// Only stations can be deleted; the band headings are not rows anyone put
    /// there.
    func tableView(_ t: UITableView, canEditRowAt ip: IndexPath) -> Bool {
        if case .station = items[ip.row] { return true }
        return false
    }

    func tableView(_ t: UITableView, commit style: UITableViewCell.EditingStyle,
                   forRowAt ip: IndexPath) {
        guard style == .delete, case .station(let p) = items[ip.row] else { return }
        try? PresetStore.remove(name: p.name)
        reloadPresets()
    }

    func tableView(_ t: UITableView, didSelectRowAt ip: IndexPath) {
        t.deselectRow(at: ip, animated: true)
        guard case .station(let p) = items[ip.row] else { return }
        // Mode first: landing on an FM frequency still demodulating AM is
        // silence, not a station.
        radio.mode = p.mode
        radio.config.mode = p.mode
        // The window comes along: choosing a station is not aiming inside the
        // one on screen, and a spectrum left where the last pan put it is a
        // display that has stopped following the receiver.
        radio.setFrequency(UInt32(p.freq), recenter: true)
        radio.config.frequencyHz = p.freq
        radio.config.save()
        p.selectAntenna()
        refresh()
    }

    /// One colour per band, as the Mac list uses.
    static func bandColor(_ band: String) -> UIColor {
        switch band {
        case "MW": return UIColor(red: 0.878, green: 0.639, blue: 0.290, alpha: 1)
        case "SW": return UIColor(red: 0.435, green: 0.659, blue: 0.863, alpha: 1)
        case "FM": return UIColor(red: 0.498, green: 0.796, blue: 0.561, alpha: 1)
        default:   return Pal.faint
        }
    }
}


/// A UISlider stood on end.
///
/// UIKit has no vertical slider, and a rotation transform and Auto Layout do
/// not mix — the constraint system sizes the untransformed frame and then the
/// rotation throws it somewhere else. So the host takes the space through
/// constraints and places the slider inside it by hand.
/// A label with room around its text, so a border drawn on it reads as a badge
/// rather than as a box clamped to the glyphs.
final class BadgeLabel: UILabel {
    private var pad: UIEdgeInsets { UIEdgeInsets(top: S(3), left: S(8), bottom: S(3), right: S(8)) }
    /// When set, the width is this text's, so swapping STEREO for the shorter
    /// MONO does not shuffle the row beside it.
    var sizingText: String?
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: pad)) }
    override var intrinsicContentSize: CGSize {
        var s = super.intrinsicContentSize
        if let t = sizingText, let font {
            let w = ceil((t as NSString).size(withAttributes: [.font: font]).width)
            s.width = max(s.width, w)
        }
        return CGSize(width: s.width + pad.left + pad.right,
                      height: s.height + pad.top + pad.bottom)
    }
}

/// A slider whose track is a line rather than a bar. The system track is
/// thick enough to read as a control of its own under the fader cap; the
/// DISPLAY row's two are settings, and the cap is the thing to take hold of.
final class ThinSlider: UISlider {
    override func trackRect(forBounds bounds: CGRect) -> CGRect {
        var r = super.trackRect(forBounds: bounds)
        let h: CGFloat = 3
        r.origin.y = r.midY - h / 2
        r.size.height = h
        return r
    }
}

final class VerticalSliderHost: UIView {
    let slider = UISlider()
    private let caption = UILabel()
    private let readout = UILabel()

    init(caption text: String) {
        super.init(frame: .zero)
        caption.text = text
        caption.font = xMono(S(11))
        caption.textColor = Pal.faint
        caption.textAlignment = .center
        readout.font = xMono(S(11))
        readout.textColor = Pal.dim
        readout.textAlignment = .center
        for v in [slider, caption, readout] { addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func setReadout(_ t: String) { readout.text = t }

    override func layoutSubviews() {
        super.layoutSubviews()
        let capH: CGFloat = S(14)
        caption.frame = CGRect(x: 0, y: 0, width: bounds.width, height: capH)
        readout.frame = CGRect(x: 0, y: bounds.height - capH, width: bounds.width, height: capH)
        let track = bounds.height - capH * 2 - 8
        // Reset before measuring: a transform already applied would otherwise
        // be composed with the new one on every layout pass.
        slider.transform = .identity
        slider.frame = CGRect(x: 0, y: 0, width: max(S(40), track), height: S(30))
        // Negative, so the low end is at the bottom — the way a dB scale reads,
        // and the way the rail on the Mac window is arranged.
        slider.transform = CGAffineTransform(rotationAngle: -.pi / 2)
        slider.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

/// The receiver's settings, as the Mac's options panel has them: a row per
/// setting, tapped to step its value on.
///
/// It drives `radio.config` directly. The Mac's panel talks to a control
/// endpoint because it may be a front-end onto the plugin's receiver; here the
/// app *is* the receiver, and config's didSet already reconfigures the
/// demodulators.
final class OptionsViewController: UITableViewController {
    private let radio: LocalRadio
    private let onChange: () -> Void
    /// The preset store changed (the Antenna row kept a station's antenna).
    var onPresetsChanged: (() -> Void)?

    private enum Kind {
        case bool(get: () -> Bool, set: (Bool) -> Void)
        case list(values: [Double], unit: String, get: () -> Double, set: (Double) -> Void)
        case text(options: [String], get: () -> String, set: (String) -> Void)
        /// A word rather than ON/OFF; tapping runs `tap`.
        case status(get: () -> (text: String, lit: Bool), tap: () -> Void)
    }
    private struct Row { let title: String; let kind: Kind }
    private struct Section { let name: String; var rows: [Row] }
    private var sections: [Section] = []

    init(radio: LocalRadio, onChange: @escaping () -> Void) {
        self.radio = radio
        self.onChange = onChange
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Options"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(done))
        tableView.backgroundColor = Pal.bg
        build()
    }
    @objc private func done() { dismiss(animated: true) }

    /// Rows for the live mode only — an AM receiver has no de-emphasis and an
    /// FM one has no carrier AGC, and showing both with half of them inert is
    /// worse than showing what applies.
    private func build() {
        let r = radio
        var demod: Section
        switch r.mode {
        case 0, 1:
            demod = Section(name: "FM OPTIONS", rows: [
                Row(title: "De-emphasis", kind: .text(options: ["off", "50us", "75us"],
                    get: { r.config.fmDeemphasis }, set: { r.config.fmDeemphasis = $0 })),
                Row(title: "IFNR", kind: .bool(get: { r.config.fmIfnr }, set: { r.config.fmIfnr = $0 })),
                Row(title: "Audio HPF", kind: .bool(get: { r.config.fmHighPass }, set: { r.config.fmHighPass = $0 })),
                Row(title: "Audio LPF", kind: .bool(get: { r.config.fmLowPass }, set: { r.config.fmLowPass = $0 })),
            ])
        case 2:
            demod = Section(name: "AM OPTIONS", rows: [
                Row(title: "Sync detect", kind: .bool(get: { r.config.amSync }, set: { r.config.amSync = $0 })),
                Row(title: "Auto notch", kind: .bool(get: { r.config.amAutoNotch }, set: { r.config.amAutoNotch = $0 })),
                Row(title: "Noise reduction", kind: .bool(get: { r.config.amNr }, set: { r.config.amNr = $0 })),
                Row(title: "NR depth", kind: .list(values: [6, 9, 12, 15], unit: "dB",
                    get: { r.config.amNrDepth }, set: { r.config.amNrDepth = $0 })),
                Row(title: "Carrier AGC", kind: .bool(get: { r.config.amCarrierAgc }, set: { r.config.amCarrierAgc = $0 })),
                Row(title: "AGC attack", kind: .list(values: [5, 10, 20, 50, 100, 200], unit: "",
                    get: { r.config.amAgcAttack }, set: { r.config.amAgcAttack = $0 })),
                Row(title: "AGC decay", kind: .list(values: [1, 2, 5, 8, 12, 20], unit: "",
                    get: { r.config.amAgcDecay }, set: { r.config.amAgcDecay = $0 })),
            ])
        default:
            demod = Section(name: "SSB / CW OPTIONS", rows: [
                Row(title: "BFO pitch", kind: .list(values: [400, 500, 600, 700, 800, 1_000], unit: "Hz",
                    get: { r.config.cwBfoHz }, set: { r.config.cwBfoHz = $0 })),
                // USB / LSB only: CW's signal is itself a steady tone.
                Row(title: "Auto notch", kind: .bool(get: { r.config.ssbAutoNotch }, set: { r.config.ssbAutoNotch = $0 })),
                Row(title: "Noise reduction", kind: .bool(get: { r.config.ssbNr }, set: { r.config.ssbNr = $0 })),
                Row(title: "NR depth", kind: .list(values: [6, 9, 12, 15], unit: "dB",
                    get: { r.config.ssbNrDepth }, set: { r.config.ssbNrDepth = $0 })),
                Row(title: "SSB AGC", kind: .bool(get: { r.config.ssbAgc }, set: { r.config.ssbAgc = $0 })),
            ])
        }
        sections = [
            demod,
            Section(name: "RF", rows: [
                // One row, on whichever of the two gain indices the live
                // mode uses: AM keeps its own so it can be pulled down against
                // a strong medium-wave neighbour, and everything else shares
                // the other (spyService.ts:1214). Shown resolved, so a value
                // never set here reads as the device maximum it is running at
                // rather than as a blank.
                // The list follows the device, not the Airspy HF+ it was
                // written for. Nine steps is that receiver's range; an RTL-SDR
                // Blog V4 has twenty-nine, and two thirds of them were out of
                // reach here — which from the chair is a gain control that does
                // not go anywhere.
                Row(title: "Gain", kind: .list(values: (0...Int(r.maxGainIndex)).map { Double($0) },
                                               unit: "",
                    get: { Double(r.gain) },
                    // Kept as this station's own at once;
                    // LocalRadio.setGainByHand draws that line.
                    set: { v in r.setGainByHand(UInt32(max(0, v))) })),
                Row(title: "Auto gain", kind: .bool(get: { r.autoGain }, set: { r.autoGain = $0 })),
                // Tap saves the gain in force as this station's (preset's)
                // own; tapping while it reads SAVED drops it.
                Row(title: "Station gain", kind: .status(get: {
                        switch r.stationGainSource {
                        case .saved: return ("SAVED", true)
                        case .auto:  return ("AUTO", false)
                        case nil:    return ("BAND", false)
                        }
                    }, tap: {
                        if r.stationGainSource == .saved { r.clearStationGain() } else { r.saveStationGain() }
                    })),
                // The width the receiver streams at, which is the width of the
                // spectrum. The Mac has it in its toolbar; here it was not
                // offered at all, so each receiver stayed on whatever stage it
                // was first given (300 kHz on the V4, 456 on the HF+).
                // Shown as the config has it, so a pick reads as picked while
                // the stream restarts at the new rate.
            ] + (r.iqChoices.isEmpty ? [] : [
                Row(title: "IQ rate", kind: .list(values: r.iqChoices.map { Double($0.rateHz) }, unit: "kHz",
                    get: {
                        let c = r.config
                        let hit = r.iqChoices.first { $0.stage == c.iqDecimation
                            && ($0.rtlBase == nil || $0.rtlBase == c.rtlSampleRate) }
                        return Double(hit?.rateHz ?? r.iqRateHz)
                    },
                    set: { v in
                        if let c = r.iqChoices.first(where: { Double($0.rateHz) == v }) { r.chooseIq(c) }
                    })),
            ]) + [
                Row(title: "IQ NR", kind: .bool(get: { r.iqNrEnabled }, set: { r.iqNrEnabled = $0 })),
                Row(title: "Levelling", kind: .bool(get: { r.levelingEnabled }, set: { r.levelingEnabled = $0 })),
            ]),
            // The transform's own settings, which the Mac keeps in its toolbar.
            // Framerate and smoothing are what get ridden — a slow trace is
            // easier to read a weak carrier off, a fast one is easier to tune
            // by — and both survive a relaunch now that they are in the config.
            Section(name: "DISPLAY", rows: [
                // The whole ladder, as the standalone Mac window offers it: this
                // app runs its own receiver, so the transform is its own to size.
                // 65536 is what SDR++ runs here — about 12 dB of noise floor
                // against 4096 — and 256 is for a slow machine.
                // 0 is auto: the app picks the smallest size that still gives
                // the trace a bin per drawn column at the current zoom, so
                // zooming in does not turn the waveform into a staircase.
                Row(title: "FFT size", kind: .list(values: [0, 256, 512, 1024, 2048, 4096,
                                                            8192, 16384, 32768, 65536], unit: "fft",
                    get: { Double(r.config.spectrumFftSize) }, set: { r.fftSize = Int($0) })),
                Row(title: "Framerate", kind: .list(values: [5, 10, 16, 24, 30, 60], unit: "fps",
                    get: { Double(r.fps) }, set: { r.fps = Int($0) })),
                // SDR++'s "smoothing speed", and the plugin's: **larger follows
                // faster**, so larger is less averaging. 16 is what SDR++ is set
                // to here, 30 is the plugin's default, and 600 at 60 fps drives
                // the coefficient to 1 — no averaging at all.
                Row(title: "Smooth speed", kind: .list(values: [2, 4, 8, 16, 30, 60, 120, 300, 600],
                    unit: "", get: { r.smoothSpeed }, set: { r.smoothSpeed = $0 })),
            ]),
            Section(name: "RECEIVER", rows: [
                Row(title: "Tune mode", kind: .text(options: ["preset", "vfo"],
                    get: { r.config.tuneMode }, set: { r.config.tuneMode = $0 })),
                Row(title: "JP region", kind: .text(options: StationLabel.Region.allCases.map(\.rawValue),
                    get: { r.config.jpRegion }, set: { r.config.jpRegion = $0 })),
                Row(title: "Connect at start", kind: .bool(get: { r.config.autoDirect },
                    set: { r.config.autoDirect = $0 })),
                // Same three names and the same file the Mac window reads, so
                // one machine's setting is not another's mystery.
                Row(title: "UI scale", kind: .text(options: UI.names,
                    get: { r.config.uiScale }, set: { r.config.uiScale = $0 })),
                // The hub presets and station gains sync through (docs/sync.md).
                // Empty is no sync; tapping asks for the address.
                Row(title: "Sync hub", kind: .status(
                    get: { r.config.syncHubs.isEmpty ? ("off", false) : (r.config.syncHubs, true) },
                    tap: { [weak self] in self?.askSyncHub() })),
                // The antenna selector (docs/antenna-selector.md): where it is,
                // and the input a preset without one of its own switches to
                // (0: none).
                // Not a switch itself — that is the RF section's Antenna row.
                Row(title: "Antsel host", kind: .status(
                    get: { r.config.antselHosts.isEmpty ? ("off", false) : (r.config.antselHosts, true) },
                    tap: { [weak self] in self?.askAntselHosts() })),
                Row(title: "Default ANT", kind: .text(options: ["off", "1", "2", "3", "4"],
                    get: { r.config.antselDefault == 0 ? "off" : String(r.config.antselDefault) }, set: {
                        r.config.antselDefault = Int($0) ?? 0
                        // After apply's save: the selector reads the saved config.
                        DispatchQueue.main.async {
                            AntennaSelector.shared.reapply(freqHz: Double(r.frequency), mode: r.mode)
                        }
                    })),
            ]),
        ]
        // The antenna selector's input, picked by hand: switches at once. Only
        // with a selector configured; asked again on every rebuild, since its
        // own buttons and the other apps move it too.
        if !r.config.antselHosts.isEmpty, let i = sections.firstIndex(where: { $0.name == "RF" }) {
            let at = (sections[i].rows.firstIndex { $0.title == "Station gain" } ?? sections[i].rows.count - 1) + 1
            sections[i].rows.insert(Row(title: "Antenna", kind: .text(options: ["ANT 1", "ANT 2", "ANT 3", "ANT 4"],
                get: { AntennaSelector.shared.current.map { "ANT \($0)" } ?? "—" },
                set: { [weak self] v in
                    // On a preset the pick is kept as that station's antenna
                    // (AntennaSelector.pickByHand); the preset list holds the
                    // antennas, so it is read again.
                    guard let n = Int(v.replacingOccurrences(of: "ANT ", with: "")),
                          AntennaSelector.shared.pickByHand(n, freqHz: Double(r.frequency), mode: r.mode) else { return }
                    self?.onPresetsChanged?()
                })), at: at)
            AntennaSelector.shared.refresh(minInterval: 1) { [weak self] in self?.tableView.reloadData() }
        }
        tableView.reloadData()
    }

    override func numberOfSections(in t: UITableView) -> Int { sections.count }
    override func tableView(_ t: UITableView, titleForHeaderInSection s: Int) -> String? { sections[s].name }
    override func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { sections[s].rows.count }

    override func tableView(_ t: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let row = sections[ip.section].rows[ip.row]
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        cell.textLabel?.text = row.title
        cell.textLabel?.font = xMono(UI.text(15))
        cell.detailTextLabel?.font = xMono(UI.text(15), .medium)
        cell.backgroundColor = Pal.panel
        cell.textLabel?.textColor = Pal.dim
        switch row.kind {
        case .bool(let get, _):
            cell.detailTextLabel?.text = get() ? "ON" : "OFF"
            cell.detailTextLabel?.textColor = get() ? Pal.accent : Pal.faint
            cell.selectionStyle = .default
        case .list(let values, let unit, let get, let set):
            let titles = values.map { Self.listTitle($0, unit: unit) }
            let cur = get()
            cell.accessoryView = pullDown(titles,
                                          selected: values.firstIndex { abs($0 - cur) < 0.001 },
                                          fallback: Self.listTitle(cur, unit: unit)) { [weak self] i in
                self?.apply { set(values[i]) }
            }
            // The control is the pull-down, so the row does not offer itself.
            cell.selectionStyle = .none
        case .status(let get, _):
            let s = get()
            cell.detailTextLabel?.text = s.text
            cell.detailTextLabel?.textColor = s.lit ? Pal.accent : Pal.faint
            cell.selectionStyle = .default
        case .text(let options, let get, let set):
            cell.accessoryView = pullDown(options,
                                          selected: options.firstIndex(of: get()),
                                          fallback: get()) { [weak self] i in
                self?.apply { set(options[i]) }
            }
            cell.selectionStyle = .none
        }
        return cell
    }

    private static func listTitle(_ v: Double, unit: String) -> String {
        // The FFT size has a zero, and zero bins is not a size — it is the
        // instruction to choose one.
        if unit == "fft" { return v == 0 ? "auto" : String(format: "%g", v) }
        return unit == "kHz" ? String(format: "%g kHz", v / 1000)
      : unit.isEmpty ? String(format: "%g", v)
      : String(format: "%g %@", v, unit)
    }

    /// The value, and every value it could be, one tap away.
    ///
    /// The rows used to step and wrap, the way the Mac panel's do. That is fine
    /// for three options and tedious for eight, and it never says what the
    /// eight are — a JP region or a framerate is something to pick, not
    /// something to walk past. `fallback` covers a value the list does not hold,
    /// so a config written by hand still reads as itself.
    private func pullDown(_ titles: [String], selected: Int?, fallback: String,
                          pick: @escaping (Int) -> Void) -> UIButton {
        let b = UIButton(type: .system)
        var cfg = UIButton.Configuration.plain()
        // Vertical padding, so the tap target is a row's height rather than a
        // line of text's.
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 0)
        cfg.image = UIImage(systemName: "chevron.up.chevron.down")
        cfg.imagePlacement = .trailing
        cfg.imagePadding = 6
        cfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 11)
        var title = AttributedString(selected.map { titles[$0] } ?? fallback)
        title.font = xMono(UI.text(15), .medium)
        title.foregroundColor = Pal.text
        cfg.attributedTitle = title
        b.configuration = cfg
        b.tintColor = Pal.faint
        b.menu = UIMenu(children: titles.enumerated().map { i, t in
            UIAction(title: t, state: i == selected ? .on : .off) { _ in pick(i) }
        })
        b.showsMenuAsPrimaryAction = true
        b.sizeToFit()
        return b
    }

    /// Tap toggles a boolean; the pull-downs carry everything else.
    override func tableView(_ t: UITableView, didSelectRowAt ip: IndexPath) {
        t.deselectRow(at: ip, animated: true)
        switch sections[ip.section].rows[ip.row].kind {
        case .bool(let get, let set): apply { set(!get()) }
        case .status(_, let tap):     apply { tap() }
        default: return
        }
    }

    /// "host" or "host:port", comma-separated for more than one; empty turns
    /// sync off. Takes effect at once: the sync timer restarts on the new list.
    private func askSyncHub() {
        let a = UIAlertController(title: "Sync hub",
                                  message: "Address of the deck-rx sync hub (port 8772 if none is given). Empty: no sync.",
                                  preferredStyle: .alert)
        a.addTextField { [radio] f in
            f.text = radio.config.syncHubs
            f.placeholder = "host or host:port"
            f.keyboardType = .URL
            f.autocapitalizationType = .none
            f.autocorrectionType = .no
        }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        a.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak a] _ in
            guard let self else { return }
            let v = (a?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            self.apply { self.radio.config.syncHubs = v }
            SyncClient.shared.start()
        })
        present(a, animated: true)
    }

    /// "host" or "host:port", comma-separated: every one is asked and the one
    /// with the box plugged in is used. Empty: no selector.
    private func askAntselHosts() {
        let a = UIAlertController(title: "Antenna selector",
                                  message: "Address of the antenna selector server (port 8790 if none is given), comma-separated for more than one. Empty: none.",
                                  preferredStyle: .alert)
        a.addTextField { [radio] f in
            f.text = radio.config.antselHosts
            f.placeholder = "host or host:port"
            f.keyboardType = .URL
            f.autocapitalizationType = .none
            f.autocorrectionType = .no
        }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        a.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak a] _ in
            guard let self else { return }
            let v = (a?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            self.apply { self.radio.config.antselHosts = v }
            AntennaSelector.shared.reapply(freqHz: Double(self.radio.frequency), mode: self.radio.mode)
        })
        present(a, animated: true)
    }

    private func apply(_ change: () -> Void) {
        change()
        // Saving is not applying — but applying is now `config`'s own job, so
        // writing the value above is enough. See LocalRadio.applyConfig.
        radio.config.save()
        // The mode's own section may have changed shape; rebuild rather than
        // reload one row.
        build()
        onChange()
    }
}

#endif
