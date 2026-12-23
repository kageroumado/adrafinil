import AdrafinilShared
import CoreServices
import Darwin
import Foundation
import OSLog

/// Watches FreeMilk's per-chat state files because FreeMilk has no hook system for the CLI to
/// install into. FreeMilk (`ai.milq.mobile`) writes `resumable.json` under
/// `~/Library/Application Support/FreeMilk/PCChats/<chat>/` while a turn runs. One file-level
/// FSEvents stream on `PCChats` wakes the daemon only when FreeMilk writes, and only the chats
/// whose paths changed are re-read — no per-chat file descriptors and no timer while the daemon is
/// idle. Until FreeMilk has created that folder (an install after the daemon started), the stream
/// watches `~/Library/Application Support` so tracking begins as soon as the folder appears.
///
/// While any chat is working a `free-milk:<chat>` hold follows the FreeMilk process; once every
/// chat is back at its prompt the hold releases. A light sweep runs only while a FreeMilk hold is
/// held, refreshing the activity stamp so the daemon's CPU-idle net cannot release it mid-turn
/// (the app can be quiet while a model request is in flight).
@MainActor
final class FreeMilkMonitor {
    private let log = Logger(subsystem: AdrafinilConstants.daemonBundleID, category: "FreeMilkMonitor")

    var assertionSource: (() async -> [Assertion])?
    /// Returns whether the daemon accepted the acquire (it refuses while paused or cutout-latched).
    var onAcquire: ((Assertion) async -> Bool)?
    var onRelease: ((String, ReleaseCause) async -> Void)?
    var onRefresh: ((String) async -> Void)?

    private var policy = FreeMilkHoldPolicy()
    private var timer: Timer?

    private var stream: FSEventStreamRef?
    private var watchPath: String?
    private var watchIdentity: (dev: dev_t, ino: ino_t)?
    private var streamNeedsRebuild = false

    /// Last parsed state per chat id, plus the dirty set accumulated from FSEvents. A normal event
    /// re-reads only its chat's `resumable.json`; a full rescan runs on start, a watch-root switch,
    /// or dropped/root-changed events.
    private var sessions: [String: FreeMilkSession] = [:]
    private var dirtyChats: Set<String> = []
    private var needsFullRescan = true
    private var cachedPID: pid_t = -1

    /// Single-flight evaluation: file events and the sweep timer coalesce into one trailing run
    /// instead of overlapping, so two evaluations cannot race a user release and re-acquire it.
    private var isEvaluating = false
    private var pendingEvaluation = false

    private var home: String {
        NSHomeDirectory()
    }

    private var supportRoot: String {
        "\(home)/Library/Application Support/FreeMilk"
    }

    private var chatsRoot: String {
        "\(supportRoot)/PCChats"
    }

    private var applicationSupportRoot: String {
        "\(home)/Library/Application Support"
    }

    /// Run an initial evaluation so a daemon restart in the middle of a working FreeMilk chat picks
    /// the hold straight back up.
    func start() {
        syncWatchRoot()
        scheduleEvaluate()
    }

    /// Records a FreeMilk key the user released themselves (menu row, force release). The policy
    /// keeps it suppressed until its chat goes idle, so a still-working chat does not re-acquire
    /// it seconds later.
    func suppress(key: String) {
        policy.suppress(key: key)
    }

    func suppress(keys: [String]) {
        policy.suppress(keys: keys)
    }

    private func updateTimer(held: Bool) {
        if held, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.scheduleEvaluate() }
            }
        } else if !held, let timer {
            timer.invalidate()
            self.timer = nil
        }
    }

    private func scheduleEvaluate() {
        if isEvaluating {
            pendingEvaluation = true
            return
        }
        isEvaluating = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            var again = true
            while again {
                self.pendingEvaluation = false
                await self.evaluate()
                again = self.pendingEvaluation
            }
            self.isEvaluating = false
        }
    }

    private func evaluate() async {
        syncWatchRoot()
        refreshSessions()
        let assertions = await assertionSource?() ?? []
        let held = Set(assertions.map(\.key).filter(FreeMilkHold.isKey))
        let disabled = FileManager.default.fileExists(atPath: FreeMilkHold.disabledMarkerPath(homeRoot: home))
        let actions = policy.evaluate(
            sessions: Array(sessions.values),
            held: held,
            disabled: disabled,
            pid: freeMilkPID(),
            now: Date(),
        )
        for action in actions {
            switch action {
            case let .acquire(session, assertion):
                let accepted = await onAcquire?(assertion) ?? true
                if accepted {
                    log.info("FreeMilk working — acquiring '\(assertion.key, privacy: .public)' (stage=\(session.stage ?? "unknown", privacy: .public))")
                } else {
                    log.notice("FreeMilk working — acquire refused for '\(assertion.key, privacy: .public)' (stage=\(session.stage ?? "unknown", privacy: .public))")
                }
            case let .release(key, cause):
                await onRelease?(key, cause)
                log.info("FreeMilk releasing '\(key, privacy: .public)' (cause=\(cause.rawValue, privacy: .public))")
            case let .refresh(key):
                await onRefresh?(key)
            }
        }
        // `acquire` can be refused (a cutout latch or pause): re-read the registry so the sweep
        // timer follows whether a FreeMilk hold is actually live.
        let after = await assertionSource?() ?? []
        updateTimer(held: after.contains { FreeMilkHold.isKey($0.key) })
    }

    // MARK: - Session state

    private func refreshSessions() {
        if needsFullRescan {
            needsFullRescan = false
            dirtyChats.removeAll()
            let fm = FileManager.default
            let names = (try? fm.contentsOfDirectory(atPath: chatsRoot)) ?? []
            var fresh: [String: FreeMilkSession] = [:]
            for name in names {
                if let session = readSession(id: name) { fresh[name] = session }
            }
            sessions = fresh
            return
        }
        guard !dirtyChats.isEmpty else { return }
        let changed = dirtyChats
        dirtyChats.removeAll()
        for id in changed {
            if let session = readSession(id: id) {
                sessions[id] = session
            } else {
                sessions.removeValue(forKey: id)
            }
        }
    }

    private func readSession(id: String) -> FreeMilkSession? {
        guard id != ".", id != ".." else { return nil }
        let fm = FileManager.default
        let dir = "\(chatsRoot)/\(id)"
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: dir, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: "\(dir)/resumable.json")) else { return nil }
        return FreeMilkSession.parse(data, id: id)
    }

    /// The FreeMilk process PID, cached across evaluations; `kill(pid, 0)` verifies it is still
    /// alive, and only a dead or missing cache triggers another process scan.
    private func freeMilkPID() -> pid_t {
        if cachedPID > 0, kill(cachedPID, 0) == 0 || errno == EPERM {
            return cachedPID
        }
        cachedPID = ProcessResolver.runningProcesses().first {
            AgentKind.forRunningProcess(name: $0.name, path: $0.path) == .freeMilk
        }?.pid ?? -1
        return cachedPID
    }

    // MARK: - FSEvents

    private func desiredWatchPath() -> String? {
        let fm = FileManager.default
        if fm.fileExists(atPath: chatsRoot) { return chatsRoot }
        if fm.fileExists(atPath: supportRoot) { return supportRoot }
        if fm.fileExists(atPath: applicationSupportRoot) { return applicationSupportRoot }
        return nil
    }

    private func syncWatchRoot() {
        let desired = desiredWatchPath()
        let currentIdentity = desired.flatMap(identity(of:))
        let pathChanged = desired != watchPath
        let identityChanged = !sameIdentity(currentIdentity, watchIdentity)
        guard pathChanged || identityChanged || streamNeedsRebuild else { return }
        stopStream()
        watchPath = nil
        watchIdentity = nil
        streamNeedsRebuild = false
        needsFullRescan = true
        dirtyChats.removeAll()
        guard let desired, let currentIdentity, startStream(path: desired) else { return }
        watchPath = desired
        watchIdentity = currentIdentity
    }

    private func identity(of path: String) -> (dev: dev_t, ino: ino_t)? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return (info.st_dev, info.st_ino)
    }

    private func sameIdentity(
        _ lhs: (dev: dev_t, ino: ino_t)?,
        _ rhs: (dev: dev_t, ino: ino_t)?,
    ) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.dev == rhs.dev && lhs.ino == rhs.ino
    }

    private func startStream(path: String) -> Bool {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil,
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagNoDefer,
        )
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info, count > 0 else { return }
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            var flags: [FSEventStreamEventFlags] = []
            flags.reserveCapacity(count)
            for index in 0 ..< count {
                flags.append(eventFlags[index])
            }
            let monitor = Unmanaged<FreeMilkMonitor>.fromOpaque(info).takeUnretainedValue()
            Task { @MainActor in
                monitor.handle(paths: paths, flags: flags)
            }
        }
        guard let stream = FSEventStreamCreate(
            nil,
            callback,
            &context,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.2,
            flags,
        ) else { return false }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return false
        }
        self.stream = stream
        return true
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private static let disruptiveFlags: FSEventStreamEventFlags =
        FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped)

    private func handle(paths: [String], flags: [FSEventStreamEventFlags]) {
        var changed = false
        for (index, rawPath) in paths.enumerated() {
            let path = normalized(rawPath)
            let eventFlags = index < flags.count ? flags[index] : 0
            if eventFlags & Self.disruptiveFlags != 0 {
                if eventFlags & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0 {
                    streamNeedsRebuild = true
                }
                needsFullRescan = true
                changed = true
            }
            if record(path: path) { changed = true }
        }
        if changed { scheduleEvaluate() }
    }

    private func normalized(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private func record(path: String) -> Bool {
        guard let watchPath else { return false }
        if watchPath == chatsRoot {
            if path == chatsRoot {
                needsFullRescan = true
                return true
            }
            let prefix = chatsRoot + "/"
            guard path.hasPrefix(prefix) else { return false }
            let rest = path.dropFirst(prefix.count)
            guard let id = rest.split(separator: "/", maxSplits: 1).first, !id.isEmpty else { return false }
            dirtyChats.insert(String(id))
            return true
        }
        if watchPath == supportRoot || watchPath == applicationSupportRoot {
            if path == supportRoot || path.hasPrefix(supportRoot + "/") { return true }
        }
        if watchPath == applicationSupportRoot, path == applicationSupportRoot {
            // Some FSEvents coalescing can report only the watched root; re-check for FreeMilk.
            return FileManager.default.fileExists(atPath: supportRoot)
        }
        return false
    }
}
