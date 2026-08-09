import AppKit
import Foundation

public final class MacActionExecutor: ActionExecutor {
    private let apps: AppResolver
    private let delivery: TextDeliveryService
    private let selectedText: SelectedTextProvider
    private let clipboard: ClipboardService
    private let system: SystemActionService
    private let files: FileSearchService
    private let windows: WindowController
    private let screen: ScreenCaptureService
    private let screenClick: ScreenClickService
    private let camera: CameraCaptureService
    private let media: MediaPlaybackController
    private let screenAnalyzer: ScreenAnalyzer
    private let spotify: SpotifyPlaybackController
    private let memory: MemoryStore
    private let workflows: WorkflowStore
    private let browser: BrowserAutomationCoordinator?
    private let timers: JarvisTimerService?
    private let settings: SettingsStore?
    private let decoder = JSONDecoder()
    public init(
        apps: AppResolver,
        delivery: TextDeliveryService,
        selectedText: SelectedTextProvider,
        clipboard: ClipboardService,
        system: SystemActionService,
        files: FileSearchService,
        windows: WindowController,
        screen: ScreenCaptureService,
        memory: MemoryStore,
        workflows: WorkflowStore,
        spotify: SpotifyPlaybackController = MacSpotifyPlaybackController(),
        media: MediaPlaybackController = MacMediaPlaybackController(),
        screenAnalyzer: ScreenAnalyzer = UnavailableScreenAnalyzer(),
        screenClick: ScreenClickService = UnavailableScreenClickService(),
        camera: CameraCaptureService = MacCameraCaptureService(),
        browser: BrowserAutomationCoordinator? = nil,
        timers: JarvisTimerService? = nil,
        settings: SettingsStore? = nil
    ) {
        self.apps = apps; self.delivery = delivery; self.selectedText = selectedText; self.clipboard = clipboard
        self.system = system; self.files = files; self.windows = windows; self.screen = screen
        self.screenClick = screenClick; self.camera = camera; self.memory = memory; self.workflows = workflows
        self.spotify = spotify; self.media = media; self.screenAnalyzer = screenAnalyzer
        self.browser = browser; self.timers = timers; self.settings = settings
    }

    public func execute(_ call: ToolCall, confirmed: Bool) async -> ActionReceipt {
        switch call.name {
        case .openApp:
            guard let args = decode(NameArguments.self, call) else { return invalid(call) }
            return await openApplication(named: args.name)
        case .openApps:
            guard let args = decode(NamesArguments.self, call) else { return invalid(call) }
            let names = args.names.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !names.isEmpty else { return invalid(call) }
            var summaries = [String](); var allSucceeded = true
            for name in names {
                let receipt = await openApplication(named: name)
                allSucceeded = allSucceeded && receipt.success
                summaries.append(receipt.summary)
            }
            return ActionReceipt(toolName: call.name, requestedTarget: args.names, success: allSucceeded, verified: allSucceeded, summary: summaries.joined(separator: " "), failureCategory: allSucceeded ? .none : .unknown)
        case .focusApp:
            guard let args = decode(NameArguments.self, call) else { return invalid(call) }
            switch await apps.resolve(args.name) {
            case let .resolved(candidate): return await apps.focus(candidate)
            case let .ambiguous(candidates): return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "I found multiple matches: \(candidates.map(\.name).joined(separator: ", ")).", failureCategory: .ambiguous)
            case .notFound: return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "I could not find \(args.name).", failureCategory: .notFound)
            }
        case .closeApp:
            guard let args = decode(NameArguments.self, call) else { return invalid(call) }
            switch await apps.resolve(args.name) {
            case let .resolved(candidate): return await apps.quit(candidate)
            case let .ambiguous(candidates): return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "I found multiple matches: \(candidates.map(\.name).joined(separator: ", ")).", failureCategory: .ambiguous)
            case .notFound: return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "I could not find \(args.name).", failureCategory: .notFound)
            }
        case .openURL:
            guard let args = decode(URLArguments.self, call) else { return invalid(call) }
            guard let url = Self.normalizedHTTPURL(from: args.url) else { return ActionReceipt(toolName: call.name, requestedTarget: args.url, success: false, verified: false, summary: "Only secure web URLs can be opened.", failureCategory: .validation) }
            let success = NSWorkspace.shared.open(url)
            return ActionReceipt(toolName: call.name, requestedTarget: args.url, resolvedTarget: url.absoluteString, success: success, verified: success, summary: success ? "Opened URL." : "Could not open that URL.", failureCategory: success ? .none : .unknown)
        case .webSearch:
            guard let args = decode(SearchArguments.self, call), !args.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return invalid(call) }
            let encoded = args.query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            guard let url = URL(string: "https://www.google.com/search?q=\(encoded)") else { return invalid(call) }
            let success = NSWorkspace.shared.open(url)
            return ActionReceipt(toolName: call.name, requestedTarget: args.query, resolvedTarget: url.absoluteString, success: success, verified: success, summary: success ? "Opened web search for \(args.query)." : "Could not open that search.", failureCategory: success ? .none : .unknown)
        case .playMedia:
            return await media.play()
        case .typeText:
            guard let args = decode(TextArguments.self, call) else { return invalid(call) }
            let receipt = await delivery.deliver(args.text, mode: .typeIntoFocusedApp)
            return ActionReceipt(toolName: .typeText, requestedTarget: "focused app", success: receipt.success, verified: receipt.verified, summary: receipt.summary, failureCategory: receipt.failureCategory, permissionBlocked: receipt.permissionBlocked)
        case .copyText:
            guard let args = decode(TextArguments.self, call) else { return invalid(call) }
            clipboard.writeString(args.text); return ActionReceipt(toolName: .copyText, requestedTarget: "clipboard", success: true, verified: true, summary: "Copied text to the clipboard.")
        case .playSpotifyPlaylist:
            guard let args = decode(PlaylistArguments.self, call) else { return invalid(call) }
            return await spotify.playPlaylist(reference: args.reference)
        case .getSelectedText:
            let context = await selectedText.capture(); return ActionReceipt(toolName: .getSelectedText, requestedTarget: "selected text", success: !context.text.isEmpty, verified: context.method == .accessibility, summary: context.text.isEmpty ? "No selected text is available." : "Selected text: \(context.text)", failureCategory: context.text.isEmpty ? .notFound : .none)
        case .listRunningApps:
            let names = NSWorkspace.shared.runningApplications.compactMap(\.localizedName).sorted()
            return ActionReceipt(toolName: call.name, requestedTarget: "running apps", success: true, verified: true, summary: names.prefix(20).joined(separator: ", "))
        case .listWindows:
            let result = await windows.listWindows()
            return ActionReceipt(toolName: call.name, requestedTarget: "windows", success: true, verified: true, summary: result.prefix(8).joined(separator: " • "))
        case .focusWindow:
            guard let args = decode(TitleArguments.self, call) else { return invalid(call) }
            return await windows.focusWindow(matching: args.title)
        case .minimiseWindow:
            guard let args = decode(TitleArguments.self, call) else { return invalid(call) }
            return await windows.minimiseWindow(matching: args.title)
        case .maximiseWindow:
            guard let args = decode(TitleArguments.self, call) else { return invalid(call) }
            return await windows.maximiseWindow(matching: args.title)
        case .closeWindow:
            guard let args = decode(TitleArguments.self, call) else { return invalid(call) }
            return await windows.closeWindow(matching: args.title)
        case .closeAllTabs:
            guard let args = decode(CloseTabsArguments.self, call) else { return invalid(call) }
            return closeAllBrowserTabs(in: args.browser)
        case .takeScreenshot:
            do {
                let url = try await screen.screenshot()
                return ActionReceipt(toolName: call.name, requestedTarget: "screen", resolvedTarget: url.path, success: true, verified: FileManager.default.fileExists(atPath: url.path), summary: "Saved a screenshot to \(url.lastPathComponent).")
            } catch AppError.permission {
                return ActionReceipt(toolName: call.name, requestedTarget: "screen", success: false, verified: false, summary: "Screen Recording permission is required before taking a screenshot.", failureCategory: .permission, permissionBlocked: true)
            } catch {
                return ActionReceipt(toolName: call.name, requestedTarget: "screen", success: false, verified: false, summary: "Could not capture the screen.", failureCategory: .unknown)
            }
        case .inspectScreen:
            guard let args = decode(ScreenQuestionArguments.self, call) else { return invalid(call) }
            do {
                let url = try await screen.screenshot()
                defer { try? FileManager.default.removeItem(at: url) }
                let analysis = try await screenAnalyzer.analyze(imageAt: url, question: args.question)
                return ActionReceipt(toolName: call.name, requestedTarget: "screen", success: true, verified: true, summary: analysis)
            } catch AppError.permission {
                return ActionReceipt(toolName: call.name, requestedTarget: "screen", success: false, verified: false, summary: "Screen Recording permission is required before analyzing the screen.", failureCategory: .permission, permissionBlocked: true)
            } catch {
                return ActionReceipt(toolName: call.name, requestedTarget: "screen", success: false, verified: false, summary: error.localizedDescription, failureCategory: .unknown)
            }
        case .clickScreen:
            guard let args = decode(ScreenClickArguments.self, call), !args.target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return invalid(call) }
            return await screenClick.click(target: args.target)
        case .composeEmail:
            guard let args = decode(ComposeEmailArguments.self, call), !args.to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !args.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return invalid(call) }
            return await composeEmail(args)
        case .sendEmail:
            guard confirmed else {
                return ActionReceipt(toolName: .sendEmail, requestedTarget: "open Gmail draft", success: false, verified: false, summary: "Confirmation is required before sending the Gmail draft.", failureCategory: .denied)
            }
            return await sendEmail()
        case .takeWebcamPhoto:
            do {
                let url = try await camera.capturePhoto()
                return ActionReceipt(toolName: call.name, requestedTarget: "camera", resolvedTarget: url.path, success: true, verified: FileManager.default.fileExists(atPath: url.path), summary: "Saved a camera photo to \(url.lastPathComponent).")
            } catch AppError.permission {
                return ActionReceipt(toolName: call.name, requestedTarget: "camera", success: false, verified: false, summary: "Camera permission is required before taking a photo.", failureCategory: .permission, permissionBlocked: true)
            } catch {
                return ActionReceipt(toolName: call.name, requestedTarget: "camera", success: false, verified: false, summary: error.localizedDescription, failureCategory: .unknown)
            }
        case .searchFiles:
            guard let args = decode(SearchArguments.self, call) else { return invalid(call) }
            do {
                let result = try await files.search(query: args.query, roots: defaultSearchRoots())
                return ActionReceipt(toolName: call.name, requestedTarget: args.query, success: !result.isEmpty, verified: true, summary: result.prefix(5).map(\.path).joined(separator: " • "), failureCategory: result.isEmpty ? .notFound : .none)
            } catch { return ActionReceipt(toolName: call.name, requestedTarget: args.query, success: false, verified: false, summary: "File search could not finish.", failureCategory: .unknown) }
        case .openFile, .openFolder:
            guard let args = decode(PathArguments.self, call), args.path.hasPrefix("/") else { return invalid(call) }
            let url = URL(fileURLWithPath: args.path)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return ActionReceipt(toolName: call.name, requestedTarget: args.path, success: false, verified: false, summary: "That path no longer exists.", failureCategory: .notFound) }
            guard isApprovedPath(url) else { return ActionReceipt(toolName: call.name, requestedTarget: args.path, success: false, verified: false, summary: "That path is outside approved user folders.", failureCategory: .denied) }
            guard (call.name == .openFolder) == isDirectory.boolValue else { return ActionReceipt(toolName: call.name, requestedTarget: args.path, success: false, verified: false, summary: "That path is not the requested type.", failureCategory: .validation) }
            guard isDirectory.boolValue || !blockedFile(url) else { return ActionReceipt(toolName: call.name, requestedTarget: args.path, success: false, verified: false, summary: "Opening executable or installer files is blocked.", failureCategory: .denied) }
            let success = NSWorkspace.shared.open(url)
            return ActionReceipt(toolName: call.name, requestedTarget: args.path, resolvedTarget: url.path, success: success, verified: success, summary: success ? "Opened \(url.lastPathComponent)." : "Could not open that path.", failureCategory: success ? .none : .unknown)
        case .remember:
            guard let args = decode(MemoryArguments.self, call) else { return invalid(call) }
            do { try await memory.remember(key: args.key, value: args.value, sensitivity: .ordinary); return ActionReceipt(toolName: call.name, requestedTarget: args.key, success: true, verified: true, summary: "Remembered \(args.key).") } catch { return ActionReceipt(toolName: call.name, requestedTarget: args.key, success: false, verified: false, summary: error.localizedDescription, failureCategory: .validation) }
        case .forget:
            guard let args = decode(NameArguments.self, call) else { return invalid(call) }
            do {
                let removed = try await memory.forget(key: args.name)
                return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: removed, verified: removed, summary: removed ? "Forgot \(args.name)." : "No memory named \(args.name) was found.", failureCategory: removed ? .none : .notFound)
            } catch { return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "Could not remove that memory.", failureCategory: .unknown) }
        case .clearMemory:
            do { try await memory.clear(); return ActionReceipt(toolName: call.name, requestedTarget: "all memories", success: true, verified: true, summary: "Cleared all saved memories.") }
            catch { return ActionReceipt(toolName: call.name, requestedTarget: "all memories", success: false, verified: false, summary: "Could not clear saved memories.", failureCategory: .unknown) }
        case .searchMemory:
            guard let args = decode(SearchArguments.self, call) else { return invalid(call) }
            do { let results = try await memory.search(args.query); return ActionReceipt(toolName: call.name, requestedTarget: args.query, success: !results.isEmpty, verified: true, summary: results.map { "\($0.key): \($0.value)" }.joined(separator: " • "), failureCategory: results.isEmpty ? .notFound : .none) } catch { return ActionReceipt(toolName: call.name, requestedTarget: args.query, success: false, verified: false, summary: "Memory search failed.", failureCategory: .unknown) }
        case .createWorkflow:
            guard let args = decode(WorkflowArguments.self, call), let steps = try? JSONDecoder().decode([WorkflowStep].self, from: Data(args.steps.utf8)) else { return invalid(call) }
            do { let workflow = Workflow(name: args.name, triggers: args.triggers.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }, steps: steps); try await workflows.save(workflow); return ActionReceipt(toolName: call.name, requestedTarget: workflow.name, success: true, verified: true, summary: "Saved workflow \(workflow.name).") } catch { return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "Could not save workflow.", failureCategory: .validation) }
        case .listWorkflows:
            do { let items = try await workflows.all(); return ActionReceipt(toolName: call.name, requestedTarget: "workflows", success: true, verified: true, summary: items.map(\.name).joined(separator: ", ")) } catch { return ActionReceipt(toolName: call.name, requestedTarget: "workflows", success: false, verified: false, summary: "Could not load workflows.", failureCategory: .unknown) }
        case .deleteWorkflow:
            guard let args = decode(NameArguments.self, call) else { return invalid(call) }
            do {
                let removed = try await workflows.delete(name: args.name)
                return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: removed, verified: removed, summary: removed ? "Deleted workflow \(args.name)." : "No workflow named \(args.name) was found.", failureCategory: removed ? .none : .notFound)
            } catch { return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "Could not delete workflow.", failureCategory: .unknown) }
        case .runWorkflow:
            guard let args = decode(NameArguments.self, call) else { return invalid(call) }
            do {
                let items = try await workflows.all()
                guard let workflow = items.first(where: { $0.name.caseInsensitiveCompare(args.name) == .orderedSame }) else { return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "No workflow named \(args.name).", failureCategory: .notFound) }
                for step in workflow.steps {
                    let receipt = await execute(ToolCall(id: UUID().uuidString, name: step.tool, argumentsJSON: step.argumentsJSON), confirmed: false)
                    if !receipt.success { return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "Workflow stopped: \(receipt.summary)", failureCategory: receipt.failureCategory) }
                }
                return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: true, verified: true, summary: "Ran workflow \(workflow.name).")
            } catch { return ActionReceipt(toolName: call.name, requestedTarget: args.name, success: false, verified: false, summary: "Workflow could not run.", failureCategory: .unknown) }
        case .lockMac: return await system.perform(.lock, confirmed: confirmed)
        case .sleepMac: return await system.perform(.sleep, confirmed: confirmed)
        case .restartMac: return await system.perform(.restart, confirmed: confirmed)
        case .shutDownMac: return await system.perform(.shutDown, confirmed: confirmed)
        case .browserAutomate:
            guard settingsEnabledBrowserAutomation() else {
                return ActionReceipt(toolName: call.name, requestedTarget: "browser", success: false, verified: false, summary: "Browser Automation is disabled in Settings.", failureCategory: .denied)
            }
            guard let browser else {
                return ActionReceipt(toolName: call.name, requestedTarget: "browser", success: false, verified: false, summary: "Browser automation is unavailable in this build.", failureCategory: .unsupported)
            }
            guard let args = decode(RequestArguments.self, call), !args.request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return invalid(call) }
            let classification = browser.classify(args.request)
            if classification.decision == .simpleTool {
                return ActionReceipt(toolName: call.name, requestedTarget: args.request, success: false, verified: false, summary: "Use open_url or web_search for this request. \(classification.reason)", failureCategory: .validation)
            }
            let result = browser.start(args.request)
            if result.needsClarification {
                return ActionReceipt(toolName: call.name, requestedTarget: args.request, success: false, verified: false, summary: result.message, failureCategory: .ambiguous)
            }
            return ActionReceipt(
                toolName: call.name,
                requestedTarget: args.request,
                resolvedTarget: result.taskId.isEmpty ? nil : result.taskId,
                success: result.started,
                verified: result.started,
                summary: result.message,
                failureCategory: result.started ? .none : .unknown
            )
        case .browserActivateTab:
            guard let browser else {
                return ActionReceipt(toolName: call.name, requestedTarget: "tab", success: false, verified: false, summary: "Browser automation is unavailable in this build.", failureCategory: .unsupported)
            }
            guard let args = decode(SelectionArguments.self, call), !args.selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return invalid(call) }
            do {
                let receipt = try await browser.activateExistingTab(selection: args.selection)
                return ActionReceipt(toolName: call.name, requestedTarget: args.selection, resolvedTarget: receipt.afterUrl, success: receipt.ok, verified: receipt.ok, summary: receipt.ok ? "Activated tab \(args.selection)." : (receipt.error.isEmpty ? "Could not activate that tab." : receipt.error), failureCategory: receipt.ok ? .none : .notFound)
            } catch {
                return ActionReceipt(toolName: call.name, requestedTarget: args.selection, success: false, verified: false, summary: error.localizedDescription, failureCategory: .unknown)
            }
        case .browserCancel:
            guard let browser else {
                return ActionReceipt(toolName: call.name, requestedTarget: "browser task", success: false, verified: false, summary: "No browser automation engine is available.", failureCategory: .unsupported)
            }
            let cancelled = await browser.cancel("Cancelled by user")
            return ActionReceipt(toolName: call.name, requestedTarget: "browser task", success: cancelled, verified: cancelled, summary: cancelled ? "The browser task has been cancelled. No further browser actions will run." : "There was no active browser task to cancel.")
        case .browserPause:
            guard let browser else { return ActionReceipt(toolName: call.name, requestedTarget: "browser task", success: false, verified: false, summary: "No browser automation engine is available.", failureCategory: .unsupported) }
            let paused = browser.pause()
            return ActionReceipt(toolName: call.name, requestedTarget: "browser task", success: paused, verified: paused, summary: paused ? "Browser task paused." : "There was no active browser task to pause.")
        case .browserResume:
            guard let browser else { return ActionReceipt(toolName: call.name, requestedTarget: "browser task", success: false, verified: false, summary: "No browser automation engine is available.", failureCategory: .unsupported) }
            let resumed = browser.resume()
            return ActionReceipt(toolName: call.name, requestedTarget: "browser task", success: resumed, verified: resumed, summary: resumed ? "Browser task resumed." : "There was no paused browser task to resume.")
        case .setTimer:
            guard let timers else { return ActionReceipt(toolName: call.name, requestedTarget: "timer", success: false, verified: false, summary: "Timers are unavailable in this build.", failureCategory: .unsupported) }
            guard let args = decode(TimerArguments.self, call), args.seconds > 0 else { return invalid(call) }
            let snapshot = timers.start(duration: args.seconds, name: args.name ?? "")
            return ActionReceipt(toolName: call.name, requestedTarget: snapshot.name, resolvedTarget: snapshot.id, success: true, verified: true, summary: "Started \(snapshot.name) for \(Int(args.seconds)) seconds.")
        case .pauseTimer:
            guard let timers else { return ActionReceipt(toolName: call.name, requestedTarget: "timer", success: false, verified: false, summary: "Timers are unavailable.", failureCategory: .unsupported) }
            let name = decode(NameArguments.self, call)?.name
            let ok = timers.pauseActive(name: name)
            return ActionReceipt(toolName: call.name, requestedTarget: name ?? "timer", success: ok, verified: ok, summary: ok ? "Timer paused." : "No matching running timer was found.")
        case .resumeTimer:
            guard let timers else { return ActionReceipt(toolName: call.name, requestedTarget: "timer", success: false, verified: false, summary: "Timers are unavailable.", failureCategory: .unsupported) }
            let name = decode(NameArguments.self, call)?.name
            let ok = timers.resumeActive(name: name)
            return ActionReceipt(toolName: call.name, requestedTarget: name ?? "timer", success: ok, verified: ok, summary: ok ? "Timer resumed." : "No matching paused timer was found.")
        case .cancelTimer:
            guard let timers else { return ActionReceipt(toolName: call.name, requestedTarget: "timer", success: false, verified: false, summary: "Timers are unavailable.", failureCategory: .unsupported) }
            let name = decode(NameArguments.self, call)?.name ?? ""
            let count = timers.cancel(name: name)
            return ActionReceipt(toolName: call.name, requestedTarget: name.isEmpty ? "timer" : name, success: count > 0, verified: count > 0, summary: count > 0 ? "Timer cancelled." : "No matching timer was found.")
        case .timerStatus:
            guard let timers else { return ActionReceipt(toolName: call.name, requestedTarget: "timer", success: false, verified: false, summary: "Timers are unavailable.", failureCategory: .unsupported) }
            let name = decode(NameArguments.self, call)?.name
            let snapshots = timers.all()
            let selected = name.flatMap { wanted in snapshots.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame } } ?? snapshots.first
            guard let selected else {
                return ActionReceipt(toolName: call.name, requestedTarget: name ?? "timer", success: false, verified: false, summary: "No active timers.", failureCategory: .notFound)
            }
            let seconds = Int(selected.remaining.rounded())
            return ActionReceipt(toolName: call.name, requestedTarget: selected.name, success: true, verified: true, summary: "\(selected.name) is \(selected.state.rawValue) with \(seconds) seconds remaining.")
        default: return ActionReceipt(toolName: call.name, requestedTarget: "", success: false, verified: false, summary: "\(call.name.rawValue) is not implemented in this build.", failureCategory: .unsupported)
        }
    }

    private func openApplication(named name: String) async -> ActionReceipt {
        switch await apps.resolve(name) {
        case let .resolved(candidate): return await apps.open(candidate)
        case let .ambiguous(candidates): return ActionReceipt(toolName: .openApp, requestedTarget: name, success: false, verified: false, summary: "I found multiple matches: \(candidates.map(\.name).joined(separator: ", ")).", failureCategory: .ambiguous)
        case .notFound: return ActionReceipt(toolName: .openApp, requestedTarget: name, success: false, verified: false, summary: "I could not find \(name).", failureCategory: .notFound)
        }
    }

    private func composeEmail(_ args: ComposeEmailArguments) async -> ActionReceipt {
        let started = Date()
        let requestedApp = args.app?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let useGmail = requestedApp.isEmpty
            || requestedApp.localizedCaseInsensitiveContains("gmail")
            || requestedApp.localizedCaseInsensitiveContains("gmail.com")
            || requestedApp.localizedCaseInsensitiveContains("chrome")
        let appName = useGmail ? "Gmail in Google Chrome" : requestedApp
        var opened = false
        if useGmail {
            // Always open mail.google.com compose in Google Chrome unless the user
            // named a different mail app. Do not use the system default browser.
            opened = await openGmailComposeInChrome()
        } else {
            switch await apps.resolve(appName) {
            case let .resolved(candidate):
                let openReceipt = await apps.open(candidate)
                opened = openReceipt.success
                if !opened { opened = (await apps.focus(candidate)).success }
            case .notFound where appName.localizedCaseInsensitiveContains("outlook"):
                opened = NSWorkspace.shared.open(URL(string: "https://outlook.live.com/mail")!)
            case let .ambiguous(candidates):
                return composeFailure(args.to, "I found multiple email apps: \(candidates.map { $0.name }.joined(separator: ", ")).", started: started, category: .ambiguous)
            case .notFound:
                return composeFailure(args.to, "I could not find the email app \(appName).", started: started, category: .notFound)
            }
        }
        guard opened else { return composeFailure(args.to, "I could not open \(appName). Install Google Chrome or say which mail app to use.", started: started, category: .unknown) }
        try? await Task.sleep(nanoseconds: useGmail ? 2_200_000_000 : 700_000_000)

        if !useGmail {
            let compose = await clickScreenWithRetry(target: "Compose button or New Message button", attempts: 4)
            guard compose.success else { return composeFailure(args.to, "Could not open a compose window: \(compose.summary)", started: started, category: compose.failureCategory, permissionBlocked: compose.permissionBlocked) }
            try? await Task.sleep(nanoseconds: 350_000_000)

            let recipientField = await clickScreenWithRetry(target: "To recipient field in the compose window", attempts: 4)
            guard recipientField.success else { return composeFailure(args.to, "Could not find the recipient field: \(recipientField.summary)", started: started, category: recipientField.failureCategory, permissionBlocked: recipientField.permissionBlocked) }
        }

        guard AXIsProcessTrusted() else {
            return composeFailure(args.to, "Accessibility permission is required to fill the Gmail draft.", started: started, category: .permission, permissionBlocked: true)
        }

        // Gmail opens the To field focused from the compose deep link. Keep
        // every transition explicit and keyboard-driven so Subject can never
        // be appended to the recipient row.
        let recipient = await delivery.deliver(args.to, mode: .typeIntoFocusedApp)
        guard recipient.success else { return composeFailure(args.to, recipient.summary, started: started, category: recipient.failureCategory, permissionBlocked: recipient.permissionBlocked) }

        if useGmail {
            // Commit Gmail's To chip first. Keyboard navigation then moves
            // deterministically through Subject and message body; vision clicks
            // sometimes landed back in the To row and put the subject beside
            // the recipient.
            let commitRecipient = await delivery.press(.returnKey)
            guard commitRecipient.success else { return composeFailure(args.to, "Could not commit the Gmail recipient: \(commitRecipient.summary)", started: started, category: commitRecipient.failureCategory, permissionBlocked: commitRecipient.permissionBlocked) }
            let subjectTab = await delivery.press(.tab)
            guard subjectTab.success else { return composeFailure(args.to, "Could not move to the Gmail subject field: \(subjectTab.summary)", started: started, category: subjectTab.failureCategory, permissionBlocked: subjectTab.permissionBlocked) }
            if !args.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let subject = await delivery.deliver(args.subject, mode: .typeIntoFocusedApp)
                guard subject.success else { return composeFailure(args.to, subject.summary, started: started, category: subject.failureCategory, permissionBlocked: subject.permissionBlocked) }
            }
            let bodyTab = await delivery.press(.tab)
            guard bodyTab.success else { return composeFailure(args.to, "Could not move to the Gmail message field: \(bodyTab.summary)", started: started, category: bodyTab.failureCategory, permissionBlocked: bodyTab.permissionBlocked) }
        } else if !args.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let subjectField = await clickScreenWithRetry(target: "Subject field in the compose window")
            guard subjectField.success else { return composeFailure(args.to, "Could not find the subject field: \(subjectField.summary)", started: started, category: subjectField.failureCategory, permissionBlocked: subjectField.permissionBlocked) }
            let subject = await delivery.deliver(args.subject, mode: .typeIntoFocusedApp)
            guard subject.success else { return composeFailure(args.to, subject.summary, started: started, category: subject.failureCategory, permissionBlocked: subject.permissionBlocked) }
        }

        if !useGmail {
            let messageField = await clickScreenWithRetry(target: "message body field in the compose window")
            guard messageField.success else { return composeFailure(args.to, "Could not find the message field: \(messageField.summary)", started: started, category: messageField.failureCategory, permissionBlocked: messageField.permissionBlocked) }
        }
        let body = await delivery.deliver(args.body, mode: .typeIntoFocusedApp)
        guard body.success else { return composeFailure(args.to, body.summary, started: started, category: body.failureCategory, permissionBlocked: body.permissionBlocked) }
        return ActionReceipt(toolName: .composeEmail, requestedTarget: args.to, resolvedTarget: appName, success: true, verified: true, summary: "Draft is ready in Gmail (Google Chrome): To \(args.to), Subject \(args.subject.isEmpty ? "(no subject)" : args.subject), and the message body are filled. It remains open and unsent so you can check it. Say ‘send it’ if you want me to send it; I will ask for confirmation first.", startedAt: started, endedAt: Date())
    }

    /// Opens Gmail's authenticated compose window in Google Chrome specifically.
    /// Prefers Chrome AppleScript/openLocation so the draft stays in the user's
    /// logged-in Chrome profile rather than the system default browser.
    public static var gmailComposeURL: URL { URL(string: "https://mail.google.com/mail/u/0/#inbox?compose=new")! }
    public static var gmailInboxURL: URL { URL(string: "https://mail.google.com/mail/u/0/#inbox")! }
    public static let googleChromeBundleID = "com.google.Chrome"

    private func openGmailComposeInChrome() async -> Bool {
        if await openURLInChrome(Self.gmailComposeURL) { return true }
        // Fallback: open inbox in Chrome, then try the Compose control once.
        guard await openURLInChrome(Self.gmailInboxURL) else { return false }
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        let compose = await clickScreenWithRetry(target: "Gmail Compose button", attempts: 3)
        return compose.success
    }

    private func openURLInChrome(_ url: URL) async -> Bool {
        if let chromeURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.googleChromeBundleID) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            let opened: Bool = await withCheckedContinuation { continuation in
                NSWorkspace.shared.open([url], withApplicationAt: chromeURL, configuration: configuration) { _, error in
                    continuation.resume(returning: error == nil)
                }
            }
            if opened { return true }
        }
        // AppleScript fallback uses the user's Chrome and respects Automation permissions.
        let script = """
        tell application id "\(Self.googleChromeBundleID)"
            activate
            open location "\(url.absoluteString)"
        end tell
        """
        return await Task.detached {
            var error: NSDictionary?
            return NSAppleScript(source: script)?.executeAndReturnError(&error) != nil
        }.value
    }

    private func sendEmail() async -> ActionReceipt {
        let started = Date()
        guard AXIsProcessTrusted() else {
            return ActionReceipt(toolName: .sendEmail, requestedTarget: "Gmail Send button", success: false, verified: false, summary: "Accessibility permission is required to send the open Gmail draft.", startedAt: started, endedAt: Date(), failureCategory: .permission, permissionBlocked: true)
        }
        let receipt = await clickScreenWithRetry(target: "Gmail Send button", attempts: 3)
        guard receipt.success else {
            return ActionReceipt(toolName: .sendEmail, requestedTarget: "Gmail Send button", success: false, verified: false, summary: "I could not verify the Gmail Send button: \(receipt.summary)", startedAt: started, endedAt: Date(), failureCategory: receipt.failureCategory, permissionBlocked: receipt.permissionBlocked)
        }
        return ActionReceipt(toolName: .sendEmail, requestedTarget: "Gmail draft", success: true, verified: true, summary: "Sent the open Gmail draft.", startedAt: started, endedAt: Date())
    }

    private func clickScreenWithRetry(target: String, attempts: Int = 5) async -> ActionReceipt {
        var last = ActionReceipt(toolName: .clickScreen, requestedTarget: target, success: false, verified: false, summary: "The screen is still loading.", failureCategory: .notFound)
        for attempt in 0..<attempts {
            let receipt = await screenClick.click(target: target)
            if receipt.success || receipt.permissionBlocked || receipt.failureCategory == .denied || receipt.failureCategory == .validation { return receipt }
            last = receipt
            if attempt + 1 < attempts { try? await Task.sleep(nanoseconds: 350_000_000) }
        }
        return last
    }

    private func composeFailure(_ target: String, _ summary: String, started: Date, category: FailureCategory, permissionBlocked: Bool = false) -> ActionReceipt {
        ActionReceipt(toolName: .composeEmail, requestedTarget: target, success: false, verified: false, summary: summary, startedAt: started, endedAt: Date(), failureCategory: category, permissionBlocked: permissionBlocked)
    }

    private func closeAllBrowserTabs(in browserName: String?) -> ActionReceipt {
        let started = Date()
        let browsers: [BrowserTabTarget] = [
            BrowserTabTarget(name: "Safari", bundleID: "com.apple.Safari", aliases: ["safari"], script: "tell application id \"com.apple.Safari\" to close every tab of every window"),
            BrowserTabTarget(name: "Google Chrome", bundleID: "com.google.Chrome", aliases: ["chrome", "google chrome"], script: "tell application id \"com.google.Chrome\" to close every tab of every window"),
            BrowserTabTarget(name: "Microsoft Edge", bundleID: "com.microsoft.edgemac", aliases: ["edge", "microsoft edge"], script: "tell application id \"com.microsoft.edgemac\" to close every tab of every window"),
            BrowserTabTarget(name: "Brave Browser", bundleID: "com.brave.Browser", aliases: ["brave", "brave browser"], script: "tell application id \"com.brave.Browser\" to close every tab of every window")
        ]

        let requested = browserName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let selected: [BrowserTabTarget]
        if requested.isEmpty || requested == "all" || requested == "all browsers" {
            selected = browsers
        } else if let browser = browsers.first(where: { $0.aliases.contains(requested) || $0.name.lowercased() == requested }) {
            selected = [browser]
        } else {
            return ActionReceipt(toolName: .closeAllTabs, requestedTarget: browserName ?? "browser tabs", success: false, verified: false, summary: "I can close tabs in Safari, Google Chrome, Microsoft Edge, or Brave Browser. Specify one of those browsers.", startedAt: started, endedAt: Date(), failureCategory: .validation)
        }

        let running = selected.filter { browser in
            NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == browser.bundleID }
        }
        guard !running.isEmpty else {
            let allBrowsers = requested.isEmpty || requested == "all" || requested == "all browsers"
            let target = allBrowsers ? "running browser tabs" : (browserName ?? "browser tabs")
            let summary = allBrowsers ? "No supported browser is running." : "\(browserName ?? "That browser") is not running."
            return ActionReceipt(toolName: .closeAllTabs, requestedTarget: target, success: allBrowsers, verified: allBrowsers, summary: summary, startedAt: started, endedAt: Date(), failureCategory: allBrowsers ? .none : .notFound)
        }

        var closed = [String]()
        for browser in running {
            var error: NSDictionary?
            guard NSAppleScript(source: browser.script)?.executeAndReturnError(&error) != nil else {
                let hasPermissionError = (error?[NSAppleScript.errorNumber] as? Int).map { $0 == -1743 || $0 == -10004 } ?? false
                return ActionReceipt(toolName: .closeAllTabs, requestedTarget: "running browser tabs", resolvedTarget: closed.joined(separator: ", "), success: false, verified: false, summary: hasPermissionError ? "macOS Automation permission is required to close browser tabs." : "Could not close tabs in \(browser.name).", startedAt: started, endedAt: Date(), failureCategory: hasPermissionError ? .permission : .unknown, permissionBlocked: hasPermissionError)
            }
            closed.append(browser.name)
        }
        return ActionReceipt(toolName: .closeAllTabs, requestedTarget: browserName ?? "running browser tabs", resolvedTarget: closed.joined(separator: ", "), success: true, verified: true, summary: "Closed all tabs in \(closed.joined(separator: " and ")).", startedAt: started, endedAt: Date())
    }

    private func decode<T: Decodable>(_ type: T.Type, _ call: ToolCall) -> T? { try? decoder.decode(type, from: Data(call.argumentsJSON.utf8)) }
    private func settingsEnabledBrowserAutomation() -> Bool { settings?.settings.browserAutomationEnabled ?? true }
    public static func normalizedHTTPURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.range(of: "^[a-z][a-z0-9+.-]*://", options: [.regularExpression, .caseInsensitive]) == nil ? "https://\(trimmed)" : trimmed
        guard let url = URL(string: candidate), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }
    private func invalid(_ call: ToolCall) -> ActionReceipt { ActionReceipt(toolName: call.name, requestedTarget: "", success: false, verified: false, summary: "The requested action had invalid arguments.", failureCategory: .validation) }
    private func defaultSearchRoots() -> [URL] { let manager = FileManager.default; return [.desktopDirectory, .documentDirectory, .downloadsDirectory, .picturesDirectory, .moviesDirectory, .musicDirectory].compactMap { manager.urls(for: $0, in: .userDomainMask).first } }
    private func isApprovedPath(_ url: URL) -> Bool { defaultSearchRoots().contains { url.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/") || url.standardizedFileURL == $0.standardizedFileURL } }
    private func blockedFile(_ url: URL) -> Bool { ["app", "command", "sh", "bash", "zsh", "pkg", "dmg", "iso", "exe", "msi", "scpt"].contains(url.pathExtension.lowercased()) }
}

private struct NameArguments: Decodable { let name: String }
private struct CloseTabsArguments: Decodable { let browser: String? }
private struct NamesArguments: Decodable { let names: String }
private struct URLArguments: Decodable { let url: String }
private struct TextArguments: Decodable { let text: String }
private struct SearchArguments: Decodable { let query: String }
private struct PathArguments: Decodable { let path: String }
private struct TitleArguments: Decodable { let title: String }
private struct MemoryArguments: Decodable { let key: String; let value: String }
private struct WorkflowArguments: Decodable { let name: String; let triggers: String; let steps: String }
private struct PlaylistArguments: Decodable { let reference: String }
private struct ScreenQuestionArguments: Decodable { let question: String }
private struct ScreenClickArguments: Decodable { let target: String }
private struct ComposeEmailArguments: Decodable { let app: String?; let to: String; let subject: String; let body: String }
private struct RequestArguments: Decodable { let request: String }
private struct SelectionArguments: Decodable { let selection: String }
private struct TimerArguments: Decodable { let seconds: Double; let name: String? }

private struct BrowserTabTarget {
    let name: String
    let bundleID: String
    let aliases: [String]
    let script: String
}

public final class UnavailableScreenAnalyzer: ScreenAnalyzer {
    public init() {}
    public func analyze(imageAt url: URL, question: String) async throws -> String { throw AppError.unsupported("Screen analysis is unavailable in this configuration.") }
}

public final class UnavailableScreenClickService: ScreenClickService {
    public init() {}
    public func click(target: String) async -> ActionReceipt {
        ActionReceipt(toolName: .clickScreen, requestedTarget: target, success: false, verified: false, summary: "Screen clicking is unavailable in this configuration.", failureCategory: .unsupported)
    }
}
