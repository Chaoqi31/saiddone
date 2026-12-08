import AppKit
import ApplicationServices
import AVFoundation
import Observation
import os
import SaidDoneCore
import SaidDoneEngines

/// Microphone, Accessibility and 🌐-key state, refreshed when SaidDone becomes active and polled while Accessibility
/// is still missing (macOS sends no notification when it is granted).
@MainActor @Observable
final class PermissionsModel {
    /// System permission & settings probes; injectable so tests stay 100% deterministic regardless of host TCC state.
    struct Probe: Sendable {
        var microphone: @Sendable () -> AVAuthorizationStatus
        var accessibility: @Sendable () -> Bool
        var globeKeyFree: @Sendable () -> Bool
        var requestMicrophone: @Sendable () async -> Bool
        var promptAccessibility: @Sendable () -> Bool
        var openSettings: @Sendable (String) -> Void
        var openKeyboardSettings: @Sendable () -> Void
        var pollAccessibility: Bool

        static let live = Probe(
            microphone: { AVCaptureDevice.authorizationStatus(for: .audio) },
            accessibility: { AXIsProcessTrusted() },
            globeKeyFree: { PermissionsModel.readGlobeKeyFree() },
            requestMicrophone: { await AVCaptureDevice.requestAccess(for: .audio) },
            promptAccessibility: { AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) },
            openSettings: { anchor in
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
                    NSWorkspace.shared.open(url)
                }
            },
            openKeyboardSettings: {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            },
            pollAccessibility: true
        )

        static func fixed(microphone: AVAuthorizationStatus = .notDetermined,
                          accessibility: Bool = false,
                          globeKeyFree: Bool = true) -> Probe {
            Probe(
                microphone: { microphone },
                accessibility: { accessibility },
                globeKeyFree: { globeKeyFree },
                requestMicrophone: { microphone == .authorized },
                promptAccessibility: { accessibility },
                openSettings: { _ in },
                openKeyboardSettings: {},
                pollAccessibility: false
            )
        }
    }

    private(set) var microphone: AVAuthorizationStatus
    private(set) var accessibility: Bool
    /// "Press 🌐 key to" is set to Do Nothing, so fn reaches SaidDone alone.
    private(set) var globeKeyFree: Bool

    @ObservationIgnored private let probe: Probe
    @ObservationIgnored private let poller = PollingTask()
    @ObservationIgnored private var activeObserver: NotificationObserverToken?
    @ObservationIgnored private var promptedAccessibility = false

    init(probe: Probe = .live) {
        self.probe = probe
        microphone = probe.microphone()
        accessibility = probe.accessibility()
        globeKeyFree = probe.globeKeyFree()
        if probe.pollAccessibility {
            activeObserver = NotificationObserverToken(name: NSApplication.didBecomeActiveNotification) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
        startPollingIfNeeded()
    }

    func refresh() {
        microphone = probe.microphone()
        accessibility = probe.accessibility()
        globeKeyFree = probe.globeKeyFree()
        if accessibility {
            promptedAccessibility = false
            poller.cancel()
        } else {
            startPollingIfNeeded()
        }
    }

    func requestMicrophone() async {
        if microphone == .notDetermined { _ = await probe.requestMicrophone() }
        refresh()
        if microphone != .authorized { probe.openSettings("Privacy_Microphone") }
    }

    /// Shows the system trust prompt the first time without opening System Settings on top of it; subsequent clicks
    /// open Privacy → Accessibility directly because macOS only shows the system prompt once per install.
    func requestAccessibility() {
        if !promptedAccessibility {
            promptedAccessibility = true
            let trusted = probe.promptAccessibility()
            accessibility = trusted
            if trusted {
                poller.cancel()
                return
            }
        } else {
            probe.openSettings("Privacy_Accessibility")
        }
        startPollingIfNeeded()
    }

    func openKeyboardSettings() {
        probe.openKeyboardSettings()
    }

    private func startPollingIfNeeded() {
        guard probe.pollAccessibility, !accessibility, !poller.isActive else { return }
        poller.start(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.accessibility = self.probe.accessibility()
                self.globeKeyFree = self.probe.globeKeyFree()
                if self.accessibility {
                    self.promptedAccessibility = false
                    self.poller.clear()
                    return
                }
            }
        })
    }

    /// Unset means the system default, which is never Do Nothing.
    nonisolated private static func readGlobeKeyFree() -> Bool {
        let value = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString)
        return (value as? Int) == 0
    }
}

/// Holds the Accessibility polling task and cancels it cleanly on `deinit` (safe under Swift 6 `nonisolated deinit`).
private final class PollingTask: @unchecked Sendable {
    private let task = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    var isActive: Bool { task.withLock { $0 != nil } }

    func start(_ newTask: Task<Void, Never>) {
        let previous = task.withLock { current -> Task<Void, Never>? in
            defer { current = newTask }
            return current
        }
        previous?.cancel()
    }

    func clear() {
        task.withLock { $0 = nil }
    }

    func cancel() {
        let current = task.withLock { slot -> Task<Void, Never>? in
            defer { slot = nil }
            return slot
        }
        current?.cancel()
    }

    deinit {
        cancel()
    }
}

/// Readiness inputs, read live from the stores, so SwiftUI tracks them without any copy.
@MainActor
struct SetupStatus {
    let settings: SettingsStore
    let vault: Vault
    let library: ModelLibrary
    let permissions: PermissionsModel

    var facts: SetupFacts {
        SetupFacts(microphoneAllowed: permissions.microphone == .authorized,
                   accessibilityAllowed: permissions.accessibility,
                   globeKeyFree: permissions.globeKeyFree,
                   installed: library.installed,
                   credentials: vault.state == .loading ? Self.everyVendor : vault.present,
                   onDeviceAI: Engines.canRunOnDeviceAI)
    }

    var issues: [Issue] { Readiness.issues(settings.prefs, facts) }
    var recordingBlocker: Issue? { Readiness.recordingBlocker(settings.prefs, facts) }

    /// Until the Keychain has been read, a missing key is not reported: it is probably there.
    private static let everyVendor = Set((CloudPreset.chat + CloudPreset.speech).map(\.id) + [VendorID.volcengine])
}
