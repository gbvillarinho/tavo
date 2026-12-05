# Complete product implementation plan

This is a dependency sequence, not MVP releases. Keep all PRD capabilities in scope and work autonomously where decisions are reversible and safe. Owner owns final visuals and distribution. Before each phase read relevant specs; maintain ADRs, tests and evidence. A phase is complete only with passing applicable tests or explicitly documented blockers, not placeholder views.

| Phase | Work | Exit criteria |
|---|---|---|
| 0 | Inspect repo, Xcode/SDK, arm64 machine; check dependency candidates; create initial ADRs and reproducible build | Native app + core test target build locally; exact commands documented |
| 1 | Canonical schemas, collection CRUD, journal, local storage, Keychain, environment manager and resolver | Golden serialization, crash recovery, external edits, secret/precedence tests |
| 2 | HTTP transport spike, execution, auth, body types, cookie/TLS, streaming response/inspection | Local captured requests, auth/TLS/redirect/cancel tests; capabilities recorded |
| 3 | Native app navigation, scratch request, tabs, editor, response, env UI, history and settings | First-launch/end-to-end native UI paths; no account/network dependency; owner design integration point |
| 4 | Import/export and code snippets | Format fixture matrix, semantic round trips, warnings, transactional failure tests |
| 5 | GraphQL, WebSocket, SSE, gRPC; dynamic descriptors and streaming | Each protocol local integration test, UI state/cancel, no placeholder controls |
| 6 | Script isolation, assertions, extraction, runner, CLI | Isolation proved, trust rules, datasets, GUI/CLI parity and reports |
| 7 | Complete UX, accessibility, performance, security and regression pass | All PRD IDs traced; native manual review, privacy audit, benchmarks and known limits |
| 8 | Packaging and distribution decision | Second Mac install, signing/notarization as applicable, docs and release gates |

Milestone 1 cuts across phases 0–3 along the first-launch journey: launch, compose an HTTP request, send, inspect, save to a collection, relaunch, reopen. It builds the foundation (ADRs 0001–0003, collection storage, URLSession execution, `tavo send` and a temporary native UI). Status and evidence are in [progress](engineering/progress.md). Milestone 2 (variables, environments, Keychain secrets, file watching, journal and recovery, collection operations, tabs and session restoration) is implemented ([ADR 0004](engineering/adr/0004-variables-secrets-and-local-state.md), [ADR 0005](engineering/adr/0005-watching-recovery-and-sessions.md)). Its evidence and unverified items are in [progress](engineering/progress.md). Deferred from M2, in sequence:
- folder and request-local variables, with folder settings and auth inheritance (M3);
- response extraction (VAR-07);
- favorites, search and the command palette;
- undo;
- restoring cursor, scroll and split positions.

Next: M3 (HTTP completeness: bodies, auth, cookies, proxy/TLS, spooling). The gRPC dynamic-descriptor and script-isolation spikes start in parallel.

Start high-risk technical spikes (HTTP transport, gRPC dynamic messages, script isolation, file recovery) early, in parallel where feasible; do not defer feasibility until end. Implement vertical slices with tests, then integrate. No arbitrary deadline or automatic publishing. If a blocker requires owner decision, document it and continue independent work. Do not quietly reduce functionality. Final acceptance: all accepted PRD requirements implemented, tested, reviewed; no silent loss/secret exposure or core workflow blocker; performance evidence and installation documentation. No claim of complete product before final gates.
