import AppKit
import Combine
import KeyboardWtfCore
import SwiftUI

@MainActor final class OverlayPanelController: NSObject {
    private let panel: OverlayPanel
    private let store: ObservableAssistantStateStore
    private var observation: AnyCancellable?
    private var screenObservation: NSObjectProtocol?
    private var spaceObservation: NSObjectProtocol?

    init(store: ObservableAssistantStateStore, coordinator: AssistantCoordinator) {
        self.store = store
        panel = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 124), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .utilityWindow
        panel.contentView = NSHostingView(rootView: AssistantOverlayView(
            store: store,
            confirm: { Task { await coordinator.confirmPendingAction() } },
            setListeningPaused: { paused in await coordinator.setListeningPaused(paused) },
            stopSpeakingAndListen: { await coordinator.stopSpeakingAndListen() },
            setOutputMuted: { muted in await coordinator.setOutputMuted(muted) }
        ))
        observation = store.$snapshot.receive(on: RunLoop.main).sink { [weak self] snapshot in self?.update(snapshot) }
        screenObservation = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.repositionIfVisible() }
        }
        spaceObservation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.repositionIfVisible() }
        }
    }

    deinit {
        if let screenObservation { NotificationCenter.default.removeObserver(screenObservation) }
        if let spaceObservation { NSWorkspace.shared.notificationCenter.removeObserver(spaceObservation) }
    }

    private func update(_ snapshot: AssistantSnapshot) {
        if snapshot.phase == .idle { panel.orderOut(nil); return }
        let jarvisCanPause = snapshot.mode == .jarvis && !snapshot.phase.isTerminal && snapshot.phase != .idle
        panel.ignoresMouseEvents = snapshot.phase != .confirmationRequired && !jarvisCanPause
        position()
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func repositionIfVisible() {
        guard panel.isVisible else { return }
        position()
        panel.orderFrontRegardless()
    }

    private func position() {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let frame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - panel.frame.height - 20))
    }
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct AssistantOverlayView: View {
    @ObservedObject var store: ObservableAssistantStateStore
    let confirm: () -> Void
    let setListeningPaused: (Bool) async -> Bool
    let stopSpeakingAndListen: () async -> Bool
    let setOutputMuted: (Bool) async -> Bool
    @State private var listeningPaused = false
    @State private var pauseRequestInFlight = false
    @State private var stopRequestInFlight = false
    @State private var outputMuted = false
    @State private var muteRequestInFlight = false

    var body: some View {
        let snapshot = store.snapshot
        HStack(spacing: 16) {
            StatusOrb(level: snapshot.microphoneLevel, active: snapshot.phase == .listening)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(snapshot.title).font(.system(size: 19, weight: .semibold)).foregroundStyle(.primary)
                    if snapshot.phase == .confirmationRequired { Button("Confirm", action: confirm).buttonStyle(.borderedProminent).controlSize(.small) }
                }
                Text(statusLine(for: snapshot))
                    .font(.system(size: 14, weight: .regular)).foregroundStyle(.secondary).lineLimit(2)
                if let hint = snapshot.cancelHint { Text(hint).font(.caption).foregroundStyle(.tertiary) }
            }
            Spacer(minLength: 0)
            if snapshot.mode == .jarvis && !snapshot.phase.isTerminal && snapshot.phase != .idle {
                HStack(spacing: 6) {
                    Button {
                        guard snapshot.phase == .speaking, !stopRequestInFlight else { return }
                        stopRequestInFlight = true
                        Task { @MainActor in
                            _ = await stopSpeakingAndListen()
                            stopRequestInFlight = false
                        }
                    } label: {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(snapshot.phase != .speaking || stopRequestInFlight)
                    .opacity(snapshot.phase == .speaking ? 1 : 0.45)
                    .help("Stop speaking and keep listening")
                    .accessibilityLabel("Stop speaking and keep listening")

                    Button {
                        guard !muteRequestInFlight else { return }
                        let requested = !outputMuted
                        muteRequestInFlight = true
                        Task { @MainActor in
                            if await setOutputMuted(requested) { outputMuted = requested }
                            muteRequestInFlight = false
                        }
                    } label: {
                        Image(systemName: outputMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(muteRequestInFlight)
                    .help(outputMuted ? "Unmute voice output" : "Mute voice output")
                    .accessibilityLabel(outputMuted ? "Unmute voice output" : "Mute voice output")

                    Button {
                        let requestedPause = !listeningPaused
                        guard !pauseRequestInFlight else { return }
                        pauseRequestInFlight = true
                        Task { @MainActor in
                            if await setListeningPaused(requestedPause) { listeningPaused = requestedPause }
                            pauseRequestInFlight = false
                        }
                    } label: {
                        Image(systemName: listeningPaused ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(pauseRequestInFlight)
                    .help(listeningPaused ? "Resume listening" : "Pause listening")
                    .accessibilityLabel(listeningPaused ? "Resume listening" : "Pause listening")
                }
            }
            if !snapshot.phase.isTerminal && snapshot.phase != .idle { ElapsedTime(since: snapshot.startedAt).foregroundStyle(.tertiary).font(.caption.monospacedDigit()) }
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .frame(width: 560, alignment: .leading)
        .background(VisualEffect(material: .hudWindow, blendingMode: .behindWindow).clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous)))
        .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(snapshot.title). \(snapshot.detail)")
        .onChange(of: snapshot.phase) { _, phase in
            if phase == .connecting || phase == .idle || phase.isTerminal { listeningPaused = false; outputMuted = false }
        }
    }

    /// Prefer the action status ("Opening up Spotify") while Orisis is acting.
    private func statusLine(for snapshot: AssistantSnapshot) -> String {
        switch snapshot.phase {
        case .thinking, .executing, .connecting:
            let detail = snapshot.detail
            // Never surface a stale “Thinking…” label even if an old phrase lingers.
            if detail.localizedCaseInsensitiveContains("thinking") {
                return snapshot.partialTranscript.isEmpty ? "Working on it…" : snapshot.partialTranscript
            }
            return detail
        default:
            return snapshot.partialTranscript.isEmpty ? snapshot.detail : snapshot.partialTranscript
        }
    }
}

private struct StatusOrb: View {
    let level: Float; let active: Bool
    var body: some View {
        ZStack {
            // Keep the orb neutral across every phase: translucent glass, a white
            // edge, and a soft white bloom make it readable without color noise.
            Circle()
                .fill(Color.white.opacity(active ? 0.20 : 0.12))
                .frame(width: 50, height: 50)
                .blur(radius: active ? 10 : 7)
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().fill(Color.white.opacity(active ? 0.12 : 0.07)))
                .frame(width: 44, height: 44)
                .overlay(Circle().strokeBorder(Color.white.opacity(active ? 0.70 : 0.48), lineWidth: 1.1))
                .shadow(color: Color.white.opacity(active ? 0.46 : 0.26), radius: active ? 10 : 6)
            if active {
                Circle()
                    .fill(Color.white.opacity(0.98))
                    .frame(width: 8, height: 8)
                    .scaleEffect(0.9 + CGFloat(min(level, 1)) * 0.35)
                    .shadow(color: Color.white.opacity(0.85), radius: 4)
            }
        }
        .frame(width: 54, height: 54)
        .animation(.easeOut(duration: 0.12), value: level)
    }
}

private struct ElapsedTime: View {
    let since: Date
    var body: some View { TimelineView(.periodic(from: .now, by: 1)) { context in Text("\(Int(context.date.timeIntervalSince(since)))s") } }
}

private struct VisualEffect: NSViewRepresentable {
    let material: NSVisualEffectView.Material; let blendingMode: NSVisualEffectView.BlendingMode
    func makeNSView(context: Context) -> NSVisualEffectView { let view = NSVisualEffectView(); view.material = material; view.blendingMode = blendingMode; view.state = .active; return view }
    func updateNSView(_ view: NSVisualEffectView, context: Context) { view.material = material }
}
