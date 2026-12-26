import Foundation
import Testing
@testable import AdrafinilShared

/// The Devin plugin under `.devin-plugin/` is an additive alternative to `DevinIntegration`'s
/// user-config hooks: it wires the same turn-scoped lifecycle through Devin's plugin system and
/// forwards every hook/MCP launch to the bundled `adrafinil` CLI via a fail-open shell wrapper.
/// These tests pin the manifest, the mirrored lifecycle, and the wrapper's resolution behavior.
@Suite("Devin plugin")
struct DevinPluginTests {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var pluginDir: URL {
        repoRoot.appendingPathComponent(".devin-plugin")
    }

    private var wrapperPath: String {
        pluginDir.appendingPathComponent("adrafinil-hook.sh").path
    }

    private func jsonObject(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adrafinil-devin-plugin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExecutable(_ contents: String, to url: URL) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func writeTagStub(_ tag: String, to url: URL, capture: URL) throws {
        try writeExecutable("#!/bin/sh\necho \(tag) >> \"\(capture.path)\"\n", to: url)
    }

    private func runProcess(
        _ executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL? = nil,
        stdin: String = "",
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        if let workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        let stdout = Pipe()
        let stderr = Pipe()
        let input = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = input
        try process.run()
        if let data = stdin.data(using: .utf8) {
            try input.fileHandleForWriting.write(contentsOf: data)
        }
        try input.fileHandleForWriting.close()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: out, as: UTF8.self),
            String(decoding: err, as: UTF8.self),
        )
    }

    private func commands(in hooks: [String: Any], event: String) -> [String] {
        ((hooks[event] as? [[String: Any]]) ?? [])
            .flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
            .compactMap { $0["command"] as? String }
    }

    @Test
    func `manifest declares exclusive hook and mcp paths`() throws {
        let manifest = try jsonObject(pluginDir.appendingPathComponent("plugin.json"))

        #expect(manifest["name"] as? String == "adrafinil")
        #expect(manifest["version"] as? String == "1.0.0")
        #expect(manifest["platforms"] as? [String] == ["local"])

        let hooks = try #require(manifest["hooks"] as? [String: Any])
        #expect(hooks["paths"] as? [String] == [".devin-plugin/hooks.json"])
        #expect(hooks["exclusive"] as? Bool == true)

        let mcp = try #require(manifest["mcpServers"] as? [String: Any])
        #expect(mcp["paths"] as? [String] == [".devin-plugin/mcp.json"])
        #expect(mcp["exclusive"] as? Bool == true)

        for file in ["plugin.json", "hooks.json", "mcp.json", "adrafinil-hook.sh"] {
            #expect(FileManager.default.fileExists(atPath: pluginDir.appendingPathComponent(file).path))
        }
        #expect(FileManager.default.isExecutableFile(atPath: wrapperPath))
    }

    @Test
    func `hooks mirror DevinIntegration lifecycle with plugin wrapper`() throws {
        let hooks = try jsonObject(pluginDir.appendingPathComponent("hooks.json"))
        #expect(Set(hooks.keys) == ["UserPromptSubmit", "Stop", "SessionEnd"])

        let wrapper = #"/bin/sh "${CLAUDE_PLUGIN_ROOT}/.devin-plugin/adrafinil-hook.sh""#
        let ctx = HookContext(cliPath: "/usr/local/bin/adrafinil", homeRoot: "/tmp/fake-home")
        let acquire = ctx.hookCommand("acquire", tool: AgentKind.devin.rawValue)
        let release = ctx.hookCommand("release", tool: AgentKind.devin.rawValue)

        let start = commands(in: hooks, event: "UserPromptSubmit")
        let stop = commands(in: hooks, event: "Stop")
        let sessionEnd = commands(in: hooks, event: "SessionEnd")

        #expect(start == ["\(wrapper) acquire --tool devin"])
        #expect(stop == ["\(wrapper) release --tool devin"])
        #expect(sessionEnd == ["\(wrapper) release --tool devin"])

        // The plugin's lifecycle commands target the same operation and tool label as the
        // user-config integration, so holds are keyed compatibly if both are installed.
        #expect(start.first?.hasSuffix(" acquire --tool devin") == true)
        #expect(acquire.hasSuffix(" acquire --tool devin"))
        #expect(stop.first?.hasSuffix(" release --tool devin") == true)
        #expect(release.hasSuffix(" release --tool devin"))
    }

    @Test
    func `mcp entry matches integration arguments`() throws {
        let mcp = try jsonObject(pluginDir.appendingPathComponent("mcp.json"))
        let servers = try #require(mcp["mcpServers"] as? [String: Any])
        let entry = try #require(servers[HookContext.mcpServerName] as? [String: Any])

        #expect(entry["type"] as? String == "stdio")
        #expect(entry["command"] as? String == "/bin/sh")
        let args = try #require(entry["args"] as? [String])
        #expect(args == ["${CLAUDE_PLUGIN_ROOT}/.devin-plugin/adrafinil-hook.sh", "mcp", "--tool", "devin"])

        let ctx = HookContext(cliPath: "/usr/local/bin/adrafinil", homeRoot: "/tmp/fake-home")
        let expected = ctx.mcpEntry(tool: AgentKind.devin.rawValue)
        #expect(expected["args"] as? [String] == Array(args.dropFirst()))
    }

    @Test
    func `wrapper forwards hook arguments and stdin untouched`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stub = dir.appendingPathComponent("stub.sh")
        let capture = dir.appendingPathComponent("capture.txt")
        try writeExecutable(
            """
            #!/bin/sh
            {
              printf 'args:'
              printf ' [%s]' "$@"
              printf '\\nstdin:'
              cat
              printf '\\n'
            } >> "$CAPTURE"
            """,
            to: stub,
        )

        var env = ProcessInfo.processInfo.environment
        env["ADRAFINIL_CLI"] = stub.path
        env["CAPTURE"] = capture.path

        let payload = #"{"hook_event_name":"UserPromptSubmit","prompt":"hi","session_id":"s1"}"#
        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapperPath, "acquire", "--tool", "devin"],
            environment: env,
            stdin: payload,
        )

        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
        let recorded = try String(contentsOf: capture, encoding: .utf8)
        #expect(recorded == "args: [acquire] [--tool] [devin]\nstdin:\(payload)\n")
    }

    @Test
    func `wrapper forwards mcp launch arguments`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stub = dir.appendingPathComponent("stub.sh")
        let capture = dir.appendingPathComponent("capture.txt")
        try writeExecutable(
            """
            #!/bin/sh
            {
              printf 'args:'
              printf ' [%s]' "$@"
              printf '\\n'
            } >> "$CAPTURE"
            """,
            to: stub,
        )

        var env = ProcessInfo.processInfo.environment
        env["ADRAFINIL_CLI"] = stub.path
        env["CAPTURE"] = capture.path

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapperPath, "mcp", "--tool", "devin"],
            environment: env,
        )

        #expect(result.status == 0)
        let recorded = try String(contentsOf: capture, encoding: .utf8)
        #expect(recorded == "args: [mcp] [--tool] [devin]\n")
    }

    @Test
    func `wrapper finds adrafinil on PATH`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let stub = bin.appendingPathComponent("adrafinil")
        let capture = dir.appendingPathComponent("capture.txt")
        try writeExecutable(
            """
            #!/bin/sh
            {
              printf 'args:'
              printf ' [%s]' "$@"
              printf '\\n'
            } >> "$CAPTURE"
            """,
            to: stub,
        )

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ADRAFINIL_CLI")
        env["HOME"] = dir.path
        env["PATH"] = "\(bin.path):/usr/bin:/bin"
        env["CAPTURE"] = capture.path

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
        )

        #expect(result.status == 0)
        let recorded = try String(contentsOf: capture, encoding: .utf8)
        #expect(recorded == "args: [acquire] [--tool] [devin]\n")
    }

    @Test
    func `wrapper prefers ADRAFINIL_CLI over PATH`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let pathCapture = dir.appendingPathComponent("path-capture.txt")
        try writeTagStub("path", to: bin.appendingPathComponent("adrafinil"), capture: pathCapture)
        let override = dir.appendingPathComponent("override.sh")
        let overrideCapture = dir.appendingPathComponent("override-capture.txt")
        try writeTagStub("override", to: override, capture: overrideCapture)

        var env = ProcessInfo.processInfo.environment
        env["ADRAFINIL_CLI"] = override.path
        env["HOME"] = dir.path
        env["PATH"] = "\(bin.path):/usr/bin:/bin"
        let overrideResult = try runProcess(
            "/bin/sh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
        )
        #expect(overrideResult.status == 0)
        #expect(try String(contentsOf: overrideCapture, encoding: .utf8) == "override\n")
        #expect(!FileManager.default.fileExists(atPath: pathCapture.path))
    }

    @Test
    func `wrapper prefers the app bundle over install paths and PATH`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        let bundleCLI = dir.appendingPathComponent("Applications/Adrafinil.app/Contents/Helpers/adrafinil")
        try FileManager.default.createDirectory(
            at: bundleCLI.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        let bundleCapture = dir.appendingPathComponent("bundle-capture.txt")
        try writeTagStub("bundle", to: bundleCLI, capture: bundleCapture)

        let localCLI = dir.appendingPathComponent(".local/bin/adrafinil")
        try FileManager.default.createDirectory(
            at: localCLI.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        let localCapture = dir.appendingPathComponent("local-capture.txt")
        try writeTagStub("local", to: localCLI, capture: localCapture)

        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let pathCapture = dir.appendingPathComponent("path-capture.txt")
        try writeTagStub("path", to: bin.appendingPathComponent("adrafinil"), capture: pathCapture)

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ADRAFINIL_CLI")
        env["HOME"] = dir.path
        env["PATH"] = "\(bin.path):/usr/bin:/bin"

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
        )

        #expect(result.status == 0)
        #expect(try String(contentsOf: bundleCapture, encoding: .utf8) == "bundle\n")
        #expect(!FileManager.default.fileExists(atPath: localCapture.path))
        #expect(!FileManager.default.fileExists(atPath: pathCapture.path))
    }

    @Test
    func `wrapper prefers the standard install path over PATH`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        let localCLI = dir.appendingPathComponent(".local/bin/adrafinil")
        try FileManager.default.createDirectory(
            at: localCLI.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        let localCapture = dir.appendingPathComponent("local-capture.txt")
        try writeTagStub("local", to: localCLI, capture: localCapture)

        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let pathCapture = dir.appendingPathComponent("path-capture.txt")
        try writeTagStub("path", to: bin.appendingPathComponent("adrafinil"), capture: pathCapture)

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ADRAFINIL_CLI")
        env["HOME"] = dir.path
        env["PATH"] = "\(bin.path):/usr/bin:/bin"

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
        )

        #expect(result.status == 0)
        #expect(try String(contentsOf: localCapture, encoding: .utf8) == "local\n")
        #expect(!FileManager.default.fileExists(atPath: pathCapture.path))
    }

    @Test
    func `wrapper falls through when ADRAFINIL_CLI points to a directory`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        let bin = dir.appendingPathComponent("bin")
        let invalidCLI = dir.appendingPathComponent("not-a-cli")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: invalidCLI, withIntermediateDirectories: true)
        let pathStub = bin.appendingPathComponent("adrafinil")
        let capture = dir.appendingPathComponent("capture.txt")
        try writeTagStub("ran", to: pathStub, capture: capture)

        var env = ProcessInfo.processInfo.environment
        env["ADRAFINIL_CLI"] = invalidCLI.path
        env["HOME"] = dir.path
        env["PATH"] = "\(bin.path):/usr/bin:/bin"

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
        )

        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
        #expect(try String(contentsOf: capture, encoding: .utf8) == "ran\n")
    }

    @Test
    func `wrapper falls through when a PATH entry named adrafinil is a directory`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        // Directories carry +x, so a folder named `adrafinil` earlier on PATH can pass
        // command -v's search; the wrapper must keep looking for an executable file.
        let shadowed = dir.appendingPathComponent("shadowed")
        try FileManager.default.createDirectory(at: shadowed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: shadowed.appendingPathComponent("adrafinil"),
            withIntermediateDirectories: true,
        )
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let pathStub = bin.appendingPathComponent("adrafinil")
        let capture = dir.appendingPathComponent("capture.txt")
        try writeTagStub("ran", to: pathStub, capture: capture)

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ADRAFINIL_CLI")
        env["HOME"] = dir.path
        env["PATH"] = "\(shadowed.path):\(bin.path):/usr/bin:/bin"

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
        )

        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
        #expect(try String(contentsOf: capture, encoding: .utf8) == "ran\n")
    }

    @Test
    func `wrapper falls through when ADRAFINIL_CLI is not executable`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let pathStub = bin.appendingPathComponent("adrafinil")
        let capture = dir.appendingPathComponent("capture.txt")
        try writeTagStub("ran", to: pathStub, capture: capture)
        let notExecutable = dir.appendingPathComponent("not-executable")
        try "#!/bin/sh\necho override >> \"\(capture.path)\"\n"
            .write(to: notExecutable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: notExecutable.path,
        )

        var env = ProcessInfo.processInfo.environment
        env["ADRAFINIL_CLI"] = notExecutable.path
        env["HOME"] = dir.path
        env["PATH"] = "\(bin.path):/usr/bin:/bin"

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
            stdin: #"{"session_id":"s1"}"#,
        )

        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
        #expect(try String(contentsOf: capture, encoding: .utf8) == "ran\n")
    }

    @Test
    func `wrapper ignores a relative PATH entry`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        let relativeBin = dir.appendingPathComponent("node_modules/.bin")
        try FileManager.default.createDirectory(at: relativeBin, withIntermediateDirectories: true)
        let capture = dir.appendingPathComponent("capture.txt")
        try writeTagStub("relative", to: relativeBin.appendingPathComponent("adrafinil"), capture: capture)

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ADRAFINIL_CLI")
        env["HOME"] = dir.path
        // zsh's command -v returns the relative hit as-is; /bin/sh canonicalizes it, so this
        // runs the POSIX wrapper under zsh to prove the wrapper itself drops relative entries.
        env["PATH"] = "node_modules/.bin:/usr/bin:/bin"

        let result = try runProcess(
            "/bin/zsh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
            workingDirectory: dir,
        )

        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: capture.path))
    }

    @Test
    func `wrapper passes through a found CLI exit status`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stub = dir.appendingPathComponent("failing.sh")
        try writeExecutable("#!/bin/sh\nexit 7\n", to: stub)

        var env = ProcessInfo.processInfo.environment
        env["ADRAFINIL_CLI"] = stub.path

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapperPath, "acquire", "--tool", "devin"],
            environment: env,
        )

        #expect(result.status == 7)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
    }

    /// A copy of the wrapper with the machine-wide bundle and install paths pointed at nonexistent
    /// locations, so bundle-leg tests exercise only the temporary `HOME` bundle.
    private func isolatedWrapper(in dir: URL) throws -> String {
        let source = try String(contentsOfFile: wrapperPath, encoding: .utf8)
            .replacingOccurrences(of: #""/Applications/Adrafinil.app""#, with: #""/nonexistent/Adrafinil.app""#)
            .replacingOccurrences(of: #""/usr/local/bin/adrafinil""#, with: #""/nonexistent/bin/adrafinil""#)
        let path = dir.appendingPathComponent("wrapper.sh")
        try source.write(to: path, atomically: true, encoding: .utf8)
        return path.path
    }

    @Test
    func `wrapper does not run the app executable as the CLI when the bundle has no CLI`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        // On the default case-insensitive volume `Contents/MacOS/adrafinil` resolves to the app's
        // own `Adrafinil` executable; the wrapper must refuse it rather than launch the GUI app.
        let appExe = dir.appendingPathComponent("Applications/Adrafinil.app/Contents/MacOS/Adrafinil")
        try FileManager.default.createDirectory(
            at: appExe.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        let capture = dir.appendingPathComponent("capture.txt")
        try writeExecutable("#!/bin/sh\necho gui >> \"$CAPTURE\"\n", to: appExe)

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ADRAFINIL_CLI")
        env["HOME"] = dir.path
        env["PATH"] = "/usr/bin:/bin"
        env["CAPTURE"] = capture.path

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
        )

        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: capture.path))
    }

    @Test
    func `wrapper runs the CLI from an older bundle layout beside the app executable`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = try isolatedWrapper(in: dir)
        let macOS = dir.appendingPathComponent("Applications/Adrafinil.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let capture = dir.appendingPathComponent("capture.txt")
        try writeExecutable("#!/bin/sh\necho gui >> \"$CAPTURE\"\n", to: macOS.appendingPathComponent("Adrafinil"))
        try writeExecutable(
            "#!/bin/sh\necho cli >> \"$CAPTURE\"\n",
            to: macOS.appendingPathComponent("AdrafinilCLI"),
        )

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ADRAFINIL_CLI")
        env["HOME"] = dir.path
        env["PATH"] = "/usr/bin:/bin"
        env["CAPTURE"] = capture.path

        let result = try runProcess(
            "/bin/sh",
            arguments: [wrapper, "acquire", "--tool", "devin"],
            environment: env,
        )

        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
        #expect(try String(contentsOf: capture, encoding: .utf8) == "cli\n")
    }
}
