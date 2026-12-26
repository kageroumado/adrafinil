import Foundation
import Testing
@testable import AdrafinilShared

@Suite("FreeMilkSession")
struct FreeMilkSessionTests {
    private func resumable(
        stage: String? = nil,
        pending: String? = nil,
        pauseReason: String? = nil,
        pausedAt: Double? = nil,
    ) -> Data {
        var checkpoint: [String: Any] = [:]
        if let stage { checkpoint["stage"] = stage }
        if let pending { checkpoint["pendingToolsData"] = pending }
        var root: [String: Any] = ["checkpoint": checkpoint]
        if let pauseReason { root["pauseReason"] = pauseReason }
        if let pausedAt { root["pausedAt"] = pausedAt }
        return try! JSONSerialization.data(withJSONObject: root)
    }

    private func base64JSON(_ array: [Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: array)
        return data.base64EncodedString()
    }

    @Test
    func `executingTools stage is working`() {
        let session = FreeMilkSession.parse(resumable(stage: "executingTools"), id: "chat-a")
        #expect(session?.id == "chat-a")
        #expect(session?.stage == "executingTools")
        #expect(session?.isWorking == true)
    }

    @Test
    func `readyForNextRound stage is idle`() {
        #expect(FreeMilkSession.parse(resumable(stage: "readyForNextRound"), id: "chat-a")?.isWorking == false)
    }

    @Test
    func `working state file becomes stale after ten minutes without modification`() {
        let now = Date(timeIntervalSince1970: 10_000)
        let fresh = FreeMilkSession.parse(
            resumable(stage: "executingTools"),
            id: "chat-a",
            lastModifiedAt: now.addingTimeInterval(-FreeMilkSession.staleAfter + 1),
        )
        let stale = FreeMilkSession.parse(
            resumable(stage: "executingTools"),
            id: "chat-a",
            lastModifiedAt: now.addingTimeInterval(-FreeMilkSession.staleAfter),
        )
        #expect(fresh?.isWorking(at: now) == true)
        #expect(stale?.isWorking == true)
        #expect(stale?.isWorking(at: now) == false)
    }

    @Test
    func `pending tools make a missing or idle stage working`() {
        let pending = base64JSON([["name": "bash"]])
        #expect(FreeMilkSession.parse(resumable(stage: nil, pending: pending), id: "chat-a")?.isWorking == true)
        #expect(FreeMilkSession.parse(resumable(stage: "readyForNextRound", pending: pending), id: "chat-a")?.isWorking == true)
        let empty = base64JSON([])
        #expect(FreeMilkSession.parse(resumable(stage: "readyForNextRound", pending: empty), id: "chat-a")?.isWorking == false)
    }

    @Test
    func `paused chat is idle even mid-turn`() {
        let pending = base64JSON([["name": "bash"]])
        #expect(FreeMilkSession.parse(
            resumable(stage: "executingTools", pending: pending, pauseReason: "manuallyPaused", pausedAt: 1),
            id: "chat-a",
        )?.isWorking == false)
        #expect(FreeMilkSession.parse(
            resumable(stage: "executingTools", pending: pending, pausedAt: 1),
            id: "chat-a",
        )?.isWorking == false)
    }

    @Test
    func `unknown stage is working and malformed content is nil`() {
        #expect(FreeMilkSession.parse(resumable(stage: "newStage"), id: "chat-a")?.isWorking == true)
        #expect(FreeMilkSession.parse(Data("not json".utf8), id: "chat-a") == nil)
        #expect(FreeMilkSession.parse(Data("[1,2]".utf8), id: "chat-a") == nil)
    }

    @Test
    func `non-empty undecodable pending payload counts as pending`() {
        #expect(FreeMilkSession.parse(
            resumable(stage: "readyForNextRound", pending: "not-base64!"),
            id: "chat-a",
        )?.isWorking == true)
    }

    @Test
    func `half-written state file keeps the previous session while its directory exists`() {
        let previous = FreeMilkSession(id: "chat-a", isWorking: true, stage: "executingTools")
        var sessions = ["chat-a": previous]
        FreeMilkSessionMerge.incremental(["chat-a": .unreadable], into: &sessions)
        #expect(sessions["chat-a"] == previous)
        FreeMilkSessionMerge.incremental(["chat-a": .missing], into: &sessions)
        #expect(sessions["chat-a"] == nil)
    }

    @Test
    func `full rescan keeps previous sessions only for unreadable chats`() {
        let previous = FreeMilkSession(id: "chat-a", isWorking: true, stage: "executingTools")
        let removed = FreeMilkSession(id: "chat-b", isWorking: true, stage: "executingTools")
        let parsed = FreeMilkSession(id: "chat-c", isWorking: false, stage: "readyForNextRound")
        var sessions = ["chat-a": previous, "chat-b": removed]
        FreeMilkSessionMerge.full(
            ["chat-a": .unreadable, "chat-c": .session(parsed)],
            into: &sessions,
        )
        #expect(sessions == ["chat-a": previous, "chat-c": parsed])
    }
}
