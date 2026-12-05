# Implementation evidence

Record the exact command, machine/SDK, result, requirement IDs, unresolved limitations and next dependency. Do not use this file to claim completion without evidence.

**Machine:** Apple M2 Pro, macOS 26.5.2 (25F84), Command Line Tools 26.6, Swift 6.3.3. **Xcode is not installed.**

## Milestone 1 (2026-12-04/05): foundation + first-launch journey

Status: in progress. The package, CLI and app sources are implemented. App verification is partial, and `Tavo.xcodeproj` is unverified.

| Area | Status | Evidence |
|---|---|---|
| Toolchain and structure | Package verified; Xcode project unverified | [ADR 0001](adr/0001-toolchain-and-project-structure.md). `plutil -lint Tavo.xcodeproj/project.pbxproj` → OK, and every object id resolves. Not opened or built by Xcode. |
| Collection storage (STORE-01, STORE-02 partial, APP-02/03 partial) | Implemented and tested | [ADR 0002](adr/0002-collection-storage-format.md). `CollectionStoreTests` (20 tests): golden bytes, external edit and delete, malformed files, unknown fields, duplicate ids, symlinks, credentials, file names, hidden temp files never deleted on open, file permissions (new 0600, replacement keeps mode). Mutation check: removing the fingerprint or the unknown-key check makes its test fail; restoring the delete-on-open, 0644 creation or skipping the mode copy makes the hidden-file and permission tests fail. Full package run 2026-12-05: `✔ Test run with 57 tests in 4 suites passed`. |
| HTTP execution (HTTP-01/02/05 partial, RESP-01 partial, SEC-04 partial) | Implemented and tested | [ADR 0003](adr/0003-http-transport.md). `HTTPExecutorTests` (28 tests) against a loopback capture server: query encoding, header rules, bodies, redirects (same-origin and cross-origin, 303, loop limit, cookies), 401 challenges, cancel, timeout, refused connection, self-signed TLS, the 32 MiB limit, no cache, metrics, reason phrases. `JSONFormatterTests`. |
| CLI `tavo send` | Implemented and tested | `SendCommandTests` runs the built binary as a subprocess. It checks that the CLI sends the same request as `HTTPExecutor` and checks exit codes 0/1/2/3, including truncation. Manual run against a loopback echo server: exit 0, sent headers recorded in ADR 0003. |
| App (APP-01 partial, RESP-01 partial) | Sources compile; model-level journey tested; UI not exercised interactively | **Compile:** `swiftc` with `-default-isolation MainActor -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances` against the package build gives no errors or warnings. **Launch:** an ad-hoc-signed bundle starts with fresh state, shows a usable scratch request (screenshot inspected), and `lsof -nP -i -a -p <pid>` shows no sockets after 3 s idle. **Tests:** `AppTests/` ran in a throwaway SwiftPM harness (library `Tavo` = `App/` minus `@main`, same isolation settings). Latest run (2026-12-05): 17 tests, 15 passed, 2 skipped because they must be hosted in Tavo.app. They cover compose → send → save → relaunch → reopen → send again; a failed send keeping the previous response separate; stale marking; cancel; credentials; conflict and Save as Copy; restoring moved and deleted collections; URL field ⇄ rows; a rename made while a save is pending is kept; removing a collection cancels its running request; credential header values (Authorization, Proxy-Authorization, Cookie, Set-Cookie, API keys) are masked until revealed in both header tables. Mutation check: reverting the canonical-path fix, the `didSave` id fix, the pending-rename fix, the cancel-on-remove or the masking makes its test fail. |
| ATS / TLS in the app | Verified with probe bundles, not yet in Tavo.app | Probe bundles with and without `App/Info.plist` (table in ADR 0003): a named host over http works only with `NSAllowsArbitraryLoads` (-1022 without it); `localhost` and IP literals work either way; self-signed https fails with -1202 either way. |
| Privacy (PRIV-01/02) | Idle launch only | No sockets while idle. Startup was not observed with a process-aware network monitor, and editing, saving and quitting were not observed. |
| Distribution | Undecided | — |

Commands, run from the repository root:

```sh
D=/Library/Developer/CommandLineTools/Library/Developer
(cd TavoKit && swift test -Xswiftc -F -Xswiftc $D/Frameworks -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib)
# → ✔ Test run with 55 tests in 4 suites passed after 0.738 seconds.
(cd TavoKit && swift build -c release --product tavo && lipo -archs .build/release/tavo && .build/release/tavo --version)
# → arm64, 0.1.0
```

The app compile script and the test harness were throwaway and are not kept in the repository; with Xcode they are replaced by `xcodebuild … test` (ADR 0001).

## Not verified, or blocked

- **Xcode (blocked: not installed):** the project opening, building and running its tests; hosted `AppTests`, including the two ATS/TLS tests inside Tavo.app; `lipo -archs` on Tavo.app.
- **UI tests:** the XCUITest first-launch journey is **not written**; it needs Xcode to write and run reliably.
- **Interactive UI:** clicking through send, save and relaunch; keyboard-only use; VoiceOver labels and announcements; light and dark mode. UI scripting is disabled on this Mac, and enabling it changes a security setting, so this is an owner step.
- **Golden file format on macOS 15:** the `JSONEncoder` output has only been checked on 26.5.
- **Performance:** 10k-request collections and large responses beyond the 32 MiB limit test.

## Known limitations in Milestone 1 (sequenced, not cut)

- **Query rows:** `?flag` is sent as `?flag=`.
- **Repeated headers:** request headers can't be repeated on the wire; response headers arrive merged.
- **`Expect: 100-continue`:** delay not investigated.
- **External changes:** without file watching (M2), they are found only when saving, and the race described in ADR 0002 remains. After Save as Copy, the original's sidebar entry shows what Tavo last read until the collection is reopened.
- **Quitting with unsaved requests:** Tavo asks for confirmation; draft and tab restoration is M2.
- **Credentials:** detection is a name heuristic; the Keychain is M2.
- **Bundle id:** `dev.tavo.Tavo` is a placeholder for the owner to confirm before M2.
