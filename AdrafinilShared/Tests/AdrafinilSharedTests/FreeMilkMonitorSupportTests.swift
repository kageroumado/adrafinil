import Foundation
import Testing
@testable import AdrafinilShared

@Suite("FreeMilkWatchRouter")
struct FreeMilkWatchRouterTests {
    private func route(
        _ target: FreeMilkWatchTarget,
        _ events: [FreeMilkWatchRouter.Event],
    ) -> FreeMilkWatchRouter.Outcome {
        FreeMilkWatchRouter.route(target: target, events: events)
    }

    @Test
    func `chat events dirty only the changed chats`() {
        let target = FreeMilkWatchTarget.chats(root: "/tmp/FreeMilk/PCChats")
        let outcome = route(target, [
            .init(path: "/tmp/FreeMilk/PCChats/chat-a/resumable.json", isDisruptive: false, isRootChanged: false),
            .init(path: "/tmp/FreeMilk/PCChats/chat-b/", isDisruptive: false, isRootChanged: false),
            .init(path: "/tmp/FreeMilk/PCMeta/index.json", isDisruptive: false, isRootChanged: false),
        ])
        #expect(outcome.dirtyChats == ["chat-a", "chat-b"])
        #expect(!outcome.needsFullRescan)
        #expect(outcome.needsEvaluation)
        #expect(outcome.changed)
    }

    @Test
    func `chat root changes trigger a full rescan`() {
        let target = FreeMilkWatchTarget.chats(root: "/tmp/FreeMilk/PCChats")
        let outcome = route(target, [
            .init(path: "/tmp/FreeMilk/PCChats", isDisruptive: false, isRootChanged: false),
        ])
        #expect(outcome.dirtyChats.isEmpty)
        #expect(outcome.needsFullRescan)
        #expect(outcome.needsEvaluation)
    }

    @Test
    func `disruptive and root-changed events rebuild the stream`() {
        let target = FreeMilkWatchTarget.chats(root: "/tmp/FreeMilk/PCChats")
        let disruptive = route(target, [
            .init(path: "/elsewhere", isDisruptive: true, isRootChanged: false),
        ])
        #expect(disruptive.needsFullRescan)
        #expect(disruptive.needsEvaluation)
        #expect(!disruptive.needsStreamRebuild)

        let rootChanged = route(target, [
            .init(path: "/elsewhere", isDisruptive: false, isRootChanged: true),
        ])
        #expect(rootChanged.needsFullRescan)
        #expect(rootChanged.needsStreamRebuild)
        #expect(rootChanged.needsEvaluation)
    }

    @Test
    func `support and application support targets wait for their folder`() {
        let support = FreeMilkWatchTarget.support(root: "/tmp/FreeMilk")
        #expect(route(support, [
            .init(path: "/tmp/FreeMilk/PCChats", isDisruptive: false, isRootChanged: false),
        ]).needsEvaluation)
        #expect(!route(support, [
            .init(path: "/tmp/FreeMilkOther/PCChats", isDisruptive: false, isRootChanged: false),
        ]).changed)

        let appSupport = FreeMilkWatchTarget.applicationSupport(
            root: "/tmp/AppSupport",
            waitingFor: "/tmp/AppSupport/FreeMilk",
        )
        #expect(route(appSupport, [
            .init(path: "/tmp/AppSupport/FreeMilk", isDisruptive: false, isRootChanged: false),
        ]).needsEvaluation)
        #expect(route(appSupport, [
            .init(path: "/tmp/AppSupport/FreeMilk/PCChats/resumable.json", isDisruptive: false, isRootChanged: false),
        ]).needsEvaluation)
        #expect(route(appSupport, [
            .init(path: "/tmp/AppSupport", isDisruptive: false, isRootChanged: false),
        ]).needsEvaluation)
        #expect(!route(appSupport, [
            .init(path: "/tmp/AppSupport/OtherApp/Cache", isDisruptive: false, isRootChanged: false),
        ]).changed)
    }

    @Test
    func `app install target notices FreeMilk under watched roots only`() {
        let target = FreeMilkWatchTarget.appInstall(roots: ["/Applications", "/Users/me/Applications"])
        #expect(route(target, [
            .init(path: "/Applications/FreeMilk.app", isDisruptive: false, isRootChanged: false),
        ]).needsEvaluation)
        #expect(route(target, [
            .init(path: "/Users/me/Applications/FreeMilk.app/Contents/Info.plist", isDisruptive: false, isRootChanged: false),
        ]).needsEvaluation)
        #expect(route(target, [
            .init(path: "/Applications", isDisruptive: false, isRootChanged: false),
        ]).needsEvaluation)
        #expect(!route(target, [
            .init(path: "/Applications/Other.app", isDisruptive: false, isRootChanged: false),
        ]).changed)
        #expect(!route(target, [
            .init(path: "/Applications/FreeMilk.app.backup", isDisruptive: false, isRootChanged: false),
        ]).changed)
    }

    @Test
    func `watch target exposes the paths it needs`() {
        #expect(FreeMilkWatchTarget.chats(root: "/a").watchPaths == ["/a"])
        #expect(FreeMilkWatchTarget.support(root: "/a").watchPaths == ["/a"])
        #expect(
            FreeMilkWatchTarget.applicationSupport(root: "/a", waitingFor: "/a/FreeMilk").watchPaths == ["/a"],
        )
        #expect(
            FreeMilkWatchTarget.appInstall(roots: ["/Applications", "/Users/me/Applications"]).watchPaths
                == ["/Applications", "/Users/me/Applications"],
        )
    }
}

@Suite("FreeMilkPIDCache")
struct FreeMilkPIDCacheTests {
    @Test
    func `live cached pid is reused without rescanning`() {
        var cache = FreeMilkPIDCache()
        var scans = 0
        let first = cache.currentPID(alive: { _ in true }, scan: { scans += 1; return 42 })
        #expect(first == 42)
        #expect(scans == 1)
        let second = cache.currentPID(alive: { _ in true }, scan: { scans += 1; return 99 })
        #expect(second == 42)
        #expect(scans == 1)
        let third = cache.currentPID(alive: { _ in false }, scan: { scans += 1; return 43 })
        #expect(third == 43)
        #expect(scans == 2)
    }

    @Test
    func `missing pid triggers a rescan`() {
        var cache = FreeMilkPIDCache()
        var scans = 0
        let first = cache.currentPID(alive: { _ in false }, scan: { scans += 1; return -1 })
        #expect(first == -1)
        let second = cache.currentPID(alive: { _ in true }, scan: { scans += 1; return 7 })
        #expect(second == 7)
        #expect(scans == 2)
    }
}

@Suite("FreeMilkEvaluationGate")
struct FreeMilkEvaluationGateTests {
    @Test
    func `requests coalesce into a single trailing run`() {
        var gate = FreeMilkEvaluationGate()
        let first = gate.request()
        let second = gate.request()
        let third = gate.request()
        let trailing = gate.finishRun()
        let idle = gate.finishRun()
        let next = gate.request()
        let secondIdle = gate.finishRun()
        #expect(first)
        #expect(!second)
        #expect(!third)
        #expect(trailing)
        #expect(!idle)
        #expect(next)
        #expect(!secondIdle)
    }
}
