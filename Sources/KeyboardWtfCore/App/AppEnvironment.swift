import AppKit
import Foundation

@MainActor
public final class AppEnvironment {
    public let state: ObservableAssistantStateStore
    public let settings: SettingsStore
    public let coordinator: AssistantCoordinator
    public let credentials: KeychainCredentialProvider
    public let permissionCenter: PermissionCenter
    public let launchAtLogin: LaunchAtLoginManager
    public let receiptStore: ActionReceiptStore
    public let memoryStore: MemoryStore
    public let workflowStore: WorkflowStore
    public let browserBridge: BrowserHelperBridge
    public let browserCoordinator: BrowserAutomationCoordinator
    public let timers: JarvisTimerService
    public var presentSettings: (() -> Void)?
    public lazy var hotkeys: GlobalHotkeyService = GlobalHotkeyService { [weak self] action in
        Task { @MainActor in
            guard let self else { return }
            switch action {
            case .dictation: await self.coordinator.start(mode: .dictation)
            case .smartWriting: await self.coordinator.start(mode: .smartWriting)
            case .jarvis: await self.coordinator.start(mode: .jarvis)
            case .cancel: await self.coordinator.cancel()
            case .settings: self.presentSettings?()
            case .stopSpeaking: _ = await self.coordinator.stopSpeakingAndListen()
            }
        }
    }

    public init() throws {
        state = ObservableAssistantStateStore()
        settings = SettingsStore()
        let credentials = KeychainCredentialProvider()
        self.credentials = credentials
        let clipboard = MacClipboardService()
        let selectedText = MacSelectedTextProvider(clipboard: clipboard)
        let delivery = TextDeliveryService(selectedText: selectedText, clipboard: clipboard)
        let database = try SQLiteStore()
        receiptStore = database
        memoryStore = database
        workflowStore = database
        let appResolver = MacAppResolver()
        let screenCapture = MacScreenCaptureService()
        let responses: OpenAIResponsesClient
        let realtime: OpenAIRealtimeClient
        let screenAnalyzer: ScreenAnalyzer
        let screenClickResolver: ScreenClickTargetResolver
        let plannerModel: String
        switch settings.settings.provider {
        case .gemini:
            responses = GeminiResponsesService(credentials: credentials)
            realtime = GeminiLiveWebSocketClient(credentials: credentials)
            screenAnalyzer = GeminiScreenAnalyzer(credentials: credentials, model: settings.settings.geminiResponsesModel)
            screenClickResolver = GeminiScreenClickResolver(credentials: credentials, model: settings.settings.geminiResponsesModel)
            plannerModel = settings.settings.geminiResponsesModel
        case .openAI:
            responses = OpenAIResponsesService(credentials: credentials)
            realtime = OpenAIRealtimeWebSocketClient(credentials: credentials)
            screenAnalyzer = OpenAIScreenAnalyzer(credentials: credentials)
            screenClickResolver = OpenAIScreenClickResolver(credentials: credentials, model: settings.settings.responsesModel)
            plannerModel = settings.settings.responsesModel
        }

        let bridge = BrowserHelperBridge()
        browserBridge = bridge
        bridge.start()
        _ = try? BrowserNativeHostInstaller.register()

        let planner = BrowserAutomationPlanner(responses: responses, model: plannerModel)
        let browser = BrowserAutomationCoordinator(bridge: bridge, planner: planner)
        browserCoordinator = browser
        let timers = JarvisTimerService()
        self.timers = timers

        let executor = MacActionExecutor(
            apps: appResolver,
            delivery: delivery,
            selectedText: selectedText,
            clipboard: clipboard,
            system: MacSystemActionService(),
            files: BoundedFileSearchService(),
            windows: MacWindowController(),
            screen: screenCapture,
            memory: database,
            workflows: database,
            media: MacMediaPlaybackController(),
            screenAnalyzer: screenAnalyzer,
            screenClick: MacScreenClickService(screen: screenCapture, resolver: screenClickResolver),
            browser: browser,
            timers: timers,
            settings: settings
        )
        permissionCenter = PermissionCenter()
        launchAtLogin = LaunchAtLoginManager()
        coordinator = AssistantCoordinator(
            state: state,
            audioCapture: AVAudioCapture(),
            audioPlayback: AVAudioPlayback(),
            recognizer: OnDeviceSpeechRecognizer(),
            responses: responses,
            realtime: realtime,
            delivery: delivery,
            selectedText: selectedText,
            tools: DefaultToolRegistry(),
            executor: executor,
            policy: DefaultPermissionPolicy(),
            receiptStore: database,
            settings: settings,
            browser: browser
        )
        if settings.settings.launchAtLogin {
            // Always re-register the currently running bundle so a stray candidate
            // build cannot keep owning the Login Item after an Applications install.
            _ = launchAtLogin.setEnabled(true)
        }
        if Bundle.main.bundlePath.contains("/dist/candidates/") {
            state.transition(to: AssistantSnapshot(
                phase: .error,
                title: "Wrong Orisis copy",
                detail: "This is a candidate build. Quit it and open ~/Applications/keyboard.wtf.app so permissions stick."
            ))
        }
    }

    public func testOpenAIConnection() async throws {
        let client = OpenAIResponsesService(credentials: credentials)
        _ = try await client.create(ResponsesRequest(model: settings.settings.responsesModel, instructions: "Reply with exactly: ok", input: "Connection test"))
    }

    public func testSelectedProviderConnection() async throws {
        let client: OpenAIResponsesClient
        let model: String
        switch settings.settings.provider {
        case .gemini:
            client = GeminiResponsesService(credentials: credentials)
            model = settings.settings.geminiResponsesModel
        case .openAI:
            client = OpenAIResponsesService(credentials: credentials)
            model = settings.settings.responsesModel
        }
        _ = try await client.create(ResponsesRequest(model: model, instructions: "Reply with exactly: ok", input: "Connection test"))
    }

    /// Exercises the real Realtime transport and verifies that the service returns audio.
    /// This avoids confusing a successful Responses request with a working Jarvis voice session.
    public func testJarvisVoiceConnection() async throws -> Int {
        let client: OpenAIRealtimeClient
        let model: String
        switch settings.settings.provider {
        case .gemini:
            client = GeminiLiveWebSocketClient(credentials: credentials)
            model = settings.settings.geminiRealtimeModel
        case .openAI:
            client = OpenAIRealtimeWebSocketClient(credentials: credentials)
            model = settings.settings.realtimeModel
        }
        let configuration = RealtimeConfiguration(
            model: model,
            assistantName: settings.settings.assistantName,
            instructions: "Reply naturally and very briefly."
        , tools: [])
        try await client.connect(configuration: configuration)
        do {
            try await client.sendText("Say exactly: Jarvis voice is ready.")
            let audioBytes = try await Self.awaitVoiceProbe(from: client.events)
            await client.disconnect()
            guard audioBytes > 0 else { throw AppError.realtimeTransport("Realtime completed without returning audio.") }
            return audioBytes
        } catch {
            await client.disconnect()
            throw error
        }
    }

    private static func awaitVoiceProbe(from events: AsyncStream<RealtimeEvent>) async throws -> Int {
        try await withThrowingTaskGroup(of: Int.self) { group in
            group.addTask {
                var audioBytes = 0
                for await event in events {
                    switch event {
                    case let .outputAudio(data): audioBytes += data.count
                    case .responseDone: return audioBytes
                    case let .error(error): throw error
                    default: continue
                    }
                }
                throw AppError.realtimeTransport("Realtime closed before finishing the voice test.")
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 15_000_000_000)
                throw AppError.realtimeTransport("Realtime voice test timed out after 15 seconds.")
            }
            guard let result = try await group.next() else { throw AppError.realtimeTransport("Realtime voice test did not start.") }
            group.cancelAll()
            return result
        }
    }
}
