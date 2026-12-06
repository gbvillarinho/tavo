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

/// A cURL command for one request, with what it can't reproduce of Tavo's behavior.
public struct CurlCommand: Sendable, Equatable {
    public var text: String
    /// Differences a reader should know, for example about timeouts.
    public var notes: [String]

    /// Options every command starts with. `-q` must come first: it stops curl reading the user's
    /// `.curlrc`, which could add options to a shared command. `--globoff` keeps `{}` and `[]` (as in
    /// `{{name}}`) literal. Only http and https are allowed, also after redirects, which are followed as
    /// Tavo follows them (at most 10).
    static let preamble = "curl -q --globoff --proto '=http,https' --proto-redir '=http,https' --location --max-redirs 10"

    static let timeoutNote = "Tavo's timeout limits the time without data; curl has no exact equivalent, so the command sets none."
}

extension HTTPRequest {
    /// The request as a cURL command for POSIX `sh`, bash and zsh, validated as Tavo validates a request
    /// before sending: a token method, valid header names, no line breaks or NUL in values, one value for
    /// single-value headers, no body with GET or HEAD. Repeated headers are joined into one line as
    /// URLSession sends them. `{{name}}` references are kept visible for the reader to substitute; with
    /// references in the URL or query the URL is written as typed with the query rows encoded around them.
    /// Every argument is one single-quoted shell word, so nothing is expanded. The command is never run.
    public func curlCommand() throws(RequestValidationError) -> CurlCommand {
        guard !method.isEmpty, method.unicodeScalars.allSatisfy(Self.isTokenCharacter) else {
            throw RequestValidationError("“\(method)” is not a valid HTTP method name.")
        }
        let url = try curlURL()
        var headers: [KeyValue] = []
        for (name, values) in try enabledHeaderGroups() {
            if values.count > 1, Self.singletonFields.contains(name.lowercased()) {
                throw RequestValidationError("“\(name)” is set \(values.count) times, but HTTP allows only one value. Disable all but one.")
            }
            headers.append(KeyValue(name: name, value: values.joined(separator: name.lowercased() == "cookie" ? "; " : ", ")))
        }
        var body: String?
        if case .text(let text, let contentType) = self.body, !text.isEmpty {
            let upper = method.uppercased()
            guard upper != "GET", upper != "HEAD" else {
                throw RequestValidationError("Tavo can't send a body with \(upper). Remove the body or use another method.")
            }
            guard !text.unicodeScalars.contains("\0") else {
                throw RequestValidationError("The body contains a NUL character, which a command-line argument can't hold.")
            }
            body = text
            if !contentType.isEmpty, !headers.contains(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                headers.append(KeyValue(name: "Content-Type", value: contentType))
            }
        }
        var notes = [CurlCommand.timeoutNote]
        if method.uppercased() != "HEAD" && !Self.curlInfersMethod(method, hasBody: body != nil) {
            notes.append("curl keeps the method set with -X on every redirect; Tavo switches to GET after a 303.")
        }
        return CurlCommand(text: Self.formatCurl(method: method, url: url, headers: headers, body: body), notes: notes)
    }

    /// The URL as sent; with references in the URL or query, as typed with the query rows encoded around them.
    private func curlURL() throws(RequestValidationError) -> String {
        let rows = query.filter { $0.enabled && !($0.name.isEmpty && $0.value.isEmpty) }
        let hasReferences = Template.containsSyntax(url) || rows.contains { Template.containsSyntax($0.name) || Template.containsSyntax($0.value) }
        let result: String
        if hasReferences {
            let base = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { throw RequestValidationError("Enter a URL.") }
            let items = rows.map { Self.encodeKeepingReferences($0.name, isName: true) + "=" + Self.encodeKeepingReferences($0.value, isName: false) }
            let fragment = base.firstIndex(of: "#") ?? base.endIndex
            let head = String(base[..<fragment])
            result = items.isEmpty ? head : head + (head.contains("?") ? "&" : "?") + items.joined(separator: "&")
        } else {
            result = try effectiveURL().absoluteString
        }
        guard !result.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw RequestValidationError("The URL contains a line break or another control character.")
        }
        return result
    }

    /// Literal text percent-encoded as Tavo sends it; references left as written.
    private static func encodeKeepingReferences(_ text: String, isName: Bool) -> String {
        Template.parts(of: text).map { part in
            switch part {
            case .text(let literal): encodeQueryComponent(literal, isName: isName)
            case .variable(let name): "{{\(name)}}"
            case .dynamic(let name): "{{$\(name)}}"
            }
        }.joined()
    }

    /// curl sends GET without a body and POST with `--data-raw` by itself. An explicit `-X` would also force
    /// the method on every redirect, where Tavo, like browsers, switches to GET after a 303.
    private static func curlInfersMethod(_ method: String, hasBody: Bool) -> Bool {
        (method == "GET" && !hasBody) || (method == "POST" && hasBody)
    }

    private static func formatCurl(method: String, url: String, headers: [KeyValue], body: String?) -> String {
        let upper = method.uppercased()
        // HEAD needs --head: with -X HEAD, curl waits for a body that never comes.
        var request = upper == "HEAD" ? "--head " : curlInfersMethod(method, hasBody: body != nil) ? "" : "-X \(shellQuoteIfNeeded(method)) "
        request += "--url " + shellQuote(url)
        var lines = [CurlCommand.preamble, request]
        lines += headers.map { "-H " + shellQuote($0.value.isEmpty ? "\($0.name);" : "\($0.name): \($0.value)") }
        // --data-raw, not --data: a body starting with @ would make curl read a file.
        if let body { lines.append("--data-raw " + shellQuote(body)) }
        return lines.joined(separator: " \\\n  ")
    }

    /// A shell command (POSIX `sh`, bash, zsh) that sends this request as Tavo would. For cURL this is
    /// `curlCommand()`; a draft Tavo couldn't send yet is still written, row by row, so it can be fixed
    /// elsewhere. Every argument is single-quoted, so nothing in the request is expanded by the shell.
    /// Variables should already be resolved; references left in the request (`{{name}}`) are written as
    /// they are. The tools' own headers (User-Agent, Accept) are left to them.
    public func snippet(_ format: SnippetFormat) -> String {
        let body: String? = if case .text(let text, _) = body, !text.isEmpty { text } else { nil }
        switch format {
        case .curl:
            if let command = try? curlCommand() { return command.text }
            return Self.formatCurl(method: method, url: snippetURL, headers: snippetHeaders, body: body)
        case .httpie:
            var lines = ["http " + Self.shellQuoteIfNeeded(method) + " " + Self.shellQuote(snippetURL)]
            // "Name:value"; an empty value is "Name;" (a bare "Name:" removes the header).
            lines += snippetHeaders.map { Self.shellQuote($0.value.isEmpty ? "\($0.name);" : "\($0.name):\(Self.escapeHTTPieValue($0.value))") }
            // --raw sends the body exactly as written. Last, like curl's --data-raw, so the request line
            // and headers read first; HTTPie's argument parser takes options after the request items.
            if let body { lines.append("--raw " + Self.shellQuote(body)) }
            return lines.joined(separator: " \\\n  ")
        }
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
