import Foundation

extension HTTPRequest {
    /// Whether a header or query parameter name usually carries a credential.
    /// A name-based heuristic: it cannot recognize secrets in bodies or under arbitrary names.
    public static func isSensitiveName(_ name: String) -> Bool {
        let name = name.lowercased()
        if ["authorization", "proxy-authorization", "cookie", "set-cookie"].contains(name) { return true }
        return ["token", "secret", "password", "passwd", "apikey", "api-key", "api_key", "session", "auth"]
            .contains { name.contains($0) }
    }

    /// Whether a value in a credential-like row is a credential typed in literally. A value built from
    /// variables, such as `Bearer {{token}}`, is not: around its references there is at most a scheme word.
    public static func holdsLiteralCredential(_ value: String) -> Bool {
        let parts = Template.parts(of: value)
        guard parts.contains(where: { if case .text = $0 { false } else { true } }) else { return !value.isEmpty }
        let literal = parts.map { if case .text(let text) = $0 { text } else { " " } }.joined()
            .trimmingCharacters(in: .whitespaces)
        return !(literal.isEmpty || (literal.count <= 12 && literal.allSatisfy(\.isLetter)))
    }

    /// Labels of rows (enabled or not) whose name looks sensitive and whose value is a literal credential,
    /// for example `Authorization (header)`.
    public var sensitiveFieldNames: [String] {
        let rows = headers.map { ($0, "header") } + query.map { ($0, "query parameter") }
        var seen = Set<String>()
        return rows.compactMap { row, kind in
            guard Self.isSensitiveName(row.name), Self.holdsLiteralCredential(row.value) else { return nil }
            let label = "\(row.name) (\(kind))"
            return seen.insert(label).inserted ? label : nil
        }
    }

    /// The same request with literal credentials in sensitive rows emptied; names, order and values
    /// built from variables are kept.
    public func removingSensitiveValues() -> HTTPRequest {
        var copy = self
        func literal(_ row: KeyValue) -> Bool { Self.isSensitiveName(row.name) && Self.holdsLiteralCredential(row.value) }
        for i in copy.headers.indices where literal(copy.headers[i]) { copy.headers[i].value = "" }
        for i in copy.query.indices where literal(copy.query[i]) { copy.query[i].value = "" }
        return copy
    }
}
