# HTTP execution (HTTP-01–08)

Request editor: method (custom valid token allowed), URL, structured query/path params, ordered headers with enabled flags and repeated values, body, auth, scripts and settings. Bidirectional URL/query editing preserves duplicates, percent encoding and empty values. Support JSON, XML, text, HTML, form-urlencoded, multipart (ordered parts, filenames/content types), file/binary and no body. Validate structural errors before transport without forbidding intentional API test payloads. Explicit content type overrides automatic defaults with visible warning on conflict; report transport-managed Host, Content-Length, compression and other restrictions. No silent mutation of unsupported headers. No shell expansion.

Execution pipeline: capture snapshot → validate/resolve variables → authorized pre-request script → finalize body/auth/signature → transport → stream response/metrics → authorized post-response scripts/assertions → history policy. Auth applied after script changes; AWS signs final effective request. State: idle, preparing, running, receiving, completed, failed, canceled. One independent execution ID per Send, no automatic re-send on restore. Send/Cancel visible, concurrency bounded by documented settings. Capture elapsed monotonic duration and wall-clock timestamp. HTTP 4xx/5xx are responses, not transport failures. Keep previous response labeled if current execution fails.

Defaults proposed: 30 s connect, 60 s overall HTTP, follow up to 10 redirects with safe credential stripping, system trust and proxy, no automatic retries for HTTP mutations, cookies scoped to collection (scratch separate). Distinguish connect/overall/idle timeouts where transport supports them. Streaming protocols have explicit deadline/idle rules instead of short total timeout. Redirect behavior for 301/302/303/307/308 follows documented policy and shows method changes; block cross-origin secret forwarding unless explicitly approved. Reject URL embedded credentials or prompt to migrate. HTTP/1.1 and HTTP/2 required; HTTP/3 feature-detected. No blanket raw-wire guarantee: distinguish planned, library-observed and unavailable headers/timing. Proxy auth and client certs scoped to destination.

Transport decided: URLSession only ([ADR 0003](adr/0003-http-transport.md), owner decision). Its measured limits bind this spec:
- A body on GET/HEAD is a validation error.
- Enabled duplicate headers: a duplicate singleton field (Host, Content-Type, Content-Length, Authorization, Proxy-Authorization, User-Agent, Referer, Origin, Range, If-(Un)Modified-Since, Date, From, Max-Forwards) is a validation error. Duplicate `Cookie` values are joined with `; `, other duplicates with `, `, with a visible warning that repeated field lines can't be sent. The editor model keeps every ordered row.
- URLSession adds Host, Accept, Accept-Language, Accept-Encoding and Connection; the inspector shows the headers URLSession reports it sent.
- Response headers arrive merged and unordered.
- A 401 with Basic, Digest, NTLM or Negotiate is shown without a body, because URLSession would otherwise resend the request.
- Credentials are restored on same-origin redirects and stripped, with a record, on cross-origin redirects.
- Query rows are always sent as `name=value`, so `?flag` is sent as `?flag=`; revisit with M3 HTTP completeness.

Implemented in Milestone 1:
- Body types: none and text (JSON, XML, text, HTML, custom content type). Auth: inherit and none.
- Timeouts of 30 s idle and 60 s total, at most 10 redirects, no cache, cookies or credential storage.
- Other body types, auth types, the cookie jar, proxy/TLS settings and redirect policy UI are M3. Do not silently fallback to unsafe behavior. Test against local server capturing requests, redirects, slow/chunked bodies, invalid TLS, gzip and cancellation; test upload backpressure and no unrequested retry.
