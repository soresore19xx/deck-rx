import Foundation
import os

/// The app's log lines (`[antsel] …`, `[sync] …`), in NSLog's call shape.
/// NSLog's text reaches the unified log as `<private>` on current macOS and
/// iOS, so what the docs point at could not be read there (2026-12-02: no
/// `[antsel]` line of Solo's could be found). Here the text is public, under
/// the subsystem `deck-rx`:
///
///     log show --last 30m --predicate 'subsystem == "deck-rx"'
///
/// and, as NSLog did, also on stderr, for a run from a terminal. With no
/// arguments the text is taken as it is, not as a format: most calls build it
/// by interpolation, and a preset name holding "%@" would otherwise be read as
/// a specifier with nothing behind it.
private let appLogger = Logger(subsystem: "deck-rx", category: "app")
private let appLogStamp: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f
}()
private let appLogLock = NSLock()

func appLogText(_ format: String, _ args: [CVarArg]) -> String {
    args.isEmpty ? format : String(format: format, arguments: args)
}

func appLog(_ format: String, _ args: CVarArg...) {
    let s = appLogText(format, args)
    appLogger.notice("\(s, privacy: .public)")
    appLogLock.lock()
    let line = "\(appLogStamp.string(from: Date())) \(ProcessInfo.processInfo.processName)[\(getpid())] \(s)\n"
    appLogLock.unlock()
    FileHandle.standardError.write(Data(line.utf8))
}

#if canImport(UIKit)
import UIKit
typealias XColor = UIColor
typealias XView = UIView
typealias XFont = UIFont
#else
import AppKit
typealias XColor = NSColor
typealias XView = NSView
typealias XFont = NSFont
#endif

/// The handful of drawing calls that are spelled differently on each platform.
///
/// Everything else in the views is already CoreGraphics, which is the same on
/// both — these are the seams, and keeping them in one place is what lets a
/// view like the spectrum be one file rather than two that drift.
extension XView {
    /// UIKit spells this as a method; AppKit as a property.
    func redraw() {
        #if canImport(UIKit)
        setNeedsDisplay()
        #else
        needsDisplay = true
        #endif
    }

    /// Tell UIKit that this view draws itself and must be asked again when it
    /// changes size.
    ///
    /// A UIView defaults to `.scaleToFill`, which on a bounds change stretches
    /// the last drawing rather than calling draw(_:) — so a readout whose width
    /// follows its digit count came back with the previous frequency still
    /// under the new one. AppKit redraws on resize already, so this is a UIKit
    /// line, not a difference in what the views do.
    func configureCustomDrawing() {
        #if canImport(UIKit)
        contentMode = .redraw
        clearsContextBeforeDrawing = true
        #endif
    }

    /// Give the view a backing layer and a ground colour. UIKit views always
    /// have a layer; AppKit ones have to be asked for one first.
    func setBacking(_ color: XColor) {
        #if canImport(UIKit)
        layer.backgroundColor = color.cgColor
        #else
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        #endif
    }

    /// Device pixels per point, for the one thing that is sized in pixels
    /// rather than points: the waterfall's bitmap. Sizing it in points let a
    /// 2x display stretch each pixel over four, and the waterfall alone looked
    /// soft against crisp text.
    var pixelScale: CGFloat {
        #if canImport(UIKit)
        return window?.screen.scale ?? traitCollection.displayScale
        #else
        return window?.backingScaleFactor ?? 1
        #endif
    }

    /// The cursor rects need rebuilding. Nothing to do where there is no
    /// cursor.
    func invalidateCursors() {
        #if !canImport(UIKit)
        window?.invalidateCursorRects(for: self)
        #endif
    }

    /// The context a draw(_:) override is drawing into.
    var currentContext: CGContext? {
        #if canImport(UIKit)
        return UIGraphicsGetCurrentContext()
        #else
        return NSGraphicsContext.current?.cgContext
        #endif
    }
}

/// A monospaced face at a weight, on either platform. The window is built on
/// one, and the weights are named the same in both frameworks.
func xMono(_ size: CGFloat, _ weight: XFont.Weight = .regular) -> XFont {
    XFont.monospacedSystemFont(ofSize: size, weight: weight)
}

/// The one place a platform difference is allowed to live.
///
/// The receiver — protocol, FFT, demodulators, audio queue — is the same code
/// on both platforms, and stays that way: a second copy of the demodulator for
/// iOS is how the two would quietly stop agreeing about what a signal sounds
/// like. What actually differs is where files go, and that is small enough to
/// answer here rather than with `#if` scattered through the sources.
///
/// macOS keeps every path exactly where it was. Nothing below changes what the
/// existing app reads or writes.
enum Plat {

    /// Application Support, per platform.
    ///
    /// macOS: the real home directory, next to the plugin this app grew out of.
    /// iOS: the app container. There is no user home to reach for, and the
    /// container's Application Support is already private to this app, so the
    /// bundle-id subdirectory the Mac needs is not needed here.
    static let appSupport: URL = {
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
        #else
        let fm = FileManager.default
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
        #endif
    }()

    /// Whether this process may write the user's own files (the settings, the
    /// gain memory, the mono list, the sync state) where the apps keep them.
    ///
    /// The apps may. A plain binary built from these sources may not: a test
    /// runner or a replay tool constructs a `LocalRadio`, and its config's
    /// `didSet` reaches a `save()`. The test runner has named its own files by
    /// environment variable since 2026-09-10, when it replaced a working
    /// `host` with the loopback default. On 2026-12-27 a replay tool run
    /// without those variables did it again, and took the per-device gains and
    /// the sync hubs with it. A rule that has to be remembered at every run is
    /// not a guard, and a binary with no bundle identifier is not the app. A
    /// file named by its environment variable is the caller's own and is
    /// always written.
    static let writesUserFiles = Bundle.main.bundleIdentifier != nil

    /// Scratch directory for the status feed and the liveness flag.
    ///
    /// Those two are the front-end's channel to the plugin, which exists only
    /// on the Mac. On iOS the path is still defined — the code that names it
    /// compiles for both — but nothing there writes or reads it.
    static let scratch: String = {
        #if os(macOS)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: "/Volumes/RAMDisk", isDirectory: &isDir),
           isDir.boolValue {
            return "/Volumes/RAMDisk"
        }
        return "/tmp"
        #else
        return NSTemporaryDirectory()
        #endif
    }()

    /// True where a Stream Deck plugin can exist at all. Guards the paths that
    /// only mean something next to one: the plugin's config seed, its data
    /// directory, the SDR++ bookmark file the importer reads.
    #if os(macOS)
    static let hasPluginHost = true
    #else
    static let hasPluginHost = false
    #endif
}


/// The window's palette, in a form both platforms can build a colour from.
///
/// The one place a shade is written down. `enum P` in main.swift used to carry
/// its own copies of all twelve and now forwards here, so a colour changes in
/// one file (2026-09-22; the duplication was deliberate while the AppKit views
/// were being ported, and outlived that).
enum Pal {
    static let bg     = XColor(red: 0.071, green: 0.075, blue: 0.086, alpha: 1) // #121316
    static let panel  = XColor(red: 0.090, green: 0.094, blue: 0.110, alpha: 1) // #17181C
    static let sunken = XColor(red: 0.047, green: 0.051, blue: 0.059, alpha: 1) // #0C0D0F
    /// Separator between rows. The first attempt was #25272D against a
    /// #17181C panel — a difference small enough that the line was not there
    /// as far as the eye was concerned. A separator nobody can see is not a
    /// separator; this one is meant to be read, not merely to exist.
    static let rule   = XColor(red: 0.271, green: 0.286, blue: 0.322, alpha: 1) // #454952
    // Contrast against the near-black panels, not just a tidy grey ramp. The
    // previous dim/faint pair measured about 5:1 and 3.4:1 against #17181C —
    // the second is below the readable floor for text at any size, and it was
    // carrying units, section headers and axis labels. These are ~10:1 and
    // ~6.3:1, so a secondary label still reads as secondary but is legible.
    static let text   = XColor(red: 0.941, green: 0.949, blue: 0.961, alpha: 1) // #F0F2F5
    static let dim    = XColor(red: 0.765, green: 0.788, blue: 0.816, alpha: 1) // #C3C9D0
    static let faint  = XColor(red: 0.596, green: 0.627, blue: 0.659, alpha: 1) // #98A0A8
    static let accent = XColor(red: 0.349, green: 0.851, blue: 0.451, alpha: 1) // #59D973
    static let line   = XColor(red: 0.149, green: 0.157, blue: 0.176, alpha: 1) // #26282D
    /// Every other row's background. A line per row read as a table with more
    /// structure than the content has; banding separates the rows without
    /// drawing anything, and a row's own name and value sit on one shade.
    /// #212328 first, which against a #17181C panel was invisible — the same
    /// mistake as the rule colour, made twice. Banding that cannot be seen is
    /// not banding.
    static let band   = XColor(red: 0.208, green: 0.220, blue: 0.251, alpha: 1) // #353840
    static let blue   = XColor(red: 0.400, green: 0.702, blue: 0.949, alpha: 1) // #66B3F2
    static let warn   = XColor(red: 0.949, green: 0.749, blue: 0.349, alpha: 1) // #F2BF59
}
