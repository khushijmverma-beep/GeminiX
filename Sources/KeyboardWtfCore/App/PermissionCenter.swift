import AppKit
import ApplicationServices
import Combine
import AVFoundation
import CoreGraphics
import Foundation

public struct PermissionRecord: Identifiable, Equatable, Sendable {
    public let kind: PermissionKind
    public let status: PermissionStatus
    public let detail: String
    public let checkedAt: Date
    public var id: String { kind.rawValue }
}

@MainActor
public final class PermissionCenter: ObservableObject {
    @Published public private(set) var records = [PermissionRecord]()
    @Published public private(set) var runningAppPath: String = ""
    @Published public private(set) var accessibilityHint: String = ""

    public init() { refresh() }

    public func refresh() {
        runningAppPath = Bundle.main.bundlePath
        let microphone: PermissionStatus
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: microphone = .authorized
        case .denied: microphone = .denied
        case .restricted: microphone = .restricted
        case .notDetermined: microphone = .notDetermined
        @unknown default: microphone = .unknown
        }

        let accessibilityTrusted = AXIsProcessTrusted()
        let accessibility: PermissionStatus = accessibilityTrusted ? .authorized : .denied
        accessibilityHint = accessibilityTrusted
            ? "This running copy is trusted for Accessibility."
            : """
            macOS still does not trust this exact \(Self.appDisplayName) binary. \
            After each rebuild the ad-hoc signature changes, so an old “allowed” toggle in System Settings \
            may not apply. Click Request Access, then enable ONLY the copy at:
            \(runningAppPath)
            Remove any other keyboard.wtf / Orisis rows first.
            """

        let camera: PermissionStatus
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: camera = .authorized
        case .denied: camera = .denied
        case .restricted: camera = .restricted
        case .notDetermined: camera = .notDetermined
        @unknown default: camera = .unknown
        }

        let now = Date()
        let screenRecording: PermissionStatus = CGPreflightScreenCaptureAccess() ? .authorized : .denied
        records = [
            PermissionRecord(kind: .microphone, status: microphone, detail: "Voice input for all three modes.", checkedAt: now),
            PermissionRecord(
                kind: .accessibility,
                status: accessibility,
                detail: accessibilityTrusted
                    ? "Selected-text capture, insertion, window control, and requested screen clicks."
                    : "Not trusted for this rebuild yet. Opening apps still works; clicking/typing needs Access.",
                checkedAt: now
            ),
            PermissionRecord(
                kind: .screenRecording,
                status: screenRecording,
                detail: screenRecording == .authorized
                    ? "Explicit screenshots, screen guidance, and requested screen clicks only."
                    : "Not trusted for this rebuild yet. Click Request Access after opening Screen Recording settings.",
                checkedAt: now
            ),
            PermissionRecord(kind: .camera, status: camera, detail: "A single photo only when requested.", checkedAt: now),
            PermissionRecord(kind: .automation, status: .unknown, detail: "Limited approved automation actions.", checkedAt: now),
            PermissionRecord(kind: .filesAndFolders, status: .unknown, detail: "User-approved file search roots.", checkedAt: now),
            PermissionRecord(kind: .notifications, status: .unknown, detail: "Optional status notifications.", checkedAt: now)
        ]
    }

    /// Shows the system Accessibility prompt so the CURRENT ad-hoc binary is added.
    @discardableResult
    public func requestAccessibilityAccess() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        refresh()
        if !trusted {
            openAccessibilitySettings()
        }
        return trusted
    }

    /// Prompts for Screen Recording for the CURRENT binary.
    @discardableResult
    public func requestScreenRecordingAccess() -> Bool {
        let allowed = CGRequestScreenCaptureAccess()
        refresh()
        if !allowed {
            openScreenRecordingSettings()
        }
        return allowed
    }

    public func requestMicrophoneAccess() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// Prompts once per installed binary for Accessibility / Screen Recording when missing.
    public func promptForMissingLaunchPermissions() {
        let defaults = UserDefaults.standard
        let identity = runningBinaryIdentity()

        if !AXIsProcessTrusted() {
            let axKey = "keyboard.wtf.accessibility-prompted-for"
            if defaults.string(forKey: axKey) != identity {
                defaults.set(identity, forKey: axKey)
                _ = requestAccessibilityAccess()
            }
        }

        if !CGPreflightScreenCaptureAccess() {
            let screenKey = "keyboard.wtf.screen-prompted-for"
            if defaults.string(forKey: screenKey) != identity {
                defaults.set(identity, forKey: screenKey)
                _ = requestScreenRecordingAccess()
            }
        }

        refresh()
    }

    public func openAccessibilitySettings() {
        openPrivacyPane(legacy: "Privacy_Accessibility", modern: "Privacy_Accessibility")
    }

    public func openScreenRecordingSettings() {
        openPrivacyPane(legacy: "Privacy_ScreenCapture", modern: "Privacy_ScreenCapture")
    }

    private func runningBinaryIdentity() -> String {
        let path = Bundle.main.executablePath ?? Bundle.main.bundlePath
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.stringValue ?? "?"
        let modified = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970.description ?? "?"
        return "\(path)|\(size)|\(modified)"
    }

    private func openPrivacyPane(legacy: String, modern: String) {
        let urls = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(modern)",
            "x-apple.systempreferences:com.apple.preference.security?\(legacy)"
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    private static var appDisplayName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "keyboard.wtf"
    }
}
