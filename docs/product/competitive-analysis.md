# Competitive analysis — Native macOS API client

Research date: 2026-12-04. Status: desktop research; no hands-on testing, packet capture, or benchmark results. Product requirements below are proposals derived from evidence and the project's stated goals, not measured competitor rankings.

## Product constraints

Apple Silicon only; native macOS interface inspired by Finder and Xcode; English UI; local-first, Git-versionable collection files; HTTP/REST, GraphQL, WebSocket, SSE and gRPC; no account, telemetry or proprietary backend. Distribution and minimum macOS version remain undecided. The complete product is the target; implementation order does not define an MVP.

## Competitor landscape

| Product | Relevant strengths | Lessons |
|---|---|---|
| [Bruno](https://github.com/usebruno/bruno) | File-based collections, Git workflows | Preserve local ownership; test serialization, variables and conversion rigorously. |
| [Postman](https://learning.postman.com/docs/getting-started/installation/account/sign-up-for-postman/) | Broad API workflows, scripting and testing | Accountless lightweight mode exists, but complete collection workflows are account-oriented. Avoid this dependency. |
| [Insomnia](https://developer.konghq.com/insomnia/storage/) | Local Scratch Pad, storage options, protocols | Local data must remain accessible without account state. |
| [Yaak](https://github.com/mountain-loop/yaak/) | All five target protocols, accountless, Git directory sync, no telemetry according to project | Closest broad functional comparator; its UI uses Tauri/React rather than native Apple controls. |
| [Paw / RapidAPI for Mac](https://paw.cloud/client) | Native UI, request inspection and code generation | Reference for macOS interaction and debugging. |
| [HTTPie](https://httpie.io/docs/desktop) | Minimal UI, offline use without account | Quick request and uncluttered editing. |
| [Hoppscotch](https://github.com/hoppscotch/hoppscotch) | Local/offline and hosted workflows | Compact controls and keyboard productivity. |
| [Retriever](https://fetchretriever.app/) | Native Swift/SwiftUI/AppKit, local JSON, no account | Direct native design comparator; verify protocol coverage separately. |
| [Reqeast](https://reqeast.app/) | Native SwiftUI, HTTP/gRPC/WebSocket/SSE, import/export | Native protocol editor and architecture reference; iCloud is not a project requirement. |

## Evidence register

Public reports are not independent reproductions; changelogs document fixes, not necessarily current defects. The sample is purposive, not a statistically representative estimate of defect frequency.

| ID | Source | Observation | Requirement |
|---|---|---|---|
| E01 | [Bruno #9924](https://github.com/usebruno/bruno/issues/9924), Nov 2026 | Report of duplicate requests during Insomnia import | IO-01, IO-02 |
| E02 | [Bruno #10033](https://github.com/usebruno/bruno/issues/10033), Dec 2026 | Report of dropped OpenAPI body with parameterized media type | IO-01, IO-02 |
| E03 | [Bruno #4828](https://github.com/usebruno/bruno/issues/4828) | Report of collection variables overwritten in Postman export | IO-02, VAR-01 |
| E04 | [Insomnia #10398](https://github.com/Kong/insomnia/issues/10398), Aug 2026 | Report of zero-byte export on Mac | IO-03 |
| E05 | [Bruno changelog](https://www.usebruno.com/changelog), Aug 2026 | Fixed request/folder ordering in export; variable type and env serialization defects | IO-02 |
| E06 | [Bruno #5893](https://github.com/usebruno/bruno/issues/5893) | Report of variable editor freeze | PERF-01 |
| E07 | [Bruno #7282](https://github.com/usebruno/bruno/issues/7282) | Report of secret values missing after relaunch | VAR-03 |
| E08 | [Bruno #7572](https://github.com/usebruno/bruno/issues/7572) | Report of inconsistent process.env resolution | VAR-01, VAR-02 |
| E09 | [Insomnia changelog](https://insomnia.rest/changelog) | Fixes for stale environment values, Git overwrites, navigation state | VAR-01, STORE-02, UX-02 |
| E10 | [Bruno #7202](https://github.com/usebruno/bruno/issues/7202) | Report of saved settings not restored | STORE-01 |
| E11 | [Insomnia #7196](https://github.com/Kong/insomnia/issues/7196) | Scratch Pad inaccessible after login | PRIV-01 |
| E12 | [Bruno #10013](https://github.com/usebruno/bruno/issues/10013), Nov 2026 | Report of freeze opening large collection | PERF-01 |
| E13 | [Bruno #10073](https://github.com/usebruno/bruno/issues/10073), Dec 2026 | Report of HTML response causing freeze | PERF-02 |
| E14 | [Yaak YK-1050](https://yaak.app/feedback/posts/yaak-macos-ui-freeze-when-switching-requests-with-responses-1mb) | Long base64 line stalled editor; fix released in 2026.6.0 | PERF-02 |
| E15 | [Bruno #337](https://github.com/usebruno/bruno/issues/337), Apr 2026 update; [#9943](https://github.com/usebruno/bruno/issues/9943), Nov 2026 | Opt-out introduced; later report claims remaining telemetry | PRIV-01, PRIV-02 |
| E16 | [Insomnia collected data](https://developer.konghq.com/insomnia/collected-data/) | Documented usage statistics and opt-out | PRIV-02 |
| E17 | [Apple macOS HIG](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos) | Menu bar, keyboard, resizable views and appropriate information density | UX-01, UX-02 |
| E18 | [Yaak import/export](https://yaak.app/docs/collaboration/import-and-export-data) | Import preview and cURL clipboard detection | IO-01, UX-01 |

## Proposed PRD requirements and acceptance tests

These are release gates for the complete product, not feature phases.

| ID | Requirement | Acceptance test |
|---|---|---|
| PRIV-01 | No account, backend, analytics, remote crash reporting or license check required. | Fresh install with network blocked can create, edit, save, import and export collections; loopback API calls work. |
| PRIV-02 | No unsolicited app-initiated network traffic. | Observe app and helper processes during startup, editing, idle and quit; no unapproved outbound connections. User-triggered API, OAuth and schema fetches are separately tested. |
| IO-01 | Format detection, preview, conversion warnings, explicit destination; imported scripts disabled pending trust. | Import malformed, unsupported and valid fixtures; no execution or silent omission. |
| IO-02 | Preserve supported semantics, order, disabled fields, repeated headers, variables, auth inheritance and scripts where supported. | Golden fixtures and semantic round trips; explicitly report unsupported mappings. |
| IO-03 | Failure-safe import/export. | Inject disk-full, permission and interruption errors; existing data remains intact and no successful result is reported for incomplete output. |
| VAR-01 | One deterministic resolver shared by UI, request engine, runner and CLI. | Compare resolved preview against captured loopback request; switch environments during execution and verify the in-flight snapshot remains unchanged. |
| VAR-02 | Show origin and precedence, highlight missing variables and cycles. | Test shadowing, empty strings, duplicate keys, nested references, JSON escaping and URL encoding. |
| VAR-03 | Secrets local in Keychain; share references without values. | Restart, rename and move collections; verify authorized secrets remain available and are absent from standard exports, logs and Git files. |
| STORE-01 | Durable, versioned, deterministic local files and recoverable changes. | Kill process during save, reopen, test migrations and undo; no silent corruption. |
| STORE-02 | Detect concurrent external edits and Git conflicts; never silently overwrite. | Modify/rename/delete files while editing; simulate Git checkout and briefly empty files. |
| PERF-01 | Keep UI responsive during load, indexing and network operations. | Benchmark on agreed baseline Apple Silicon hardware with 10,000 requests and concurrent executions. |
| PERF-02 | Bounded memory and incremental response viewing. | Test 100 MB response, giant single lines, deeply nested JSON, binary and streaming payloads; cancellation works. |
| UX-01 | Frequent actions visible and discoverable; native menu bar exposes all commands. | Five new users send a request, change environment, edit a variable, import and export without assistance; proposed success target 5/5. |
| UX-02 | Preserve tabs, layout, selection and editor state; support keyboard navigation and accessibility. | Relaunch, switch tabs, resize, use VoiceOver and keyboard-only workflows. |

## Scope and next decisions

Protocol-specific requirements: HTTP transport fidelity (redirects, TLS, proxies, duplicate headers, cookies, encoding); GraphQL schema/query editor; WebSocket frames; SSE reconnection and event IDs; gRPC unary and all streaming modes, metadata, reflection and local proto definitions. Automation includes scripts, assertions, runner and CLI. The shared request engine must serve GUI and CLI consistently.

Proposed exclusions: cloud collaboration, account management, telemetry, AI integrations, marketplace, hosted mocks and API management platform. These are not yet separately approved product decisions. An explicit update check, if introduced, must be user initiated.

Open decisions: minimum macOS version; collection serialization format/schema; environment precedence; script isolation and compatibility; HTTP transport choice; distribution and signing; measurable performance targets on a specified device. Next deliverable: PRD followed by detailed import/export and environment specifications, plus a hands-on comparative usability test with synthetic data only.
