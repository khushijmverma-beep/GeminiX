import Foundation

public final class BrowserAutomationPlanner: @unchecked Sendable {
    public static let allowedActions: Set<String> = [
        "navigate", "open_tab", "activate_tab", "click", "type", "paste", "press_key",
        "select_option", "check", "uncheck", "scroll", "copy_clipboard", "vision", "done", "needs_user_action"
    ]

    private let responses: OpenAIResponsesClient
    private let model: String
    private let ranker = BrowserSemanticControlRanker()

    public init(responses: OpenAIResponsesClient, model: String) {
        self.responses = responses
        self.model = model
    }

    public func plan(
        request: String,
        page: BrowserPageSnapshot,
        history: [String],
        preparedDraft: String
    ) async throws -> BrowserPlannerDecision {
        if let deterministic = tryDeterministicPlan(request: request, page: page) {
            return deterministic
        }

        let ranked = ranker.rank(goal: request, controls: page.controls, limit: 80)
        let controlLines = ranked.prefix(40).map { control in
            let name = control.accessibleName.isEmpty ? control.text : control.accessibleName
            return "[\(control.id)] role=\(control.role) name=\(BrowserJSON.truncate(name, 80)) value=\(BrowserJSON.truncate(control.value, 40)) actions=\(control.safeActions.joined(separator: ","))"
        }.joined(separator: "\n")

        let instructions = """
        You are the ORISIS browser planner. Return ONLY compact JSON matching the schema.
        Choose one grounded next action from the live control list. Prefer unique visible controls that advance the user's goal.
        Understand page hierarchy: channel pages vs search results, Videos tabs vs Filters, cart vs checkout.
        Never invent personal data. Prefer done only when live evidence already proves completion.
        Allowed action types: \(Self.allowedActions.sorted().joined(separator: ", ")).
        """

        let input = """
        USER REQUEST:
        \(request)

        CURRENT PAGE:
        url=\(page.url)
        title=\(page.title)
        fingerprint=\(page.fingerprint)
        activeEditable=\(page.activeEditable)
        pageText=\(BrowserJSON.truncate(page.pageText, 2500))

        CONTROLS:
        \(controlLines)

        HISTORY:
        \(history.suffix(12).joined(separator: "\n"))

        PREPARED DRAFT:
        \(BrowserJSON.truncate(preparedDraft, 800))

        Respond with JSON:
        {"evaluation":"","nextGoal":"","action":{"type":"","targetId":"","targetRole":"","targetName":"","text":"","url":"","key":"","option":"","replace":false,"submitAfter":false,"captureBeforeAction":false},"done":false,"resultSummary":"","completionKind":"","completionValue":"","needsUserAction":false,"userAction":"","confidence":0.0}
        """

        let result = try await responses.create(ResponsesRequest(model: model, instructions: instructions, input: input))
        let text = extractJSONObject(from: result.outputText)
        guard let data = text.data(using: .utf8),
              var decision = try? BrowserJSON.decoder.decode(BrowserPlannerDecision.self, from: data) else {
            throw BrowserBridgeError.decodeFailed("The browser planner returned invalid JSON.")
        }
        if !Self.allowedActions.contains(decision.action.type) {
            decision.needsUserAction = true
            decision.userAction = "The planner proposed an unsupported action."
            decision.action.type = "needs_user_action"
        }
        return decision
    }

    /// Fast path for unambiguous mechanical actions that do not need an LLM call.
    func tryDeterministicPlan(request: String, page: BrowserPageSnapshot) -> BrowserPlannerDecision? {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let ranked = ranker.rank(goal: text, controls: page.controls, limit: 20)

        if let match = text.range(of: #"^\s*(?:please\s+)?(?:open|go to|visit)\s+(https?://\S+|[\w.-]+\.[a-z]{2,})\s*$"#, options: [.regularExpression, .caseInsensitive]) {
            let token = String(text[match]).replacingOccurrences(of: #"^\s*(?:please\s+)?(?:open|go to|visit)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            var decision = BrowserPlannerDecision()
            decision.evaluation = "Direct navigation is sufficient."
            decision.nextGoal = "Open the requested URL."
            decision.action.type = "navigate"
            decision.action.url = token.hasPrefix("http") ? token : "https://\(token)"
            decision.confidence = 0.95
            return decision
        }

        // Exact unique button/link by quoted name.
        if let quoted = firstMatch(text, pattern: #"click\s+[\"']([^\"']+)[\"']"#),
           let control = ranked.first(where: {
               $0.accessibleName.compare(quoted, options: .caseInsensitive) == .orderedSame
                   || $0.text.compare(quoted, options: .caseInsensitive) == .orderedSame
           }) {
            return clickDecision(control: control, evaluation: "Exact unique control match.")
        }

        return nil
    }

    private func clickDecision(control: BrowserControl, evaluation: String) -> BrowserPlannerDecision {
        var decision = BrowserPlannerDecision()
        decision.evaluation = evaluation
        decision.nextGoal = "Click \(control.accessibleName.isEmpty ? control.text : control.accessibleName)."
        decision.action.type = "click"
        decision.action.targetId = control.id
        decision.action.targetRole = control.role
        decision.action.targetName = control.accessibleName.isEmpty ? control.text : control.accessibleName
        decision.confidence = 0.9
        return decision
    }

    private func firstMatch(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range), match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[swiftRange])
    }

    private func extractJSONObject(from text: String) -> String {
        if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") {
            return String(text[start...end])
        }
        return text
    }
}
