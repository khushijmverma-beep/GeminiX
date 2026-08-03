import Foundation

public final class BrowserHelperBridge: @unchecked Sendable {
    public var onStatusChanged: ((BrowserHelperStatus) -> Void)?

    private let queue = DispatchQueue(label: "keyboard.wtf.browser.bridge")
    private let sync = NSLock()
    private var status = BrowserHelperStatus()
    private var commands: [BrowserActionRequest] = []
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    private var started = false
    private var serverFD: Int32 = -1

    public init() {}

    deinit { stop() }

    public var currentStatus: BrowserHelperStatus {
        sync.lock(); defer { sync.unlock() }
        var snapshot = status
        if let heartbeat = snapshot.lastHeartbeatAt, Date().timeIntervalSince(heartbeat) > 4 {
            snapshot.connected = false
            snapshot.commandChannelReady = false
            snapshot.activeTabFresh = false
            snapshot.lastError = "Chrome Helper heartbeat is stale."
        }
        return snapshot
    }

    public func start() {
        queue.async { [weak self] in self?.startLocked() }
    }

    public func stop() {
        queue.sync {
            if serverFD >= 0 {
                close(serverFD)
                serverFD = -1
            }
            unlink(BrowserHelperProtocol.socketPath)
            started = false
            for continuation in pending.values {
                continuation.resume(throwing: CancellationError())
            }
            pending.removeAll()
            commands.removeAll()
        }
    }

    public func beginTask(taskId: String, useCurrentTab: Bool) async throws -> BrowserPageSnapshot {
        let result = try await send(BrowserActionRequest(taskId: taskId, type: "begin_task", text: useCurrentTab ? "current" : "new"))
        return try decode(result, as: BrowserPageSnapshot.self, fallback: "The Chrome Helper did not return a page snapshot.")
    }

    public func observe(taskId: String, tabId: Int) async throws -> BrowserPageSnapshot {
        var request = BrowserActionRequest(taskId: taskId, type: "observe")
        request.tabId = tabId
        let result = try await send(request)
        return try decode(result, as: BrowserPageSnapshot.self, fallback: "The Chrome Helper could not read the controlled tab.")
    }

    public func execute(_ action: BrowserActionRequest) async throws -> BrowserActionReceipt {
        let result = try await send(action)
        return try decode(result, as: BrowserActionReceipt.self, fallback: "The Chrome Helper returned no action receipt.")
    }

    public func activateExistingTab(windowId: Int, selection: String) async throws -> BrowserActionReceipt {
        var request = BrowserActionRequest(taskId: "tab-selection-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())", type: "activate_existing_tab", text: selection)
        request.windowId = windowId
        let result = try await send(request, timeout: 5)
        return try decode(result, as: BrowserActionReceipt.self, fallback: "The Chrome Helper did not confirm the selected tab.")
    }

    public func endTask(taskId: String) async {
        do {
            _ = try await send(BrowserActionRequest(taskId: taskId, type: "end_task"), timeout: 3)
        } catch {
            // Cleanup is best-effort.
        }
    }

    public func cancelTask(taskId: String) async {
        sync.lock()
        let keys = pending.keys.filter { $0.hasPrefix("\(taskId):") }
        let continuations = keys.compactMap { pending.removeValue(forKey: $0) }
        sync.unlock()
        for continuation in continuations {
            continuation.resume(throwing: CancellationError())
        }
        do {
            _ = try await send(BrowserActionRequest(taskId: taskId, type: "cancel_task"), timeout: 3)
        } catch {
            // Local cancellation is authoritative.
        }
    }

    private func startLocked() {
        guard !started else { return }
        started = true
        let path = BrowserHelperProtocol.socketPath
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            pathBytes.withUnsafeBytes { bytes in
                memcpy(ptr, bytes.baseAddress!, min(bytes.count, 104))
            }
        }
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, listen(fd, 4) == 0 else {
            close(fd)
            return
        }
        chmod(path, 0o600)
        serverFD = fd
        queue.async { [weak self] in
            self?.runAcceptLoop(fd: fd, path: path)
        }
    }

    private func runAcceptLoop(fd: Int32, path: String) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            queue.async { [weak self] in
                self?.handleClient(client)
            }
        }
        unlink(path)
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }
        while true {
            do {
                let payload = try readFrame(fd: fd)
                let response = processMessage(String(data: payload, encoding: .utf8) ?? "{}")
                try writeFrame(fd: fd, payload: Data(response.utf8))
            } catch {
                break
            }
        }
    }

    private func processMessage(_ json: String) -> String {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return #"{"ok":true,"protocolVersion":"\#(BrowserHelperProtocol.version)"}"#
        }
        let type = root["type"] as? String ?? ""
        if ["hello", "heartbeat", "poll"].contains(type) {
            updateStatus(from: root)
        }
        if type == "command_result" {
            let taskId = root["taskId"] as? String ?? ""
            let commandId = root["commandId"] as? String ?? ""
            let key = "\(taskId):\(commandId)"
            if let result = root["result"],
               let resultData = try? JSONSerialization.data(withJSONObject: result) {
                sync.lock()
                let continuation = pending.removeValue(forKey: key)
                sync.unlock()
                continuation?.resume(returning: resultData)
            }
        }

        var commandObject: Any?
        if type == "poll" {
            sync.lock()
            if !commands.isEmpty {
                let command = commands.removeFirst()
                commandObject = (try? JSONSerialization.jsonObject(with: BrowserJSON.encoder.encode(command)))
            }
            sync.unlock()
        }

        var response: [String: Any] = [
            "ok": true,
            "protocolVersion": BrowserHelperProtocol.version
        ]
        if let commandObject {
            response["command"] = commandObject
        } else {
            response["command"] = NSNull()
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: response),
              let text = String(data: encoded, encoding: .utf8) else {
            return #"{"ok":true,"protocolVersion":"\#(BrowserHelperProtocol.version)","command":null}"#
        }
        return text
    }

    private func updateStatus(from root: [String: Any]) {
        let helper = (root["helper"] as? [String: Any]) ?? root
        let serviceWorkerVersion = helper["serviceWorkerVersion"] as? String ?? ""
        let contentScriptVersion = helper["contentScriptVersion"] as? String ?? ""
        let activeUrl = helper["activeUrl"] as? String ?? ""
        let heartbeatFresh = helper["activeTabFresh"] as? Bool ?? false
        let versionsMatch = serviceWorkerVersion == BrowserHelperProtocol.version
            && contentScriptVersion == BrowserHelperProtocol.version
        let helperError = BrowserJSON.truncate(helper["lastError"] as? String ?? "", 240)
        let next = BrowserHelperStatus(
            nativeHostRegistered: BrowserNativeHostInstaller.isRegistered,
            connected: true,
            commandChannelReady: versionsMatch && heartbeatFresh && (helper["commandChannelReady"] as? Bool ?? false),
            activeTabFresh: heartbeatFresh,
            expectedVersion: BrowserHelperProtocol.version,
            serviceWorkerVersion: serviceWorkerVersion,
            contentScriptVersion: contentScriptVersion,
            extensionId: helper["extensionId"] as? String ?? "",
            sessionId: helper["sessionId"] as? String ?? "",
            windowId: helper["windowId"] as? Int,
            tabId: helper["tabId"] as? Int,
            activeUrl: Self.isSafePageURL(activeUrl) ? activeUrl : "",
            activeTitle: BrowserJSON.truncate(helper["activeTitle"] as? String ?? "", 160),
            graphVersion: (helper["graphVersion"] as? NSNumber)?.int64Value ?? 0,
            domEpoch: helper["domEpoch"] as? String ?? "",
            controlCount: helper["controlCount"] as? Int ?? 0,
            lastHeartbeatAt: Date(),
            lastError: Self.resolveStatusError(
                serviceWorkerVersion: serviceWorkerVersion,
                contentScriptVersion: contentScriptVersion,
                activeUrl: activeUrl,
                helperError: helperError
            )
        )
        sync.lock()
        status = next
        sync.unlock()
        onStatusChanged?(next)
    }

    public static func resolveStatusError(
        serviceWorkerVersion: String,
        contentScriptVersion: String,
        activeUrl: String,
        helperError: String
    ) -> String {
        if serviceWorkerVersion != BrowserHelperProtocol.version {
            return "Chrome Helper service worker version mismatch. Expected \(BrowserHelperProtocol.version)."
        }
        if contentScriptVersion.isEmpty {
            if activeUrl.isEmpty && !helperError.isEmpty { return helperError }
            return "Chrome Helper content script is unavailable. Expected \(BrowserHelperProtocol.version)."
        }
        if contentScriptVersion != BrowserHelperProtocol.version {
            return "Chrome Helper content script version mismatch. Expected \(BrowserHelperProtocol.version)."
        }
        return helperError
    }

    private func send(_ action: BrowserActionRequest, timeout: TimeInterval = 35) async throws -> Data {
        try await waitForCommandChannel(serviceWorkerOnly: action.type == "activate_existing_tab", timeout: min(timeout, 10))
        let key = "\(action.taskId):\(action.commandId)"
        return try await withCheckedThrowingContinuation { continuation in
            sync.lock()
            if pending[key] != nil {
                sync.unlock()
                continuation.resume(throwing: BrowserBridgeError.duplicateCommand)
                return
            }
            pending[key] = continuation
            commands.append(action)
            sync.unlock()

            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.sync.lock()
                let pendingContinuation = self.pending.removeValue(forKey: key)
                self.sync.unlock()
                pendingContinuation?.resume(throwing: BrowserBridgeError.timeout)
            }
        }
    }

    private func waitForCommandChannel(serviceWorkerOnly: Bool, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let status = currentStatus
            if status.commandChannelReady { return }
            if serviceWorkerOnly,
               status.connected,
               status.serviceWorkerVersion == BrowserHelperProtocol.version {
                return
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        let status = currentStatus
        throw BrowserBridgeError.notConnected(status.lastError.isEmpty ? "Existing Chrome Helper is not connected." : status.lastError)
    }

    private func decode<T: Decodable>(_ data: Data, as type: T.Type, fallback: String) throws -> T {
        do {
            return try BrowserJSON.decoder.decode(T.self, from: data)
        } catch {
            throw BrowserBridgeError.decodeFailed(fallback)
        }
    }

    private static func isSafePageURL(_ url: String) -> Bool {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private func readFrame(fd: Int32) throws -> Data {
        var lengthBytes = [UInt8](repeating: 0, count: 4)
        try readExact(fd: fd, into: &lengthBytes)
        let length = Int(lengthBytes.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
        guard length > 0, length <= BrowserHelperProtocol.maxMessageBytes else {
            throw BrowserBridgeError.invalidFrame
        }
        var payload = [UInt8](repeating: 0, count: length)
        try readExact(fd: fd, into: &payload)
        return Data(payload)
    }

    private func writeFrame(fd: Int32, payload: Data) throws {
        var length = UInt32(payload.count).littleEndian
        try withUnsafeBytes(of: &length) { bytes in
            try writeExact(fd: fd, bytes: Array(bytes))
        }
        try writeExact(fd: fd, bytes: Array(payload))
    }

    private func readExact(fd: Int32, into buffer: inout [UInt8]) throws {
        var offset = 0
        while offset < buffer.count {
            let remaining = buffer.count - offset
            let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
                read(fd, raw.baseAddress!.advanced(by: offset), remaining)
            }
            if readCount == 0 { throw BrowserBridgeError.endOfStream }
            if readCount < 0 {
                if errno == EINTR { continue }
                throw BrowserBridgeError.io
            }
            offset += readCount
        }
    }

    private func writeExact(fd: Int32, bytes: [UInt8]) throws {
        var offset = 0
        let mutable = bytes
        while offset < mutable.count {
            let written = mutable.withUnsafeBytes { raw in
                write(fd, raw.baseAddress!.advanced(by: offset), mutable.count - offset)
            }
            if written <= 0 {
                if errno == EINTR { continue }
                throw BrowserBridgeError.io
            }
            offset += written
        }
    }
}

public enum BrowserBridgeError: Error, LocalizedError {
    case duplicateCommand
    case timeout
    case notConnected(String)
    case decodeFailed(String)
    case invalidFrame
    case endOfStream
    case io

    public var errorDescription: String? {
        switch self {
        case .duplicateCommand: return "Duplicate browser command ID"
        case .timeout: return "Chrome Helper command timed out."
        case let .notConnected(message): return message
        case let .decodeFailed(message): return message
        case .invalidFrame: return "Invalid browser bridge frame."
        case .endOfStream: return "Browser bridge disconnected."
        case .io: return "Browser bridge I/O failed."
        }
    }
}
