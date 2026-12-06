import Foundation

/// A parsed JSON or YAML document from an imported file. Key order is kept, because it carries meaning in
/// several formats (OpenAPI paths, Insomnia environment data). Everything in it is untrusted: accessors
/// return `nil` when the shape is not what the caller expects.
indirect enum ImportValue: Sendable, Equatable {
    case string(String)
    /// The number exactly as written, so `1.10` stays `1.10` when it becomes a variable value.
    case number(String)
    case bool(Bool)
    case null
    case array([ImportValue])
    case object([(String, ImportValue)])

    static func == (a: ImportValue, b: ImportValue) -> Bool {
        switch (a, b) {
        case (.string(let x), .string(let y)), (.number(let x), .number(let y)): x == y
        case (.bool(let x), .bool(let y)): x == y
        case (.null, .null): true
        case (.array(let x), .array(let y)): x == y
        case (.object(let x), .object(let y)): x.map(\.0) == y.map(\.0) && x.map(\.1) == y.map(\.1)
        default: false
        }
    }

    /// The first member named `key` of an object.
    subscript(key: String) -> ImportValue? {
        guard case .object(let members) = self else { return nil }
        return members.first { $0.0 == key }?.1
    }

    var string: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    /// A scalar as text: strings, numbers and booleans (Postman and Insomnia write values of any type).
    var text: String? {
        switch self {
        case .string(let text), .number(let text): text
        case .bool(let value): value ? "true" : "false"
        default: nil
        }
    }

    var bool: Bool? {
        switch self {
        case .bool(let value): value
        case .string(let text): text == "true" ? true : text == "false" ? false : nil
        default: nil
        }
    }

    var int: Int? {
        switch self {
        case .number(let text), .string(let text): Int(text) ?? Double(text).flatMap { $0.isFinite ? Int(exactly: $0.rounded()) : nil }
        default: nil
        }
    }

    var array: [ImportValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    var members: [(String, ImportValue)]? {
        if case .object(let members) = self { return members }
        return nil
    }

    var isObject: Bool { members != nil }

    /// JSON text for a value (an example body, GraphQL variables), pretty-printed with two spaces.
    var jsonText: String {
        var out = ""
        func write(_ value: ImportValue, _ indent: Int) {
            let pad = String(repeating: "  ", count: indent + 1), closing = String(repeating: "  ", count: indent)
            switch value {
            case .string(let text): out += ExportValue.jsonString(text)
            case .number(let text): out += text
            case .bool(let flag): out += flag ? "true" : "false"
            case .null: out += "null"
            case .array(let items):
                guard !items.isEmpty else { out += "[]"; return }
                out += "[\n"
                for (index, item) in items.enumerated() {
                    out += pad
                    write(item, indent + 1)
                    out += index == items.count - 1 ? "\n" : ",\n"
                }
                out += closing + "]"
            case .object(let members):
                guard !members.isEmpty else { out += "{}"; return }
                out += "{\n"
                for (index, (key, item)) in members.enumerated() {
                    out += pad + ExportValue.jsonString(key) + ": "
                    write(item, indent + 1)
                    out += index == members.count - 1 ? "\n" : ",\n"
                }
                out += closing + "}"
            }
        }
        write(self, 0)
        return out
    }

    /// Nesting allowed in imported documents; deeper input is refused rather than risking the stack.
    static let maximumDepth = 128

    /// Parses JSON (RFC 8259) or, failing that, the YAML subset used by API tools (see `YAMLReader`).
    static func parse(_ text: String) throws(ImportError) -> ImportValue {
        let trimmed = text.drop { $0 == "\u{FEFF}" || $0.isWhitespace }
        var yaml = YAMLReader(text)
        if trimmed.first == "{" || trimmed.first == "[" {
            var json = JSONReader(text)
            do { return try json.parse() } catch {
                // A YAML flow document can start with a brace too; report the JSON error if YAML fails as well.
                if let value = try? yaml.parse() { return value }
                throw error
            }
        }
        return try yaml.parse()
    }
}

/// A strict JSON reader that keeps key order and limits nesting.
private struct JSONReader {
    let bytes: [UInt8]
    var index = 0

    init(_ text: String) {
        var bytes = Array(text.utf8)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        self.bytes = bytes
    }

    mutating func parse() throws(ImportError) -> ImportValue {
        let value = try parseValue(depth: 0)
        skipWhitespace()
        guard index == bytes.count else { throw failure("Unexpected text after the JSON value") }
        return value
    }

    private func failure(_ message: String) -> ImportError {
        let line = bytes[..<min(index, bytes.count)].count { $0 == 0x0A } + 1
        return .malformed("\(message) (JSON line \(line)).")
    }

    private mutating func skipWhitespace() {
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
    }

    private mutating func parseValue(depth: Int) throws(ImportError) -> ImportValue {
        guard depth < ImportValue.maximumDepth else { throw failure("The document is nested too deeply") }
        skipWhitespace()
        guard index < bytes.count else { throw failure("Unexpected end of the document") }
        switch bytes[index] {
        case UInt8(ascii: "{"):
            index += 1
            var members: [(String, ImportValue)] = []
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(members) }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw failure("Expected a quoted key") }
                let key = try parseString()
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw failure("Expected “:”") }
                index += 1
                members.append((key, try parseValue(depth: depth + 1)))
                skipWhitespace()
                guard index < bytes.count else { throw failure("Unexpected end of the document") }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(members) }
                throw failure("Expected “,” or “}”")
            }
        case UInt8(ascii: "["):
            index += 1
            var items: [ImportValue] = []
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
            while true {
                items.append(try parseValue(depth: depth + 1))
                skipWhitespace()
                guard index < bytes.count else { throw failure("Unexpected end of the document") }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                throw failure("Expected “,” or “]”")
            }
        case UInt8(ascii: "\""):
            return .string(try parseString())
        case UInt8(ascii: "t"): return try literal("true", .bool(true))
        case UInt8(ascii: "f"): return try literal("false", .bool(false))
        case UInt8(ascii: "n"): return try literal("null", .null)
        default:
            return try parseNumber()
        }
    }

    private mutating func literal(_ word: String, _ value: ImportValue) throws(ImportError) -> ImportValue {
        let utf8 = Array(word.utf8)
        guard bytes.count - index >= utf8.count, Array(bytes[index..<index + utf8.count]) == utf8 else { throw failure("Unexpected text") }
        index += utf8.count
        return value
    }

    private mutating func parseNumber() throws(ImportError) -> ImportValue {
        let start = index
        func digits() -> Bool {
            let begin = index
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            return index > begin
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
        guard digits() else { throw failure("Unexpected text") }
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            guard digits() else { throw failure("Invalid number") }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard digits() else { throw failure("Invalid number") }
        }
        return .number(String(decoding: bytes[start..<index], as: UTF8.self))
    }

    private mutating func parseString() throws(ImportError) -> String {
        index += 1
        var out: [UInt8] = []
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "\""):
                return String(decoding: out, as: UTF8.self)
            case UInt8(ascii: "\\"):
                guard index < bytes.count else { throw failure("Unterminated string") }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "\""): out.append(0x22)
                case UInt8(ascii: "\\"): out.append(0x5C)
                case UInt8(ascii: "/"): out.append(0x2F)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    var scalar = try hex4()
                    if (0xD800...0xDBFF).contains(scalar), bytes.count - index >= 6,
                       bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") {
                        index += 2
                        let low = try hex4()
                        guard (0xDC00...0xDFFF).contains(low) else { throw failure("Invalid surrogate pair") }
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    }
                    // A lone surrogate can't be represented; it becomes U+FFFD as in most JSON readers.
                    out.append(contentsOf: Array(String(Character(Unicode.Scalar(scalar) ?? "\u{FFFD}")).utf8))
                default: throw failure("Invalid escape")
                }
            case 0x00...0x1F:
                throw failure("Control character in a string")
            default:
                out.append(byte)
            }
        }
        throw failure("Unterminated string")
    }

    private mutating func hex4() throws(ImportError) -> UInt32 {
        guard bytes.count - index >= 4, let value = UInt32(String(decoding: bytes[index..<index + 4], as: UTF8.self), radix: 16) else {
            throw failure("Invalid \\u escape")
        }
        index += 4
        return value
    }
}

/// Reads the YAML 1.2 subset that API tools write: block mappings and sequences, flow collections, plain,
/// single- and double-quoted scalars, literal and folded block scalars, and comments. Anchors, aliases,
/// tags, complex keys and multiple documents are refused rather than misread. Plain scalars resolve with
/// the YAML 1.2 core schema (`yes` stays a string).
struct YAMLReader {
    private struct Line {
        var number: Int
        var indent: Int
        var text: String
    }

    private var lines: [Line] = []
    private var position = 0

    init(_ text: String) {
        var text = text
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        for (offset, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            var line = Substring(raw)
            if line.hasSuffix("\r") { line = line.dropLast() }
            let indent = line.prefix { $0 == " " }.count
            lines.append(Line(number: offset + 1, indent: indent, text: String(line.dropFirst(indent))))
        }
    }

    private func failure(_ message: String, line: Int? = nil) -> ImportError {
        let number = line ?? (position < lines.count ? lines[position].number : lines.count)
        return .malformed("\(message) (YAML line \(number)).")
    }

    private static func isIgnorable(_ line: Line) -> Bool {
        line.text.isEmpty || line.text.hasPrefix("#") || line.text.allSatisfy { $0 == " " || $0 == "\t" }
    }

    mutating func parse() throws(ImportError) -> ImportValue {
        skipIgnorable()
        if position < lines.count, lines[position].indent == 0, lines[position].text.hasPrefix("%") {
            throw failure("YAML directives are not supported")
        }
        if position < lines.count, lines[position].indent == 0, lines[position].text == "---" || lines[position].text.hasPrefix("--- ") {
            let rest = lines[position].text.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty || rest.hasPrefix("#") { position += 1 } else { lines[position].text = rest; lines[position].indent = 4 }
        }
        skipIgnorable()
        guard position < lines.count else { return .null }
        let value = try parseNode(minIndent: 0, depth: 0)
        skipIgnorable()
        if position < lines.count {
            let text = lines[position].text
            if lines[position].indent == 0 && (text == "..." || text.hasPrefix("...")) {
                position += 1
                skipIgnorable()
                if position == lines.count { return value }
            }
            if lines[position].indent == 0 && text.hasPrefix("---") { throw failure("Files with several YAML documents are not supported") }
            throw failure("Unexpected indentation or text")
        }
        return value
    }

    private mutating func skipIgnorable() {
        while position < lines.count, Self.isIgnorable(lines[position]) { position += 1 }
    }

    /// The node starting at the current line, whose indentation is at least `minIndent`.
    private mutating func parseNode(minIndent: Int, depth: Int) throws(ImportError) -> ImportValue {
        guard depth < ImportValue.maximumDepth else { throw failure("The document is nested too deeply") }
        skipIgnorable()
        guard position < lines.count, lines[position].indent >= minIndent else { return .null }
        let line = lines[position]
        if line.text.hasPrefix("\t") { throw failure("Tabs can't be used for indentation in YAML") }
        if line.text == "-" || line.text.hasPrefix("- ") { return try parseSequence(indent: line.indent, depth: depth) }
        if try mappingKey(in: line.text) != nil { return try parseMapping(indent: line.indent, depth: depth) }
        position += 1
        return try scalarOrFlow(line.text, parentIndent: line.indent - 1, depth: depth)
    }

    private mutating func parseSequence(indent: Int, depth: Int) throws(ImportError) -> ImportValue {
        var items: [ImportValue] = []
        while true {
            skipIgnorable()
            guard position < lines.count, lines[position].indent == indent,
                  lines[position].text == "-" || lines[position].text.hasPrefix("- ") else { break }
            let rest = lines[position].text.dropFirst(1)
            let content = rest.drop { $0 == " " }
            if content.isEmpty || content.hasPrefix("#") {
                position += 1
                skipIgnorable()
                if position < lines.count, lines[position].indent > indent {
                    items.append(try parseNode(minIndent: indent + 1, depth: depth + 1))
                } else {
                    items.append(.null)
                }
            } else {
                // "- key: value" opens a mapping at the column of "key"; re-read the line from there.
                lines[position].indent = indent + 1 + (rest.count - content.count)
                lines[position].text = String(content)
                items.append(try parseNode(minIndent: lines[position].indent, depth: depth + 1))
            }
        }
        return .array(items)
    }

    private mutating func parseMapping(indent: Int, depth: Int) throws(ImportError) -> ImportValue {
        var members: [(String, ImportValue)] = []
        while true {
            skipIgnorable()
            guard position < lines.count, lines[position].indent == indent else { break }
            let line = lines[position]
            guard let (key, rest) = try mappingKey(in: line.text) else {
                if line.text == "-" || line.text.hasPrefix("- ") { break }
                throw failure("Expected “key: value”")
            }
            if members.contains(where: { $0.0 == key }) { throw failure("The key “\(key)” appears twice") }
            position += 1
            let value: ImportValue
            if rest.isEmpty || rest.hasPrefix("#") {
                skipIgnorable()
                if position < lines.count, lines[position].indent > indent {
                    value = try parseNode(minIndent: indent + 1, depth: depth + 1)
                } else if position < lines.count, lines[position].indent == indent,
                          lines[position].text == "-" || lines[position].text.hasPrefix("- ") {
                    // A sequence may sit at its key's indentation.
                    value = try parseSequence(indent: indent, depth: depth + 1)
                } else {
                    value = .null
                }
            } else {
                value = try scalarOrFlow(rest, parentIndent: indent, depth: depth + 1)
            }
            members.append((key, value))
        }
        return .object(members)
    }

    /// The key and the text after `: ` if `text` is a mapping entry.
    private func mappingKey(in text: String) throws(ImportError) -> (String, String)? {
        if text.hasPrefix("? ") || text == "?" { throw failure("Complex YAML keys are not supported") }
        if text.hasPrefix("\"") || text.hasPrefix("'") {
            guard let (key, end) = try quoted(text, from: text.startIndex) else { return nil }
            let after = text[end...].drop { $0 == " " }
            guard after.first == ":", after.dropFirst().isEmpty || after.dropFirst().first == " " else { return nil }
            return (key, after.dropFirst().trimmingCharacters(in: .whitespaces))
        }
        if text.hasPrefix("[") || text.hasPrefix("{") || text.hasPrefix("#") { return nil }
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if character == ":" && (next == text.endIndex || text[next] == " ") {
                let key = text[..<index].trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty else { return nil }
                return (key, String(text[next...]).trimmingCharacters(in: .whitespaces))
            }
            if character == "#" && index > text.startIndex && text[text.index(before: index)] == " " { return nil }
            index = next
        }
        return nil
    }

    /// A value written after `key:` or `- `, which may continue on more-indented lines.
    private mutating func scalarOrFlow(_ text: String, parentIndent: Int, depth: Int) throws(ImportError) -> ImportValue {
        guard let first = text.first else { return .null }
        if first == "&" || first == "*" { throw failure("YAML anchors and aliases are not supported", line: lines[position - 1].number) }
        if first == "!" { throw failure("YAML tags are not supported", line: lines[position - 1].number) }
        if first == "|" || first == ">" { return .string(try blockScalar(header: text, parentIndent: parentIndent)) }
        if first == "\"" || first == "'" {
            var joined = text
            // A quoted scalar may span lines; gather continuation lines until it closes.
            while true {
                if let (value, end) = try quoted(joined, from: joined.startIndex) {
                    let after = joined[end...].trimmingCharacters(in: .whitespaces)
                    guard after.isEmpty || after.hasPrefix("#") else { throw failure("Unexpected text after a quoted value", line: lines[position - 1].number) }
                    return .string(value)
                }
                guard position < lines.count else { throw failure("Unterminated quoted value") }
                let next = lines[position]
                position += 1
                joined += "\n" + next.text
            }
        }
        if first == "[" || first == "{" {
            var joined = text
            while !Self.flowIsBalanced(joined) {
                guard position < lines.count, lines[position].indent > parentIndent || Self.isIgnorable(lines[position]) else {
                    throw failure("Unterminated flow collection")
                }
                joined += " " + lines[position].text
                position += 1
            }
            let line = lines[position - 1].number
            var reader = FlowReader(text: Array(joined), failure: { .malformed("\($0) (YAML line \(line)).") })
            let value = try reader.parseValue(depth: depth)
            reader.skipSpaces()
            guard reader.isAtEndOrComment else { throw failure("Unexpected text after a flow collection") }
            return value
        }
        // Plain scalar, folded with continuation lines that are more indented.
        var parts = [Self.stripComment(text)]
        var blankRun = 0
        while position < lines.count {
            let next = lines[position]
            if next.text.isEmpty { blankRun += 1; position += 1; continue }
            guard next.indent > parentIndent, !next.text.hasPrefix("#"), (try? mappingKey(in: next.text)) ?? nil == nil,
                  !(next.text == "-" || next.text.hasPrefix("- ")) || next.indent > parentIndent + 1 else { break }
            parts.append(blankRun > 0 ? String(repeating: "\n", count: blankRun) : " ")
            parts.append(Self.stripComment(next.text))
            blankRun = 0
            position += 1
        }
        let joined = parts.joined()
        return parts.count == 1 ? Self.resolvePlain(joined) : .string(joined)
    }

    private static func stripComment(_ text: String) -> String {
        if let range = text.range(of: " #") { return text[..<range.lowerBound].trimmingCharacters(in: .whitespaces) }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// YAML 1.2 core schema resolution for plain scalars.
    static func resolvePlain(_ text: String) -> ImportValue {
        switch text {
        case "", "~", "null", "Null", "NULL": return .null
        case "true", "True", "TRUE": return .bool(true)
        case "false", "False", "FALSE": return .bool(false)
        default: break
        }
        if text.range(of: #"^[-+]?[0-9]+$"#, options: .regularExpression) != nil
            || text.range(of: #"^[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?$"#, options: .regularExpression) != nil {
            return .number(text.hasPrefix("+") ? String(text.dropFirst()) : text)
        }
        return .string(text)
    }

    /// A quoted scalar starting at `start`, and the index after its closing quote; `nil` if it doesn't close.
    private func quoted(_ text: String, from start: String.Index) throws(ImportError) -> (String, String.Index)? {
        let quote = text[start]
        var out = ""
        var index = text.index(after: start)
        var pendingBreaks = 0
        func flushBreaks() {
            // Line folding inside quotes: one break is a space, more breaks keep all but one.
            if pendingBreaks == 1 { out += " " } else if pendingBreaks > 1 { out += String(repeating: "\n", count: pendingBreaks - 1) }
            pendingBreaks = 0
        }
        while index < text.endIndex {
            let character = text[index]
            if character == "\n" {
                while out.last == " " || out.last == "\t" { out.removeLast() }
                pendingBreaks += 1
                index = text.index(after: index)
                while index < text.endIndex, text[index] == " " || text[index] == "\t" { index = text.index(after: index) }
                continue
            }
            if pendingBreaks > 0 { flushBreaks() }
            if quote == "'" {
                if character == "'" {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "'" { out += "'"; index = text.index(after: next); continue }
                    return (out, next)
                }
                out.append(character)
                index = text.index(after: index)
                continue
            }
            if character == "\"" { return (out, text.index(after: index)) }
            if character == "\\" {
                index = text.index(after: index)
                guard index < text.endIndex else { return nil }
                let escape = text[index]
                index = text.index(after: index)
                switch escape {
                case "0": out += "\0"
                case "a": out += "\u{07}"
                case "b": out += "\u{08}"
                case "t", "\t": out += "\t"
                case "n": out += "\n"
                case "v": out += "\u{0B}"
                case "f": out += "\u{0C}"
                case "r": out += "\r"
                case "e": out += "\u{1B}"
                case " ": out += " "
                case "\"": out += "\""
                case "/": out += "/"
                case "\\": out += "\\"
                case "N": out += "\u{85}"
                case "_": out += "\u{A0}"
                case "L": out += "\u{2028}"
                case "P": out += "\u{2029}"
                case "\n":
                    // An escaped line break joins the lines without a space.
                    while index < text.endIndex, text[index] == " " || text[index] == "\t" { index = text.index(after: index) }
                case "x", "u", "U":
                    let length = escape == "x" ? 2 : escape == "u" ? 4 : 8
                    guard let end = text.index(index, offsetBy: length, limitedBy: text.endIndex),
                          let value = UInt32(text[index..<end], radix: 16), let scalar = Unicode.Scalar(value)
                    else { throw failure("Invalid escape in a quoted value") }
                    out.unicodeScalars.append(scalar)
                    index = end
                default:
                    throw failure("Invalid escape in a quoted value")
                }
                continue
            }
            out.append(character)
            index = text.index(after: index)
        }
        return nil
    }

    /// A `|` or `>` block scalar whose content is more indented than `parentIndent`.
    private mutating func blockScalar(header: String, parentIndent: Int) throws(ImportError) -> String {
        let literal = header.first == "|"
        var chomping: Character = " "
        var explicitIndent: Int?
        for character in Self.stripComment(String(header.dropFirst())) {
            if character == "-" || character == "+" { chomping = character }
            else if let digit = character.wholeNumberValue, digit > 0 { explicitIndent = digit }
            else { throw failure("Invalid block scalar header", line: lines[position - 1].number) }
        }
        var contentIndent = explicitIndent.map { max(parentIndent, 0) + $0 }
        var rows: [String] = []
        while position < lines.count {
            let line = lines[position]
            let blank = line.text.allSatisfy { $0 == " " }
            if blank {
                rows.append("")
                position += 1
                continue
            }
            if contentIndent == nil {
                guard line.indent > parentIndent else { break }
                contentIndent = line.indent
            }
            guard line.indent >= contentIndent! else { break }
            rows.append(String(repeating: " ", count: line.indent - contentIndent!) + line.text)
            position += 1
        }
        // Trailing blank lines belong to chomping, not content; give back what isn't part of the scalar.
        var trailing = 0
        while rows.last == "" { rows.removeLast(); trailing += 1 }
        var text: String
        if literal {
            text = rows.joined(separator: "\n")
        } else {
            text = ""
            var previousWasText = false
            for row in rows {
                if row.isEmpty { text += "\n"; previousWasText = false; continue }
                if row.hasPrefix(" ") {
                    if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
                    text += row + "\n"
                    previousWasText = false
                    continue
                }
                if previousWasText { text += " " }
                text += row
                previousWasText = true
            }
            while text.hasSuffix("\n") { text.removeLast() }
        }
        guard !rows.isEmpty else { return chomping == "+" ? String(repeating: "\n", count: trailing) : "" }
        switch chomping {
        case "-": return text
        case "+": return text + "\n" + String(repeating: "\n", count: trailing)
        default: return text + "\n"
        }
    }

    private static func flowIsBalanced(_ text: String) -> Bool {
        var depth = 0
        var quote: Character?
        var previous: Character = " "
        for character in text {
            if let open = quote {
                if character == open && !(open == "\"" && previous == "\\") { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "[" || character == "{" {
                depth += 1
            } else if character == "]" || character == "}" {
                depth -= 1
            } else if character == "#" && previous == " " {
                break
            }
            previous = character
        }
        return depth <= 0 && quote == nil
    }

    /// Flow collections: `[a, "b"]`, `{k: v}`.
    private struct FlowReader {
        let text: [Character]
        let failure: (String) -> ImportError
        var index = 0

        var isAtEndOrComment: Bool { index >= text.count || text[index] == "#" }

        mutating func skipSpaces() {
            while index < text.count, text[index] == " " || text[index] == "\t" || text[index] == "\n" { index += 1 }
        }

        mutating func parseValue(depth: Int) throws(ImportError) -> ImportValue {
            guard depth < ImportValue.maximumDepth else { throw failure("The document is nested too deeply") }
            skipSpaces()
            guard index < text.count else { throw failure("Unterminated flow collection") }
            switch text[index] {
            case "[":
                index += 1
                var items: [ImportValue] = []
                while true {
                    skipSpaces()
                    guard index < text.count else { throw failure("Unterminated flow sequence") }
                    if text[index] == "]" { index += 1; return .array(items) }
                    items.append(try parseValue(depth: depth + 1))
                    skipSpaces()
                    guard index < text.count else { throw failure("Unterminated flow sequence") }
                    if text[index] == "," { index += 1; continue }
                    if text[index] == "]" { index += 1; return .array(items) }
                    throw failure("Expected “,” or “]”")
                }
            case "{":
                index += 1
                var members: [(String, ImportValue)] = []
                while true {
                    skipSpaces()
                    guard index < text.count else { throw failure("Unterminated flow mapping") }
                    if text[index] == "}" { index += 1; return .object(members) }
                    let key = try parseScalar(isKey: true).text ?? ""
                    skipSpaces()
                    var value = ImportValue.null
                    if index < text.count, text[index] == ":" {
                        index += 1
                        skipSpaces()
                        if index < text.count, text[index] != ",", text[index] != "}" { value = try parseValue(depth: depth + 1) }
                    }
                    members.append((key, value))
                    skipSpaces()
                    guard index < text.count else { throw failure("Unterminated flow mapping") }
                    if text[index] == "," { index += 1; continue }
                    if text[index] == "}" { index += 1; return .object(members) }
                    throw failure("Expected “,” or “}”")
                }
            default:
                return try parseScalar(isKey: false)
            }
        }

        mutating func parseScalar(isKey: Bool) throws(ImportError) -> ImportValue {
            if text[index] == "\"" || text[index] == "'" {
                let quote = text[index]
                var raw = String(quote)
                index += 1
                while index < text.count {
                    raw.append(text[index])
                    if text[index] == quote {
                        if quote == "'", index + 1 < text.count, text[index + 1] == "'" { index += 1; raw.append("'") }
                        else if quote == "\"", raw.dropLast().reversed().prefix(while: { $0 == "\\" }).count % 2 == 1 {}
                        else { index += 1; break }
                    }
                    index += 1
                }
                let reader = YAMLReader(raw)
                guard let (value, _) = try reader.quoted(raw, from: raw.startIndex) else { throw failure("Unterminated quoted value") }
                return .string(value)
            }
            var raw = ""
            while index < text.count {
                let character = text[index]
                if character == "," || character == "]" || character == "}" { break }
                if isKey, character == ":", index + 1 == text.count || " ,]}".contains(text[index + 1]) { break }
                if character == "#" && raw.last == " " { break }
                raw.append(character)
                index += 1
            }
            return YAMLReader.resolvePlain(raw.trimmingCharacters(in: .whitespaces))
        }
    }
}
