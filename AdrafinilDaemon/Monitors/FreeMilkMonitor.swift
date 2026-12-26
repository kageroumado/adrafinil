import AdrafinilShared
import CoreServices
import Darwin
import Foundation
import OSLog

private enum FreeMilkSessionRefresh: Sendable {
    case full(chatsRoot: String)
    case incremental(chatsRoot: String, ids: Set<String>)
}

private struct FreeMilkSessionUpdate: Sendable {
    let full: [String: FreeMilkSessionRead]?
    let incremental: [String: FreeMilkSessionRead]?

    init(
        full: [String: FreeMilkSessionRead]? = nil,
        incremental: [String: FreeMilkSessionRead]? = nil,
    ) {
        self.full = full
        self.incremental = incremental
    }
}

/// Reads and parses FreeMilk's state files off the main actor — each `resumable.json` can be
/// several megabytes of conversation history, so parsing them on the daemon's MainActor would
/// stall IPC and status updates.
private enum FreeMilkSessionLoader {
    static func load(_ request: FreeMilkSessionRefresh) -> FreeMilkSessionUpdate {
        switch request {
        case let .full(chatsRoot):
            let names = (try? FileManager.default.contentsOfDirectory(atPath: chatsRoot)) ?? []
            var reads: [String: FreeMilkSessionRead] = [:]
            for name in names {
                let read = readSession(id: name, chatsRoot: chatsRoot)
                if read != .missing { reads[name] = read }
            }
            return FreeMilkSessionUpdate(full: reads)
        case let .incremental(chatsRoot, ids):
            var reads: [String: FreeMilkSessionRead] = [:]
            for id in ids {
                reads[id] = readSession(id: id, chatsRoot: chatsRoot)
            }
            return FreeMilkSessionUpdate(incremental: reads)
        }
    }

    private static func readSession(id: String, chatsRoot: String) -> FreeMilkSessionRead {
        guard id != ".", id != ".." else { return .missing }
        let fm = FileManager.default
        let dir = "\(chatsRoot)/\(id)"
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: dir, isDirectory: &isDirectory), isDirectory.boolValue else { return .missing }
        let file = URL(fileURLWithPath: "\(dir)/resumable.json")
        guard let data = try? Data(contentsOf: file) else { return .unreadable }
        let attributes = try? fm.attributesOfItem(atPath: file.path)
        let lastModifiedAt = attributes?[.modificationDate] as? Date
        guard let session = FreeMilkSession.parse(data, id: id, lastModifiedAt: lastModifiedAt) else {
            return .unreadable
        }
        return .session(session)
    }
}

/// Watches FreeMilk's per-chat state files because FreeMilk has no hook system for the CLI to
/// install into. FreeMilk (`ai.milq.mobile`) writes `resumable.json` under
/// `~/Library/Application Support/FreeMilk/PCChats/<chat>/` while a turn runs. One file-level
/// FSEvents stream on `PCChats` wakes the daemon only when FreeMilk writes, and only the chats
/// whose paths changed are re-read — no per-chat file descriptors and no timer while the daemon is
/// idle. Until FreeMilk is installed a directory-level stream watches the application install
/// folders for `FreeMilk.app`; once it is installed but has not created its support folder yet, a
/// directory-level stream watches `~/Library/Application Support` so tracking begins as soon as
/// the folder appears.
///
/// While any chat is working a `free-milk:<chat>` hold follows the FreeMilk process; once every
/// chat is back at its prompt the hold releases. A light sweep runs only while a FreeMilk hold is
/// held, re-reads only working state files whose modification date changed, and refreshes the
/// activity stamp so the daemon's CPU-idle net cannot release it mid-turn. A state file unchanged
/// for ten minutes is treated as an abandoned turn and released as `.holdExpired`.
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
    private var pidCache = FreeMilkPIDCache()
    private var evaluationGate = FreeMilkEvaluationGate()

    private var stream: FSEventStreamRef?
    private var watchTarget: FreeMilkWatchTarget?
    private var watchIdentity: [WatchIdentity] = []
    private var streamNeedsRebuild = false
    private var watchRetryScheduled = false

    /// Last parsed state per chat id, plus the dirty set accumulated from FSEvents. A normal event
    /// re-reads only its chat's `resumable.json`; a full rescan runs on start, a watch-root switch,
    /// or dropped/root-changed events.
    private var sessions: [String: FreeMilkSession] = [:]
    private var dirtyChats: Set<String> = []
    private var needsFullRescan = true

    private struct WatchIdentity: Equatable {
        let path: String
        let dev: dev_t
        let ino: ino_t
    }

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

    private var installedAppPaths: [String] {
        ["/Applications/FreeMilk.app", "\(home)/Applications/FreeMilk.app"]
    }

    private var applicationRoots: [String] {
        ["/Applications", "\(home)/Applications"].filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// Run an initial evaluation so a daemon restart in the middle of a working FreeMilk chat picks
    /// the hold straight back up.
    func start() {
        syncWatchTarget()
        scheduleEvaluate()
    }

    /// Re-evaluates soon for daemon state changes the filesystem cannot signal — resuming,
    /// reloading settings (including the tracking toggle), or clearing a cutout latch.
    func refresh() {
        markWorkingChatsDirty()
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

    private func markWorkingChatsDirty() {
        dirtyChats.formUnion(sessions.values.filter(\.isWorking).map(\.id))
    }

    private func updateTimer(held: Bool) {
        if held, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshChangedWorkingChats()
                    self.scheduleEvaluate()
                }
            }
        } else if !held, let timer {
            timer.invalidate()
            self.timer = nil
        }
    }

    /// Sweep check for working chats: re-read only files whose modification date changed since
    /// the last parse (a write missed during a stream rebuild). Unchanged files are not parsed
    /// again — their cached age drives the stale release.
    private func refreshChangedWorkingChats() {
        let changed = FreeMilkWatchSweep.chatsNeedingReread(sessions: Array(sessions.values)) { id in
            let file = "\(self.chatsRoot)/\(id)/resumable.json"
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file) else { return nil }
            return attributes[.modificationDate] as? Date
        }
        dirtyChats.formUnion(changed)
    }

    private func scheduleEvaluate() {
        guard evaluationGate.request() else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            while true {
                await self.evaluate()
                guard self.evaluationGate.finishRun() else { break }
            }
        }
    }

    private func evaluate() async {
        syncWatchTarget()
        if let request = takeSessionRefresh() {
            let update = await Task.detached(priority: .utility) {
                FreeMilkSessionLoader.load(request)
            }.value
            apply(update)
        }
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

    private func takeSessionRefresh() -> FreeMilkSessionRefresh? {
        if needsFullRescan {
            needsFullRescan = false
            dirtyChats.removeAll()
            return .full(chatsRoot: chatsRoot)
        }
        guard !dirtyChats.isEmpty else { return nil }
        let ids = dirtyChats
        dirtyChats.removeAll()
        return .incremental(chatsRoot: chatsRoot, ids: ids)
    }

    private func apply(_ update: FreeMilkSessionUpdate) {
        if let full = update.full {
            FreeMilkSessionMerge.full(full, into: &sessions)
        }
        if let incremental = update.incremental {
            FreeMilkSessionMerge.incremental(incremental, into: &sessions)
        }
    }

    /// The FreeMilk process PID, cached across evaluations; `kill(pid, 0)` verifies it is still
    /// alive, and only a dead or missing cache triggers another process scan.
    private func freeMilkPID() -> pid_t {
        pidCache.currentPID(
            alive: { kill($0, 0) == 0 || errno == EPERM },
            scan: {
                ProcessResolver.runningProcesses().first {
                    AgentKind.forRunningProcess(name: $0.name, path: $0.path) == .freeMilk
                }?.pid ?? -1
            },
        )
    }

    // MARK: - FSEvents

    private func desiredWatchTarget() -> FreeMilkWatchTarget? {
        let fm = FileManager.default
        if fm.fileExists(atPath: chatsRoot) { return .chats(root: chatsRoot) }
        if fm.fileExists(atPath: supportRoot) { return .support(root: supportRoot) }
        if installedAppPaths.contains(where: { fm.fileExists(atPath: $0) }) {
            guard fm.fileExists(atPath: applicationSupportRoot) else { return nil }
            return .applicationSupport(root: applicationSupportRoot, waitingFor: supportRoot)
        }
        let roots = applicationRoots
        return roots.isEmpty ? nil : .appInstall(roots: roots)
    }

    private func syncWatchTarget() {
        let desired = desiredWatchTarget()
        let desiredPaths = desired?.watchPaths ?? []
        let desiredIdentities = currentIdentities(for: desiredPaths)
        let targetChanged = desired != watchTarget
        let identitiesChanged = desiredIdentities != watchIdentity
        guard targetChanged || identitiesChanged || streamNeedsRebuild else { return }
        stopStream()
        watchTarget = nil
        watchIdentity = []
        streamNeedsRebuild = false
        needsFullRescan = true
        dirtyChats.removeAll()
        guard let desired else { return }
        let paths = desired.watchPaths
        guard !paths.isEmpty, let identities = desiredIdentities,
              startStream(paths: paths, fileEvents: desired.usesFileEvents)
        else {
            scheduleWatchRetry()
            return
        }
        watchTarget = desired
        watchIdentity = identities
    }

    private func currentIdentities(for paths: [String]) -> [WatchIdentity]? {
        var identities: [WatchIdentity] = []
        identities.reserveCapacity(paths.count)
        for path in paths {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            identities.append(WatchIdentity(path: path, dev: info.st_dev, ino: info.st_ino))
        }
        return identities
    }

    private func scheduleWatchRetry() {
        guard !watchRetryScheduled else { return }
        watchRetryScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self else { return }
            self.watchRetryScheduled = false
            self.scheduleEvaluate()
        }
    }

    private func startStream(paths: [String], fileEvents: Bool) -> Bool {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil,
        )
        var flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagNoDefer,
        )
        if fileEvents {
            flags |= FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents)
        }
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
            paths as CFArray,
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

    private static let disruptiveFlags =
        FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped)

    private func handle(paths: [String], flags: [FSEventStreamEventFlags]) {
        guard let watchTarget else { return }
        var events: [FreeMilkWatchRouter.Event] = []
        events.reserveCapacity(paths.count)
        for (index, path) in paths.enumerated() {
            let eventFlags = index < flags.count ? flags[index] : 0
            events.append(
                FreeMilkWatchRouter.Event(
                    path: path,
                    isDisruptive: eventFlags & Self.disruptiveFlags != 0,
                    isRootChanged: eventFlags & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0,
                ),
            )
        }
        let outcome = FreeMilkWatchRouter.route(target: watchTarget, events: events)
        if outcome.needsFullRescan { needsFullRescan = true }
        if outcome.needsStreamRebuild { streamNeedsRebuild = true }
        dirtyChats.formUnion(outcome.dirtyChats)
        if outcome.changed { scheduleEvaluate() }
    }
}
