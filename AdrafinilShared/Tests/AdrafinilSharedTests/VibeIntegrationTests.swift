import Foundation
import Testing
@testable import AdrafinilShared

@Suite("Vibe integration")
struct VibeIntegrationTests {
    private let cli = "/Applications/Adrafinil.app/Contents/MacOS/adrafinil"

    private func makeHome(vibeDir: Bool = true) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("adrafinil-vibe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if vibeDir { try FileManager.default.createDirectory(at: root.appendingPathComponent(".vibe"), withIntermediateDirectories: true) }
        return root
    }

    private func hooksPath(_ home: URL) -> String {
        home.path + "/.vibe/hooks.toml"
    }
    private func installer(_ home: URL) -> HookInstaller {
        HookInstaller(cliPath: cli, homeRoot: home.path)
    }
    private func read(_ home: URL) throws -> String {
        try String(contentsOfFile: hooksPath(home), encoding: .utf8)
    }

    private let wakatime = """
    # my hooks
    [[hooks]]
    name = "wakatime-ai"
    type = "post_llm"
    command = "/Users/u/.vibe/bin/vibe-wakatime-ai-hook"
    match = "*"
    timeout = 10.0
    description = "Send Vibe AI coding activity to WakaTime/Hackatime"
    
    """

    @Test
    func `detected by vibe dir and not by an empty home`() throws {
        let with = try makeHome()
        let without = try makeHome(vibeDir: false)
        defer { try? FileManager.default.removeItem(at: with); try? FileManager.default.removeItem(at: without) }
        #expect(HookInstaller.detectedAgents(homeRoot: with.path).contains(.vibe))
        #expect(!HookInstaller.detectedAgents(homeRoot: without.path).contains(.vibe))
    }

    @Test
    func `install creates hooks toml with three tables and valid events`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let text = try read(home)
        #expect(text.components(separatedBy: "[[hooks]]").count == 4)
        #expect(text.contains("type = \"pre_agent\""))
        #expect(text.contains("type = \"post_agent\""))
        #expect(text.contains("type = \"session_end\""))
        #expect(!text.contains("after_tool"))
        #expect(!text.contains("strict"))
        #expect(text.contains("acquire --tool vibe --ttl 14400 >/dev/null"))
        #expect(text.contains("release --tool vibe >/dev/null"))
        #expect(installer(home).installState(for: .vibe) == .installed)
    }

    @Test
    func `install creates the vibe dir only when installing`() throws {
        let home = try makeHome(vibeDir: false)
        defer { try? FileManager.default.removeItem(at: home) }
        // Dry run touches nothing.
        _ = try VibeIntegration().install(HookContext(cliPath: cli, homeRoot: home.path), dryRun: true)
        #expect(!FileManager.default.fileExists(atPath: home.path + "/.vibe"))
        _ = try VibeIntegration().install(HookContext(cliPath: cli, homeRoot: home.path), dryRun: false)
        #expect(FileManager.default.fileExists(atPath: hooksPath(home)))
    }

    @Test
    func `install is idempotent`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let first = try read(home)
        let again = try installer(home).install(for: .vibe, dryRun: false)
        #expect(again.summary == "already installed")
        #expect(try read(home) == first)
    }

    @Test
    func `install and uninstall preserve the users own hooks byte for byte`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try wakatime.write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let installed = try read(home)
        #expect(installed.hasPrefix(wakatime))
        try installer(home).uninstall(for: .vibe)
        #expect(try read(home) == wakatime)
        #expect(installer(home).installState(for: .vibe) == .notInstalled)
    }

    @Test
    func `crlf hooks toml is recognised, reinstalled in place and removed byte for byte`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let crlf = wakatime.replacingOccurrences(of: "\n", with: "\r\n")
        try crlf.write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let installed = try read(home)
        #expect(installed.hasPrefix(crlf))
        #expect(!installed.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        #expect(installed.components(separatedBy: "name = \"adrafinil-acquire\"").count == 2)
        #expect(installer(home).installState(for: .vibe) == .installed)
        // A second install must see its own tables; a missed header would append a duplicate set.
        #expect(try installer(home).install(for: .vibe, dryRun: false).summary == "already installed")
        #expect(try read(home) == installed)
        try installer(home).uninstall(for: .vibe)
        #expect(try read(home) == crlf)
        #expect(installer(home).installState(for: .vibe) == .notInstalled)
    }

    @Test
    func `reinstall replaces our tables in place without touching neighbours`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let tail = "[[hooks]]\nname = \"after\"\ntype = \"post_llm\"\ncommand = \"x\"\n"
        try (wakatime + "[[hooks]]\nname = \"adrafinil-acquire\"\ntype = \"pre_tool\"\ncommand = \"stale\"\n\n" + tail)
            .write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        #expect(installer(home).installState(for: .vibe) == .modifiedExternally)
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let text = try read(home)
        #expect(!text.contains("stale"))
        #expect(text.contains("name = \"after\""))
        #expect(text.contains("name = \"wakatime-ai\""))
        #expect(text.components(separatedBy: "name = \"adrafinil-acquire\"").count == 2)
        #expect(installer(home).installState(for: .vibe) == .installed)
    }

    @Test
    func `drifted command reads as modified externally`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let edited = try read(home).replacingOccurrences(of: "pre_agent", with: "pre_llm")
        try edited.write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        #expect(installer(home).installState(for: .vibe) == .modifiedExternally)
    }

    @Test
    func `empty inline hooks array is replaced and a populated one is refused`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try "hooks = []\n".write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        _ = try installer(home).install(for: .vibe, dryRun: false)
        #expect(try !read(home).contains("hooks = []"))
        #expect(installer(home).installState(for: .vibe) == .installed)

        try "hooks = [{ name = \"x\" }]\n".write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        #expect(installer(home).installState(for: .vibe) == .configUnreadable)
        #expect(throws: HookInstaller.SkipReason.self) { try installer(home).install(for: .vibe, dryRun: false) }
        #expect(try read(home) == "hooks = [{ name = \"x\" }]\n")
    }

    @Test
    func `a header lookalike inside a multi line string is not a table`() throws {
        let content = """
        [[hooks]]
        name = "mine"
        type = "post_llm"
        command = '''
        [[hooks]]
        name = "adrafinil-acquire"
        '''
        
        """
        let out = try VibeHooksTOML.removing(names: ["adrafinil-acquire"], from: content, path: "x")
        #expect(out == content)
    }

    @Test
    func `commands with quotes and spaces survive as valid toml strings`() {
        #expect(VibeHooksTOML.basicString("a \"b\" \\ c") == "\"a \\\"b\\\" \\\\ c\"")
        let spaced = HookContext(cliPath: "/Users/o'neil/My Apps/adrafinil", homeRoot: "/h")
        let entry = VibeHooksShape.Entry(
            name: "n", type: "pre_agent",
            command: spaced.hookCommand("acquire", tool: "vibe"),
            timeoutSeconds: 10, description: "d",
        )
        #expect(entry.rendered().contains { $0.hasPrefix("command = \"") && $0.hasSuffix("\"") })
    }

    @Test
    func `a triple quote in a comment does not swallow the next table`() throws {
        let content = "[[hooks]]\nname = \"adrafinil-acquire\"\ntype = \"pre_agent\"\ncommand = \"c\" # \"\"\"\n\n[[hooks]]\nname = \"mine\"\ntype = \"post_llm\"\ncommand = \"x\"\n"
        let out = try VibeHooksTOML.removing(names: ["adrafinil-acquire"], from: content, path: "x")
        #expect(!out.contains("adrafinil-acquire"))
        #expect(out.contains("[[hooks]]\nname = \"mine\"\ntype = \"post_llm\"\ncommand = \"x\"\n"))
    }

    @Test
    func `a name key quoted inside a multi line string does not claim the table`() throws {
        let content = "[[hooks]]\ncommand = '''\ncat <<EOF\nname = \"adrafinil-acquire\"\nEOF\n'''\nname = \"mine\"\ntype = \"post_llm\"\n"
        let out = try VibeHooksTOML.removing(names: ["adrafinil-acquire"], from: content, path: "x")
        #expect(out == content)
        let installed = try VibeHooksTOML.installing([], into: content, path: "x")
        #expect(installed.contains("name = \"mine\""))
    }

    @Test(arguments: ["\"hooks\" = []", "'hooks' = []", "hooks=[]  # none"])
    func `quoted or compact empty hooks keys are replaced`(line: String) throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try (line + "\n").write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        _ = try installer(home).install(for: .vibe, dryRun: false)
        #expect(try !read(home).contains("= []"))
        #expect(installer(home).installState(for: .vibe) == .installed)
    }

    @Test
    func `quoted populated hooks key is refused`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try "\"hooks\" = [{ name = \"x\" }]\n".write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        #expect(installer(home).installState(for: .vibe) == .configUnreadable)
    }

    @Test
    func `whitespace inside the command is part of the fingerprint`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let edited = try read(home).replacingOccurrences(of: "release --tool vibe", with: "release--tool vibe")
        try edited.write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        #expect(installer(home).installState(for: .vibe) == .modifiedExternally)
    }

    @Test
    func `reordered keys and comments are not drift`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let edited = try read(home).replacingOccurrences(of: "match = \"*\"\n", with: "# keep\nmatch   =   \"*\"  # all\n")
        try edited.write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        #expect(installer(home).installState(for: .vibe) == .installed)
    }

    @Test
    func `turn hooks only match the main agent`() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let text = try read(home)
        // pre_agent and post_agent are filtered to the top-level agent so sub-agents don't each take a hold.
        #expect(text.components(separatedBy: "match = \"main\"").count - 1 == 2)
        #expect(text.components(separatedBy: "match = \"*\"").count - 1 == 1)
    }

    /// `tomllib` is Python 3.11+; macOS's Command Line Tools python3 is older, so skip rather than fail.
    private func pythonHasTOMLLib() -> Bool {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        probe.arguments = ["python3", "-I", "-c", "import tomllib"]
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { return false }
        probe.waitUntilExit()
        return probe.terminationStatus == 0
    }

    @Test
    func `written file parses as toml`() throws {
        guard pythonHasTOMLLib() else { return }
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try wakatime.write(toFile: hooksPath(home), atomically: true, encoding: .utf8)
        _ = try installer(home).install(for: .vibe, dryRun: false)
        let py = Process()
        py.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        py.arguments = ["python3", "-I", "-c", "import tomllib,sys;d=tomllib.load(open(sys.argv[1],'rb'));assert len(d['hooks'])==4;assert all('strict' not in h for h in d['hooks'])", hooksPath(home)]
        try py.run()
        py.waitUntilExit()
        #expect(py.terminationStatus == 0)
    }
}
