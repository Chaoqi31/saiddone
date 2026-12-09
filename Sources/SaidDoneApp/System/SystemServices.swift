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

    nonisolated private static let readers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser",
        "company.thebrowser.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "org.chromium.Chromium",
    ]

    nonisolated static func httpURL(from value: Any?) -> String? {
        guard let raw = Inserter.urlString(from: value)?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("http://") || raw.hasPrefix("https://")
        else { return nil }
        return raw
    }

    nonisolated static func findURL<Node>(
        startingAt start: Node,
        maxDepth: Int = maxParentWalk,
        urlValue: (Node) -> Any?,
        documentValue: (Node) -> Any?,
        parent: (Node) -> Node?,
        window: (Node) -> Node?
    ) -> String? {
        var current: Node? = start
        var hops = 0
        while let node = current, hops <= maxDepth {
            if let url = httpURL(from: urlValue(node)) { return url }
            if let doc = httpURL(from: documentValue(node)) { return doc }
            hops += 1
            current = parent(node)
        }
        if let win = window(start) {
            if let url = httpURL(from: urlValue(win)) { return url }
            if let doc = httpURL(from: documentValue(win)) { return doc }
        }
        return nil
    }

    nonisolated static func isSupportedBrowser(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return readers.contains(bundleID)
    }

    /// The page URL, or nil when the frontmost app is not a supported browser (or Accessibility is off).
    static func url(frontmost bundleID: String?) -> String? {
        urlOffMain(frontmost: bundleID, pid: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    /// Thread-safe AX lookup using a pre-captured PID so `Dictation.end` can resolve site tones off the critical path.
    nonisolated static func urlOffMain(frontmost bundleID: String?, pid: pid_t?) -> String? {
        url(
            frontmost: bundleID,
            isTrusted: { AXIsProcessTrusted() },
            focusedElement: { Inserter.focusedElementEnablingManualAXIfNeeded(pid: pid) },
            urlValue: { Inserter.rawAttribute($0, kAXURLAttribute as String) },
            documentValue: { Inserter.rawAttribute($0, "AXDocument") },
            parent: { Inserter.elementAttribute($0, kAXParentAttribute as String) },
            window: { Inserter.elementAttribute($0, kAXWindowAttribute as String) }
        )
    }

    nonisolated static func url<Node>(
        frontmost bundleID: String?,
        isTrusted: () -> Bool,
        focusedElement: () -> Node?,
        urlValue: (Node) -> Any?,
        documentValue: (Node) -> Any?,
        parent: (Node) -> Node?,
        window: (Node) -> Node?
    ) -> String? {
        guard let bundleID, readers.contains(bundleID), isTrusted(),
              let focused = focusedElement() else { return nil }
        return findURL(
            startingAt: focused,
            maxDepth: maxParentWalk,
            urlValue: urlValue,
            documentValue: documentValue,
            parent: parent,
            window: window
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
