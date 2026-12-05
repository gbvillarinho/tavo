# 0003 — HTTP transport: URLSession

Status: accepted (owner decision 2026-12-04; measured against a loopback capture server). Requirements: HTTP-01–08, RESP-01–05, SEC-04.

## Decision

URLSession is the only HTTP engine. Adding another transport requires the owner's approval. Each execution uses its own ephemeral session, invalidated afterwards, configured as follows:

- no URL cache, and `.reloadIgnoringLocalCacheData`;
- no cookie storage; the per-collection cookie jar arrives in M3;
- no credential storage;
- `waitsForConnectivity = false`;
- timeouts: 30 s idle (`timeoutIntervalForRequest`) and 60 s total (`timeoutIntervalForResource`);
- `User-Agent: Tavo/<version>`, so the CFNetwork default doesn't reveal the OS version;
- at most 10 redirects, each one recorded;
- an in-memory body limit of 32 MiB. Past it, the transfer is cancelled and the response is kept and marked truncated. Disk spooling arrives with RESP-05.

The system libcurl (8.7.1, SecureTransport/LibreSSL, no HTTP/3) was ruled out.

## Measured behaviour and what Tavo does about it

The evidence is `HTTPExecutorTests`: 27 tests, which capture the bytes the server actually receives.

| Behaviour of URLSession | Tavo |
|---|---|
| A body on GET or HEAD fails with -1103 | Validation error before sending |
| One value per header name (`URLRequest` is a dictionary) | Enabled duplicates of singleton fields are an error. Duplicate `Cookie` values are joined with `; `, other duplicates with `, `, with a visible warning that repeated field lines can't be sent. The model keeps every ordered row |
| Adds `Host`, `Accept: */*`, `Accept-Language` (from the system locale, e.g. `pt-BR,pt;q=0.9`), `Accept-Encoding` (`gzip, deflate` over plain http) and `Connection: keep-alive`. An empty value is sent as an empty header, so they can't be removed | Inspector shows what was actually sent (`transactionMetrics.request`) |
| A custom `Host`, `Connection` or `Proxy-Authorization` is sent as set. `Content-Length` is replaced with the real length. `Transfer-Encoding` is dropped | Documented. Values the user sets are not rewritten by Tavo |
| Drops `Authorization` on every redirect, including to the same origin; forwards other headers to any origin | Same-origin hop: the original sensitive headers are restored. Cross-origin hop: sensitive headers are removed and recorded in the redirect entry |
| Returns response headers merged and unordered (`allHeaderFields`); name casing may be normalized (`WWW-Authenticate` arrives as `Www-Authenticate`) | UI states this |
| After a 401 with Basic, Digest, NTLM or Negotiate, it resends the request (POST included) under every challenge disposition except cancel | Cancels the challenge and reports the 401 without a body (URLSession doesn't provide one), with a warning. Bearer and other schemes reach Tavo as ordinary responses with a body |
| The body is delivered decoded (gzip/br) | Size labelled "decoded"; wire bytes come from metrics |
| A server certificate that isn't trusted fails with -1202 | Default trust evaluation; never bypassed |
| Requests for a client certificate | The protection space is rejected; mTLS arrives in M3 |
| `Expect: 100-continue` delayed the request by about 5 s in one probe | Not investigated; avoid until measured |
| HTTP/1.1 can't be forced and h2c isn't supported | Documented limitation |

## App Transport Security

`App/Info.plist` sets `NSAllowsArbitraryLoads` and `NSLocalNetworkUsageDescription`. It was measured from a probe bundle carrying that plist and from one without it (2026-12-05):

| Request | With the plist | Without it |
|---|---|---|
| `http` to a named host (through a loopback proxy) | 200 | -1022 (blocked by ATS) |
| `http://localhost` | 200 | 200 |
| `http://127.0.0.1` | 200 | 200 |
| Self-signed `https` on loopback | -1202 | -1202 |

So the key is needed for plain-http development APIs on named hosts, and it does not weaken certificate validation. Hosted tests in `AppTests/TransportSecurityTests` repeat this inside Tavo.app once Xcode exists.

## Consequences

- Wire-level fidelity is limited to what the table shows; the docs and UI must not claim more.
- A NIO-based engine is the fallback if repeated headers or protocol forcing become required. That needs the owner's approval.
