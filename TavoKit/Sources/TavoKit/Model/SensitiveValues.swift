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

    /// Labels of rows (enabled or not) whose name looks sensitive and whose value is not empty,
    /// for example `Authorization (header)`.
    public var sensitiveFieldNames: [String] {
        let rows = headers.map { ($0, "header") } + query.map { ($0, "query parameter") }
        var seen = Set<String>()
        return rows.compactMap { row, kind in
            guard !row.value.isEmpty, Self.isSensitiveName(row.name) else { return nil }
            let label = "\(row.name) (\(kind))"
            return seen.insert(label).inserted ? label : nil
        }
    }

    /// The same request with the values of sensitive rows emptied; names and order are kept.
    public func removingSensitiveValues() -> HTTPRequest {
        var copy = self
        for i in copy.headers.indices where Self.isSensitiveName(copy.headers[i].name) { copy.headers[i].value = "" }
        for i in copy.query.indices where Self.isSensitiveName(copy.query[i].name) { copy.query[i].value = "" }
        return copy
    }
}
