import Foundation

/// The daemon-minted holds that keep the Mac awake while FreeMilk works, keyed per chat. They have
/// no hooks: `FreeMilkMonitor` observes the chat state files and drives `FreeMilkHoldPolicy`.
public enum FreeMilkHold {
    /// The key namespace the daemon reserves for FreeMilk's watched holds (`CLIRequestValidator`
    /// refuses external acquires in it).
    public static let keyPrefix = "free-milk:"
    public static let tool = AgentKind.freeMilk.rawValue
    public static let processName = "FreeMilk"
    public static let reason = "FreeMilk is working"

    /// Marker the Settings toggle writes to pause FreeMilk tracking. Shared with
    /// `FreeMilkMonitor`, which checks it on every evaluation and releases the holds while it
    /// exists.
    public static let disabledMarkerName = "free-milk.disabled"

    public static func disabledMarkerPath(homeRoot: String = NSHomeDirectory()) -> String {
        "\(homeRoot)/Library/Application Support/\(AdrafinilConstants.appSupportDirectoryName)/\(disabledMarkerName)"
    }

    public static func key(for id: String) -> String {
        keyPrefix + id
    }

    public static func isKey(_ key: String) -> Bool {
        key.hasPrefix(keyPrefix)
    }

    public static func sessionID(fromKey key: String) -> String? {
        guard isKey(key) else { return nil }
        let id = String(key.dropFirst(keyPrefix.count))
        return id.isEmpty ? nil : id
    }

    public static func assertion(for session: FreeMilkSession, pid: pid_t, now: Date = Date()) -> Assertion {
        Assertion(
            key: key(for: session.id),
            tool: tool,
            reason: reason,
            pid: pid,
            processName: processName,
            acquiredAt: now,
            origin: .hook,
        )
    }
}

/// Decides which FreeMilk holds the monitor should acquire, refresh or release. Holds the
/// cross-sweep suppression bookkeeping: a hold the user released themselves stays released while
/// its chat still works, and is re-armed only once the chat goes idle and a new turn starts.
public struct FreeMilkHoldPolicy: Sendable {
    public enum Action: Equatable, Sendable {
        case acquire(FreeMilkSession, Assertion)
        case release(String, ReleaseCause)
        case refresh(String)
    }

    /// Keys the user released while their chat was still working. Cleared when the chat goes idle,
    /// so the next turn acquires again.
    private var suppressed: Set<String> = []

    public init() {}

    public mutating func suppress(key: String) {
        if FreeMilkHold.isKey(key) { suppressed.insert(key) }
    }

    /// One evaluation. `held` is the set of FreeMilk keys currently in the registry. Keys the user
    /// released themselves are recorded with `suppress(key:)` by the daemon; they stay released
    /// until their chat goes idle, so a still-working chat does not re-acquire them seconds later.
    public mutating func evaluate(
        sessions: [FreeMilkSession],
        held: Set<String>,
        disabled: Bool,
        pid: pid_t,
        now: Date = Date(),
    ) -> [Action] {
        let working = Dictionary(
            sessions.filter { $0.isWorking(at: now) }.map { (FreeMilkHold.key(for: $0.id), $0) },
            uniquingKeysWith: { first, _ in first },
        )
        let known = Dictionary(
            sessions.map { (FreeMilkHold.key(for: $0.id), $0) },
            uniquingKeysWith: { first, _ in first },
        )
        let live = pid > 0 && !disabled
        let wanted = live ? Set(working.keys) : []
        // Clear suppression for chats that are no longer working (or are gone), so their next
        // turn is free to acquire again.
        suppressed = suppressed.intersection(wanted)

        var actions: [Action] = []
        for key in held.sorted() where !wanted.contains(key) {
            let cause: ReleaseCause =
                if !live {
                    // Turning tracking off or FreeMilk going away is the user's doing (or the
                    // app's), not a completed turn.
                    .userAction
                } else if let session = known[key], session.isWorking, !session.isWorking(at: now) {
                    // A working state file left unchanged for ten minutes is an abandoned turn, not
                    // a completed one, so don't play the happy-path cue.
                    .holdExpired
                } else {
                    // A chat going idle is the turn finishing.
                    .workComplete
                }
            actions.append(.release(key, cause))
        }
        guard live else { return actions }

        for key in wanted.sorted() {
            guard let session = working[key], !suppressed.contains(key) else { continue }
            if held.contains(key) {
                actions.append(.refresh(key))
            } else {
                actions.append(.acquire(session, FreeMilkHold.assertion(for: session, pid: pid, now: now)))
            }
        }
        return actions
    }
}

public extension FreeMilkHoldPolicy {
    /// Records a key the user released while its chat is still working. `evaluate` keeps it
    /// suppressed until that chat goes idle.
    mutating func suppress(keys: [String]) {
        for key in keys {
            suppress(key: key)
        }
    }
}
