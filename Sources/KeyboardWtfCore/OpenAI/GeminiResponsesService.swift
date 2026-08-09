import Foundation

/// Gemini's REST generateContent transport. It deliberately conforms to the
/// existing text-client boundary so Smart Writing, screen analysis, and the
/// action policy do not depend on one vendor's wire format.
public final class GeminiResponsesService: OpenAIResponsesClient {
    private let credentials: ProviderCredentialProvider
    private let session: URLSession
    private let logger: Logger

    public init(credentials: ProviderCredentialProvider, session: URLSession? = nil, logger: Logger = RedactingLogger()) {
        self.credentials = credentials
        self.session = session ?? GeminiURLSession.default
        self.logger = logger
    }

    public func create(_ request: ResponsesRequest) async throws -> ResponsesResult {
        guard let key = try credentials.apiKey(for: .gemini), !key.isEmpty else { throw AppError.authentication }
        let model = request.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ModelCatalog.geminiDefaultResponses : request.model
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: Self.payload(instructions: request.instructions, input: request.input))
        let started = Date()
        let (data, response) = try await responseData(for: urlRequest)
        try Self.validate(response: response, data: data)
        let result = try Self.parse(data, model: model)
        logger.info("gemini.responses.complete", metadata: ["model": model, "latency_ms": String(Int(Date().timeIntervalSince(started) * 1000))])
        return result
    }

    private func responseData(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask { try await self.session.data(for: request) }
            group.addTask {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                throw AppError.realtimeTransport("Gemini request timed out after 20 seconds.")
            }
            guard let result = try await group.next() else { throw AppError.realtimeTransport("Gemini request did not start.") }
            group.cancelAll()
            return result
        }
    }

    static func payload(instructions: String, input: String) -> [String: Any] {
        [
            "systemInstruction": ["parts": [["text": instructions]]],
            "contents": [["role": "user", "parts": [["text": input]]]]
        ]
    }

    static func parse(_ data: Data, model: String) throws -> ResponsesResult {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError.malformedResponse("Gemini returned an invalid response.")
        }
        if let error = object["error"] as? [String: Any] {
            throw AppError.malformedResponse(error["message"] as? String ?? "Gemini request failed.")
        }
        let candidates = object["candidates"] as? [[String: Any]] ?? []
        let text = candidates.compactMap { candidate -> String? in
            let content = candidate["content"] as? [String: Any]
            let parts = content?["parts"] as? [[String: Any]]
            return parts?.compactMap { $0["text"] as? String }.joined()
        }.joined()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppError.malformedResponse("Gemini returned no output text.")
        }
        let usage = object["usageMetadata"] as? [String: Any]
        return ResponsesResult(
            id: (object["responseId"] as? String) ?? UUID().uuidString,
            outputText: text,
            model: (object["modelVersion"] as? String) ?? model,
            inputTokens: usage?["promptTokenCount"] as? Int,
            outputTokens: usage?["candidatesTokenCount"] as? Int
        )
    }

    static func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw AppError.realtimeTransport("No HTTP response from Gemini.") }
        if http.statusCode == 401 || http.statusCode == 403 { throw AppError.authentication }
        if http.statusCode == 429 { throw AppError.rateLimited }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any]
            throw AppError.malformedResponse(message?["message"] as? String ?? "Gemini HTTP \(http.statusCode)")
        }
    }
}

public final class GeminiScreenAnalyzer: ScreenAnalyzer {
    private let credentials: ProviderCredentialProvider
    private let session: URLSession
    private let model: String

    public init(credentials: ProviderCredentialProvider, session: URLSession? = nil, model: String = ModelCatalog.geminiDefaultResponses) {
        self.credentials = credentials
        self.session = session ?? GeminiURLSession.default
        self.model = model
    }

    public func analyze(imageAt url: URL, question: String) async throws -> String {
        guard let key = try credentials.apiKey(for: .gemini), !key.isEmpty else { throw AppError.authentication }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, data.count <= 18 * 1_024 * 1_024 else { throw AppError.unsupported("The screen capture is too large to analyze safely.") }
        var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "systemInstruction": ["parts": [["text": "Analyze only the explicitly supplied screenshot. Be concise, factual, and actionable. Do not claim controls or text that are not visible. If asked what to click next, give guidance rather than taking action."]]],
            "contents": [["role": "user", "parts": [["text": question], ["inlineData": ["mimeType": "image/png", "data": data.base64EncodedString()]]]]]
        ])
        let (responseData, response) = try await session.data(for: request)
        try GeminiResponsesService.validate(response: response, data: responseData)
        return try GeminiResponsesService.parse(responseData, model: model).outputText
    }
}

public final class GeminiScreenClickResolver: ScreenClickTargetResolver {
    private let credentials: ProviderCredentialProvider
    private let session: URLSession
    private let model: String

    public init(credentials: ProviderCredentialProvider, session: URLSession? = nil, model: String = ModelCatalog.geminiDefaultResponses) {
        self.credentials = credentials
        self.session = session ?? GeminiURLSession.default
        self.model = model
    }

    public func resolve(imageAt url: URL, target: String) async throws -> ScreenClickTarget {
        guard let key = try credentials.apiKey(for: .gemini), !key.isEmpty else { throw AppError.authentication }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, data.count <= 18 * 1_024 * 1_024 else { throw AppError.unsupported("The screen capture is too large to analyze safely.") }
        var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "systemInstruction": ["parts": [["text": "Locate exactly one visible UI control matching the requested click. Prefer an exact label/icon match over a merely similar control. Return only one JSON object with found (boolean), x and y (numbers from 0.0 to 1.0 from the screenshot top-left at the control's clickable center), label (string of the visible text or icon name), and confidence (number from 0.0 to 1.0). Use confidence below 0.62 when multiple similar controls exist or the match is uncertain. If it is not clearly visible, return found false with null coordinates. Never invent a target and do not click anything."]]],
            "contents": [["role": "user", "parts": [["text": "Requested control: \(target)"], ["inlineData": ["mimeType": "image/png", "data": data.base64EncodedString()]]]]]
        ])
        let (responseData, response) = try await session.data(for: request)
        try GeminiResponsesService.validate(response: response, data: responseData)
        return try Self.parse(GeminiResponsesService.parse(responseData, model: model).outputText)
    }

    static func parse(_ text: String) throws -> ScreenClickTarget {
        var candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = candidate.firstIndex(of: "{"), let end = candidate.lastIndex(of: "}") { candidate = String(candidate[start...end]) }
        guard let data = candidate.data(using: .utf8) else { throw AppError.malformedResponse("Screen click response was not valid JSON.") }
        let result = try JSONDecoder().decode(ScreenClickTarget.self, from: data)
        guard result.found else { return result }
        guard let x = result.x, let y = result.y, x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { throw AppError.malformedResponse("Screen click response contained invalid coordinates.") }
        return result
    }
}

private enum GeminiURLSession {
    static let `default`: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()
}
