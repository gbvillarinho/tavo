# Tavo — engineering instructions

Read `docs/README.md`, the PRD, relevant specifications and implementation plan before making changes. The owner has approved the product direction, not every technical default. Treat proposals as working defaults, verify feasibility, and record significant deviations in ADRs. Do not silently narrow the scope. In a conflict, explicit owner instructions and confirmed product decisions take precedence; document conflicts rather than hiding them.

**Platform migration in progress.** The owner decided on 2026-12-07 to move Tavo from Swift/SwiftUI (macOS 15+ only) to Go + MyGo with a React frontend in the system webview, for macOS, Windows and Linux. `MIGRATION-PLAN.md` holds the plan, phases and parity checklist; it becomes ADR 0010 when the migration ends. Until then the Swift sources (`App/`, `AppTests/`, `TavoKit/`, `Tavo.xcodeproj/`) stay as the reference implementation: port their behavior and tests, don't extend them.

## Non-negotiable

- Desktop application for macOS (13 Ventura or later, Apple Silicon and Intel), Windows and Linux, built with Go and MyGo; the UI is React + TypeScript in the system webview. English UI and documentation. No Electron or bundled browser engine.
- No Tavo account, telemetry, tracking, remote crash reports, proprietary backend, remote licensing, automatic update checks or unsolicited application network requests. OAuth for target APIs is not a Tavo login.
- Local, versionable collection definitions. The on-disk format stays byte-compatible with what the Swift app wrote (schema v1). Never silently discard data, overwrite external changes, expose secrets or claim unimplemented behavior works.
- Complete scope: HTTP/REST, GraphQL, WebSocket, SSE, gRPC, import/export, variables/environments, authentication, history, scripting, runner and CLI. Dependency-driven milestones are not reduced releases.
- The interface is a web interface with its own look, clean and the same on macOS, Windows and Linux (owner decision, 2026-12-08). It keeps the Swift app's layout (one margin, Send as the only accent, text tabs, the response status line, the Vesper code colors, the owner's "Round trip" logo) but does not imitate macOS controls inside the page. Menus, file dialogs, clipboard, Trash and the credential store stay native through MyGo. Do not invent branding, decorative components or complex dashboards.

## Engineering workflow

Prefer small cohesive packages and straightforward concrete types; introduce interfaces only at meaningful boundaries (the credential store, OS-specific syscalls). No generic repositories or forwarding services. Keep execution and storage independent of the UI: only `main.go`, `internal/desktop`, `internal/secrets` (the credential store behind its `Store` interface) and `internal/transport` (`mygo/netproxy` only: the system proxy lookup, no UI) import MyGo. Rules that protect data or secrets (credential checks on save, redaction, blocking unresolved variables, session scrubbing) are enforced in Go, never only in the frontend. Pass `context.Context` for cancellation; never block the UI thread. Validate external data and surface actionable errors. Never use corporate credentials, real company endpoints or sensitive payloads in fixtures, logs or AI prompts.

Verify current dependency documentation, license, maintenance and capabilities before pinning; pin exact versions (`go.mod`, `bun.lock`). Prefer the Go standard library. Do not assume APIs exist: check `go doc`. Do not install global tooling, change system security settings, publish, push, or use a paid service without owner authorization.

For each change: read relevant requirements; implement a coherent slice including error/cancellation paths; add tests and run relevant builds/tests; update traceability and progress with actual commands/results; review diff for security and regressions. Never report an unrun test as passed. Do not create empty placeholder features or fake network responses outside tests. If environment limitations block verification, report them explicitly and continue safe independent work. Do not commit unless requested. Preserve user changes.

Keep private data local, redact diagnostics, restrict untrusted script execution, and avoid broad TLS bypass. Do not run imports as shell code. No background network use by dependencies.
