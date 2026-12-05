import Foundation

/// A request that cannot be sent as configured, with a message that names the field to fix.
public struct RequestValidationError: Error, Equatable, LocalizedError {
    public var message: String
    public var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

/// The `URLRequest` handed to URLSession, plus notes on how it differs from what the user configured.
struct PreparedRequest {
    var urlRequest: URLRequest
    var warnings: [String]
}

extension HTTPRequest {
    /// Fields that RFC 9110 defines as a single value; repeating them is an error rather than something to merge.
    static let singletonFields: Set<String> = [
        "host", "content-type", "content-length", "authorization", "proxy-authorization", "user-agent",
        "referer", "origin", "range", "if-modified-since", "if-unmodified-since", "date", "from", "max-forwards",
    ]

    func prepare(userAgent: String, timeout: TimeInterval) throws(RequestValidationError) -> PreparedRequest {
        guard !method.isEmpty, method.unicodeScalars.allSatisfy(Self.isTokenCharacter) else {
            throw RequestValidationError("“\(method)” is not a valid HTTP method name.")
        }
        var urlRequest = URLRequest(url: try effectiveURL(), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        urlRequest.httpMethod = method
        var warnings: [String] = []

        for (name, values) in try enabledHeaderGroups() {
            var value = values[0]
            if values.count > 1 {
                let lowercased = name.lowercased()
                if Self.singletonFields.contains(lowercased) {
                    throw RequestValidationError("“\(name)” is set \(values.count) times, but HTTP allows only one value. Disable all but one.")
                }
                // RFC 6265 §5.4: cookies travel in one Cookie field joined by "; ". Other repeated fields are
                // list-valued (RFC 9110 §5.3), so one comma-joined line is equivalent.
                value = values.joined(separator: lowercased == "cookie" ? "; " : ", ")
                warnings.append("“\(name)” is sent as one line (“\(value)”): URLSession cannot send repeated header lines.")
            }
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if urlRequest.value(forHTTPHeaderField: "User-Agent") == nil {
            urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        if case .text(let text, let contentType) = body, !text.isEmpty {
            let upper = method.uppercased()
            guard upper != "GET", upper != "HEAD" else {
                throw RequestValidationError("URLSession can't send a body with \(upper). Remove the body or use another method.")
            }
            urlRequest.httpBody = Data(text.utf8)
            if !contentType.isEmpty {
                if let header = urlRequest.value(forHTTPHeaderField: "Content-Type") {
                    if header.caseInsensitiveCompare(contentType) != .orderedSame {
                        warnings.append("The Content-Type header (“\(header)”) is sent instead of the body type (“\(contentType)”).")
                    }
                } else {
                    urlRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
                }
            }
        }
        return PreparedRequest(urlRequest: urlRequest, warnings: warnings)
    }

    /// The URL that will be requested: `url` plus the enabled query rows, without a fragment.
    public func effectiveURL() throws(RequestValidationError) -> URL {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RequestValidationError("Enter a URL.") }
        guard trimmed.contains("://"),
              var components = URLComponents(string: trimmed, encodingInvalidCharacters: true)
        else { throw RequestValidationError("“\(trimmed)” is not a valid URL. Include the scheme, for example http://localhost:8080.") }
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw RequestValidationError("Only http and https URLs can be sent as HTTP requests.")
        }
        guard let host = components.host, !host.isEmpty else { throw RequestValidationError("The URL has no host.") }
        guard components.user == nil, components.password == nil else {
            throw RequestValidationError("Remove the user name and password from the URL and send them in an Authorization header.")
        }
        components.fragment = nil

        let items = query.filter { $0.enabled && !($0.name.isEmpty && $0.value.isEmpty) }
            .map { Self.encodeQueryComponent($0.name, isName: true) + "=" + Self.encodeQueryComponent($0.value, isName: false) }
        if !items.isEmpty {
            let existing = components.percentEncodedQuery.flatMap { $0.isEmpty ? nil : [$0] } ?? []
            components.percentEncodedQuery = (existing + items).joined(separator: "&")
        }
        guard let result = components.url else { throw RequestValidationError("“\(trimmed)” is not a valid URL.") }
        return result
    }

    /// Enabled headers grouped case-insensitively, in first-appearance order, with their values in row order.
    private func enabledHeaderGroups() throws(RequestValidationError) -> [(String, [String])] {
        var groups: [(String, [String])] = []
        var positions: [String: Int] = [:]
        for header in headers where header.enabled {
            if header.name.isEmpty {
                if header.value.isEmpty { continue }
                throw RequestValidationError("A header has a value but no name.")
            }
            guard header.name.unicodeScalars.allSatisfy(Self.isTokenCharacter) else {
                throw RequestValidationError("Header name “\(header.name)” contains characters HTTP does not allow.")
            }
            guard !header.value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else {
                throw RequestValidationError("The value of “\(header.name)” contains a line break, which HTTP does not allow.")
            }
            let key = header.name.lowercased()
            if let position = positions[key] {
                groups[position].1.append(header.value)
            } else {
                positions[key] = groups.count
                groups.append((header.name, [header.value]))
            }
        }
        return groups
    }

    /// Percent-encodes what a query component may not contain, leaving valid `%XX` escapes as typed
    /// so values are never double-encoded. `&` and `#` are always encoded, `=` only in names.
    static func encodeQueryComponent(_ text: String, isName: Bool) -> String {
        let bytes = Array(text.utf8)
        var result = ""
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "%"), index + 2 < bytes.count, bytes[index + 1].isHexDigit, bytes[index + 2].isHexDigit {
                result += String(decoding: bytes[index...index + 2], as: UTF8.self)
                index += 3
                continue
            }
            if isAllowedInQuery(byte) && !(isName && byte == UInt8(ascii: "=")) {
                result.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                result += String(format: "%%%02X", byte)
            }
            index += 1
        }
        return result
    }

    // RFC 3986 query characters (pchar / "/" / "?") minus the "&" separator.
    private static func isAllowedInQuery(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        default:
            "-._~!$'()*+,;=:@/?".utf8.contains(byte)
        }
    }

    // RFC 9110 tchar.
    static func isTokenCharacter(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "!#$%&'*+-.^_`|~".unicodeScalars.contains(scalar))
    }
}

private extension UInt8 {
    var isHexDigit: Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(self)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(self)
    }
}
