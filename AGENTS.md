# Tavo — engineering instructions

Read `docs/README.md`, the PRD, relevant specifications and implementation plan before making changes. The owner has approved the product direction, not every technical default. Treat proposals as working defaults, verify feasibility, and record significant deviations in ADRs. Do not silently narrow the scope. In a conflict, explicit owner instructions and confirmed product decisions take precedence; document conflicts rather than hiding them.

## Non-negotiable

- Native macOS application; Apple Silicon; English UI and documentation. SwiftUI and AppKit are the default approach. No Electron, Tauri or web-based application shell.
- No Tavo account, telemetry, tracking, remote crash reports, proprietary backend, remote licensing or unsolicited application network requests. OAuth for target APIs is not a Tavo login.
- Local, versionable collection definitions. Never silently discard data, overwrite external changes, expose secrets or claim unimplemented behavior works.
- Complete scope: HTTP/REST, GraphQL, WebSocket, SSE, gRPC, import/export, variables/environments, authentication, history, scripting, runner and CLI. Dependency-driven milestones are not reduced releases.
- Owner designs the visual interface. Respect native behavior and UX specs; use temporary native layouts until designs arrive. Do not invent branding, decorative components or complex dashboards.

## Engineering workflow

Prefer small cohesive modules and straightforward concrete types; introduce abstractions only at meaningful boundaries. No generic repositories or forwarding services by default. Keep execution independent of UI. Use structured concurrency and explicit cancellation. Keep heavy work off the main actor. Validate external data and surface actionable errors. Never use corporate credentials, real company endpoints or sensitive payloads in fixtures, logs or AI prompts.

Inspect installed Xcode/SDK, verify current dependency documentation, license, maintenance and capabilities before pinning. Build on arm64; use an Xcode project and local Swift packages only where boundaries justify them. Do not assume APIs exist. Keep package resolution reproducible. Do not install global tooling, change system security settings, publish, push, or use a paid service without owner authorization.

For each change: read relevant requirements; implement a coherent slice including error/cancellation paths; add tests and run relevant builds/tests; update traceability and progress with actual commands/results; review diff for security and regressions. Never report an unrun test as passed. Do not create empty placeholder features or fake network responses outside tests. If environment limitations block verification, report them explicitly and continue safe independent work. Do not commit unless requested. Preserve user changes.

Keep private data local, redact diagnostics, restrict untrusted script execution, and avoid broad TLS bypass. Do not run imports as shell code. No background network use by dependencies.
