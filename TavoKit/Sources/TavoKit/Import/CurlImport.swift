import Foundation

/// One `curl` command, read as a POSIX shell would split it (single, double and `$'…'` quotes, backslash
/// escapes and line continuations) but never run: command and variable substitution, pipes, redirection
/// and several commands are refused, and curl options that read files (`-d @file`, `-K`) are reported, not
/// followed. `{{name}}` stays a Tavo reference, which is how Tavo's own cURL export writes them.
public enum CurlImport {
    /// Whether text looks like a curl command, for the URL field and import detection.
    public static func looksLikeCommand(_ text: String) -> Bool {
        let trimmed = text.drop(while: \.isWhitespace)
        guard let first = trimmed.split(whereSeparator: \.isWhitespace).first else { return false }
        return ["curl", "curl.exe"].contains(first.lowercased()) || first.hasPrefix("/") && first.hasSuffix("/curl")
    }

    /// The request a pasted command describes, for the editor: nothing is saved or sent, and the save
    /// prompt still guards credentials. Findings say what was not kept.
    public static func editorRequest(from text: String) throws(ImportError) -> (request: HTTPRequest, findings: [ImportFinding]) {
        let plan = try Importer.plan(.text(text, name: "cURL"), options: ImportOptions(credentials: .plainText))
        guard plan.format == .curl, let request = plan.content.requests.first else { throw .unsupported("The text is not a curl command.") }
        return (request.http, plan.findings.filter { $0.code != "credential-plain-text" })
    }

    // MARK: Parsing

    static func parse(_ text: String, report: inout ExportReport) throws(ImportError) -> ImportRequest {
        let words = try split(text)
        guard let first = words.first, looksLikeCommand(first) else { throw .unsupported("The text is not a curl command.") }
        var request = ImportRequest(name: "", http: HTTPRequest())
        request.auth = .none
        let entity = ExportEntity(kind: .request, id: request.id, name: "cURL request")
        func note(_ code: String, _ severity: ExportFinding.Severity, _ field: String, _ message: String, remedy: String? = nil) {
            report.add(code, severity, entity, field: field, message, remedy: remedy)
        }

        var method: String?
        var urls: [String] = []
        var data: [String] = []
        var json: [String] = []
        var hasForm = false, isHead = false, asQuery = false, hasUpload = false
        var headers: [KeyValue] = []
        var user: String?
        var bearer: String?

        // Options whose argument is consumed; the value matters only for the ones handled below.
        let shortWithArgument: Set<Character> = ["X", "H", "d", "F", "u", "A", "e", "b", "c", "o", "m", "x", "T", "w", "K", "E", "r", "U", "D", "C", "y", "Y", "z", "P", "Q", "t"]
        let longWithArgument: Set<String> = [
            "request", "header", "data", "data-raw", "data-binary", "data-ascii", "data-urlencode", "json", "form", "form-string", "user",
            "user-agent", "referer", "cookie", "cookie-jar", "output", "max-time", "connect-timeout", "proxy", "upload-file", "write-out",
            "config", "cert", "key", "cacert", "capath", "url", "oauth2-bearer", "max-redirs", "proto", "proto-redir", "retry", "retry-delay",
            "retry-max-time", "resolve", "connect-to", "interface", "limit-rate", "range", "proxy-user", "dump-header", "continue-at",
            "speed-limit", "speed-time", "time-cond", "ftp-port", "quote", "telnet-option", "cert-type", "key-type", "pass", "ciphers",
            "noproxy", "unix-socket", "abstract-unix-socket", "aws-sigv4", "variable", "url-query", "expect100-timeout", "happy-eyeballs-timeout-ms",
            "keepalive-time", "local-port", "dns-servers", "doh-url", "pinnedpubkey", "request-target", "service-name", "sasl-authzid",
            "socks5", "socks5-hostname", "socks4", "socks4a", "preproxy", "tls-max", "trace", "trace-ascii", "stderr", "create-file-mode", "etag-save", "etag-compare",
        ]
        // Written by Tavo's own export or irrelevant to what is sent.
        let quiet: Set<String> = ["q", "disable", "globoff", "g", "proto", "proto-redir", "location", "L", "max-redirs", "s", "silent", "S", "show-error",
                                  "i", "include", "v", "verbose", "f", "fail", "fail-with-body", "o", "output", "O", "remote-name", "w", "write-out", "#", "progress-bar",
                                  "N", "no-buffer", "compressed", "n", "netrc", "netrc-optional", "http1.1", "http2", "http2-prior-knowledge", "http1.0", "http3",
                                  "m", "max-time", "connect-timeout", "retry", "retry-delay", "retry-max-time", "D", "dump-header", "trace", "trace-ascii", "stderr"]

        func handle(_ option: String, _ argument: String?) throws(ImportError) {
            let value = argument ?? ""
            switch option {
            case "X", "request": method = value
            case "H", "header":
                if value.hasPrefix("@") { note("curl-file", .lossy, "header", "Headers read from a file (\(option == "H" ? "-H" : "--header") @file) are not imported; Tavo doesn't read files named in a command."); return }
                if let colon = value.firstIndex(of: ":") {
                    let name = value[..<colon].trimmingCharacters(in: .whitespaces)
                    let headerValue = value[value.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if headerValue.isEmpty {
                        note("curl-header-removal", .lossy, "header “\(name)”", "curl uses an empty “\(name):” to remove a header it would add; Tavo has no such setting, so it was skipped.")
                    } else {
                        headers.append(KeyValue(name: name, value: headerValue))
                    }
                } else if value.hasSuffix(";") {
                    headers.append(KeyValue(name: String(value.dropLast()).trimmingCharacters(in: .whitespaces), value: ""))
                } else {
                    note("curl-header", .lossy, "header", "“\(value)” is not a header (“Name: value”), so it was skipped.")
                }
            case "d", "data", "data-ascii", "data-binary":
                if value.hasPrefix("@") {
                    note("curl-file", .lossy, "body", "The body is read from a file (\(value)); Tavo doesn't read files named in a command, so the request is imported without it.",
                         remedy: "Paste the file's content into the body.")
                    data.append("")
                } else {
                    data.append(value)
                }
            case "data-raw": data.append(value)
            case "data-urlencode":
                if let at = value.firstIndex(of: "@"), !value[..<at].contains("=") {
                    note("curl-file", .lossy, "body", "Form data read from a file is not imported.")
                    return
                }
                if let equals = value.firstIndex(of: "=") {
                    let name = value[..<equals]
                    data.append((name.isEmpty ? "" : name + "=") + percentEncode(String(value[value.index(after: equals)...])))
                } else {
                    data.append(percentEncode(value))
                }
            case "json":
                if value.hasPrefix("@") { note("curl-file", .lossy, "body", "The JSON body is read from a file; it is not imported."); json.append(""); return }
                json.append(value)
            case "F", "form", "form-string":
                hasForm = true
            case "u", "user":
                user = value
            case "oauth2-bearer":
                bearer = value
            case "A", "user-agent": headers.append(KeyValue(name: "User-Agent", value: value))
            case "e", "referer":
                headers.append(KeyValue(name: "Referer", value: value.hasSuffix(";auto") ? String(value.dropLast(5)) : value))
            case "b", "cookie":
                if value.contains("=") { headers.append(KeyValue(name: "Cookie", value: value)) }
                else { note("curl-file", .lossy, "cookie", "Cookies read from a file are not imported.") }
            case "G", "get": asQuery = true
            case "I", "head": isHead = true
            case "url": urls.append(value)
            case "T", "upload-file":
                hasUpload = true
                note("curl-file", .lossy, "body", "Uploading a file is not supported; the request is imported without a body.")
            case "k", "insecure":
                note("curl-insecure", .security, "TLS", "The command turns off certificate verification. Tavo keeps verification on, so the request may fail where curl would not.")
            case "K", "config":
                note("curl-file", .lossy, "config", "Options read from a config file are not imported; Tavo doesn't read files named in a command.")
            case "x", "proxy", "cert", "E", "key", "cacert", "capath", "resolve", "connect-to", "unix-socket", "digest", "ntlm", "negotiate", "aws-sigv4", "proxy-user":
                note("curl-option", .lossy, "--\(option)", "This option is not supported, so it was ignored and the request may behave differently.")
            case "next", ":":
                throw .unsupported("The command describes several requests (--next). Import them one at a time.")
            default:
                if !quiet.contains(option) { note("curl-option", .info, "--\(option)", "This option doesn't change the request Tavo sends, or isn't supported, so it was ignored.") }
            }
        }

        var index = 1
        var endOfOptions = false
        while index < words.count {
            let word = words[index]
            index += 1
            if endOfOptions || !word.hasPrefix("-") || word == "-" {
                urls.append(word)
                continue
            }
            if word == "--" { endOfOptions = true; continue }
            if word.hasPrefix("--") {
                var name = String(word.dropFirst(2))
                var argument: String?
                if let equals = name.firstIndex(of: "=") {
                    argument = String(name[name.index(after: equals)...])
                    name = String(name[..<equals])
                }
                if argument == nil, longWithArgument.contains(name) {
                    guard index < words.count else { throw .malformed("The option --\(name) needs a value.") }
                    argument = words[index]
                    index += 1
                }
                if name.hasPrefix("no-") && !longWithArgument.contains(name) { continue }
                try handle(name, argument)
                continue
            }
            // A cluster of short options; one that takes a value ends the cluster.
            var characters = Substring(word.dropFirst())
            while let option = characters.first {
                characters = characters.dropFirst()
                if shortWithArgument.contains(option) {
                    var argument = String(characters)
                    if argument.isEmpty {
                        guard index < words.count else { throw .malformed("The option -\(option) needs a value.") }
                        argument = words[index]
                        index += 1
                    }
                    try handle(String(option), argument)
                    break
                }
                try handle(String(option), nil)
            }
        }

        guard var url = urls.first else { throw .malformed("The curl command has no URL.") }
        if urls.count > 1 { note("curl-urls", .lossy, "URL", "The command has \(urls.count) URLs; only the first was imported.") }
        if !url.contains("://") && !url.hasPrefix("{{") { url = "http://" + url }

        var body = data.joined(separator: "&") + json.joined()
        if !json.isEmpty, !headers.contains(where: { $0.name.caseInsensitiveCompare("Accept") == .orderedSame }) {
            headers.append(KeyValue(name: "Accept", value: "application/json"))
        }
        // Tavo keeps a body's type with the body; a single Content-Type header becomes it.
        var contentType = json.isEmpty ? "application/x-www-form-urlencoded" : "application/json"
        let typeHeaders = headers.indices.filter { headers[$0].name.caseInsensitiveCompare("Content-Type") == .orderedSame }
        if (!data.isEmpty || !json.isEmpty) && !asQuery, typeHeaders.count == 1 {
            contentType = headers.remove(at: typeHeaders[0]).value
        }
        var (base, query) = ImportText.splitQuery(url)
        if asQuery, !body.isEmpty {
            query += ImportText.splitQuery("?" + body).query
            body = ""
        }
        let hasBody = !data.isEmpty || !json.isEmpty
        if hasForm {
            report.unsupportedBody("Multipart form (-F)", entity)
        }
        request.http.method = method ?? (isHead ? "HEAD" : asQuery ? "GET" : hasUpload ? "PUT" : (hasBody || hasForm) ? "POST" : "GET")
        request.http.url = ImportText.doubleBrace(base, report: &report, entity: entity, field: "URL")
        request.http.query = query.map {
            KeyValue(name: ImportText.doubleBrace($0.name, report: &report, entity: entity, field: "query"),
                     value: ImportText.doubleBrace($0.value, report: &report, entity: entity, field: "query"))
        }
        request.http.headers = headers.map {
            KeyValue(name: $0.name, value: ImportText.doubleBrace($0.value, report: &report, entity: entity, field: "header “\($0.name)”"))
        }
        if hasBody && !asQuery {
            // curl sends -d data as a form unless a Content-Type header says otherwise.
            request.http.body = .text(ImportText.doubleBrace(body, report: &report, entity: entity, field: "body"),
                                      contentType: ImportText.doubleBrace(contentType, report: &report, entity: entity, field: "Content-Type"))
        }
        if let bearer {
            request.auth = .bearer(token: bearer, prefix: "Bearer")
        } else if let user {
            let parts = user.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 1 { note("curl-password", .lossy, "authentication", "curl would ask for the password; the credentials were imported with an empty password.") }
            request.auth = .basic(username: String(parts[0]), password: parts.count > 1 ? String(parts[1]) : "")
        }
        let path = URLComponents(string: base).map { ($0.host ?? "") + $0.path } ?? base
        request.name = "\(request.http.method) \(path)"
        return request
    }

    private static func percentEncode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? text
    }

    /// Shell words, without running anything.
    static func split(_ text: String) throws(ImportError) -> [String] {
        func refuse(_ what: String) -> ImportError {
            .unsupported("The command uses \(what), which Tavo doesn't run. Paste a plain curl command with literal values.")
        }
        let characters = Array(text)
        var words: [String] = []
        var current = ""
        var inWord = false
        var index = 0
        func finish() {
            if inWord { words.append(current) }
            current = ""
            inWord = false
        }
        while index < characters.count {
            let character = characters[index]
            index += 1
            switch character {
            case " ", "\t", "\r":
                finish()
            case "\n":
                finish()
                // A newline ends the command; only blank space or comments may follow.
                let rest = String(characters[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty && !rest.hasPrefix("#") { throw refuse("several lines or commands") }
                index = characters.count
            case "\\":
                guard index < characters.count else { throw .malformed("The command ends with a backslash.") }
                let next = characters[index]
                index += 1
                if next == "\n" { continue }
                if next == "\r", index < characters.count, characters[index] == "\n" { index += 1; continue }
                current.append(next)
                inWord = true
            case "'":
                inWord = true
                guard let end = characters[index...].firstIndex(of: "'") else { throw .malformed("A single quote is not closed.") }
                current += String(characters[index..<end])
                index = end + 1
            case "\"":
                inWord = true
                var closed = false
                while index < characters.count {
                    let inner = characters[index]
                    index += 1
                    if inner == "\"" { closed = true; break }
                    if inner == "$" || inner == "`" { throw refuse("variable or command substitution inside double quotes") }
                    if inner == "\\", index < characters.count, ["$", "`", "\"", "\\", "\n"].contains(characters[index]) {
                        if characters[index] != "\n" { current.append(characters[index]) }
                        index += 1
                        continue
                    }
                    current.append(inner)
                }
                guard closed else { throw .malformed("A double quote is not closed.") }
            case "$":
                guard index < characters.count, characters[index] == "'" else { throw refuse("variable or command substitution") }
                inWord = true
                index += 1
                current += try ansiC(characters, &index)
            case "`":
                throw refuse("command substitution")
            case "|", ";", "&", "<", ">", "(", ")":
                throw refuse("pipes, redirection or several commands")
            case "#" where !inWord:
                // A comment runs to the end of the line.
                while index < characters.count, characters[index] != "\n" { index += 1 }
            case "^" where index == characters.count || characters[index] == "\n" || characters[index] == "\r":
                throw .unsupported("This looks like a Windows command prompt command. Copy the request as cURL (bash) instead.")
            default:
                current.append(character)
                inWord = true
            }
        }
        finish()
        return words
    }

    /// The body of a `$'…'` word, from after the opening quote through the closing one.
    private static func ansiC(_ characters: [Character], _ index: inout Int) throws(ImportError) -> String {
        var out = ""
        while index < characters.count {
            let character = characters[index]
            index += 1
            if character == "'" { return out }
            guard character == "\\", index < characters.count else { out.append(character); continue }
            let escape = characters[index]
            index += 1
            switch escape {
            case "n": out += "\n"
            case "t": out += "\t"
            case "r": out += "\r"
            case "a": out += "\u{07}"
            case "b": out += "\u{08}"
            case "e", "E": out += "\u{1B}"
            case "f": out += "\u{0C}"
            case "v": out += "\u{0B}"
            case "\\", "'", "\"", "?": out.append(escape)
            case "x", "u", "U", "0", "1", "2", "3", "4", "5", "6", "7":
                let (radix, limit) = escape == "x" ? (16, 2) : escape == "u" ? (16, 4) : escape == "U" ? (16, 8) : (8, 3)
                var digits = escape.isNumber && escape != "0" ? String(escape) : ""
                if escape == "0" { digits = "" }
                while digits.count < limit, index < characters.count, characters[index].isHexDigit, radix == 16 || characters[index].isNumber && characters[index] < "8" {
                    digits.append(characters[index])
                    index += 1
                }
                if escape == "x" {
                    // shortcut: \xHH becomes the scalar U+00HH, exact for ASCII; UTF-8 byte sequences above 0x7F are not reassembled.
                    out.unicodeScalars.append(Unicode.Scalar(UInt8(digits, radix: 16) ?? 0))
                } else if let value = UInt32(digits.isEmpty ? "0" : digits, radix: radix), let scalar = Unicode.Scalar(value) {
                    out.unicodeScalars.append(scalar)
                }
            default:
                out.append("\\")
                out.append(escape)
            }
        }
        throw .malformed("A $'…' quote is not closed.")
    }
}
