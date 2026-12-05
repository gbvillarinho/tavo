# Tavo

A native, local-first macOS API client for Apple Silicon. Build the complete product defined in `docs/`, not an MVP. All code, documentation and UI copy are in English.

@AGENTS.md

## Workflow

- Read `AGENTS.md`, the relevant specifications and existing code before making changes. `docs/` defines product behavior; this file defines how to work.
- Use `docs/README.md` as the document map and `docs/implementation-plan.md` as the dependency-driven execution order. The initial task is described in `START-HERE.md`.
- Maintain `docs/engineering/progress.md` with actual verification evidence. Do not treat the plan as proof of completed work.
- Apply the `ponytail` skill to engineering tasks. Use `swiftui-expert-skill`, `swift-concurrency` and `swift-testing-expert` when relevant. Project requirements and safety take precedence over skill suggestions.
- Keep changes focused. Resolve straightforward decisions yourself; document consequential architectural decisions and surface conflicting requirements.
- Implement working behavior, not placeholders. Build, test and review the diff before calling a task complete.

## Engineering

- Prefer idiomatic Swift, native platform APIs, value types and straightforward data flow. Follow the project's deployment target and Swift language mode.
- Choose the simplest design that satisfies the entire requirement. Prefer concrete types and functions over speculative protocols, wrappers, generic services and frameworks.
- Introduce abstractions only for a real boundary, meaningful shared behavior or demonstrated complexity. Do not force a particular architecture onto every feature.
- Keep UI, request execution and persistence concerns separate where useful. Make state ownership explicit; avoid unnecessary view models and duplicated state.
- Use structured concurrency, appropriate actor isolation and cancellation. Keep expensive work off the main actor. Do not silence concurrency diagnostics with unsafe annotations without a proven invariant.
- Prefer SwiftUI; use AppKit when native behavior or control requires it. Follow macOS conventions and the user's visual designs.
- Prefer the standard library and existing dependencies. Justify new dependencies. Write clear names and comments that explain non-obvious decisions, not the code itself.

## Testing

- Test observable behavior and contracts, not private methods, internal call sequences or the chosen architecture. A behavior-preserving refactor should not require rewriting tests.
- Every test must protect a meaningful behavior. Do not test trivial getters, framework behavior, mock implementations or tautologies merely to increase coverage.
- For bug fixes, reproduce the defect with a failing regression test when feasible. For new behavior, derive expectations from requirements independently of the implementation.
- Use Swift Testing for unit and integration tests; use XCTest/XCUIAutomation for UI automation and appropriate performance measurements.
- Prefer real components when practical: temporary directories for persistence, fixtures for import/export, and local test servers for networking. Mock only boundaries that need isolation or controlled failures; assert interactions only when they are part of the contract.
- Cover important success paths, malformed input, failures, cancellation, data preservation and secret handling. Use deterministic, isolated tests; avoid arbitrary sleeps and live third-party services.
- Never weaken, skip or delete a valid test to make a build pass. Fix the behavior or document a legitimate contract change. Check that a regression test actually fails without the fix when practical.

## Non-negotiable constraints

- No accounts, telemetry, unsolicited network traffic or required cloud services.
- Never leak credentials into shared files, logs, fixtures or exports. Use the Keychain for secrets as specified; preserve TLS verification by default.
- Never silently discard user data, overwrite external changes or hide import incompatibilities.
- Simplicity must not come at the cost of correctness, privacy, accessibility or the agreed product scope.

## Done

Run the relevant build and tests (and broader checks when shared behavior changes). Inspect the diff for unnecessary complexity, regressions and security risks. Update relevant documentation when behavior or decisions change. Report what changed, what was verified, and what remains unverified. Never claim a check passed if it was not run.
