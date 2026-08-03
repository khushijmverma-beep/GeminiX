import Foundation

public final class BrowserSemanticControlRanker: Sendable {
    public init() {}

    public func rank(goal: String, controls: [BrowserControl], limit: Int = 120) -> [BrowserControl] {
        let terms = Self.terms(goal)
        return controls
            .filter { $0.visible && $0.enabled }
            .map { ($0, Self.score($0, terms: terms)) }
            .sorted {
                if $0.1 != $1.1 { return $0.1 > $1.1 }
                let a = Self.area($0.0)
                let b = Self.area($1.0)
                if a != b { return a < b }
                return $0.0.id < $1.0.id
            }
            .prefix(max(1, limit))
            .map(\.0)
    }

    static func score(_ control: BrowserControl, terms: [String]) -> Int {
        let name = normalize(control.accessibleName)
        let text = normalize(control.text)
        let label = normalize(control.nearbyLabel)
        let placeholder = normalize(control.placeholder)
        let title = normalize(control.title)
        let role = normalize(control.role)
        var score = control.visible && control.enabled ? 5 : -500

        for term in terms {
            if name == term || text == term || label == term {
                score += 90
            } else {
                if name.contains(term) { score += 42 }
                if text.contains(term) { score += 36 }
                if label.contains(term) { score += 30 }
                if placeholder.contains(term) { score += 28 }
                if title.contains(term) { score += 24 }
            }
        }

        if control.editable && terms.contains(where: { ["search", "fill", "type", "message", "input", "field"].contains($0) }) {
            score += 32
        }
        if ["button", "tab", "link", "textbox", "combobox", "checkbox", "radio", "option", "menuitem"].contains(role) {
            score += 12
        }
        if control.selected || control.checked {
            score += terms.contains(where: { ["selected", "checked", "active"].contains($0) }) ? 20 : 2
        }

        let area = Self.area(control)
        if area > 180_000 { score -= 40 }
        else if area > 0 && area < 70_000 { score += 5 }
        return score
    }

    private static func terms(_ goal: String) -> [String] {
        let normalized = normalize(goal)
        let words = normalized.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count > 2 && !stopWords.contains($0) }
        var phrases = words
        if words.count > 1 {
            for index in 0..<(words.count - 1) {
                phrases.append("\(words[index]) \(words[index + 1])")
            }
        }
        return Array(Set(phrases))
    }

    private static func area(_ control: BrowserControl) -> Double {
        max(0, control.bounds.width) * max(0, control.bounds.height)
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let stopWords: Set<String> = [
        "the", "this", "that", "with", "from", "into", "then", "page", "website",
        "browser", "please", "current", "open", "click", "select", "choose"
    ]
}
