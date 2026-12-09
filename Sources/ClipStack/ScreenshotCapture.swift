import Carbon.HIToolbox
import AppKit

/// Hands Apple's ⇧⌘3 / ⇧⌘4 / ⇧⌘5 to ClipStack (and back). Apple's bindings live in com.apple.symbolichotkeys;
/// ids 28 / 30 / 184 are the "save to file" variants. The ⇧⌃⌘ copy-to-clipboard ones (29 / 31) are left alone.
enum SystemScreenshotKeys {
    private static let ids: [(id: Int, kind: CaptureKind, key: Int, code: Int)] = [
        (28, .screen, 51, kVK_ANSI_3), (30, .area, 52, kVK_ANSI_4), (184, .window, 53, kVK_ANSI_5)]

    static var takenOver: Bool { UserDefaults.standard.bool(forKey: "capture.tookOverSystemKeys") }

    /// true on success. Disables Apple's shortcuts, applies the change without logout, and binds ours to ⇧⌘3/4/5.
    @discardableResult static func takeOver() -> Bool {
        for e in ids { guard setEnabled(false, e) else { return false } }
        activate()
        for e in ids { Settings.setCaptureHotKey(e.kind, keyCode: UInt32(e.code), modifiers: [.command, .shift]) }
        Settings.captureEnabled = true
        UserDefaults.standard.set(true, forKey: "capture.tookOverSystemKeys")
        return true
    }

    /// Re-enables Apple's shortcuts and moves ours back to ⌃⇧3/4/5.
    @discardableResult static func restore() -> Bool {
        for e in ids { guard setEnabled(true, e) else { return false } }
        activate()
        for e in ids { Settings.setCaptureHotKey(e.kind, keyCode: UInt32(e.code), modifiers: [.control, .shift]) }
        UserDefaults.standard.set(false, forKey: "capture.tookOverSystemKeys")
        return true
    }

    /// Apple's floating thumbnail delays writing the screenshot file by ~5 s. `instant` = true hides it
    /// so the file (and the clip) appear immediately. Takes effect for the next screenshot, no restart.
    @discardableResult static func setFloatingThumbnail(hidden: Bool) -> Bool {
        run("/usr/bin/defaults", ["write", "com.apple.screencapture", "show-thumbnail", "-bool", hidden ? "false" : "true"])
    }

    private static func setEnabled(_ on: Bool, _ e: (id: Int, kind: CaptureKind, key: Int, code: Int)) -> Bool {
        let value = "{ enabled = \(on ? 1 : 0); value = { parameters = (\(e.key), \(e.code), 1179648); type = standard; }; }"
        return run("/usr/bin/defaults", ["write", "com.apple.symbolichotkeys", "AppleSymbolicHotKeys", "-dict-add", "\(e.id)", value])
    }
    /// Makes the preference pane daemon re-read symbolic hotkeys so the change applies at once.
    private static func activate() {
        _ = run("/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings", ["-u"])
    }
    private static func run(_ path: String, _ args: [String]) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { NSLog("ClipStack: \(path) failed: \(error)"); return false }
    }
}

enum CaptureKind: String, CaseIterable {
    case area, window, screen

    var title: String {
        switch self {
        case .area: return "Capture Area"
        case .window: return "Capture Window"
        case .screen: return "Capture Screen"
        }
    }

    /// Arguments for /usr/sbin/screencapture.
    var arguments: [String] {
        switch self {
        case .area: return ["-i", "-s"]     // interactive, selection only
        case .window: return ["-i", "-W"]   // interactive, start in window mode
        case .screen: return []             // whole screen, no interaction
        }
    }
}

/// Runs macOS's own capture engine (`screencapture`) so the file is written the instant the shot is taken —
/// no floating thumbnail delay — and hands it straight to the ScreenshotWatcher pipeline.
final class ScreenshotCapture {
    private let watcher: ScreenshotWatcher
    private var hotKeys: [HotKey] = []
    private var running = false

    init(watcher: ScreenshotWatcher) {
        self.watcher = watcher
        for kind in CaptureKind.allCases {
            hotKeys.append(HotKey(binding: {
                guard Settings.captureEnabled, let b = Settings.captureHotKey(kind) else { return nil }
                return (b.keyCode, Settings.carbonModifiers(b.modifiers))
            }, handler: { [weak self] in self?.capture(kind) }))
        }
    }

    func capture(_ kind: CaptureKind) {
        guard !running else { return }
        running = true
        let app = watcher.frontmostAppName()
        let dest = watcher.plannedDestination(appName: app)
        watcher.reserve(dest)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = kind.arguments + [dest.path]
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.running = false
                if FileManager.default.fileExists(atPath: dest.path) {
                    self?.watcher.ingestNow(dest, appName: app)
                }
                // else: user pressed Esc — nothing written.
            }
        }
        do { try p.run() } catch {
            running = false
            NSLog("ClipStack: screencapture failed: \(error)")
        }
    }
}
