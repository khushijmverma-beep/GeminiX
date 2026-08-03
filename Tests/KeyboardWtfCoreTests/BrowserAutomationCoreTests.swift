import XCTest
@testable import KeyboardWtfCore

final class BrowserAutomationCoreTests: XCTestCase {
    func testClassifierRoutesSimpleOpenToFastPath() {
        let classifier = BrowserAutomationTaskClassifier()
        let result = classifier.classify("Open YouTube")
        XCTAssertEqual(result.decision, .simpleTool)
    }

    func testClassifierRoutesCartAndOldestVideoToAutomation() {
        let classifier = BrowserAutomationTaskClassifier()
        let cart = classifier.classify("Add the Logitech MX Master 4 to my cart")
        XCTAssertEqual(cart.decision, .browserAutomation, cart.reason)
        let oldest = classifier.classify("Play MrBeast's oldest video")
        XCTAssertEqual(oldest.decision, .browserAutomation, oldest.reason)
        let click = classifier.classify("Click the Preview button on this page")
        XCTAssertEqual(click.decision, .browserAutomation, click.reason)
    }

    func testSafetyBlocksUnrequestedSubmit() {
        let policy = BrowserAutomationSafetyPolicy()
        var action = BrowserPlannerAction()
        action.type = "click"
        action.targetName = "Submit application"
        let decision = policy.evaluateAction(request: "Fill the form but do not submit", action: action)
        XCTAssertFalse(decision.mayStart)
        XCTAssertTrue(decision.pauseBeforeSensitiveStep)
    }

    func testVerifierRejectsNoopClick() {
        let verifier = BrowserAutomationVerifier()
        var action = BrowserPlannerAction()
        action.type = "click"
        var receipt = BrowserActionReceipt()
        receipt.ok = true
        receipt.action = "click"
        receipt.noVisibleChange = true
        let result = verifier.verifyAction(action: action, receipt: receipt)
        XCTAssertFalse(result.verified)
    }

    func testVerifierAcceptsYouTubeWatchEvidence() {
        let verifier = BrowserAutomationVerifier()
        var page = BrowserPageSnapshot()
        page.url = "https://www.youtube.com/watch?v=abc123"
        page.title = "Sample Video - MrBeast"
        page.pageText = "MrBeast"
        var receipt = BrowserActionReceipt()
        receipt.ok = true
        receipt.action = "click"
        receipt.targetName = "Oldest"
        receipt.noVisibleChange = false
        let decision = BrowserPlannerDecision()
        let result = verifier.verifyTerminal(
            request: "Play MrBeast oldest video",
            decision: decision,
            page: page,
            receipts: [receipt]
        )
        XCTAssertTrue(result.verified)
    }

    func testRankerPrefersExactSmallControl() {
        let ranker = BrowserSemanticControlRanker()
        let exact = BrowserControl(id: "1", role: "button", text: "Oldest", accessibleName: "Oldest", enabled: true, visible: true, bounds: BrowserRectangle(x: 0, y: 0, width: 80, height: 24), safeActions: ["click"])
        let noisy = BrowserControl(id: "2", role: "button", text: "Search filters", accessibleName: "Filters", enabled: true, visible: true, bounds: BrowserRectangle(x: 0, y: 0, width: 400, height: 300), safeActions: ["click"])
        let ranked = ranker.rank(goal: "click Oldest", controls: [noisy, exact])
        XCTAssertEqual(ranked.first?.id, "1")
    }

    func testHelperStatusErrorDetectsVersionMismatch() {
        let error = BrowserHelperBridge.resolveStatusError(
            serviceWorkerVersion: "2.1.17",
            contentScriptVersion: "2.1.18",
            activeUrl: "https://example.com",
            helperError: ""
        )
        XCTAssertTrue(error.contains("service worker version mismatch"))
    }

    func testNoProgressFingerprintChangesWithPageState() {
        var page = BrowserPageSnapshot()
        page.tabId = 7
        page.fingerprint = "a"
        var action = BrowserPlannerAction()
        action.type = "click"
        action.targetId = "x"
        let first = BrowserAutomationVerifier.actionFingerprint(action: action, page: page)
        page.fingerprint = "b"
        let second = BrowserAutomationVerifier.actionFingerprint(action: action, page: page)
        XCTAssertNotEqual(first, second)
    }

    func testTimerLifecyclePauseResumeCancel() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let timers = JarvisTimerService(persistenceDirectory: directory)
        let started = timers.start(duration: 30, name: "Focus")
        XCTAssertEqual(started.state, .running)
        XCTAssertNotNil(timers.pause(name: "Focus"))
        XCTAssertEqual(timers.snapshot(name: "Focus")?.state, .paused)
        XCTAssertNotNil(timers.resume(name: "Focus"))
        XCTAssertEqual(timers.snapshot(name: "Focus")?.state, .running)
        XCTAssertEqual(timers.cancel(name: "Focus"), 1)
        XCTAssertTrue(timers.all().isEmpty)
    }

    func testToolRegistryIncludesBrowserAndTimerTools() {
        let names = Set(DefaultToolRegistry().schemas().map(\.name))
        XCTAssertTrue(names.contains(.browserAutomate))
        XCTAssertTrue(names.contains(.browserActivateTab))
        XCTAssertTrue(names.contains(.setTimer))
        XCTAssertTrue(names.contains(.timerStatus))
    }

    func testOpenURLStillNormalizesBareDomains() {
        XCTAssertEqual(MacActionExecutor.normalizedHTTPURL(from: "youtube.com")?.absoluteString, "https://youtube.com")
    }
}
