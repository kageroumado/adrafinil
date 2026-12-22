import AdrafinilShared
import Darwin
import Foundation
import OSLog

/// Watches FreeMilk's per-chat state files because FreeMilk has no hook system for the CLI to
/// install into. FreeMilk (`ai.milq.mobile`) writes `resumable.json` under
/// `~/Library/Application Support/FreeMilk/PCChats/<chat>/` while a turn runs. A kqueue watch on
/// the chats directory, its chat directories and each `resumable.json` wakes the daemon only when
/// FreeMilk writes — no timer while the daemon is idle. While any chat is working a
/// `free-milk:<chat>` hold follows the FreeMilk process; once every chat is back at its prompt the
/// hold releases. A light sweep runs only while a FreeMilk hold is held, refreshing the activity
/// stamp so the daemon's CPU-idle net cannot release it mid-turn (the app can be quiet while a
/// model request is in flight).
@MainActor
final class FreeMilkMonitor {
    private let log = Logger(subsystem: AdrafinilConstants.daemonBundleID, category: "FreeMilkMonitor")

    var assertionSource: (() async -> [Assertion])?
    var onAcquire: ((Assertion) async -> Void)?
    var onRelease: ((String) async -> Void)?
    var onRefresh: ((String) async -> Void)?

    private var policy = FreeMilkHoldPolicy()
    private var timer: Timer?
    private var checkScheduled = false

    private var rootWatchPath: String?
    private var rootWatch: WatchHandle?
    private var dirWatches: [String: WatchHandle] = [:]
    private var fileWatches: [String: WatchHandle] = [:]

    private var home: String {
        NSHomeDirectory()
    }

    private var supportRoot: String {
        "\(home)/Library/Application Support/FreeMilk"
    }

    private var chatsRoot: String {
        "\(supportRoot)/PCChats"
    }

    /// One kqueue vnode watch and the identity of the file/directory it was opened on, so a watch
    /// whose path was atomically replaced can be detected and re-armed.
    private struct WatchHandle {
        let source: DispatchSourceFileSystemObject
        let dev: dev_t
        let ino: ino_t
    }

    /// The monitor only wakes on file events. Run an initial evaluation so a daemon restart in the
    /// middle of a working FreeMilk chat picks the hold straight back up.
    func start() {
        syncWatches()
        Task { @MainActor [weak self] in await self?.evaluate() }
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
                Task { @MainActor in await self?.evaluate() }
            }
        } else if !held, let timer {
            timer.invalidate()
            self.timer = nil
        }
    }

    private func scheduleCheck() {
        guard !checkScheduled else { return }
        checkScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, self.checkScheduled else { return }
            self.checkScheduled = false
            await self.evaluate()
        }
    }

    private func evaluate() async {
        syncWatches()
        let assertions = await assertionSource?() ?? []
        let held = Set(assertions.map(\.key).filter(FreeMilkHold.isKey))
        let disabled = FileManager.default.fileExists(atPath: FreeMilkHold.disabledMarkerPath(homeRoot: home))
        let actions = policy.evaluate(
            sessions: readSessions(),
            held: held,
            disabled: disabled,
            pid: freeMilkPID(),
            now: Date(),
        )
        for action in actions {
            switch action {
            case let .acquire(session, assertion):
                await onAcquire?(assertion)
                log.info("FreeMilk working — acquiring '\(assertion.key, privacy: .public)' (stage=\(session.stage ?? "unknown", privacy: .public))")
            case let .release(key):
                await onRelease?(key)
                log.info("FreeMilk idle — releasing '\(key, privacy: .public)'")
            case let .refresh(key):
                await onRefresh?(key)
            }
        }
        // `acquire` can be refused (a cutout latch or pause): re-read the registry so the sweep
        // timer follows whether a FreeMilk hold is actually live.
        let after = await assertionSource?() ?? []
        updateTimer(held: after.contains { FreeMilkHold.isKey($0.key) })
    }

    private func readSessions() -> [FreeMilkSession] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: chatsRoot) else { return [] }
        var sessions: [FreeMilkSession] = []
        for name in names {
            let dir = "\(chatsRoot)/\(name)"
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: "\(dir)/resumable.json")),
                  let session = FreeMilkSession.parse(data, id: name) else { continue }
            sessions.append(session)
        }
        return sessions
    }

    private func freeMilkPID() -> pid_t {
        ProcessResolver.runningProcesses().first {
            AgentKind.forRunningProcess(name: $0.name, path: $0.path) == .freeMilk
        }?.pid ?? -1
    }

    // MARK: - File watches

    private func syncWatches() {
        let fm = FileManager.default
        // Watch the chats directory once FreeMilk has created it; before that, watch the FreeMilk
        // support directory so its creation is noticed without polling.
        let desiredRoot: String? = if fm.fileExists(atPath: chatsRoot) {
            chatsRoot
        } else if fm.fileExists(atPath: supportRoot) {
            supportRoot
        } else {
            nil
        }
        if rootWatchPath != desiredRoot || rootWatch.map({ !isSameIdentity($0, path: desiredRoot ?? "") }) == true {
            rootWatch?.source.cancel()
            rootWatch = nil
            rootWatchPath = nil
            if let desiredRoot, let watch = makeWatch(path: desiredRoot) {
                rootWatch = watch
                rootWatchPath = desiredRoot
            }
        }

        // Chat directories: a write event when `resumable.json` is created or removed.
        let chatDirs = Set((try? fm.contentsOfDirectory(atPath: chatsRoot)) ?? []).filter { name in
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: "\(chatsRoot)/\(name)", isDirectory: &isDirectory) && isDirectory.boolValue
        }
        for path in Array(dirWatches.keys) {
            let name = (path as NSString).lastPathComponent
            if !chatDirs.contains(name) || !isSameIdentity(dirWatches[path]!, path: path) {
                dirWatches.removeValue(forKey: path)?.source.cancel()
            }
        }
        for name in chatDirs {
            let path = "\(chatsRoot)/\(name)"
            if dirWatches[path] == nil, let watch = makeWatch(path: path) {
                dirWatches[path] = watch
            }
        }

        // `resumable.json` files: a write event for in-place updates, and the identity check
        // re-arms the watch after an atomic replace.
        var liveFiles: [String: (dev: dev_t, ino: ino_t)] = [:]
        for name in chatDirs {
            let path = "\(chatsRoot)/\(name)/resumable.json"
            var info = stat()
            guard stat(path, &info) == 0 else { continue }
            liveFiles[path] = (info.st_dev, info.st_ino)
        }
        for path in Array(fileWatches.keys) {
            guard let watch = fileWatches[path],
                  let identity = liveFiles[path],
                  identity.dev == watch.dev,
                  identity.ino == watch.ino else {
                fileWatches.removeValue(forKey: path)?.source.cancel()
                continue
            }
        }
        for path in liveFiles.keys where fileWatches[path] == nil {
            if let watch = makeWatch(path: path) {
                fileWatches[path] = watch
            }
        }
    }

    private func isSameIdentity(_ watch: WatchHandle, path: String) -> Bool {
        var info = stat()
        guard !path.isEmpty, stat(path, &info) == 0 else { return false }
        return watch.dev == info.st_dev && watch.ino == info.st_ino
    }

    private func makeWatch(path: String) -> WatchHandle? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            return nil
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .extend, .attrib],
            queue: .main,
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.scheduleCheck() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return WatchHandle(source: source, dev: info.st_dev, ino: info.st_ino)
    }
}
