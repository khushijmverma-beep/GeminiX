import Foundation

public enum BrowserAutomationDecision: String, Codable, Sendable {
    case simpleTool
    case browserAutomation
    case askUser
}

public enum BrowserTaskState: String, Codable, Sendable {
    case queued, planning, readingPage, waitingForPage, analyzingImage, executing, verifying
    case paused, needsUserAction
    case completed, completedWithNote, partial, blocked, cancelling, cancelled, failed
}

public enum BrowserAutomationOutcome: String, Codable, Sendable {
    case completed, completedWithNote, partial, needsUserAction, blocked, cancelled, failed
}

public struct BrowserClassification: Equatable, Sendable {
    public let decision: BrowserAutomationDecision
    public let reason: String
    public let refersToCurrentPage: Bool
}

public struct BrowserAutomationStartResult: Equatable, Sendable {
    public let started: Bool
    public let needsClarification: Bool
    public let taskId: String
    public let message: String
    public let routingReason: String

    public init(started: Bool = false, needsClarification: Bool = false, taskId: String = "", message: String = "", routingReason: String = "") {
        self.started = started
        self.needsClarification = needsClarification
        self.taskId = taskId
        self.message = message
        self.routingReason = routingReason
    }
}

public struct BrowserAutomationSnapshot: Equatable, Sendable {
    public var taskId: String = ""
    public var request: String = ""
    public var state: BrowserTaskState = .queued
    public var currentAction: String = ""
    public var currentDomain: String = ""
    public var currentTabTitle: String = ""
    public var windowId: Int?
    public var tabId: Int?
    public var controlledTabIds: [Int] = []
    public var startedAt: Date = Date()
    public var updatedAt: Date = Date()
    public var canPause: Bool = false
    public var canResume: Bool = false
    public var canCancel: Bool = false
    public var visionRecovery: Bool = false
    public var lastError: String = ""
    public var outcome: BrowserAutomationOutcome?
    public var resultSummary: String = ""

    public init(
        taskId: String = "",
        request: String = "",
        state: BrowserTaskState = .queued,
        currentAction: String = "",
        currentDomain: String = "",
        currentTabTitle: String = "",
        windowId: Int? = nil,
        tabId: Int? = nil,
        controlledTabIds: [Int] = [],
        startedAt: Date = Date(),
        updatedAt: Date = Date(),
        canPause: Bool = false,
        canResume: Bool = false,
        canCancel: Bool = false,
        visionRecovery: Bool = false,
        lastError: String = "",
        outcome: BrowserAutomationOutcome? = nil,
        resultSummary: String = ""
    ) {
        self.taskId = taskId
        self.request = request
        self.state = state
        self.currentAction = currentAction
        self.currentDomain = currentDomain
        self.currentTabTitle = currentTabTitle
        self.windowId = windowId
        self.tabId = tabId
        self.controlledTabIds = controlledTabIds
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.canPause = canPause
        self.canResume = canResume
        self.canCancel = canCancel
        self.visionRecovery = visionRecovery
        self.lastError = lastError
        self.outcome = outcome
        self.resultSummary = resultSummary
    }
}

public struct BrowserHelperStatus: Equatable, Sendable {
    public var nativeHostRegistered: Bool = false
    public var connected: Bool = false
    public var commandChannelReady: Bool = false
    public var activeTabFresh: Bool = false
    public var expectedVersion: String = BrowserHelperProtocol.version
    public var serviceWorkerVersion: String = ""
    public var contentScriptVersion: String = ""
    public var extensionId: String = ""
    public var sessionId: String = ""
    public var windowId: Int?
    public var tabId: Int?
    public var activeUrl: String = ""
    public var activeTitle: String = ""
    public var graphVersion: Int64 = 0
    public var domEpoch: String = ""
    public var controlCount: Int = 0
    public var lastHeartbeatAt: Date?
    public var lastError: String = ""
}

public struct BrowserRectangle: Codable, Equatable, Sendable {
    public var x: Double = 0
    public var y: Double = 0
    public var width: Double = 0
    public var height: Double = 0
}

public struct BrowserControl: Codable, Equatable, Sendable, Identifiable {
    public var id: String = ""
    public var role: String = ""
    public var text: String = ""
    public var accessibleName: String = ""
    public var ariaLabel: String = ""
    public var title: String = ""
    public var placeholder: String = ""
    public var inputType: String = ""
    public var value: String = ""
    public var nearbyLabel: String = ""
    public var enabled: Bool = false
    public var selected: Bool = false
    public var checked: Bool = false
    public var editable: Bool = false
    public var visible: Bool = false
    public var frameId: Int = 0
    public var bounds: BrowserRectangle = BrowserRectangle()
    public var safeActions: [String] = []
}

public struct BrowserPageSnapshot: Codable, Equatable, Sendable {
    public var taskId: String = ""
    public var windowId: Int = 0
    public var tabId: Int = 0
    public var url: String = ""
    public var title: String = ""
    public var graphVersion: Int64 = 0
    public var domEpoch: String = ""
    public var fingerprint: String = ""
    public var pageText: String = ""
    public var selectedText: String = ""
    public var activeEditable: Bool = false
    public var activeEditorId: String = ""
    public var activeEditorRole: String = ""
    public var activeEditorName: String = ""
    public var controls: [BrowserControl] = []
}

public struct BrowserActionRequest: Codable, Equatable, Sendable {
    public var commandId: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    public var taskId: String = ""
    public var type: String = ""
    public var windowId: Int?
    public var tabId: Int?
    public var graphVersion: Int64?
    public var domEpoch: String = ""
    public var controlId: String = ""
    public var targetRole: String = ""
    public var targetName: String = ""
    public var text: String = ""
    public var url: String = ""
    public var key: String = ""
    public var option: String = ""
    public var replace: Bool = false
    public var captureBeforeAction: Bool = false

    enum CodingKeys: String, CodingKey {
        case commandId, taskId, type, windowId, tabId, graphVersion, domEpoch
        case controlId, targetRole, targetName, text, url, key, option, replace, captureBeforeAction
    }
}

public struct BrowserActionReceipt: Codable, Equatable, Sendable {
    public var commandId: String = ""
    public var taskId: String = ""
    public var ok: Bool = false
    public var cancelled: Bool = false
    public var stale: Bool = false
    public var noVisibleChange: Bool = false
    public var error: String = ""
    public var action: String = ""
    public var targetId: String = ""
    public var targetRole: String = ""
    public var targetName: String = ""
    public var beforeUrl: String = ""
    public var afterUrl: String = ""
    public var beforeFingerprint: String = ""
    public var afterFingerprint: String = ""
    public var valueMatches: Bool = false
    public var selectedChanged: Bool = false
    public var checkedChanged: Bool = false
    public var navigation: Bool = false
    public var nativeInputUsed: Bool = false
    public var windowId: Int?
    public var tabId: Int?
    public var graphVersion: Int64 = 0
    public var domEpoch: String = ""
    public var targetBounds: BrowserRectangle = BrowserRectangle()
    public var screenshotDataUrl: String = ""
}

public struct BrowserPlannerAction: Codable, Equatable, Sendable {
    public var type: String = ""
    public var targetId: String = ""
    public var targetRole: String = ""
    public var targetName: String = ""
    public var text: String = ""
    public var url: String = ""
    public var key: String = ""
    public var option: String = ""
    public var replace: Bool = false
    public var submitAfter: Bool = false
    public var captureBeforeAction: Bool = false
}

public struct BrowserPlannerDecision: Codable, Equatable, Sendable {
    public var evaluation: String = ""
    public var nextGoal: String = ""
    public var action: BrowserPlannerAction = BrowserPlannerAction()
    public var done: Bool = false
    public var resultSummary: String = ""
    public var completionKind: String = ""
    public var completionValue: String = ""
    public var needsUserAction: Bool = false
    public var userAction: String = ""
    public var confidence: Double = 0
}

public struct BrowserVerificationResult: Equatable, Sendable {
    public let verified: Bool
    public let partial: Bool
    public let evidence: String
    public let error: String

    public static func passed(_ evidence: String) -> BrowserVerificationResult {
        BrowserVerificationResult(verified: true, partial: false, evidence: evidence, error: "")
    }

    public static func progressed(_ evidence: String) -> BrowserVerificationResult {
        BrowserVerificationResult(verified: false, partial: true, evidence: evidence, error: "")
    }

    public static func failed(_ error: String) -> BrowserVerificationResult {
        BrowserVerificationResult(verified: false, partial: false, evidence: "", error: error)
    }
}

public struct BrowserAutomationSafetyDecision: Equatable, Sendable {
    public let mayStart: Bool
    public let pauseBeforeSensitiveStep: Bool
    public let finalSubmitExplicitlyRequested: Bool
    public let reason: String
}

public enum BrowserHelperProtocol {
    public static let version = "2.1.18"
    public static let extensionId = "gfndpohemndahmmeealkdobepjacblnf"
    public static let nativeHostName = "wtf.keyboard.browser"
    public static let socketName = "browser-bridge.v2.sock"
    public static let maxMessageBytes = 32 * 1024 * 1024

    public static var supportDirectory: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("keyboard.wtf", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    public static var socketPath: String {
        supportDirectory.appendingPathComponent(socketName).path
    }

    public static var chromeNativeMessagingHostsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts", isDirectory: true)
    }

    public static var chromeNativeHostManifestURL: URL {
        chromeNativeMessagingHostsDirectory.appendingPathComponent("\(nativeHostName).json")
    }

    public static var bundledExtensionDirectory: URL? {
        if let resource = Bundle.main.resourceURL?.appendingPathComponent("orisis-chrome-helper", isDirectory: true),
           FileManager.default.fileExists(atPath: resource.path) {
            return resource
        }
        let repo = URL(fileURLWithPath: #file)
            .deletingLastPathComponent() // BrowserAutomation
            .deletingLastPathComponent() // KeyboardWtfCore
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Extensions/orisis-chrome-helper", isDirectory: true)
        if FileManager.default.fileExists(atPath: repo.path) { return repo }
        return nil
    }
}

enum BrowserJSON {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        return decoder
    }()

    static func truncate(_ value: String, _ limit: Int) -> String {
        guard value.count > limit else { return value }
        return String(value.prefix(limit))
    }

    static func encodeString<T: Encodable>(_ value: T) -> String {
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
