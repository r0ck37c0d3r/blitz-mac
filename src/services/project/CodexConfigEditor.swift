import Foundation

/// Edits the parts of a project's `.codex/config.toml` that Blitz owns and keeps
/// every other line byte for byte. Blitz owns:
/// - in the `[mcp_servers.blitz_macos]` table, the keys its server table sets
///   (`command`, `cwd`, `enabled_tools`); other keys, comments and subtables are kept,
/// - its entry in `project_doc_fallback_filenames` (appended to a one-line array of strings)
///   and a minimum for `project_doc_max_bytes` (raised, never lowered),
/// - removal of the tables older versions wrote for retired servers
///   (`[mcp_servers."blitz-iphone"]` and its subtables; `blitz-ios` variants too).
///
/// Line-based: a line is a table header when it starts with `[` outside a
/// multi-line string or a multi-line array/inline table. The editor declines
/// (returns `.declined`, the caller leaves the file alone) when it cannot be sure
/// of the file's structure: a value still open at the end, more than one
/// `[mcp_servers.blitz_macos]` table, or the server defined in another spelling
/// (dotted keys, an inline table under `[mcp_servers]`, `[[mcp_servers]]`).
enum CodexConfigEditor {
    static let ownedServer = "blitz_macos"
    static let ownedTablePath = ["mcp_servers", ownedServer]
    static let retiredServers: Set<String> = ["blitz-iphone", "blitz_iphone", "blitz-ios", "blitz_ios"]
    static let fallbackKey = "project_doc_fallback_filenames"
    static let maxBytesKey = "project_doc_max_bytes"

    /// The root keys Blitz needs: its rules file among the fallback file names, and a
    /// minimum for the project doc size. nil fields are not touched.
    struct RootSettings: Equatable {
        var docFallbackPath: String?
        var docMaxBytes: Int?
        static let none = RootSettings()
    }

    enum Outcome: Equatable {
        case edited(String)
        case declined(String)
    }

    /// The edited file, or nil when the editor declines (see `apply`).
    static func edit(_ existing: String?, root: RootSettings, serverTable: [String]) -> String? {
        if case .edited(let text) = apply(existing, root: root, serverTable: serverTable) { return text }
        return nil
    }

    /// `serverTable` is the header line followed by `key = value` lines (values already TOML).
    static func apply(_ existing: String?, root: RootSettings, serverTable: [String]) -> Outcome {
        let ownedLines = Array(serverTable.dropFirst())
        guard let existing, !existing.isEmpty else {
            var lines: [String] = []
            if let path = root.docFallbackPath { lines.append("\(fallbackKey) = [\(quote(path))]") }
            if let bytes = root.docMaxBytes { lines.append("\(maxBytesKey) = \(bytes)") }
            if !lines.isEmpty { lines.append("") }
            lines.append(contentsOf: serverTable)
            return .edited(lines.joined(separator: "\n") + "\n")
        }

        // A byte order mark is put back in front of the result.
        let bom = existing.hasPrefix("\u{FEFF}") ? "\u{FEFF}" : ""
        let text = bom.isEmpty ? existing : String(existing.dropFirst())
        let crlf = usesCRLF(text)
        let endsWithNewline = text.unicodeScalars.last == "\n"
        let lines = splitLines(text)

        let statements = scan(lines)
        if statements.contains(where: \.isOpen) {
            return .declined("a value (array, inline table or multi-line string) is not closed")
        }

        // Structure checks, and where each owned/retired piece is.
        var tablePath: [String]? = nil  // nil = root
        var tableIsArray = false
        var ownedHeaders: [Int] = []  // statement indices
        var retiredHeaders: [Int] = []
        var headerStatements: [Int] = []
        for (n, statement) in statements.enumerated() {
            switch statement.kind {
            case .header(let path, let isArray):
                headerStatements.append(n)
                tablePath = path
                tableIsArray = isArray
                guard let path else { continue }
                if isArray {
                    if ownedTablePath.starts(with: path) || path.starts(with: ownedTablePath) {
                        return .declined("[[\(path.joined(separator: "."))]] holds the Blitz server")
                    }
                } else if path == ownedTablePath {
                    ownedHeaders.append(n)
                } else if path.count >= 2, path[0] == "mcp_servers", retiredServers.contains(path[1]) {
                    retiredHeaders.append(n)
                }
            case .keyValue(let keyPath):
                if tableIsArray { continue }
                let base = tablePath ?? []
                if base.starts(with: ownedTablePath) { continue }
                let full = base + keyPath
                if full.starts(with: ownedTablePath) || ownedTablePath.starts(with: full) {
                    return .declined("the Blitz server is defined as `\(full.joined(separator: "."))`; edit it by hand")
                }
            default:
                continue
            }
        }
        if ownedHeaders.count > 1 {
            return .declined("[mcp_servers.blitz_macos] appears \(ownedHeaders.count) times")
        }

        // Line edits: replacements keyed by start line, removed lines, insertions after a line.
        var replacements: [Int: [String]] = [:]  // new lines are marked by `NewLine`
        var removed = Set<Int>()
        var insertAfter: [Int: [String]] = [:]

        // Root keys (before the first header).
        let firstHeaderLine = headerStatements.first.map { statements[$0].start } ?? lines.count
        var seenFallback = false
        var seenMaxBytes = false
        for statement in statements where statement.start < firstHeaderLine {
            guard case .keyValue(let keyPath) = statement.kind, keyPath.count == 1 else { continue }
            if keyPath[0] == fallbackKey, let path = root.docFallbackPath, !seenFallback {
                seenFallback = true
                if statement.start != statement.end {
                    log("\(fallbackKey) spans several lines; add \(quote(path)) to it by hand if Codex should read the Blitz rules")
                } else if let newLine = appendingToStringArray(lines[statement.start], item: path, statement: statement) {
                    if newLine != lines[statement.start] { replacements[statement.start] = [newLine] }
                } else {
                    log("\(fallbackKey) is not a list of strings; leaving it unchanged")
                }
            } else if keyPath[0] == maxBytesKey, let bytes = root.docMaxBytes, !seenMaxBytes {
                seenMaxBytes = true
                let line = lines[statement.start]
                let value = valueText(line, statement: statement)
                if let current = Int(value.text.replacingOccurrences(of: "_", with: "")) {
                    if current < bytes {
                        replacements[statement.start] = [replacingValue(line, value: value, with: String(bytes))]
                    }
                } else {
                    log("\(maxBytesKey) is not a decimal number; leaving it unchanged")
                }
            }
        }
        var missingRootKeys: [String] = []
        if let path = root.docFallbackPath, !seenFallback { missingRootKeys.append("\(fallbackKey) = [\(quote(path))]") }
        if let bytes = root.docMaxBytes, !seenMaxBytes { missingRootKeys.append("\(maxBytesKey) = \(bytes)") }

        // Sections: header statement index -> last line of its section.
        func sectionEnd(_ headerStatement: Int) -> Int {
            let next = headerStatements.first { $0 > headerStatement }
            return next.map { statements[$0].start - 1 } ?? (lines.count - 1)
        }

        // Retired tables: removed, except trailing blank and comment lines (they belong to what follows).
        for n in retiredHeaders {
            let start = statements[n].start
            var end = sectionEnd(n)
            while end > start, isBlankOrComment(lines[end]) { end -= 1 }
            removed.formUnion(start...end)
        }

        // The owned table: replace Blitz's keys, keep the rest.
        var serverTableWritten = false
        if let n = ownedHeaders.first {
            serverTableWritten = true
            let headerLine = statements[n].start
            let end = sectionEnd(n)
            var wanted: [String: String] = [:]  // key -> full line
            var order: [String] = []
            for line in ownedLines {
                guard let key = line.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) else { continue }
                wanted[key] = line
                order.append(key)
            }
            var seen = Set<String>()
            var lastOwnedEnd: Int?
            for statement in statements where statement.start > headerLine && statement.start <= end {
                guard case .keyValue(let keyPath) = statement.kind, keyPath.count == 1,
                      let wantedLine = wanted[keyPath[0]] else { continue }
                let key = keyPath[0]
                if seen.contains(key) {
                    removed.formUnion(statement.start...statement.end)  // a duplicate of Blitz's key
                    continue
                }
                seen.insert(key)
                lastOwnedEnd = statement.end
                let wantedValue = wantedLine.split(separator: "=", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                if statement.start == statement.end {
                    let line = lines[statement.start]
                    let value = valueText(line, statement: statement)
                    if value.text != wantedValue {
                        replacements[statement.start] = [replacingValue(line, value: value, with: wantedValue)]
                    }
                } else {
                    replacements[statement.start] = [wantedLine]
                    removed.formUnion((statement.start + 1)...statement.end)
                }
            }
            let missing = order.filter { !seen.contains($0) }.compactMap { wanted[$0] }
            if !missing.isEmpty { insertAfter[lastOwnedEnd ?? headerLine, default: []].append(contentsOf: missing) }
        }

        // Assemble. New lines carry the file's line ending.
        let newEnding = crlf ? "\r" : ""
        var output: [OutLine] = []
        func insertMissingRootKeys() {
            guard !missingRootKeys.isEmpty else { return }
            var insertAt = output.count
            while insertAt > 0, isBlankOrComment(output[insertAt - 1].text) { insertAt -= 1 }
            var block = missingRootKeys.map { OutLine(text: $0 + newEnding) }
            let somethingFollows = insertAt < output.count || firstHeaderLine < lines.count
            if somethingFollows, !(insertAt < output.count && isBlank(output[insertAt].text)) {
                block.append(OutLine(text: newEnding))
            }
            output.insert(contentsOf: block, at: insertAt)
        }
        for (index, line) in lines.enumerated() {
            if index == firstHeaderLine { insertMissingRootKeys() }
            if let replacement = replacements[index] {
                output.append(contentsOf: replacement.map {
                    OutLine(text: !crlf || ($0.unicodeScalars.last == "\r") ? $0 : $0 + "\r", origin: index, changed: true)
                })
            } else if !removed.contains(index) {
                output.append(OutLine(text: line, origin: index))
            }
            if let inserted = insertAfter[index] {
                output.append(contentsOf: inserted.map { OutLine(text: $0 + newEnding) })
            }
        }
        if firstHeaderLine >= lines.count { insertMissingRootKeys() }
        if !serverTableWritten {
            if let last = output.last, !isBlank(last.text) { output.append(OutLine(text: newEnding)) }
            output.append(contentsOf: serverTable.map { OutLine(text: $0 + newEnding) })
        }
        // Removing a retired table can leave two blank lines in a row where it was.
        output = collapseBlankRuns(output, original: lines)

        // The file's last line had no line ending; if it is no longer last, it gets one.
        let lastIndex = lines.count - 1
        if !endsWithNewline, crlf,
           let position = output.firstIndex(where: { $0.origin == lastIndex }),
           position < output.count - 1, output[position].text.unicodeScalars.last != "\r" {
            output[position].text += "\r"
        }
        var result = output.map(\.text).joined(separator: "\n")
        // Keep a missing final newline only when the last line is still the user's, unchanged.
        if let last = output.last, endsWithNewline || last.origin != lastIndex || last.changed {
            result += "\n"
        }
        return .edited(bom + result)
    }

    /// Structure of `text`, for the caller's checks: whether a value is still open at the
    /// end, and how many `[mcp_servers.blitz_macos]` headers there are outside values.
    static func inspect(_ text: String) -> (openAtEnd: Bool, ownedHeaders: Int) {
        let body = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let statements = scan(splitLines(body))
        let owned = statements.filter {
            if case .header(let path, let isArray) = $0.kind { return !isArray && path == ownedTablePath }
            return false
        }.count
        return (statements.contains(where: \.isOpen), owned)
    }

    // MARK: - Scanning

    struct Statement {
        enum Kind: Equatable {
            case blankOrComment
            case header(path: [String]?, isArray: Bool)
            case keyValue(path: [String])
            case unknown
        }
        var start: Int
        var end: Int
        var kind: Kind
        /// Column just after `=` on the first line (key/value statements).
        var valueStart = 0
        /// Column of the `#` that starts a comment on the last line, if any.
        var commentStart: Int?
        /// The value runs past the end of the file.
        var isOpen = false
    }

    /// Groups lines into statements: a header, a key/value (which may span lines),
    /// or a blank/comment line. Tracks strings and bracket depth so `[` inside a
    /// multi-line value is not taken for a header.
    static func scan(_ lines: [String]) -> [Statement] {
        var statements: [Statement] = []
        var index = 0
        while index < lines.count {
            let chars = Array(lines[index])
            let trimmed = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                statements.append(Statement(start: index, end: index, kind: .blankOrComment))
                index += 1
                continue
            }
            if trimmed.hasPrefix("[") {
                let header = parseHeader(trimmed)
                statements.append(Statement(start: index, end: index, kind: .header(path: header?.path, isArray: header?.isArray ?? trimmed.hasPrefix("[["))))
                index += 1
                continue
            }
            guard let key = parseKey(chars) else {
                statements.append(Statement(start: index, end: index, kind: .unknown))
                index += 1
                continue
            }
            var state = ValueState()
            var end = index
            state.consume(chars, from: key.valueStart)
            while state.isOpen, end + 1 < lines.count {
                end += 1
                state.consume(Array(lines[end]), from: 0)
            }
            statements.append(Statement(start: index, end: end, kind: .keyValue(path: key.path),
                                        valueStart: key.valueStart, commentStart: state.commentStart,
                                        isOpen: state.isOpen))
            index = end + 1
        }
        return statements
    }

    private struct ValueState {
        var depth = 0
        var multilineQuote: [Character]?  // """ or '''
        var commentStart: Int?

        var isOpen: Bool { depth > 0 || multilineQuote != nil }

        mutating func consume(_ chars: [Character], from start: Int) {
            commentStart = nil
            var i = start
            func at(_ i: Int, _ s: [Character]) -> Bool {
                i + s.count <= chars.count && Array(chars[i..<(i + s.count)]) == s
            }
            while i < chars.count {
                if let quote = multilineQuote {
                    if at(i, quote) {
                        // Up to two more quote characters may close the string ("""a"""").
                        var j = i + 3
                        while j < chars.count, j < i + 5, chars[j] == quote[0] { j += 1 }
                        multilineQuote = nil
                        i = j
                    } else {
                        if quote[0] == "\"", chars[i] == "\\" { i += 1 }
                        i += 1
                    }
                    continue
                }
                let c = chars[i]
                if c == "#" { commentStart = i; break }
                if c == "\"" || c == "'" {
                    let triple: [Character] = [c, c, c]
                    if at(i, triple) {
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
        }
    }

    /// A dotted key up to `=`: `a."b.c".d = 1` -> (["a", "b.c", "d"], column after `=`).
    static func parseKey(_ chars: [Character]) -> (path: [String], valueStart: Int)? {
        var i = 0
        var path: [String] = []
        func skipSpace() { while i < chars.count, chars[i] == " " || chars[i] == "\t" { i += 1 } }
        while true {
            skipSpace()
            guard i < chars.count else { return nil }
            var segment = ""
            if chars[i] == "\"" || chars[i] == "'" {
                let q = chars[i]
                i += 1
                while i < chars.count, chars[i] != q {
                    if q == "\"", chars[i] == "\\", i + 1 < chars.count { i += 1 }
                    segment.append(chars[i])
                    i += 1
                }
                guard i < chars.count else { return nil }
                i += 1
            } else {
                while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "-" {
                    segment.append(chars[i])
                    i += 1
                }
                guard !segment.isEmpty else { return nil }
            }
            path.append(segment)
            skipSpace()
            guard i < chars.count else { return nil }
            if chars[i] == "." { i += 1; continue }
            if chars[i] == "=" { return (path, i + 1) }
            return nil
        }
    }

    /// `[a."b-c".d]  # x` -> (["a", "b-c", "d"], false); `[[x]]` -> (["x"], true).
    static func parseHeader(_ trimmed: String) -> (path: [String], isArray: Bool)? {
        var chars = Array(trimmed)
        let isArray = trimmed.hasPrefix("[[")
        chars.removeFirst(isArray ? 2 : 1)
        // Reuse the key parser by turning the closing bracket into `=`.
        var depthQuote: Character?
        for (i, c) in chars.enumerated() {
            if let q = depthQuote { if c == q { depthQuote = nil }; continue }
            if c == "\"" || c == "'" { depthQuote = c; continue }
            if c == "]" {
                chars[i] = "="
                guard let key = parseKey(Array(chars[...i])) else { return nil }
                if isArray, i + 1 >= chars.count || chars[i + 1] != "]" { return nil }
                return (key.path, isArray)
            }
        }
        return nil
    }

    /// The value on a one-line statement: its text (trimmed) and column range.
    private struct ValueText { var text: String; var range: Range<Int> }

    private static func valueText(_ line: String, statement: Statement) -> ValueText {
        let chars = Array(line)
        var lower = min(statement.valueStart, chars.count)
        var upper = statement.commentStart ?? chars.count
        while lower < upper, chars[lower].isWhitespace { lower += 1 }
        while upper > lower, chars[upper - 1].isWhitespace || chars[upper - 1] == "\r" { upper -= 1 }
        return ValueText(text: String(chars[lower..<upper]), range: lower..<upper)
    }

    private static func replacingValue(_ line: String, value: ValueText, with newValue: String) -> String {
        var chars = Array(line)
        chars.replaceSubrange(value.range, with: Array(newValue))
        return String(chars)
    }

    /// The line with `item` appended to its one-line array of strings; the line itself when
    /// the item is already there; nil when the value is not such an array.
    private static func appendingToStringArray(_ line: String, item: String, statement: Statement) -> String? {
        let value = valueText(line, statement: statement)
        let chars = Array(value.text)
        guard chars.first == "[", chars.last == "]" else { return nil }
        var items: [String] = []
        var i = 1
        var expectItem = true
        var lastSignificant = 0  // index in `chars` after which a new item goes
        while i < chars.count - 1 {
            let c = chars[i]
            if c == " " || c == "\t" { i += 1; continue }
            if c == "\"" || c == "'" {
                guard expectItem else { return nil }
                var s = ""
                i += 1
                while i < chars.count - 1, chars[i] != c {
                    if c == "\"", chars[i] == "\\" {
                        i += 1
                        guard i < chars.count - 1 else { return nil }
                        switch chars[i] {
                        case "\"", "\\": s.append(chars[i])
                        default: return nil  // other escapes: not compared, leave the value alone
                        }
                    } else {
                        s.append(chars[i])
                    }
                    i += 1
                }
                guard i < chars.count - 1 else { return nil }
                items.append(s)
                expectItem = false
                lastSignificant = i
                i += 1
                continue
            }
            if c == ",", !expectItem {
                expectItem = true
                lastSignificant = i
                i += 1
                continue
            }
            return nil
        }
        if items.contains(item) { return line }
        let insertion: String
        if items.isEmpty {
            insertion = quote(item)
        } else if expectItem {
            insertion = " " + quote(item)  // after a trailing comma
        } else {
            insertion = ", " + quote(item)
        }
        var lineChars = Array(line)
        lineChars.insert(contentsOf: Array(insertion), at: value.range.lowerBound + lastSignificant + 1)
        return String(lineChars)
    }

    /// Lines split at LF (scalar-wise: Swift treats CRLF as one Character), each keeping
    /// a CR before the LF; no empty last element for a final line ending.
    static func splitLines(_ text: String) -> [String] {
        var parts = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String(String.UnicodeScalarView($0)) }
        if text.unicodeScalars.last == "\n" { parts.removeLast() }
        return parts
    }

    /// True when the first line ending is CRLF.
    static func usesCRLF(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        guard let lf = scalars.firstIndex(of: "\n"), lf > scalars.startIndex else { return false }
        return scalars[scalars.index(before: lf)] == "\r"
    }

    static func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func isBlank(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func isBlankOrComment(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("#")
    }

    private static func log(_ message: String) {
        print("[CodexConfigEditor] \(message)")
    }

    /// Collapses runs of blank lines to one, but only runs the original file did not have.
    private struct OutLine {
        var text: String
        var origin: Int?  // index of the original line; nil for a new line
        var changed = false
    }

    private static func collapseBlankRuns(_ lines: [OutLine], original: [String]) -> [OutLine] {
        var maxOriginalRun = 0
        var run = 0
        for line in original {
            run = isBlank(line) ? run + 1 : 0
            maxOriginalRun = max(maxOriginalRun, run)
        }
        let limit = max(1, maxOriginalRun)
        var output: [OutLine] = []
        run = 0
        for line in lines {
            run = isBlank(line.text) ? run + 1 : 0
            if run > limit { continue }
            output.append(line)
        }
        return output
    }
}
