import Foundation

/// Mistral Vibe's `hooks.toml`: a list of `[[hooks]]` tables, one hook per table, each bound to a
/// single event `type`. Adrafinil needs three events (acquire at turn start, release at turn end and
/// at session end), so it owns **three** tables, told apart from the user's by their `name`.
///
/// The package has no TOML dependency and the file is shared with the user's own hooks (a WakaTime
/// heartbeat, say), so this edits at the **line** level instead of round-tripping through a parser:
/// every byte outside Adrafinil's tables survives an install/uninstall untouched — comments,
/// ordering, formatting. A table is ours when it is a `[[hooks]]` table whose `name` is one of
/// `Entry.name`s. The scanner understands exactly as much TOML as it needs to find table headers
/// (it skips multi-line strings, where a `[` at line start is not a header).
struct VibeHooksShape {
    /// One `[[hooks]]` table Adrafinil writes.
    struct Entry: Equatable {
        let name: String
        /// A Vibe hook event: `pre_agent`, `post_agent`, `session_end`, … (`after_tool` does not
        /// exist in current Vibe — it is `post_tool`).
        let type: String
        let command: String
        let timeoutSeconds: Double
        let description: String

        /// The table as `hooks.toml` text. Deliberately never sets `strict`: Vibe rejects it on
        /// `post_agent`, `notification` and the `session_*`/`pre_*` events, and a hook that fails
        /// should fail open, not abort the user's turn.
        func rendered() -> [String] {
            [
                "[[hooks]]",
                "name = \(VibeHooksTOML.basicString(name))",
                "type = \(VibeHooksTOML.basicString(type))",
                "command = \(VibeHooksTOML.basicString(command))",
                "match = \"*\"",
                "timeout = \(timeoutSeconds)",
                "description = \(VibeHooksTOML.basicString(description))",
            ]
        }
    }

    let configPath: String
    let entries: [Entry]

    // MARK: - Install / uninstall / state

    func install(dryRun: Bool) throws -> HookInstaller.InstallResult {
        let before = try readExisting()
        let after = try VibeHooksTOML.installing(entries, into: before ?? "", path: configPath)
        if after == (before ?? "") {
            return HookInstaller.InstallResult(summary: "already installed", diff: "(unchanged)")
        }
        if !dryRun { try write(after, replacing: before) }
        return HookInstaller.InstallResult(summary: "installed Vibe hooks", diff: Self.diff(before: before ?? "", after: after))
    }

    func uninstall(dryRun: Bool) throws -> HookInstaller.InstallResult {
        guard let before = try readExisting() else {
            return HookInstaller.InstallResult(summary: "nothing to remove", diff: "(unchanged)")
        }
        let after = try VibeHooksTOML.removing(names: Set(entries.map(\.name)), from: before, path: configPath)
        if after == before {
            return HookInstaller.InstallResult(summary: "nothing to remove", diff: "(unchanged)")
        }
        if !dryRun { try write(after, replacing: before) }
        return HookInstaller.InstallResult(summary: "removed Vibe hooks", diff: Self.diff(before: before, after: after))
    }

    func installState() -> HookInstallState {
        guard let content = try? readExisting() else {
            // Missing file: not installed. An existing file we can't read: unknowable.
            return FileManager.default.fileExists(atPath: configPath) ? .configUnreadable : .notInstalled
        }
        return (try? VibeHooksTOML.state(of: content, entries: entries, path: configPath)) ?? .configUnreadable
    }

    // MARK: - File IO

    /// The file's text, or nil when it doesn't exist. A file that exists but isn't readable UTF-8
    /// throws: treating it as empty would make the next write replace the user's hooks.
    private func readExisting() throws -> String? {
        guard FileManager.default.fileExists(atPath: configPath) else { return nil }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
              let text = String(data: data, encoding: .utf8) else {
            throw HookInstaller.SkipReason.configUnreadable(configPath)
        }
        return text
    }

    /// Writes `text`, refusing if the file changed since `before` was read (Vibe rewrites its own
    /// config files during sessions, and the user's WakaTime installer edits this one).
    private func write(_ text: String, replacing before: String?) throws {
        guard try readExisting() == before else {
            throw HookInstaller.SkipReason.concurrentModification(configPath)
        }
        try ConfigFileIO.ensureParentDir(of: configPath)
        try ConfigFileIO.writeString(text, to: configPath)
    }

    private static func diff(before: String, after: String) -> String {
        "BEFORE:\n\(before.isEmpty ? "(none)\n" : before)---\nAFTER:\n\(after)"
    }
}

/// Pure text transforms over a `hooks.toml` document. Kept free of file IO so the merge rules are
/// unit-tested directly against strings.
enum VibeHooksTOML {
    /// A `[[hooks]]` table located in a document.
    struct HooksTable {
        /// Line range of the table: its header through its last key line. Blank and comment lines
        /// trailing the last key stay out of the range — they belong to whatever follows.
        let lines: Range<Int>
        let name: String?
    }

    // MARK: Transforms

    /// `content` with `entries` present exactly once each: our existing tables are rewritten in
    /// place (the first keeps its position, any extras are dropped), and missing ones are appended.
    static func installing(_ entries: [VibeHooksShape.Entry], into content: String, path: String) throws -> String {
        var lines = splitLines(content)
        let scan = try scan(lines, path: path)
        let ours = Set(entries.map(\.name))
        var owned = scan.tables.filter { $0.name.map(ours.contains) ?? false }

        // An empty static `hooks = []` is legal TOML Vibe accepts, but `[[hooks]]` tables can't
        // coexist with it — drop that line first. (Tables below it shift up by one.)
        if let inline = scan.emptyInlineHooksLine {
            lines.remove(at: inline)
            owned = owned.map { HooksTable(lines: ($0.lines.lowerBound - 1) ..< ($0.lines.upperBound - 1), name: $0.name) }
        }

        let block = renderedBlock(entries)
        if let first = owned.first {
            for table in owned.dropFirst().reversed() {
                removeTable(table, from: &lines)
            }
            lines.replaceSubrange(first.lines, with: block)
        } else {
            if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty { lines.append("") }
            lines.append(contentsOf: block)
        }
        return joinLines(lines)
    }

    /// `content` without any table named in `names`, plus the blank lines that set each one apart.
    static func removing(names: Set<String>, from content: String, path: String) throws -> String {
        var lines = splitLines(content)
        let owned = try scan(lines, path: path).tables.filter { $0.name.map(names.contains) ?? false }
        for table in owned.reversed() {
            removeTable(table, from: &lines)
        }
        return joinLines(lines)
    }

    /// Install state: `.installed` when our tables are exactly what `install` would write.
    static func state(of content: String, entries: [VibeHooksShape.Entry], path: String) throws -> HookInstallState {
        let lines = splitLines(content)
        let ours = Set(entries.map(\.name))
        let owned = try scan(lines, path: path).tables.filter { $0.name.map(ours.contains) ?? false }
        if owned.isEmpty { return .notInstalled }
        // Compare key lines order- and whitespace-insensitively, so a user re-sorting the keys
        // doesn't read as drift but a changed command or event does.
        func fingerprint(_ keyLines: [String]) -> [String] {
            keyLines.map { $0.filter { !$0.isWhitespace } }.sorted()
        }
        let actual = owned.map { fingerprint(Array(lines[$0.lines])) }.sorted { $0.joined() < $1.joined() }
        let canonical = entries.map { fingerprint($0.rendered()) }.sorted { $0.joined() < $1.joined() }
        return actual == canonical ? .installed : .modifiedExternally
    }

    // MARK: Scanning

    struct Scan {
        var tables: [HooksTable]
        /// Index of a top-level `hooks = []` line, if present.
        var emptyInlineHooksLine: Int?
    }

    /// Finds every `[[hooks]]` table. Throws on a top-level non-empty `hooks = [...]`: that is a
    /// different spelling of the same list that a `[[hooks]]` append would turn into a TOML error.
    static func scan(_ lines: [String], path: String) throws -> Scan {
        var headers: [(index: Int, isHooks: Bool)] = []
        var inlineHooks: (index: Int, empty: Bool)?
        var stringState: String?

        for (index, raw) in lines.enumerated() {
            if stringState == nil {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("[") {
                    headers.append((index, isHooksHeader(trimmed)))
                } else if headers.isEmpty, let value = topLevelHooksValue(trimmed) {
                    inlineHooks = (index, value == "[]")
                }
            }
            updateStringState(raw, &stringState)
        }

        if let inlineHooks, !inlineHooks.empty {
            throw HookInstaller.SkipReason.configUnreadable(path)
        }

        var tables: [HooksTable] = []
        for (position, header) in headers.enumerated() where header.isHooks {
            let nextHeader = position + 1 < headers.count ? headers[position + 1].index : lines.count
            var end = header.index + 1
            for index in (header.index + 1) ..< max(header.index + 1, nextHeader) {
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty, !trimmed.hasPrefix("#") { end = index + 1 }
            }
            tables.append(HooksTable(lines: header.index ..< end, name: tableName(in: lines[header.index ..< end])))
        }
        return Scan(tables: tables, emptyInlineHooksLine: inlineHooks?.empty == true ? inlineHooks?.index : nil)
    }

    /// `[[hooks]]`, optionally followed by whitespace and a comment.
    private static func isHooksHeader(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("[[") else { return false }
        guard let close = trimmed.range(of: "]]") else { return false }
        let key = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2) ..< close.lowerBound]
            .trimmingCharacters(in: .whitespaces)
        let rest = trimmed[close.upperBound...].trimmingCharacters(in: .whitespaces)
        return key == "hooks" && (rest.isEmpty || rest.hasPrefix("#"))
    }

    /// The value text of a top-level `hooks = <value>` line (comment stripped), or nil for any
    /// other line. `hooks_dir = …` or `hooks.x = …` are different keys.
    private static func topLevelHooksValue(_ trimmed: String) -> String? {
        guard trimmed.hasPrefix("hooks") else { return nil }
        let afterKey = trimmed.dropFirst("hooks".count).drop { $0 == " " || $0 == "\t" }
        guard afterKey.first == "=" else { return nil }
        var value = String(afterKey.dropFirst())
        if let hash = value.firstIndex(of: "#") { value = String(value[..<hash]) }
        return value.filter { !$0.isWhitespace }
    }

    /// The table's `name = "…"` (basic or literal string), or nil.
    private static func tableName(in lines: ArraySlice<String>) -> String? {
        for raw in lines.dropFirst() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("name") else { continue }
            let afterKey = trimmed.dropFirst("name".count).drop { $0 == " " || $0 == "\t" }
            guard afterKey.first == "=" else { continue }
            let value = afterKey.dropFirst().drop { $0 == " " || $0 == "\t" }
            guard let quote = value.first, quote == "\"" || quote == "'" else { return nil }
            let body = value.dropFirst()
            guard let end = body.firstIndex(of: quote) else { return nil }
            return String(body[..<end])
        }
        return nil
    }

    /// Tracks whether the end of `line` is inside a `"""`/`'''` multi-line string, where a leading
    /// `[` is string content and not a table header.
    private static func updateStringState(_ line: String, _ state: inout String?) {
        var rest = Substring(line)
        while true {
            if let open = state {
                guard let close = rest.range(of: open) else { return }
                rest = rest[close.upperBound...]
                state = nil
            } else {
                let basic = rest.range(of: "\"\"\"")
                let literal = rest.range(of: "'''")
                switch (basic, literal) {
                case (nil, nil): return
                case let (basic?, nil): state = "\"\"\""; rest = rest[basic.upperBound...]
                case let (nil, literal?): state = "'''"; rest = rest[literal.upperBound...]
                case let (basic?, literal?):
                    if basic.lowerBound < literal.lowerBound {
                        state = "\"\"\""; rest = rest[basic.upperBound...]
                    } else {
                        state = "'''"; rest = rest[literal.upperBound...]
                    }
                }
            }
        }
    }

    // MARK: Line helpers

    /// Our tables, blank-line separated.
    private static func renderedBlock(_ entries: [VibeHooksShape.Entry]) -> [String] {
        entries.enumerated().flatMap { index, entry in
            (index == 0 ? [] : [""]) + entry.rendered()
        }
    }

    /// Removes `table` and the blank lines directly above it, so an install followed by an
    /// uninstall leaves the file as it started.
    private static func removeTable(_ table: HooksTable, from lines: inout [String]) {
        var start = table.lines.lowerBound
        while start > 0, lines[start - 1].trimmingCharacters(in: .whitespaces).isEmpty { start -= 1 }
        lines.removeSubrange(start ..< table.lines.upperBound)
    }

    private static func splitLines(_ content: String) -> [String] {
        var lines = content.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private static func joinLines(_ lines: [String]) -> String {
        lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// `text` as a TOML basic string.
    static func basicString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
