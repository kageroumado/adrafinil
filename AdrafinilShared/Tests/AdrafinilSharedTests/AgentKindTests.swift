import Testing
@testable import AdrafinilShared

@Suite("AgentKind")
struct AgentKindTests {
    @Test
    func `every agent has display name`() {
        for k in AgentKind.allCases {
            #expect(!k.displayName.isEmpty, "\(k) missing displayName")
        }
    }

    @Test
    func `every agent has at least one binary name`() {
        for k in AgentKind.allCases {
            #expect(!k.binaryNames.isEmpty, "\(k) has no binaryNames")
        }
    }

    @Test
    func `tier classification covers all agents`() {
        let tier1: Set<AgentKind> = [.claudeCode, .codex, .cursor, .geminiCLI, .devin, .antigravity, .vibe]
        let tier2: Set<AgentKind> = [.aider, .hermes, .openCode, .cline, .pi, .freeMilk]
        #expect(tier1.union(tier2) == Set(AgentKind.allCases))
        for k in tier1 {
            #expect(k.tier == 1, "\(k) should be tier 1")
        }
        for k in tier2 {
            #expect(k.tier == 2, "\(k) should be tier 2")
        }
    }

    @Test
    func `raw values are kebab case and unique`() {
        let raws = AgentKind.allCases.map(\.rawValue)
        #expect(Set(raws).count == raws.count)
        for raw in raws {
            #expect(raw == raw.lowercased())
            #expect(!raw.contains(" "))
        }
    }

    @Test
    func `pi env markers authorize the argv walk`() {
        // Pi sets both in its own env at startup, so the hook-spawned CLI inherits both;
        // either alone is proof enough (issue #26).
        #expect(AgentKind.environmentMarksPi(["PI_CODING_AGENT": "true"]))
        #expect(AgentKind.environmentMarksPi(["AI_AGENT": "pi"]))
        #expect(!AgentKind.environmentMarksPi(["AI_AGENT": "claude"]))
        #expect(!AgentKind.environmentMarksPi(["PI_CODING_AGENT": "false"]))
        #expect(!AgentKind.environmentMarksPi([:]))
    }

    @Test
    func `argv identifies node-hosted pi launchers`() {
        // npm/Homebrew: the shebang passes the launcher symlink through, basename `pi`.
        #expect(AgentKind.argvIsPi(["node", "/opt/homebrew/bin/pi"]))
        #expect(AgentKind.argvIsPi(["node", "/opt/homebrew/bin/pi", "--continue"]))
        // Nix-style wrappers exec the real entry point inside the package directory.
        #expect(AgentKind.argvIsPi([
            "node",
            "/nix/store/abc-pi-0.84.2/lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js",
        ]))
    }

    @Test
    func `argv rejects non-pi node processes`() {
        // A directory merely named `pi` must not match — only a script *basename* of `pi` does.
        #expect(!AgentKind.argvIsPi(["node", "/Users/u/src/pi/serve.js"]))
        #expect(!AgentKind.argvIsPi(["node", "/usr/local/bin/pinch"]))
        // argv[0] is the interpreter and never consulted; a real `pi` *binary* is matched by the
        // executable-path walk instead.
        #expect(!AgentKind.argvIsPi(["pi"]))
        #expect(!AgentKind.argvIsPi(["node"]))
        #expect(!AgentKind.argvIsPi([]))
    }

    @Test
    func `argv identifies python-hosted vibe launchers`() {
        // uv tool install: the console script's shebang runs the tool venv's Python interpreter.
        #expect(AgentKind.argvIsVibe([
            "/Users/u/.local/share/uv/tools/mistral-vibe/bin/python",
            "/Users/u/.local/bin/vibe",
        ]))
        #expect(AgentKind.argvIsVibe([
            "/Users/u/.local/share/uv/python/cpython-3.14.0-macos-aarch64-none/bin/python3.14",
            "/Users/u/.local/share/uv/tool-bin/vibe",
            "--continue",
        ]))
        // The ACP and app-server console scripts are Python-hosted too.
        #expect(AgentKind.argvIsVibe(["python", "/Users/u/.local/bin/vibe-acp"]))
        #expect(AgentKind.argvIsVibe(["python", "/Users/u/.local/bin/vibe-app-server"]))
        // Basename comparison: an argument that *is* a path ending in `vibe` matches (accepted
        // weakness, same as `argvIsPi`'s bare-`pi` pattern — the walk only runs for `--tool vibe`).
        #expect(AgentKind.argvIsVibe(["python", "/Users/u/src/vibe"]))
    }

    @Test
    func `argv rejects non-vibe python processes`() {
        // Only a launcher basename matches — a path merely *containing* `vibe` does not. (An argv
        // element that *is* a path ending in `/vibe` still matches — the same weakness
        // `argvIsPi`'s bare-`pi` pattern has; that's accepted because the walk only runs for
        // `--tool vibe` invocations.)
        #expect(!AgentKind.argvIsVibe(["python", "/Users/u/src/vibe/serve.py"]))
        #expect(!AgentKind.argvIsVibe(["python", "/usr/local/bin/vibecoding"]))
        // argv[0] is the interpreter and never consulted; a native Vibe binary is matched by the
        // executable-path walk instead.
        #expect(!AgentKind.argvIsVibe(["vibe"]))
        #expect(!AgentKind.argvIsVibe(["python"]))
        #expect(!AgentKind.argvIsVibe([]))
    }

    @Test
    func `aider and cline are tier 2`() {
        #expect(AgentKind.aider.tier == 2)
        #expect(AgentKind.cline.tier == 2)
    }

    @Test
    func `all binary names are non empty`() {
        for k in AgentKind.allCases {
            for name in k.binaryNames {
                #expect(!name.isEmpty, "\(k) has an empty binary name")
            }
        }
    }

    @Test
    func `all binary names union covers all known agents`() {
        let allNames = Set(AgentKind.allCases.flatMap(\.binaryNames))
        #expect(allNames.contains("claude"))
        #expect(allNames.contains("codex"))
        #expect(allNames.contains("aider"))
        #expect(allNames.contains("pi"))
        #expect(allNames.contains("opencode"))
        #expect(allNames.contains("devin"))
        #expect(allNames.contains("antigravity"))
        #expect(allNames.contains("agy"))
        #expect(allNames.contains("FreeMilk"))
    }

    @Test
    func `binary names are globally unique`() {
        // The daemon's sniff sweep builds a binary-name → AgentKind map; a collision would
        // silently mis-attribute an auto-acquired assertion to the wrong agent.
        let all = AgentKind.allCases.flatMap(\.binaryNames)
        #expect(Set(all).count == all.count, "binary names collide across agents: \(all)")
    }

    @Test
    func `unknown raw value is nil`() {
        #expect(AgentKind(rawValue: "not-an-agent") == nil)
    }

    @Test
    func `raw value round trips`() {
        for k in AgentKind.allCases {
            #expect(AgentKind(rawValue: k.rawValue) == k)
        }
    }

    @Test
    func `for running process matches basename`() {
        #expect(AgentKind.forRunningProcess(name: "codex", path: "/usr/local/bin/codex") == .codex)
        #expect(AgentKind.forRunningProcess(
            name: "FreeMilk",
            path: "/Applications/FreeMilk.app/Contents/MacOS/FreeMilk",
        ) == .freeMilk)
    }

    /// Homebrew's `devin-cli` cask symlinks `devin` → `/opt/homebrew/Caskroom/devin-cli/<ver>/bin/devin`,
    /// whose basename is still `devin` — so both the owning-PID walk and the sniff sweep resolve it.
    @Test
    func `homebrew devin binary resolves to devin`() {
        let path = "/opt/homebrew/Caskroom/devin-cli/3000.11.3/bin/devin"
        #expect(AgentKind.forRunningProcess(name: "devin", path: path) == .devin)
    }

    /// The owning-PID walk uses the same name set: the cask's `devin` basename must satisfy it too.
    @Test
    func `homebrew devin path is recognized by the owning-agent walk`() {
        let path = "/opt/homebrew/Caskroom/devin-cli/3000.11.3/bin/devin"
        #expect(ProcessResolver.pathMatchesAgent(path, names: AgentKind.allBinaryNames))
    }

    /// Homebrew's `antigravity-cli` cask wraps `agy` with a script that execs the real
    /// `antigravity` binary under Caskroom, so both the owning-PID walk and the sniff sweep see
    /// basename `antigravity`.
    @Test
    func `homebrew antigravity binary resolves to antigravity`() {
        let path = "/opt/homebrew/Caskroom/antigravity-cli/1.5.14,5302690847260672/antigravity"
        #expect(AgentKind.forRunningProcess(name: "antigravity", path: path) == .antigravity)
        #expect(ProcessResolver.pathMatchesAgent(path, names: AgentKind.allBinaryNames))
    }

    /// The official Antigravity CLI installer (`install.sh`), ACP (`agy acp`), and VS Code's
    /// background hub (`agy --hub`) run a native binary named `agy` (commonly `~/.local/bin/agy`).
    @Test
    func `official installer agy binary resolves to antigravity`() {
        let path = "/Users/u/.local/bin/agy"
        #expect(AgentKind.forRunningProcess(name: "agy", path: path) == .antigravity)
        #expect(ProcessResolver.pathMatchesAgent(path, names: AgentKind.allBinaryNames))
    }

    /// Antigravity App runs its agent backend as `Antigravity.app/Contents/Resources/bin/language_server`,
    /// which directly spawns hooks and tool shells. It must resolve to `.antigravity` without
    /// claiming unrelated `language_server` binaries or bypassing caller-specified name filters.
    @Test
    func `antigravity app bundled language server resolves only inside Antigravity app`() {
        let systemApp = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        let userApp = "/Users/u/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        #expect(AgentKind.forRunningProcess(name: "language_server", path: systemApp) == .antigravity)
        #expect(AgentKind.forRunningProcess(name: "language_server", path: userApp) == .antigravity)
        #expect(ProcessResolver.pathMatchesAgent(systemApp, names: AgentKind.allBinaryNames))
        #expect(ProcessResolver.pathMatchesAgent(userApp, names: AgentKind.allBinaryNames))
        #expect(!ProcessResolver.pathMatchesAgent(systemApp, names: ["claude", "codex"]))

        let unrelatedApp = "/Applications/Other.app/Contents/Resources/bin/language_server"
        let bareServer = "/usr/local/bin/language_server"
        #expect(AgentKind.forRunningProcess(name: "language_server", path: unrelatedApp) == nil)
        #expect(AgentKind.forRunningProcess(name: "language_server", path: bareServer) == nil)
        #expect(!ProcessResolver.pathMatchesAgent(unrelatedApp, names: AgentKind.allBinaryNames))
        #expect(!ProcessResolver.pathMatchesAgent(bareServer, names: AgentKind.allBinaryNames))
    }

    /// Homebrew's cask symlinks `codex` → a triple-suffixed real binary, and `proc_pidpath` resolves
    /// the symlink, so the daemon sees `codex-aarch64-apple-darwin` (or the x86_64 variant) as the
    /// process basename. Both must resolve to `.codex`, or every Homebrew install is unwatchable and
    /// its hold never releases until the 24h backstop. (npm spawns a binary actually named `codex`.)
    @Test
    func `for running process matches homebrew triple-suffixed codex`() {
        let arm = "/opt/homebrew/Caskroom/codex/0.136.0/codex-aarch64-apple-darwin"
        #expect(AgentKind.forRunningProcess(name: "codex-aarch64-apple-darwin", path: arm) == .codex)
        let intel = "/usr/local/Caskroom/codex/0.136.0/codex-x86_64-apple-darwin"
        #expect(AgentKind.forRunningProcess(name: "codex-x86_64-apple-darwin", path: intel) == .codex)
        // The owning-PID walk uses the same name set; the suffixed basename must satisfy it too.
        #expect(ProcessResolver.pathMatchesAgent(arm, names: AgentKind.allBinaryNames))
    }

    /// npm's `opencode-ai` maps its bin entry to `bin/opencode.exe` even on macOS, and Homebrew
    /// symlinks `opencode` → that file, so `proc_pidpath` reports basename `opencode.exe`. It must
    /// resolve to `.openCode`, or the owning-PID walk binds the plugin's hold to whatever agent
    /// ancestor spawned opencode and the sniff sweep never sees the process at all.
    @Test
    func `for running process matches homebrew opencode exe`() {
        let path = "/opt/homebrew/Cellar/opencode/1.18.0/libexec/lib/node_modules/opencode-ai/bin/opencode.exe"
        #expect(AgentKind.forRunningProcess(name: "opencode.exe", path: path) == .openCode)
        // The owning-PID walk uses the same name set; the .exe basename must satisfy it too.
        #expect(ProcessResolver.pathMatchesAgent(path, names: AgentKind.allBinaryNames))
    }

    @Test
    func `for running process matches versioned path component`() {
        let kind = AgentKind.forRunningProcess(name: "2.1.156", path: "/Users/u/.local/share/claude/versions/2.1.156")
        #expect(kind == .claudeCode)
    }

    @Test
    func `for running process returns nil for unknown`() {
        #expect(AgentKind.forRunningProcess(name: "python3", path: "/usr/bin/python3") == nil)
    }

    @Test
    func `only hermes is gateway scoped`() {
        // Hermes runs as one shared 24/7 gateway process; everything else is one process per session.
        for k in AgentKind.allCases {
            #expect(k.isGatewayScoped == (k == .hermes), "\(k) gateway-scoping is wrong")
        }
        #expect(AgentKind.hermes.gatewayPIDFileRelativePath == ".hermes/gateway.pid")
    }

    @Test
    func `argv matches hermes gateway`() {
        let argv = ["python", "-m", "hermes_cli.main", "gateway", "run", "--replace"]
        #expect(AgentKind.forRunningProcess(argv: argv) == .hermes)
    }

    @Test
    func `argv matches hermes desktop dashboard`() {
        let argv = [
            "python",
            "-m",
            "hermes_cli.main",
            "dashboard",
            "--no-open",
            "--tui",
            "--host",
            "127.0.0.1",
            "--port",
            "9120",
        ]
        #expect(AgentKind.forRunningProcess(argv: argv) == .hermes)
    }

    @Test
    func `argv does not match unrelated python`() {
        #expect(AgentKind.forRunningProcess(argv: ["python", "-m", "http.server"]) == nil)
        #expect(AgentKind.forRunningProcess(argv: []) == nil)
    }

    @Test
    func `argv requires all markers in A group`() {
        // hermes_cli.main alone (no gateway/dashboard subcommand) shouldn't match — e.g. `--help`.
        #expect(AgentKind.forRunningProcess(argv: ["python", "-m", "hermes_cli.main", "--help"]) == nil)
    }

    @Test
    func `argv matched agents is exactly the argv marker agents`() {
        #expect(Set(AgentKind.argvMatchedAgents) == Set(AgentKind.allCases.filter { $0.argvMarkers != nil }))
        #expect(AgentKind.argvMatchedAgents.contains(.hermes))
    }

    @Test
    func `gateway agents and FreeMilk are never sniff acquired`() {
        // FreeMilk's GUI stays open with every chat idle; only its state files say it is working.
        #expect(!AgentKind.freeMilk.isSniffable)
        #expect(!AgentKind.hermes.isSniffable)
        #expect(AgentKind.claudeCode.isSniffable)
    }
}
