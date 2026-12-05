import Foundation
import Synchronization

/// Sends HTTP requests with URLSession. Each call uses its own ephemeral session, so caches, cookies
/// and credentials never carry over between executions. Used unchanged by the app and the CLI.
public struct HTTPExecutor: Sendable {
    /// Longest wait for the next bytes, including connection setup.
    public var idleTimeout: TimeInterval = 30
    /// Longest time for the whole exchange.
    public var totalTimeout: TimeInterval = 60
    /// Response bytes kept in memory; reading stops there and the response is marked truncated.
    public var maxBodyBytes = 32 << 20
    public var maxRedirects = 10
    public var userAgent = "Tavo/\(tavoVersion)"

    public init() {}

    /// Executes a snapshot of `request`. Never throws: every outcome, including cancellation of the
    /// calling task, is reported in the returned execution.
    public func execute(_ request: HTTPRequest) async -> HTTPExecution {
        let id = UUID()
        let startedAt = Date()
        let clock = ContinuousClock()
        let start = clock.now

        let prepared: PreparedRequest
        do {
            prepared = try request.prepare(userAgent: userAgent, timeout: idleTimeout)
        } catch {
            return HTTPExecution(
                id: id, request: request, startedAt: startedAt, duration: clock.now - start,
                outcome: .failure(HTTPFailure(category: .invalidConfiguration, message: error.message)),
                warnings: [], url: nil, configuredHeaders: [], redirects: [], metrics: nil
            )
        }

        let transfer = Transfer(maxBodyBytes: maxBodyBytes, maxRedirects: maxRedirects)
        let session = URLSession(configuration: sessionConfiguration(), delegate: transfer, delegateQueue: nil)
        let task = session.dataTask(with: prepared.urlRequest)
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                transfer.state.withLock { $0.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        session.finishTasksAndInvalidate()

        let state = transfer.state.withLock { $0 }
        var warnings = prepared.warnings
        if state.stoppedRedirecting {
            warnings.append("Stopped after \(maxRedirects) redirects; the last redirect response is shown.")
        }

        let outcome: HTTPExecution.Outcome
        if let response = state.response, state.error == nil || state.truncated {
            outcome = .response(HTTPResponse(response, body: state.body, bodyAvailable: true, truncation: state.truncated
                ? Truncation(limit: maxBodyBytes, expectedLength: response.expectedContentLength >= 0 ? response.expectedContentLength : nil)
                : nil))
        } else if let challenged = state.challengedResponse {
            let scheme = challenged.value(forHTTPHeaderField: "WWW-Authenticate")?.split(separator: " ").first ?? "HTTP"
            warnings.append("The server asked for \(scheme) authentication. URLSession withholds the body of such a 401, and Tavo does not let it resend the request.")
            outcome = .response(HTTPResponse(challenged, body: Data(), bodyAvailable: false, truncation: nil))
        } else if let error = state.error as? URLError {
            outcome = .failure(HTTPFailure(error, url: prepared.urlRequest.url, timeouts: (idleTimeout, totalTimeout)))
        } else {
            let message = state.error?.localizedDescription ?? "The server did not return an HTTP response."
            outcome = .failure(HTTPFailure(category: state.error == nil ? .protocol : .other, message: message))
        }

        return HTTPExecution(
            id: id, request: request, startedAt: startedAt, duration: clock.now - start, outcome: outcome,
            warnings: warnings, url: prepared.urlRequest.url,
            configuredHeaders: (prepared.urlRequest.allHTTPHeaderFields ?? [:])
                .map { HeaderField(name: $0.key, value: $0.value) }
                .sorted { $0.name.lowercased() < $1.name.lowercased() },
            redirects: state.redirects, metrics: state.metrics
        )
    }

    private func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        // An API client must show what the server says now, never a cached or credential-replayed answer.
        configuration.urlCache = nil
        // Not ...AndRemoteCacheData: that policy adds `Cache-Control: no-cache` to every request.
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        // Cookies are only what the user types until per-collection cookie jars exist.
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.timeoutIntervalForRequest = idleTimeout
        configuration.timeoutIntervalForResource = totalTimeout
        configuration.waitsForConnectivity = false
        return configuration
    }
}

/// URLSession delegate for one execution. Callbacks arrive on the session's serial queue; the state
/// is also read by the cancellation handler and the caller, hence the mutex.
private final class Transfer: NSObject, URLSessionDataDelegate, Sendable {
    struct State {
        var continuation: CheckedContinuation<Void, Never>?
        var response: HTTPURLResponse?
        var challengedResponse: HTTPURLResponse?
        var body = Data()
        var truncated = false
        var redirects: [Redirect] = []
        var stoppedRedirecting = false
        var metrics: TransferMetrics?
        var error: (any Error)?
    }

    let state = Mutex(State())
    let maxBodyBytes: Int
    let maxRedirects: Int

    init(maxBodyBytes: Int, maxRedirects: Int) {
        self.maxBodyBytes = maxBodyBytes
        self.maxRedirects = maxRedirects
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        state.withLock { $0.response = response as? HTTPURLResponse }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let reachedLimit = state.withLock { state -> Bool in
            guard !state.truncated else { return false }
            let room = maxBodyBytes - state.body.count
            if data.count <= room {
                state.body.append(data)
                return false
            }
            state.body.append(data.prefix(room))
            state.truncated = true
            return true
        }
        if reachedLimit { dataTask.cancel() }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        var next = request
        var removed: [String] = []
        let sameOrigin = Self.origin(of: request.url) == Self.origin(of: task.originalRequest?.url)
        for (name, value) in task.originalRequest?.allHTTPHeaderFields ?? [:] where HTTPRequest.isSensitiveName(name) {
            if sameOrigin {
                // URLSession drops Authorization on every redirect; a hop back to the original origin keeps it.
                if next.value(forHTTPHeaderField: name) == nil { next.setValue(value, forHTTPHeaderField: name) }
            } else {
                // Credentials never follow a redirect to another origin (URLSession forwards most headers).
                next.setValue(nil, forHTTPHeaderField: name)
                removed.append(name)
            }
        }
        let follow = state.withLock { state -> Bool in
            guard state.redirects.count < maxRedirects else {
                state.stoppedRedirecting = true
                return false
            }
            state.redirects.append(Redirect(
                statusCode: response.statusCode, from: response.url, to: request.url,
                method: request.httpMethod, removedHeaders: removed.sorted()
            ))
            return true
        }
        completionHandler(follow ? next : nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            // System trust evaluation: TLS verification is never relaxed here.
            completionHandler(.performDefaultHandling, nil)
        case NSURLAuthenticationMethodClientCertificate:
            // No client identity is offered until mTLS settings exist; never pick one from the keychain.
            completionHandler(.rejectProtectionSpace, nil)
        default:
            // A 401 asking for Basic, Digest, NTLM or Negotiate. Every disposition except cancel makes URLSession
            // send the request again (even a POST), and default handling may use ambient credentials such as
            // Kerberos tickets. Stop here and report the 401 itself; URLSession does not hand over its body.
            state.withLock { $0.challengedResponse = challenge.failureResponse as? HTTPURLResponse }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let converted = TransferMetrics(metrics)
        state.withLock { $0.metrics = converted }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let continuation = state.withLock { state in
            state.error = error
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
    }

    private static func origin(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }
}
