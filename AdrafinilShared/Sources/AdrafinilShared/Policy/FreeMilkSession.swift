import Foundation

/// One FreeMilk chat's live activity, read from its `resumable.json` under
/// `~/Library/Application Support/FreeMilk/PCChats/<chat-id>/resumable.json`.
///
/// FreeMilk (`ai.milq.mobile`) has no hook system for Adrafinil to install into, so the daemon
/// watches the state file FreeMilk writes while a chat runs instead. Its shape is FreeMilk
/// internals, so parsing is strictly defensive: an unrecognized file reads as idle and simply lets
/// the Mac sleep.
public struct FreeMilkSession: Sendable, Equatable {
    public let id: String
    public let isWorking: Bool
    public let stage: String?
    public let lastModifiedAt: Date?

    /// The stage FreeMilk writes once a turn has finished and the chat waits for the next prompt.
    public static let idleStage = "readyForNextRound"
    public static let staleAfter: TimeInterval = 10 * 60

    public init(id: String, isWorking: Bool, stage: String? = nil, lastModifiedAt: Date? = nil) {
        self.id = id
        self.isWorking = isWorking
        self.stage = stage
        self.lastModifiedAt = lastModifiedAt
    }

    /// A stale working stage can survive a crashed or abandoned turn indefinitely. Only consider
    /// the chat active while its state file has been updated recently.
    public func isWorking(at now: Date) -> Bool {
        guard isWorking else { return false }
        guard let lastModifiedAt else { return true }
        return now.timeIntervalSince(lastModifiedAt) < Self.staleAfter
    }

    /// Whether the chat is working: a tool is in flight, or the loop is in any stage other than
    /// `readyForNextRound`. A paused chat counts as idle (its turn is not advancing); a missing
    /// stage falls back to "working only while a tool is pending".
    public static func parse(_ data: Data, id: String, lastModifiedAt: Date? = nil) -> FreeMilkSession? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let checkpoint = root["checkpoint"] as? [String: Any] ?? [:]
        let stage = checkpoint["stage"] as? String
        let pending = hasPendingTools(checkpoint["pendingToolsData"])
        let pauseReason = (root["pauseReason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let paused = !(pauseReason ?? "").isEmpty || root["pausedAt"] != nil
        let working = !paused && (pending || (stage != nil && stage != idleStage))
        return FreeMilkSession(id: id, isWorking: working, stage: stage, lastModifiedAt: lastModifiedAt)
    }

    /// `pendingToolsData` is base64-encoded JSON. A non-empty array means a tool call is in
    /// flight. A non-empty payload that doesn't decode is treated as pending too — a tool may be
    /// running, and keeping the Mac awake a little too long is safer than sleeping mid-turn.
    static func hasPendingTools(_ raw: Any?) -> Bool {
        guard let encoded = raw as? String, !encoded.isEmpty else { return false }
        guard let data = Data(base64Encoded: encoded),
              let decoded = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return true }
        return !decoded.isEmpty
    }
}

/// Outcome of reading one chat's `resumable.json`.
public enum FreeMilkSessionRead: Equatable, Sendable {
    case session(FreeMilkSession)
    /// The chat directory exists but its state file could not be read or parsed — often a
    /// half-written write mid-turn, so the previously known session must be kept.
    case unreadable
    /// The chat directory itself is gone.
    case missing
}

/// Applies batch reads to the monitor's session table without releasing a live hold because a
/// `resumable.json` was caught mid-write.
public enum FreeMilkSessionMerge {
    /// Incremental reads: parsed sessions replace their cached entry, missing chat directories
    /// drop it, and unreadable files leave the previous session in place.
    public static func incremental(
        _ reads: [String: FreeMilkSessionRead],
        into sessions: inout [String: FreeMilkSession],
    ) {
        for (id, read) in reads {
            switch read {
            case let .session(session): sessions[id] = session
            case .unreadable: break
            case .missing: sessions.removeValue(forKey: id)
            }
        }
    }

    /// Full rescan: chats no longer on disk disappear, parsed sessions replace what was cached,
    /// and a chat whose file could not be read keeps its previous session.
    public static func full(
        _ reads: [String: FreeMilkSessionRead],
        into sessions: inout [String: FreeMilkSession],
    ) {
        var next: [String: FreeMilkSession] = [:]
        for (id, read) in reads {
            switch read {
            case let .session(session): next[id] = session
            case .unreadable:
                if let previous = sessions[id] { next[id] = previous }
            case .missing: break
            }
        }
        sessions = next
    }
}
