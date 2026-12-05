import Foundation

/// A name/value pair read from a `.env` file or a JSON object, before the user chooses what to import.
public struct ImportedVariable: Hashable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }

    /// Credential-like by name; the import preview proposes Keychain storage for these.
    public var looksSecret: Bool { HTTPRequest.isSensitiveName(name) }
}

public struct VariableImportError: Error, Equatable, LocalizedError {
    public var message: String
    public var errorDescription: String? { message }
}

public enum VariableImport {
    /// Parses a flat JSON object (string, number and boolean values) or `.env` text
    /// (`NAME=value`, optional `export`, `#` comments, single or double quotes). A name repeated in the
    /// input keeps its last value, as shells do.
    public static func parse(_ text: String) throws(VariableImportError) -> [ImportedVariable] {
        var text = text
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let variables = trimmed.hasPrefix("{") ? try parseJSON(trimmed) : try parseEnv(text)
        var seen: [String: Int] = [:]
        var result: [ImportedVariable] = []
        for variable in variables {
            if let index = seen[variable.name] {
                result[index].value = variable.value
            } else {
                seen[variable.name] = result.count
                result.append(variable)
            }
        }
        return result
    }

    private static func parseJSON(_ text: String) throws(VariableImportError) -> [ImportedVariable] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw VariableImportError(message: "The text is not a valid JSON object.") }
        var result: [ImportedVariable] = []
        for key in object.keys.sorted() {
            switch object[key] {
            case let string as String: result.append(ImportedVariable(name: key, value: string))
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): result.append(ImportedVariable(name: key, value: number.boolValue ? "true" : "false"))
            case let number as NSNumber: result.append(ImportedVariable(name: key, value: number.stringValue))
            case is NSNull: result.append(ImportedVariable(name: key, value: ""))
            default: throw VariableImportError(message: "“\(key)” has a nested object or array; only flat name/value objects can be imported.")
            }
        }
        return result
    }

    private static func parseEnv(_ text: String) throws(VariableImportError) -> [ImportedVariable] {
        var result: [ImportedVariable] = []
        for (number, rawLine) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let equals = line.firstIndex(of: "=") else {
                throw VariableImportError(message: "Line \(number + 1) has no “=”: \(line)")
            }
            let name = line[..<equals].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { throw VariableImportError(message: "Line \(number + 1) has no name.") }
            let rest = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            result.append(ImportedVariable(name: name, value: try value(rest, line: number + 1)))
        }
        return result
    }

    private static func value(_ text: String, line: Int) throws(VariableImportError) -> String {
        guard let quote = text.first, quote == "\"" || quote == "'" else {
            // Unquoted: an inline comment starts at " #".
            if let comment = text.range(of: " #") { return text[..<comment.lowerBound].trimmingCharacters(in: .whitespaces) }
            return text
        }
        var result = ""
        var escaped = false
        for character in text.dropFirst() {
            if escaped {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "r": result.append("\r")
                default: result.append(character)
                }
                escaped = false
            } else if character == "\\" && quote == "\"" {
                escaped = true
            } else if character == quote {
                return result
            } else {
                result.append(character)
            }
        }
        throw VariableImportError(message: "Line \(line) has an unclosed quote.")
    }
}
