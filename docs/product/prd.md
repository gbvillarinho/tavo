# Tavo — Product Requirements Document

| Field | Value |
| --- | --- |
| Product | Tavo |
| Status | Draft for product-owner review |
| Revision | 1.0 |
| Date | 2026-12-04 |
| Target | Complete native macOS API client |
| Companion research | [Competitive analysis](competitive-analysis.md) |

## 1. Executive summary

Tavo is a native, local-first API client for macOS, built for developers who want to work with APIs without surrendering ownership of their data or navigating an unnecessarily complex interface. It combines comprehensive API tooling with the familiar interaction patterns of Finder and Xcode.

Tavo is a personal engineering project intended for the creator, friends and colleagues. It has no commercial growth, engagement or monetization objective. It should be useful enough to become a developer's daily API client.

The target is a complete product, not an MVP. Implementation may be sequenced by technical dependencies, but the completion criteria apply to the entire scope described here.

## 2. Problem statement

Existing API clients can make ordinary development tasks unnecessarily difficult: importing or exporting collections without losing information, configuring environments, discovering frequently used actions, preserving state, and working without accounts or remote services. The owner has experienced bugs and confusing layouts in existing tools. The companion competitive analysis documents related public reports; those reports are not independent reproductions or comparative reliability measurements.

Tavo addresses these problems through predictable behavior, transparent data ownership, excellent native interaction design, and rigorous testing of workflows that developers rely on every day.

## 3. Confirmed product decisions

| Dimension | Decision |
| --- | --- |
| Platform | macOS, Apple Silicon only |
| Interface | Native macOS; Finder and Xcode are primary interaction references |
| UI language | English |
| Data ownership | Local-first; no proprietary cloud or backend |
| Collection storage | Tavo-owned, human-readable, Git-versionable files |
| Protocols | HTTP/REST, GraphQL, WebSocket, SSE, gRPC |
| Account | None; no registration or application login |
| Telemetry | None |
| Distribution | Undecided |
| Release scope | Complete product; no MVP scope reduction |

The following detailed requirements consolidate earlier proposals and research into a recommended baseline. They are subject to owner review; implementation technologies, file schemas and precise interaction designs are not frozen by this document.

## 4. Target users and jobs to be done

Primary users are software engineers who develop, integrate, test and debug APIs, particularly on MacBooks. They may work with sensitive corporate credentials, local services and multiple deployment environments.

Typical jobs:

- Send an ad hoc request immediately, without creating an account or organizing a workspace first.
- Import existing collections and continue working without reconstructing requests manually.
- Switch between local, development, staging and production services with confidence.
- Inspect what was sent and received to diagnose integration failures.
- Reuse authentication, variables and response data across requests.
- Share collection definitions through ordinary files and Git without distributing personal credentials.
- Execute repeatable tests manually or through a local CLI and CI pipeline.

## 5. Product principles

1. **User ownership:** collections remain usable outside Tavo. No remote service is required for local operations.
2. **Reliability before convenience:** never silently discard or overwrite data, misrepresent request execution, or claim an operation succeeded when it failed.
3. **Native by design:** use macOS conventions, accessibility, menus, shortcuts, window management and familiar controls.
4. **Discoverability:** frequent actions are visible in context. Command search complements, rather than replaces, visible controls.
5. **Progressive disclosure:** keep common workflows straightforward; reveal specialized options when they are relevant.
6. **Performance as a feature:** large files, collections and responses must not make unrelated UI interactions unusable.
7. **Explicit network intent:** only perform network activity associated with user-authorized actions. Explain consequential behavior before execution.
8. **Interoperability:** conversions are predictable, testable and transparent about limitations.

## 6. Functional requirements

All requirement groups describe the intended complete product. IDs are stable references for detailed specifications, implementation tasks and test cases.

### 6.1 Application, navigation and workspaces

| ID | Requirement |
| --- | --- |
| APP-01 | Launch directly into a usable application. Allow an ad hoc request, opening a local collection or importing data without registration or mandatory onboarding. |
| APP-02 | Support local workspaces that group collections, with independent collection directories and the ability to open an existing directory. A workspace must not be required for a scratch request. |
| APP-03 | Support nested folders, create/rename/duplicate/move/delete, drag and drop, ordering, favorites and search across collection and request names. |
| APP-04 | Provide request tabs, multiple windows, resizable and collapsible panes, and horizontal or vertical request/response layout. |
| APP-05 | Restore tabs, selected requests, layouts, editor selections where feasible, and unsaved drafts after relaunch. A restored session never resends requests automatically. |
| APP-06 | Provide native menu commands, contextual menus, undo/redo for supported edits, keyboard navigation and a searchable command palette. |

### 6.2 HTTP and REST

| ID | Requirement |
| --- | --- |
| HTTP-01 | Support standard and custom HTTP methods, editable URLs, path and query parameters, headers, repeated fields and disabled rows. Preserve ordering and duplicate values where meaningful. |
| HTTP-02 | Provide body editors for JSON, XML, text, HTML, form-urlencoded, multipart forms and binary/files; support empty bodies and explicit content types. |
| HTTP-03 | Support configurable timeouts, cancellation, redirect policies, proxies, cookies, uploads and downloads, with visible effective settings. |
| HTTP-04 | Support HTTP/1.1 and HTTP/2; expose HTTP/3 where the chosen transport and system can support it. Report actual negotiated protocol and limitations instead of implying unsupported guarantees. |
| HTTP-05 | Inspect the effective URL, method, headers, body, redirect chain and available timing/TLS information. Distinguish configured, transport-generated and actually observed values. |
| HTTP-06 | Capture errors by category (DNS, connection, TLS, timeout, cancellation, invalid configuration, protocol) and surface actionable details. HTTP error status codes remain valid HTTP responses. |
| HTTP-07 | Allow independent concurrent requests and capture execution settings and environment at send time. Editing a request or switching environment must not change an in-flight request. |
| HTTP-08 | Make encoding, content length, compression and other transport-controlled behavior predictable. Document transport restrictions and do not claim raw wire fidelity when the transport cannot provide it. |

### 6.3 Authentication and certificates

| ID | Requirement |
| --- | --- |
| AUTH-01 | Support no authentication, inherited authentication, Basic, Bearer, API key (header/query), Digest and AWS Signature V4. |
| AUTH-02 | Support OAuth 2.0 authorization code with PKCE, client credentials and refresh tokens where applicable. Show token lifecycle and allow manual refresh/revocation where supported. OAuth login is for the target API, never for Tavo itself. |
| AUTH-03 | Allow collection and folder authentication defaults, request overrides and explicit disabling of inherited credentials. Show the effective source. |
| AUTH-04 | Support client certificates/mTLS, appropriate trust settings and certificate management. TLS verification is enabled by default; insecure exceptions are explicit and scoped. |
| AUTH-05 | Prevent unintended credential forwarding across origins on redirects. Treat credentials and imported authorization configuration as sensitive. |

### 6.4 Variables and environments

| ID | Requirement |
| --- | --- |
| VAR-01 | Provide one deterministic variable resolver shared by request previews, protocol execution, scripts, runner and CLI. Resolve an immutable execution snapshot. |
| VAR-02 | Expose global, collection and named environment variables through a central manager. Support local overrides, temporary execution variables and clear precedence; exact resolution rules belong in the variables specification. |
| VAR-03 | Store designated secrets in the macOS Keychain, with references rather than values in shared files. Missing or inaccessible secrets are explicitly reported; ordinary exports exclude them. |
| VAR-04 | Switch the active environment from the main interface, edit variables in context, create/duplicate/delete environments and import `.env`/JSON values with preview and secret classification. |
| VAR-05 | Provide variable autocomplete, inline highlighting, origin/value inspection (masking secrets), creation from selected text and a clear indication of missing references or cycles. |
| VAR-06 | Support interpolation in applicable request fields with documented encoding and escaping rules; provide dynamic values such as UUIDs and timestamps with defined evaluation semantics. |
| VAR-07 | Extract values from responses into variables without requiring scripts; support explicit scope selection and safe handling of sensitive values. Prevent unexpected implicit network calls during resolution. |
| VAR-08 | Indicate the active environment clearly. Provide an optional user-configurable confirmation for sensitive environments such as production; do not impose arbitrary naming conventions. |

### 6.5 Response viewer and diagnostics

| ID | Requirement |
| --- | --- |
| RESP-01 | Display status, elapsed time, size, headers and cookies; expose available DNS/connect/TLS/first-byte timings and redirect information. |
| RESP-02 | Offer Pretty, Raw and applicable Preview representations, syntax highlighting, JSON tree navigation, search and JSONPath filtering. Preserve raw response data separately from formatted representations. |
| RESP-03 | Display supported images/text and isolated HTML previews. Active scripts and external resource loading are disabled by default; unknown content can be inspected or saved without executing it. |
| RESP-04 | Copy selected data or entire responses, save response bodies, inspect binary metadata, and compare two responses. |
| RESP-05 | Handle large and streaming responses incrementally with bounded memory, cancellation, truncation indicators and access to saved full data when available. Never imply a truncated view is the complete body. |
| RESP-06 | Preserve each tab's previous response and editor state across navigation; identify when a response belongs to an older request configuration. Persistence across relaunch depends on local retention settings. |

### 6.6 Additional protocols

| ID | Requirement |
| --- | --- |
| GQL-01 | Provide GraphQL operation and variables editors, named operation selection, schema import/introspection, completion and validation when a schema is available, plus error/result presentation. |
| GQL-02 | Support queries, mutations and subscriptions using documented transport compatibility. Fetch remote schemas only on an explicit or previously authorized action. |
| WS-01 | Connect/disconnect WebSockets with configurable headers/auth; send text and binary messages, display direction, timestamps, errors and connection state. Reconnection is configurable and cancellable. |
| SSE-01 | Connect to SSE endpoints; incrementally parse event type, ID, data, retry and multiline events; expose connection status and explicit reconnect/Last-Event-ID behavior. |
| GRPC-01 | Support local `.proto` files and server reflection, service/method selection, request editing, metadata, deadlines, TLS and status/trailers. |
| GRPC-02 | Support unary, client-streaming, server-streaming and bidirectional-streaming RPCs, with appropriate message history, half-close and cancellation controls. |

Protocol-specific editors should share common concepts without pretending every protocol is ordinary request/response HTTP.

### 6.7 Scripting, tests, runner and CLI

| ID | Requirement |
| --- | --- |
| AUTO-01 | Provide pre-request and post-response scripts with documented APIs for variables, request manipulation and assertions. Define deterministic lifecycle and error reporting. |
| AUTO-02 | Allow declarative assertions and response extraction without scripts for common workflows. |
| AUTO-03 | Run selected requests, folders or collections in a defined order with environment selection, repeat count, delays, CSV/JSON datasets, cancellation and configurable failure policy. |
| AUTO-04 | Show per-request and aggregate results, assertions, durations and failures. Export useful machine-readable reports. |
| AUTO-05 | Provide a local CLI for sending requests and running collections, suitable for CI, using the same execution and variable semantics as the GUI; document exit codes and noninteractive credential input. |
| AUTO-06 | Treat imported and externally modified scripts as untrusted until authorized. Restrict file, process and network access; enforce execution limits. No unrestricted script execution merely because a collection was opened. |

Script language, sandbox mechanism, APIs and compatibility with other clients are engineering decisions requiring dedicated specifications. Compatibility with arbitrary Postman/Bruno scripts is not assumed.

### 6.8 Import, export and migration

| ID | Requirement |
| --- | --- |
| IO-01 | Import Tavo collections, Postman, Bruno, Insomnia, OpenAPI, HAR and cURL. Detect supported format/version, validate, preview results and warnings, and let the user select the destination. Import from clipboard where applicable. |
| IO-02 | Preserve supported semantic information, including ordering, hierarchy, duplicates, disabled fields, variables, auth, bodies and scripts. Explicitly report every unsupported or lossy mapping; do not execute imported scripts. |
| IO-03 | Make imports and exports failure-safe. Stage changes before committing, detect name conflicts, avoid overwrites without consent, and never report incomplete or empty output as successful. |
| IO-04 | Export native collections losslessly, generate cURL and support practical interchange exports for Postman, Bruno, Insomnia and HAR where representable. Document supported versions and capability differences. OpenAPI import is not a promise of lossless OpenAPI reconstruction. |
| IO-05 | Detect pasted cURL in the request URL field and offer conversion into editable request fields without evaluating shell commands or executing the request. Unsupported shell syntax/options are reported. |
| IO-06 | Generate request snippets for Go, Swift, Python and JavaScript; exclude or redact credentials by default, with explicit user-controlled inclusion when appropriate. |
| IO-07 | Use golden fixtures, malformed-input cases, failure injection and semantic round-trip tests for supported format/version pairs. |

### 6.9 Local persistence, Git and history

| ID | Requirement |
| --- | --- |
| STORE-01 | Store canonical collection definitions in human-readable, versioned files using deterministic serialization, stable identities and safe writes. Keep user-local UI state, caches and secrets outside shared definitions. |
| STORE-02 | Detect external edits, renames, deletions and Git checkouts. Reconcile clean changes; expose conflicts without silently overwriting unsaved or externally modified data. |
| STORE-03 | Support sharing through ordinary folders and Git without requiring Tavo accounts, servers or a built-in Git hosting integration. Collections must remain portable between machines. |
| STORE-04 | Validate file schemas and migrations; preserve recoverable originals on migration failure or unsupported versions. Provide clear recovery paths and undo for supported destructive operations. |
| STORE-05 | Maintain optional local request history with timestamps, request identifiers, outcomes and configurable retention. Users can disable, inspect or delete it; secret-bearing data must not be retained by default. |
| STORE-06 | Provide a cookie manager, collection/folder documentation, preferences and local configuration. Define data deletion semantics and storage limits in dedicated specifications. |

The exact workspace structure, collection format, schema, storage engine, file locking and reconciliation strategy are deliberately not prescribed here.

## 7. Critical user journeys and acceptance criteria

| Journey | Acceptance criteria |
| --- | --- |
| First launch | With the network blocked except loopback, a new user can create and send a request to a local API, save it, and reopen it without an account. |
| Import a collection | Preview identifies counts and warnings; supported requests and settings are preserved; a failing import leaves existing data intact; scripts do not run. |
| Configure environments | A user can create a variable, switch environments and inspect its resolved value without leaving the request context; missing values are clearly identified. |
| Execute a request | A user can send, cancel and inspect a request; captured test-server input agrees with the resolved preview for observable fields. |
| Reuse authentication | Collection/folder inheritance and overrides work consistently; secrets are not accidentally shared or logged. |
| Share a collection | A second machine opens the same Git-versioned definitions; missing local secrets are clearly identified and can be configured without modifying shared definitions. |
| Handle external edits | A Git checkout or concurrent edit cannot silently destroy local work. Conflict/reload/recovery choices are available. |
| Debug large responses | Switching tabs, canceling a request and navigating remain possible while a large response is received or rendered. |
| Run a test suite | GUI and CLI run equivalent fixtures with consistent assertions and outcomes; failures are visible and CI receives the documented exit code. |
| Recover after interruption | Killing the app during a save/import or reopening after a crash does not corrupt previously committed data. |

## 8. UX and design requirements

- Native visual language based on [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos), with Finder and Xcode as interaction references, not visual copies.
- Respect system appearance, accent colors where appropriate, typography, SF Symbols, focus behavior, VoiceOver, keyboard navigation and reduced motion.
- Keep the main window centered on collections, tabs, request editing and responses; allow pane resizing and alternate arrangements for different MacBook screens.
- Keep send/cancel, active environment, variable editing and request creation discoverable. Aim for no more than two deliberate interactions to access a frequent action from the relevant main-window context; this is not a limit on completing complex configuration tasks.
- Use native menus and meaningful shortcuts; avoid collisions and ensure all important actions have an accessible non-keyboard path.
- Explain errors in context with recovery actions. Avoid excessive notifications, mandatory tutorials and confirmation dialogs for safely reversible operations.
- Provide meaningful empty, loading, success, partial, error, cancellation, conflict and disabled states. Never show a stale response as the result of a new failed request.
- Preserve context while navigating. Make save failures and unsaved changes visible.

The product owner will design the visual interface. The UX specification must define screen behavior and states before implementation; wireframes from prior discussions are illustrative, not binding.

## 9. Privacy and security requirements

| ID | Requirement |
| --- | --- |
| PRIV-01 | No account, mandatory remote license validation, proprietary backend, analytics, advertising, installation tracking or remote crash reporting. |
| PRIV-02 | No unsolicited Tavo network traffic. Network operations must follow user authorization: sending requests, OAuth flows, remote schema retrieval or explicitly initiated update checks if implemented. Authorized redirect/reconnect behavior must be configurable. |
| SEC-01 | Use Keychain for designated credentials and avoid secrets in shared files, ordinary exports, diagnostic logs and generated snippets. Warn when exporting sensitive material. |
| SEC-02 | Use secure TLS defaults and scoped trust exceptions; protect credentials on cross-origin redirects and prevent untrusted previews/scripts from gaining unrestricted access. |
| SEC-03 | Treat imported files as untrusted, validate sizes and paths, prevent traversal and unsafe writes, and never execute imported shell commands. |
| SEC-04 | Provide clear controls for local history, cached responses, cookies and credential deletion. Document what is retained and what is not. |
| SEC-05 | Verify dependency behavior and application/helper network traffic during startup, idle, editing, import/export and shutdown. Do not include SDKs that introduce hidden tracking. |

Tavo cannot guarantee that a destination API, proxy, operating system or organization does not log traffic. Corporate use remains subject to the organization's software and credential policies. Secret detection cannot reliably identify all arbitrary sensitive payloads; users must be given clear retention and sharing controls.

## 10. Performance, accessibility and quality

The following numbers are proposed engineering targets, not measured results or approved release thresholds. They must be validated on a named baseline Apple Silicon Mac and documented with dataset sizes and measurement methodology.

| ID | Proposed target |
| --- | --- |
| PERF-01 | Cold launch to interactive window under 1 second; opening an indexed request under 100 ms; search results under 150 ms for 10,000 requests under defined benchmark conditions. |
| PERF-02 | Receive and inspect a 100 MB response without unbounded memory use or UI lockup; test giant single lines, nested JSON, compressed bodies, binaries and sustained streaming. |
| PERF-03 | Aim for under 150 MB idle resident memory with a small workspace; report actual memory, CPU and latency rather than relying on implementation assumptions. |
| QUAL-01 | Test all supported import/export mappings, authentication, variable resolution, storage conflicts, cancellation and protocol lifecycles. |
| QUAL-02 | Support keyboard-only core workflows, VoiceOver and system appearance; verify on supported screen sizes and OS versions. |
| QUAL-03 | Maintain responsive interaction during indexing, network execution, parsing and file I/O. Measure main-thread stalls and cancellation latency. |

Proposed usability goals for first-time users, measured with local fixtures: first request within 15 seconds from a ready window; cURL import within 5 seconds; switch an environment within 3 seconds; create a variable within 10 seconds; find a known request within 5 seconds; export a collection within 10 seconds excluding filesystem transfer time. These goals require user testing and can be revised based on findings.

## 11. Non-goals

The recommended exclusions are cloud sync owned by Tavo, account management, organization/permission administration, analytics, embedded AI chat, hosted mock servers, plugin marketplaces, API management platforms and social features. They do not serve the current personal/team workflow. Native local extensibility and test fixtures are not excluded by this statement.

Distribution, licensing and update delivery are undecided. No assumption is made about open-source publication or commercial availability.

## 12. Open decisions and downstream specifications

| Decision | Owning specification |
| --- | --- |
| Minimum macOS version, compatibility matrix | Architecture / distribution |
| Workspace and collection file schema, IDs, migrations, Git conflict strategy | Collections / storage |
| Variable syntax, precedence, scopes, escaping, secret references | Variables / environments |
| HTTP engine and protocol support limitations | HTTP / architecture |
| Authentication flows and certificate handling | Authentication / security |
| Script language, APIs, sandbox and competitor compatibility | Scripting / security |
| Import/export formats, versions and field mappings | Import/export |
| History/response retention defaults and size limits | History / security |
| Native screen layouts, actions, shortcuts and accessibility | UX / design system |
| CLI installation, output format and CI secret handling | CLI / runner |
| Baseline hardware and performance thresholds | Performance / testing |
| Distribution, signing, notarization, license and updates | Distribution |

Suggested engineering candidates (Swift, SwiftUI/AppKit, URLSession or libcurl, SQLite, Keychain, TextKit, Tree-sitter, JavaScriptCore and gRPC Swift) require evaluation. This PRD does not select dependencies or mandate a layered architecture.

## 13. Definition of done for the complete product

Tavo is ready for its intended users when all accepted functional requirements have corresponding specifications, implemented behavior and passing acceptance tests; all five protocol families work; critical migration, security and persistence tests pass; native accessibility and core usability have been reviewed; performance targets have been agreed and measured; installation and recovery instructions exist; and distribution is decided.

No unresolved defect may silently lose user data, expose secrets, misrepresent execution or block a core workflow. Known limitations must be documented. Feedback from representative developers using synthetic or approved test data should inform the final review.

## 14. Planning sequence

1. Review this PRD and confirm the product baseline.
2. Specify collections/storage, environments/variables and import/export; they establish the core data contract and address the motivating pain points.
3. Specify execution, authentication, responses, each protocol, scripting, runner and CLI.
4. Develop the owner's UX designs alongside interaction specifications, accessibility and design system.
5. Evaluate engineering candidates, record decisions, design security boundaries and create the test/performance strategy.
6. Produce an implementation plan with dependencies and traceability from requirement IDs to tests.
7. Implement, integrate, verify and distribute the complete product.

This sequence is not an MVP roadmap. It is a dependency-driven approach to building the agreed product without inventing requirements during implementation.
