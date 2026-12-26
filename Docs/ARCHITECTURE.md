# Adrafinil — Architecture

> How Adrafinil is built — runtime components, the sleep-blocking mechanism, detection, the assertion lifecycle, and the Xcode project layout. For the user-facing pitch and feature list, see the [README](../README.md).

Adrafinil prevents system sleep — including clamshell (lid-closed) sleep — only while an AI coding agent has an active session. This document describes the runtime components, the sleep-blocking mechanism, how agent activity is detected, and the assertion lifecycle and safety cutouts.

---

## 1. Components

Three runtime components plus a CLI, across three privilege tiers:

```
┌────────────────────────────────────────────────────────────────────┐
│  Adrafinil.app  (menu bar app, user-facing)                        │
│  • Status item, settings window, installer GUI, lid-open summary   │
│  • Talks to the daemon over XPC; a pure view layer                 │
└───────────────────────┬────────────────────────────────────────────┘
                        │ XPC (NSXPCConnection)
                        ▼
┌────────────────────────────────────────────────────────────────────┐
│  AdrafinilDaemon  (LaunchAgent, runs as user, always-on)           │
│  • Reference-counted assertion registry                            │
│  • Process watchers (kqueue NOTE_EXIT + periodic sweep)            │
│  • Thermal monitor (SMC)  • Lid-state monitor (IORegistry)         │
│  • Low-battery monitor    • Lid-close chime  • wake re-assertion   │
│  • Listens on ~/Library/Application Support/Adrafinil/cli.sock     │
└───────────────────────┬────────────────────────────────────────────┘
                        │ XPC (privileged Mach service)
                        ▼
┌────────────────────────────────────────────────────────────────────┐
│  AdrafinilHelper  (SMAppService LaunchDaemon, root)                │
│  • The ONLY component that touches sleep-blocking APIs             │
│  • setSleepBlocked(Bool) + sleepBlockedState/version (read-only)   │
│  • Authorizes callers via a code-signing requirement check        │
└────────────────────────────────────────────────────────────────────┘

  adrafinil  (CLI, ships inside the .app, symlinked onto PATH)
  • acquire / release / status / install-hooks / uninstall-hooks /
    daemon-status / version  • connects to the daemon socket; <50ms round-trip
```

Bundle identifiers: app `glass.kagerou.adrafinil`, daemon `…​.daemon`, helper `…​.helper`, CLI `…​.cli` (ships as the lowercase `adrafinil` binary).

### Why three tiers

- **The helper must be privileged** to call sleep-blocking APIs, so it's kept tiny and audited: one mutating endpoint (`setSleepBlocked(Bool)`) plus read-only introspection. It holds **no** policy.
- **The daemon runs as the user** so it can watch user-owned processes, write logs under `~/Library/Application Support`, and receive per-user lid notifications. It's always-on (not just when the app is open) so agents can call `adrafinil acquire` even with no menu bar app running. **All policy lives here** — ref counting, thermal, idle, lid, battery.
- **The app is user-facing** and may quit/relaunch freely; keeping state in the daemon makes it a pure view layer.

---

## 2. Sleep-blocking mechanism

`IOPMAssertionCreateWithName` with the public assertion types (and therefore `caffeinate`) does **not** override clamshell sleep — its own header says "the system may still sleep for lid close." So two mechanisms compose, both held by the helper:

1. **Idle system sleep** (lid open) — a standard reference-counted `IOPMAssertion` (`kIOPMAssertPreventUserIdleSystemSleep`). The kernel auto-releases it if the helper dies. Visible in `pmset -g assertions`.
2. **Clamshell (lid-closed) sleep** — the global `SleepDisabled` power setting, applied by shelling out to `pmset -a disablesleep 1`.

> **Empirical note (macOS 26.3, real-device tested).** Three cleaner in-process mechanisms were each tried and **none** keep a displayless lid-closed Mac awake:
> - Private `RootDomainUserClient` selector 12 (`setClamShellSleepDisable`) — returns success, Mac **still sleeps** (it governs the external-display "clamshell mode" path, not no-display lid-close).
> - Public `IORegistryEntrySetCFProperty(IOPMrootDomain, "SleepDisabled", …)` — `kIOReturnNotPermitted` even as root.
> - `IOPMSetSystemPowerSetting("SleepDisabled", …)` — the per-key call `pmset`'s disablesleep path makes; called alone it returns success but `pmset -g` still shows `SleepDisabled 0` and the Mac sleeps. `pmset` coordinates `IOPMSetPMPreferences` + activation around it, which the single call doesn't reproduce.
>
> Only the full `pmset -a disablesleep 1` was verified to keep the Mac awake (lid closed, no external display, on battery). It is blunt — global, also suppresses idle sleep, persists in the power-management prefs until cleared — but it is the path that works, and it's Apple's own tested implementation. It runs only on block-state flips, so the subprocess cost is negligible.

`disablesleep` is **not** cleared on crash and can reset across a sleep/wake cycle. Several layers make sure it can never be stranded:

- the helper clears it on release, on startup (crash recovery; `RunAtLoad` so this runs at boot, before any login), and on **SIGTERM** (machine shutdown / unregister);
- the daemon clears it on its own SIGTERM (`launchctl bootout`, logout) with a bounded wait;
- the helper has a **dead-man switch**: if the last daemon connection drops while blocked and none returns within 60 s (daemon SIGKILLed at logout), it clears the block itself;
- while blocking, the daemon **re-pushes the blocked state every 60 s** (the helper's `set(true)` re-runs the full mechanism), healing a failed `pmset`, a raced helper relaunch, or a kernel reset that the wake notification missed;
- `pmset` itself runs under a 10 s watchdog so a wedged invocation can't deadlock the helper's policy lock.

**Failure mode**: if the helper crashes while sleep is blocked, the daemon detects it (XPC invalidation) and respawns it; on respawn the helper clears any stale `disablesleep` before re-applying the current state. Worst case: a brief window where sleep is allowed. Acceptable.

---

## 3. Detection — how the daemon knows agents are active

### 3.1 Primary: hooks

The daemon doesn't detect agents directly. Each agent's hook system calls the CLI:

```sh
adrafinil acquire <session-key> --tool <tool> [--reason <text>] [--ttl <seconds>]   # on session start
adrafinil release <session-key>                                                     # on session end
```

The daemon refcounts by session key. **Session id resolution**: the CLI prefers the `session_id` (or Antigravity's camelCase `conversationId`) field from the JSON the hook receives on stdin (read by `CLIStdin`), and falls back to a positional arg from a shell env-var expansion. Every Claude-Code-style hook delivers the stdin JSON, so stdin is the reliable, agent-agnostic source — avoiding per-agent env-var naming pitfalls (Claude is `CLAUDE_CODE_SESSION_ID`, not `CLAUDE_SESSION_ID`; Codex exposes `CODEX_THREAD_ID` and documents only the stdin field).

Integrations live in `AdrafinilShared/.../Installer/Integrations/`, one file per agent, each conforming to `AgentIntegration` and delegating to a shared building block (`NestedJSONHookShape`, `FlatJSONHookShape`, `ShellWrapper`, or `FilePlugin`). Adding an agent is a single new file plus one line in the `AgentIntegrations` registry.

### 3.2 Tier-1 agents (full hook support)

These support shell-command hooks with a session-start and (mostly) a session-end event:

| Tool | Config path | Start event | End event |
|------|-------------|-------------|-----------|
| Claude Code | `~/.claude/settings.json` | `UserPromptSubmit` + `SessionStart`[`clear`] | `Stop` + `Notification`[`idle_prompt`] + `SessionEnd` |
| Codex | `~/.codex/hooks.json` | `UserPromptSubmit` | `Stop` |
| Cursor | `~/.cursor/hooks.json` | `beforeSubmitPrompt` (`--ttl 3600`) | `stop` |
| Gemini CLI | `~/.gemini/settings.json` | `SessionStart` | `SessionEnd` |
| Devin | `~/.config/devin/config.json` | `UserPromptSubmit` | `Stop` + `SessionEnd` |
| Antigravity | `~/.gemini/config/hooks.json` | `PreInvocation` (`--ttl 14400`) | `Stop` |

Claude Code, Codex, Gemini CLI, and Devin share a nested JSON shape (`{"hooks": {event: [{"hooks": [{type, command}]}]}}`); Cursor uses a flatter shape (`{"command": …}` entries directly); Antigravity maps top-level named hooks (`{"adrafinil": {"PreInvocation": [{"type": "command", "command": …}], "Stop": […]}}`) and sends camelCase `conversationId` on stdin. Only Claude Code also exposes a real session-id env var; the others deliver the id only on stdin.

**Claude Code holds are activity-scoped** (others are still session-scoped). It acquires on
`UserPromptSubmit` (a turn begins) and releases on `Stop` (the agent finishes responding,
`reason: 'completed'` in the query loop), so an open-but-idle session at the prompt holds nothing
and the Mac can sleep — only an actively-working turn keeps it awake. An **Esc-interrupt** is the one
turn-end that fires no `Stop` (the abort short-circuits it), and Claude Code has no interrupt hook.
The reliable catch is the daemon's **CPU-idle sweep** (§4): an interrupted session's process tree
drops to ~idle and the sweep releases it after the idle window. The `Notification`-matched-`idle_prompt`
release hook is a best-effort fast-path (Claude's "waiting for input" notification is gated by
version/focus/channel and often doesn't fire, so it isn't relied upon). The process-exit watcher
(§3.4) covers a terminal closed mid-turn. A `SessionEnd` → release covers **in-process session
retirement** (issue #19): `/clear`, in-REPL `/resume`/`/fork`, and clear-context plan approval all
end session A and mint a new UUID in the same process — with no `Stop` for A on the plan-approval
path — and `SessionEnd` fires exactly at that boundary carrying the retiring id, so the old hold is
released instead of lingering as a phantom until the CPU-idle sweep. Its companion
`SessionStart`[matcher `clear`] → acquire covers the post-clear plan run, whose first message
bypasses `UserPromptSubmit`; other `SessionStart` sources stay unhooked (they land at an idle
prompt, where holding would re-introduce the whole-session hold this integration moved away from).
**Codex, Cursor, Devin, and Antigravity are turn-scoped too** (verified events: Codex `UserPromptSubmit`/`Stop`,
issue #2; Cursor `beforeSubmitPrompt`/`stop`, issue #15; Devin `UserPromptSubmit`/`Stop` plus a
release-only `SessionEnd` for a session that ends without a `Stop`, verified against Devin CLI
3000.11.3 — like Claude Code, an interrupted Devin turn fires no `Stop` (verified), so the CPU-idle
sweep releases it; the same wiring covers Devin Desktop's "Devin Local" agent too — its bundled
`devin acp` reads the same user config, and since one long-lived `devin acp` serves every chat,
turn holds attach to that shared process: `Stop` releases them, and a chat-UI cancel (which fires
no `Stop`) is caught by the CPU-idle sweep once the process idles between turns; verified on
Desktop 3.10.48, so unlike Cursor no TTL is needed; Antigravity `PreInvocation` (`--ttl 14400`) /
`Stop` under a top-level `"adrafinil"` named hook in `~/.gemini/config/hooks.json`, verified
against Antigravity CLI 1.5.14 and Antigravity App 2.36.0 — hooks run under `agy` (official
installer / ACP / VS Code hub), `antigravity` (Homebrew cask wrapper), or
`Antigravity.app/Contents/Resources/bin/language_server` (App backend); `Stop` defers release when
`fullyIdle` is `false` (non-daemon background task still running, releasing on the follow-up
`fullyIdle: true` `Stop`; daemons still report `fullyIdle: true`); `SIGINT` fires no `Stop` and is
caught by process-exit / CPU-idle release on CLI runs, while the 4h `--ttl` (refreshed on each
`PreInvocation`) bounds a missed `Stop` under the App's shared `language_server` hub; the same
`~/.gemini/config/hooks.json` and `mcp_config.json` are shared by Antigravity CLI, App, and IDE). Cursor's acquire additionally carries a
`--ttl`: its holds attach to the single long-lived Cursor app process, which neither the process-exit
watcher nor the CPU-idle sweep can catch (the app's own UI keeps the tree busy), so the TTL —
refreshed each prompt — is the stale-hold backstop. Gemini's per-turn event names aren't
device-verified yet, so it stays session-scoped with the CPU-idle sweep as its idle backstop.

### 3.3 Tier-2 agents (partial / non-trivial integration)

| Tool | Strategy |
|------|----------|
| Aider | No hooks. A shell alias in `~/.zshrc`/`~/.bashrc` wraps `aider` with acquire/release (`~/.local/bin/aider-adrafinil`). |
| Hermes | A **shell hook** in `~/.hermes/config.yaml` (`hooks.on_session_start`/`on_session_end`), plus an approval in `~/.hermes/shell-hooks-allowlist.json` (first-use consent). Runs in CLI + Gateway; session id on stdin. Device-verified — Hermes's other two hook systems (Python plugins, gateway-only `HOOK.yaml`) don't fit. |
| OpenCode | TS plugin at `~/.config/opencode/plugins/adrafinil.ts`, turn-scoped in every mode (TUI, `serve`, `web`, `acp`), because one long-lived server can host every session and never exits. One `default` export serves both plugin APIs: 1.x reads `server()` and holds from `session.status` busy to idle (id = `event.properties.sessionID`); 2.x reads `{ id, setup }` and holds from `session.execution.started` to its succeeded/failed/interrupted (id = `event.data.sessionID`). `session.deleted` releases too, and a 4h `--ttl` refreshed per turn is the backstop. |
| Cline | Shell-alias wrapper in `~/.zshrc`/`~/.bashrc`. Limited: misses in-editor VS Code sessions — Cline's native `~/Documents/Cline/Rules/Hooks/` would be the proper path. |
| Pi | TS extension at `~/.pi/agent/extensions/adrafinil.ts`. Turn-scoped: acquire on `agent_start`, release on `agent_settled` (not `agent_end` — Pi may still auto-retry/compact/continue), with `session_shutdown` as a safety net. Id = session file path, pid for ephemeral sessions. The acquire passes `--pid` (the extension runs in-process, so `process.pid` is the Node-hosted Pi the executable-path walk can't find) and a 4h `--ttl` refreshed per turn; the CLI also falls back to an argv-based ancestor walk gated on Pi's `AI_AGENT`/`PI_CODING_AGENT` env markers, for extensions predating `--pid`. |
| Mistral Vibe | Three `[[hooks]]` tables in `~/.vibe/hooks.toml`, named `adrafinil-acquire` (`pre_agent`), `adrafinil-release` (`post_agent`) and `adrafinil-session-end` (`session_end`); session id on stdin. Hooks are always on in Vibe (no config flag; `config.toml` is never touched) and load at session start, so only new conversations pick them up. Merged at the line level — no TOML dependency — so the user's own hooks (e.g. WakaTime) survive install/uninstall byte-for-byte. Commands redirect stdout to `/dev/null` because Vibe parses JSON on stdout as a control decision. `notification` is not hooked: it also carries `approval_requested`/`question_asked`, and a hook can't filter on the payload. The acquire carries a 4h `--ttl` since `session_end` never fires on a crash. |
| FreeMilk | No hooks. The daemon watches `<app support>/FreeMilk/PCChats` with one file-level FSEvents stream (`kFSEventStreamCreateFlagFileEvents`), re-reading only the chats whose paths changed (off the MainActor) and caching the FreeMilk pid: a chat whose `checkpoint.stage` is not `readyForNextRound` (or that has a pending tool) holds `free-milk:<chat-id>` for the FreeMilk process, and releases when every chat is back at its prompt or FreeMilk quits. A half-written `resumable.json` keeps the chat's previous session; only a removed chat directory drops it. Until FreeMilk is installed a directory-level stream watches `/Applications` and `~/Applications` for `FreeMilk.app`; once installed but before its support folder exists, a directory-level stream watches `~/Library/Application Support` so a later launch begins tracking without a daemon restart. A 10-second sweep stats working state files, re-reads only changed ones, and refreshes the hold only while one is held; a working state file unchanged for 10 minutes is treated as an abandoned turn and released as `.holdExpired`. The Settings toggle pauses the monitor through a `free-milk.disabled` marker in Adrafinil's support directory. |

### 3.4 Fallback: process sniffing

The daemon maps known agent binary names to their `AgentKind` (`AgentKind.byBinaryName`). A kqueue watcher fires `NOTE_EXIT` on watched PIDs; a periodic sweep (every 30s) catches anything launched between events and re-arms watches. This both force-releases assertions when an owning process dies without firing its end hook, and optionally (off by default) auto-acquires for sniffed agents with no hook installed. Auto-acquire dedupes same-kind ancestor/descendant pairs (`SniffCandidates`) — e.g. Devin's `devin` wrapper and its `devin acp` child are one session — so it holds only for the uncovered representative rather than double-holding a pair.

### 3.5 Codex special case

Verified against Codex 0.135.0 on a real device:

1. **No session-end hook.** `Stop` fires per *turn*, not at session end, and there's no session-end event. So Adrafinil installs **only** a `SessionStart` → acquire hook and releases on process exit (§3.4). A `Stop` → release would drop the assertion after the first turn.
2. **Hooks fire only in the interactive TUI — not `codex exec`.** The non-interactive path doesn't engage the hook runtime. So for `codex exec`, capture relies on process-sniffing (the daemon sees the `codex` process and auto-acquires). This makes process-sniffing the recommended capture mode for Codex.
3. **Hook trust.** Codex won't run a command hook until its exact definition is trusted (hash-based) via `/hooks` in the TUI. Adrafinil can't trust on the user's behalf, so the installer surfaces this.

### 3.6 Subagent and resume semantics

For Claude Code, every turn re-fires `UserPromptSubmit` → acquire and `Stop` → release on the *same* session key, so a multi-turn session cycles acquire→release→acquire harmlessly. Backgrounded subagents get their own `<tool>:<agent_id>` hold via `SubagentStart`/`SubagentStop --subagent`, keyed on the stable `agent_id` from stdin — deliberately not the session id, because background agents survive `/clear` and keep running under the *new* session id while their `agent_id` stays fixed; `SessionEnd` therefore releases only the retiring session's own key and never touches agent-keyed holds. For the session-scoped agents, `SessionStart` fires on resume and clear, and subagents fire their own start/end. Reference counting handles all of it: each acquire is keyed by `(tool, session_key)`, release with the same key is idempotent, a re-acquire of a live key just refreshes its activity timestamp, and releases for unknown keys are warnings, not errors.

---

## 4. Assertion lifecycle and safeties

### 4.1 State

```swift
struct Assertion {
    let key: String          // tool:session_id
    let tool: String
    let reason: String?
    let pid: pid_t           // caller PID
    let processName: String  // resolved from PID
    let acquiredAt: Date
    var lastActivityAt: Date // advanced by the CPU sampler
    var expiresAt: Date?     // set when --ttl is passed
}
```

`AssertionRegistry` is an actor; `isBlocking` is `!assertions.isEmpty`. It emits the new value of `isBlocking` on an `AsyncStream` whenever it flips. The daemon iterates that single stream and drives the helper serially, so the helper never sees a stale or out-of-order value. `isBlocking` true → `setSleepBlocked(true)`; false → `setSleepBlocked(false)`.

### 4.1b Display-class holds

Adrafinil's default keeps the **system** awake while letting the **display** sleep — correct for
a headless coding agent, and exactly wrong for an agent that reads the screen: when the display
sleeps, every app's accessibility tree collapses to the bare application element, so a
system-only hold keeps the machine on while blinding the agent. An assertion can therefore opt
into the display class (`holdsDisplay`, via `--display` on `hold`/`acquire` or the MCP tool's
`keep_display_awake`), composed by the daemon exactly like the blocking decision:

- block system sleep ⇐ any active assertion (unchanged)
- hold display awake ⇐ any active assertion with `holdsDisplay`

The display assertion (`PreventUserIdleDisplaySleep`) lives **in the daemon, not the privileged
helper** — it needs no root, and the helper's root surface stays minimal. Acquiring it also
**wakes** the display if it is dark (`IOPMAssertionDeclareUserActivity`, the one call that
relights it — an assertion only prevents *future* sleep), and the 60s reconcile plus the wake
re-assertion (§4.5) relight it again if a sleep/wake cycle darkened the panel. Because the
class is composed from the assertions themselves, every release path — including pause and the
thermal/low-battery cutouts — drops it with no extra bookkeeping: the safety nets outrank the
hold, since an agent that cannot see is recoverable and a cooked machine is not. Display class
is sticky per key (a re-acquire without the flag never downgrades a hold mid-work), the wire
reply echoes `displayApplied` so version skew is visible (an old daemon omits it and the CLI
warns instead of silently not protecting the display), and status warns when a display hold is
active behind a closed lid with no other display attached — the agent behind it is blind there.

### 4.2 Idle release

A periodic check (every 30s) releases an assertion when: its owning PID is gone; its process *tree* has stayed below a CPU-rate threshold (default 3% of a core) for ≥ `idleReleaseSeconds` (default 90, configurable); or its `--ttl` deadline has passed. This is the reliable Esc-interrupt catch. CPU is sampled with `proc_pidinfo(PROC_PIDTASKINFO)` summed over the agent process and all descendants (so a long tool call with a busy child still reads as active), and turned into a *rate* between ticks — an absolute-change rule would never fire, because an idle `claude` TUI still burns ~1% CPU. A max-age backstop releases assertions with an unresolved PID and a missed end hook so a leak can't pin sleep forever.

### 4.3 Thermal cutout

While the lid is closed AND ≥1 assertion is held, the daemon polls the SMC (sensor `TC0P`, CPU proximity; threshold 80°C default, configurable 70–95°C). Once the reading has stayed at or above the threshold for four polls in a row (`ThermalCutoutDebouncer`, ~45 s at the 15 s poll; a single hot reading just after the lid closes on a busy Mac is ordinary open-lid heat) it releases **all** assertions, logs a `thermalCutout` event, allows sleep, and records a cutout entry for the lid-open summary — so a bag-bound Mac can't cook itself. SMC access is public API (open `AppleSMC`, keyed read), no entitlements.

A fired cutout (thermal or low-battery) **latches** (`CutoutLatch`): the still-running agent's next hook event would otherwise re-acquire within seconds and the system would oscillate acquire → cutout → release → re-acquire. While latched, acquires are rejected (with the reason on the wire). The latch clears when the hazard genuinely recedes — temperature at least 5°C under the threshold, back on AC or charge 5% over the threshold — or when the lid opens.

### 4.4 Lid-close audio cue

Lid-state changes are observed via IORegistry notifications on `AppleClamshellState`. On open → closed with `isBlocking == true`, a short synthesized two-tone descending chime (G5 → D5, ~0.4s) plays — recognizably intentional rather than a system error sound, generated at runtime (no bundled audio file). It respects system volume and skips if muted; the user can instead pick a built-in macOS system sound. On closed → open after a held period, the lid-open summary is shown.

### 4.5 Wake re-assertion

`disablesleep` can be reset by the kernel across a sleep/wake cycle. The daemon registers for system power notifications (`IORegisterForSystemPower`) and, on `kIOMessageSystemHasPoweredOn`, re-pushes the current blocking state to the helper. The helper's `set` is idempotent, so this is a no-op when nothing was lost and a repair when it was.

### 4.6 Low-battery cutout

The battery sibling of the thermal cutout: because `disablesleep` blocks the global sleep flag, a kept-awake lid-closed Mac on battery would otherwise drain to a hard shutdown. While **on battery** AND lid closed AND ≥1 assertion is held, the daemon polls the internal battery (`IOPSCopyPowerSourcesInfo`; threshold 20% default, configurable 5–50%). On crossing it releases **all** assertions, logs a `lowBatteryCutout` event, allows sleep, and records a cutout entry — so normal low-power sleep takes over with charge to spare. On AC there's no drain risk, so it never fires. The decision lives in `LowBatteryCutoutEvaluator` (unit-tested).

### 4.7 Power-adapter hold (opt-in)

With `keepAwakeOnPowerAdapter` on, the daemon keeps one hold of its own (`power:adapter`, a
reserved key namespace external acquires can't use) while the internal battery reports the power
adapter, so a lid-closed MacBook on AC stays awake with no agent working. The low-battery monitor's
IOKit power-source notification is its trigger, so it costs no extra wakeups. The decision lives in
`PowerAdapterHold.decide` (unit-tested):

- placed when the setting is on, the last reading says AC, and nothing blocks it (paused, a latched
  cutout, or a release by the user);
- released the moment the reading says battery, or the setting goes off;
- a user release (its ✕, or `release --all`) suppresses it until the user re-engages: the charger
  is unplugged, the lid opens, Adrafinil is resumed, or the setting is switched on again;
- the thermal cutout drops it like any hold, and its latch keeps it off until the Mac cools.

It has no pid and no TTL, so `IdleReleaseEvaluator` skips it entirely (no CPU-idle, dead-process
or 24 h backstop release). It is not agent work: the update gates (`relaunchIfUpdatedWhenIdle` and
the app's silent-update check) treat it as idle, and the relaunched daemon restores it from
`state.json`. Desktops (no battery reading) never hold.

---

## 5. UX

- **Menu bar status item** — idle (outlined moon), active (filled sun, optionally badged with the assertion count), or cutout (red, last 30s after a thermal/low-battery trigger, then reverts). Clicking opens a popover listing active agents (tool · duration · reason), with "Force sleep now" and "Settings…", plus lid state and CPU temp.
- **Settings window** — tabs General / Agents / Safety / About. The Agents tab shows each detected agent's install state (installed / not installed / modified externally) with a per-agent toggle and a reveal-in-Finder link.
- **Lid-open summary** — a brief top-right panel after a closed-with-assertions period: which agents ran and for how long, peak CPU temp, and whether a cutout fired. Auto-dismisses.
- **First-run installer** — no privileged work happens before the user proceeds: helper/daemon registration (`SMAppService`), the CLI PATH symlink, and hook installation are each triggered by explicit buttons. Auto-detected agents are shown as a checklist with a per-agent diff preview.

---

## 6. CLI

```
adrafinil acquire <session-key> [--tool <name>] [--reason <text>] [--ttl <seconds>]
adrafinil release <session-key>
adrafinil status [--json]
adrafinil install-hooks [--tool <name>] [--config-dir <dir>] [--mcp] [--dry-run]
adrafinil uninstall-hooks [--tool <name>] [--config-dir <dir>] [--mcp]
adrafinil daemon-status
adrafinil version
```

`acquire`/`release` connect to the daemon socket and exit (<50ms target). If the daemon isn't running, the CLI warns and exits 0 — it never fails the agent. `--ttl` is a hard deadline after which the daemon auto-releases. `release` is idempotent; unknown keys warn and exit 0. `install-hooks`/`uninstall-hooks` mirror the GUI installer (so the CLI alone suffices for headless setups); `--dry-run` prints diffs without writing. `--config-dir` targets a Claude Code profile run with a custom `CLAUDE_CONFIG_DIR` (hooks into `<dir>/settings.json`, MCP into `<dir>/.claude.json`); `--mcp` also registers/removes the `adrafinil mcp` server for agents with verified MCP support. A Claude Code `acquire` sends the `CLAUDE_CONFIG_DIR` it ran under (`claudeConfigDir` on the wire), and the daemon adds that profile's `sessions/` to the waiting-detection reads — validated as inside the home folder, capped at 8, in memory only (re-learned on the next acquire after a daemon restart).

**Wire protocol**: length-prefixed JSON over a Unix socket at `~/Library/Application Support/Adrafinil/cli.sock`.

```json
// request
{"op": "acquire", "key": "claude-code:abc123", "tool": "claude-code", "reason": "session", "pid": 12345, "ttl": null}
// response
{"ok": true, "blockingState": true, "assertionCount": 1}
```

---

## 7. Persistence

`~/Library/Application Support/Adrafinil/`:
- `config.json` — user settings.
- `cli.sock` — daemon socket.
- `state.json` — current assertions plus the paused bit (`PersistedDaemonState`; legacy bare-array files still decode), so the daemon resumes after a crash without losing live agent sessions — and without silently un-pausing a paused Adrafinil. Restored assertions are validated (`RestoreFilter`): anything acquired before the current boot, or whose PID no longer resolves to a plausibly-matching executable, is dropped — a reboot recycles PIDs densely, and a stale entry landing on a busy system process would otherwise pin `disablesleep` for up to the 24 h backstop.
- `events.log` — append-only JSON-lines log (acquire, release, cutouts, lid open/close). Rotated at 10MB to `events.log.1`. Feeds the lid-open summary.

---

## 8. Xcode project layout

`Adrafinil.xcodeproj` contains **four targets** (the four products) and consumes one local Swift package:

| Target | Kind | Product | Bundle ID |
|--------|------|---------|-----------|
| `Adrafinil` | App | `Adrafinil.app` | `glass.kagerou.adrafinil` |
| `AdrafinilDaemon` | Command-line tool | `AdrafinilDaemon` | `glass.kagerou.adrafinil.daemon` |
| `AdrafinilHelper` | Command-line tool | `AdrafinilHelper` | `glass.kagerou.adrafinil.helper` |
| `AdrafinilCLI` | Command-line tool | `adrafinil` (lowercase) | `glass.kagerou.adrafinil.cli` |

The unit tests live in the `AdrafinilShared` Swift package (`AdrafinilShared/Tests/`), run with `swift test` — there is no separate Xcode test-bundle target. `AdrafinilShared` is a local Swift package (`AdrafinilShared/Package.swift`); each target links it (no embed — it's a static library). The package declares a macOS 14 minimum so the shared code stays portable; the app and tools target macOS 26.4.

The project uses **Xcode filesystem-synchronized groups** (`PBXFileSystemSynchronizedRootGroup`) for every target — files added or removed under a target's source folder are picked up automatically, with no file list in the pbxproj to maintain.

### 8.1 Build settings

Set at the project level (inherited by every target):

- `MACOSX_DEPLOYMENT_TARGET = 26.4`
- `SWIFT_VERSION = 6.0`

Per-target (the app target carries these explicitly; the command-line tools get complete checking via the Swift 6 language mode):

- `SWIFT_STRICT_CONCURRENCY = complete`
- `ENABLE_HARDENED_RUNTIME = YES`
- `CODE_SIGN_STYLE = Automatic`

### 8.2 Directory layout

```
adrafinil/
├── AdrafinilShared/                  ← local Swift package
│   ├── Package.swift
│   ├── Sources/AdrafinilShared/
│   │   ├── Constants.swift
│   │   ├── Models/                   ← AgentKind, Assertion, AdrafinilSettings
│   │   ├── IPC/                      ← wire formats, XPC protocols, CallerVerifier
│   │   ├── CLI/                      ← ArgParser
│   │   ├── Installer/                ← HookInstaller, InstallState, Integrations/
│   │   ├── Policy/                   ← pure, unit-tested cutout/idle/lid evaluators
│   │   └── ProcessResolver.swift
│   └── Tests/AdrafinilSharedTests/   ← the bulk of the unit tests
├── Adrafinil/                        ← app target sources (menu bar UI, installer, settings)
├── AdrafinilDaemon/                  ← daemon: registry, monitors, IPC, persistence, audio
├── AdrafinilHelper/                  ← privileged helper: SleepBlocker + XPC listener
└── AdrafinilCLI/                     ← the `adrafinil` binary: subcommands + socket client
```

### 8.3 Embedding the tools inside the app bundle

Command-line-tool products can't be added through "Frameworks, Libraries, and Embedded Content"; they're embedded via Copy Files build phases on the app target (which also depends on all three tools, so they build first):

| Product | Destination (`dstSubfolderSpec`) | Path |
|---------|----------------------------------|------|
| `AdrafinilHelper` | Wrapper | `Contents/Library/LaunchDaemons` |
| `AdrafinilDaemon` | Wrapper | `Contents/Library/LaunchAgents` |
| `adrafinil` (CLI) | Wrapper | `Contents/Helpers` |

The CLI goes in `Contents/Helpers` rather than `Contents/MacOS` because a lowercase `adrafinil` would collide case-insensitively with the `Adrafinil` app binary. `CLISymlinker` looks there first when symlinking the CLI onto `PATH`.

Each tool's launchd plist sits next to its binary in the bundle (`AdrafinilHelper/LaunchDaemon.plist` → `Contents/Library/LaunchDaemons/`, `AdrafinilDaemon/LaunchAgent.plist` → `Contents/Library/LaunchAgents/`). These are carried in by the synchronized groups' membership-exception sets (excluded from compilation, routed into the corresponding Copy Files phase), so no manual Copy Files entry is needed. `HelperInstaller` registers them by name:

```swift
SMAppService.daemon(plistName: "LaunchDaemon.plist")
SMAppService.agent(plistName: "LaunchAgent.plist")
```

### 8.4 Entitlements & Info.plists

- **Adrafinil.app** — `Adrafinil/Adrafinil.entitlements`; App Sandbox **off** (needed for `SMAppService` and spawning processes).
- **AdrafinilHelper** — `Info.plist` declares `SMAuthorizedClients` (`identifier "glass.kagerou.adrafinil" and anchor apple generic`); privilege comes from running as a LaunchDaemon. No entitlements file.
- **AdrafinilDaemon** — `Info.plist` with `LSBackgroundOnly`; no `SMAuthorizedClients`, no entitlements file.
- **AdrafinilCLI** — no entitlements file.

### 8.5 Sanity check after a clean checkout

1. `Cmd+B` the **Adrafinil** scheme. All four targets build (set a development team for signing, or pass `CODE_SIGNING_ALLOWED=NO` for a headless compile check — see the README).
2. Run the app. The menu bar icon appears; first launch opens the Setup window, which calls `SMAppService.register()` for the helper and daemon — macOS prompts for approval in System Settings → Login Items.
3. Approve both. The status icon then reflects daemon state.
4. From a terminal: `adrafinil status` prints the daemon status.
5. `cd AdrafinilShared && swift test` runs the shared unit tests without Xcode.

---

## 9. Naming

**Adrafinil** is a eugeroic prodrug to modafinil, fitting the nootropic-app theme. Less well-known than Modafinil itself, which is the point — searchable, ownable, distinctive. The app keeps your machine awake only when it actually has work to do.
