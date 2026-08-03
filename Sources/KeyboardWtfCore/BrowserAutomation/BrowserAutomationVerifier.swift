import Foundation

public final class BrowserAutomationVerifier: Sendable {
    public init() {}

    public func verifyAction(action: BrowserPlannerAction, receipt: BrowserActionReceipt) -> BrowserVerificationResult {
        guard receipt.ok else { return .failed(receipt.error.isEmpty ? "No action receipt was returned." : receipt.error) }

        switch action.type {
        case "navigate", "open_tab":
            if Self.isLikelyNavigationRegression(before: receipt.beforeUrl, after: receipt.afterUrl) {
                return .failed("The action navigated backward to a less specific state.")
            }
            if receipt.navigation || receipt.beforeUrl != receipt.afterUrl {
                return .passed("Navigation reached \(Self.safeDomain(receipt.afterUrl)).")
            }
            return .failed("The page URL did not change.")
        case "type":
            if receipt.valueMatches { return .passed("The live field value matches the requested text.") }
            if !receipt.noVisibleChange { return .progressed("The page reacted to text entry, but the value is not committed yet.") }
            return .failed("The live field value did not match after text entry.")
        case "paste":
            return receipt.valueMatches
                ? .passed("The destination contains the requested pasted text.")
                : .failed("The live field value did not match after paste.")
        case "select_option":
            return (receipt.selectedChanged || !receipt.noVisibleChange)
                ? .passed("The live option state changed.")
                : .failed("The option state did not change.")
        case "check", "uncheck":
            return receipt.checkedChanged
                ? .passed("The live checked state changed.")
                : .failed("The checked state did not change.")
        case "click", "press_key":
            if receipt.navigation || receipt.selectedChanged || receipt.checkedChanged || !receipt.noVisibleChange {
                return .passed("The page produced a live state change.")
            }
            return .failed("The action produced no visible page change.")
        case "focus", "scroll":
            return .passed("The helper acknowledged the live page action.")
        default:
            return .passed("The helper returned a successful action receipt.")
        }
    }

    public func verifyTerminal(
        request: String,
        decision: BrowserPlannerDecision,
        page: BrowserPageSnapshot,
        receipts: [BrowserActionReceipt]
    ) -> BrowserVerificationResult {
        let text = request.lowercased()

        if text.range(of: #"\b(oldest|latest|newest|most recent).*\b(video|youtube)\b|\bplay\b.*\bvideo\b"#, options: .regularExpression) != nil {
            let watchPage = (URL(string: page.url).map { $0.host?.localizedCaseInsensitiveContains("youtube.com") == true && $0.path == "/watch" && page.url.contains("v=") }) ?? false
            guard watchPage else { return .failed("The controlled tab is not on a verified YouTube watch page.") }
            if text.contains("oldest"),
               !receipts.contains(where: { $0.ok && $0.action == "click" && $0.targetName.localizedCaseInsensitiveContains("oldest") && !$0.noVisibleChange }) {
                return .failed("No current-task receipt proves that the visible Oldest control was activated.")
            }
            return .passed("The requested YouTube ordering was used and a matching watch page is open.")
        }

        if text.range(of: #"\badd\b.+\bto (?:my |the )?cart\b"#, options: .regularExpression) != nil {
            let addReceipt = receipts.last(where: { $0.ok && $0.action == "click" && $0.targetName.localizedCaseInsensitiveContains("cart") })
            let cartState = page.pageText.localizedCaseInsensitiveContains("added to cart")
                || page.pageText.range(of: #"\bcart\s*\(\s*[1-9]\d*\s*\)"#, options: .regularExpression) != nil
            if let addReceipt, cartState || !addReceipt.noVisibleChange {
                return .passed("The intended Add to Cart action changed the live page/cart state.")
            }
            return .failed("The intended product and changed cart state could not both be verified.")
        }

        if text.range(of: #"\b(fill|answer)\b.*\b(form|fields|quiz)\b"#, options: .regularExpression) != nil {
            let typed = receipts.filter { $0.action == "type" || $0.action == "paste" }
            let selected = receipts.filter { ["click", "select_option", "check"].contains($0.action) && $0.ok && ($0.selectedChanged || $0.checkedChanged) }
            if typed.count + selected.count > 0, typed.allSatisfy(\.valueMatches) {
                return .passed("Verified \(typed.count) filled fields and \(selected.count) selections; Submit was not used.")
            }
            return .failed("No verified form field changes were recorded.")
        }

        if text.range(of: #"\b(paste|insert|type|write|place|put)\b"#, options: .regularExpression) != nil,
           text.range(of: #"\b(google docs|document|docs|doc|editor|textbox|text area)\b"#, options: .regularExpression) != nil {
            if receipts.contains(where: { $0.ok && ($0.action == "paste" || $0.action == "type") && $0.valueMatches }) {
                return .passed("The destination editor contains the requested text.")
            }
            return .failed("The requested text was not verified in the destination editor.")
        }

        if text.range(of: #"\b(summari[sz]e|what is on|read|extract|inspect|report)\b"#, options: .regularExpression) != nil {
            if !decision.resultSummary.isEmpty && !page.pageText.isEmpty {
                return .passed("Result is grounded in a live page snapshot (\(page.pageText.count) characters observed).")
            }
            return .failed("A grounded page summary was not produced.")
        }

        if let lastChange = receipts.last(where: { $0.ok && !$0.noVisibleChange }) {
            return .passed("The requested live page state change was independently observed (\(lastChange.action)).")
        }
        return .failed("No current-task evidence proves the requested outcome.")
    }

    static func isLikelyNavigationRegression(before: String, after: String) -> Bool {
        guard let beforeURL = URL(string: before), let afterURL = URL(string: after),
              beforeURL.host?.localizedCaseInsensitiveCompare(afterURL.host ?? "") == .orderedSame else {
            return false
        }
        let beforeParts = beforeURL.path.split(separator: "/").count
        let afterParts = afterURL.path.split(separator: "/").count
        return afterParts + 1 < beforeParts && afterURL.query == nil && beforeURL.query != nil
    }

    static func safeDomain(_ url: String) -> String {
        URL(string: url)?.host ?? "page"
    }

    // Loop / no-progress helpers shared with the coordinator.
    public static func actionFingerprint(action: BrowserPlannerAction, page: BrowserPageSnapshot) -> String {
        "\(page.tabId)|\(page.fingerprint)|\(action.type)|\(action.targetId)|\(action.targetName)|\(action.text)|\(action.url)|\(action.option)|\(action.key)"
    }

    public static func semanticFingerprint(action: BrowserPlannerAction) -> String {
        "\(action.type)|\(action.targetRole)|\(action.targetName.lowercased())|\(action.text.lowercased())|\(action.url.lowercased())|\(action.option.lowercased())|\(action.key.lowercased())"
    }
}
