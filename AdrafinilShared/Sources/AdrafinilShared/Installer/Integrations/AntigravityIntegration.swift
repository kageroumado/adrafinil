import Foundation

/// Antigravity (Antigravity CLI `agy`, App, and IDE): `~/.gemini/config/hooks.json`,
/// `PreInvocation` → acquire (`--ttl 14400`), `Stop` → release (verified against Antigravity
/// CLI 1.5.14 and Antigravity App 2.36.0).
///
/// Antigravity's `hooks.json` maps top-level **hook names** to their event definitions, with flat
/// handler arrays for lifecycle events (no `hooks` wrapper or `matcher`, unlike `PreToolUse`/
/// `PostToolUse`):
///
/// ```json
/// {
///   "adrafinil": {
///     "PreInvocation": [ { "type": "command", "command": "…/adrafinil acquire --tool antigravity --ttl 14400" } ],
///     "Stop":          [ { "type": "command", "command": "…/adrafinil release --tool antigravity" } ]
///   }
/// }
/// ```
///
/// Because `"adrafinil"` is a dedicated top-level named hook, the key itself is the idempotency
/// handle (paralleling `MCPServerShape`) — install upserts only `"adrafinil"` and uninstall removes
/// only that key, leaving sibling named hooks untouched.
///
/// **Activity-scoped, not session-scoped** (like Claude Code, Codex, Cursor, and Devin):
/// `PreInvocation` fires before each model call (idempotent re-acquire refreshes `lastActivityAt`
/// and the TTL), and `Stop` fires when the execution loop yields. When a turn backgrounds a
/// non-daemon command (`IsDaemon: false`) and yields to await completion, `Stop` carries
/// `fullyIdle: false`; `ReleaseCommand` keeps the hold across that wait and releases on the
/// follow-up `Stop` (`fullyIdle: true`) once the task finishes (verified on CLI 1.5.14; daemons
/// with `IsDaemon: true` still report `fullyIdle: true`). Subagents get their own `conversationId`
/// and emit independent `PreInvocation`/`Stop` hooks. There is no `UserPromptSubmit` or
/// `SessionEnd` event. Every hook payload uses protojson camelCase and carries `conversationId` on
/// stdin (read by `HookPayload.sessionID(in:)`), so the commands pass no positional session key.
/// Empty stdout with exit 0 is accepted cleanly on both `PreInvocation` and `Stop`.
///
/// **Process attachment and backstop TTL.** Hooks spawn under `agy` (official installer, `agy acp`,
/// and VS Code's `agy --hub`), `antigravity` (Homebrew `antigravity-cli` cask wrapper), or
/// `Antigravity.app/Contents/Resources/bin/language_server` (Antigravity App). On CLI runs, the
/// daemon's process-exit watcher covers `SIGINT` (which fires no `Stop`; verified) and the
/// CPU-idle sweep covers interrupted turns. In Antigravity App, one long-lived `language_server`
/// hub serves every conversation, sidecar, and persistent terminal — so a missed `Stop` is bounded
/// by a 4h `--ttl` (clamped by `manualHoldMaxHours`, refreshed on every `PreInvocation`, mirroring
/// `OpenCodeIntegration` and `PiIntegration`).
///
/// Antigravity App, CLI, and IDE all share `~/.gemini/config/hooks.json` and
/// `~/.gemini/config/mcp_config.json`, so one integration covers all three surfaces (mirroring
/// Devin). Detection checks their per-surface data directories under `~/.gemini/` plus
/// `/Applications/Antigravity.app`.
///
/// **MCP.** `~/.gemini/config/mcp_config.json` under `mcpServers` — verified against Antigravity
/// CLI 1.5.14, which pre-creates a 0-byte `mcp_config.json` on first run and loads `keep_awake`,
/// `release_awake`, and `awake_status` once registered.
struct AntigravityIntegration: AgentIntegration {
    let agent = AgentKind.antigravity

    /// Top-level named hook key in `~/.gemini/config/hooks.json`.
    static let hookName = "adrafinil"

    /// Backstop TTL on each `PreInvocation` acquire, refreshed before every model call and clamped
    /// by the daemon to `manualHoldMaxHours`. Sits above any single tool call or background-task
    /// wait (`fullyIdle: false`) while bounding a missed `Stop` under Antigravity App's shared
    /// `language_server` hub (mirroring `OpenCodeIntegration` and `PiIntegration`).
    static let holdTTLSeconds = 4 * 3_600

    func isDetected(_ ctx: HookContext) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "\(ctx.homeRoot)/.gemini/antigravity-cli")
            || fm.fileExists(atPath: "\(ctx.homeRoot)/.gemini/antigravity")
            || fm.fileExists(atPath: "\(ctx.homeRoot)/.gemini/antigravity-ide")
            || fm.fileExists(atPath: "/Applications/Antigravity.app")
    }

    func primaryConfigPath(_ ctx: HookContext) -> String {
        "\(ctx.homeRoot)/.gemini/config/hooks.json"
    }

    func install(_ ctx: HookContext, dryRun: Bool) throws -> HookInstaller.InstallResult {
        let path = primaryConfigPath(ctx)
        let existing = try ConfigFileIO.readJSONForUpdate(path)
        let before = existing ?? [:]
        var after = before
        after[Self.hookName] = canonicalEntry(ctx)

        let diff = ConfigFileIO.makeDiff(before: before, after: after)
        if !dryRun {
            try ConfigFileIO.ensureParentDir(of: path)
            try ConfigFileIO.writeJSON(after, to: path, replacing: existing)
        }
        return HookInstaller.InstallResult(
            summary: "wired PreInvocation acquire + Stop release hooks",
            diff: diff,
        )
    }

    func uninstall(_ ctx: HookContext, dryRun: Bool) throws -> HookInstaller.InstallResult {
        let path = primaryConfigPath(ctx)
        guard let existing = try ConfigFileIO.readJSONForUpdate(path),
              existing[Self.hookName] != nil else {
            return HookInstaller.InstallResult(summary: "nothing to remove", diff: "(unchanged)")
        }
        var dict = existing
        dict.removeValue(forKey: Self.hookName)

        let diff = ConfigFileIO.makeDiff(before: existing, after: dict)
        if !dryRun {
            try ConfigFileIO.writeJSON(dict, to: path, replacing: existing)
        }
        return HookInstaller.InstallResult(summary: "removed Antigravity hook entries", diff: diff)
    }

    func installState(_ ctx: HookContext) -> HookInstallState {
        switch ConfigFileIO.read(primaryConfigPath(ctx)) {
        case .missing:
            return .notInstalled
        case .unparseable:
            return .configUnreadable
        case let .object(dict):
            guard let raw = dict[Self.hookName] else { return .notInstalled }
            guard let installed = raw as? [String: Any] else { return .modifiedExternally }
            return NSDictionary(dictionary: installed).isEqual(to: canonicalEntry(ctx))
                ? .installed
                : .modifiedExternally
        }
    }

    /// MCP lives in `~/.gemini/config/mcp_config.json` under `mcpServers` — verified against
    /// Antigravity CLI 1.5.14, which loads it and exposes `keep_awake`/`release_awake`/`awake_status`.
    func mcpShape(_ ctx: HookContext) -> MCPServerShape? {
        MCPServerShape(
            configPath: "\(ctx.homeRoot)/.gemini/config/mcp_config.json",
            serverName: HookContext.mcpServerName,
            entry: ctx.mcpEntry(tool: agent.rawValue),
        )
    }

    private func canonicalEntry(_ ctx: HookContext) -> [String: Any] {
        [
            "PreInvocation": [
                [
                    "type": "command",
                    "command": ctx.hookCommand("acquire", tool: agent.rawValue, ttlSeconds: Self.holdTTLSeconds),
                ],
            ],
            "Stop": [
                ["type": "command", "command": ctx.hookCommand("release", tool: agent.rawValue)],
            ],
        ]
    }
}
