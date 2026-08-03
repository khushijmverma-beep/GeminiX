import Foundation

public enum BrowserNativeMessagingHost {
    public static func isNativeHostInvocation(_ args: [String]) -> Bool {
        args.contains { arg in
            arg.compare("--browser-native-host", options: .caseInsensitive) == .orderedSame
                || arg.hasPrefix("chrome-extension://\(BrowserHelperProtocol.extensionId)/")
        }
    }

    /// Relays Chrome native-messaging stdio frames to the main app unix socket.
    /// Returns a process exit code. Must not write non-framed data to stdout.
    public static func run() -> Int32 {
        do {
            let socketFD = try connectToMainApp()
            defer { close(socketFD) }
            let input = FileHandle.standardInput
            let output = FileHandle.standardOutput
            while true {
                guard let lengthData = try readExact(handle: input, count: 4, allowEOF: true) else { return 0 }
                let length = Int(lengthData.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
                guard length > 0, length <= BrowserHelperProtocol.maxMessageBytes else { return 2 }
                let payload = try readExact(handle: input, count: length, allowEOF: false)!
                try writeFrame(fd: socketFD, payload: payload)
                let response = try readFrame(fd: socketFD)
                try writeFrame(handle: output, payload: response)
            }
        } catch {
            return 1
        }
    }

    private static func connectToMainApp() throws -> Int32 {
        if let connected = tryConnect(timeoutMs: 600) { return connected }
        tryStartMainApp()
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let connected = tryConnect(timeoutMs: 500) { return connected }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw BrowserBridgeError.notConnected("ORISIS browser bridge is unavailable")
    }

    private static func tryConnect(timeoutMs: Int) -> Int32? {
        let path = BrowserHelperProtocol.socketPath
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            pathBytes.withUnsafeBytes { bytes in
                memcpy(ptr, bytes.baseAddress!, min(bytes.count, 104))
            }
        }

        // Non-blocking connect with a short poll.
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 {
            _ = fcntl(fd, F_SETFL, flags)
            return fd
        }
        if errno != EINPROGRESS {
            close(fd)
            return nil
        }
        var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollResult = poll(&pollFD, 1, Int32(timeoutMs))
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
        if pollResult > 0, soError == 0 {
            _ = fcntl(fd, F_SETFL, flags)
            return fd
        }
        close(fd)
        return nil
    }

    private static func tryStartMainApp() {
        let executable = Bundle.main.executableURL?.path
            ?? CommandLine.arguments.first
        guard let executable, FileManager.default.fileExists(atPath: executable) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = []
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    private static func readExact(handle: FileHandle, count: Int, allowEOF: Bool) throws -> Data? {
        var collected = Data()
        while collected.count < count {
            let chunk = handle.readData(ofLength: count - collected.count)
            if chunk.isEmpty {
                if allowEOF && collected.isEmpty { return nil }
                throw BrowserBridgeError.endOfStream
            }
            collected.append(chunk)
        }
        return collected
    }

    private static func writeFrame(handle: FileHandle, payload: Data) throws {
        var length = UInt32(payload.count).littleEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }
        handle.write(header)
        handle.write(payload)
    }

    private static func readFrame(fd: Int32) throws -> Data {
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

    private static func writeFrame(fd: Int32, payload: Data) throws {
        var length = UInt32(payload.count).littleEndian
        try withUnsafeBytes(of: &length) { bytes in
            try writeExact(fd: fd, bytes: Array(bytes))
        }
        try writeExact(fd: fd, bytes: Array(payload))
    }

    private static func readExact(fd: Int32, into buffer: inout [UInt8]) throws {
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

    private static func writeExact(fd: Int32, bytes: [UInt8]) throws {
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

public enum BrowserNativeHostInstaller {
    public static var isRegistered: Bool {
        FileManager.default.fileExists(atPath: BrowserHelperProtocol.chromeNativeHostManifestURL.path)
    }

    public static func register(hostExecutablePath: String? = nil) throws -> URL {
        let executable = hostExecutablePath
            ?? Bundle.main.executableURL?.path
            ?? CommandLine.arguments.first
        guard let executable, FileManager.default.isExecutableFile(atPath: executable) else {
            throw BrowserBridgeError.notConnected("Could not locate the ORISIS executable for Chrome native messaging.")
        }

        let directory = BrowserHelperProtocol.chromeNativeMessagingHostsDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "name": BrowserHelperProtocol.nativeHostName,
            "description": "ORISIS Chrome Helper bridge",
            "path": executable,
            "type": "stdio",
            "allowed_origins": [
                "chrome-extension://\(BrowserHelperProtocol.extensionId)/"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        let url = BrowserHelperProtocol.chromeNativeHostManifestURL
        try data.write(to: url, options: .atomic)

        // Keep a stable unpacked helper copy under Application Support for Load Unpacked.
        if let source = BrowserHelperProtocol.bundledExtensionDirectory {
            let destination = BrowserHelperProtocol.supportDirectory.appendingPathComponent("orisis-chrome-helper", isDirectory: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                try? FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: source, to: destination)
        }
        return url
    }

    public static func unregister() {
        try? FileManager.default.removeItem(at: BrowserHelperProtocol.chromeNativeHostManifestURL)
    }

    public static var installedExtensionDirectory: URL {
        BrowserHelperProtocol.supportDirectory.appendingPathComponent("orisis-chrome-helper", isDirectory: true)
    }
}
