import Foundation

/// The interpolation syntax: `{{name}}` references a variable, `{{$name}}` a dynamic value, and
/// `\{{` is a literal `{{`. Anything else between braces (spaces, an empty or invalid name) is
/// ordinary text, so JSON or templating syntax in a body is not mistaken for a reference.
public enum Template {
    public enum Part: Hashable, Sendable {
        case text(String)
        case variable(String)
        /// A dynamic value, named without the `$`.
        case dynamic(String)
    }

    /// A reference as it appears in the source text, for highlighting and completion.
    public struct Token: Hashable, Sendable {
        /// The whole `{{…}}` range in the source.
        public var range: Range<String.Index>
        /// The variable name, or `$name` for a dynamic value.
        public var name: String
        public var isDynamic: Bool { name.hasPrefix("$") }
    }

    /// `[A-Za-z_][A-Za-z0-9_.-]*`. Dots are part of the name, not object paths.
    public static func isValidName(_ name: String) -> Bool {
        var scalars = name.unicodeScalars.makeIterator()
        guard let first = scalars.next(), isNameStart(first.value) else { return false }
        while let scalar = scalars.next() {
            guard isNameCharacter(scalar.value) else { return false }
        }
        return true
    }

    public static func parts(of text: String) -> [Part] {
        scan(text).map(\.part)
    }

    public static func tokens(in text: String) -> [Token] {
        scan(text).compactMap { part, range in
            switch part {
            case .text: nil
            case .variable(let name): range.map { Token(range: $0, name: name) }
            case .dynamic(let name): range.map { Token(range: $0, name: "$" + name) }
            }
        }
    }

    /// Whether the text contains anything the resolver would change.
    public static func containsSyntax(_ text: String) -> Bool {
        text.contains("{{")
    }

    private static func scan(_ text: String) -> [(part: Part, range: Range<String.Index>?)] {
        guard containsSyntax(text) else { return text.isEmpty ? [] : [(.text(text), nil)] }
        let bytes = text.utf8
        var result: [(Part, Range<String.Index>?)] = []
        var literal: [UInt8] = []
        var i = bytes.startIndex

        func byte(at offset: Int, from index: String.Index) -> UInt8? {
            guard let position = bytes.index(index, offsetBy: offset, limitedBy: bytes.endIndex), position < bytes.endIndex else { return nil }
            return bytes[position]
        }
        func flush() {
            if !literal.isEmpty { result.append((.text(String(decoding: literal, as: UTF8.self)), nil)) }
            literal.removeAll()
        }

        let brace = UInt8(ascii: "{"), close = UInt8(ascii: "}"), backslash = UInt8(ascii: "\\"), dollar = UInt8(ascii: "$")
        while i < bytes.endIndex {
            let current = bytes[i]
            if current == backslash, byte(at: 1, from: i) == brace, byte(at: 2, from: i) == brace {
                literal.append(contentsOf: [brace, brace])
                i = bytes.index(i, offsetBy: 3)
                continue
            }
            if current == brace, byte(at: 1, from: i) == brace {
                // Read a name (optionally `$`-prefixed) and require `}}` right after it.
                var j = bytes.index(i, offsetBy: 2)
                let isDynamic = j < bytes.endIndex && bytes[j] == dollar
                if isDynamic { j = bytes.index(after: j) }
                let nameStart = j
                if j < bytes.endIndex, isNameStart(UInt32(bytes[j])) {
                    j = bytes.index(after: j)
                    while j < bytes.endIndex, isNameCharacter(UInt32(bytes[j])) { j = bytes.index(after: j) }
                    if byte(at: 0, from: j) == close, byte(at: 1, from: j) == close {
                        let name = String(decoding: bytes[nameStart..<j], as: UTF8.self)
                        let end = bytes.index(j, offsetBy: 2)
                        flush()
                        result.append((isDynamic ? .dynamic(name) : .variable(name), i..<end))
                        i = end
                        continue
                    }
                }
                // Not a reference: keep one brace and look again from the next one (handles `{{{name}}}`).
                literal.append(brace)
                i = bytes.index(after: i)
                continue
            }
            literal.append(current)
            i = bytes.index(after: i)
        }
        flush()
        return result
    }

    private static func isNameStart(_ value: UInt32) -> Bool {
        (65...90).contains(value) || (97...122).contains(value) || value == 95
    }

    private static func isNameCharacter(_ value: UInt32) -> Bool {
        isNameStart(value) || (48...57).contains(value) || value == 46 || value == 45
    }
}
