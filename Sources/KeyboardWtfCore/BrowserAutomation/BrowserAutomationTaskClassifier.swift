import Foundation

public final class BrowserAutomationTaskClassifier: Sendable {
    public init() {}

    public func classify(_ request: String) -> BrowserClassification {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return BrowserClassification(decision: .simpleTool, reason: "No browser request was provided.", refersToCurrentPage: false)
        }

        let lowered = text.lowercased()
        let looksLikeCart = lowered.contains("cart") && lowered.contains("add")
        let looksLikeOldestOrLatestVideo = (lowered.contains("oldest") || lowered.contains("latest") || lowered.contains("newest") || lowered.contains("most recent"))
            && (lowered.contains("video") || lowered.contains("youtube"))
        let looksLikeCurrentPageClick = lowered.contains("on this page") || lowered.hasPrefix("click ") || lowered.hasPrefix("please click")

        let current = matches(Self.currentContext, text) || matches(Self.directCurrentControl, text) || looksLikeCurrentPageClick
        let interaction = matches(Self.pageInteraction, text)
            || matches(Self.cartInteraction, text)
            || matches(Self.documentMutation, text)
            || matches(Self.comparativeResearch, text)
            || looksLikeCart
            || looksLikeOldestOrLatestVideo

        if matches(Self.explicitAutomation, text) {
            return BrowserClassification(decision: .browserAutomation, reason: "The user explicitly requested browser automation.", refersToCurrentPage: current)
        }
        if current && interaction {
            return BrowserClassification(decision: .browserAutomation, reason: "The outcome depends on the live state of the current page.", refersToCurrentPage: true)
        }
        if matches(Self.comparativeResearch, text) {
            return BrowserClassification(decision: .browserAutomation, reason: "The request requires comparing live results and selecting an outcome rather than opening a direct search URL.", refersToCurrentPage: current)
        }
        if looksLikeCart || looksLikeOldestOrLatestVideo || (interaction && matches(Self.unambiguouslyInteractive, text)) {
            return BrowserClassification(decision: .browserAutomation, reason: "The request requires a grounded interaction with a live webpage control.", refersToCurrentPage: current)
        }
        if interaction && matches(Self.webContext, text) {
            return BrowserClassification(decision: .browserAutomation, reason: "The request requires reading or changing live webpage state.", refersToCurrentPage: current)
        }
        if matches(Self.simpleOpenOrSearch, text) && !interaction {
            return BrowserClassification(decision: .simpleTool, reason: "A direct URL, search URL, or existing lightweight browser command is sufficient.", refersToCurrentPage: current)
        }
        if matches(Self.webContext, text) && matches(#"\b(do|complete|handle|work on|continue|use)\b"#, text) {
            return BrowserClassification(decision: .askUser, reason: "The request mentions a website but does not make the intended page interaction clear.", refersToCurrentPage: current)
        }
        return BrowserClassification(decision: .simpleTool, reason: "No live webpage interaction is required.", refersToCurrentPage: current)
    }

    private func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let currentContext = #"\b(this|current|active)(?:\s+\w+){0,2}\s+(page|tab|website|site|form|document|doc|docs|editor|composer|conversation)|\bon this page\b|\bfrom here\b|\bcontinue from here\b|\bselected text\b"#
    private static let explicitAutomation = #"\b(browser automation|automate (?:the )?browser|use (?:the )?(?:current|logged[- ]in) (?:browser|chrome)|use this tab)\b"#
    private static let directCurrentControl = #"^\s*(?:please\s+)?(?:(?:continue|resume)\s+)?(?:click|press|choose|select|unselect|check|uncheck|fill(?:ing)?|answer(?:ing)?|solv(?:e|ing)|type|enter|paste|write|insert|place|put|scroll|dismiss|close\s+(?:the\s+)?(?:popup|banner|modal))\b"#
    private static let pageInteraction = #"\b(click|press|choose|select|unselect|check|uncheck|fill(?:ing)?|answer(?:ing)?|solv(?:e|ing)|type|enter|paste|copy|summari[sz]e|extract|report|read|inspect|scroll|dismiss|send|post|publish|delete|what is on|close .{0,40}\b(?:popup|banner|modal)|add .{0,80}\bto (?:my |the )?cart|open the (?:first|second|third|oldest|latest|newest|highest|lowest|best)|play(?:\s+\w+){0,4}\s+(?:the\s+)?(?:oldest|latest|newest|most recent)|upload|download)\b"#
    private static let documentMutation = #"\b(?:write|insert|place|put)\b.{0,100}\b(?:text|content|sentence|draft|summary|cursor|editor|document|doc|field|box)\b"#
    private static let simpleOpenOrSearch = #"^\s*(?:please\s+)?(?:open|launch|go to|visit)\s+(?:https?://\S+|[\w.-]+(?:\.[a-z]{2,})?)(?:\s+in\s+\w+)?\s*[.!?]?\s*$|^\s*(?:please\s+)?search\s+(?:google|youtube|github|amazon|the web)?\s*(?:for\s+)?\S.+$"#
    private static let webContext = #"\b(chrome|browser|website|webpage|page|tab|form|youtube|amazon|google|github|wikipedia|instagram|gmail|docs|devpost|cart|video|https?://)\b"#
    private static let cartInteraction = #"\badd\b[\s\S]{0,120}\bcart\b"#
    private static let comparativeResearch = #"\b(?:find|compare|identify|choose|show)\b.{0,180}\b(?:cheapest|lowest|highest|best|earliest|latest|shortest|fastest|largest|smallest|top|second[- ]largest)\b"#
    private static let unambiguouslyInteractive = #"\b(click|press|choose|select|unselect|check|uncheck|fill(?:ing)?|answer(?:ing)?|solv(?:e|ing)|type|enter|paste|scroll|dismiss|send|post|publish|delete|close .{0,40}\b(?:popup|banner|modal)|add[\s\S]{0,120}\bcart\b|play(?:\s+\w+){0,4}\s+(?:the\s+)?(?:oldest|latest|newest|most recent)|upload)\b"#
}
