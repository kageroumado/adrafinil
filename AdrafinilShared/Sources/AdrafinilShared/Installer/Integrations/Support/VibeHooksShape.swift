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
        /// Vibe's `match` filter. `"main"` restricts a turn hook to the top-level agent: with `"*"`
        /// every sub-agent turn fires it too, under a fresh `session_id`, and each leaks a hold.
        var match: String = "*"

        /// The table as `hooks.toml` text. Deliberately never sets `strict`: Vibe rejects it on
        /// `post_agent`, `notification` and the `session_*`/`pre_*` events, and a hook that fails
        /// should fail open, not abort the user's turn.
        func rendered() -> [String] {
            [
                "[[hooks]]",
                "name = \(VibeHooksTOML.basicString(name))",
                "type = \(VibeHooksTOML.basicString(type))",
                "command = \(VibeHooksTOML.basicString(command))",
                "match = \(VibeHooksTOML.basicString(match))",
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
        return HookInstaller.InstallResult(summary: "installed Mistral Vibe hooks", diff: Self.diff(before: before ?? "", after: after))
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
        return HookInstaller.InstallResult(summary: "removed Mistral Vibe hooks", diff: Self.diff(before: before, after: after))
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
        let eol = lineEnding(of: content)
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
        return joinLines(lines, eol: eol)
    }

    /// `content` without any table named in `names`, plus the blank lines that set each one apart.
    static func removing(names: Set<String>, from content: String, path: String) throws -> String {
        let eol = lineEnding(of: content)
        var lines = splitLines(content)
        let owned = try scan(lines, path: path).tables.filter { $0.name.map(names.contains) ?? false }
        for table in owned.reversed() {
            removeTable(table, from: &lines)
        }
        return joinLines(lines, eol: eol)
    }

    /// Install state: `.installed` when our tables are exactly what `install` would write.
    static func state(of content: String, entries: [VibeHooksShape.Entry], path: String) throws -> HookInstallState {
        let lines = splitLines(content)
        let ours = Set(entries.map(\.name))
        let owned = try scan(lines, path: path).tables.filter { $0.name.map(ours.contains) ?? false }
        if owned.isEmpty { return .notInstalled }
        // Compare key lines order-insensitively, so a user re-sorting the keys doesn't read as
        // drift but a changed command or event does. Whitespace *inside* strings still counts:
        // `release --tool vibe` and `release--tool vibe` must differ.
        func fingerprint(_ keyLines: [String]) -> [String] {
            keyLines.map(structuralText).filter { !$0.isEmpty }.sorted()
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
            advance(raw, state: &stringState)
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

    /// The value text of a top-level `hooks = <value>` line (comment and whitespace stripped), or
    /// nil for any other line. The key may be bare or quoted: `"hooks" = []` is the same key.
    /// `hooks_dir = …` or `hooks.x = …` are different keys.
    private static func topLevelHooksValue(_ trimmed: String) -> String? {
        valueAfterKey("hooks", in: trimmed).map(structuralText)
    }

    /// The text after `key =` when `line` assigns exactly `key` (bare, `"key"` or `'key'`), else nil.
    private static func valueAfterKey(_ key: String, in line: String) -> String? {
        for spelling in [key, "\"\(key)\"", "'\(key)'"] where line.hasPrefix(spelling) {
            let after = line.dropFirst(spelling.count).drop { $0 == " " || $0 == "\t" }
            if after.first == "=" { return String(after.dropFirst()) }
        }
        return nil
    }

    /// The table's `name = "…"` (basic or literal string), or nil. Lines inside a multi-line string
    /// — a command that quotes `name = "adrafinil-acquire"` — are string content, not keys.
    private static func tableName(in lines: ArraySlice<String>) -> String? {
        var stringState: String?
        for raw in lines.dropFirst() {
            let isKeyLine = stringState == nil
            advance(raw, state: &stringState)
            guard isKeyLine,
                  let rawValue = valueAfterKey("name", in: raw.trimmingCharacters(in: .whitespaces)) else { continue }
            let value = rawValue.drop { $0 == " " || $0 == "\t" }
            guard let quote = value.first, quote == "\"" || quote == "'" else { return nil }
            let body = value.dropFirst()
            guard let end = body.firstIndex(of: quote) else { return nil }
            return String(body[..<end])
        }
        return nil
    }

    /// Advances the multi-line-string state across `line`: afterwards `state` is the `"""`/`'''`
    /// delimiter still open at the end of the line, or nil. Comments (`# """`) and single-line
    /// strings (`"a \""`) are skipped, so only a real multi-line opener counts — and a leading `[`
    /// inside one is string content, not a table header.
    private static func advance(_ line: String, state: inout String?) {
        let chars = Array(line)
        func matches(_ delimiter: String, at index: Int) -> Bool {
            let d = Array(delimiter)
            return index + d.count <= chars.count && Array(chars[index ..< index + d.count]) == d
        }
        var i = 0
        while i < chars.count {
            if let open = state {
                if open == "\"\"\"", chars[i] == "\\" {
                    i += 2
                } else if matches(open, at: i) {
                    state = nil
                    i += 3
                } else {
                    i += 1
                }
                continue
            }
            switch chars[i] {
            case "#":
                return
            case "\"" where matches("\"\"\"", at: i):
                state = "\"\"\""
                i += 3
            case "'" where matches("'''", at: i):
                state = "'''"
                i += 3
            case "\"":
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    i += chars[i] == "\\" ? 2 : 1
                }
                i += 1
            case "'":
                i += 1
                while i < chars.count, chars[i] != "'" {
                    i += 1
                }
                i += 1
            default:
                i += 1
            }
        }
    }

    /// `line` without a trailing comment and without whitespace outside strings: a stable form for
    /// comparing key lines, where whitespace inside a string (`release --tool vibe`) still matters.
    static func structuralText(_ line: String) -> String {
        var out = ""
        var quote: Character?
        var escaped = false
        for ch in line {
            if let q = quote {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\", q == "\"" {
                    escaped = true
                } else if ch == q {
                    quote = nil
                }
            } else if ch == "#" {
                break
            } else if ch == "\"" || ch == "'" {
                quote = ch
                out.append(ch)
            } else if !ch.isWhitespace {
                out.append(ch)
            }
        }
        return out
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
        while start > 0, lines[start - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            start -= 1
        }
        lines.removeSubrange(start ..< table.lines.upperBound)
    }

    /// The line ending the document uses. A CRLF file is rewritten with CRLF, so the user's bytes
    /// outside our tables come back unchanged. A file with any CRLF is treated as CRLF throughout.
    private static func lineEnding(of content: String) -> String {
        content.contains("\r\n") ? "\r\n" : "\n"
    }

    /// The document's lines without their terminators. `components(separatedBy:)` splits on the
    /// `\n` inside a CRLF pair, which leaves a trailing `\r` on each line; that `\r` is stripped
    /// here so headers and keys match. (`split(separator:)` would not work: Swift treats `\r\n`
    /// as one `Character`.)
    private static func splitLines(_ content: String) -> [String] {
        var lines = content.components(separatedBy: "\n").map { line in
            line.hasSuffix("\r") ? String(line.dropLast()) : line
        }
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private static func joinLines(_ lines: [String], eol: String) -> String {
        lines.isEmpty ? "" : lines.joined(separator: eol) + eol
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
