import Foundation

/// Where `FreeMilkMonitor` currently points its single FSEvents stream. One case is chosen at a
/// time: `PCChats` once it exists; the FreeMilk support folder while waiting for `PCChats`; the
/// Application Support directory while a detected FreeMilk install has not created its support
/// folder yet; or the application install folders while waiting for `FreeMilk.app` itself.
public enum FreeMilkWatchTarget: Equatable, Sendable {
    case chats(root: String)
    case support(root: String)
    case applicationSupport(root: String, waitingFor: String)
    case appInstall(roots: [String])

    public var watchPaths: [String] {
        switch self {
        case let .chats(root): [root]
        case let .support(root): [root]
        case let .applicationSupport(root, _): [root]
        case let .appInstall(roots): roots
        }
    }

    /// Only the `PCChats` stream needs file-level events to route each write to its chat. The
    /// waiting targets only notice a path appearing, so they use a directory-level stream to avoid
    /// recursive change floods on `/Applications` and Application Support.
    public var usesFileEvents: Bool {
        switch self {
        case .chats: true
        case .support, .applicationSupport, .appInstall: false
        }
    }
}

/// Routes one FSEvents batch into the monitor's dirty-chat set and rescan/rebuild flags. Pure, so
/// the path classification is testable without a live FSEvents stream.
public enum FreeMilkWatchRouter {
    public struct Event: Equatable, Sendable {
        public let path: String
        public let isDisruptive: Bool
        public let isRootChanged: Bool

        public init(path: String, isDisruptive: Bool, isRootChanged: Bool) {
            self.path = path
            self.isDisruptive = isDisruptive
            self.isRootChanged = isRootChanged
        }
    }

    public struct Outcome: Equatable, Sendable {
        public var dirtyChats: Set<String> = []
        public var needsFullRescan = false
        public var needsStreamRebuild = false
        public var needsEvaluation = false

        public var changed: Bool {
            needsEvaluation || needsFullRescan || needsStreamRebuild || !dirtyChats.isEmpty
        }

        public init() {}
    }

    public static func route(target: FreeMilkWatchTarget, events: [Event]) -> Outcome {
        var outcome = Outcome()
        for event in events {
            let path = normalized(event.path)
            if event.isDisruptive {
                outcome.needsFullRescan = true
                outcome.needsEvaluation = true
            }
            if event.isRootChanged {
                outcome.needsStreamRebuild = true
                outcome.needsFullRescan = true
                outcome.needsEvaluation = true
            }
            switch target {
            case let .chats(root):
                recordChat(path: path, root: root, into: &outcome)
            case let .support(root):
                if path == root || path.hasPrefix(root + "/") {
                    outcome.needsEvaluation = true
                }
            case let .applicationSupport(root, waitingFor):
                if path == root || path == waitingFor || path.hasPrefix(waitingFor + "/") {
                    outcome.needsEvaluation = true
                }
            case let .appInstall(roots):
                if roots.contains(path) || roots.contains(where: { isFreeMilkApp(path, root: $0) }) {
                    outcome.needsEvaluation = true
                }
            }
        }
        return outcome
    }

    private static func recordChat(path: String, root: String, into outcome: inout Outcome) {
        if path == root {
            outcome.needsFullRescan = true
            outcome.needsEvaluation = true
            return
        }
        let prefix = root + "/"
        guard path.hasPrefix(prefix) else { return }
        let rest = path.dropFirst(prefix.count)
        guard let id = rest.split(separator: "/", maxSplits: 1).first, !id.isEmpty else { return }
        outcome.dirtyChats.insert(String(id))
        outcome.needsEvaluation = true
    }

    private static func isFreeMilkApp(_ path: String, root: String) -> Bool {
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        let app = rootPrefix + "FreeMilk.app"
        return path == app || path.hasPrefix(app + "/")
    }

    private static func normalized(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// Decides which working chats the sweep must re-read: only those whose `resumable.json`
/// modification date differs from the cached session (a write that may have slipped past
/// FSEvents). Unchanged files are not parsed again — their cached age drives the stale release.
public enum FreeMilkWatchSweep {
    public static func chatsNeedingReread(
        sessions: [FreeMilkSession],
        modificationDate: (String) -> Date?,
    ) -> Set<String> {
        Set(sessions.filter { session in
            guard session.isWorking else { return false }
            return modificationDate(session.id) != session.lastModifiedAt
        }.map(\.id))
    }
}
