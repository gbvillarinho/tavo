import Foundation

/// A JSON-compatible tree with ordered keys, written byte-for-byte deterministically as JSON (Postman,
/// Insomnia) or as YAML that uses only double-quoted scalars (Bruno). No YAML library is needed: every
/// string is a YAML 1.2 double-quoted scalar, so nothing in a value can change the document's structure.
indirect enum ExportValue: Equatable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case null
    case array([ExportValue])
    case object([(String, ExportValue)])

    static func == (a: ExportValue, b: ExportValue) -> Bool {
        switch (a, b) {
        case (.string(let x), .string(let y)): x == y
        case (.int(let x), .int(let y)): x == y
        case (.bool(let x), .bool(let y)): x == y
        case (.null, .null): true
        case (.array(let x), .array(let y)): x == y
        case (.object(let x), .object(let y)): x.map(\.0) == y.map(\.0) && x.map(\.1) == y.map(\.1)
        default: false
        }
    }

    // MARK: JSON

    /// Pretty-printed with two-space indentation and a trailing newline.
    var json: Data {
        var out = ""
        writeJSON(into: &out, indent: 0)
        out += "\n"
        return Data(out.utf8)
    }

    private func writeJSON(into out: inout String, indent: Int) {
        let pad = String(repeating: "  ", count: indent + 1), closing = String(repeating: "  ", count: indent)
        switch self {
        case .string(let text): out += Self.jsonString(text)
        case .int(let value): out += String(value)
        case .bool(let value): out += value ? "true" : "false"
        case .null: out += "null"
        case .array(let items):
            guard !items.isEmpty else { out += "[]"; return }
            out += "[\n"
            for (index, item) in items.enumerated() {
                out += pad
                item.writeJSON(into: &out, indent: indent + 1)
                out += index == items.count - 1 ? "\n" : ",\n"
            }
            out += closing + "]"
        case .object(let members):
            guard !members.isEmpty else { out += "{}"; return }
            out += "{\n"
            for (index, (key, value)) in members.enumerated() {
                out += pad + Self.jsonString(key) + ": "
                value.writeJSON(into: &out, indent: indent + 1)
                out += index == members.count - 1 ? "\n" : ",\n"
            }
            out += closing + "}"
        }
    }

    /// RFC 8259 string: quotes, backslashes and control characters escaped, U+2028/2029 too so the text is
    /// also safe where JSON is embedded in JavaScript.
    static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where scalar.value < 0x20 || scalar.value == 0x2028 || scalar.value == 0x2029:
                out += String(format: "\\u%04X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    // MARK: YAML

    /// A block-style YAML document with a trailing newline.
    var yaml: Data {
        var lines: [String] = []
        writeYAML(into: &lines, indent: 0)
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private var isScalarOrEmpty: Bool {
        switch self {
        case .array(let items): items.isEmpty
        case .object(let members): members.isEmpty
        default: true
        }
    }

    private var yamlScalar: String {
        switch self {
        case .string(let text): Self.yamlString(text)
        case .int(let value): String(value)
        case .bool(let value): value ? "true" : "false"
        case .null: "null"
        case .array: "[]"
        case .object: "{}"
        }
    }

    private func writeYAML(into lines: inout [String], indent: Int) {
        let pad = String(repeating: "  ", count: indent)
        switch self {
        case .object(let members) where !members.isEmpty:
            for (key, value) in members {
                if value.isScalarOrEmpty {
                    lines.append("\(pad)\(Self.yamlKey(key)): \(value.yamlScalar)")
                } else {
                    lines.append("\(pad)\(Self.yamlKey(key)):")
                    value.writeYAML(into: &lines, indent: indent + 1)
                }
            }
        case .array(let items) where !items.isEmpty:
            for item in items {
                if item.isScalarOrEmpty {
                    lines.append("\(pad)- \(item.yamlScalar)")
                } else {
                    // The item's first line goes after the dash; the rest keep the item's own indentation.
                    var nested: [String] = []
                    item.writeYAML(into: &nested, indent: indent + 1)
                    let inner = String(repeating: "  ", count: indent + 1)
                    nested[0] = pad + "- " + nested[0].dropFirst(inner.count)
                    lines += nested
                }
            }
        default:
            lines.append(pad + yamlScalar)
        }
    }

    private static func yamlKey(_ key: String) -> String {
        let plain = !key.isEmpty && key.unicodeScalars.enumerated().allSatisfy { index, scalar in
            scalar.isASCII && (scalar.properties.isAlphabetic || scalar == "_" || (index > 0 && ("0"..."9").contains(scalar)))
        }
        return plain ? key : yamlString(key)
    }

    /// A YAML 1.2 double-quoted scalar. Everything outside YAML's printable set, and every line break, is
    /// escaped, so a value is always one physical line and never folded.
    static func yamlString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                let v = scalar.value
                let printable = (0x20...0x7E).contains(v) || (0xA0...0xD7FF).contains(v) || (0xE000...0xFFFD).contains(v) || v >= 0x10000
                if printable && v != 0x2028 && v != 0x2029 && v != 0xFEFF {
                    out.unicodeScalars.append(scalar)
                } else if v <= 0xFF {
                    out += String(format: "\\x%02X", v)
                } else {
                    out += String(format: "\\u%04X", v)
                }
            }
        }
        return out + "\""
    }
}
