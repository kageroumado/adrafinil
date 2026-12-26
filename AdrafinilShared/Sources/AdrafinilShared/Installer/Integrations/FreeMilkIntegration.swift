import Foundation

/// FreeMilk (`ai.milq.mobile`): no hook system, so Adrafinil writes no hook config for it. The
/// daemon watches FreeMilk's per-chat state files directly (`FreeMilkMonitor`): a chat that is
/// working holds `free-milk:<chat-id>` for the FreeMilk process, and releases once the chat is back
/// at its prompt or FreeMilk quits.
///
/// This integration supplies detection, the Settings row and its on/off toggle. The toggle pauses
/// the monitor through a marker in Adrafinil's support directory (`install` removes it, `uninstall`
/// writes it); the app asks the daemon to reload after a toggle, and the monitor releases any live
/// FreeMilk holds when it sees the marker.
struct FreeMilkIntegration: AgentIntegration {
    let agent = AgentKind.freeMilk

    func isDetected(_ ctx: HookContext) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: "\(ctx.homeRoot)/Library/Application Support/FreeMilk") { return true }
        if fm.fileExists(atPath: "\(ctx.homeRoot)/Applications/FreeMilk.app") { return true }
        return ctx.homeRoot == NSHomeDirectory() && fm.fileExists(atPath: "/Applications/FreeMilk.app")
    }

    func primaryConfigPath(_ ctx: HookContext) -> String {
        "\(ctx.homeRoot)/Library/Application Support/FreeMilk/PCChats"
    }

    func install(_ ctx: HookContext, dryRun: Bool) throws -> HookInstaller.InstallResult {
        let marker = FreeMilkHold.disabledMarkerPath(homeRoot: ctx.homeRoot)
        let wasDisabled = FileManager.default.fileExists(atPath: marker)
        if wasDisabled, !dryRun { try? FileManager.default.removeItem(atPath: marker) }
        return HookInstaller.InstallResult(
            summary: wasDisabled ? "enabled FreeMilk tracking" : "FreeMilk tracking is automatic",
            diff: wasDisabled ? "removed \(marker)" : "(unchanged)",
        )
    }

    func uninstall(_ ctx: HookContext, dryRun: Bool) throws -> HookInstaller.InstallResult {
        let marker = FreeMilkHold.disabledMarkerPath(homeRoot: ctx.homeRoot)
        let existed = FileManager.default.fileExists(atPath: marker)
        if !existed, !dryRun {
            try FileManager.default.createDirectory(
                atPath: (marker as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true,
            )
            FileManager.default.createFile(atPath: marker, contents: Data())
        }
        return HookInstaller.InstallResult(
            summary: existed ? "FreeMilk tracking already paused" : "paused FreeMilk tracking",
            diff: existed ? "(unchanged)" : "created \(marker)",
        )
    }

    func installState(_ ctx: HookContext) -> HookInstallState {
        guard isDetected(ctx) else { return .notInstalled }
        return FileManager.default.fileExists(atPath: FreeMilkHold.disabledMarkerPath(homeRoot: ctx.homeRoot))
            ? .notInstalled : .installed
    }
}
