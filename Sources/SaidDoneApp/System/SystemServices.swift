import AppKit
import ApplicationServices
import CoreAudio
import Observation
import ServiceManagement
import SwiftUI

// MARK: - Output mute

/// Mutes the default output while recording so playing media doesn't bleed into the microphone. The token exists
/// only when SaidDone did the muting, so a user who was already muted stays muted afterwards.
struct MuteToken {
    let device: AudioDeviceID

    static func muteOutput() -> MuteToken? {
        guard let device = defaultOutput(), muted(device) == false, setMuted(device, true) else { return nil }
        return MuteToken(device: device)
    }

    func restore() { _ = Self.setMuted(device, false) }

    private static let muteAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)

    private static func defaultOutput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != 0 ? device : nil
    }

    /// nil when the device has no mute control.
    private static func muted(_ device: AudioDeviceID) -> Bool? {
        var address = muteAddress
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value != 0 : nil
    }

    private static func setMuted(_ device: AudioDeviceID, _ muted: Bool) -> Bool {
        var address = muteAddress
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}

// MARK: - Browser tab site

/// The frontmost browser tab's address, for site tone rules. Walks up `kAXParentAttribute` from the focused DOM
/// element to `AXWebArea` (supporting both `CFURL`/`URL` and `String` values for `AXURL`), then falls back to the
/// window's `AXDocument` / `AXURL`. Firefox exposes neither, so it stays out of the list on purpose.
@MainActor
enum BrowserSite {
    nonisolated static let maxParentWalk = 12

    private static let readers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser",
        "company.thebrowser.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "org.chromium.Chromium",
    ]

    /// Parses an AX URL attribute value (`CFURL`, `NSURL`, `URL`, or `String`) into an `http(s)` URL string.
    nonisolated static func httpURL(from value: Any?) -> String? {
        guard let raw = Inserter.urlString(from: value)?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("http://") || raw.hasPrefix("https://")
        else { return nil }
        return raw
    }

    /// Walks up `parent` up to `maxDepth` hops looking for an `http(s)` URL on `AXURL` or `AXDocument` (hitting
    /// `AXWebArea` for Chromium and WebKit), then checks `window` as a final fallback.
    nonisolated static func findURL<Node>(
        startingAt start: Node,
        maxDepth: Int = maxParentWalk,
        urlValue: (Node) -> Any?,
        documentValue: (Node) -> Any?,
        role: (Node) -> String?,
        parent: (Node) -> Node?,
        window: (Node) -> Node?
    ) -> String? {
        var current: Node? = start
        var hops = 0
        while let node = current, hops <= maxDepth {
            if let url = httpURL(from: urlValue(node)) { return url }
            if let doc = httpURL(from: documentValue(node)) { return doc }
            // Keep walking past an iframe AXWebArea without an http(s) URL (e.g. about:blank), up to maxDepth.
            _ = role(node)
            hops += 1
            current = parent(node)
        }
        if let win = window(start) {
            if let url = httpURL(from: urlValue(win)) { return url }
            if let doc = httpURL(from: documentValue(win)) { return doc }
        }
        return nil
    }

    /// The page URL, or nil when the frontmost app is not a supported browser (or Accessibility is off).
    static func url(frontmost bundleID: String?) -> String? {
        guard let bundleID, readers.contains(bundleID), AXIsProcessTrusted(),
              let focused = Inserter.focusedElement() else { return nil }
        return findURL(
            startingAt: focused,
            maxDepth: maxParentWalk,
            urlValue: { Inserter.rawAttribute($0, kAXURLAttribute as String) },
            documentValue: { Inserter.rawAttribute($0, "AXDocument") },
            role: { Inserter.string($0, kAXRoleAttribute as String) },
            parent: { Inserter.elementAttribute($0, kAXParentAttribute as String) },
            window: { Inserter.elementAttribute($0, kAXWindowAttribute as String) }
        )
    }
}

// MARK: - Sounds

enum Sounds {
    case start, done, failed

    func play() {
        let name = switch self {
        case .start: "Tink"
        case .done: "Pop"
        case .failed: "Basso"
        }
        NSSound(named: name)?.play()
    }
}

// MARK: - Notification observer token

/// Removes a `NotificationCenter` block observer automatically on `deinit` (safe under Swift 6 `nonisolated deinit`).
final class NotificationObserverToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: NSObjectProtocol

    init(center: NotificationCenter = .default, name: Notification.Name, object: Any? = nil,
         queue: OperationQueue? = .main, using block: @escaping @Sendable (Notification) -> Void) {
        self.center = center
        token = center.addObserver(forName: name, object: object, queue: queue, using: block)
    }

    deinit {
        center.removeObserver(token)
    }
}

// MARK: - Launch at login

/// The system owns this setting; reading it back is the only source of truth.
@MainActor @Observable
final class LoginItem {
    private(set) var enabled = SMAppService.mainApp.status == .enabled
    private(set) var needsApproval = SMAppService.mainApp.status == .requiresApproval

    @ObservationIgnored private var activeObserver: NotificationObserverToken?

    init() {
        activeObserver = NotificationObserverToken(name: NSApplication.didBecomeActiveNotification) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        let status = SMAppService.mainApp.status
        enabled = status == .enabled
        needsApproval = status == .requiresApproval
    }

    func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.error("login item: \(error.localizedDescription, privacy: .public)")
        }
        refresh()
        if needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}

// MARK: - Observation for AppKit

/// Runs `apply` with the value `read` produces now and again whenever the observable state it reads changes.
/// AppKit consumers (status icon, panels, the hotkey Esc flag) use this instead of copies kept in sync.
@MainActor
enum Observe {
    static func track<T: Equatable>(_ read: @escaping @MainActor () -> T, apply: @escaping @MainActor (T) -> Void) {
        Tracker(read: read, apply: apply).step()
    }

    /// Kept alive by the pending change handler of whatever it observes.
    @MainActor
    private final class Tracker<T: Equatable> {
        let read: @MainActor () -> T
        let apply: @MainActor (T) -> Void
        var last: T?

        init(read: @escaping @MainActor () -> T, apply: @escaping @MainActor (T) -> Void) {
            self.read = read
            self.apply = apply
        }

        func step() {
            let value = withObservationTracking { read() } onChange: {
                Task { @MainActor in self.step() }
            }
            if value != last {
                last = value
                apply(value)
            }
        }
    }
}
