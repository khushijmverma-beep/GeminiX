import Foundation

/// Plan → act → observe → verify browser automation for ORISIS (existing Chrome session).
public final class BrowserAutomationCoordinator: @unchecked Sendable {
    private static let maxSteps = 24
    private static let maxRuntime: TimeInterval = 5 * 60
    private static let maxSemantic = 2
    private static let maxGrounded = 3
    private static let maxRejected = 3
    private static let maxRecovery = 3

    private final class Runtime {
        let taskId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let request: String
        let startedAt = Date()
        let currentPageIntent: Bool
        let pauseGate = AsyncPauseGate()
        var history: [String] = []
        var receipts: [BrowserActionReceipt] = []
        var actionAttempts: [String: Int] = [:]
        var semanticAttempts: [String: Int] = [:]
        var noProgress: Set<String> = []
        var controlledTabs: Set<Int> = []
        var initialTabId = 0
        var destinationTabOpened = false
        var state: BrowserTaskState = .queued
        var currentAction = "Queued"
        var page: BrowserPageSnapshot?
        var outcome: BrowserAutomationOutcome?
        var resultSummary = ""
        var preparedDraft = ""
        var lastError = ""
        var visionRecovery = false
        var recoveryAttempts = 0
        var consecutiveRejected = 0
        var userPaused = false
        var cancellationReason = ""
        var lastAnnounced: BrowserTaskState?
        var execution: Task<Void, Never>?
        var cancelled = false
        init(request: String, currentPageIntent: Bool) {
            self.request = request
            self.currentPageIntent = currentPageIntent
        }
    }

    private let bridge: BrowserHelperBridge
    private let planner: BrowserAutomationPlanner
    private let verifier = BrowserAutomationVerifier()
    public let classifier = BrowserAutomationTaskClassifier()
    private let safety = BrowserAutomationSafetyPolicy()
    private let sync = NSLock()
    private var active: Runtime?
    private var lastSnapshot = BrowserAutomationSnapshot()

    public var onSnapshot: ((BrowserAutomationSnapshot) -> Void)?
    public var onTerminalSpeech: ((String) -> Void)?

    public init(
        bridge: BrowserHelperBridge,
        planner: BrowserAutomationPlanner,
        onSnapshot: ((BrowserAutomationSnapshot) -> Void)? = nil,
        onTerminalSpeech: ((String) -> Void)? = nil
    ) {
        self.bridge = bridge
        self.planner = planner
        self.onSnapshot = onSnapshot
        self.onTerminalSpeech = onTerminalSpeech
    }

    public var helperStatus: BrowserHelperStatus { bridge.currentStatus }

    public func snapshot() -> BrowserAutomationSnapshot {
        sync.lock(); defer { sync.unlock() }
        return active.flatMap(buildSnapshot) ?? lastSnapshot
    }

    public func classify(_ request: String) -> BrowserClassification { classifier.classify(request) }

    public func start(_ request: String) -> BrowserAutomationStartResult {
        let classification = classifier.classify(request)
        // Settings gate is checked by the host via AppSettings before/after tools;
        // coordinator still accepts starts when helper is ready.
        if classification.decision == .simpleTool {
            return BrowserAutomationStartResult(
                message: "This request should use the existing fast URL/search/browser tool, not smart browser automation.",
                routingReason: classification.reason
            )
        }
        if classification.decision == .askUser {
            return BrowserAutomationStartResult(
                needsClarification: true,
                message: "Do you want me to interact with the live webpage, or only open/search it?",
                routingReason: classification.reason
            )
        }
        let status = bridge.currentStatus
        guard status.commandChannelReady else {
            return BrowserAutomationStartResult(
                message: status.lastError.isEmpty
                    ? "Existing Chrome Helper is not connected. Open a normal Chrome page, then reconnect the helper."
                    : status.lastError,
                routingReason: classification.reason
            )
        }

        sync.lock()
        if let existing = active, !Self.isTerminal(existing.state) {
            let result = BrowserAutomationStartResult(
                taskId: existing.taskId,
                message: "Another browser task is already running: \(existing.currentAction)",
                routingReason: classification.reason
            )
            sync.unlock()
            return result
        }
        let runtime = Runtime(
            request: request.trimmingCharacters(in: .whitespacesAndNewlines),
            currentPageIntent: classification.refersToCurrentPage
        )
        active = runtime
        publish(runtime)
        runtime.execution = Task { [weak self] in await self?.execute(runtime) }
        sync.unlock()

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.maxRuntime * 1_000_000_000))
            guard let self else { return }
            self.sync.lock()
            let live = self.active === runtime && !Self.isTerminal(runtime.state)
            self.sync.unlock()
            if live {
                runtime.cancellationReason = ""
                runtime.cancelled = true
                runtime.pauseGate.resume()
                await self.bridge.cancelTask(taskId: runtime.taskId)
            }
        }

        return BrowserAutomationStartResult(
            started: true,
            taskId: runtime.taskId,
            message: "Browser automation started in the existing Chrome session.",
            routingReason: classification.reason
        )
    }

    @discardableResult
    public func pause() -> Bool {
        sync.lock(); defer { sync.unlock() }
        guard let runtime = active, !Self.isTerminal(runtime.state) else { return false }
        runtime.userPaused = true
        runtime.pauseGate.pause()
        setState(runtime, .paused, "Paused by user")
        return true
    }

    @discardableResult
    public func resume() -> Bool {
        sync.lock(); defer { sync.unlock() }
        guard let runtime = active, !Self.isTerminal(runtime.state) else { return false }
        runtime.userPaused = false
        runtime.pauseGate.resume()
        setState(runtime, .readingPage, "Resuming from the live page")
        return true
    }

    @discardableResult
    public func cancel(_ reason: String = "Cancelled by user") async -> Bool {
        sync.lock()
        guard let runtime = active, !Self.isTerminal(runtime.state) else {
            sync.unlock()
            return false
        }
        runtime.userPaused = false
        runtime.cancellationReason = reason
        runtime.cancelled = true
        setState(runtime, .cancelling, reason)
        runtime.pauseGate.resume()
        let execution = runtime.execution
        sync.unlock()

        await bridge.cancelTask(taskId: runtime.taskId)
        if let execution, !(await waitFor(execution, timeout: 4)) {
            sync.lock()
            if !Self.isTerminal(runtime.state) {
                setTerminal(runtime, .cancelled, .cancelled, "Browser automation cancelled.", "")
            }
            sync.unlock()
        }
        return true
    }

    /// Conceptual `BrowserAutomationEngine` cancel.
    public func cancel() async { _ = await cancel("Cancelled by user") }

    public func activateExistingTab(selection: String) async throws -> BrowserActionReceipt {
        let status = bridge.currentStatus
        guard status.connected,
              status.serviceWorkerVersion == BrowserHelperProtocol.version,
              let windowId = status.windowId else {
            throw BrowserBridgeError.notConnected(
                status.lastError.isEmpty ? "Existing Chrome Helper is not connected." : status.lastError
            )
        }
        return try await bridge.activateExistingTab(windowId: windowId, selection: selection)
    }

    public func checkAvailability() async -> Bool {
        if bridge.currentStatus.commandChannelReady { return true }
        try? await Task.sleep(nanoseconds: 300_000_000)
        return bridge.currentStatus.commandChannelReady
    }

    // MARK: - Execute

    private func execute(_ runtime: Runtime) async {
        do {
            _ = safety.evaluateRequest(runtime.request)
            setState(runtime, .readingPage, "Connecting to the existing Chrome tab")
            let started = try await bridge.beginTask(taskId: runtime.taskId, useCurrentTab: true)
            runtime.page = started
            runtime.initialTabId = started.tabId
            addControlledTab(runtime, started)
            runtime.history.append(runtime.currentPageIntent
                ? "Started from the user's active current-page tab."
                : "Started from the active Chrome window.")
            setState(runtime, .planning, "Planning the next browser step")

            for step in 1...Self.maxSteps {
                try checkCancel(runtime)
                try await runtime.pauseGate.wait()
                try checkCancel(runtime)
                guard var page = runtime.page else {
                    throw BrowserBridgeError.decodeFailed("No live page snapshot is available.")
                }

                setState(runtime, .planning, "Planning step \(step)")
                let decision = try await planner.plan(
                    request: runtime.request,
                    page: page,
                    history: Array(runtime.history.suffix(16)),
                    preparedDraft: runtime.preparedDraft
                )
                try await runtime.pauseGate.wait()
                try checkCancel(runtime)
                runtime.history.append(
                    "Planner evaluated: \(short(decision.evaluation, 360)); next goal: \(short(decision.nextGoal, 240))"
                )
                if !decision.completionValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    runtime.preparedDraft = decision.completionValue.trimmingCharacters(in: .whitespacesAndNewlines)
                }

                if decision.needsUserAction || decision.action.type == "needs_user_action" {
                    setState(runtime, .needsUserAction, decision.userAction.isEmpty
                        ? "Waiting for a required manual step" : decision.userAction)
                    announce(runtime, .needsUserAction)
                    runtime.pauseGate.pause()
                    try await runtime.pauseGate.wait()
                    try checkCancel(runtime)
                    page = try await bridge.observe(taskId: runtime.taskId, tabId: page.tabId)
                    runtime.page = page
                    runtime.history.append("User resumed after the manual step; page state was refreshed.")
                    continue
                }

                if decision.done || decision.action.type == "done" {
                    setState(runtime, .verifying, "Verifying the requested outcome")
                    page = try await bridge.observe(taskId: runtime.taskId, tabId: page.tabId)
                    runtime.page = page
                    let terminal = verifier.verifyTerminal(
                        request: runtime.request, decision: decision, page: page, receipts: runtime.receipts
                    )
                    if terminal.verified {
                        complete(runtime, .completed, decision.resultSummary, terminal.evidence)
                        return
                    }
                    runtime.recoveryAttempts += 1
                    runtime.history.append("Completion rejected by verifier: \(terminal.error)")
                    if runtime.recoveryAttempts >= Self.maxRecovery {
                        fail(runtime, .partial, "Useful browser progress remains open, but completion could not be verified: \(terminal.error)")
                        return
                    }
                    continue
                }

                if decision.action.type == "vision" {
                    runtime.visionRecovery = true
                    runtime.recoveryAttempts += 1
                    if runtime.recoveryAttempts > Self.maxRecovery {
                        fail(runtime, .blocked, "The requested visible control could not be grounded after bounded recovery.")
                        return
                    }
                    var capture = BrowserActionRequest(taskId: runtime.taskId, type: "capture_screenshot")
                    capture.tabId = page.tabId
                    runtime.receipts.append(try await bridge.execute(capture))
                    runtime.page = try await bridge.observe(taskId: runtime.taskId, tabId: page.tabId)
                    setState(runtime, .analyzingImage, "Analyzing the visible page")
                    continue
                }

                if decision.action.type == "copy_clipboard" {
                    let prepared = decision.action.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? runtime.preparedDraft
                        : decision.action.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !prepared.isEmpty else {
                        throw BrowserBridgeError.decodeFailed("The planner provided no result to transfer.")
                    }
                    runtime.preparedDraft = prepared
                    if !requiresEditorTransfer(runtime.request) {
                        complete(
                            runtime, .completed,
                            decision.resultSummary.isEmpty
                                ? "The requested result is ready to paste from the prepared draft."
                                : decision.resultSummary,
                            "Prepared draft length \(prepared.count)."
                        )
                        return
                    }
                    setState(runtime, .planning, "Continuing to the destination editor")
                    continue
                }

                var action = decision.action
                let actionSafety = safety.evaluateAction(request: runtime.request, action: action)
                if !actionSafety.mayStart {
                    setState(runtime, .needsUserAction, actionSafety.reason)
                    announce(runtime, .needsUserAction)
                    runtime.pauseGate.pause()
                    try await runtime.pauseGate.wait()
                    try checkCancel(runtime)
                    runtime.page = try await bridge.observe(taskId: runtime.taskId, tabId: page.tabId)
                    continue
                }

                setState(runtime, .executing, decision.nextGoal.isEmpty ? "Executing \(action.type)" : decision.nextGoal)

                if rejectNoProgress(runtime, action, "planner") {
                    if runtime.consecutiveRejected >= Self.maxRejected {
                        fail(runtime, .partial, "The browser remains at the last useful state, but the planner could not produce a genuinely different strategy.")
                        return
                    }
                    continue
                }
                if !bump(&runtime.semanticAttempts, key: "\(sig(action))|\(goalId(decision.nextGoal))", max: Self.maxSemantic) {
                    runtime.consecutiveRejected += 1
                    runtime.history.append("Cross-state strategy rejected: \(describe(action)).")
                    if runtime.consecutiveRejected >= Self.maxRejected {
                        fail(runtime, .partial, "The browser remains at the last useful state, but the planner exhausted distinct strategies for the same immediate goal.")
                        return
                    }
                    setState(runtime, .planning, "Choosing a different strategy after repeated behavior")
                    continue
                }
                let groundedKey = "\(pageId(page))|\(sig(action))|\(goalId(decision.nextGoal))"
                if !bump(&runtime.actionAttempts, key: groundedKey, max: Self.maxGrounded) {
                    fail(runtime, .partial, "The browser remains at the last useful state, but the planner repeated the same grounded action without completing the task.")
                    return
                }

                runtime.consecutiveRejected = 0
                let beforeFP = page.fingerprint
                let beforeURL = page.url
                let receipt = try await executeAction(runtime, &action)
                runtime.receipts.append(receipt)
                let verification = verifier.verifyAction(action: action, receipt: receipt)
                runtime.history.append(verification.verified
                    ? "Action verified: \(verification.evidence)"
                    : "Action not verified: \(verification.error)")

                let pageChanged = receipt.navigation
                    || receipt.afterFingerprint != receipt.beforeFingerprint
                    || receipt.afterUrl != receipt.beforeUrl
                    || (!receipt.afterFingerprint.isEmpty && receipt.afterFingerprint != beforeFP)
                    || (!receipt.afterUrl.isEmpty && receipt.afterUrl != beforeURL)

                if !verification.verified {
                    if verification.partial {
                        runtime.recoveryAttempts = 0
                    } else if canExhaust(receipt), !dateNavProgress(action, pageChanged, receipt) {
                        runtime.noProgress.insert("\(pageId(page))|\(sig(action))")
                        runtime.history.append("No-progress ledger: \(describe(action)) exhausted on unchanged page.")
                    }
                    if !verification.partial {
                        runtime.recoveryAttempts += 1
                        if runtime.recoveryAttempts >= Self.maxRecovery {
                            fail(runtime, .partial, "The browser remains at the last useful state, but an action could not be verified: \(verification.error)")
                            return
                        }
                    }
                } else {
                    runtime.recoveryAttempts = 0
                }

                try checkCancel(runtime)
                setState(runtime, .waitingForPage, "Reading the updated page")
                page = try await bridge.observe(taskId: runtime.taskId, tabId: receipt.tabId ?? page.tabId)
                runtime.page = page
                addControlledTab(runtime, page)
            }

            fail(runtime, .blocked, "The task reached its bounded step limit without verified completion.")
        } catch is CancellationError {
            if runtime.cancellationReason.isEmpty {
                fail(runtime, .failed, "The browser task reached its five-minute safety timeout. Chrome and its tabs were left open.")
            } else {
                setTerminal(runtime, .cancelled, .cancelled, "Browser automation cancelled.", "")
            }
        } catch {
            let message = (error as? BrowserBridgeError)?.errorDescription
                ?? short(error.localizedDescription, 240)
            fail(runtime, .failed, message.isEmpty
                ? "The browser task stopped safely because an unexpected error occurred."
                : message)
        }
        await bridge.endTask(taskId: runtime.taskId)
        runtime.visionRecovery = false
        publish(runtime)
    }

    // MARK: - Actions

    private func executeAction(_ runtime: Runtime, _ action: inout BrowserPlannerAction) async throws -> BrowserActionReceipt {
        try await runtime.pauseGate.wait()
        try checkCancel(runtime)
        guard let page = runtime.page else {
            throw BrowserBridgeError.decodeFailed("No live page snapshot is available.")
        }
        if shouldTrustedPaste(runtime.request, page, action) {
            action.type = "paste"
            runtime.history.append("Routed document-editor text entry through trusted native paste.")
        }
        if action.type == "paste" {
            if action.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !runtime.preparedDraft.isEmpty {
                action.text = runtime.preparedDraft
            }
            return try await executePaste(runtime, action, page)
        }

        var type = action.type
        var tabId = page.tabId
        if type == "activate_tab" {
            guard let parsed = parseTab(action.targetId), runtime.controlledTabs.contains(parsed) else {
                return failReceipt(runtime, page, action, "The requested destination is not one of this task's live owned tabs.", stale: true)
            }
            tabId = parsed
        }
        if !runtime.currentPageIntent, !runtime.destinationTabOpened, action.type == "navigate", !sameHost(page.url, action.url) {
            type = "open_tab"
            runtime.history.append("Opened the first requested website in one same-window task tab.")
        }
        if type == "navigate" || type == "open_tab" {
            guard let url = URL(string: action.url), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                throw BrowserBridgeError.decodeFailed("The planner did not provide a safe absolute URL.")
            }
        }

        var request = BrowserActionRequest(taskId: runtime.taskId, type: type)
        request.windowId = page.windowId
        request.tabId = tabId
        request.graphVersion = page.graphVersion
        request.domEpoch = page.domEpoch
        request.controlId = action.targetId
        request.targetRole = action.targetRole
        request.targetName = action.targetName
        request.text = action.text
        request.url = action.url
        request.key = action.key
        request.option = action.option
        request.replace = action.replace
        request.captureBeforeAction = action.captureBeforeAction
        let receipt = try await bridge.execute(request)
        if type == "open_tab", receipt.ok, let opened = receipt.tabId, opened != runtime.initialTabId {
            runtime.destinationTabOpened = true
        }
        return receipt
    }

    private func executePaste(
        _ runtime: Runtime,
        _ action: BrowserPlannerAction,
        _ page: BrowserPageSnapshot
    ) async throws -> BrowserActionReceipt {
        guard !action.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BrowserBridgeError.decodeFailed("The planner provided no text to paste.")
        }
        var request = BrowserActionRequest(taskId: runtime.taskId, type: "paste")
        request.windowId = page.windowId
        request.tabId = page.tabId
        request.graphVersion = page.graphVersion
        request.domEpoch = page.domEpoch
        request.controlId = action.targetId.isEmpty ? page.activeEditorId : action.targetId
        request.targetRole = action.targetRole.isEmpty ? page.activeEditorRole : action.targetRole
        request.targetName = action.targetName.isEmpty ? page.activeEditorName : action.targetName
        request.text = action.text
        request.replace = action.replace

        var receipt = try await bridge.execute(request)
        let needsTrusted = !receipt.ok || !receipt.valueMatches
            || shouldTrustedPaste(runtime.request, page, action)
        guard needsTrusted else { return receipt }

        runtime.history.append("Falling back to trusted native Cmd+V paste for the editor.")
        do {
            try await BrowserTrustedInput.paste(text: action.text)
            try await Task.sleep(nanoseconds: 350_000_000)
            let after = try await bridge.observe(taskId: runtime.taskId, tabId: page.tabId)
            runtime.page = after
            var verify = BrowserActionRequest(taskId: runtime.taskId, type: "verify_active_text")
            verify.windowId = after.windowId
            verify.tabId = after.tabId
            verify.graphVersion = after.graphVersion
            verify.domEpoch = after.domEpoch
            verify.controlId = after.activeEditorId.isEmpty ? request.controlId : after.activeEditorId
            verify.text = action.text
            receipt = try await bridge.execute(verify)
            receipt.action = "paste"
            receipt.nativeInputUsed = true
            if !receipt.valueMatches {
                let hay = (after.pageText + " " + (after.controls.first { $0.id == verify.controlId }?.value ?? "")).lowercased()
                if hay.contains(action.text.lowercased()) {
                    receipt.ok = true
                    receipt.valueMatches = true
                    receipt.error = ""
                }
            }
        } catch {
            receipt.ok = false
            receipt.error = (error as? LocalizedError)?.errorDescription ?? "Trusted paste failed."
        }
        return receipt
    }

    // MARK: - Loop helpers

    private func rejectNoProgress(_ runtime: Runtime, _ action: BrowserPlannerAction, _ source: String) -> Bool {
        guard let page = runtime.page else { return false }
        let key = "\(pageId(page))|\(sig(action))"
        guard runtime.noProgress.contains(key) else { return false }
        runtime.consecutiveRejected += 1
        runtime.history.append("Strategy rejected (\(source)): \(describe(action)) already made no progress.")
        setState(runtime, .planning, "Reconsidering after an unchanged action")
        return true
    }

    private func canExhaust(_ receipt: BrowserActionReceipt) -> Bool {
        !receipt.cancelled && !receipt.stale && (receipt.ok || !receipt.beforeFingerprint.isEmpty)
    }

    /// Date/calendar navigations that change fingerprint or URL are progress, not loops.
    private func dateNavProgress(_ action: BrowserPlannerAction, _ changed: Bool, _ receipt: BrowserActionReceipt) -> Bool {
        guard changed || receipt.navigation else { return false }
        let blob = [action.type, action.targetName, action.targetRole, action.text, action.option, action.key]
            .joined(separator: " ").lowercased()
        return blob.range(
            of: #"\b(date|calendar|day|month|year|range|depart|return|inbound|outbound)\b"#,
            options: .regularExpression
        ) != nil
    }

    @discardableResult
    private func bump(_ map: inout [String: Int], key: String, max: Int) -> Bool {
        let next = (map[key] ?? 0) + 1
        map[key] = next
        return next <= max
    }

    private func pageId(_ page: BrowserPageSnapshot?) -> String {
        guard let page else { return "" }
        let fp = page.fingerprint.isEmpty ? "\(page.url)|\(page.title)|\(page.domEpoch)" : page.fingerprint
        return "\(page.tabId)|\(fp)"
    }

    private func sig(_ action: BrowserPlannerAction) -> String {
        let textHash = ["type", "paste", "copy_clipboard"].contains(action.type) ? action.text.hashValue : 0
        let target = action.targetName.isEmpty ? action.targetId : action.targetName
        return [action.type, action.targetRole, target, action.option, action.url, action.key, "\(textHash)"]
            .map { $0.lowercased() }.joined(separator: "|")
    }

    private func goalId(_ value: String) -> String {
        let n = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !n.isEmpty else { return "" }
        let date = n.range(of: #"\b(?:date|calendar|day|range|inbound|outbound|depart(?:ure)?)\b"#, options: .regularExpression) != nil
        if date, n.range(of: #"\b(?:return|inbound|end\s+date|second)\b"#, options: .regularExpression) != nil { return "range-end" }
        if date, n.range(of: #"\b(?:depart(?:ure)?|outbound|start\s+date|first)\b"#, options: .regularExpression) != nil { return "range-start" }
        return String(n.prefix(160))
    }

    // MARK: - Terminal / publish

    private func complete(_ runtime: Runtime, _ outcome: BrowserAutomationOutcome, _ summary: String, _ evidence: String) {
        let final = summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "The browser task completed." : summary.trimmingCharacters(in: .whitespacesAndNewlines)
        runtime.history.append("Terminal verification: \(evidence)")
        setTerminal(runtime, outcome == .completedWithNote ? .completedWithNote : .completed, outcome, "Completed", final)
    }

    private func fail(_ runtime: Runtime, _ outcome: BrowserAutomationOutcome, _ message: String) {
        let state: BrowserTaskState
        switch outcome {
        case .partial: state = .partial
        case .blocked: state = .blocked
        case .needsUserAction: state = .needsUserAction
        default: state = .failed
        }
        setTerminal(runtime, state, outcome, message, "")
    }

    private func setTerminal(
        _ runtime: Runtime,
        _ state: BrowserTaskState,
        _ outcome: BrowserAutomationOutcome,
        _ action: String,
        _ result: String
    ) {
        runtime.userPaused = false
        runtime.pauseGate.resume()
        runtime.state = state
        runtime.outcome = outcome
        runtime.currentAction = action
        runtime.resultSummary = result
        runtime.lastError = [.failed, .blocked, .partial].contains(outcome) ? action : ""
        publish(runtime)
        announce(runtime, state)
    }

    private func announce(_ runtime: Runtime, _ state: BrowserTaskState) {
        guard runtime.lastAnnounced != state else { return }
        let spoken: String
        switch state {
        case .completed, .completedWithNote:
            spoken = runtime.resultSummary.isEmpty
                ? "Okay, the browser task is complete. The result should now be visible in Chrome."
                : runtime.resultSummary
        case .needsUserAction:
            spoken = "Browser automation is paused and needs your help. Check the progress window for the required step, then tell me to continue."
        case .partial:
            spoken = "I completed part of the browser task, but stopped before the full result. Check the progress window for what remains."
        case .blocked:
            spoken = "The browser task is blocked. I left Chrome at the useful stopping point. Check the progress window for the reason."
        case .cancelled:
            spoken = "Browser automation cancelled."
        case .failed:
            spoken = "The browser task stopped because it could not complete safely. Check the progress window for the reason."
        default: return
        }
        runtime.lastAnnounced = state
        onTerminalSpeech?(spoken)
    }

    private func setState(_ runtime: Runtime, _ state: BrowserTaskState, _ action: String) {
        if runtime.userPaused, !Self.isTerminal(state), state != .cancelling {
            runtime.state = .paused
            runtime.currentAction = "Paused by user"
            publish(runtime)
            return
        }
        runtime.state = state
        runtime.currentAction = action
        publish(runtime)
    }

    private func addControlledTab(_ runtime: Runtime, _ page: BrowserPageSnapshot) {
        if runtime.controlledTabs.insert(page.tabId).inserted {
            runtime.history.append(
                "Task-owned tab registered: tab:\(page.tabId); title=\(short(page.title, 100)); domain=\(URL(string: page.url)?.host ?? "")."
            )
        }
        publish(runtime)
    }

    private func publish(_ runtime: Runtime) {
        guard let snapshot = buildSnapshot(runtime) else { return }
        sync.lock(); lastSnapshot = snapshot; sync.unlock()
        onSnapshot?(snapshot)
    }

    private func buildSnapshot(_ runtime: Runtime) -> BrowserAutomationSnapshot? {
        var s = BrowserAutomationSnapshot()
        s.taskId = runtime.taskId
        s.request = runtime.request
        s.state = runtime.state
        s.currentAction = runtime.currentAction
        s.currentDomain = URL(string: runtime.page?.url ?? "")?.host ?? ""
        s.currentTabTitle = short(runtime.page?.title ?? "", 160)
        s.windowId = runtime.page?.windowId
        s.tabId = runtime.page?.tabId
        s.controlledTabIds = runtime.controlledTabs.sorted()
        s.startedAt = runtime.startedAt
        s.updatedAt = Date()
        s.canPause = !Self.isTerminal(runtime.state) && !runtime.userPaused && runtime.state != .needsUserAction
        s.canResume = runtime.userPaused || runtime.state == .needsUserAction
        s.canCancel = !Self.isTerminal(runtime.state)
        s.visionRecovery = runtime.visionRecovery
        s.lastError = runtime.lastError
        s.outcome = runtime.outcome
        s.resultSummary = runtime.resultSummary
        return s
    }

    // MARK: - Misc

    private func shouldTrustedPaste(_ request: String, _ page: BrowserPageSnapshot, _ action: BrowserPlannerAction) -> Bool {
        guard action.type == "type" || action.type == "paste" else { return false }
        guard page.activeEditable, requiresEditorTransfer(request) else { return false }
        if action.targetId.isEmpty || action.targetId == page.activeEditorId { return true }
        let identity = [action.targetRole, action.targetName, page.activeEditorName, page.activeEditorRole]
            .joined(separator: " ").lowercased()
        return identity.range(of: #"\b(document|doc|editor|document content|editing area)\b"#, options: .regularExpression) != nil
    }

    private func requiresEditorTransfer(_ request: String) -> Bool {
        request.range(of: #"\b(paste|insert|type|write|place|put)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            && request.range(of: #"\b(google docs|document|docs|doc|editor|textbox|text area)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func sameHost(_ a: String, _ b: String) -> Bool {
        guard let left = URL(string: a)?.host, let right = URL(string: b)?.host else { return false }
        return left.caseInsensitiveCompare(right) == .orderedSame
    }

    private func parseTab(_ targetId: String) -> Int? {
        if let n = Int(targetId) { return n }
        if targetId.lowercased().hasPrefix("tab:") { return Int(targetId.dropFirst(4)) }
        return nil
    }

    private func failReceipt(
        _ runtime: Runtime, _ page: BrowserPageSnapshot, _ action: BrowserPlannerAction,
        _ error: String, stale: Bool
    ) -> BrowserActionReceipt {
        var r = BrowserActionReceipt()
        r.taskId = runtime.taskId
        r.ok = false
        r.stale = stale
        r.action = action.type
        r.targetId = action.targetId
        r.targetRole = action.targetRole
        r.targetName = action.targetName
        r.beforeUrl = page.url
        r.afterUrl = page.url
        r.beforeFingerprint = page.fingerprint
        r.afterFingerprint = page.fingerprint
        r.windowId = page.windowId
        r.tabId = page.tabId
        r.graphVersion = page.graphVersion
        r.domEpoch = page.domEpoch
        r.error = error
        return r
    }

    private func describe(_ action: BrowserPlannerAction) -> String {
        let t = action.targetName.isEmpty ? action.targetRole : action.targetName
        return t.isEmpty ? action.type : "\(action.type) on \(short(t, 80))"
    }

    private func checkCancel(_ runtime: Runtime) throws {
        if runtime.cancelled || Task.isCancelled { throw CancellationError() }
    }

    private func waitFor(_ task: Task<Void, Never>, timeout: TimeInterval) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value; return true }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func short(_ value: String, _ n: Int) -> String {
        value.count <= n ? value : String(value.prefix(n))
    }

    private static func isTerminal(_ state: BrowserTaskState) -> Bool {
        switch state {
        case .completed, .completedWithNote, .partial, .blocked, .cancelled, .failed: return true
        default: return false
        }
    }

    // MARK: - AsyncPauseGate

    private final class AsyncPauseGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var paused = false

        func pause() { lock.lock(); paused = true; lock.unlock() }

        func resume() {
            lock.lock()
            paused = false
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: ())
        }

        func wait() async throws {
            lock.lock()
            if !paused { lock.unlock(); return }
            lock.unlock()
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                if !paused {
                    lock.unlock()
                    cont.resume(returning: ())
                    return
                }
                if let previous = continuation {
                    continuation = cont
                    lock.unlock()
                    previous.resume(throwing: CancellationError())
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }
    }
}

extension BrowserAutomationCoordinator: BrowserAutomationEngine {}
