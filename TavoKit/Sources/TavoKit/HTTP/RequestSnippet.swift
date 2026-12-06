import Foundation

/// A command-line tool a request can be written for.
public enum SnippetFormat: String, CaseIterable, Sendable {
    case curl, httpie

    public var title: String {
        switch self {
        case .curl: "cURL"
        case .httpie: "HTTPie"
        }
    }
}

extension HTTPRequest {
    /// A shell command (POSIX `sh`, bash, zsh) that sends this request as Tavo would: the same method,
    /// URL with its enabled query rows, enabled headers in row order, and body, with the body's content
    /// type as `Content-Type` unless a header sets it. Every argument is single-quoted, so nothing in the
    /// request is expanded by the shell. Variables should already be resolved; references left in the
    /// request (`{{name}}`) are written as they are. The tools' own headers (User-Agent, Accept) are left
    /// to them, as Tavo's own User-Agent is not part of the request.
    public func snippet(_ format: SnippetFormat) -> String {
        let headers = snippetHeaders
        let body: String? = if case .text(let text, _) = body, !text.isEmpty { text } else { nil }
        let url = snippetURL
        var lines: [String]

        switch format {
        case .curl:
            let upper = method.uppercased()
            // HEAD needs --head: with -X HEAD, curl waits for a body that never comes.
            var first = "curl"
            if upper == "HEAD" {
                first += " --head"
            } else if upper != "GET" || body != nil {
                first += " -X " + Self.shellQuoteIfNeeded(method)
            }
            lines = [first + " " + Self.shellQuote(url)]
            lines += headers.map { "-H " + Self.shellQuote($0.value.isEmpty ? "\($0.name);" : "\($0.name): \($0.value)") }
            // --data-raw, not --data: a body starting with @ would make curl read a file.
            if let body { lines.append("--data-raw " + Self.shellQuote(body)) }
        case .httpie:
            lines = ["http " + Self.shellQuoteIfNeeded(method) + " " + Self.shellQuote(url)]
            // "Name:value"; an empty value is "Name;" (a bare "Name:" removes the header).
            lines += headers.map { Self.shellQuote($0.value.isEmpty ? "\($0.name);" : "\($0.name):\(Self.escapeHTTPieValue($0.value))") }
            // --raw sends the body exactly as written. Last, like curl's --data-raw, so the request line
            // and headers read first; HTTPie's argument parser takes options after the request items.
            if let body { lines.append("--raw " + Self.shellQuote(body)) }
        }
        return lines.joined(separator: " \\\n  ")
    }

    /// The URL as sent, or, when it can't be sent yet (no scheme, unresolved host), as written with the query appended.
    private var snippetURL: String {
        if let url = try? effectiveURL() { return url.absoluteString }
        let items = query.filter { $0.enabled && !($0.name.isEmpty && $0.value.isEmpty) }
            .map { Self.encodeQueryComponent($0.name, isName: true) + "=" + Self.encodeQueryComponent($0.value, isName: false) }
        let base = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !items.isEmpty else { return base }
        return base + (base.contains("?") ? "&" : "?") + items.joined(separator: "&")
    }

    /// Enabled, named header rows in order, plus the body's content type when no header sets one.
    private var snippetHeaders: [KeyValue] {
        var rows = headers.filter { $0.enabled && !$0.name.isEmpty }
        if case .text(let text, let contentType) = body, !text.isEmpty, !contentType.isEmpty,
           !rows.contains(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
            rows.append(KeyValue(name: "Content-Type", value: contentType))
        }
        return rows
    }

    /// `'text'`, with each `'` written as `'\''`: nothing inside is interpreted by the shell.
    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Method names are HTTP tokens; most need no quotes, but `!`, `$`, `&`, `|` and others mean something to the shell.
    static func shellQuoteIfNeeded(_ text: String) -> String {
        text.unicodeScalars.allSatisfy { $0.properties.isAlphabetic && $0.isASCII || ("0"..."9").contains($0) || "-._".unicodeScalars.contains($0) }
            ? text : shellQuote(text)
    }

    /// A value starting with `=` would turn `Name:=value` into HTTPie's raw JSON field separator; a
    /// backslash escapes it, as HTTPie documents for separators in item values.
    static func escapeHTTPieValue(_ value: String) -> String {
        value.hasPrefix("=") ? "\\" + value : value
    }
}
