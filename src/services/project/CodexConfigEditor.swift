import Foundation

/// Edits the parts of a project's `.codex/config.toml` that Blitz owns and keeps
/// every other line byte for byte. Blitz owns:
/// - the `[mcp_servers.blitz_macos]` table (its own keys; subtables a user adds are kept),
/// - the root keys `project_doc_fallback_filenames` and `project_doc_max_bytes`,
/// - removal of the tables older versions wrote for retired servers
///   (`[mcp_servers."blitz-iphone"]` and its `.env` subtable; `blitz-ios` variants too).
///
/// Line-based: a line is a table header when it starts with `[` outside a
/// multi-line string or a multi-line array/inline table.
enum CodexConfigEditor {
    static let ownedServer = "blitz_macos"
    static let retiredServers: Set<String> = ["blitz-iphone", "blitz_iphone", "blitz-ios", "blitz_ios"]
    static let ownedRootKeys = ["project_doc_fallback_filenames", "project_doc_max_bytes"]

    /// Returns the edited file. `rootKeys` are `key = value` lines (value already TOML),
    /// in the order they are added when missing; owned root keys not listed are removed.
    static func edit(_ existing: String?, rootKeys: [(key: String, value: String)], serverTable: [String]) -> String {
        guard let existing, !existing.isEmpty else {
            var lines = rootKeys.map { "\($0.key) = \($0.value)" }
            if !lines.isEmpty { lines.append("") }
            lines.append(contentsOf: serverTable)
            return lines.joined(separator: "\n") + "\n"
        }

        let endsWithNewline = existing.hasSuffix("\n")
        var lines = existing.components(separatedBy: "\n")
        if endsWithNewline { lines.removeLast() }

        let statements = scan(lines)

        // Sections: each table header and the lines up to the next header.
        var headerIndices = statements.filter(\.isHeader).map(\.start)
        let firstHeader = headerIndices.first ?? lines.count

        // Root keys: replace in place, remove unwanted ones, add missing ones.
        var replacements: [Int: [String]] = [:]  // start line -> new lines
        var removed = Set<Int>()
        var seenRootKeys = Set<String>()
        for statement in statements where statement.start < firstHeader {
            guard let key = statement.key, ownedRootKeys.contains(key) else { continue }
            let range = statement.start...statement.end
            if let wanted = rootKeys.first(where: { $0.key == key }), !seenRootKeys.contains(key) {
                seenRootKeys.insert(key)
                replacements[statement.start] = ["\(key) = \(wanted.value)"]
                removed.formUnion(range.dropFirst())
            } else {
                removed.formUnion(range)
            }
        }
        let missingRootKeys = rootKeys.filter { !seenRootKeys.contains($0.key) }.map { "\($0.key) = \($0.value)" }

        // Tables.
        var serverTableWritten = false
        headerIndices.append(lines.count)
        for (position, start) in headerIndices.dropLast().enumerated() {
            let next = headerIndices[position + 1]
            guard let path = statements.first(where: { $0.start == start })?.headerPath else { continue }
            let isOwned = path == ["mcp_servers", ownedServer]
            let isRetired = path.count >= 2 && path[0] == "mcp_servers" && retiredServers.contains(path[1])
            guard isOwned || isRetired else { continue }
            // Keep blank and comment lines that end the section: they belong to what follows.
            var end = next - 1
            while end > start, isBlankOrComment(lines[end]) { end -= 1 }
            if isOwned, !serverTableWritten {
                serverTableWritten = true
                replacements[start] = serverTable
                removed.formUnion((start + 1)...max(start, end))
                removed.remove(start)
            } else {
                removed.formUnion(start...end)
            }
        }

        let hasHeaders = firstHeader < lines.count
        func insertMissingRootKeys(_ output: inout [String]) {
            guard !missingRootKeys.isEmpty else { return }
            // After the last root line that is not blank; a blank line before the first table.
            var insertAt = output.count
            while insertAt > 0, output[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty { insertAt -= 1 }
            var block = missingRootKeys
            if hasHeaders, insertAt == output.count { block.append("") }
            output.insert(contentsOf: block, at: insertAt)
        }

        var output: [String] = []
        for (index, line) in lines.enumerated() {
            if index == firstHeader { insertMissingRootKeys(&output) }
            if let replacement = replacements[index] {
                output.append(contentsOf: replacement)
            } else if !removed.contains(index) {
                output.append(line)
            }
        }
        if !hasHeaders { insertMissingRootKeys(&output) }
        if !serverTableWritten {
            while let last = output.last, last.trimmingCharacters(in: .whitespaces).isEmpty { output.removeLast() }
            if !output.isEmpty { output.append("") }
            output.append(contentsOf: serverTable)
        }
        // Removing a retired table can leave two blank lines in a row where it was.
        output = collapseBlankRuns(output, original: lines)
        var result = output.joined(separator: "\n")
        // Keep a missing final newline only when the last line is still the user's.
        if endsWithNewline || output.last != lines.last {
            result += "\n"
        }
        return result
    }

    // MARK: - Scanning

    struct Statement {
        var start: Int
        var end: Int
        var isHeader: Bool
        var headerPath: [String]?
        var key: String?
    }

    /// Groups lines into statements: a header, a key/value (which may span lines),
    /// or a blank/comment line. Tracks strings and bracket depth so `[` inside a
    /// multi-line value is not taken for a header.
    static func scan(_ lines: [String]) -> [Statement] {
        var statements: [Statement] = []
        var index = 0
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                statements.append(Statement(start: index, end: index, isHeader: true, headerPath: headerPath(trimmed), key: nil))
                index += 1
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                statements.append(Statement(start: index, end: index, isHeader: false))
                index += 1
                continue
            }
            let key = trimmed.split(separator: "=", maxSplits: 1).first
                .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
            var state = ValueState()
            var end = index
            state.consume(lines[index], afterEquals: true)
            while state.isOpen, end + 1 < lines.count {
                end += 1
                state.consume(lines[end], afterEquals: false)
            }
            statements.append(Statement(start: index, end: end, isHeader: false, key: key))
            index = end + 1
        }
        return statements
    }

    private struct ValueState {
        var depth = 0
        var multilineQuote: String?  // "\"\"\"" or "'''"

        var isOpen: Bool { depth > 0 || multilineQuote != nil }

        mutating func consume(_ line: String, afterEquals: Bool) {
            var chars = Array(line)
            var i = 0
            if afterEquals, let eq = chars.firstIndex(of: "=") { i = eq + 1 }
            while i < chars.count {
                if let quote = multilineQuote {
                    if String(chars[i..<min(i + 3, chars.count)]) == quote {
                        multilineQuote = nil
                        i += 3
                    } else {
                        if quote == "\"\"\"", chars[i] == "\\" { i += 1 }
                        i += 1
                    }
                    continue
                }
                let c = chars[i]
                if c == "#" { break }
                if c == "\"" || c == "'" {
                    let triple = String(repeating: String(c), count: 3)
                    if String(chars[i..<min(i + 3, chars.count)]) == triple {
                        multilineQuote = triple
                        i += 3
                        continue
                    }
                    i += 1
                    while i < chars.count, chars[i] != c {
                        if c == "\"", chars[i] == "\\" { i += 1 }
                        i += 1
                    }
                    i += 1
                    continue
                }
                if c == "[" || c == "{" { depth += 1 }
                if c == "]" || c == "}" { depth = max(0, depth - 1) }
                i += 1
            }
            chars.removeAll()
        }
    }

    /// `[a."b-c".d]` -> ["a", "b-c", "d"]; `[[x]]` -> ["x"].
    static func headerPath(_ trimmedHeader: String) -> [String] {
        var body = Substring(trimmedHeader)
        while body.first == "[" { body = body.dropFirst() }
        var parts: [String] = []
        var current = ""
        var quote: Character?
        for c in body {
            if let q = quote {
                if c == q { quote = nil } else { current.append(c) }
                continue
            }
            if c == "\"" || c == "'" { quote = c; continue }
            if c == "]" { break }
            if c == "." { parts.append(current.trimmingCharacters(in: .whitespaces)); current = ""; continue }
            current.append(c)
        }
        parts.append(current.trimmingCharacters(in: .whitespaces))
        return parts
    }

    private static func isBlankOrComment(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.hasPrefix("#")
    }

    /// Collapses runs of blank lines to one, but only runs the original file did not have.
    private static func collapseBlankRuns(_ lines: [String], original: [String]) -> [String] {
        var maxOriginalRun = 0
        var run = 0
        for line in original {
            run = line.trimmingCharacters(in: .whitespaces).isEmpty ? run + 1 : 0
            maxOriginalRun = max(maxOriginalRun, run)
        }
        let limit = max(1, maxOriginalRun)
        var output: [String] = []
        run = 0
        for line in lines {
            run = line.trimmingCharacters(in: .whitespaces).isEmpty ? run + 1 : 0
            if run > limit { continue }
            output.append(line)
        }
        return output
    }
}
