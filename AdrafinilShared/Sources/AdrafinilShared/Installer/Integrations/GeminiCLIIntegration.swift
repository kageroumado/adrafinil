import Foundation

/// Gemini CLI: `~/.gemini/settings.json`, `SessionStart` → acquire, `SessionEnd` → release. Same
/// nested JSON shape as Claude Code, but no session-id env var — the CLI reads `session_id` from
/// the hook's stdin.
struct GeminiCLIIntegration: AgentIntegration {
    let agent = AgentKind.geminiCLI

    /// Antigravity stores its own data under `~/.gemini/` (`antigravity-cli/`, `antigravity/`,
    /// `antigravity-ide/`, `config/`, `sandbox/`), so a `~/.gemini` directory containing only those
    /// entries belongs to Antigravity rather than Gemini CLI.
    private static let antigravityOnlyEntries: Set<String> = [
        "antigravity",
        "antigravity-cli",
        "antigravity-ide",
        "config",
        "sandbox",
    ]

    func isDetected(_ ctx: HookContext) -> Bool {
        let dir = "\(ctx.homeRoot)/.gemini"
        guard FileManager.default.fileExists(atPath: dir) else { return false }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return true }
        let visible = entries.filter { !$0.hasPrefix(".") }
        if visible.isEmpty { return true }
        return visible.contains { !Self.antigravityOnlyEntries.contains($0) }
    }
    func primaryConfigPath(_ ctx: HookContext) -> String {
        "\(ctx.homeRoot)/.gemini/settings.json"
    }

    func install(_ ctx: HookContext, dryRun: Bool) throws -> HookInstaller.InstallResult {
        try shape(ctx).install(dryRun: dryRun)
    }

    func uninstall(_ ctx: HookContext, dryRun: Bool) throws -> HookInstaller.InstallResult {
        try shape(ctx).uninstall(dryRun: dryRun)
    }

    func installState(_ ctx: HookContext) -> HookInstallState {
        shape(ctx).installState()
    }

    private func shape(_ ctx: HookContext) -> NestedJSONHookShape {
        NestedJSONHookShape(
            configPath: "\(ctx.homeRoot)/.gemini/settings.json",
            startEvent: "SessionStart",
            endEvent: "SessionEnd",
            acquireCommand: ctx.hookCommand("acquire", tool: agent.rawValue),
            releaseCommand: ctx.hookCommand("release", tool: agent.rawValue),
        )
    }

    /// MCP is gated off until device-verified, per the project rule that only agents whose MCP
    /// config format we've confirmed return a shape. Gemini CLI *is believed* to read MCP servers
    /// from `mcpServers` in the same `~/.gemini/settings.json` it already holds hooks in — restore
    /// the shape below once that key + entry shape are verified on a real install:
    ///
    /// ```
    /// MCPServerShape(configPath: "\(ctx.homeRoot)/.gemini/settings.json",
    ///                serverName: HookContext.mcpServerName, entry: ctx.mcpEntry(tool: agent.rawValue))
    /// ```
    func mcpShape(_: HookContext) -> MCPServerShape? {
        nil
    }
}
