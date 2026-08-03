import AppKit
import Combine
import KeyboardWtfCore
import SwiftUI

@MainActor
final class TimerProgressPanelController {
    private let panel: NSPanel
    private let model = TimerProgressModel()
    private let timers: JarvisTimerService

    init(timers: JarvisTimerService) {
        self.timers = timers
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 104),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .utilityWindow
        panel.contentView = NSHostingView(rootView: TimerProgressView(
            model: model,
            pause: { [weak self] in
                guard let name = self?.model.snapshot?.name else { return }
                _ = self?.timers.pause(name: name)
            },
            resume: { [weak self] in
                guard let name = self?.model.snapshot?.name else { return }
                _ = self?.timers.resume(name: name)
            },
            cancel: { [weak self] in
                guard let name = self?.model.snapshot?.name else { return }
                _ = self?.timers.cancel(name: name)
            }
        ))
        timers.onTick = { [weak self] snapshot in
            Task { @MainActor in self?.update(snapshot) }
        }
        timers.onFinished = { [weak self] snapshot in
            Task { @MainActor in
                self?.model.snapshot = snapshot
                self?.model.finishedBanner = "\(snapshot.name) finished"
                self?.show()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    self?.model.finishedBanner = nil
                    if self?.timers.all().isEmpty == true {
                        self?.panel.orderOut(nil)
                    }
                }
            }
        }
        if let first = timers.all().first {
            update(first)
        }
    }

    private func update(_ snapshot: JarvisTimerService.Snapshot) {
        model.snapshot = snapshot
        if snapshot.state == .running || snapshot.state == .paused {
            show()
        } else if timers.all().isEmpty {
            panel.orderOut(nil)
        }
    }

    private func show() {
        positionLeft()
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func positionLeft() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: frame.minX + 18, y: frame.minY + 24))
    }
}

@MainActor
final class TimerProgressModel: ObservableObject {
    @Published var snapshot: JarvisTimerService.Snapshot?
    @Published var finishedBanner: String?
}

private struct TimerProgressView: View {
    @ObservedObject var model: TimerProgressModel
    let pause: () -> Void
    let resume: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.finishedBanner ?? model.snapshot?.label ?? "Timer")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
            if let snapshot = model.snapshot, model.finishedBanner == nil {
                Text(timeText(snapshot.remaining) + " · " + snapshot.state.rawValue)
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if snapshot.state == .running { Button("Pause", action: pause) }
                    if snapshot.state == .paused { Button("Resume", action: resume) }
                    Button("Cancel", role: .destructive, action: cancel)
                    Spacer()
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 280, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1))
    }

    private func timeText(_ remaining: TimeInterval) -> String {
        let total = max(0, Int(remaining.rounded()))
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
