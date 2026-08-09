import Foundation

/// Gemini Live adapter for the existing realtime conversation boundary.
/// Gemini accepts 16 kHz PCM input and returns 24 kHz PCM output; the local
/// audio engine already uses 24 kHz output, so only the upload path is
/// resampled here.
public final class GeminiLiveWebSocketClient: OpenAIRealtimeClient {
    public var events: AsyncStream<RealtimeEvent> { eventStream }
    private var eventStream: AsyncStream<RealtimeEvent>
    private var continuation: AsyncStream<RealtimeEvent>.Continuation
    private let credentials: ProviderCredentialProvider
    private let session: URLSession
    private let logger: Logger
    private var socket: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?
    private var connectionID = UUID()
    private var sessionConfigured = false
    private var connectionError: AppError?
    private var toolNames = [String: String]()
    /// Tracks an in-progress user utterance so incremental Gemini inputTranscription
    /// events are mapped to start → deltas → stop once, instead of synthesizing a
    /// full start/stop/complete cycle on every partial update (which was interrupting
    /// Orisis speech and breaking later turns).
    private var inputUtteranceActive = false
    private var lastInputTranscript = ""
    private var transcriptSettleTask: Task<Void, Never>?
    private var forcedTurnEndSent = false
    /// When Orisis is playing, drop mic uploads and echo transcriptions so the
    /// Live API does not barge-in on its own voice and regenerate the same line.
    private var assistantPlaybackActive = false

    public init(credentials: ProviderCredentialProvider, session: URLSession = .shared, logger: Logger = RedactingLogger()) {
        var continuation: AsyncStream<RealtimeEvent>.Continuation!
        eventStream = AsyncStream { continuation = $0 }
        self.continuation = continuation
        self.credentials = credentials
        self.session = session
        self.logger = logger
    }

    deinit {
        receiver?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        continuation.finish()
    }

    public func connect(configuration: RealtimeConfiguration) async throws {
        await disconnect()
        var continuation: AsyncStream<RealtimeEvent>.Continuation!
        eventStream = AsyncStream { continuation = $0 }
        self.continuation = continuation
        let id = UUID()
        connectionID = id
        guard let key = try credentials.apiKey(for: .gemini), !key.isEmpty else { throw AppError.authentication }
        var components = URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        let task = session.webSocketTask(with: components.url!)
        socket = task
        task.resume()
        sessionConfigured = false
        connectionError = nil
        receiver = Task { [weak self] in await self?.receiveLoop(socket: task, connectionID: id, continuation: continuation) }
        do {
            try await send(setup(configuration))
            try await waitForSetup(connectionID: id)
            logger.info("gemini.live.connected", metadata: ["model": configuration.model])
            continuation.yield(.connected)
        } catch {
            await disconnect(connectionID: id)
            throw error
        }
    }

    public func appendAudio(_ data: Data) async throws {
        guard !assistantPlaybackActive else { return }
        guard data.count <= 15 * 1_024 * 1_024 else { throw AppError.audio("Audio chunk exceeds Gemini Live limit.") }
        let downsampled = Self.downsample24kTo16k(data)
        try await send(["realtimeInput": ["audio": ["data": downsampled.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]])
    }

    public func setAssistantPlaybackActive(_ active: Bool) {
        assistantPlaybackActive = active
        if active {
            // Discard a half-open echo utterance without audioStreamEnd — sending
            // stream end here would commit the echo as a new user turn.
            transcriptSettleTask?.cancel()
            transcriptSettleTask = nil
            inputUtteranceActive = false
            lastInputTranscript = ""
            forcedTurnEndSent = false
        }
    }

    public func sendText(_ text: String) async throws {
        try await send(["realtimeInput": ["text": text]])
    }

    public func sendToolOutput(callID: String, output: String) async throws {
        let result: Any = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) ?? ["text": output]
        let name = toolNames[callID] ?? "tool_result"
        try await send(["toolResponse": ["functionResponses": [["id": callID, "name": name, "response": ["result": result]]]]])
    }

    /// Forces Gemini to commit the current user turn. Used when room noise
    /// (Spotify etc.) keeps automatic VAD from ending speech after a transcript.
    public func requestResponse() async throws {
        try await forceUserTurnEnd()
    }

    public func markUserActivityStart() async throws {}

    public func markUserActivityEnd() async throws {
        try await forceUserTurnEnd()
    }

    public func interrupt() async {
        // The Live API performs server-side barge-in. The coordinator stops
        // local playback on a meaningful input transcript, while this adapter
        // avoids sending an invalid response.cancel message to Gemini.
    }

    public func disconnect() async {
        connectionID = UUID()
        receiver?.cancel(); receiver = nil
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        sessionConfigured = false; connectionError = nil; toolNames.removeAll()
        inputUtteranceActive = false
        lastInputTranscript = ""
        forcedTurnEndSent = false
        assistantPlaybackActive = false
        transcriptSettleTask?.cancel()
        transcriptSettleTask = nil
        let oldContinuation = continuation
        oldContinuation.finish()
        logger.info("gemini.live.disconnected", metadata: [:])
    }

    private func forceUserTurnEnd() async throws {
        guard !assistantPlaybackActive else { return }
        // Do not commit ambient mumbles as a user turn.
        guard SpokenIntentGate.isGroundableUtterance(lastInputTranscript) else {
            transcriptSettleTask?.cancel()
            transcriptSettleTask = nil
            inputUtteranceActive = false
            lastInputTranscript = ""
            forcedTurnEndSent = false
            return
        }
        guard sessionConfigured, inputUtteranceActive || !lastInputTranscript.isEmpty else { return }
        guard !forcedTurnEndSent else {
            finishInputUtteranceIfNeeded(continuation: continuation, finalTranscript: lastInputTranscript)
            return
        }
        forcedTurnEndSent = true
        // With automatic VAD enabled, audioStreamEnd commits the turn even when
        // ambient audio would otherwise keep the mic "open".
        try await send(["realtimeInput": ["audioStreamEnd": true]])
        finishInputUtteranceIfNeeded(continuation: continuation, finalTranscript: lastInputTranscript)
    }

    private func disconnect(connectionID id: UUID) async {
        guard connectionID == id else { return }
        await disconnect()
    }

    private func receiveLoop(socket: URLSessionWebSocketTask, connectionID id: UUID, continuation: AsyncStream<RealtimeEvent>.Continuation) async {
        do {
            while !Task.isCancelled {
                let message = try await socket.receive()
                switch message {
                case let .string(text): handle(text, connectionID: id, continuation: continuation)
                case let .data(data): handle(String(data: data, encoding: .utf8) ?? "", connectionID: id, continuation: continuation)
                @unknown default: continuation.yield(.error(.malformedResponse("Unknown Gemini Live message.")))
                }
            }
        } catch {
            if !Task.isCancelled, connectionID == id {
                let classified = classify(error)
                connectionError = classified
                continuation.yield(.error(classified))
            }
        }
    }

    private func handle(_ text: String, connectionID id: UUID, continuation: AsyncStream<RealtimeEvent>.Continuation) {
        guard connectionID == id else { return }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            continuation.yield(.error(.malformedResponse("Gemini Live returned invalid JSON.")))
            return
        }
        if object["setupComplete"] != nil {
            sessionConfigured = true
            continuation.yield(.sessionUpdated)
            return
        }
        if let error = object["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "Gemini Live request failed."
            let appError: AppError = message.lowercased().contains("401") || message.lowercased().contains("403") ? .authentication : .realtimeTransport(message)
            connectionError = appError
            continuation.yield(.error(appError))
            return
        }
        if let toolCall = object["toolCall"] as? [String: Any], let functionCalls = toolCall["functionCalls"] as? [[String: Any]] {
            for call in functionCalls {
                guard let id = call["id"] as? String, let name = call["name"] as? String, let tool = ToolName(rawValue: name) else { continue }
                toolNames[id] = name
                let arguments = (call["args"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                continuation.yield(.toolCall(ToolCall(id: id, name: tool, argumentsJSON: arguments)))
            }
        }
        guard let content = object["serverContent"] as? [String: Any] else { return }
        if let modelTurn = content["modelTurn"] as? [String: Any], let parts = modelTurn["parts"] as? [[String: Any]] {
            for part in parts {
                if let inline = part["inlineData"] as? [String: Any], let encoded = inline["data"] as? String, let audio = Data(base64Encoded: encoded) {
                    continuation.yield(.outputAudio(audio))
                }
                if let text = part["text"] as? String { continuation.yield(.outputTranscriptDelta(text)) }
            }
        }
        if let input = content["inputTranscription"] as? [String: Any], let transcript = input["text"] as? String {
            emitInputTranscription(transcript, continuation: continuation)
        }
        if let output = content["outputTranscription"] as? [String: Any], let transcript = output["text"] as? String {
            continuation.yield(.outputTranscriptDelta(transcript))
        }
        // Only treat an explicit model interruption as barge-in. Do not synthesize
        // speech-started events from noisy partials while audio is playing.
        if content["interrupted"] as? Bool == true {
            transcriptSettleTask?.cancel()
            transcriptSettleTask = nil
            if assistantPlaybackActive {
                // Almost always speaker→mic echo. Do not open a new user turn
                // that would force audioStreamEnd and make Gemini re-say the line.
                inputUtteranceActive = false
                lastInputTranscript = ""
                forcedTurnEndSent = false
            } else {
                finishInputUtteranceIfNeeded(continuation: continuation, finalTranscript: lastInputTranscript)
                continuation.yield(.inputSpeechStarted)
                inputUtteranceActive = true
                forcedTurnEndSent = false
            }
        }
        if content["turnComplete"] as? Bool == true {
            transcriptSettleTask?.cancel()
            transcriptSettleTask = nil
            finishInputUtteranceIfNeeded(continuation: continuation, finalTranscript: lastInputTranscript)
            forcedTurnEndSent = false
            continuation.yield(.responseDone)
        }
    }

    private func emitInputTranscription(_ transcript: String, continuation: AsyncStream<RealtimeEvent>.Continuation) {
        // Ignore transcriptions of Orisis's own speakers while playback is active.
        guard !assistantPlaybackActive else { return }
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if !inputUtteranceActive {
            inputUtteranceActive = true
            forcedTurnEndSent = false
            lastInputTranscript = ""
            continuation.yield(.inputSpeechStarted)
        }

        // Gemini often sends the cumulative transcript. Prefer the newest suffix
        // so the coordinator sees meaningful growth without restarting the turn.
        if trimmed.hasPrefix(lastInputTranscript), trimmed.count > lastInputTranscript.count {
            let start = trimmed.index(trimmed.startIndex, offsetBy: lastInputTranscript.count)
            let delta = String(trimmed[start...])
            if !delta.isEmpty { continuation.yield(.inputTranscriptDelta(delta)) }
        } else if trimmed != lastInputTranscript {
            continuation.yield(.inputTranscriptDelta(trimmed))
        }
        lastInputTranscript = trimmed
        scheduleTranscriptSettledEnd()
    }

    /// When the transcript stops growing, force the user turn to end even if
    /// Spotify/room noise keeps automatic VAD from detecting silence.
    private func scheduleTranscriptSettledEnd() {
        transcriptSettleTask?.cancel()
        transcriptSettleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            try? await self?.forceUserTurnEnd()
        }
    }

    private func finishInputUtteranceIfNeeded(continuation: AsyncStream<RealtimeEvent>.Continuation, finalTranscript: String) {
        guard inputUtteranceActive else { return }
        inputUtteranceActive = false
        continuation.yield(.inputSpeechStopped)
        if !finalTranscript.isEmpty {
            continuation.yield(.inputTranscriptCompleted(finalTranscript))
        }
        lastInputTranscript = ""
    }

    private func send(_ object: [String: Any]) async throws {
        guard let socket else { throw AppError.realtimeTransport("Gemini Live is not connected.") }
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else { throw AppError.malformedResponse("Could not encode Gemini Live event.") }
        try await socket.send(.string(text))
    }

    private func waitForSetup(connectionID id: UUID) async throws {
        for _ in 0..<100 {
            guard connectionID == id else { throw AppError.cancellation }
            if sessionConfigured { return }
            if let connectionError { throw connectionError }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw AppError.realtimeTransport("Gemini Live setup timed out after 10 seconds.")
    }

    private func setup(_ configuration: RealtimeConfiguration) -> [String: Any] {
        let tools = configuration.tools.map { definition -> [String: Any] in
            let properties = Dictionary(uniqueKeysWithValues: definition.parameters.map { parameter in
                (parameter.name, ["type": parameter.type.rawValue.uppercased(), "description": parameter.description] as [String: Any])
            })
            return ["name": definition.name.rawValue, "description": definition.description, "parameters": ["type": "OBJECT", "properties": properties, "required": definition.parameters.filter(\.required).map(\.name)]]
        }
        var setup: [String: Any] = [
            "model": "models/\(configuration.model)",
            // The Live API keeps audio transcription configuration on the
            // setup object.  It is not part of GenerationConfig (putting it
            // there makes otherwise valid sessions fail setup).
            "generationConfig": ["responseModalities": ["AUDIO"]],
            "inputAudioTranscription": [:],
            "outputAudioTranscription": [:],
            // Prefer fewer false starts from room noise/TV; client still commits
            // a turn after a settled clear transcript when ambient audio lingers.
            "realtimeInputConfig": [
                "automaticActivityDetection": [
                    "startOfSpeechSensitivity": "START_SENSITIVITY_LOW",
                    "endOfSpeechSensitivity": "END_SENSITIVITY_HIGH",
                    "prefixPaddingMs": 200,
                    "silenceDurationMs": 650
                ]
            ],
            "systemInstruction": ["parts": [["text": configuration.instructions]]]
        ]
        if !tools.isEmpty { setup["tools"] = [["functionDeclarations": tools]] }
        return ["setup": setup]
    }

    private func classify(_ error: Error) -> AppError {
        let description = error.localizedDescription.lowercased()
        if description.contains("401") || description.contains("403") { return .authentication }
        if description.contains("429") { return .rateLimited }
        return .realtimeTransport(error.localizedDescription)
    }

    static func downsample24kTo16k(_ data: Data) -> Data {
        guard data.count >= 6 else { return data }
        let samples = data.withUnsafeBytes { raw -> [Int16] in
            let buffer = raw.bindMemory(to: Int16.self)
            return Array(buffer)
        }
        var output = Data(capacity: (samples.count * 2 / 3) * MemoryLayout<Int16>.size)
        var index = 0
        while index < samples.count {
            let first = samples[index]
            output.append(contentsOf: withUnsafeBytes(of: first.littleEndian) { Array($0) })
            index += 3
            if index < samples.count { let second = samples[index]; output.append(contentsOf: withUnsafeBytes(of: second.littleEndian) { Array($0) }) }
            index += 1
        }
        return output
    }
}
