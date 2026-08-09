import Foundation
import os

public struct SystemClock: Clock { public init() {} ; public func now() -> Date { Date() } }

public final class RedactingLogger: Logger {
    private let logger = os.Logger(subsystem: "com.yourname.keyboardwtf", category: "app")
    private let patterns = ["sk-[A-Za-z0-9_-]{10,}", "Bearer\\s+[A-Za-z0-9._-]+"]
    public init() {}
    public func info(_ event: String, metadata: [String: String] = [:]) { emit(.info, event, metadata) }
    public func error(_ event: String, metadata: [String: String] = [:]) { emit(.error, event, metadata) }
    private func emit(_ level: OSLogType, _ event: String, _ metadata: [String: String]) {
        let line = redact(([event] + metadata.map { "\($0.key)=\($0.value)" }).joined(separator: " "))
        logger.log(level: level, "\(line, privacy: .public)")
    }
    public func redact(_ value: String) -> String {
        patterns.reduce(value) { partial, pattern in
            (try? NSRegularExpression(pattern: pattern)).map { regex in
                regex.stringByReplacingMatches(in: partial, range: NSRange(partial.startIndex..., in: partial), withTemplate: "[REDACTED]")
            } ?? partial
        }
    }
}

public extension String {
    var compactWhitespace: String { split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
}

/// Argument helpers shared by spoken confirmations and in-progress status lines.
public enum ToolCallLabels {
    public static func appNames(from call: ToolCall) -> [String] {
        stringValues(from: call, keys: ["name", "names"])
    }

    public static func joinNames(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default:
            let head = names.dropLast().joined(separator: ", ")
            return "\(head), and \(names.last!)"
        }
    }

    public static func stringValue(from call: ToolCall, keys: [String]) -> String? {
        stringValues(from: call, keys: keys).first
    }

    private static func stringValues(from call: ToolCall, keys: [String]) -> [String] {
        guard let data = call.argumentsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        var values: [String] = []
        for key in keys {
            if let name = object[key] as? String {
                let parts = name
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                values.append(contentsOf: parts)
            }
        }
        return values
    }
}

/// Short audible line Orisis must speak after a tool turn so the user knows the command was heard.
public enum SpokenTaskConfirmation {
    public static func phrase(for calls: [ToolCall]) -> String {
        let openCalls = calls.filter { [.openApp, .openApps, .focusApp].contains($0.name) }
        if !openCalls.isEmpty {
            let names = openCalls.flatMap(ToolCallLabels.appNames(from:))
            let label = ToolCallLabels.joinNames(names)
            return label.isEmpty ? "Sure, doing that for you now." : "Sure, opening \(label) for you now."
        }
        let playCalls = calls.filter { [.playMedia, .playSpotifyPlaylist].contains($0.name) }
        if !playCalls.isEmpty {
            return "Sure, doing that for you now."
        }
        if calls.contains(where: { [.openURL, .webSearch].contains($0.name) }) {
            return "Sure, doing that for you now."
        }
        return "Sure, doing that for you now."
    }
}

/// Overlay status while Orisis is acting on a tool call ("Opening up Spotify").
public enum TaskProgressPhrase {
    public static func phrase(for calls: [ToolCall]) -> String {
        guard let call = calls.first else { return "Working on it…" }
        if calls.count > 1 {
            let openNames = calls.filter { [.openApp, .openApps, .focusApp].contains($0.name) }.flatMap(ToolCallLabels.appNames(from:))
            if !openNames.isEmpty {
                let label = ToolCallLabels.joinNames(openNames)
                return label.isEmpty ? "Opening up…" : "Opening up \(label)"
            }
        }
        return phrase(for: call)
    }

    public static func phrase(for call: ToolCall) -> String {
        switch call.name {
        case .openApp, .openApps, .focusApp:
            let label = ToolCallLabels.joinNames(ToolCallLabels.appNames(from: call))
            return label.isEmpty ? "Opening up…" : "Opening up \(label)"
        case .closeApp:
            let label = ToolCallLabels.joinNames(ToolCallLabels.appNames(from: call))
            return label.isEmpty ? "Closing app…" : "Closing \(label)"
        case .openURL:
            let target = ToolCallLabels.stringValue(from: call, keys: ["url"]) ?? "that site"
            return "Opening up \(shortURL(target))"
        case .webSearch:
            let query = ToolCallLabels.stringValue(from: call, keys: ["query"]) ?? "that"
            return "Searching for \(query)"
        case .playMedia, .playSpotifyPlaylist:
            return "Playing it…"
        case .takeScreenshot:
            return "Taking a screenshot…"
        case .inspectScreen:
            return "Scanning your screen…"
        case .clickScreen:
            let target = ToolCallLabels.stringValue(from: call, keys: ["target"]) ?? "that"
            return "Scanning and clicking \(target)"
        case .composeEmail:
            return "Drafting your email…"
        case .sendEmail:
            return "Sending the email…"
        case .typeText:
            return "Typing…"
        case .browserAutomate:
            return "Working in Chrome…"
        case .browserActivateTab:
            return "Switching tabs…"
        case .setTimer:
            return "Setting a timer…"
        case .setVolume:
            return "Changing volume…"
        case .mute:
            return "Muting…"
        case .unmute:
            return "Unmuting…"
        case .lockMac:
            return "Locking your Mac…"
        case .sleepMac:
            return "Putting your Mac to sleep…"
        case .restartMac:
            return "Restarting…"
        case .shutDownMac:
            return "Shutting down…"
        default:
            return "Working on it…"
        }
    }

    /// Best-effort status from the user's spoken request before tools arrive.
    public static func phrase(fromUserRequest text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("spotify") && (lower.contains("open") || lower.contains("launch") || lower.contains("start")) {
            return "Opening up Spotify"
        }
        if lower.contains("chrome") && (lower.contains("open") || lower.contains("launch")) {
            return "Opening up Chrome"
        }
        if lower.contains("click") || lower.contains("tap") || lower.contains("press") {
            return "Scanning and clicking…"
        }
        if lower.contains("scan") || lower.contains("look at") || lower.contains("on my screen") || lower.contains("on the screen") || lower.contains("what's on") || lower.contains("what is on") {
            return "Scanning your screen…"
        }
        if lower.contains("search") || lower.contains("google") || lower.contains("look up") || lower.contains("youtube") {
            return "Searching…"
        }
        if lower.contains("play") && (lower.contains("music") || lower.contains("spotify") || lower.contains("song")) {
            return "Playing it…"
        }
        if lower.contains("open") || lower.contains("launch") {
            return "Opening up…"
        }
        return "Sure, doing that for you now…"
    }

    public static func looksLikeTaskRequest(_ text: String) -> Bool {
        let lower = text.lowercased()
        let verbs = ["open", "launch", "play", "search", "google", "close", "click", "tap", "press", "scan", "type", "send", "set", "mute", "unmute", "screenshot", "timer", "look at", "screen"]
        return verbs.contains { lower.contains($0) }
    }

    private static func shortURL(_ raw: String) -> String {
        if let url = URL(string: raw), let host = url.host, !host.isEmpty {
            return host.replacingOccurrences(of: "www.", with: "")
        }
        return raw
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "www.", with: "")
            .split(separator: "/")
            .first
            .map(String.init) ?? raw
    }
}

/// Stable keys used to suppress Gemini repeating the same side-effecting tool.
public enum ToolDeduping {
    public static let repeatWindow: TimeInterval = 60

    public static func isRepeatSensitive(_ name: ToolName) -> Bool {
        switch name {
        case .openApp, .openApps, .focusApp, .playMedia, .playSpotifyPlaylist, .openURL, .webSearch:
            return true
        default:
            return false
        }
    }

    /// One or more semantic keys for a call. `open_apps` expands to one key per app
    /// so a later `open_app` for Spotify is treated as a duplicate.
    public static func keys(for call: ToolCall) -> [String] {
        switch call.name {
        case .openApp, .focusApp:
            let names = ToolCallLabels.appNames(from: call).map { normalize($0) }.filter { !$0.isEmpty }
            return names.isEmpty ? ["open:\(normalize(call.argumentsJSON))"] : names.map { "open:\($0)" }
        case .openApps:
            let names = ToolCallLabels.appNames(from: call).map { normalize($0) }.filter { !$0.isEmpty }
            return names.isEmpty ? ["open:\(normalize(call.argumentsJSON))"] : names.map { "open:\($0)" }
        case .playMedia:
            return ["play:media"]
        case .playSpotifyPlaylist:
            let reference = ToolCallLabels.stringValue(from: call, keys: ["reference", "uri", "url"]) ?? call.argumentsJSON
            return ["play:\(normalize(reference))"]
        case .openURL:
            let url = ToolCallLabels.stringValue(from: call, keys: ["url"]) ?? call.argumentsJSON
            return ["url:\(normalize(url))"]
        case .webSearch:
            let query = ToolCallLabels.stringValue(from: call, keys: ["query"]) ?? call.argumentsJSON
            return ["search:\(normalize(query))"]
        default:
            return ["\(call.name.rawValue):\(normalize(call.argumentsJSON))"]
        }
    }

    public static func normalize(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "www.", with: "")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}

/// Blocks tools that are not grounded in what the user actually said — ambient
/// TV/music/noise often becomes a hallucinated timer, search, or click.
public enum SpokenIntentGate {
    public static func allows(_ call: ToolCall, userTranscript: String) -> Bool {
        let text = normalize(userTranscript)
        // Soft tools never change the Mac; allow even on weak transcripts.
        if isSoftTool(call.name) { return true }
        // Side effects require a real spoken request, not a single mumbled token.
        guard isGroundableUtterance(text) else { return false }

        switch call.name {
        case .setTimer:
            return containsAny(text, ["timer", "countdown", "alarm"])
                || ((containsAny(text, ["minute", "minutes", "second", "seconds", "hour", "hours"]))
                    && containsAny(text, ["set", "start", "begin", "give", "make"]))
        case .pauseTimer, .resumeTimer, .cancelTimer, .timerStatus:
            return containsAny(text, ["timer", "countdown", "alarm", "pause", "resume", "cancel", "how long", "time left"])
        case .webSearch:
            if isHallucinatedSearchQuery(ToolCallLabels.stringValue(from: call, keys: ["query"]) ?? "") { return false }
            return containsAny(text, [
                "search", "google", "look up", "lookup", "find", "youtube", "wiki",
                "what is", "what's", "who is", "who's", "how do", "how to", "weather",
                "show me", "tell me about"
            ])
        case .openURL:
            if isHallucinatedSearchQuery(ToolCallLabels.stringValue(from: call, keys: ["url", "query"]) ?? "") { return false }
            return containsAny(text, [
                "open", "go to", "navigate", "visit", "take me", "launch",
                "search", "google", "youtube", "http", ".com", ".org", ".net"
            ])
        case .openApp, .openApps, .focusApp:
            return containsAny(text, ["open", "launch", "start", "bring up", "switch to", "focus", "show"])
                || appNameMentioned(call, in: text)
        case .closeApp, .closeAllTabs:
            return containsAny(text, ["close", "quit", "exit", "kill", "dismiss"])
        case .playMedia, .playSpotifyPlaylist:
            return containsAny(text, ["play", "resume", "spotify", "music", "song", "playlist", "track"])
        case .typeText, .replaceSelectedText:
            return containsAny(text, ["type", "write", "paste", "dictate", "enter", "insert", "fill", "replace"])
        case .clickScreen:
            return containsAny(text, ["click", "tap", "press", "hit", "select", "choose"])
        case .inspectScreen, .takeScreenshot:
            return containsAny(text, [
                "screen", "screenshot", "look at", "scan", "what's on", "what is on",
                "read", "see", "visible", "desktop", "window"
            ])
        case .composeEmail, .sendEmail:
            return containsAny(text, ["email", "gmail", "mail", "draft", "send", "message"])
        case .browserAutomate, .browserActivateTab, .browserCancel, .browserPause, .browserResume:
            return containsAny(text, [
                "browser", "chrome", "tab", "click", "cart", "youtube", "google docs",
                "page", "website", "automate", "pause", "resume", "cancel"
            ])
        case .setVolume, .mute, .unmute:
            return containsAny(text, ["volume", "mute", "unmute", "louder", "quieter", "quiet"])
        case .lockMac, .sleepMac, .restartMac, .shutDownMac:
            return containsAny(text, ["lock", "sleep", "restart", "reboot", "shut down", "shutdown", "power off"])
        case .takeWebcamPhoto:
            return containsAny(text, ["photo", "picture", "camera", "webcam", "selfie"])
        default:
            // Remaining side-effect tools need at least a clear multi-word request.
            return text.split(separator: " ").count >= 3
        }
    }

    public static func isGroundableUtterance(_ text: String) -> Bool {
        let tokens = text.split(separator: " ").map(String.init).filter { token in
            token.count >= 2 && !filler.contains(token)
        }
        return tokens.count >= 2
    }

    public static func rejectedReceipt(for call: ToolCall) -> ActionReceipt {
        ActionReceipt(
            toolName: call.name,
            requestedTarget: "",
            success: false,
            verified: false,
            summary: "Skipped — ambient or unclear audio is not treated as a request. Stay silent; do not invent another task.",
            failureCategory: .validation
        )
    }

    private static let filler: Set<String> = [
        "uh", "um", "erm", "er", "hmm", "mm", "ah", "oh", "like", "yeah", "yep", "ok", "okay", "right"
    ]

    private static func isSoftTool(_ name: ToolName) -> Bool {
        switch name {
        case .getSelectedText, .copyText, .remember, .forget, .searchMemory, .listWorkflows, .listRunningApps, .listWindows, .getSystemStatus, .timerStatus:
            return true
        default:
            return false
        }
    }

    private static func isHallucinatedSearchQuery(_ raw: String) -> Bool {
        let query = normalize(raw)
        guard !query.isEmpty else { return false }
        return query.contains("user request")
            || query.contains("meaning of")
            || query.contains("transcri")
            || query.contains("ambient")
            || query.contains("unclear audio")
    }

    private static func appNameMentioned(_ call: ToolCall, in text: String) -> Bool {
        ToolCallLabels.appNames(from: call).contains { name in
            let needle = normalize(name)
            return !needle.isEmpty && text.contains(needle)
        }
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }

    private static func normalize(_ value: String) -> String {
        value
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: " ")
    }
}
