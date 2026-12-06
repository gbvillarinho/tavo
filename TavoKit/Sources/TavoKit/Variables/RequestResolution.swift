import Foundation

/// A request with its variables substituted, from one frozen context.
public struct RequestResolution: Sendable {
    /// What is sent. Holds secret values, in memory only.
    public var request: HTTPRequest
    /// The same request with secret-derived values masked, for display and records.
    public var display: HTTPRequest
    /// Any problem blocks sending.
    public var problems: [VariableProblem]
    public var warnings: [String]
    /// Names referenced by the request, in order (dynamic values as `$name`).
    public var references: [String]
    /// The secret values substituted. Never shown; used only by `redact`.
    var secretValues: Set<String> = []

    public var canSend: Bool { problems.isEmpty }

    /// `text` with every secret value substituted in this request masked, in the forms it can take
    /// once sent (as is, percent-encoded, JSON-escaped). For what Tavo shows about the request it sent:
    /// the URL, headers reported by URLSession, redirects and error messages. Responses are not redacted:
    /// a server can return a secret in any form, so they are never claimed to be free of them.
    public func redact(_ text: String) -> String {
        var text = text
        for value in secretValues.sorted(by: { $0.count > $1.count }) {
            let forms = [
                value, VariableContext.encodePathValue(value), HTTPRequest.encodeQueryComponent(value, isName: false),
                VariableContext.escapeJSONString(value), value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value,
            ]
            for form in Set(forms) where !form.isEmpty {
                text = text.replacingOccurrences(of: form, with: VariableContext.mask)
            }
        }
        return text
    }
}

extension VariableContext {
    /// Substitutes every enabled field. Values are inserted according to where they land:
    /// - URL, before the path (`{{base_url}}/users`): as is, so a variable can supply scheme and host;
    /// - URL path: characters that would change the URL's structure (`?`, `#`, spaces, a lone `%`,
    ///   non-ASCII) are percent-encoded, existing `%XX` escapes are kept;
    /// - query rows: raw, then encoded once when the request is prepared, like typed values;
    /// - headers: raw (line breaks are rejected when the request is prepared);
    /// - JSON bodies: escaped inside JSON strings, as is outside them; other bodies as is.
    /// Disabled rows are not resolved, so their references never block sending.
    public func resolve(_ request: HTTPRequest, secrets: (SecretRef) -> SecretLookup) -> RequestResolution {
        withoutActuallyEscaping(secrets) { secrets in resolve(request, resolver: Resolver(context: self, secrets: secrets)) }
    }

    /// Like `resolve(_:secrets:)`, with `display` showing each secret variable as `{{name}}` instead of
    /// the mask: a placeholder that says what to fill in, for snippets shared outside Tavo.
    public func resolveWithSecretPlaceholders(_ request: HTTPRequest, secrets: (SecretRef) -> SecretLookup) -> RequestResolution {
        withoutActuallyEscaping(secrets) { secrets in
            resolve(request, resolver: Resolver(context: self, secrets: secrets, secretDisplay: { "{{\($0)}}" }))
        }
    }

    private func resolve(_ request: HTTPRequest, resolver: Resolver) -> RequestResolution {
        var resolver = resolver
        var real = request, display = request
        var warnings: [String] = []

        (real.url, display.url) = Self.resolveURL(request.url, with: &resolver)
        (real.query, display.query) = Self.resolveRows(request.query, with: &resolver)
        (real.headers, display.headers) = Self.resolveRows(request.headers, with: &resolver)

        if case .text(let text, let contentType) = request.body {
            let header = real.headers.first { $0.enabled && $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
            let isJSON = (header ?? contentType).lowercased().contains("json")
            let pieces = resolver.pieces(text)
            let realText: String, displayText: String
            if isJSON {
                (realText, displayText) = Self.joinJSON(pieces)
                if pieces.contains(where: { !$0.isLiteral }),
                   (try? JSONSerialization.jsonObject(with: Data(realText.utf8), options: .fragmentsAllowed)) == nil {
                    warnings.append("The body is not valid JSON after variable substitution.")
                }
            } else {
                realText = pieces.map(\.real).joined()
                displayText = pieces.map(\.display).joined()
            }
            real.body = .text(realText, contentType: contentType)
            display.body = .text(displayText, contentType: contentType)
        }

        return RequestResolution(request: real, display: display, problems: problems + resolver.problems, warnings: warnings,
                                 references: resolver.references, secretValues: resolver.secretValues)
    }

    private static func resolveURL(_ url: String, with resolver: inout Resolver) -> (String, String) {
        guard Template.containsSyntax(url) else { return (url, url) }
        var real = "", display = ""
        for piece in resolver.pieces(url) {
            if !piece.isLiteral, isInPath(real) {
                real += encodePathValue(piece.real)
            } else {
                real += piece.real
            }
            display += piece.display
        }
        return (real, display)
    }

    /// Whether text appended to `prefix` lands in the URL path: a scheme separator has been seen and
    /// a `/` follows it. Before that, a value supplies scheme, host or port and is inserted as is.
    private static func isInPath(_ prefix: String) -> Bool {
        guard let separator = prefix.range(of: "://") else { return false }
        return prefix[separator.upperBound...].contains("/")
    }

    private static func resolveRows(_ rows: [KeyValue], with resolver: inout Resolver) -> ([KeyValue], [KeyValue]) {
        var real = rows, display = rows
        for index in rows.indices where rows[index].enabled {
            let name = resolver.expand(rows[index].name)
            let value = resolver.expand(rows[index].value)
            real[index].name = name.real
            real[index].value = value.real
            display[index].name = name.display
            display[index].value = value.display
        }
        return (real, display)
    }

    /// Joins body pieces, JSON-escaping values that land inside a string literal of the template.
    private static func joinJSON(_ pieces: [Piece]) -> (String, String) {
        var real = "", display = ""
        var inString = false, escaped = false
        for piece in pieces {
            if piece.isLiteral {
                for character in piece.real.unicodeScalars {
                    if escaped { escaped = false } else if character == "\\" && inString { escaped = true } else if character == "\"" { inString.toggle() }
                }
                real += piece.real
                display += piece.display
            } else if inString {
                real += escapeJSONString(piece.real)
                display += escapeJSONString(piece.display)
            } else {
                real += piece.real
                display += piece.display
            }
        }
        return (real, display)
    }

    static func escapeJSONString(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case _ where scalar.value < 0x20: result += String(format: "\\u%04X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// Percent-encodes what may not appear in a path segment, except `/`, leaving valid `%XX` escapes.
    static func encodePathValue(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var result = ""
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "%"), index + 2 < bytes.count, bytes[index + 1].isASCIIHexDigit, bytes[index + 2].isASCIIHexDigit {
                result += String(decoding: bytes[index...index + 2], as: UTF8.self)
                index += 3
                continue
            }
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                result.unicodeScalars.append(Unicode.Scalar(byte))
            case _ where "-._~!$&'()*+,;=:@/".utf8.contains(byte):
                result.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                result += String(format: "%%%02X", byte)
            }
            index += 1
        }
        return result
    }
}

private extension UInt8 {
    var isASCIIHexDigit: Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(self)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(self)
    }
}
