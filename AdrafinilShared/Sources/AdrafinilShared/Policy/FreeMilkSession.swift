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

    /// The stage FreeMilk writes once a turn has finished and the chat waits for the next prompt.
    public static let idleStage = "readyForNextRound"

    public init(id: String, isWorking: Bool, stage: String? = nil) {
        self.id = id
        self.isWorking = isWorking
        self.stage = stage
    }

    /// Whether the chat is working: a tool is in flight, or the loop is in any stage other than
    /// `readyForNextRound`. A paused chat counts as idle (its turn is not advancing); a missing
    /// stage falls back to "working only while a tool is pending".
    public static func parse(_ data: Data, id: String) -> FreeMilkSession? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let checkpoint = root["checkpoint"] as? [String: Any] ?? [:]
        let stage = checkpoint["stage"] as? String
        let pending = hasPendingTools(checkpoint["pendingToolsData"])
        let pauseReason = (root["pauseReason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let paused = !(pauseReason ?? "").isEmpty || root["pausedAt"] != nil
        let working = !paused && (pending || (stage != nil && stage != idleStage))
        return FreeMilkSession(id: id, isWorking: working, stage: stage)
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
