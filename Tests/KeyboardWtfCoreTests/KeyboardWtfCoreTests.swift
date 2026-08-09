import XCTest
@testable import KeyboardWtfCore

final class KeyboardWtfCoreTests: XCTestCase {
    func testPhaseMapsToSemanticTone() {
        XCTAssertEqual(AssistantSnapshot(phase: .listening).tone, .red)
        XCTAssertEqual(AssistantSnapshot(phase: .thinking).tone, .purple)
        XCTAssertEqual(AssistantSnapshot(phase: .speaking).tone, .teal)
        XCTAssertTrue(AssistantPhase.done.isTerminal)
    }

    func testConfirmationExpires() {
        let start = Date(timeIntervalSince1970: 1_000)
        let confirmation = PendingConfirmation(operation: .restart, now: start, ttl: 5)
        XCTAssertTrue(confirmation.isValid(at: start.addingTimeInterval(5)))
        XCTAssertFalse(confirmation.isValid(at: start.addingTimeInterval(5.01)))
    }

    func testRedactionRemovesAPIKeys() {
        let logger = RedactingLogger()
        XCTAssertFalse(logger.redact("Authorization: Bearer sk-abcdefghijklmnopqrstuvwxyz").contains("abcdefghijklmnopqrstuvwxyz"))
    }

    func testResponsesParserReadsOutputTextAndUsage() throws {
        let data = Data("{\"id\":\"resp_1\",\"model\":\"gpt-5.4-mini\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Ready.\"}]}],\"usage\":{\"input_tokens\":12,\"output_tokens\":3}}".utf8)
        let result = try OpenAIResponsesService.parse(data)
        XCTAssertEqual(result.outputText, "Ready.")
        XCTAssertEqual(result.inputTokens, 12)
    }

    func testGeminiParserReadsGenerateContentTextAndUsage() throws {
        let data = Data("{\"responseId\":\"gem_1\",\"modelVersion\":\"gemini-3.5-flash\",\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Ready.\"}]}}],\"usageMetadata\":{\"promptTokenCount\":8,\"candidatesTokenCount\":2}}".utf8)
        let result = try GeminiResponsesService.parse(data, model: "gemini-3.5-flash")
        XCTAssertEqual(result.outputText, "Ready.")
        XCTAssertEqual(result.inputTokens, 8)
        XCTAssertEqual(result.model, "gemini-3.5-flash")
    }

    func testGeminiLiveInputResamplingReduces24kPCMTo16k() {
        var input = Data()
        for sample in Int16(0)..<Int16(12) { input.append(contentsOf: withUnsafeBytes(of: sample.littleEndian) { Array($0) }) }
        let output = GeminiLiveWebSocketClient.downsample24kTo16k(input)
        XCTAssertEqual(output.count, 12)
    }

    func testGeminiIsTheDefaultProvider() {
        XCTAssertEqual(AppSettings().provider, .gemini)
        XCTAssertEqual(AppSettings().geminiResponsesModel, ModelCatalog.geminiDefaultResponses)
        XCTAssertEqual(AppSettings().geminiRealtimeModel, ModelCatalog.geminiDefaultRealtime)
    }

    func testSpokenConfirmationForOpeningSpotify() {
        let call = ToolCall(id: "1", name: .openApp, argumentsJSON: #"{"name":"Spotify"}"#)
        XCTAssertEqual(SpokenTaskConfirmation.phrase(for: [call]), "Sure, opening Spotify for you now.")
        let multi = ToolCall(id: "2", name: .openApps, argumentsJSON: #"{"names":"Spotify, Google Chrome"}"#)
        XCTAssertEqual(SpokenTaskConfirmation.phrase(for: [multi]), "Sure, opening Spotify and Google Chrome for you now.")
        XCTAssertEqual(SpokenTaskConfirmation.phrase(for: [ToolCall(id: "3", name: .takeScreenshot, argumentsJSON: "{}")]), "Sure, doing that for you now.")
    }

    func testSpokenIntentGateBlocksAmbientTimerAndSearch() {
        let timer = ToolCall(id: "1", name: .setTimer, argumentsJSON: #"{"seconds":600,"name":"cookies"}"#)
        XCTAssertFalse(SpokenIntentGate.allows(timer, userTranscript: "cookies"))
        XCTAssertFalse(SpokenIntentGate.allows(timer, userTranscript: ""))
        XCTAssertTrue(SpokenIntentGate.allows(timer, userTranscript: "set a 10 minute timer"))

        let search = ToolCall(id: "2", name: .webSearch, argumentsJSON: #"{"query":"meaning of user request in Hindi: Tu único amigo"}"#)
        XCTAssertFalse(SpokenIntentGate.allows(search, userTranscript: "tu unico amigo en guna yala"))
        XCTAssertFalse(SpokenIntentGate.allows(search, userTranscript: "search something"))
        // Hallucinated meta-query is always blocked.
        XCTAssertFalse(SpokenIntentGate.allows(search, userTranscript: "please search google for dogs"))

        let realSearch = ToolCall(id: "3", name: .webSearch, argumentsJSON: #"{"query":"cute puppies"}"#)
        XCTAssertTrue(SpokenIntentGate.allows(realSearch, userTranscript: "search for cute puppies"))

        let open = ToolCall(id: "4", name: .openApp, argumentsJSON: #"{"name":"Spotify"}"#)
        XCTAssertTrue(SpokenIntentGate.allows(open, userTranscript: "open Spotify"))
        XCTAssertFalse(SpokenIntentGate.allows(open, userTranscript: "background noise"))
    }

    func testTaskProgressPhraseSaysOpeningUp() {
        let spotify = ToolCall(id: "1", name: .openApp, argumentsJSON: #"{"name":"Spotify"}"#)
        XCTAssertEqual(TaskProgressPhrase.phrase(for: spotify), "Opening up Spotify")
        let search = ToolCall(id: "2", name: .webSearch, argumentsJSON: #"{"query":"YouTube"}"#)
        XCTAssertEqual(TaskProgressPhrase.phrase(for: search), "Searching for YouTube")
        let multi = [
            ToolCall(id: "3", name: .openApp, argumentsJSON: #"{"name":"Spotify"}"#),
            ToolCall(id: "4", name: .openApp, argumentsJSON: #"{"name":"Google Chrome"}"#)
        ]
        XCTAssertEqual(TaskProgressPhrase.phrase(for: multi), "Opening up Spotify and Google Chrome")
        XCTAssertEqual(TaskProgressPhrase.phrase(fromUserRequest: "Can you open up Spotify"), "Opening up Spotify")
    }

    func testToolDedupingTreatsOpenAppVariantsAsSameIntent() {
        let open = ToolCall(id: "1", name: .openApp, argumentsJSON: #"{"name":"Spotify"}"#)
        let focus = ToolCall(id: "2", name: .focusApp, argumentsJSON: #"{"name":"spotify"}"#)
        let batch = ToolCall(id: "3", name: .openApps, argumentsJSON: #"{"names":"Spotify, Chrome"}"#)
        XCTAssertEqual(ToolDeduping.keys(for: open), ["open:spotify"])
        XCTAssertEqual(ToolDeduping.keys(for: focus), ["open:spotify"])
        XCTAssertEqual(Set(ToolDeduping.keys(for: batch)), Set(["open:spotify", "open:chrome"]))
        let searchA = ToolCall(id: "4", name: .webSearch, argumentsJSON: #"{"query":"YouTube"}"#)
        let searchB = ToolCall(id: "5", name: .webSearch, argumentsJSON: #"{"query":" youtube "}"#)
        XCTAssertEqual(ToolDeduping.keys(for: searchA), ToolDeduping.keys(for: searchB))
    }

    func testSpotifyPlaylistLinkNormalizesToSafeURI() {
        XCTAssertEqual(
            MacSpotifyPlaybackController.playlistURI(from: "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=test"),
            "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M"
        )
        XCTAssertEqual(
            MacSpotifyPlaybackController.playlistURI(from: "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M"),
            "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M"
        )
        XCTAssertNil(MacSpotifyPlaybackController.playlistURI(from: "spotify:playlist:unsafe\" script"))
    }

    func testMediaPlayScriptDoesNotActivateSpotify() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KeyboardWtfCoreTests.swift parent
            .deletingLastPathComponent() // KeyboardWtfCoreTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Sources/KeyboardWtfCore/Automation/MacAutomationServices.swift")
        let source = try String(contentsOf: root, encoding: .utf8)
        guard let mediaRange = source.range(of: "class MacMediaPlaybackController"),
              let nextRange = source.range(of: "class BoundedFileSearchService", range: mediaRange.upperBound..<source.endIndex) else {
            return XCTFail("Could not locate MacMediaPlaybackController in source")
        }
        let mediaSource = String(source[mediaRange.lowerBound..<nextRange.lowerBound])
        XCTAssertTrue(mediaSource.contains("tell application id \"com.spotify.client\""))
        XCTAssertTrue(mediaSource.contains("play"))
        XCTAssertFalse(mediaSource.contains("\n                activate\n") || mediaSource.contains("activate\n"))
        XCTAssertFalse(mediaSource.range(of: #"^\s*activate\s*$"#, options: .regularExpression) != nil)
    }

    func testOpenURLNormalizesBareDomainsWithoutAllowingUnsafeSchemes() {
        XCTAssertEqual(MacActionExecutor.normalizedHTTPURL(from: "google.com")?.absoluteString, "https://google.com")
        XCTAssertEqual(MacActionExecutor.normalizedHTTPURL(from: "  https://www.google.com/path ")?.absoluteString, "https://www.google.com/path")
        XCTAssertNil(MacActionExecutor.normalizedHTTPURL(from: "file:///etc/passwd"))
        XCTAssertNil(MacActionExecutor.normalizedHTTPURL(from: "not a URL"))
    }

    func testToolRegistryIncludesRequestedMacControls() {
        let names = Set(DefaultToolRegistry().schemas().map(\.name))
        XCTAssertTrue(names.contains(.closeApp))
        XCTAssertTrue(names.contains(.typeText))
        XCTAssertTrue(names.contains(.playSpotifyPlaylist))
        XCTAssertTrue(names.contains(.playMedia))
        XCTAssertTrue(names.contains(.clickScreen))
        XCTAssertTrue(names.contains(.composeEmail))
        XCTAssertTrue(names.contains(.sendEmail))
        XCTAssertTrue(names.contains(.closeAllTabs))
        let closeTabs = try! XCTUnwrap(DefaultToolRegistry().schemas().first(where: { $0.name == .closeAllTabs }))
        XCTAssertEqual(closeTabs.parameters.first?.name, "browser")
        XCTAssertEqual(closeTabs.parameters.first?.required, false)
        XCTAssertTrue(closeTabs.description.contains("Microsoft Edge"))
    }

    func testGmailDraftUsesComposeDeepLinkAndSendIsConfirmationGated() {
        XCTAssertEqual(MacActionExecutor.gmailComposeURL.absoluteString, "https://mail.google.com/mail/u/0/#inbox?compose=new")
        XCTAssertEqual(MacActionExecutor.gmailInboxURL.absoluteString, "https://mail.google.com/mail/u/0/#inbox")
        XCTAssertEqual(MacActionExecutor.googleChromeBundleID, "com.google.Chrome")
        XCTAssertTrue(DefaultPermissionPolicy().requiresConfirmation(for: .sendEmail))
        XCTAssertFalse(DefaultPermissionPolicy().requiresConfirmation(for: .composeEmail))
    }

    func testScreenClickRejectsLowConfidenceMatches() {
        XCTAssertEqual(MacScreenClickService.minimumConfidence, 0.62, accuracy: 0.001)
    }

    func testHotkeyNormalizationRepairsMalformedValues() {
        XCTAssertNil(GlobalHotkeyService.canonicalShortcut("j"))
        XCTAssertEqual(GlobalHotkeyService.canonicalShortcut("⌃⌥P"), "⌃⌥P")
        XCTAssertNil(GlobalHotkeyService.canonicalShortcut(""))
        XCTAssertNil(GlobalHotkeyService.canonicalShortcut("X\u{18}\u{18}"))
    }

    func testScreenClickResolverParsesNormalizedCoordinates() throws {
        let target = try OpenAIScreenClickResolver.parse(#"{"found":true,"x":0.42,"y":0.73,"label":"Skip","confidence":0.94}"#)
        XCTAssertTrue(target.found)
        XCTAssertEqual(target.x, 0.42)
        XCTAssertEqual(target.y, 0.73)
        XCTAssertEqual(target.label, "Skip")
        XCTAssertThrowsError(try OpenAIScreenClickResolver.parse(#"{"found":true,"x":2,"y":0.5}"#))
    }

    func testSQLitePersistsMemoryAndWorkflow() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try SQLiteStore(url: url)
        try await store.remember(key: "browser", value: "Safari", sensitivity: .ordinary)
        let memories = try await store.search("browser")
        XCTAssertEqual(memories.first?.value, "Safari")
        let forgotBrowser = try await store.forget(key: "browser")
        XCTAssertTrue(forgotBrowser)
        let afterForget = try await store.search("browser")
        XCTAssertTrue(afterForget.isEmpty)
        try await store.remember(key: "name", value: "Alex", sensitivity: .ordinary)
        try await store.clear()
        let afterClear = try await store.search("name")
        XCTAssertTrue(afterClear.isEmpty)
        try await store.remember(key: "persisted-name", value: "Alex", sensitivity: .ordinary)
        let workflow = Workflow(name: "work setup", triggers: ["start work"], steps: [WorkflowStep(tool: .openApp, argumentsJSON: "{\"name\":\"Safari\"}")])
        try await store.save(workflow)
        let workflows = try await store.all()
        XCTAssertEqual(workflows.first?.name, "work setup")
        let reopened = try SQLiteStore(url: url)
        let persistedMemories = try await reopened.search("persisted-name")
        XCTAssertEqual(persistedMemories.first?.value, "Alex")
        let persistedWorkflows = try await reopened.all()
        XCTAssertEqual(persistedWorkflows.first?.name, "work setup")
        let deletedWorkflow = try await store.delete(name: "work setup")
        XCTAssertTrue(deletedWorkflow)
        let afterWorkflowDelete = try await store.all()
        XCTAssertTrue(afterWorkflowDelete.isEmpty)
    }

    func testLiveResponsesSmokeWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["RUN_LIVE_OPENAI_TESTS"] == "1" else {
            throw XCTSkip("Live API checks are opt-in.")
        }
        let client = OpenAIResponsesService(credentials: KeychainCredentialProvider())
        let result = try await client.create(ResponsesRequest(
            instructions: "Reply with exactly: ok",
            input: "Connection test"
        ))
        XCTAssertEqual(result.outputText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), "ok")
    }

    func testLiveRealtimeToolRoundTripWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["RUN_LIVE_OPENAI_TESTS"] == "1" else {
            throw XCTSkip("Live API checks are opt-in.")
        }

        let client = OpenAIRealtimeWebSocketClient(credentials: KeychainCredentialProvider())
        try await client.connect(configuration: RealtimeConfiguration(
            assistantName: "Jarvis test",
            instructions: "For every user message, call list_running_apps before replying. Do not describe the action yourself.",
            tools: DefaultToolRegistry().schemas()
        ))
        defer { Task { await client.disconnect() } }

        // A late/early interruption must be a no-op when the server has no
        // active response; this used to produce the fatal “no active response”
        // error shown by the Jarvis overlay.
        await client.interrupt()
        try await client.sendText("Run the list_running_apps function now.")
        var pendingCall: ToolCall?
        var toolOutputWasSent = false
        var completed = false
        let deadline = Date().addingTimeInterval(30)

        for await event in client.events {
            if Date() > deadline {
                throw AppError.realtimeTransport("Realtime tool-round-trip test timed out.")
            }
            switch event {
            case let .toolCall(call) where call.name == .listRunningApps:
                // The server may provide the same function call through two
                // event variants; only one output belongs in the conversation.
                if pendingCall == nil { pendingCall = call }
            case .responseDone where !toolOutputWasSent:
                guard let pendingCall else { continue }
                // This ordering is the regression being tested: wait for the
                // current response to finish, then write its output, then ask
                // Realtime for the assistant's follow-up response.
                try await client.sendToolOutput(callID: pendingCall.id, output: #"{"applications":["TestApp"]}"#)
                try await client.requestResponse()
                toolOutputWasSent = true
            case .responseDone where toolOutputWasSent:
                completed = true
            case let .error(error):
                throw error
            default:
                break
            }
            if completed { break }
        }

        XCTAssertNotNil(pendingCall)
        XCTAssertTrue(toolOutputWasSent)
        XCTAssertTrue(completed)
        await client.interrupt()
    }

    @MainActor
    func testLiveJarvisVoiceConnectionWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["RUN_LIVE_OPENAI_TESTS"] == "1" else {
            throw XCTSkip("Live API checks are opt-in.")
        }
        let environment = try AppEnvironment()
        let bytes = try await environment.testJarvisVoiceConnection()
        XCTAssertGreaterThan(bytes, 0)
    }

    @MainActor
    func testJarvisDefersToolOutputUntilResponseDone() async throws {
        let realtime = TestRealtimeClient()
        let executor = TestActionExecutor()
        let selectedText = TestSelectedTextProvider()
        let settings = SettingsStore()
        // OpenAI Realtime must wait for response.done; Gemini executes earlier.
        settings.settings.provider = .openAI
        let coordinator = AssistantCoordinator(
            state: ObservableAssistantStateStore(),
            audioCapture: TestAudioCapture(),
            audioPlayback: TestAudioPlayback(),
            recognizer: TestSpeechRecognizer(),
            responses: TestResponsesClient(),
            realtime: realtime,
            delivery: TextDeliveryService(selectedText: selectedText, clipboard: TestClipboard()),
            selectedText: selectedText,
            tools: DefaultToolRegistry(),
            executor: executor,
            policy: DefaultPermissionPolicy(),
            receiptStore: TestReceiptStore(),
            settings: settings
        )

        await coordinator.start(mode: .jarvis)
        let toolCall = ToolCall(id: "call_1", name: .openApp, argumentsJSON: #"{"name":"TextEdit"}"#)
        realtime.emit(.toolCall(toolCall))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(executor.executedCalls.isEmpty)
        XCTAssertTrue(realtime.eventsSent.isEmpty)

        realtime.emit(.responseDone)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(executor.executedCalls, [toolCall])
        XCTAssertEqual(realtime.eventsSent, ["tool_output:call_1", "response.create"])
        await coordinator.cancel()
    }

    @MainActor
    func testJarvisInterruptsOnlyAfterMeaningfulWords() async throws {
        let realtime = TestRealtimeClient()
        let playback = TestAudioPlayback()
        let selectedText = TestSelectedTextProvider()
        let coordinator = AssistantCoordinator(
            state: ObservableAssistantStateStore(),
            audioCapture: TestAudioCapture(),
            audioPlayback: playback,
            recognizer: TestSpeechRecognizer(),
            responses: TestResponsesClient(),
            realtime: realtime,
            delivery: TextDeliveryService(selectedText: selectedText, clipboard: TestClipboard()),
            selectedText: selectedText,
            tools: DefaultToolRegistry(),
            executor: TestActionExecutor(),
            policy: DefaultPermissionPolicy(),
            receiptStore: TestReceiptStore(),
            settings: SettingsStore()
        )

        await coordinator.start(mode: .jarvis)
        let baselineStopCount = playback.stopCount
        realtime.emit(.outputAudio(Data(repeating: 0, count: 4)))
        realtime.emit(.inputSpeechStarted)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(playback.stopCount, baselineStopCount)
        XCTAssertFalse(realtime.eventsSent.contains("interrupt"))

        realtime.emit(.inputTranscriptDelta(" um"))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(playback.stopCount, baselineStopCount)
        XCTAssertFalse(realtime.eventsSent.contains("interrupt"))

        realtime.emit(.inputTranscriptDelta(" stop"))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(playback.stopCount, baselineStopCount + 1)
        XCTAssertTrue(realtime.eventsSent.contains("interrupt"))
        await coordinator.cancel()
    }

    @MainActor
    func testJarvisDoesNotInterruptOnSpokenEcho() async throws {
        let realtime = TestRealtimeClient()
        let playback = TestAudioPlayback()
        let selectedText = TestSelectedTextProvider()
        let coordinator = AssistantCoordinator(
            state: ObservableAssistantStateStore(),
            audioCapture: TestAudioCapture(),
            audioPlayback: playback,
            recognizer: TestSpeechRecognizer(),
            responses: TestResponsesClient(),
            realtime: realtime,
            delivery: TextDeliveryService(selectedText: selectedText, clipboard: TestClipboard()),
            selectedText: selectedText,
            tools: DefaultToolRegistry(),
            executor: TestActionExecutor(),
            policy: DefaultPermissionPolicy(),
            receiptStore: TestReceiptStore(),
            settings: SettingsStore()
        )

        await coordinator.start(mode: .jarvis)
        let baselineStopCount = playback.stopCount
        realtime.emit(.outputAudio(Data(repeating: 0, count: 4_800)))
        realtime.emit(.outputTranscriptDelta("Sure, opening Spotify for you now."))
        realtime.emit(.inputSpeechStarted)
        realtime.emit(.inputTranscriptDelta("Sure, opening Spotify for you now."))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(playback.stopCount, baselineStopCount)
        XCTAssertFalse(realtime.eventsSent.contains("interrupt"))
        XCTAssertFalse(realtime.eventsSent.contains("response.create"))
        await coordinator.cancel()
    }

    @MainActor
    func testJarvisPauseStopsAndResumesMicrophone() async throws {
        let realtime = TestRealtimeClient()
        let capture = TestAudioCapture()
        let selectedText = TestSelectedTextProvider()
        let coordinator = AssistantCoordinator(
            state: ObservableAssistantStateStore(),
            audioCapture: capture,
            audioPlayback: TestAudioPlayback(),
            recognizer: TestSpeechRecognizer(),
            responses: TestResponsesClient(),
            realtime: realtime,
            delivery: TextDeliveryService(selectedText: selectedText, clipboard: TestClipboard()),
            selectedText: selectedText,
            tools: DefaultToolRegistry(),
            executor: TestActionExecutor(),
            policy: DefaultPermissionPolicy(),
            receiptStore: TestReceiptStore(),
            settings: SettingsStore()
        )

        await coordinator.start(mode: .jarvis)
        XCTAssertEqual(capture.startCount, 1)
        let baselineStopCount = capture.stopCount
        let paused = await coordinator.setListeningPaused(true)
        XCTAssertTrue(paused)
        XCTAssertEqual(capture.stopCount, baselineStopCount + 1)
        let resumed = await coordinator.setListeningPaused(false)
        XCTAssertTrue(resumed)
        XCTAssertEqual(capture.startCount, 2)
        await coordinator.cancel()
    }

    @MainActor
    func testJarvisCanRestartAfterCancellation() async throws {
        let realtime = TestRealtimeClient()
        let capture = TestAudioCapture()
        let selectedText = TestSelectedTextProvider()
        let state = ObservableAssistantStateStore()
        let coordinator = AssistantCoordinator(
            state: state,
            audioCapture: capture,
            audioPlayback: TestAudioPlayback(),
            recognizer: TestSpeechRecognizer(),
            responses: TestResponsesClient(),
            realtime: realtime,
            delivery: TextDeliveryService(selectedText: selectedText, clipboard: TestClipboard()),
            selectedText: selectedText,
            tools: DefaultToolRegistry(),
            executor: TestActionExecutor(),
            policy: DefaultPermissionPolicy(),
            receiptStore: TestReceiptStore(),
            settings: SettingsStore()
        )

        await coordinator.start(mode: .jarvis)
        XCTAssertEqual(realtime.connectCount, 1)
        XCTAssertEqual(capture.startCount, 1)
        await coordinator.cancel()
        // `start` first performs a silent cleanup so the explicit cancel is
        // the second disconnect call, and both paths must remain reusable.
        XCTAssertEqual(realtime.disconnectCount, 2)
        XCTAssertEqual(state.snapshot.phase, .cancelled)

        await coordinator.start(mode: .jarvis)
        XCTAssertEqual(realtime.connectCount, 2)
        XCTAssertEqual(capture.startCount, 2)
        XCTAssertEqual(state.snapshot.phase, .listening)
        await coordinator.cancel()
    }

    @MainActor
    func testJarvisRecoversFromTransientTransportErrorWithoutClosingSession() async throws {
        let realtime = TestRealtimeClient()
        let capture = TestAudioCapture()
        let selectedText = TestSelectedTextProvider()
        let state = ObservableAssistantStateStore()
        let coordinator = AssistantCoordinator(
            state: state,
            audioCapture: capture,
            audioPlayback: TestAudioPlayback(),
            recognizer: TestSpeechRecognizer(),
            responses: TestResponsesClient(),
            realtime: realtime,
            delivery: TextDeliveryService(selectedText: selectedText, clipboard: TestClipboard()),
            selectedText: selectedText,
            tools: DefaultToolRegistry(),
            executor: TestActionExecutor(),
            policy: DefaultPermissionPolicy(),
            receiptStore: TestReceiptStore(),
            settings: SettingsStore()
        )

        await coordinator.start(mode: .jarvis)
        realtime.emit(.error(.realtimeTransport("Socket is not connected")))
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertGreaterThanOrEqual(realtime.connectCount, 2)
        XCTAssertEqual(state.snapshot.phase, .listening)
        XCTAssertEqual(state.snapshot.mode, .jarvis)
        await coordinator.cancel()
    }

    @MainActor
    func testJarvisIgnoresLateCancellationError() async throws {
        let realtime = TestRealtimeClient()
        let selectedText = TestSelectedTextProvider()
        let state = ObservableAssistantStateStore()
        let coordinator = AssistantCoordinator(
            state: state,
            audioCapture: TestAudioCapture(),
            audioPlayback: TestAudioPlayback(),
            recognizer: TestSpeechRecognizer(),
            responses: TestResponsesClient(),
            realtime: realtime,
            delivery: TextDeliveryService(selectedText: selectedText, clipboard: TestClipboard()),
            selectedText: selectedText,
            tools: DefaultToolRegistry(),
            executor: TestActionExecutor(),
            policy: DefaultPermissionPolicy(),
            receiptStore: TestReceiptStore(),
            settings: SettingsStore()
        )

        await coordinator.start(mode: .jarvis)
        realtime.emit(.error(.realtimeTransport("Cancellation failed: no active response found")))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(state.snapshot.phase, .listening)
        XCTAssertEqual(state.snapshot.mode, .jarvis)
        await coordinator.cancel()
    }

}

private final class TestAudioCapture: AudioCaptureService {
    var onAudioChunk: ((Data, Float) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    func start() throws { startCount += 1 }
    func stop() { stopCount += 1 }
}

private final class TestAudioPlayback: AudioPlaybackService {
    private(set) var stopCount = 0
    func enqueuePCM16(_ data: Data) {}
    func stop() { stopCount += 1 }
}

@MainActor
private final class TestSpeechRecognizer: LocalSpeechRecognizer {
    private let stream = AsyncStream<String> { $0.finish() }
    var partialTranscript: AsyncStream<String> { stream }
    func prepare() async throws {}
    func startStreaming() async throws {}
    func append(audio: Data) async {}
    func finish() async throws -> String { "" }
    func cancel() async {}
}

private final class TestResponsesClient: OpenAIResponsesClient {
    func create(_ request: ResponsesRequest) async throws -> ResponsesResult {
        ResponsesResult(id: "test", outputText: "", model: request.model, inputTokens: nil, outputTokens: nil)
    }
}

private final class TestRealtimeClient: OpenAIRealtimeClient {
    let events: AsyncStream<RealtimeEvent>
    private let continuation: AsyncStream<RealtimeEvent>.Continuation
    private(set) var eventsSent: [String] = []
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0

    init() {
        var continuation: AsyncStream<RealtimeEvent>.Continuation!
        events = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    func connect(configuration: RealtimeConfiguration) async throws { connectCount += 1 }
    func appendAudio(_ data: Data) async throws {}
    func sendText(_ text: String) async throws {}
    func sendToolOutput(callID: String, output: String) async throws { eventsSent.append("tool_output:\(callID)") }
    func requestResponse() async throws { eventsSent.append("response.create") }
    func interrupt() async { eventsSent.append("interrupt") }
    func disconnect() async { disconnectCount += 1 }
    func emit(_ event: RealtimeEvent) { continuation.yield(event) }
}

private final class TestSelectedTextProvider: SelectedTextProvider {
    func capture() async -> SelectedTextContext {
        SelectedTextContext(text: "", applicationName: nil, bundleIdentifier: nil, windowTitle: nil, contentType: nil, method: .unavailable, capturedAt: Date())
    }

    func replaceSelection(with text: String) async -> ActionReceipt {
        ActionReceipt(toolName: .replaceSelectedText, requestedTarget: "", success: true, verified: true, summary: "")
    }
}

private final class TestClipboard: ClipboardService {
    private var value: String?
    func readString() -> String? { value }
    func writeString(_ value: String) { self.value = value }
    func withPreservedClipboard<T>(_ action: () async throws -> T) async rethrows -> T { try await action() }
}

private final class TestActionExecutor: ActionExecutor {
    private(set) var executedCalls: [ToolCall] = []
    func execute(_ call: ToolCall, confirmed: Bool) async -> ActionReceipt {
        executedCalls.append(call)
        return ActionReceipt(toolName: call.name, requestedTarget: "TextEdit", success: true, verified: true, summary: "Opened TextEdit.")
    }
}

private final class TestReceiptStore: ActionReceiptStore {
    func append(_ receipt: ActionReceipt) async {}
    func recent(limit: Int) async -> [ActionReceipt] { [] }
}
