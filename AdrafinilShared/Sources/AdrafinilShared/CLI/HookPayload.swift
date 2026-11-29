import Foundation

/// Pure extraction of the identity fields Adrafinil keys holds on out of a hook's stdin JSON payload.
///
/// Every Claude-Code-style hook system (Claude Code, Codex, Gemini CLI, Cursor, Devin) invokes the
/// hook command with a JSON object on stdin carrying `session_id`; Antigravity uses protojson
/// camelCase and sends `conversationId` instead. Two identities matter to us:
///
///   - `session_id` / `conversationId` — the parent session/turn id, present on every hook.
///     `UserPromptSubmit`/`PreInvocation` and `Stop` key their per-turn hold on it.
///   - `agent_id` — a **sub-agent's own** id, present only on `SubagentStart`/`SubagentStop`. The
///     parent's `session_id` is *also* on those payloads, so a sub-agent hook that keyed on
///     `session_id` would collide with — and, being idempotent-by-key, wrongly release — the
///     parent's turn hold. Keying the sub-agent hold on `agent_id` gives it a distinct key that
///     survives the parent `Stop` and releases only on its own `SubagentStop`.
///
/// Verified against both agents' source: Claude Code (`src/utils/hooks.ts`, `SubagentStart`/
/// `SubagentStop` set `agent_id` while `createBaseHookInput` fills `session_id` with the *main*
/// session) and Codex/codex-rs (`hooks/src/schema.rs` `Subagent*CommandInput` carry `agent_id`
/// alongside `session_id`, from `thread_id()` vs the shared root `session_id()`). Both name the
/// field identically, so a single `agent_id` read covers Claude Code and Codex.
///
/// `PreToolUse` payloads also carry the tool call itself (`tool_name`, `tool_input`), which the
/// background-task hook reads to tell a backgrounded Bash command or a Monitor from a foreground call.
/// `PostToolUse` payloads carry the same `tool_use_id` as their `PreToolUse`, plus the tool's
/// `tool_response` — whose `backgroundTaskId` names the shell a backgrounded Bash command started.
///
/// This is the pure, testable core; `CLIStdin` reads the bytes off stdin and delegates here.
public enum HookPayload {
    /// The parent-session field on Claude-Code-style hook payloads.
    public static let sessionIDField = "session_id"
    /// Antigravity's camelCase equivalent of `session_id` (protojson encoding).
    public static let conversationIDField = "conversationId"
    /// The sub-agent-id field on `SubagentStart`/`SubagentStop` payloads.
    public static let agentIDField = "agent_id"
    /// The nested container of a tool call's raw input arguments on a `PreToolUse` payload.
    public static let toolInputField = "tool_input"
    /// The Bash tool's flag that launches a command in the background.
    public static let runInBackgroundField = "run_in_background"
    /// The name of the tool a `PreToolUse` payload is about.
    public static let toolNameField = "tool_name"
    /// Claude Code's Monitor tool: a background watch that streams a command's (or WebSocket's)
    /// output back to the agent as events until it ends or its deadline passes.
    public static let monitorToolName = "Monitor"
    /// The Monitor tool's deadline, in milliseconds.
    public static let timeoutMsField = "timeout_ms"
    /// The Monitor tool's legacy no-deadline flag (runs until stopped or the session ends).
    public static let persistentField = "persistent"
    /// The id Claude Code gives one tool call. Identical on its `PreToolUse` and `PostToolUse`.
    public static let toolUseIDField = "tool_use_id"
    /// The nested result of a tool call on a `PostToolUse` payload.
    public static let toolResponseField = "tool_response"
    /// The id of a Bash command launched with `run_in_background`, in its `tool_response`.
    public static let backgroundTaskIDField = "backgroundTaskId"
    /// Antigravity's `Stop` boolean: `true` once both the turn and all non-daemon background tasks
    /// have finished, `false` when the turn yielded while background tasks are still running.
    public static let fullyIdleField = "fullyIdle"
    /// Antigravity's `Stop` termination reason (`NO_TOOL_CALL`, `USER_CANCELED`, `ERROR`, …).
    public static let terminationReasonField = "terminationReason"
    /// Optional error message carried on a failed `Stop` payload.
    public static let errorField = "error"

    /// How long a Monitor call may run, read from its `PreToolUse` payload.
    public enum MonitorDeadline: Equatable {
        /// The monitor is killed after this many seconds (`timeout_ms`), if it hasn't ended first.
        case seconds(TimeInterval)
        /// `persistent: true` — no deadline of its own.
        case persistent
    }

    /// The parent session id from a hook payload (`session_id`, or Antigravity's camelCase
    /// `conversationId`), or nil when the bytes aren't a JSON object with a non-empty string at
    /// either key.
    public static func sessionID(in data: Data) -> String? {
        string(forField: sessionIDField, in: data)
            ?? string(forField: conversationIDField, in: data)
    }

    /// The sub-agent's own `agent_id` from a `SubagentStart`/`SubagentStop` payload, or nil when the
    /// bytes aren't a JSON object with a non-empty string at that key (e.g. a non-sub-agent hook).
    public static func agentID(in data: Data) -> String? {
        string(forField: agentIDField, in: data)
    }

    /// Whether a `PreToolUse` Bash payload carries `tool_input.run_in_background == true`.
    ///
    /// `tool_input` is the raw argument object the model passed the tool (verified against Claude
    /// Code 2.1.201: the Bash tool's schema declares `run_in_background` as an optional boolean, so
    /// when the model sets it, it lands here). Returns false when the field is absent, not a bool,
    /// `tool_input` isn't a nested object, or the payload isn't a JSON object at all — so a
    /// foreground Bash call, or any non-Bash tool, reads as "not background" and places no hold.
    /// Only Claude Code emits this cleanly; Codex models background shells as a separate
    /// `exec_command`/`write_stdin` PTY yield with no equivalent pre-tool boolean (see
    /// `BackgroundBashHold`), so it never reaches here.
    public static func runInBackground(in data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let toolInput = obj[toolInputField] as? [String: Any],
              let flag = toolInput[runInBackgroundField] as? Bool else { return false }
        return flag
    }

    /// The deadline of a `PreToolUse` Monitor call, or nil when the payload isn't one.
    ///
    /// Verified against Claude Code 2.1.296: a hook matched to `Monitor` receives
    /// `tool_name: "Monitor"` and the model's raw `tool_input` — `timeout_ms` (default 300000, at most
    /// 3600000) and, on builds that still offer it, `persistent`. An absent or non-numeric
    /// `timeout_ms` reads as the tool's default, and an over-long one as its maximum, so the hold
    /// never outlasts what Claude Code itself would allow.
    public static func monitorDeadline(in data: Data) -> MonitorDeadline? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj[toolNameField] as? String == monitorToolName else { return nil }
        let toolInput = obj[toolInputField] as? [String: Any] ?? [:]
        if toolInput[persistentField] as? Bool == true { return .persistent }
        let defaultMs: Double = 300_000
        let maxMs: Double = 3_600_000
        let ms = (toolInput[timeoutMsField] as? NSNumber)?.doubleValue ?? defaultMs
        let clamped = ms.isFinite && ms > 0 ? min(ms, maxMs) : defaultMs
        return .seconds(clamped / 1_000)
    }

    /// The `tool_use_id` a `PreToolUse`/`PostToolUse` payload carries, or nil when absent or empty.
    public static func toolUseID(in data: Data) -> String? {
        string(forField: toolUseIDField, in: data)
    }

    /// The `(tool_use_id, backgroundTaskId)` of a `PostToolUse` Bash call that started a background
    /// shell, or nil. Nil for foreground calls, so the hook can exit without touching the daemon.
    public static func backgroundBashTask(in data: Data) -> (toolUseID: String, taskID: String)? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj[toolNameField] as? String == "Bash",
              let toolInput = obj[toolInputField] as? [String: Any],
              toolInput[runInBackgroundField] as? Bool == true,
              let toolResponse = obj[toolResponseField] as? [String: Any],
              let taskID = toolResponse[backgroundTaskIDField] as? String, !taskID.isEmpty,
              let useID = toolUseID(in: data) else { return nil }
        return (useID, taskID)
    }

    /// Whether an Antigravity `Stop` payload says the conversation yielded while non-daemon
    /// background tasks are still running (`fullyIdle == false`), so releasing the turn's wake hold
    /// now would let a lid-closed Mac sleep mid-task.
    ///
    /// Verified against Antigravity CLI 1.5.14: when an agent backgrounds a normal command
    /// (`IsDaemon: false`) and yields to await its completion notification, `Stop` fires with
    /// `fullyIdle: false` and `terminationReason: "NO_TOOL_CALL"`; once the task finishes,
    /// Antigravity wakes the conversation (`PreInvocation`) and fires a final `Stop` with
    /// `fullyIdle: true`. Long-running daemons (`IsDaemon: true`) still emit `fullyIdle: true`, so
    /// deferring release here does not pin sleep for dev servers. Returns `false` whenever
    /// `fullyIdle` is absent or `true`, or when the turn was canceled (`USER_CANCELED`) or errored
    /// (`ERROR` / non-empty `error`), so aborted turns and other agents always release as usual.
    public static func hasActiveBackgroundTasks(in data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fullyIdle = obj[fullyIdleField] as? Bool,
              !fullyIdle else { return false }
        if let reason = obj[terminationReasonField] as? String,
           reason == "USER_CANCELED" || reason == "ERROR" {
            return false
        }
        if let error = obj[errorField] as? String, !error.isEmpty {
            return false
        }
        return true
    }

    /// A non-empty string value at `field` in a top-level JSON object, or nil. An empty string reads
    /// as absent — a hook whose expansion came up empty must yield "no id", not the id `""`.
    public static func string(forField field: String, in data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = obj[field] as? String,
              !value.isEmpty else { return nil }
        return value
    }
}
