# Architecture — proposed baseline

Confirmed: native Apple Silicon macOS, English UI, local-first, no telemetry. Proposed working default: Swift 6 language mode, SwiftUI with AppKit for editing/tables/native integrations, Xcode app target, local Swift package(s) for reusable core and CLI. Proposed macOS 15+ deployment target, subject to owner machines, installed SDK and required APIs. Do not silently raise it. Use built-in APIs where adequate. Record toolchain and deployment target in ADR before scaffolding.

## Implemented structure (Milestone 1, [ADR 0001](adr/0001-toolchain-and-project-structure.md))

- `TavoKit/` is one local SwiftPM package. It holds library `TavoKit` (model, storage and HTTP execution; Foundation only; no UI), the `tavo` CLI (target `TavoCLI`, sharing the same loader and executor), and `TavoTestSupport` (loopback capture server, temporary directories, a synthetic TLS identity).
- `Tavo.xcodeproj` holds the app target (`App/`, main-actor default isolation) and the hosted `AppTests/`. Xcode isn't installed yet, so the project is unverified.
- The boundaries below are namespaces inside `TavoKit` until a dependency, security or build boundary justifies a target. Expected first splits: gRPC/NIO and the script XPC helper.
- The app keeps state in three `@Observable` types:
  - `AppModel` holds the workspace collections (with this Mac's identity for each), scratch requests, editors, global variables and the window sessions. It is split into extension files by concern: variables, watching, session, operations.
  - `RequestEditor` holds the draft, the saved version with its base fingerprint, the file state and the results of executions.
  - `WindowSession` holds one window's tabs, its selection, its recently closed tabs and, while open, its Environments and Variables sheet.
- `CollectionStore` is an actor, one per collection root. It carries fingerprints, environments, multi-file operations with a journal, and recovery.
- Milestone 2 added, all in `TavoKit` ([ADR 0004](adr/0004-variables-secrets-and-local-state.md), [ADR 0005](adr/0005-watching-recovery-and-sessions.md)):
  - `Variables/`: the resolver, shared by previews, Send and `tavo send`;
  - `SecretStore`: four closures over the login keychain;
  - `LocalStorage`: `local.json` and `session.json` in Application Support, owner-only;
  - `DirectoryWatcher`: FSEvents to `AsyncStream`.

  Execution is unchanged: the resolver produces an ordinary `HTTPRequest`, and `HTTPExecutor` sends it.

## Boundaries (proposed)

- TavoApp: scenes, native menus, windows, tab/workspace state, SwiftUI/AppKit components; main actor for presentation only.
- TavoCore: immutable value types, schema validation, resolver, auth policy, execution pipeline, protocol interfaces, assertions; no GUI dependencies.
- TavoStorage: canonical file store, journal/recovery, local index, history, Keychain adapter, authorized directory access.
- TavoTransport: selected HTTP backend, WebSocket/SSE and gRPC adapters. Own lifecycle, cancellation, bounded streaming and capability reporting.
- TavoInterchange: parsers, converters, format-specific fixtures, import plans, exporters and snippets.
- TavoScriptHost: restricted helper and message protocol, no direct access to app storage/network. TavoCLI uses same core contracts, not duplicated logic.

Names are suggested targets/namespaces, not mandatory package-per-feature. Start with a local package and split only for dependency/build/security boundaries. No generic service/repository scaffolding. Dependency direction: app/CLI compose core use cases with concrete storage/transports; core owns only contracts needed at boundary. Keep mutable execution/session state actor-isolated where appropriate; use Sendable data, structured tasks, cancellation propagation and bounded queues. UI observes immutable execution snapshots/events; files and parsing off main actor. No synchronous network work on main thread. No singleton mutable global state for environments.

## Candidate decisions to verify on Mac

1. HTTP: decided. URLSession is the only engine (owner decision); its measured limits are in [ADR 0003](adr/0003-http-transport.md). Another transport needs owner approval.
2. Editor: NSTextView/TextKit with incremental syntax highlighting; evaluate TextKit 2 or Tree-sitter only if benchmark/compatibility justify. No embedded web editor as default.
3. Local DB: SQLite (GRDB candidate) for rebuildable index/history; JSON remains canonical. Keychain for designated secrets. File access via native pickers, security-scoped bookmarks if sandboxed; test GUI/CLI access independently.
4. gRPC: gRPC Swift 2/NIO candidate; dynamic descriptor encoding/reflection and four streaming modes are feasibility gates; generated stubs alone insufficient.
5. Scripts: isolated, resource-limited helper, JavaScriptCore candidate; validate enforceable sandbox, timeout and memory controls before enabling scripts. No unrestricted fallback.
6. Build/release: arm64 only; prefer reproducible Xcode and SwiftPM builds. No distribution decision until owner confirms. No automatic update checks.

Record ADR per choice with alternatives, measured prototype, constraints, license and follow-up. Pin verified dependency versions, track licenses and audit network behavior. Build/test via discovered Xcode scheme and `swift test` for applicable modules; document exact commands rather than assuming a project exists.

## Reference material

- Apple HIG: https://developer.apple.com/design/human-interface-guidelines/designing-for-macos
- Apple file access: https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox
- libcurl: https://curl.se/libcurl/ and https://curl.se/libcurl/c/curl_version_info.html (build capability dependent)
- gRPC Swift 2: https://github.com/grpc/grpc-swift-2 ; transport: https://github.com/grpc/grpc-swift-nio-transport
- JavaScriptCore: https://developer.apple.com/documentation/javascriptcore (API availability does not establish sandbox safety)

No prototypes, dependency compatibility, performance or security guarantees have been verified in this handoff. Validate before finalizing ADRs.
