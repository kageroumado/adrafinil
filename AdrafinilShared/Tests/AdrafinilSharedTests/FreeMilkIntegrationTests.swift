import Foundation
import Testing
@testable import AdrafinilShared

@Suite("FreeMilkIntegration")
struct FreeMilkIntegrationTests {
    private func makeHome(withFreeMilk: Bool = true) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adrafinil-freemilk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if withFreeMilk {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("Library/Application Support/FreeMilk/PCChats"),
                withIntermediateDirectories: true,
            )
        }
        return root
    }

    @Test
    func `detected by its app support directory`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let ctx = HookContext(cliPath: "/usr/local/bin/adrafinil", homeRoot: home.path)
        #expect(FreeMilkIntegration().isDetected(ctx))
        #expect(HookInstaller.detectedAgents(homeRoot: home.path).contains(.freeMilk))
    }

    @Test
    func `not detected without FreeMilk in a fake home`() throws {
        let home = try makeHome(withFreeMilk: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let ctx = HookContext(cliPath: "/usr/local/bin/adrafinil", homeRoot: home.path)
        #expect(!FreeMilkIntegration().isDetected(ctx))
        #expect(!HookInstaller.detectedAgents(homeRoot: home.path).contains(.freeMilk))
    }

    @Test
    func `install state toggles through the disabled marker`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let ctx = HookContext(cliPath: "/usr/local/bin/adrafinil", homeRoot: home.path)
        let integration = FreeMilkIntegration()

        #expect(integration.installState(ctx) == .installed)
        _ = try integration.uninstall(ctx, dryRun: false)
        #expect(integration.installState(ctx) == .notInstalled)
        let marker = FreeMilkHold.disabledMarkerPath(homeRoot: home.path)
        #expect(FileManager.default.fileExists(atPath: marker))
        _ = try integration.install(ctx, dryRun: false)
        #expect(integration.installState(ctx) == .installed)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test
    func `dry run leaves the disabled marker untouched`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let ctx = HookContext(cliPath: "/usr/local/bin/adrafinil", homeRoot: home.path)
        let integration = FreeMilkIntegration()
        let marker = FreeMilkHold.disabledMarkerPath(homeRoot: home.path)

        _ = try integration.uninstall(ctx, dryRun: true)
        #expect(!FileManager.default.fileExists(atPath: marker))
        _ = try integration.uninstall(ctx, dryRun: false)
        _ = try integration.install(ctx, dryRun: true)
        #expect(FileManager.default.fileExists(atPath: marker))
    }
}
