import Foundation

/// Mistral Vibe: `~/.vibe/hooks.toml`, three `[[hooks]]` tables — `pre_agent` → acquire,
/// `post_agent` → release, `session_end` → release. Verified against Vibe Desktop 1.9.0 (agent core
/// `mistral_vibe` 3.2.2):
///
/// 1. **Hooks are always on.** There is no experimental flag — `enable_experimental_hooks` does not
///    exist, and writing it into `config.toml` only produces an "ignored setting" warning. So this
///    integration never touches `config.toml`.
/// 2. **Turn-scoped, session id on stdin.** `pre_agent`/`post_agent` fire once per turn (the
///    `pre_llm`/`post_llm` pair fires around every model call, which would churn). The payload is one
///    JSON object on stdin carrying `session_id`, which the CLI reads, so acquire→release brackets
///    each turn on an id-keyed idempotent hold, like Claude Code. Sub-agents inherit the hook config
///    and run under their own `session_id`, so the turn hooks use `match = "main"`: with `"*"` each
///    sub-agent turn took its own hold and none was seen releasing in a live check.
/// 3. **Event is `post_tool`, never `after_tool`.** Older third-party Vibe integrations still use the
///    removed name; this one doesn't hook tool events at all.
/// 4. **stdout is a control channel.** Vibe parses a JSON object printed on exit 0 as a decision
///    (`allow`/`deny`, …) that can alter the turn. The CLI only ever writes to stderr, and each
///    command also redirects stdout to `/dev/null` so that holds even if that changes. A non-zero
///    exit or a timeout makes the hook "fail" — Vibe fails open with a warning — but the CLI already
///    exits 0 on every failure, and `timeout` is kept short.
/// 5. **`notification` is deliberately not hooked.** It is non-blocking and its `turn_completed` /
///    `turn_failed` types are a fine idle signal, but the event also carries `approval_requested`
///    and `question_asked`, and a hook command can't filter on the payload. Releasing on those would
///    drop the hold with nothing to re-acquire it once the user answers.
/// 6. **`session_end` never fires on a crash or kill**, and nothing here proves `post_agent` fires on
///    an interrupted turn, so the acquire carries a 4h `--ttl` (refreshed each turn) next to the
///    daemon's process-exit and CPU-idle nets.
/// 7. **Hooks load at session start.** Entries added while a conversation is running only take effect
///    in the next one.
///
/// The hook `command` runs via `/bin/sh` in the *session's* cwd, so the CLI is referenced by
/// absolute path (it is already, by `HookContext.quotedCLI`).
struct VibeIntegration: AgentIntegration {
    let agent = AgentKind.vibe

    /// Backstop TTL on each acquire, refreshed per turn. Sits well above any real single turn; the
    /// dead-process and CPU-idle nets are the working cleanup and this only bounds a missed release.
    static let holdTTLSeconds = 4 * 3_600

    /// Hook timeout, seconds. The CLI answers in milliseconds; Vibe's default is 60 and an overrun
    /// kills the process tree, so anything slow should fail fast instead.
    static let hookTimeoutSeconds = 10.0

    /// `match` for the turn hooks. Live check: with `"*"`, sub-agent turns fired `pre_agent` under
    /// new session ids every few seconds and none was observed releasing. `"main"` is the filter
    /// other Vibe hook integrations use to target only the top-level agent.
    static let turnMatch = "main"

    func isDetected(_ ctx: HookContext) -> Bool {
        if FileManager.default.fileExists(atPath: "\(ctx.homeRoot)/.vibe") { return true }
        if FileManager.default.fileExists(atPath: "\(ctx.homeRoot)/Applications/Vibe.app") { return true }
        // `/Applications` isn't under an injected home, so only consult it for the real one. Vibe
        // Desktop creates `~/.vibe` lazily, so a fresh install may have the app and no directory yet.
        return ctx.homeRoot == NSHomeDirectory() && FileManager.default.fileExists(atPath: "/Applications/Vibe.app")
    }

    func primaryConfigPath(_ ctx: HookContext) -> String {
        "\(ctx.homeRoot)/.vibe/hooks.toml"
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

    private func shape(_ ctx: HookContext) -> VibeHooksShape {
        // The session id comes from stdin (`session_id`), so neither command passes one.
        let acquire = ctx.hookCommand("acquire", tool: agent.rawValue, ttlSeconds: Self.holdTTLSeconds) + " >/dev/null"
        let release = ctx.hookCommand("release", tool: agent.rawValue) + " >/dev/null"
        return VibeHooksShape(
            configPath: primaryConfigPath(ctx),
            entries: [
                .init(
                    name: "adrafinil-acquire",
                    type: "pre_agent",
                    command: acquire,
                    timeoutSeconds: Self.hookTimeoutSeconds,
                    description: "Adrafinil: keep the Mac awake while Mistral Vibe is working",
                    match: Self.turnMatch,
                ),
                .init(
                    name: "adrafinil-release",
                    type: "post_agent",
                    command: release,
                    timeoutSeconds: Self.hookTimeoutSeconds,
                    description: "Adrafinil: let the Mac sleep when the turn ends",
                    match: Self.turnMatch,
                ),
                .init(
                    name: "adrafinil-session-end",
                    type: "session_end",
                    command: release,
                    timeoutSeconds: Self.hookTimeoutSeconds,
                    description: "Adrafinil: let the Mac sleep when the session ends",
                ),
            ],
        )
    }
}
