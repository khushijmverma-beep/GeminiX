import Foundation
import UserNotifications

/// Named countdown timers for ORISIS / Jarvis voice commands.
///
/// Persistence notes:
/// - Unfinished timers (running or paused) are written to Application Support JSON
///   so they can be restored after an app process restart.
/// - Persistence does **not** survive a full Mac shutdown / reboot with wall-clock
///   fidelity: due times are absolute `Date` values, but sleep, shutdown, and
///   lid-close can delay fire until the next awake run loop tick.
/// - System sleep freezes `DispatchSource` timers; remaining time is recomputed
///   from `dueAt` when the app wakes, so long sleeps may fire immediately on wake.
/// - At most one local notification is posted when a timer finishes.
public final class JarvisTimerService: @unchecked Sendable {
    public enum State: String, Codable, Sendable, Equatable {
        case running
        case paused
        case completed
        case cancelled
    }

    public struct Snapshot: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var label: String
        public var startedAt: Date
        public var dueAt: Date
        public var remainingWhenPaused: TimeInterval?
        public var state: State
        public var notified: Bool

        public var remaining: TimeInterval {
            switch state {
            case .running:
                return max(0, dueAt.timeIntervalSinceNow)
            case .paused:
                return max(0, remainingWhenPaused ?? 0)
            case .completed, .cancelled:
                return 0
            }
        }
    }

    public var onTick: ((Snapshot) -> Void)?
    public var onFinished: ((Snapshot) -> Void)?

    private struct PersistFile: Codable {
        var timers: [Snapshot]
    }

    private final class Runtime {
        var snapshot: Snapshot
        var source: DispatchSourceTimer?
        init(snapshot: Snapshot) { self.snapshot = snapshot }
    }

    private let sync = NSLock()
    private var runtimes: [String: Runtime] = [:]
    private let tickInterval: TimeInterval = 1
    private let fileURL: URL
    private var restored = false

    public init(persistenceDirectory: URL? = nil) {
        let root = persistenceDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("keyboard.wtf", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        fileURL = root.appendingPathComponent("jarvis-timers.json")
        restoreFromDisk()
    }

    deinit {
        sync.lock()
        let all = Array(runtimes.values)
        runtimes.removeAll()
        sync.unlock()
        for runtime in all {
            runtime.source?.cancel()
        }
    }

    public var activeTimers: [Snapshot] {
        sync.lock(); defer { sync.unlock() }
        return runtimes.values
            .map(\.snapshot)
            .filter { $0.state == .running || $0.state == .paused }
            .sorted { $0.dueAt < $1.dueAt }
    }

    /// Starts a named timer. If `name` is empty, a unique id-based name is used.
    @discardableResult
    public func start(duration: TimeInterval, name: String = "", label: String = "") -> Snapshot {
        let clamped = min(max(duration, 1), 24 * 60 * 60)
        let now = Date()
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let resolvedName = trimmedName.isEmpty ? "timer-\(String(id.prefix(8)))" : trimmedName
        let resolvedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? humanDuration(clamped) + " timer"
            : String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))

        // Replace an existing timer with the same name.
        if let existing = findRuntime(named: resolvedName) {
            _ = cancel(name: existing.snapshot.name)
        }

        let snapshot = Snapshot(
            id: id,
            name: resolvedName,
            label: resolvedLabel,
            startedAt: now,
            dueAt: now.addingTimeInterval(clamped),
            remainingWhenPaused: nil,
            state: .running,
            notified: false
        )
        let runtime = Runtime(snapshot: snapshot)
        sync.lock()
        runtimes[id] = runtime
        sync.unlock()
        armTimer(runtime)
        persist()
        publishTick(snapshot)
        return snapshot
    }

    @discardableResult
    public func pause(name: String) -> Snapshot? {
        sync.lock()
        guard let runtime = matchLocked(name), runtime.snapshot.state == .running else {
            sync.unlock()
            return nil
        }
        runtime.source?.cancel()
        runtime.source = nil
        var next = runtime.snapshot
        next.remainingWhenPaused = max(0, next.dueAt.timeIntervalSinceNow)
        next.state = .paused
        runtime.snapshot = next
        sync.unlock()
        persist()
        publishTick(next)
        return next
    }

    @discardableResult
    public func resume(name: String) -> Snapshot? {
        sync.lock()
        guard let runtime = matchLocked(name), runtime.snapshot.state == .paused else {
            sync.unlock()
            return nil
        }
        let remaining = max(0, runtime.snapshot.remainingWhenPaused ?? 0)
        var next = runtime.snapshot
        next.dueAt = Date().addingTimeInterval(remaining)
        next.remainingWhenPaused = nil
        next.state = .running
        runtime.snapshot = next
        sync.unlock()
        armTimer(runtime)
        persist()
        publishTick(next)
        return next
    }

    @discardableResult
    public func cancel(name: String = "") -> Int {
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        sync.lock()
        let matches: [Runtime]
        if query.isEmpty {
            matches = Array(
                runtimes.values
                    .filter { $0.snapshot.state == .running || $0.snapshot.state == .paused }
                    .sorted { $0.snapshot.startedAt > $1.snapshot.startedAt }
                    .prefix(1)
            )
        } else if query.lowercased() == "all" {
            matches = Array(runtimes.values.filter { $0.snapshot.state == .running || $0.snapshot.state == .paused })
        } else {
            matches = runtimes.values.filter {
                ($0.snapshot.state == .running || $0.snapshot.state == .paused)
                    && ($0.snapshot.name.localizedCaseInsensitiveContains(query)
                        || $0.snapshot.label.localizedCaseInsensitiveContains(query)
                        || $0.snapshot.id.lowercased().hasPrefix(query.lowercased()))
            }
        }
        var cancelled: [Snapshot] = []
        for runtime in matches {
            runtime.source?.cancel()
            runtime.source = nil
            var next = runtime.snapshot
            next.state = .cancelled
            next.remainingWhenPaused = nil
            runtime.snapshot = next
            runtimes.removeValue(forKey: runtime.snapshot.id)
            cancelled.append(next)
        }
        sync.unlock()
        persist()
        for snapshot in cancelled {
            publishTick(snapshot)
        }
        return cancelled.count
    }

    public func remaining(name: String) -> TimeInterval? {
        sync.lock(); defer { sync.unlock() }
        return matchLocked(name)?.snapshot.remaining
    }

    public func snapshot(name: String) -> Snapshot? {
        sync.lock(); defer { sync.unlock() }
        return matchLocked(name)?.snapshot
    }

    public func all() -> [Snapshot] {
        sync.lock(); defer { sync.unlock() }
        return runtimes.values
            .map(\.snapshot)
            .filter { $0.state == .running || $0.state == .paused }
            .sorted { $0.startedAt > $1.startedAt }
    }

    public func pauseActive(name: String? = nil) -> Bool {
        let query = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if query.isEmpty {
            guard let first = all().first else { return false }
            return pause(name: first.name) != nil
        }
        return pause(name: query) != nil
    }

    public func resumeActive(name: String? = nil) -> Bool {
        let query = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if query.isEmpty {
            guard let first = all().first(where: { $0.state == .paused }) ?? all().first else { return false }
            return resume(name: first.name) != nil
        }
        return resume(name: query) != nil
    }

    // MARK: - Internal timer plumbing

    private func armTimer(_ runtime: Runtime) {
        runtime.source?.cancel()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now(), repeating: tickInterval, leeway: .milliseconds(200))
        let id = runtime.snapshot.id
        source.setEventHandler { [weak self] in
            self?.handleTick(id: id)
        }
        runtime.source = source
        source.resume()
    }

    private func handleTick(id: String) {
        sync.lock()
        guard let runtime = runtimes[id], runtime.snapshot.state == .running else {
            sync.unlock()
            return
        }
        let remaining = runtime.snapshot.dueAt.timeIntervalSinceNow
        if remaining <= 0 {
            var finished = runtime.snapshot
            finished.state = .completed
            finished.remainingWhenPaused = nil
            let alreadyNotified = finished.notified
            finished.notified = true
            runtime.source?.cancel()
            runtime.source = nil
            runtime.snapshot = finished
            runtimes.removeValue(forKey: id)
            sync.unlock()
            persist()
            if !alreadyNotified {
                postFinishNotification(finished)
            }
            onFinished?(finished)
            publishTick(finished)
            return
        }
        let snap = runtime.snapshot
        sync.unlock()
        publishTick(snap)
    }

    private func publishTick(_ snapshot: Snapshot) {
        onTick?(snapshot)
    }

    private func postFinishNotification(_ snapshot: Snapshot) {
        let content = UNMutableNotificationContent()
        content.title = "Timer finished"
        content.body = snapshot.label
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "jarvis-timer-\(snapshot.id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    private func findRuntime(named name: String) -> Runtime? {
        sync.lock(); defer { sync.unlock() }
        return matchLocked(name)
    }

    private func matchLocked(_ name: String) -> Runtime? {
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return nil }
        if let exact = runtimes.values.first(where: {
            $0.snapshot.name.compare(query, options: .caseInsensitive) == .orderedSame
        }) {
            return exact
        }
        return runtimes.values.first {
            $0.snapshot.name.localizedCaseInsensitiveContains(query)
                || $0.snapshot.label.localizedCaseInsensitiveContains(query)
                || $0.snapshot.id.lowercased().hasPrefix(query.lowercased())
        }
    }

    private func persist() {
        sync.lock()
        let unfinished = runtimes.values
            .map(\.snapshot)
            .filter { $0.state == .running || $0.state == .paused }
        sync.unlock()
        let payload = PersistFile(timers: unfinished)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }

    private func restoreFromDisk() {
        guard !restored else { return }
        restored = true
        guard let data = try? Data(contentsOf: fileURL),
              let file = try? JSONDecoder().decode(PersistFile.self, from: data) else {
            return
        }
        let now = Date()
        for var snapshot in file.timers where snapshot.state == .running || snapshot.state == .paused {
            if snapshot.state == .running, snapshot.dueAt <= now {
                // Missed while the app was down — finish without a second notification storm.
                snapshot.state = .completed
                snapshot.notified = true
                onFinished?(snapshot)
                continue
            }
            if snapshot.state == .paused {
                snapshot.remainingWhenPaused = max(0, snapshot.remainingWhenPaused ?? snapshot.dueAt.timeIntervalSince(now))
            }
            let runtime = Runtime(snapshot: snapshot)
            sync.lock()
            runtimes[snapshot.id] = runtime
            sync.unlock()
            if snapshot.state == .running {
                armTimer(runtime)
            }
            publishTick(snapshot)
        }
        persist()
    }

    private func humanDuration(_ duration: TimeInterval) -> String {
        if duration >= 60, duration.truncatingRemainder(dividingBy: 60) == 0 {
            let minutes = Int(duration / 60)
            return "\(minutes) minute\(minutes == 1 ? "" : "s")"
        }
        let seconds = Int(duration)
        return "\(seconds) second\(seconds == 1 ? "" : "s")"
    }
}
