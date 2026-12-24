import Foundation
import Testing
@testable import AdrafinilShared

@Suite("FreeMilkHoldPolicy")
struct FreeMilkHoldPolicyTests {
    private let working = FreeMilkSession(id: "chat-a", isWorking: true, stage: "executingTools")
    private let idle = FreeMilkSession(id: "chat-a", isWorking: false, stage: "readyForNextRound")
    private let now = Date(timeIntervalSince1970: 1_000)

    private func labels(_ actions: [FreeMilkHoldPolicy.Action]) -> [String] {
        actions.map { action in
            switch action {
            case let .acquire(session, _): "acquire:\(FreeMilkHold.key(for: session.id))"
            case let .release(key, cause): "release:\(key):\(cause.rawValue)"
            case let .refresh(key): "refresh:\(key)"
            }
        }
    }

    @Test
    func `working session without a hold acquires it for the FreeMilk process`() {
        var policy = FreeMilkHoldPolicy()
        let actions = policy.evaluate(sessions: [working], held: [], disabled: false, pid: 42, now: now)
        #expect(actions.count == 1)
        guard case let .acquire(session, assertion) = actions.first else {
            Issue.record("expected an acquire action")
            return
        }
        #expect(session == working)
        #expect(assertion.key == "free-milk:chat-a")
        #expect(assertion.tool == AgentKind.freeMilk.rawValue)
        #expect(assertion.reason == "FreeMilk is working")
        #expect(assertion.pid == 42)
        #expect(assertion.processName == "FreeMilk")
        #expect(assertion.acquiredAt == now)
    }

    @Test
    func `held working session refreshes and idle session releases`() {
        var policy = FreeMilkHoldPolicy()
        let held: Set = ["free-milk:chat-a"]
        #expect(labels(policy.evaluate(sessions: [working], held: held, disabled: false, pid: 42, now: now))
            == ["refresh:free-milk:chat-a"])
        #expect(labels(policy.evaluate(sessions: [idle], held: held, disabled: false, pid: 42, now: now))
            == ["release:free-milk:chat-a:workComplete"])
    }

    @Test
    func `held session with an unchanged state file releases after ten minutes`() {
        var policy = FreeMilkHoldPolicy()
        let stale = FreeMilkSession(
            id: "chat-a",
            isWorking: true,
            stage: "executingTools",
            lastModifiedAt: now.addingTimeInterval(-FreeMilkSession.staleAfter),
        )
        #expect(labels(policy.evaluate(
            sessions: [stale],
            held: ["free-milk:chat-a"],
            disabled: false,
            pid: 42,
            now: now,
        )) == ["release:free-milk:chat-a:workComplete"])
    }

    @Test
    func `disabled tracking releases holds and acquires nothing`() {
        var policy = FreeMilkHoldPolicy()
        let held: Set = ["free-milk:chat-a"]
        #expect(labels(policy.evaluate(sessions: [working], held: held, disabled: true, pid: 42, now: now))
            == ["release:free-milk:chat-a:userAction"])
        #expect(policy.evaluate(sessions: [working], held: [], disabled: true, pid: 42, now: now).isEmpty)
    }

    @Test
    func `a missing FreeMilk process releases held holds and acquires nothing`() {
        var policy = FreeMilkHoldPolicy()
        let held: Set = ["free-milk:chat-a"]
        #expect(labels(policy.evaluate(sessions: [working], held: held, disabled: false, pid: -1, now: now))
            == ["release:free-milk:chat-a:userAction"])
        #expect(policy.evaluate(sessions: [working], held: [], disabled: false, pid: -1, now: now).isEmpty)
    }

    @Test
    func `a released hold stays off while its chat works and returns after idle`() {
        var policy = FreeMilkHoldPolicy()
        policy.suppress(key: "free-milk:chat-a")
        // The user released it: the registry no longer has it, and the chat still works.
        #expect(policy.evaluate(sessions: [working], held: [], disabled: false, pid: 42, now: now).isEmpty)
        // The chat finishes its turn — the suppression clears.
        #expect(policy.evaluate(sessions: [idle], held: [], disabled: false, pid: 42, now: now).isEmpty)
        // A new turn acquires again.
        #expect(labels(policy.evaluate(sessions: [working], held: [], disabled: false, pid: 42, now: now))
            == ["acquire:free-milk:chat-a"])
    }

    @Test
    func `multiple active chats are handled independently`() {
        var policy = FreeMilkHoldPolicy()
        let other = FreeMilkSession(id: "chat-b", isWorking: true, stage: "executingTools")
        let actions = policy.evaluate(
            sessions: [working, idle, other],
            held: ["free-milk:chat-b"],
            disabled: false,
            pid: 42,
            now: now,
        )
        #expect(labels(actions) == ["acquire:free-milk:chat-a", "refresh:free-milk:chat-b"])
    }
}
