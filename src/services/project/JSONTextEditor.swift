import Foundation

/// Changes existing JSON text so it holds `target`, rewriting only the values that differ.
///
/// Everything else keeps its bytes: key order, indentation, number spelling (`0.7`,
/// `3.0`), escapes, duplicate keys, line endings and the final newline. A changed
/// scalar is replaced in place; a new key is appended at the end of its object and a
/// new array element is put where it belongs, both in the container's indentation
/// (spaces or tabs as the file uses them). A key absent from `target` is removed.
///
/// For a duplicate key the first occurrence is the one compared and edited, since
/// that is the one `JSONSerialization` reads; later ones are kept as they are.
/// Callers must check the result (`JSONSerialization` parse + compare with `target`)
/// before writing it: anything this editor cannot express shows up there.
enum JSONTextEditor {
    /// nil when `original` is not a JSON object this tokenizer can read.
    static func render(original: String, target: [String: Any]) -> String? {
        let scalars = Array(original.unicodeScalars)
        var parser = Parser(s: scalars)
        parser.skipSpace()
        let prefixEnd = parser.i
        guard parser.i < scalars.count, scalars[parser.i] == "{", let root = parser.parseValue() else { return nil }
        parser.skipSpace()
        guard parser.i == scalars.count else { return nil }
        let style = Style(scalars: scalars, colon: parser.firstColon)
        let renderer = Renderer(s: scalars, style: style)
        let body = renderer.render(root, target: target as NSDictionary)
        return renderer.text(0..<prefixEnd) + body + renderer.text(root.range.upperBound..<scalars.count)
    }

    // MARK: - Tokens

    final class Node {
        enum Kind { case object, array, scalar }
        let kind: Kind
        var range: Range<Int>
        var items: [Item] = []
        init(kind: Kind, range: Range<Int>) {
            self.kind = kind
            self.range = range
        }
    }

    struct Item {
        var key: String?
        /// From the key (objects) or the value (arrays) to the end of the value.
        var range: Range<Int>
        var value: Node
    }

    private struct Parser {
        let s: [Unicode.Scalar]
        var i = 0
        var firstColon: String?

        mutating func skipSpace() {
            while i < s.count, s[i] == " " || s[i] == "\t" || s[i] == "\n" || s[i] == "\r" || s[i] == "\u{FEFF}" { i += 1 }
        }

        mutating func parseValue() -> Node? {
            guard i < s.count else { return nil }
            let start = i
            switch s[i] {
            case "{", "[":
                let isObject = s[i] == "{"
                let close: Unicode.Scalar = isObject ? "}" : "]"
                let node = Node(kind: isObject ? .object : .array, range: start..<start)
                i += 1
                skipSpace()
                if i < s.count, s[i] == close {
                    i += 1
                    node.range = start..<i
                    return node
                }
                while true {
                    skipSpace()
                    let itemStart = i
                    var key: String?
                    if isObject {
                        guard i < s.count, s[i] == "\"", let keyRange = parseString() else { return nil }
                        key = decodeString(keyRange)
                        guard key != nil else { return nil }
                        let colonStart = i
                        skipSpace()
                        guard i < s.count, s[i] == ":" else { return nil }
                        i += 1
                        skipSpace()
                        if firstColon == nil { firstColon = String(String.UnicodeScalarView(s[colonStart..<i])) }
                    }
                    guard let value = parseValue() else { return nil }
                    node.items.append(Item(key: key, range: itemStart..<value.range.upperBound, value: value))
                    skipSpace()
                    guard i < s.count else { return nil }
                    if s[i] == "," { i += 1; continue }
                    if s[i] == close { i += 1; break }
                    return nil
                }
                node.range = start..<i
                return node
            case "\"":
                guard let range = parseString() else { return nil }
                return Node(kind: .scalar, range: range)
            default:
                while i < s.count, !(s[i] == "," || s[i] == "]" || s[i] == "}" || s[i] == " " || s[i] == "\t"
                                     || s[i] == "\n" || s[i] == "\r") { i += 1 }
                guard i > start else { return nil }
                return Node(kind: .scalar, range: start..<i)
            }
        }

        /// The range of a string token including its quotes.
        mutating func parseString() -> Range<Int>? {
            let start = i
            i += 1
            while i < s.count, s[i] != "\"" {
                if s[i] == "\\" { i += 1 }
                i += 1
            }
            guard i < s.count else { return nil }
            i += 1
            return start..<i
        }

        func decodeString(_ range: Range<Int>) -> String? {
            let raw = String(String.UnicodeScalarView(s[range]))
            return (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)) as? String
        }
    }

    // MARK: - Output

    private struct Style {
        let newline: String
        let unit: String
        let colon: String
        let multiline: Bool
        let inlineSeparator: String

        init(scalars: [Unicode.Scalar], colon: String?) {
            let text = String(String.UnicodeScalarView(scalars))
            newline = CodexConfigEditor.usesCRLF(text) ? "\r\n" : "\n"
            self.colon = colon ?? ": "
            multiline = hasLineBreak(text.trimmingCharacters(in: .whitespacesAndNewlines))
            inlineSeparator = text.contains(", ") || !text.contains(",") ? ", " : ","
            var unit = "  "
            var smallest = Int.max
            for line in CodexConfigEditor.splitLines(text).dropFirst() {
                let indent = line.prefix { $0 == " " || $0 == "\t" }
                guard !indent.isEmpty, indent.count < line.count else { continue }
                if indent.hasPrefix("\t") { unit = "\t"; break }
                if indent.count < smallest { smallest = indent.count; unit = String(indent) }
            }
            self.unit = unit
        }
    }

    private struct Renderer {
        let s: [Unicode.Scalar]
        let style: Style

        func text(_ range: Range<Int>) -> String {
            String(String.UnicodeScalarView(s[range]))
        }

        func value(of node: Node) -> NSObject? {
            (try? JSONSerialization.jsonObject(with: Data(text(node.range).utf8), options: .fragmentsAllowed)) as? NSObject
        }

        /// Indentation of the line `position` is on.
        func lineIndent(at position: Int) -> String {
            var start = position
            while start > 0, s[start - 1] != "\n" { start -= 1 }
            var end = start
            while end < s.count, s[end] == " " || s[end] == "\t" { end += 1 }
            return text(start..<end)
        }

        func render(_ node: Node, target: NSObject) -> String {
            if let old = value(of: node), old.isEqual(target) { return text(node.range) }
            switch node.kind {
            case .object:
                if let dict = target as? NSDictionary { return renderObject(node, target: dict) }
            case .array:
                if let array = target as? NSArray { return renderArray(node, target: array) }
            case .scalar:
                break
            }
            return serialize(target, indent: lineIndent(at: node.range.lowerBound), multiline: isMultiline(node))
        }

        private func isMultiline(_ node: Node) -> Bool {
            node.kind == .scalar ? style.multiline : (hasLineBreak(text(node.range)) || (node.items.isEmpty && style.multiline))
        }

        enum Piece {
            case original(Int, String)  // original item index, its (possibly edited) text
            case new(String)
        }

        func renderObject(_ node: Node, target: NSDictionary) -> String {
            var pieces: [Piece] = []
            var seen = Set<String>()
            for (index, item) in node.items.enumerated() {
                guard let key = item.key else { continue }
                guard let wanted = target[key] as? NSObject else { continue }  // removed
                if seen.contains(key) {
                    pieces.append(.original(index, text(item.range)))  // a later duplicate: kept as it is
                    continue
                }
                seen.insert(key)
                let keyText = text(item.range.lowerBound..<item.value.range.lowerBound)
                pieces.append(.original(index, keyText + render(item.value, target: wanted)))
            }
            let indent = itemIndent(node)
            let multiline = isMultiline(node)
            let newKeys = (target.allKeys as? [String] ?? []).filter { !seen.contains($0) }.sorted()
            for key in newKeys {
                guard let wanted = target[key] as? NSObject else { continue }
                pieces.append(.new(serialize(key as NSString, indent: indent, multiline: false) + style.colon
                    + serialize(wanted, indent: indent, multiline: multiline)))
            }
            return assemble(node, pieces: pieces, open: "{", close: "}")
        }

        func renderArray(_ node: Node, target: NSArray) -> String {
            let wanted = target.compactMap { $0 as? NSObject }
            let indent = itemIndent(node)
            let multiline = isMultiline(node)
            var pieces: [Piece] = []
            // Same length and each pair equal or both containers of one kind: edit pairwise,
            // so a changed object inside an array keeps its other bytes.
            let pairwise = wanted.count == node.items.count && zip(node.items, wanted).allSatisfy { item, target in
                if let old = value(of: item.value), old.isEqual(target) { return true }
                switch item.value.kind {
                case .object: return target is NSDictionary
                case .array: return target is NSArray
                case .scalar: return false
                }
            }
            if pairwise {
                for (index, item) in node.items.enumerated() {
                    pieces.append(.original(index, render(item.value, target: wanted[index])))
                }
                return assemble(node, pieces: pieces, open: "[", close: "]")
            }
            // Keep the longest run of equal elements in order; drop and add around it.
            let old = node.items.map { value(of: $0.value) ?? NSNull() }
            let n = old.count, m = wanted.count
            var lcs = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
            for a in stride(from: n - 1, through: 0, by: -1) {
                for b in stride(from: m - 1, through: 0, by: -1) {
                    lcs[a][b] = old[a].isEqual(wanted[b]) ? lcs[a + 1][b + 1] + 1 : max(lcs[a + 1][b], lcs[a][b + 1])
                }
            }
            var a = 0, b = 0
            while b < m {
                if a < n, old[a].isEqual(wanted[b]) {
                    pieces.append(.original(a, text(node.items[a].range)))
                    a += 1; b += 1
                } else if a < n, lcs[a + 1][b] >= lcs[a][b + 1] {
                    a += 1  // dropped
                } else {
                    pieces.append(.new(serialize(wanted[b], indent: indent, multiline: multiline)))
                    b += 1
                }
            }
            return assemble(node, pieces: pieces, open: "[", close: "]")
        }

        /// Indentation of a container's items.
        private func itemIndent(_ node: Node) -> String {
            if let first = node.items.first {
                let lead = text((node.range.lowerBound + 1)..<first.range.lowerBound)
                if hasLineBreak(lead) { return lineIndent(at: first.range.lowerBound) }
                return lineIndent(at: node.range.lowerBound)
            }
            return lineIndent(at: node.range.lowerBound) + style.unit
        }

        private func assemble(_ node: Node, pieces: [Piece], open: String, close: String) -> String {
            let unchanged = pieces.count == node.items.count && pieces.enumerated().allSatisfy { position, piece in
                if case .original(let index, let pieceText) = piece {
                    return index == position && pieceText == text(node.items[index].range)
                }
                return false
            }
            if unchanged { return text(node.range) }
            guard !pieces.isEmpty else { return open + close }

            let lead: String, trail: String, typicalSeparator: String
            var separators: [String] = []
            if let first = node.items.first, let last = node.items.last {
                lead = text((node.range.lowerBound + 1)..<first.range.lowerBound)
                trail = text(last.range.upperBound..<(node.range.upperBound - 1))
                for k in 0..<(node.items.count - 1) {
                    separators.append(text(node.items[k].range.upperBound..<node.items[k + 1].range.lowerBound))
                }
                if let firstSeparator = separators.first {
                    typicalSeparator = firstSeparator
                } else if hasLineBreak(lead) {
                    typicalSeparator = "," + lead
                } else {
                    typicalSeparator = style.inlineSeparator
                }
            } else if style.multiline {
                let indent = lineIndent(at: node.range.lowerBound)
                lead = style.newline + indent + style.unit
                trail = style.newline + indent
                typicalSeparator = "," + lead
            } else {
                lead = ""
                trail = ""
                typicalSeparator = style.inlineSeparator
            }
            var out = open + lead
            for (position, piece) in pieces.enumerated() {
                if position > 0 { out += position - 1 < separators.count ? separators[position - 1] : typicalSeparator }
                switch piece {
                case .original(_, let pieceText), .new(let pieceText): out += pieceText
                }
            }
            return out + trail + close
        }

        /// A new value, sorted keys, at `indent` (the indentation of the line it starts on).
        func serialize(_ value: NSObject, indent: String, multiline: Bool) -> String {
            let nl = style.newline
            if let dict = value as? NSDictionary {
                let keys = (dict.allKeys as? [String] ?? []).sorted()
                guard !keys.isEmpty else { return "{}" }
                let inner = indent + style.unit
                let members = keys.map { key in
                    serialize(key as NSString, indent: inner, multiline: false) + style.colon
                        + serialize(dict[key] as? NSObject ?? NSNull(), indent: inner, multiline: multiline)
                }
                return multiline
                    ? "{" + nl + members.map { inner + $0 }.joined(separator: "," + nl) + nl + indent + "}"
                    : "{" + members.joined(separator: style.inlineSeparator) + "}"
            }
            if let array = value as? NSArray {
                guard array.count > 0 else { return "[]" }
                let inner = indent + style.unit
                let elements = array.map { serialize($0 as? NSObject ?? NSNull(), indent: inner, multiline: multiline) }
                return multiline
                    ? "[" + nl + elements.map { inner + $0 }.joined(separator: "," + nl) + nl + indent + "]"
                    : "[" + elements.joined(separator: style.inlineSeparator) + "]"
            }
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            if value is NSNull { return "null" }
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]) else {
                return "null"
            }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

/// Scalar-wise: Swift treats CRLF as one Character, so `contains("\n")` misses it.
private func hasLineBreak(_ text: String) -> Bool {
    text.unicodeScalars.contains("\n")
}
