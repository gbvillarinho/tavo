# Tavo

A local-first desktop API client for macOS, Windows and Linux (Go + MyGo, React frontend; migrating from Swift, see `MIGRATION-PLAN.md`). Build the complete product defined in `docs/`, not an MVP. All code, documentation and UI copy are in English.

@AGENTS.md

## Workflow

- Read `AGENTS.md`, the relevant specifications and existing code before making changes. `docs/` defines product behavior; this file defines how to work.
- Use `docs/README.md` as the document map and `docs/implementation-plan.md` as the dependency-driven execution order. The initial task is described in `START-HERE.md`.
- Maintain `docs/engineering/progress.md` with actual verification evidence. Do not treat the plan as proof of completed work.
- Apply the `ponytail` skill to engineering tasks. Project requirements and safety take precedence over skill suggestions. The Swift skills in `.claude/skills` apply only to reading the Swift reference sources during the migration.
- Keep changes focused. Resolve straightforward decisions yourself; document consequential architectural decisions and surface conflicting requirements.
- Implement working behavior, not placeholders. Build, test and review the diff before calling a task complete.

## Engineering

- Prefer idiomatic Go (`gofmt`, `go vet`, small packages under `internal/`, errors wrapped with context) and idiomatic React + TypeScript (function components, strict TS). Follow the module's Go version and the macOS 13 minimum.
- Choose the simplest design that satisfies the entire requirement. Prefer concrete types and functions over speculative protocols, wrappers, generic services and frameworks.
- Introduce abstractions only for a real boundary, meaningful shared behavior or demonstrated complexity. Do not force a particular architecture onto every feature.
- Keep UI, request execution and persistence concerns separate where useful. Make state ownership explicit; avoid unnecessary view models and duplicated state.
- Use `context.Context` for cancellation, guard shared state with a mutex owned by one type, and keep file and network work out of the UI. Run tests with `-race` where concurrency matters.
- Use MyGo's native menus, dialogs, clipboard, trash and credential store instead of web imitations. Inside the page, the UI is web with its own consistent design (see `docs/design/design-system.md`), not an imitation of macOS controls. Follow platform conventions for shortcuts and their names (⌘ on macOS, Ctrl elsewhere).
- Prefer the standard library and existing dependencies. Justify new dependencies. Write clear names and comments that explain non-obvious decisions, not the code itself.

## Testing

- Test observable behavior and contracts, not private methods, internal call sequences or the chosen architecture. A behavior-preserving refactor should not require rewriting tests.
- Every test must protect a meaningful behavior. Do not test trivial getters, framework behavior, mock implementations or tautologies merely to increase coverage.
- For bug fixes, reproduce the defect with a failing regression test when feasible. For new behavior, derive expectations from requirements independently of the implementation.
- Use Go's `testing` package (table-driven tests, `httptest` servers, `t.TempDir()`) for the core, workspace and CLI; Vitest only for pure frontend logic. When porting, each Swift test that protects a behavior gets a Go equivalent.
- Prefer real components when practical: temporary directories for persistence, fixtures for import/export, and local test servers for networking. Mock only boundaries that need isolation or controlled failures; assert interactions only when they are part of the contract.
- Cover important success paths, malformed input, failures, cancellation, data preservation and secret handling. Use deterministic, isolated tests; avoid arbitrary sleeps and live third-party services.
- Never weaken, skip or delete a valid test to make a build pass. Fix the behavior or document a legitimate contract change. Check that a regression test actually fails without the fix when practical.

## Non-negotiable constraints

- No accounts, telemetry, unsolicited network traffic or required cloud services.
- Never leak credentials into shared files, logs, fixtures or exports. Keep secrets in the system credential store as specified; preserve TLS verification by default.
- Never silently discard user data, overwrite external changes or hide import incompatibilities.
- Simplicity must not come at the cost of correctness, privacy, accessibility or the agreed product scope.

## Done

Run the relevant build and tests (and broader checks when shared behavior changes). Inspect the diff for unnecessary complexity, regressions and security risks. Update relevant documentation when behavior or decisions change. Report what changed, what was verified, and what remains unverified. Never claim a check passed if it was not run.
