import AppKit
import Combine
import KeyboardWtfCore
import SwiftUI

/// Non-activating browser automation progress HUD.
@MainActor
final class BrowserAutomationProgressPanelController {
    private let panel: NSPanel
    private let viewModel = BrowserAutomationProgressModel()
    private weak var coordinator: BrowserAutomationCoordinator?

    init(coordinator: BrowserAutomationCoordinator) {
        self.coordinator = coordinator
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 118),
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
        panel.contentView = NSHostingView(rootView: BrowserAutomationProgressView(
            model: viewModel,
            pause: { [weak self] in _ = self?.coordinator?.pause() },
            resume: { [weak self] in _ = self?.coordinator?.resume() },
            cancel: { [weak self] in
                Task { _ = await self?.coordinator?.cancel("Cancelled from browser progress UI") }
            }
        ))
        let previous = coordinator.onSnapshot
        coordinator.onSnapshot = { [weak self] snapshot in
            previous?(snapshot)
            Task { @MainActor in
                self?.update(snapshot)
            }
        }
    }

    func update(_ snapshot: BrowserAutomationSnapshot) {
        viewModel.task = snapshot
        let terminal: Set<BrowserTaskState> = [.completed, .completedWithNote, .partial, .blocked, .cancelled, .failed]
        if snapshot.taskId.isEmpty || terminal.contains(snapshot.state) {
            if terminal.contains(snapshot.state) {
                panel.orderFrontRegardless()
                positionLeft()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
                    guard let self, terminal.contains(self.viewModel.task.state) else { return }
                    self.panel.orderOut(nil)
                }
            } else {
                panel.orderOut(nil)
            }
            return
        }
        positionLeft()
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func positionLeft() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: frame.minX + 18, y: frame.midY - panel.frame.height / 2))
    }
}

@MainActor
final class BrowserAutomationProgressModel: ObservableObject {
    @Published var task = BrowserAutomationSnapshot()
}

private struct BrowserAutomationProgressView: View {
    @ObservedObject var model: BrowserAutomationProgressModel
    let pause: () -> Void
    let resume: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Browser task")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
            Text(model.task.request.isEmpty ? "Working…" : model.task.request)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .lineLimit(2)
            Text(statusLine)
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            HStack(spacing: 8) {
                if model.task.canPause { Button("Pause", action: pause) }
                if model.task.canResume { Button("Resume", action: resume) }
                if model.task.canCancel { Button("Cancel", role: .destructive, action: cancel) }
                Spacer()
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1))
    }

    private var statusLine: String {
        if !model.task.resultSummary.isEmpty { return model.task.resultSummary }
        if !model.task.currentAction.isEmpty { return model.task.currentAction }
        return model.task.state.rawValue
    }
}
