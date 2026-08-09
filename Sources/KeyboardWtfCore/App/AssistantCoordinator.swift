import Foundation

@MainActor
public final class AssistantCoordinator: AssistantCoordinatorProtocol {
    private let state: ObservableAssistantStateStore
    private let audioCapture: AudioCaptureService
    private let audioPlayback: AudioPlaybackService
    private let recognizer: LocalSpeechRecognizer
    private let responses: OpenAIResponsesClient
    private let realtime: OpenAIRealtimeClient
    private let delivery: TextDeliveryService
    private let selectedText: SelectedTextProvider
    private let tools: ToolRegistry
    private let executor: ActionExecutor
    private let policy: PermissionPolicy
    private let receiptStore: ActionReceiptStore
    private let settings: SettingsStore
    private var activeMode: AssistantMode?
    private var operationID = UUID()
    private var partialTask: Task<Void, Never>?
    private var localCompletionTask: Task<Void, Never>?
    private var realtimeTask: Task<Void, Never>?
    private var pendingTool: ToolCall?
    private var confirmation: PendingConfirmation?
    // Realtime emits a tool call before `response.done`.  The API will reject
    // a tool result sent before that response is complete, so retain calls
    // until the terminal event arrives.  The key also removes the duplicate
    // function-call events emitted by different Realtime event variants.
    private var queuedToolCalls: [String: ToolCall] = [:]
    private var invocationSelection: SelectedTextContext?
    private let pauseDetector = PauseDetector()
    private var localSpeechDetected = false
    // Prevent the Mac's speakers from being immediately fed back through its
    // microphone as a new user turn while Jarvis is talking.
    private var suppressJarvisInputUntil: Date?
    private var estimatedJarvisPlaybackEnd: Date?
    private var pendingWordInterruption = false
    private var inputTurnTranscript = ""
    private var inputSpeechStopped = false
    private var inputResponseRequested = false
    private var inputResponseTask: Task<Void, Never>?
    private var lastOutputTranscript = ""
    private var listeningPaused = false
    private var jarvisRecoveryTask: Task<Void, Never>?
    private var jarvisRecoveryAttempts = 0
    private let browser: BrowserAutomationCoordinator?
    private var recentToolSignatures: [(signature: String, at: Date)] = []
    private var isExecutingTools = false
    private var executeToolsTask: Task<Void, Never>?
    private var releasePlaybackMuteTask: Task<Void, Never>?
    private var lastCompletedSpokenNormalized = ""
    private var lastCompletedSpokenAt: Date?
    /// Latest user utterance used to ground tool calls (blocks ambient hallucinations).
    private var lastGroundingTranscript = ""
    private var lastGroundingAt: Date?

    public init(state: ObservableAssistantStateStore, audioCapture: AudioCaptureService, audioPlayback: AudioPlaybackService, recognizer: LocalSpeechRecognizer, responses: OpenAIResponsesClient, realtime: OpenAIRealtimeClient, delivery: TextDeliveryService, selectedText: SelectedTextProvider, tools: ToolRegistry, executor: ActionExecutor, policy: PermissionPolicy, receiptStore: ActionReceiptStore, settings: SettingsStore, browser: BrowserAutomationCoordinator? = nil) {
        self.state = state; self.audioCapture = audioCapture; self.audioPlayback = audioPlayback; self.recognizer = recognizer; self.responses = responses; self.realtime = realtime; self.delivery = delivery; self.selectedText = selectedText; self.tools = tools; self.executor = executor; self.policy = policy; self.receiptStore = receiptStore; self.settings = settings; self.browser = browser
    }

    public func start(mode: AssistantMode) async {
        if activeMode == mode { await finishActiveMode(); return }
        await cancel(silent: true)
        // Selection is deliberate Jarvis context. Smart Dictation always starts from speech alone.
        invocationSelection = mode == .jarvis ? await selectedText.capture() : nil
        activeMode = mode; operationID = UUID()
        switch mode {
        case .dictation, .smartWriting: await beginLocalCapture(mode)
        case .jarvis: await beginJarvis()
        }
    }

    public func cancel() async { await cancel(silent: false) }
    public func setListeningPaused(_ paused: Bool) async -> Bool {
        guard activeMode == .jarvis else { return false }
        guard paused != listeningPaused else { return true }

        if paused {
            audioCapture.stop()
            listeningPaused = true
            state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Listening paused. Press Resume to listen again.", cancelHint: "⌃⌥X cancels"))
            return true
        }

        do {
            try audioCapture.start()
            listeningPaused = false
            state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Listening again.", cancelHint: "⌃⌥X cancels"))
            return true
        } catch {
            state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Listening is paused. \(error.localizedDescription)", cancelHint: "⌃⌥X cancels"))
            return false
        }
    }
    public func stopSpeakingAndListen() async -> Bool {
        guard activeMode == .jarvis else { return false }
        audioPlayback.stop()
        estimatedJarvisPlaybackEnd = nil
        suppressJarvisInputUntil = nil
        pendingWordInterruption = false
        inputResponseTask?.cancel()
        inputResponseTask = nil
        inputResponseRequested = false
        setPlaybackMuteActive(false)
        await realtime.interrupt()
        guard !listeningPaused else {
            state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Listening paused. Press Resume to listen again.", cancelHint: "⌃⌥X cancels"))
            return true
        }
        state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Listening…", cancelHint: "⌃⌥X cancels"))
        return true
    }
    public func setOutputMuted(_ muted: Bool) async -> Bool {
        audioPlayback.setMuted(muted)
        if muted { audioPlayback.stop() }
        guard activeMode == .jarvis else { return true }
        let detail = muted ? "Voice output muted. Listening continues." : (listeningPaused ? "Listening paused. Press Resume to listen again." : "Listening…")
        state.transition(to: AssistantSnapshot(phase: state.snapshot.phase, mode: .jarvis, title: settings.settings.assistantName, detail: detail, partialTranscript: state.snapshot.partialTranscript, microphoneLevel: state.snapshot.microphoneLevel, startedAt: state.snapshot.startedAt, cancelHint: "⌃⌥X cancels"))
        return true
    }
    public func confirmPendingAction() async {
        guard let pendingTool, let confirmation, confirmation.isValid() else { state.transition(to: AssistantSnapshot(phase: .cancelled, title: "Confirmation expired", detail: "Nothing was executed.")); self.pendingTool = nil; self.confirmation = nil; return }
        self.pendingTool = nil; self.confirmation = nil
        let receipt = await executor.execute(pendingTool, confirmed: true)
        await receiptStore.append(receipt)
        await continueAfterToolOutputs([(pendingTool.id, receiptJSON(receipt))], detail: receipt.summary)
    }

    private func beginLocalCapture(_ mode: AssistantMode) async {
        let id = operationID
        configureAudioCallback(for: mode, operationID: id)
        state.transition(to: AssistantSnapshot(phase: .listening, mode: mode, title: mode.displayName, detail: "Speak naturally. Press the same shortcut to finish.", cancelHint: "⌃⌥X cancels"))
        do {
            try await recognizer.startStreaming()
            guard operationID == id, activeMode == mode else { return }
            try audioCapture.start()
            let stream = recognizer.partialTranscript
            localSpeechDetected = false
            partialTask = Task { [weak self] in
                for await partial in stream {
                    await MainActor.run { self?.state.updatePartialTranscript(partial) }
                }
            }
            localCompletionTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    guard let self, self.activeMode == mode, self.localSpeechDetected else { continue }
                    if await self.pauseDetector.detectedPause() {
                        await self.finishActiveMode()
                        return
                    }
                }
            }
        } catch {
            activeMode = nil; state.transition(to: AssistantSnapshot(phase: .permissionRequired, mode: mode, title: "Local speech model required", detail: error.localizedDescription))
        }
    }

    private func finishActiveMode() async {
        guard let mode = activeMode else { return }
        if mode == .jarvis { await cancel(); return }
        let id = operationID; localCompletionTask?.cancel(); localCompletionTask = nil; audioCapture.stop(); state.transition(to: AssistantSnapshot(phase: .transcribing, mode: mode, title: "Transcribing", detail: "Finishing locally…", partialTranscript: state.snapshot.partialTranscript, cancelHint: "⌃⌥X cancels"))
        do {
            let transcript = try await recognizer.finish(); guard id == operationID else { return }
            let text: String
            if mode == .smartWriting {
                state.transition(to: AssistantSnapshot(phase: .thinking, mode: mode, title: "Polishing", detail: "Preparing ready-to-send writing…", cancelHint: "⌃⌥X cancels"))
                text = try await smartWrite(transcript); guard id == operationID else { return }
            } else { text = transcript }
            state.transition(to: AssistantSnapshot(phase: .executing, mode: mode, title: "Inserting", detail: "Delivering text to the focused app…", cancelHint: "⌃⌥X cancels"))
            let receipt = await delivery.deliver(text, mode: settings.settings.deliveryMode); await receiptStore.append(receipt); guard id == operationID else { return }
            activeMode = nil; state.transition(to: AssistantSnapshot(phase: receipt.success ? .done : .error, mode: mode, title: receipt.success ? "Done" : "Could not insert", detail: receipt.summary))
        } catch is CancellationError { }
        catch { if id == operationID { activeMode = nil; state.transition(to: AssistantSnapshot(phase: .error, title: "Could not finish", detail: error.localizedDescription)) } }
    }

    private func smartWrite(_ transcript: String) async throws -> String {
        let instructions = "Return only the requested rewritten content. Preserve factual meaning, names, URLs, numbers, and code. Remove spoken fillers and false starts, honor self-corrections, fix punctuation, and never add commentary."
        let result = try await responses.create(ResponsesRequest(model: responseModel, instructions: instructions, input: transcript))
        return result.outputText
    }

    private func beginJarvis() async {
        let id = operationID
        resetJarvisState()
        state.transition(to: AssistantSnapshot(phase: .connecting, mode: .jarvis, title: settings.settings.assistantName, detail: "Starting live conversation…", cancelHint: "⌃⌥X cancels"))
        do {
            guard try await connectJarvisTransport(operationID: id) else { return }
            state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Talk naturally.", cancelHint: "⌃⌥X cancels"))
        } catch {
            if isRecoverableJarvisTransportError(error) {
                scheduleJarvisRecovery(error, operationID: id)
            } else {
                await failJarvis(error, operationID: id, title: "Could not connect")
            }
        }
    }

    private func resetJarvisState() {
        listeningPaused = false
        suppressJarvisInputUntil = nil
        estimatedJarvisPlaybackEnd = nil
        pendingWordInterruption = false
        inputTurnTranscript = ""
        inputSpeechStopped = false
        inputResponseRequested = false
        inputResponseTask?.cancel()
        inputResponseTask = nil
        lastOutputTranscript = ""
        lastCompletedSpokenNormalized = ""
        lastCompletedSpokenAt = nil
        lastGroundingTranscript = ""
        lastGroundingAt = nil
        releasePlaybackMuteTask?.cancel()
        releasePlaybackMuteTask = nil
        realtime.setAssistantPlaybackActive(false)
        jarvisRecoveryTask?.cancel()
        jarvisRecoveryTask = nil
        jarvisRecoveryAttempts = 0
    }

    private func jarvisConfiguration() -> RealtimeConfiguration {
        let selectionContext = invocationSelection?.text.isEmpty == false ? " The user explicitly selected this context before invoking you: \(invocationSelection!.text). Use it only when relevant to their request; do not retain it." : ""
        let instructions = "You are \(settings.settings.assistantName), a concise macOS task assistant. CRITICAL RULES: Never invent tasks. Only call tools for what the user explicitly asked in this turn. Ambient speech, TV, music, side conversations, and unclear audio are NOT requests — stay silent and call no tools. Never set a timer, search the web, open a URL, type text, click, or open apps unless the user's words clearly request that exact action. If unsure what they asked, ask one short clarification question instead of acting. Use typed tools, then speak a short confirmation. For a task request, do not narrate steps or give a long explanation. After calling tools for a task, speak aloud exactly ‘Sure, doing that for you now.’ For open_app/open_apps/focus_app you may instead say ‘Sure, opening {AppName} for you now.’ If a tool result includes speakAloudExactly, speak that string verbatim and add nothing else. If a tool result says it was skipped or ambient, stay completely silent. Never stay silent after a successful requested task—the user needs to hear that confirmation. Speak each confirmation only once; never restart or repeat the same spoken line if speaker echo cuts you off. Never say you are only thinking; act, then confirm. For a failure, give one short actionable sentence. Never reopen an app that is already running unless the user explicitly asks to reopen or relaunch it; if Spotify, Chrome, or another named app is already open, leave it alone or use focus_app once. Never call open_app/open_apps repeatedly for the same apps in one session. Never activate Spotify unless the user asked to bring Spotify to the front; use play_media or play_spotify_playlist for playback without relaunching. When the user asks what is on the screen, to scan the screen, look at the screen, find something visible, or describe/read on-screen UI, call inspect_screen once with their question. When the user asks to click, tap, or press any visible button, control, link, or icon, call click_screen once with that exact target; click_screen always captures a fresh screenshot, finds the control, and clicks it—do not tell the user to click it themselves, and do not skip the click because you have not inspected first. Name the control precisely (exact visible label) so the wrong similar button is not clicked. Prefer click_screen for ordinary Mac UI clicks; use browser_automate only for multi-step Chrome page work. For a simple request to open or navigate to a website, call open_url exactly once, use https for a bare domain such as google.com, and do not inspect the screen or wait for page contents unless the user asks you to interact with that page. For a plain web search, call web_search. For multi-step Chrome page work (current-page clicks, forms, carts, oldest/latest video workflows, Google Docs paste, tab switching by first/last/title, verification-heavy browser tasks), call browser_automate with the full user request once and then report the receipt honestly; do not invent success. Prefer open_url/web_search over browser_automate whenever a direct URL is enough. Use browser_activate_tab for first/last/second-last/numbered/title/domain tab selection. Use browser_cancel/browser_pause/browser_resume for an active browser task. Use set_timer/pause_timer/resume_timer/cancel_timer/timer_status for countdown timers only when the user clearly asks for a timer. When the user explicitly asks to take a screenshot, call take_screenshot exactly once and report the saved file path briefly; do not analyze the screenshot unless asked. When the user asks to draft, create, write, compose, or send an email — including phrases like “I need to write an email”, “draft an email”, “compose a Gmail”, or “email someone” — immediately use compose_email. Default is Gmail in Google Chrome (mail.google.com): open Chrome, open Compose / a new draft, fill To then Subject then Body, and leave it open unsent for the user to review. First make sure you have all three fields: recipient address/name, subject, and message body. If any field is missing, ask only for that missing field before calling compose_email. Once all three are available, call compose_email exactly once with app=gmail and keep the arguments strictly separate: to contains only the recipient name/address, subject contains only the subject line, and body contains only the message. Do not put the subject or body into to, and do not call separate typing, open_url, or clicking tools for this Gmail flow unless compose_email fails. Do not open Safari or the system default browser for Gmail unless the user explicitly asks for a different browser or mail app. After a successful compose_email, say: ‘Your draft is ready in Gmail in Chrome. I have not sent it. Check it, and say “send it” if you want to send it, and I’ll ask for confirmation.’ If the user says send it, call send_email; it is always confirmation-gated. Never click Send directly or send without the confirmation step. When asked to type text, use type_text and do not submit the form. Close apps only with close_app; it performs a normal quit and never force-quits. When the user asks to close tabs, use close_all_tabs. Pass browser only when they name Safari, Chrome, Edge, or Brave; if they say close all tabs or do not name a browser, omit browser so all supported running browsers are handled. Never close apps or submit forms as part of closing tabs. For Spotify playback, use play_media for the currently selected Spotify playlist or track; for an exact playlist URI or share link, use play_spotify_playlist once and do not inspect the screen or wait for page contents afterward. Screen Recording is required for inspect_screen/click_screen/take_screenshot, and Accessibility is required to click. Never click delete, purchase, submit, send, publish, confirm, or another consequential control without first asking for a fresh confirmation. If the user refers to text currently selected, call get_selected_text before answering so the current selection is read at that moment. When selected text is present and the user asks to translate, summarize, rewrite, or make it professional, produce the transformation and use copy_text so the result is on the clipboard; never replace their selection unless explicitly asked. Ask when ambiguous. Require a fresh confirmation for restart, shutdown, purchases, deletion, submission, sending, or other irreversible actions.\(selectionContext)"
        return RealtimeConfiguration(model: realtimeModel, assistantName: settings.settings.assistantName, instructions: instructions, tools: tools.schemas())
    }

    private var responseModel: String { settings.settings.provider == .gemini ? settings.settings.geminiResponsesModel : settings.settings.responsesModel }
    private var realtimeModel: String { settings.settings.provider == .gemini ? settings.settings.geminiRealtimeModel : settings.settings.realtimeModel }

    private func connectJarvisTransport(operationID id: UUID) async throws -> Bool {
        try await realtime.connect(configuration: jarvisConfiguration())
        guard self.operationID == id, activeMode == .jarvis else { return false }
        configureAudioCallback(for: .jarvis, operationID: id)
        try audioCapture.start()
        guard self.operationID == id, activeMode == .jarvis else {
            audioCapture.stop()
            return false
        }
        let events = realtime.events
        realtimeTask = Task { [weak self, id] in
            for await event in events { await self?.handle(event, operationID: id) }
        }
        return true
    }

    private let maxJarvisRecoveryAttempts = 6

    private func scheduleJarvisRecovery(_ error: Error, operationID id: UUID) {
        guard self.operationID == id, activeMode == .jarvis, jarvisRecoveryTask == nil else { return }
        jarvisRecoveryAttempts += 1
        let attempt = jarvisRecoveryAttempts
        if attempt > maxJarvisRecoveryAttempts {
            Task { [weak self] in
                await self?.failJarvis(
                    AppError.realtimeTransport("Could not reconnect after \(self?.maxJarvisRecoveryAttempts ?? 6) tries. Press ⌃⌥Q to start again."),
                    operationID: id,
                    title: "Connection lost"
                )
            }
            return
        }
        state.transition(to: AssistantSnapshot(phase: .connecting, mode: .jarvis, title: settings.settings.assistantName, detail: "Reconnecting… (\(attempt)/\(maxJarvisRecoveryAttempts))", cancelHint: "⌃⌥X cancels"))
        jarvisRecoveryTask = Task { [weak self] in
            let delay = UInt64(min(attempt, 5)) * 350_000_000
            try? await Task.sleep(nanoseconds: delay)
            guard let self else { return }
            // Always clear the slot if this attempt was cancelled mid-wait,
            // otherwise the UI can stay on Reconnecting with no further retries.
            guard !Task.isCancelled, self.operationID == id, self.activeMode == .jarvis else {
                self.jarvisRecoveryTask = nil
                return
            }
            await self.reconnectJarvis(operationID: id)
        }
    }

    private func reconnectJarvis(operationID id: UUID) async {
        guard self.operationID == id, activeMode == .jarvis else { jarvisRecoveryTask = nil; return }
        jarvisRecoveryTask = nil
        realtimeTask?.cancel()
        realtimeTask = nil
        audioCapture.onAudioChunk = nil
        audioCapture.stop()
        // Fresh transport must not inherit a mid-utterance mute/echo window.
        suppressJarvisInputUntil = nil
        estimatedJarvisPlaybackEnd = nil
        pendingWordInterruption = false
        releasePlaybackMuteTask?.cancel()
        releasePlaybackMuteTask = nil
        realtime.setAssistantPlaybackActive(false)
        await realtime.disconnect()
        do {
            guard try await connectJarvisTransport(operationID: id) else {
                // Session was replaced while connecting — do not leave Reconnecting stuck.
                if self.operationID == id, activeMode == .jarvis {
                    state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Still listening…", cancelHint: "⌃⌥X cancels"))
                }
                return
            }
            jarvisRecoveryAttempts = 0
            state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Listening again.", cancelHint: "⌃⌥X cancels"))
        } catch {
            if isRecoverableJarvisTransportError(error) {
                // Keep the Jarvis session alive through short network/display
                // transitions. It remains cancellable while the transport retries.
                scheduleJarvisRecovery(error, operationID: id)
            } else {
                await failJarvis(error, operationID: id, title: "Jarvis connection stopped")
            }
        }
    }

    private func configureAudioCallback(for mode: AssistantMode, operationID: UUID) {
        audioCapture.onAudioChunk = { [weak self] data, level in
            Task { @MainActor [weak self] in
                await self?.ingestAudio(data, level: level, mode: mode, operationID: operationID)
            }
        }
    }

    private func ingestAudio(_ data: Data, level: Float, mode: AssistantMode, operationID: UUID) async {
        guard self.operationID == operationID, activeMode == mode else { return }
        state.updateMicrophoneLevel(level)
        if mode == .jarvis {
            await pauseDetector.ingest(level: level)
            if level >= 0.035 { localSpeechDetected = true }
            do {
                // Do not forward speaker bleed to Gemini while Orisis is talking —
                // that causes mid-sentence barge-in and an endless re-say loop.
                if !isSuppressingJarvisInput, state.snapshot.phase != .speaking {
                    try await realtime.appendAudio(data)
                }
            } catch {
                if isRecoverableJarvisTransportError(error) {
                    scheduleJarvisRecovery(error, operationID: operationID)
                } else {
                    await failJarvis(error, operationID: operationID, title: "Microphone stream stopped")
                }
            }
            // Local silence after a transcribed phrase is a backup turn-end when
            // ambient playback keeps Gemini's VAD from finishing the utterance.
            if !isSuppressingJarvisInput,
               state.snapshot.phase != .speaking,
               localSpeechDetected,
               await pauseDetector.detectedPause(),
               hasMeaningfulWords(inputTurnTranscript),
               !inputSpeechStopped {
                do { try await realtime.markUserActivityEnd() } catch {}
                localSpeechDetected = false
            }
        } else {
            await recognizer.append(audio: data)
            await pauseDetector.ingest(level: level)
            if level >= 0.035 { localSpeechDetected = true }
        }
    }

    private func handle(_ event: RealtimeEvent, operationID: UUID) async {
        guard self.operationID == operationID, activeMode == .jarvis else { return }
        switch event {
        case let .outputAudio(data):
            suppressJarvisInput(for: data)
            if isNearRepeatOfLastSpoken(lastOutputTranscript) {
                // Drop a regenerated copy of the line we already finished saying.
                return
            }
            audioPlayback.enqueuePCM16(data)
            state.transition(to: AssistantSnapshot(phase: .speaking, mode: .jarvis, title: settings.settings.assistantName, detail: "Speaking…", cancelHint: "⌃⌥X cancels"))
        case .inputSpeechStarted:
            inputTurnTranscript = ""
            inputSpeechStopped = false
            inputResponseRequested = false
            inputResponseTask?.cancel()
            inputResponseTask = nil
            pendingWordInterruption = state.snapshot.phase == .speaking || isSuppressingJarvisInput
            if !pendingWordInterruption {
                lastGroundingTranscript = ""
                lastGroundingAt = nil
                state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Listening…", cancelHint: "⌃⌥X cancels"))
            }
        case .inputSpeechStopped:
            // Ignore VAD stop from speaker echo while Orisis is still playing.
            guard !pendingWordInterruption else { return }
            guard !isSuppressingJarvisInput else { return }
            inputSpeechStopped = true
            // Transcription is asynchronous and may arrive just after VAD
            // reports speech stopped. Give it a short grace period, then only
            // create a response if meaningful words were transcribed.
            inputResponseTask?.cancel()
            inputResponseTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                await self?.requestResponseForInputTurn()
            }
        case let .inputTranscriptDelta(text):
            inputTurnTranscript += text
            if SpokenIntentGate.isGroundableUtterance(inputTurnTranscript) {
                lastGroundingTranscript = inputTurnTranscript
                lastGroundingAt = Date()
            }
            state.updatePartialTranscript(inputTurnTranscript)
            if pendingWordInterruption && hasMeaningfulWords(inputTurnTranscript) && !isLikelyOutputEcho(inputTurnTranscript) {
                pendingWordInterruption = false
                audioPlayback.stop()
                estimatedJarvisPlaybackEnd = nil
                suppressJarvisInputUntil = nil
                setPlaybackMuteActive(false)
                await realtime.interrupt()
                state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Listening…", cancelHint: "⌃⌥X cancels"))
            } else if pendingWordInterruption || isSuppressingJarvisInput {
                // Echo while speaking — do not treat as a finished user turn.
                return
            }
            if inputTurnTranscript.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "confirm" { await confirmPendingAction() }
            if inputSpeechStopped { await requestResponseForInputTurn() }
        case let .inputTranscriptCompleted(text):
            // The final transcript can correct earlier deltas, so use it as
            // the authoritative turn text before deciding whether to speak.
            // Final events can arrive out of order across turns; deltas are
            // the interruption path, while a completion is only accepted
            // after this turn's VAD stop.
            inputTurnTranscript = text
            if SpokenIntentGate.isGroundableUtterance(text) {
                lastGroundingTranscript = text
                lastGroundingAt = Date()
            }
            state.updatePartialTranscript(text)
            if pendingWordInterruption {
                if hasMeaningfulWords(inputTurnTranscript) && !isLikelyOutputEcho(inputTurnTranscript) {
                    pendingWordInterruption = false
                    audioPlayback.stop()
                    estimatedJarvisPlaybackEnd = nil
                    suppressJarvisInputUntil = nil
                    setPlaybackMuteActive(false)
                    await realtime.interrupt()
                    state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Listening…", cancelHint: "⌃⌥X cancels"))
                }
                return
            }
            guard !isSuppressingJarvisInput else { return }
            guard inputSpeechStopped else { return }
            if inputTurnTranscript.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "confirm" { await confirmPendingAction() }
            if inputSpeechStopped { await requestResponseForInputTurn() }
        case let .outputTranscriptDelta(text):
            lastOutputTranscript += text
            if lastOutputTranscript.count > 600 { lastOutputTranscript = String(lastOutputTranscript.suffix(600)) }
            if isNearRepeatOfLastSpoken(lastOutputTranscript) {
                audioPlayback.stop()
                return
            }
            state.updatePartialTranscript(text)
        case let .toolCall(call):
            queue(call)
            // Gemini waits on toolResponse before speaking; execute as soon as the
            // call arrives. OpenAI Realtime still requires response.done first.
            if settings.settings.provider == .gemini {
                scheduleExecuteQueuedToolsSoon()
            }
        case .responseDone:
            rememberCompletedSpeechIfNeeded()
            executeToolsTask?.cancel()
            await executeQueuedTools()
            if state.snapshot.phase == .speaking || isSuppressingJarvisInput {
                // Keep mute briefly after the model turn ends so trailing speaker
                // bleed cannot spawn a repeat immediately.
                suppressJarvisInputUntil = max(suppressJarvisInputUntil ?? .distantPast, Date().addingTimeInterval(1.6))
                setPlaybackMuteActive(true)
                scheduleReleasePlaybackMute()
            }
        case let .error(error):
            // A stale `response.create` must never tear down an otherwise
            // healthy voice session.  This is recoverable; the next turn can
            // continue normally, and the queued tool result is retried once
            // the current response reaches `response.done`.
            if isActiveResponseError(error) {
                state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Still listening…", cancelHint: "⌃⌥X cancels"))
            } else if isRecoverableJarvisTransportError(error) {
                scheduleJarvisRecovery(error, operationID: operationID)
            } else {
                await failJarvis(error, operationID: operationID, title: "Jarvis connection stopped")
            }
        default: break
        }
    }

    private func queue(_ call: ToolCall) {
        queuedToolCalls[call.id] = call
        let status = TaskProgressPhrase.phrase(for: Array(queuedToolCalls.values))
        state.transition(to: AssistantSnapshot(
            phase: .executing,
            mode: .jarvis,
            title: settings.settings.assistantName,
            detail: status,
            cancelHint: "⌃⌥X cancels"
        ))
    }

    private func scheduleExecuteQueuedToolsSoon() {
        executeToolsTask?.cancel()
        executeToolsTask = Task { [weak self] in
            // Tiny debounce so multi-tool batches in one Gemini message are collected.
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled else { return }
            await self?.executeQueuedTools()
        }
    }

    private func executeQueuedTools() async {
        guard !isExecutingTools else { return }
        guard !queuedToolCalls.isEmpty else { return }
        isExecutingTools = true
        defer { isExecutingTools = false }

        let calls = Array(queuedToolCalls.values)
        queuedToolCalls.removeAll()
        var outputs: [(String, String)] = []
        var batchKeys = Set<String>()
        var executedAny = false

        for call in calls {
            if policy.requiresConfirmation(for: call.name) {
                pendingTool = call
                let operation: SystemOperation = call.name == .restartMac ? .restart : (call.name == .shutDownMac ? .shutDown : .sendEmail)
                let actionLabel = call.name == .restartMac ? "restart" : (call.name == .shutDownMac ? "shutdown" : "send this email")
                confirmation = PendingConfirmation(operation: operation)
                state.transition(to: AssistantSnapshot(phase: .confirmationRequired, mode: .jarvis, title: "Confirm \(actionLabel)", detail: "Say “confirm” to \(actionLabel), or cancel within 20 seconds.", cancelHint: "⌃⌥X cancels"))
                continue
            }
            if let duplicate = duplicateToolReceipt(for: call, batchKeys: batchKeys) {
                await receiptStore.append(duplicate)
                outputs.append((call.id, toolOutputJSON(for: duplicate, call: call)))
                batchKeys.formUnion(ToolDeduping.keys(for: call))
                continue
            }
            let grounding = freshGroundingTranscript()
            if !SpokenIntentGate.allows(call, userTranscript: grounding) {
                let skipped = SpokenIntentGate.rejectedReceipt(for: call)
                await receiptStore.append(skipped)
                outputs.append((call.id, toolOutputJSON(for: skipped, call: call)))
                continue
            }
            let status = TaskProgressPhrase.phrase(for: call)
            state.transition(to: AssistantSnapshot(phase: .executing, mode: .jarvis, title: settings.settings.assistantName, detail: status, cancelHint: "⌃⌥X cancels"))
            let receipt = await executeToolWithTimeout(call)
            rememberToolCall(call)
            batchKeys.formUnion(ToolDeduping.keys(for: call))
            await receiptStore.append(receipt)
            outputs.append((call.id, toolOutputJSON(for: receipt, call: call)))
            executedAny = true
        }
        guard !outputs.isEmpty else { return }
        let detail = executedAny
            ? "Action finished. Listening for your next request…"
            : "Still listening…"
        await continueAfterToolOutputs(outputs, calls: calls, detail: detail)
    }

    private func rememberToolCall(_ call: ToolCall) {
        let now = Date()
        for key in ToolDeduping.keys(for: call) {
            recentToolSignatures.append((key, now))
        }
        recentToolSignatures.removeAll { now.timeIntervalSince($0.at) > ToolDeduping.repeatWindow }
        if recentToolSignatures.count > 40 {
            recentToolSignatures.removeFirst(recentToolSignatures.count - 40)
        }
    }

    private func duplicateToolReceipt(for call: ToolCall, batchKeys: Set<String> = []) -> ActionReceipt? {
        guard ToolDeduping.isRepeatSensitive(call.name) else { return nil }
        let keys = ToolDeduping.keys(for: call)
        guard !keys.isEmpty else { return nil }
        let now = Date()
        recentToolSignatures.removeAll { now.timeIntervalSince($0.at) > ToolDeduping.repeatWindow }
        let recent = Set(recentToolSignatures.map(\.signature))
        // Skip when every semantic key already ran in this batch or recently
        // (open_apps Spotify+Chrome then open_app Spotify → Spotify key matches).
        let isDuplicate = keys.allSatisfy { batchKeys.contains($0) || recent.contains($0) }
            || keys.contains(where: { batchKeys.contains($0) || recent.contains($0) })
        // For multi-app opens, skip if ANY requested app was just handled so we
        // don't steal focus again for a partial overlap.
        guard isDuplicate else { return nil }
        return ActionReceipt(
            toolName: call.name,
            requestedTarget: call.argumentsJSON,
            success: true,
            verified: true,
            summary: "Already handled moments ago. Do not call \(call.name.rawValue) again for this request.",
            failureCategory: .none
        )
    }

    private func continueAfterToolOutputs(_ outputs: [(String, String)], calls: [ToolCall] = [], detail: String) async {
        let submitted = await submitToolOutputsWithTimeout(outputs)
        if submitted {
            // speakAloudExactly is already embedded in each tool result for Gemini.
            // Do not send a competing realtime text nudge — that could start another
            // spoken turn and loop with speaker→mic feedback.
            state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: detail, cancelHint: "⌃⌥X cancels"))
        } else {
            // Keep the microphone and WebSocket alive.  A later Realtime
            // response-done event or the user's next turn can recover without
            // forcing them to reopen Jarvis.
            state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Action finished. Jarvis is still listening.", cancelHint: "⌃⌥X cancels"))
        }
    }

    private func executeToolWithTimeout(_ call: ToolCall) async -> ActionReceipt {
        let executor = self.executor
        return await withTaskGroup(of: ActionReceipt.self) { group in
            group.addTask { await executor.execute(call, confirmed: false) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                return ActionReceipt(toolName: call.name, requestedTarget: "", success: false, verified: false, summary: "That action timed out, but Jarvis is still listening.", failureCategory: .transport)
            }
            let result = await group.next() ?? ActionReceipt(toolName: call.name, requestedTarget: "", success: false, verified: false, summary: "That action could not finish, but Jarvis is still listening.", failureCategory: .transport)
            group.cancelAll()
            return result
        }
    }

    private func submitToolOutputsWithTimeout(_ outputs: [(String, String)]) async -> Bool {
        let realtime = self.realtime
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    // Write every function result before asking Realtime to continue.
                    // Sending response.create between individual outputs causes the
                    // API's “active response in progress” error and used to end Jarvis.
                    for (callID, output) in outputs {
                        try await realtime.sendToolOutput(callID: callID, output: output)
                    }
                    try await realtime.requestResponse()
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func cancel(silent: Bool) async {
        operationID = UUID(); jarvisRecoveryTask?.cancel(); jarvisRecoveryTask = nil; jarvisRecoveryAttempts = 0; listeningPaused = false; suppressJarvisInputUntil = nil; estimatedJarvisPlaybackEnd = nil; pendingWordInterruption = false; inputTurnTranscript = ""; inputSpeechStopped = false; inputResponseRequested = false; inputResponseTask?.cancel(); inputResponseTask = nil; lastOutputTranscript = ""; lastCompletedSpokenNormalized = ""; lastCompletedSpokenAt = nil; lastGroundingTranscript = ""; lastGroundingAt = nil; releasePlaybackMuteTask?.cancel(); releasePlaybackMuteTask = nil; realtime.setAssistantPlaybackActive(false); recentToolSignatures.removeAll(); isExecutingTools = false; executeToolsTask?.cancel(); executeToolsTask = nil; audioCapture.onAudioChunk = nil; audioCapture.stop(); audioPlayback.stop(); audioPlayback.setMuted(false); partialTask?.cancel(); localCompletionTask?.cancel(); realtimeTask?.cancel(); partialTask = nil; localCompletionTask = nil; realtimeTask = nil; localSpeechDetected = false; await recognizer.cancel(); await realtime.disconnect(); activeMode = nil; pendingTool = nil; confirmation = nil; queuedToolCalls.removeAll()
        await browser?.cancel("Cancelled by Orisis")
        if !silent { state.transition(to: AssistantSnapshot(phase: .cancelled, title: "Cancelled", detail: "Nothing else will be typed, spoken, or executed.")) }
    }

    private func failJarvis(_ error: Error, operationID: UUID, title: String) async {
        guard self.operationID == operationID else { return }
        self.operationID = UUID()
        jarvisRecoveryTask?.cancel()
        jarvisRecoveryTask = nil
        jarvisRecoveryAttempts = 0
        listeningPaused = false
        suppressJarvisInputUntil = nil
        estimatedJarvisPlaybackEnd = nil
        pendingWordInterruption = false
        inputTurnTranscript = ""
        inputSpeechStopped = false
        inputResponseRequested = false
        inputResponseTask?.cancel()
        inputResponseTask = nil
        lastOutputTranscript = ""
        lastCompletedSpokenNormalized = ""
        lastCompletedSpokenAt = nil
        lastGroundingTranscript = ""
        lastGroundingAt = nil
        releasePlaybackMuteTask?.cancel()
        releasePlaybackMuteTask = nil
        realtime.setAssistantPlaybackActive(false)
        audioCapture.onAudioChunk = nil
        audioCapture.stop()
        audioPlayback.stop()
        realtimeTask?.cancel()
        realtimeTask = nil
        await realtime.disconnect()
        activeMode = nil
        pendingTool = nil
        confirmation = nil
        queuedToolCalls.removeAll()
        state.transition(to: AssistantSnapshot(phase: .error, mode: .jarvis, title: title, detail: error.localizedDescription))
    }

    private func isActiveResponseError(_ error: Error) -> Bool {
        guard case let AppError.realtimeTransport(message) = error else { return false }
        return message.localizedCaseInsensitiveContains("active response in progress") || message.localizedCaseInsensitiveContains("no active response") || message.localizedCaseInsensitiveContains("cancellation failed")
    }

    private func isRecoverableJarvisTransportError(_ error: Error) -> Bool {
        guard case let AppError.realtimeTransport(message) = error else { return false }
        let text = message.lowercased()
        if text.contains("rate") || text.contains("authentication") || text.contains("unauthorized") || text.contains("forbidden") || text.contains("invalid") { return false }
        return text.contains("socket") || text.contains("not connected") || text.contains("connection") || text.contains("network") || text.contains("timed out") || text.contains("timeout") || text.contains("closed")
    }

    private var isSuppressingJarvisInput: Bool {
        guard let suppressJarvisInputUntil else { return false }
        return Date() < suppressJarvisInputUntil
    }

    private func requestResponseForInputTurn() async {
        // While Orisis is still playing audio, ignore echo from the speakers so
        // we do not start another spoken turn that loops until mute.
        guard !isSuppressingJarvisInput, state.snapshot.phase != .speaking else { return }
        guard inputSpeechStopped, !inputResponseRequested, hasMeaningfulWords(inputTurnTranscript), !isLikelyOutputEcho(inputTurnTranscript) else { return }
        inputResponseRequested = true
        do {
            try await realtime.requestResponse()
            let status = TaskProgressPhrase.phrase(fromUserRequest: inputTurnTranscript)
            state.transition(to: AssistantSnapshot(
                phase: .executing,
                mode: .jarvis,
                title: settings.settings.assistantName,
                detail: status,
                partialTranscript: "",
                microphoneLevel: state.snapshot.microphoneLevel,
                startedAt: state.snapshot.startedAt,
                cancelHint: "⌃⌥X cancels"
            ))
        } catch {
            inputResponseRequested = false
            state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: settings.settings.assistantName, detail: "Still listening…", cancelHint: "⌃⌥X cancels"))
        }
    }

    private func freshGroundingTranscript() -> String {
        if SpokenIntentGate.isGroundableUtterance(inputTurnTranscript) {
            return inputTurnTranscript
        }
        if let at = lastGroundingAt, Date().timeIntervalSince(at) < 12, SpokenIntentGate.isGroundableUtterance(lastGroundingTranscript) {
            return lastGroundingTranscript
        }
        return ""
    }

    private func hasMeaningfulWords(_ text: String) -> Bool {
        let noiseTokens: Set<String> = ["uh", "um", "erm", "er", "hmm", "mm", "ah"]
        return text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { word in
            let token = word.lowercased()
            return token.count >= 2 && !noiseTokens.contains(token)
        }
    }

    private func isLikelyOutputEcho(_ input: String) -> Bool {
        let candidate = normalizeSpokenText(input)
        guard candidate.count >= 4 else { return false }
        // Stock confirmation lines should never be treated as a new user request.
        if candidate.contains("sure doing that for you now")
            || candidate.contains("sure opening")
            || candidate.contains("for you now")
            || candidate.contains("alright done")
            || candidate.contains("scanning and clicking")
            || candidate.contains("opening up") {
            return true
        }
        let output = normalizeSpokenText(lastOutputTranscript)
        guard output.count >= 6 else { return false }
        if output.contains(candidate) || candidate.contains(output) { return true }
        // Token overlap catches partial echo of the spoken line.
        let inputTokens = Set(candidate.split(separator: " ").map(String.init))
        let outputTokens = Set(output.split(separator: " ").map(String.init))
        guard inputTokens.count >= 2 else { return false }
        let overlap = inputTokens.intersection(outputTokens).count
        return Double(overlap) / Double(inputTokens.count) >= 0.7
    }

    private func normalizeSpokenText(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    private func rememberCompletedSpeechIfNeeded() {
        let spoken = normalizeSpokenText(lastOutputTranscript)
        guard spoken.count >= 6 else {
            lastOutputTranscript = ""
            return
        }
        lastCompletedSpokenNormalized = spoken
        lastCompletedSpokenAt = Date()
        lastOutputTranscript = ""
    }

    private func isNearRepeatOfLastSpoken(_ currentOutput: String) -> Bool {
        guard let at = lastCompletedSpokenAt, Date().timeIntervalSince(at) < 5 else { return false }
        let current = normalizeSpokenText(currentOutput)
        guard current.count >= 8, lastCompletedSpokenNormalized.count >= 8 else { return false }
        if current == lastCompletedSpokenNormalized { return true }
        if lastCompletedSpokenNormalized.hasPrefix(current) || current.hasPrefix(lastCompletedSpokenNormalized) { return true }
        if lastCompletedSpokenNormalized.contains(current) || current.contains(lastCompletedSpokenNormalized) { return true }
        return false
    }

    private func suppressJarvisInput(for audio: Data) {
        // PCM16 mono at 24 kHz: 48,000 bytes per second. Realtime can deliver
        // audio faster than it is played, so accumulate the queued duration
        // instead of looking only at the last delta.
        let audioSeconds = Double(audio.count) / 48_000
        let now = Date()
        let playbackStart = max(now, estimatedJarvisPlaybackEnd ?? now)
        let playbackEnd = playbackStart.addingTimeInterval(audioSeconds)
        estimatedJarvisPlaybackEnd = playbackEnd
        // Longer tail so speaker bleed does not immediately spawn another turn.
        suppressJarvisInputUntil = max(now.addingTimeInterval(1.25), playbackEnd.addingTimeInterval(1.4))
        setPlaybackMuteActive(true)
        scheduleReleasePlaybackMute()
    }

    private func setPlaybackMuteActive(_ active: Bool) {
        realtime.setAssistantPlaybackActive(active)
        if !active {
            releasePlaybackMuteTask?.cancel()
            releasePlaybackMuteTask = nil
        }
    }

    private func scheduleReleasePlaybackMute() {
        releasePlaybackMuteTask?.cancel()
        guard let until = suppressJarvisInputUntil else {
            setPlaybackMuteActive(false)
            return
        }
        let delay = max(0, until.timeIntervalSinceNow)
        releasePlaybackMuteTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            guard let self else { return }
            if self.isSuppressingJarvisInput {
                self.scheduleReleasePlaybackMute()
                return
            }
            self.setPlaybackMuteActive(false)
            if self.state.snapshot.phase == .speaking {
                self.state.transition(to: AssistantSnapshot(phase: .listening, mode: .jarvis, title: self.settings.settings.assistantName, detail: "Listening…", cancelHint: "⌃⌥X cancels"))
            }
        }
    }

    private func receiptJSON(_ receipt: ActionReceipt) -> String { String(data: (try? JSONEncoder().encode(receipt)) ?? Data("{}".utf8), encoding: .utf8) ?? "{}" }

    private func toolOutputJSON(for receipt: ActionReceipt, call: ToolCall) -> String {
        let phrase = SpokenTaskConfirmation.phrase(for: [call])
        var payload: [String: Any] = [
            "toolName": receipt.toolName.rawValue,
            "requestedTarget": receipt.requestedTarget,
            "success": receipt.success,
            "verified": receipt.verified,
            "summary": receipt.summary,
            "speakAloudExactly": receipt.success ? phrase : "",
        ]
        if let resolved = receipt.resolvedTarget { payload["resolvedTarget"] = resolved }
        if receipt.failureCategory != .none { payload["failureCategory"] = receipt.failureCategory.rawValue }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8)
        else { return receiptJSON(receipt) }
        return text
    }
}
