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

## Milestone 2 (2026-12-05): collections, environments and variables

Status: implemented. Package, CLI and app model are tested; the app UI has been launched but not exercised interactively. Decisions: [ADR 0004](adr/0004-variables-secrets-and-local-state.md) (variables, secrets, local state) and [ADR 0005](adr/0005-watching-recovery-and-sessions.md) (watching, journal, sessions). Owner-approved deviations: the active environment is per collection, unresolved variables block Send, and `{{…}}` in saved M1 requests is now interpreted.

| Area | Status | Evidence |
|---|---|---|
| Resolver (VAR-01, VAR-02, VAR-05, VAR-06) | Implemented and tested | `VariableResolutionTests`: precedence and overrides, empty, disabled and duplicate bindings, each problem kind, nesting, cycles, limits, escapes, dynamic values. `RequestResolutionTests` (9) against the capture server: URL, path and query encoding with no double encoding, CR/LF rejection, JSON escaping, raw text, preview equal to the captured request, and redaction of every encoded form. |
| Environments and Keychain (VAR-03, VAR-04, VAR-08, SEC-01) | Implemented and tested | `EnvironmentStorageTests`: golden environment file, a secret with a value is read-only, credential prompts, `Bearer {{token}}` accepted. `VariableWorkflowTests` (13, app model): environment frozen per send, one dynamic value per send, unresolved and missing-secret blocking, mark secret (success, forced Keychain failure, file conflict that removes the new Keychain item), local values never written to shared files, duplicate without and with secret values, delete impact, import duplicates, Store as Secrets end to end, confirm before sending. `KeychainIntegrationTests` (opt-in, real login keychain, unique service): 2 passed with `TAVO_KEYCHAIN_TESTS=1`, and no `Tavo-Test` items were left. Spike: the login keychain works from the unsigned runner without a prompt; the data-protection keychain fails with -34018. |
| Storage, watching, recovery (STORE-02, STORE-04, APP-03) | Implemented and tested | `CollectionOperationsTests`: a crash after every step of 7 operations is undone exactly before the last step and kept after it; external edits after a crash are left and reported; a pre-check conflict writes nothing; the journal holds no contents and is 0600. `EnvironmentStorageTests`: a stale base is refused after reload, own writes don't count as changes, Git-checkout-like batch, an emptied file is reported. `LocalStateTests`: the watcher sees changes and a moved root. `ExternalChangeTests` (5, app): clean reload versus conflict, Keep Mine still refused, a deleted file keeps its tab and is saved back into its folder, the watcher picks up an edit, a sidebar rename keeps the draft, a move keeps the tab, deleting a folder closes tabs and cancels requests. |
| Tabs and session (APP-04, APP-05) | Model implemented and tested | `SessionTests` (6): relaunch restores windows, tabs, preview flags, selection, inspector, drafts and scratch requests with no request sent; typed credentials are never written to `session.json` (0600); a draft whose file changed while Tavo was closed opens as a conflict and Replace works; Relink keeps secrets and a separate copy doesn't; M1 `UserDefaults` collections are migrated; preview-tab and close rules. |
| CLI (`tavo send --env/--var/--secret-from-env`) | Implemented and tested | `SendCommandTests` (10): same resolution as the app, unresolved → exit 2 with nothing sent, `--env` errors → exit 2, secrets sent but never printed (also in a warning that quotes the sent header). |
| Privacy (PRIV-01/02) | Idle launch only | Throwaway ad-hoc-signed bundle (arm64) launched against a seeded private support directory: `lsof -nP -i -a -p <pid>` showed no sockets at 2, 4 and 6 s or after about 1 min; empty log. Repository scan: no real-looking credentials; fixtures use loopback and reserved `.test`/`.invalid` hosts only. |

Mutation checks; each was applied, its tests failed, and the code was restored:
- ignoring the editor's base fingerprint;
- swapping collection over environment precedence;
- disabling redaction (in the resolver tests and the CLI);
- skipping journal undo (this exposed a weak crash-matrix assertion, which was fixed);
- skipping the Keychain rollback;
- keeping typed credentials in the session;
- not writing the session;
- not freezing dynamic values;
- a clean editor not taking external changes;
- re-saving a deleted file at the top level.

Commands, run 2026-12-05:

```sh
D=/Library/Developer/CommandLineTools/Library/Developer
(cd TavoKit && swift test -Xswiftc -F -Xswiftc $D/Frameworks -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib)
# → ✔ Test run with 108 tests in 10 suites passed (106 ran, 2 opt-in Keychain tests skipped); three consecutive runs.
(cd TavoKit && TAVO_KEYCHAIN_TESTS=1 swift test --filter Keychain <same flags>)   # → 2 passed
(cd TavoKit && swift build -c release --product tavo && lipo -archs .build/release/tavo)   # → arm64
```

The app sources were compiled in the throwaway SwiftPM harness, as in M1, with the app's isolation settings: no errors or warnings. The harness test target now matches Xcode (approachable concurrency, not MainActor by default). `AppTests` ran there: 41 tests, 39 passed and 2 skipped (hosted ATS tests), three consecutive runs.

## Not verified, or blocked

- **Xcode (blocked: not installed):** the project opening, building and running its tests; hosted `AppTests`, including the two ATS/TLS tests inside Tavo.app; `lipo -archs` on Tavo.app.
- **UI tests:** the XCUITest first-launch journey is **not written**; it needs Xcode to write and run reliably.
- **Interactive UI:** clicking through send, save and relaunch; keyboard-only use; VoiceOver labels and announcements; light and dark mode. UI scripting is disabled on this Mac, and enabling it changes a security setting, so this is an owner step.
- **Golden file format on macOS 15:** the `JSONEncoder` output has only been checked on 26.5.
- **Performance:** 10k-request collections and large responses beyond the 32 MiB limit test. The M2 rescan on each change is O(files).
- **M2 interactive UI:** environment menu, Variables inspector, template fields (underline, tooltip, `{{` completion, popover, Create Variable from Selection), tab bar, banners, dialogs, drag and drop, keyboard-only use and VoiceOver. These have not been used. Window captures were refused, because Screen Recording isn't granted, so the launched UI was not seen either. Owner checklist: switch environments during a slow send; create a missing variable from a field; mark a value secret; edit a request in another editor while it is open, with and without unsaved changes; `git checkout` while Tavo is open; force-quit during a drag-and-drop move; quit with a typed token and relaunch.
- **Keychain across binaries:** whether the CLI or a re-signed app build gets an access prompt for items another binary created, and how a read behaves without a GUI session.
- **Multiple windows:** restoring several windows, and windows reopened by macOS state restoration.

## Known limitations in Milestone 1 (sequenced, not cut)

- **Query rows:** `?flag` is sent as `?flag=`.
- **Repeated headers:** request headers can't be repeated on the wire; response headers arrive merged.
- **`Expect: 100-continue`:** delay not investigated.
- **External changes:** watched since M2. The race with an uncoordinated writer between Tavo's check and its rename remains (ADR 0002, ADR 0005).
- **Credentials:** detection is a name heuristic; bodies are not scanned, in saves or in the session.
- **Bundle id:** `dev.tavo.Tavo` is a placeholder for the owner to confirm before M2.

## Response and variables refinement (2026-12-05)

RESP-01 / APP-01 / VAR-01 (partial): the native response pane now provides UTF-8 body copying, optional line wrapping, JSON token colors for formatted JSON and shortcut hints before a send. The inspector offers quieter empty states and focuses the name of a newly added variable. Existing partial/stale response indicators remain in place.

Verification on the machine above: `swiftc -target arm64-apple-macosx15.0 -module-cache-path /tmp/tavo-ui-cache-1205 -default-isolation MainActor -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances -I TavoKit/.build/arm64-apple-macosx/debug/Modules App/*.swift App/Views/*.swift TavoKit/.build/arm64-apple-macosx/debug/TavoKit.build/*.swift.o -o /tmp/tavo-refined-final` passed; `lipo -archs /tmp/tavo-refined-final` reported arm64. A standalone compiled assertion of JSON token categories, escapes and number formats passed. `git diff --check` passed. An ad-hoc-signed local bundle was launched and System Events reported its process. The added `ResponsePreviewTests` have not been run in the hosted app test target: Xcode is unavailable. The native UI, wrapping, clipboard, VoiceOver and light/dark syntax contrast have not been interactively verified. A SwiftPM build using an old temporary scratch directory failed due to conflicting `/tmp` and `/private/tmp` module cache paths; the successful app compile used a fresh cache.

## Sidebar creation menu (2026-12-05)

APP-01 / APP-02: the sidebar now has a persistent New menu for a scratch request, creating a collection, or opening an existing collection. It calls the existing native panels and collection operations; opening a collection selects its first request as the File menu does. The previous toolbar New Request button was removed; the keyboard and File menu commands remain.

Verification: the arm64 app compiled using the same `swiftc` command documented in the response refinement above, with output `/tmp/tavo-sidebar`; `lipo -archs /tmp/tavo-sidebar` reported arm64. `swift test --filter CollectionStoreTests -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib` from `TavoKit` passed 20 tests. `git diff --check` passed. The ad-hoc bundle was reopened and System Events reported the Tavo process. The sidebar menu and its keyboard/VoiceOver interaction have not been tested interactively; Xcode and hosted UI tests remain unavailable.

## Collection creation dialog (2026-12-05)

APP-01 / APP-02 / STORE-01: the shared creation sheet defaults to Documents/Tavo/Collections, displays the location, validates names, and offers an Advanced folder chooser and optional Finder tags. The same sheet is used by the sidebar and Save Request. A collision fails without overwriting; if opening a successfully created folder or applying tags fails, the message distinguishes it from failed creation. ADR 0006 records the default and remaining sandbox question.

Verification: the app compiled for `arm64-apple-macosx15.0` with the `swiftc` command recorded above, output `/tmp/tavo-collection-dialog`; `lipo -archs` reported arm64 and `git diff --check` passed. Three `CollectionDestinationTests` passed in an isolated SwiftPM harness containing the destination helper extracted from the application source: name/path validation, idempotent default parent preparation preserving existing files, and Finder tag write/read on a temporary folder. The hosted app target and interactive behavior are not verified: Xcode is unavailable. An ad-hoc bundle was prepared at `/tmp/Tavo-Collections.app`; the existing app's quit request returned user-canceled while the old dialog was open, so it was not replaced or relaunched.

## Collection sidebar actions (2026-12-05)

APP-02 / APP-03: collection roots are expandable sidebar rows with a visible add menu and context actions to create a request or folder. Empty collections offer Add Request, and folder context menus also create requests. New requests are saved immediately in the chosen collection/folder and opened in a pinned tab; errors leave the current selection intact. Folder and collection expansion is updated when creating inside them.

Verification on the machine above: the native app compiled with the arm64 `swiftc` command documented earlier, output `/tmp/tavo-sidebar-collections`; `lipo -archs` returned arm64. Two `CollectionRequestCreationTests` passed in a throwaway SwiftPM harness containing copies of the app and TavoKit sources (with `@main` removed for library testing): root and nested creation, distinct files, reopening, and missing-folder error. `git diff --check` passed. The ad-hoc app was reopened and System Events reported Tavo. The sidebar's mouse, keyboard, VoiceOver and visual behavior has not been tested interactively; Xcode remains unavailable.

## Request and response layout refinement (2026-12-05)

APP-01 / RESP-01: the sidebar uses more compact request rows and a visible collection add control; the method and URL have a clearer separator and a shorter placeholder. The response pane has a persistent title, visible resize grip and centered, compact empty state. Empty parameter/header guidance is aligned with its add action. Existing response, error, stale and send behavior remains in place.

Verification: arm64 app compiled with the `swiftc` command documented above, output `/tmp/tavo-layout-polish`; `lipo -archs` reported arm64. Four tests in the throwaway SwiftPM app harness passed (response preview and JSON token cases; collection request creation and missing-folder handling). `git diff --check` passed. The ad-hoc app was reopened; screen capture and interactive visual, keyboard, VoiceOver, light/dark and Increase Contrast checks remain unverified on this machine.

### Compact variables inspector (VAR-02, VAR-04, VAR-05)

The inspector now uses inline name/value rows and section add buttons, with the toolbar as the environment selector. The row context menu retains secret handling, description, local overrides and deletion; deletion asks for confirmation. Empty new rows stay in the view until a valid name is submitted or focus leaves the field. Existing credential prompts and Keychain handling remain in the model.

Verification on 2026-12-05: the native app compiled for arm64 with the `swiftc` command above, output `/tmp/tavo-variable-ui`. `swift test --filter VariableResolutionTests` with the framework and rpath flags above passed 14 tests after running outside the sandbox (the sandbox could not write the Swift module cache). `git diff --check` passed. Xcode is unavailable; interactive creation, focus, context menus, confirmation, dark appearance and VoiceOver have not been verified. The resolver tests do not exercise the inspector.

Follow-up: the delete button is always visible and keyboard-accessible in each variable row, including when the native text-field context menu is open separately. Compiled for arm64 with the `swiftc` command above to `/tmp/tavo-variable-delete`; an ad-hoc-signed bundle was prepared at `/tmp/Tavo-Variables.app`. `git diff --check` passed. Interactive behavior and contrast remain unverified; the running app was not replaced.

### Collection and environment hierarchy (VAR-02, VAR-04, VAR-08)

The Variables inspector identifies the current collection and indents its active environment and collection variables beneath it. The environment header names the active environment, distinguishes a missing selection, and the creation action names its owning collection. Global variables remain separate; storage and selection semantics are unchanged.

Verification on 2026-12-05: the native app compiled for arm64 with the `swiftc` command above to `/tmp/tavo-collection-environments`; an ad-hoc-signed bundle was prepared at `/tmp/Tavo-Collection-Environments.app`. `git diff --check` passed. All running Tavo instances were closed. Interactive layout, keyboard and VoiceOver checks remain unverified because the app was left closed as requested; Xcode is unavailable. No model behavior was changed.

Follow-up: the plus beside the collection name creates an environment for that collection; each variable scope now has a labeled Add Variable button. The existing inline draft focus and model persistence remain in use. On 2026-12-05 the app compiled for arm64 with the `swiftc` command above to `/tmp/tavo-add-variables`, and an ad-hoc-signed `/tmp/Tavo-Add-Variables.app` was prepared; `git diff --check` passed. No UI tests were run, and the new layout, focus behavior and VoiceOver remain unverified interactively. The existing running app was not replaced.

### All environments in the variables inspector (VAR-02, VAR-04, VAR-08)

The inspector now shows an editable section for every environment of the collection regardless of toolbar selection, marks the active environment, and starts imports from each section in that environment. Global variables are collapsed by default and can be expanded. Changing the toolbar selection does not reset an environment's draft. The toolbar selection and send resolution behavior are unchanged.

Verification on 2026-12-05: arm64 app compile with the `swiftc` command above succeeded to `/tmp/tavo-environments-visible`; an ad-hoc-signed bundle is at `/tmp/Tavo-All-Environments.app`. `swift test --filter EnvironmentStorageTests` with the framework and rpath flags above passed 11 tests, including a new test that edits HOST in QA while preserving Dev and Prod. The first sandboxed test attempt failed because Swift could not write its module cache; the successful run had access to the cache. `git diff --check` passed. These tests do not exercise the SwiftUI inspector; interactive layout, editing, focus and VoiceOver remain unverified. Xcode is unavailable.

### Quieter variables inspector (VAR-02, VAR-04, VAR-05, VAR-08)

Owner request: remove repetition from the Variables inspector, keeping every function and the grouping by environment.
- **Removed:**
  - the "In This Request" block and its Edit in Variables link (the popover of a clicked reference keeps the link);
  - the "Active" badge and the "Environment:" prefix;
  - the enable checkbox;
  - the three labeled Add Variable buttons.
- **In their place:**
  - rows the request reads carry a dot (filled for the value sent, hollow otherwise, with a tooltip saying why);
  - undefined references keep a "Not Defined" list with Create Variable;
  - Enable/Disable moved to the row's ⋯ menu and context menu, and a disabled row is dimmed;
  - ⋯ and delete appear on hover or keyboard focus;
  - every section has the same collapsible title with a small +;
  - only the selected environment is open, the others are grouped in one collapsed line that a filter opens;
  - empty sections say "No Variables".

Verification on 2026-12-05:
- **Build:** the app compiled for arm64 with the `swiftc` command above, with no errors or warnings.
- **App tests:** in the throwaway SwiftPM harness, `AppTests` passed (51 tests, including 3 new `VariableUsageTests` for the markers and the undefined list). Mutation check: inverting the "value sent" comparison makes them fail.
- **Package tests:** `swift test` in `TavoKit` passed 109 tests.
- **Whitespace:** `git diff --check` passed.
- **Screenshots:** an ad-hoc bundle was launched against an isolated support directory and a fixture collection: prod and qa both define HOST, qa has a disabled DEBUG, Collection Variables is empty. Before and after screenshots were inspected, plus prod selected, No Environment, and an undefined reference. A throwaway build that forces the hover controls visible and the other environments open was used to check alignment.
- **Not verified:** hover, clicking, adding, disabling, re-enabling and deleting through the UI, keyboard-only navigation, and VoiceOver. Event posting needs an Accessibility permission this session did not have. Xcode is unavailable.
