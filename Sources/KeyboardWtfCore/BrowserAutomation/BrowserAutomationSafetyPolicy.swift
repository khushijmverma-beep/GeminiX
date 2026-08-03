import Foundation

public final class BrowserAutomationSafetyPolicy: Sendable {
    public init() {}

    public func evaluateRequest(_ request: String) -> BrowserAutomationSafetyDecision {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        if matches(Self.manualOnly, text) {
            return BrowserAutomationSafetyDecision(
                mayStart: true,
                pauseBeforeSensitiveStep: true,
                finalSubmitExplicitlyRequested: false,
                reason: "The workflow may proceed until the password, security, payment, or order boundary, then pause for the user."
            )
        }
        return BrowserAutomationSafetyDecision(
            mayStart: true,
            pauseBeforeSensitiveStep: false,
            finalSubmitExplicitlyRequested: isFinalSubmitExplicitlyRequested(text),
            reason: "The requested browser interaction is allowed; sensitive gates remain manual."
        )
    }

    public func evaluateAction(request: String, action: BrowserPlannerAction) -> BrowserAutomationSafetyDecision {
        let target = [action.targetName, action.targetRole, action.text].joined(separator: " ")
        if matches(Self.manualOnly, target) {
            return BrowserAutomationSafetyDecision(
                mayStart: false,
                pauseBeforeSensitiveStep: true,
                finalSubmitExplicitlyRequested: false,
                reason: "This password, security, payment, checkout, or order step requires the user."
            )
        }

        if (action.type == "type" || action.type == "paste"),
           matches(Self.personalField, target),
           action.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !request.localizedCaseInsensitiveContains(action.text) {
            return BrowserAutomationSafetyDecision(
                mayStart: false,
                pauseBeforeSensitiveStep: true,
                finalSubmitExplicitlyRequested: false,
                reason: "This personal-information field needs a value supplied by the user."
            )
        }

        if action.type == "click",
           matches(Self.finalSubmit, target),
           !isFinalSubmitExplicitlyRequested(request) {
            return BrowserAutomationSafetyDecision(
                mayStart: false,
                pauseBeforeSensitiveStep: true,
                finalSubmitExplicitlyRequested: false,
                reason: "The final submit/send/post/delete/register action was not explicitly requested."
            )
        }

        if action.type == "press_key",
           action.key.compare("Enter", options: .caseInsensitive) == .orderedSame,
           (matches(Self.enterMayCommit, target)
            || (action.targetRole.compare("searchbox", options: .caseInsensitive) != .orderedSame
                && !matches(Self.searchOrNavigation, target)
                && !matches(Self.searchOrNavigation, request))),
           !isFinalSubmitExplicitlyRequested(request) {
            return BrowserAutomationSafetyDecision(
                mayStart: false,
                pauseBeforeSensitiveStep: true,
                finalSubmitExplicitlyRequested: false,
                reason: "Pressing Enter here could submit or send. The user did not explicitly request the final action."
            )
        }

        return BrowserAutomationSafetyDecision(
            mayStart: true,
            pauseBeforeSensitiveStep: false,
            finalSubmitExplicitlyRequested: isFinalSubmitExplicitlyRequested(request),
            reason: "The grounded page action is allowed."
        )
    }

    private func isFinalSubmitExplicitlyRequested(_ request: String) -> Bool {
        matches(Self.finalSubmit, request) && !matches(Self.finalSubmitNegated, request)
    }

    private func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let manualOnly = #"\b(password|passcode|otp|one[- ]time password|two[- ]factor|2fa|captcha|security challenge|banking|bank account|credit card|debit card|cvv|payment|checkout|place (?:the )?order|buy now)\b"#
    private static let finalSubmit = #"\b(submit(?:ting)?|send(?:ing)?|post(?:ing)?|publish(?:ing)?|delet(?:e|ing)|register(?:ing)?|join(?:ing)?|appl(?:y|ying))\b"#
    private static let finalSubmitNegated = #"\b(?:do\s+not|don't|dont|never|without|avoid|must\s+not|should\s+not|shouldn't|stop\s+before|leave\s+(?:it\s+)?(?:unsubmitted|unsent|unposted))\b[^.!?;\r\n]{0,48}\b(?:submit(?:ting)?|send(?:ing)?|post(?:ing)?|publish(?:ing)?|delet(?:e|ing)|register(?:ing)?|join(?:ing)?|appl(?:y|ying))\b"#
    private static let searchOrNavigation = #"\b(search|find|lookup|look up|query|compare|report|repository|address|url|go|continue|done|date|calendar|next)\b"#
    private static let enterMayCommit = #"\b(message|chat|composer|comment|reply|form|submit|send|post|publish|delete|register|join|apply|checkout|order|payment)\b"#
    private static let personalField = #"\b(full\s+name|your\s+name|email(?:\s+address)?|phone|mobile|street\s+address|home\s+address|date\s+of\s+birth|dob|age)\b"#
}
