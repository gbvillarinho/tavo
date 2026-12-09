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
  - every environment of the collection has its own open section, in collection order (an intermediate version grouped the unselected ones in one collapsed line; the owner preferred showing them all);
  - empty sections say "No Variables".

Verification on 2026-12-05:
- **Build:** the app compiled for arm64 with the `swiftc` command above, with no errors or warnings.
- **App tests:** in the throwaway SwiftPM harness, `AppTests` passed (51 tests, including 3 new `VariableUsageTests` for the markers and the undefined list). Mutation check: inverting the "value sent" comparison makes them fail.
- **Package tests:** `swift test` in `TavoKit` passed 109 tests.
- **Whitespace:** `git diff --check` passed.
- **Screenshots:** an ad-hoc bundle was launched against an isolated support directory and a fixture collection: prod and qa both define HOST, qa has a disabled DEBUG, Collection Variables is empty. Before and after screenshots were inspected, plus prod selected, No Environment, and an undefined reference. A throwaway build that forces the hover controls visible and the other environments open was used to check alignment.
- **Not verified:** hover, clicking, adding, disabling, re-enabling and deleting through the UI, keyboard-only navigation, and VoiceOver. Event posting needs an Accessibility permission this session did not have. Xcode is unavailable.

### Quieter request bar and rows (HTTP-01, APP-01; visual only)

Owner request, from a screenshot of the request bar with an empty Params tab: restyle it without changing behavior.
- **Send** is the only filled accent control; it and Cancel share the URL field's 28 pt height and 6 pt corner radius (`RequestBar` and `RequestBarButtonStyle` in `Style.swift`). Hovering an enabled Send shows ⌘↩ beside its title; the tooltip stays.
- **Method** area is as wide as the method name (the minimum width that left a gap before the divider is gone), so the URL moves a little when the method changes.
- **Params/Headers/Body** are text tabs on a hairline; the selected one is primary text with a 2 pt underline. A count of rows that will be sent (enabled, not blank) follows the title in the secondary size ("Headers 2"); VoiceOver reads it as the tab's value and the selected tab carries the selected trait.
- **Rows:** the empty-state title, subtitle and Add button are gone. A blank row with Key and Value placeholders always follows the last row (and is all there is when there are none); typing in it appends a real row with the same identity, so focus stays in the field, and a new blank row appears below. Headers use the same list.
- **Alignment and type:** rows, column titles and tabs start at the URL bar's left edge (the plain list's 8 pt inset is undone, checkboxes are leading-aligned). The area uses two sizes: 13 pt and 11 pt (`RequestBar.secondaryFont`) for column titles, counts, the shortcut hint and the body warning.
- **URL placeholder:** "Enter URL or paste text".
- **Keyboard (fixes an existing gap):** AppKit's key view loop stopped at the rows' table and never entered it, so rows could not be reached without a mouse. Tab and Shift-Tab in a single-line field now move through the table's fields in row order and leave it after the last one; with Full Keyboard Access, tabbing onto the table from the section tabs lands on its first field (last, with Shift-Tab). Clicking the table's background does not move focus.

Verification on 2026-12-05:
- **Build:** `make build`, no errors or warnings.
- **Tests:** `make test`: TavoKit 109 tests passed, app 51 tests passed. No new automated test: the changes are view-level, and the row/URL contract (`setDisplayURL`, `displayURL`) is unchanged and covered by `URLFieldTests`.
- **Lint:** the project has no lint configuration. `swift format lint` with its default configuration reports mostly indentation (it expects 2 spaces), before and after, so it was not used as a gate.
- **In the running app** (dev bundle on an isolated support directory, driven through the Accessibility API and posted key events, local echo server on 127.0.0.1:8765): before and after screenshots of the empty Params tab and of filled Params/Headers in Dark Mode, plus Headers and Body in Light Mode; changed the method (PUT, DELETE, GET); a URL with a query string filled the Params rows and the count; typed new rows into the blank row of Params and Headers with focus kept; removed a row; switched tabs by click and by Space with Full Keyboard Access; sent with the button, ⌘↩ and Return in the URL, and the server received the query and both headers; Tab/Shift-Tab traversal with Full Keyboard Access off and on (it was turned on only for the test and then removed); hover hint on Send; focus rings on Send and on a tab.
- **Not verified:** VoiceOver speech, Increase Contrast, drag-to-reorder rows (unchanged code, not exercised), Cancel's look during a slow request, and an actual 13-inch display. Xcode is unavailable.
- **Seen, not changed:** after a relaunch, the value of a query row named `author` was dropped as a credential ("These credential values were not kept…"), apparently because the name contains "auth". This happens in the previous build as well.

### Environments and Variables sheet (VAR-02, VAR-04, VAR-05, VAR-08; ADR 0007)

Owner request: replace the Variables inspector with a larger, global manager of environments and variables in a sheet, with its own collection selector, that disables the toolbar's environment menu while it is open.
- **Sheet** (`VariablesManager.swift`, renamed from `VariablesInspector.swift`): a collection menu and a filter at the top; on the left the collection's environments (the toolbar's choice has a check; + below the list creates one; drag or the menu reorders), then Collection Variables and Global, each with a count; on the right the chosen scope's variables in Name and Value columns ending in a blank row that becomes a variable, under a title saying when it is sent and where it is kept, with Import… and the environment's ⋯ menu (Import, Confirm before sending, Rename, Duplicate, Move, Delete). 960 × 640 pt. Done closes it; edits are written as before, on submit or focus loss. Opened from the toolbar's curly-braces button, View ▸ Environments and Variables… (⌥⌘0, disabled while it is open), the environment menu's Manage Environments…, a reference's Manage Variables… (on the scope that supplies it) and the blocked-send banner. Not restored at launch; old `session.json` files with `showsInspector` still load.
- **Removed:** the inspector, its "Not Defined" list and collapsible sections; undefined references remain visible through the red underline, the popover and the blocked-send banner.
- **Reference popover:** a plain-text value is edited in place and written where it comes from (`AppModel.editableSource`/`setValue`: the selected environment, the collection, Global, or this Mac's override). Return or clicking elsewhere saves; Escape while editing restores the value, and Escape otherwise closes the popover. The popover no longer focuses its field when it opens.
- **Prompts in the sheet:** questions and notices about variables (Keychain or plain text, conflicts, errors) were presented by the window, which can't present while a sheet is up; they now appear on the sheet while it is open.
- **Keyboard:** variable rows are in a stack rather than a List, so Tab goes from the filter to the scope list, then through every name and value field to the blank row; Return keeps focus in the field.
- **Fixed while testing (existing):** Return in a row both submitted and ended editing, so the same edit was written twice and the second write was refused as a change made outside Tavo. A row (and the popover) now skips a write identical to one in progress.

Verification on 2026-12-05:
- **Build:** the app compiles with no errors or warnings (changed files recompiled).
- **Tests:** `make test`: TavoKit 109 passed, app 54 passed. New `ReferenceEditingTests`: an edit from a reference is written to the selected environment that supplies it (and the next send uses it) without touching the shadowed collection value or the other environment; this Mac's override is edited instead of the shared value; secrets and undefined names are not edited in place. `SessionTests` no longer expects the inspector to be restored (contract change). Two earlier `make test` runs hung in TavoKit's HTTP/CLI/watcher tests with no CPU use; the same tests pass alone and the full suite passed three times afterwards. Not investigated further; a concurrent `make clean`/`make run` in another terminal is a possible cause.
- **In the running app** (a copy of the dev bundle on an isolated support directory with two fixture collections, driven through the Accessibility API and posted events): before (inspector) and after screenshots in Dark Mode, after in Light Mode; the toolbar's environment menu does not open while the sheet is open; ⌥⌘0 and the toolbar button open it; a variable typed into the blank row (Tab, then Return) is written once to the right environment file with focus kept; editing an existing value with Return; a credential-like name brings the Keychain question over the sheet, and Cancel writes nothing more; delete variable with confirmation; switching environments, Collection Variables and Global, with usage dots and tooltips; new environment (it becomes the toolbar's selection, as before), rename, and the delete confirmation (cancelled); Import from the sheet into the scope being viewed; filter; Escape closes the sheet; switching collection in the sheet shows the other collection's environments and writes there; the popover's four cases (open and Escape, edit and Escape, edit and Return, edit and click elsewhere) against `collection.json`; Manage Variables… opens the sheet on Collection Variables; with two windows the sheet blocks only its own.
- **Not verified:** VoiceOver speech, Full Keyboard Access on the sheet's buttons, Increase Contrast, drag-to-reorder of environments, Duplicate and Confirm before sending from the sheet (existing model code), deleting an environment for real (not sent to the Trash), Keychain-backed secrets in the sheet, and a small screen (the sheet's minimum is 960 × 560 pt).
- **Seen, not changed:** when a value that looks like a credential is cancelled at the Keychain question, the row keeps showing the typed value although nothing was written (same in the inspector before).

Follow-up: a sidebar collection's context menu has Edit Variables…, which opens the Environments and Variables sheet on that collection (disabled, like Rename Collection…, when the collection could not be read). Verification on 2026-12-05: `make build` compiled with no errors or warnings. Not verified in the running app: the menu item and the sheet opening on the clicked collection rather than the window's request.

Follow-up: in the Environments and Variables sheet, an empty Environments section shows a New Environment… button instead of "No environments yet", since the + below the list is far from it; the + stays for lists that have environments. Verification on 2026-12-05: `make build` compiled with no errors or warnings. Not verified in the running app: the button's look in the sidebar list, that clicking it opens the New Environment alert, and keyboard/VoiceOver reach of the in-list button (the + below remains the keyboard path).

### Empty request area (APP-01, APP-04)

When no tab is selected, the detail area offers New Request, Open Collection and, when available, Reopen Closed Tab, with the existing keyboard shortcuts. First launch still opens a scratch request. Only implemented actions are shown.

Verification on 2026-12-05: `make build` succeeded; `make test` passed 109 TavoKit and 54 app tests (the Keychain and hosted transport suites were skipped); `git diff --check` passed. The first sandboxed build failed because the Swift module cache was inaccessible; the successful build and tests had access to it. The new view's appearance, keyboard navigation and VoiceOver have not been checked in the running app.

### Remove scratch requests (APP-01, APP-04)

Scratch requests have a Delete Scratch Request context-menu action. Edited requests require confirmation; deletion closes the request in all windows and cancels its execution. A restored empty window remains empty, and restoring a session no longer creates an unrelated blank scratch request. A new window still starts with a scratch request.

Verification on 2026-12-05: `make build` succeeded; `make test` passed 109 TavoKit and 55 app tests, including deletion across windows and relaunch (Keychain and hosted transport suites skipped). An initial test run exposed tests depending on the old model initialization; they now create their own scratch requests. The build reported an unhandled `Assets.xcassets` warning from the development SwiftPM harness. The context menu and confirmation have not been exercised in the running app.

### Variable manager saves (VAR-02, VAR-04, VAR-05)

Done commits visible rows and waits for their queued writes before dismissing; invalid names and failed or confirmation-dependent saves keep the sheet open. Row writes are serialized and apply changed fields to the latest scope. This addresses closing while a field is still focused and overlapping writes from rapid name/value edits.

Verification on 2026-12-05: `make build` succeeded; the targeted `swift test --filter VariableSaveQueueTests` in `build/dev` with the Swift Testing framework and rpath flags from `scripts/dev.sh` passed two tests (write order, waiting, failure and retry). `make test` passed 109 TavoKit tests, but its app test output reported failures in four `BodyEditorTypingTests` from other in-progress editor changes and stopped before a final test summary, despite exit status 0. The variable manager's focus, Done, validation and confirmation paths have not been tested interactively.

### Request bar sizing (HTTP-01, APP-01)

The method and URL field and Send/Cancel now share a 36 pt height. The method menu has a stable width sized for standard methods, with a trailing chevron; long custom methods can truncate visually but remain available through its tooltip and accessibility value.

Verification on 2026-12-05: `make build` succeeded. `swift test --filter URLFieldTests` in `build/dev`, with the Swift Testing framework and rpath flags from `scripts/dev.sh`, passed four tests. No new tests were added for this visual-only change. The menu, alignment, focus and Light/Dark appearance were not checked in the running app.

App icon and brand (2026-12-05): the owner chose the "Round trip" logo from an exploration canvas. `scripts/make-icon.swift` renders the icon with Core Graphics into `App/Assets.xcassets/AppIcon.appiconset` (16–1024 px); the Xcode app target sets `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon`, and `scripts/dev.sh build` makes `AppIcon.icns` with `iconutil` and sets `CFBundleIconFile`. Source SVGs and the wordmark spec are in `docs/design/brand/` and `docs/design/design-system.md`. Verification: the 1024, 256 and 64 px renders were inspected as images; `make build` succeeded and the bundle contains `Contents/Resources/AppIcon.icns` (extracted back to a 1024 px PNG with `sips`) with `CFBundleIconFile = AppIcon`. Not verified: the Xcode build (Xcode is not installed), the icon in the Dock and Finder of the running dev app, and the SVGs against the PNGs side by side.

Body editor and response body in Vesper (2026-12-05): the body editor and the response body use the Vesper colors; the body editor colors JSON as you type and has typing aids (`CodeEditing`: closing pairs, typing over, empty-pair delete, indentation on Return, Tab / Shift-Tab). `JSONToken` now stops a key at its quote and reports brackets, booleans and `null` separately (`ResponsePreviewTests` updated for that contract change). `scripts/dev.sh` no longer mirrors `Assets.xcassets` into the SwiftPM package, which had warned about an unhandled file. Verification: `make build` with no errors or warnings; `make test`: TavoKit 109 passed, app 63 passed, including the new `CodeEditingTests` (pairs, skip-over, wrapping, dedent on a closer, Return, Backspace, Tab/Shift-Tab). The new app icon was seen in the Dock. Not verified in the running app: typing in the body editor, its colors and caret, the response body's look, Undo after an automatic edit, input methods with marked text, VoiceOver, and how the dark editor looks in Light Mode.

Body editor fixes (2026-12-05), from typing in the app on the Brazilian – Pro layout. Fixed: (1) brackets and quotes closed themselves only at the end of the text, never before a line break: in a Swift string literal "\r\n" is one Character, so the "closes before" set built from a string missed "\n" (now listed one by one); (2) the editor jumped down when the first character was typed in a GET body, because the "URLSession can't send a body" warning appeared above it (now in the picker row); (3) a dead-key quote (`"` on Brazilian and US International layouts arrives composed with the next key, as `"`, `"n` …) was treated as plain text, so it never paired or typed over a closer (it is now typed character by character through the same aids; composed letters such as ä are left to the input method); (4) the editor no longer recolors or replaces its text while an accent is being composed; (5) a stray or unfinished quote recolored every later line, since JSON strings were matched across line breaks (they now end at the line, as in JSON). New `BodyEditorTypingTests` host the real body field in a window, bound as `BodyEditor` binds it, and type through `insertText`/`insertNewline`/`deleteBackward`/`setMarkedText` with SwiftUI updating between keystrokes; with the old "closes before" set, 4 expectations failed (unit and typing tests). Verification: `make build` with no errors or warnings; app tests 72 passed; TavoKit 109 passed (one earlier `make test` hung in TavoKit's HTTP/CLI/watcher tests, the intermittent hang noted above; rerun alone, it passed). In a separate copy of the app on a scratch data folder, driven by key events posted to its process with the Brazilian – Pro layout: `{` Return `"name"` `: 1` produced the object with the closer typed over; `"` Space produced `"|"` and `x` `"` Space typed over to `"x"|`; colors checked in window-only screenshots. Not verified: Undo after an automatic edit in the app, VoiceOver, Light Mode.

Code editor surface (2026-12-05), after the owner found the body editor terminal-like (a pending dead-key quote showed as a yellow block) and asked for something like Postman's editor. The body editor and the response body now follow the app's appearance, with line numbers (`LineNumberRuler`), and the body editor shades the cursor's line, highlights the matching bracket (`CodeEditing.matchingBrackets`, skipping brackets in strings) and underlines pending composed text. The ruler sets `clipsToBounds`: without it, on macOS 14 and later its background fill covered the text. New tests: bracket matching and line counting in `CodeEditingTests`. Verification: `make build` with no errors or warnings; `make test`: TavoKit 109 passed, app 74 passed. In a separate copy of the app on a scratch data folder, driven through the accessibility API and key events posted to its process: typed JSON shows colored with line numbers and the current line shaded; the cursor after `[` highlights it and its `]`; Shift-quote on Brazilian – Pro shows the pending quote underlined with a thin caret; a response from a local `python3 -m http.server` on 127.0.0.1 shows with line numbers and colors (window-only screenshots, Dark Mode). Not verified: Light Mode, VoiceOver, scrolling performance of the gutter on very large responses.

Request screen spacing and alignment pass (2026-12-05), at the owner's request (one horizontal axis, a calmer tab bar, one pattern for section switches, accent only on Send). One margin, `RequestBar.margin` (16 pt), for the window tabs, URL bar, section tabs, rows, code surfaces and the response. The toolbar no longer shows the request's title and Edited subtitle, which repeated the selected tab just below it and sat off that axis; the window keeps its title for the Window menu. On macOS 26 a `ToolbarSpacer` keeps the environment menu at the trailing edge (without a title the toolbar moves the actions to the leading edge); before macOS 26 the title stays, as before. Window tabs are 36 pt high, with inset dividers, 8 pt between the title and the 16 pt edited-dot/close slot, and New Tab in a contained button. Request (Params, Headers, Body) and response (Body, Headers, Timeline) sections share `SectionTabBar`; the response's Pretty/Raw, Wrap and Copy sit on its line as neutral controls (`QuietPicker`, `QuietButtonStyle`) instead of the native segmented control, which filled the selection with the accent. The status line shows the code as a soft-tinted badge and the duration, size, protocol and environment between short rules, the environment with the toolbar menu's name and symbol ("No Environment" everywhere). Sidebar rows: selection about 9 pt from the edges, text 12 pt inside it; the Collections title and Scratch header start on the row text, the New button ends on the selection's edge. Verification: `make build` with no errors; `make test`: TavoKit 109 passed, app 74 passed. In a separate copy of the app on a scratch data folder, window-only screenshots in Dark Mode before and after, including a 200 response from a local `python3 -m http.server`: tab method, URL bar, section tabs, Key column, Response title, status badge and code surface start on the same x; only Send is blue. Not verified: Light Mode, Increase Contrast, VoiceOver on the new tab bars and quiet picker, macOS 15 (the fallback toolbar branch was compiled but not run), the sidebar inset constants with collections and folders (measured only with a scratch request).

Copy as Command (2026-12-05), at the owner's request; first part of IO-06 and the "Generate cURL" line of `import-export.md` (Go, Swift, Python and JavaScript snippets remain). A `</>` button at the end of the URL field, and Request ▸ Copy as Command… (⌥⌘C), open a sheet with the request as a cURL or HTTPie command (`HTTPRequest.snippet` in TavoKit): method, URL with enabled query rows, enabled headers in order, the body's content type unless a header sets it, and the body; every argument single-quoted for POSIX shells; curl uses `--data-raw` (a body starting with `@` is not read as a file) and `--head` for HEAD; HTTPie writes empty headers as `Name;` and escapes a value starting with `=`. Variables are resolved with their current values; secrets are `{{name}}` placeholders by default (`VariableContext.resolveWithSecretPlaceholders`, which only changes `display`), and the sheet offers Include secret values, reading the Keychain off the main actor, with a warning. Unresolved references are left as written and listed. The format choice is remembered. New `RequestSnippetTests` (7): the generated curl command runs through `/bin/sh` against the local `CaptureServer` and the method, target, headers (quotes, `$`, backticks, empty and disabled rows) and an `@`-leading body arrive unchanged; HEAD; exact output of both formats; secrets as placeholders without their value. With `--data` instead of `--data-raw`, the round-trip and format tests fail. Verification: `make build` with no errors; `make test`: TavoKit 116 passed, app 74 passed. In a separate copy of the app on a scratch data folder: the URL bar button, the sheet opened with ⌥⌘C in both formats (window-only screenshots, Dark Mode), Return copied the command and the pasted text, run in `sh`, reached a local `python3 -m http.server` as `POST /books?notify=true`. Not verified: the HTTPie commands with HTTPie itself (not installed; `--raw` after the request items relies on its argument parser accepting trailing options), Include secret values in the app (no Keychain secret was created; the code path is covered only through the resolver test with a direct secret), clicking the picker and the URL bar button (scripted clicks don't reach this window; the shortcut opens the same sheet), VoiceOver, Light Mode, shells other than sh/zsh (fish and PowerShell quote differently).

Collection and environment export (2026-12-05), from the owner's export plan (IO-02–IO-04, IO-06 cURL, IO-07); decisions in [ADR 0008](adr/0008-collection-and-environment-export.md) (proposed), mapping matrix in `specifications/import-export.md`. TavoKit `Export/`: read-twice snapshot of the saved files with selection by shared id (ancestors as context), fatal findings for unreadable or unknown content, duplicate ids and unrecovered operations in the selection; a privacy review with a redacted copy; Tavo 1, Bruno OpenCollection 1.0.0, Postman v2.1.0 (+ environment files), Insomnia v4 and cURL writers with lossy findings; staged, exclusive publication by one rename (reviewed file replace only, folders never). `tavo export` CLI with the same pipeline and exit codes 0/1/2/3/130. App: Export Collection… (sidebar, File ▸ ⇧⌘E), Export Folder…, Export Request…, Copy as cURL… (sidebar), Export Environment… / Export All Environments… (Environments and Variables, after pending writes), one sheet with format, environments, counts, the "Saved versions • N edited requests excluded" note, findings, redact/accept toggles, save panel, Show in Finder. `RequestSnippet` cURL output is hardened (`-q --globoff --proto … --location --max-redirs 10`, `--url`, grouped headers, validation as before a send); `RequestSnippetTests` expectations were updated for that contract change. Verification: `make build` with no errors or warnings; `make test`: TavoKit 157 passed (1 skipped: the opt-in Bruno reader test), app 76 passed, including the new `NativeExportTests`, `ExportPrivacyTests`, `ExportPublisherTests`, `ForeignExportTests`, `CurlExportTests`, `ExportCommandTests` (subprocess) and `ExportWorkflowTests` (unsaved edits excluded, Keychain value never exported). `scripts/interop/bruno-reader.sh` then `TAVO_BRUNO_READER=build/interop/bruno-reader swift test --filter brunoReaderParsesTheExport` passed with Bruno 4.4.0's own reader. The privacy canary test found a real leak (a JSON object value hid a nested `"password"` member) that failed before the fix. Mutation: dropping ancestor folders fails the folder-subset test; replacing `RENAME_EXCL` with a plain rename is not caught, because the publisher's existence check refuses first (the exclusive rename only covers a file created in between, which no test can time). `git diff --check` passed. Not verified: Postman and Insomnia importing the files (no usable Postman reader; Insomnia not installed), the export sheet, menus, save panel, Replace and Show in Finder in the running app, VoiceOver and keyboard paths in the sheet, Light Mode, and the cURL commands in shells other than sh (fish and PowerShell quote differently).

Import (2026-12-06), from the owner's import request (IO-01, IO-02, IO-05, IO-07); decisions in [ADR 0009](adr/0009-import.md) (proposed), mapping matrix in `specifications/import-export.md`. TavoKit `Import/`: content-based detection; readers for Tavo 1 (folder or `.env.json`), Bruno `.bru` and OpenCollection YAML, Postman v2.0/v2.1 collections, environments, globals and export folders, Insomnia format 4 and v5 YAML, OpenAPI 3.0/3.1 and Swagger 2.0 (local `$ref` only), HAR 1.x, cURL (quoting without a shell; substitution, pipes, redirection and `@file` refused or reported) and `.env`/JSON variables. A strict JSON reader and a YAML subset reader (no anchors, tags or duplicate keys), with size, entry, depth and nesting limits, `O_NOFOLLOW` reads and links skipped. Credentials go to secret variables with Keychain values by default, or stay as text when chosen (security finding). Credential auth is converted to equivalent rows; other auth, multipart/file bodies, scripts and folder variables are reported. Writing: a staged new collection with one exclusive rename (shared with `CollectionStore.create`), or one journaled operation adding a new folder and environments to an open collection, with fresh ids and explicit conflicts. `description` was added to collection, folder and request files (written only when non-empty, so existing files keep their bytes); the Postman, Bruno and Insomnia exporters write it, and export's privacy review scans it. `tavo import` CLI (exit codes 0/1/2/3/130). App: File ▸ Import… (⇧⌘I), Import from Clipboard (⌥⇧⌘I), the same items in the sidebar's New menu, one import sheet, and pasting a curl command into the URL field fills the request (Undo restores it; nothing is sent or saved).

Fixtures: Bruno `.bru` and YAML produced by Bruno 4.4.0's own serializer from hand-written source (`node scripts/interop/bruno-fixtures.js build/interop/bruno-reader scripts/interop/bruno-fixture-source …/import/bruno-bru …/import/bruno-yml`); Postman, Insomnia, OpenAPI, Swagger, HAR and `.env` fixtures written from the documented formats. Neither the Postman nor the Insomnia app was run.

Tests: `ImportFormatTests` (11, every format), `ImportBehaviorTests` (round trips through the Tavo, Postman, Bruno and Insomnia exporters and Tavo's cURL snippet; cURL quoting and refusals; malformed, unsupported, oversized, deeply nested and partially invalid input; links; source files unchanged; no credential value in plans, findings or written files; new collection, existing folder never replaced, cancellation, filesystem failure, import into an open collection with variable and environment conflicts), `ImportCommandTests` (4, built binary), app `ImportWorkflowTests` (4: Keychain values under the new collection only; a failed Keychain write or file write leaves the collection and the Keychain unchanged; curl paste fills the editor, Undo restores it). Mutation check: without the Keychain cleanup after a failed commit, `aFailedWriteRemovesTheNewKeychainItems` fails.

Verification on this machine: `(cd TavoKit && swift test …)` → `✔ Test run with 193 tests in 23 suites passed after 2.044 seconds` (Keychain integration and the opt-in Bruno reader skipped, as before). `make build` → no errors or warnings. App tests in `build/dev` (sources synced as `make test` does) → `✔ Test run with 80 tests in 17 suites passed`. `make test` itself stalled once in TavoKit's HTTP/curl tests after the import tests had passed and was stopped after 580 s. This is the same intermittent hang noted above; the same suite run directly passed. UI: in a separate instance on a scratch data folder, File ▸ Import from Clipboard with a curl command showed the sheet: format "cURL command", counts, the credential finding naming the new secret variable without its value, the credentials choice, the destination and the default location (screenshot inspected). Import was not pressed, since the default location is the real Documents folder. Not verified interactively: importing from the sheet into a new or open collection, Import… with the open panel, the sidebar items, pasting into the URL field, VoiceOver and Light Mode. Not done: GET/HEAD bodies imported from other tools are kept and Tavo's existing send-time validation reports them.

## Go migration, Phase 1: data core (2026-12-07)

Plan and decisions in `MIGRATION-PLAN.md`. Go 1.27.3 (`go.mod` toolchain directive), MyGo 1.0.0-beta.6. New packages: `internal/template` (reference syntax), `internal/model` (documents, ids, credential detection, the schema v1 file codec with unknown-key detection and Swift-like error locations), `internal/jsonfile` (a canonical printer matching Swift's `JSONEncoder` with `.prettyPrinted, .sortedKeys, .withoutEscapingSlashes` byte for byte), `internal/storage` (collection store: load with issues/restrictions, fingerprinted saves with atomic and exclusive renames, folders, environments, journaled multi-file operations with crash recovery, trash through an injected function; `local.json` read/write, owner-only) and `internal/secrets` (`Store` interface, system credential store through `mygo.Secrets` under service `Tavo` with the Swift app's account names, in-memory store with failure switches).

Ported tests: Swift's `CollectionStoreTests`, `CollectionOperationsTests` (crash after every step of 7 operations: undone before the last step, kept after it), `EnvironmentStorageTests` and the local-state part of `LocalStateTests`; the watcher and variable-import tests move with their code (Phases 2 and 4). Byte compatibility: `internal/jsonfile/testdata/swift-encoder.json` was produced by Swift's `JSONEncoder` (`testdata/swift-encoder.swift`) and is matched exactly, the collection, request and environment golden files are the Swift tests' expected bytes, and an unchanged save keeps a file's bytes.

Verification on this machine (Apple M2 Pro, macOS 26.5.2): `gofmt -l internal` → nothing; `go vet ./...` → no issues; `go test -race -count=1 ./...` → 62 top-level tests passed (plus subtests), 1 skipped (the opt-in credential store test); `TAVO_KEYCHAIN_TESTS=1 go test ./internal/secrets/` → passed against the real login Keychain under a test service, and `security find-generic-password -s Tavo-Test` found no item left behind. `GOOS=linux go vet ./internal/storage/` and `GOOS=windows go vet ./internal/storage/` → no issues (compiles, tests included). Not verified: running on Windows and Linux (the exclusive renames in `rename_windows.go`/`rename_linux.go` were never executed), the credential store on Windows/Linux, reading a `local.json` produced by the real Swift app (the test uses a hand-written file in its format), a collection written by the Swift app opened from disk (covered by the golden bytes, not by an actual app-written folder). Next: Phase 2 (variables resolver, `net/http` transport, `tavo send`).

## Go migration, Phase 2: variable resolver (2026-12-07)

Started `internal/variables`: scope precedence and local overrides, recursive text substitution, dynamic token snapshots supplied by the caller, distinct missing/disabled/secret/cycle/limit problems, and masked secret-derived display values. Initial tests cover precedence, overrides, missing environments, cycles, secret lookup failures and opacity, depth/size bounds and repeated dynamic values. This is a partial port: request-specific encoding and redaction, variable import, the remaining Swift tests, HTTP transport, snippets and `tavo send` are not implemented yet. Phase 2 is not complete.

Verification on this machine: `gofmt -l internal` produced no output; `go vet ./...`, `GOOS=linux go vet ./...`, and `GOOS=windows go vet ./...` passed; `go test -race -count=1 -timeout=120s ./...` passed (the existing opt-in credential-store test remains skipped); `git diff --check` passed. Cross-platform vet only compiles; no Linux or Windows execution was performed. The company Mac's proxy and accented input remain unconfirmed pending its probe log.

Phase 2 resolver corrections in progress: restored Swift's problem descriptions, introduced typed problem/source and variable value kinds, added a frozen dynamic-value constructor, and tracked secret values and configurable secret displays inside the resolver. Tests cover the descriptions, constructor and secret tracking. The full one-for-one Swift test port and the remaining Phase 2 work are still outstanding; no Phase 2 completion or commit is claimed.

Checks after these corrections: `gofmt -l internal`, `go vet ./...`, `go test -race -count=1 ./...`, `GOOS=linux go vet ./...`, `GOOS=windows go vet ./...`, and `git diff --check` passed. Cross-platform vet does not exercise those systems.

Phase 2 resolver follow-up: `SecretRef.Owner` now uses the typed `SecretOwner` constants; declarations in `context.go` are separated by blank lines. The 14 `@Test` declarations in Swift's `VariableResolutionTests.swift` now have 14 individually named Go counterparts in `internal/variables/resolve_test.go` (the parameterized syntax test uses subtests). Request resolution (9 Swift tests), variable import (2 relevant Swift tests), HTTP execution (28 Swift test declarations), snippets (7), and send CLI (10) have not yet been ported. These counts are declarations, not the number of parameterized cases. Phase 2 remains incomplete.

Verification after the resolver follow-up: `gofmt -l .` produced no output; `go vet ./...`, `GOOS=linux go vet ./...`, `GOOS=windows go vet ./...`, and `go test -race -count=1 ./...` passed. Cross-platform vet compiles but does not execute tests on those systems. A real `tavo send` loopback run is pending its implementation. No completion commit was made.

Phase 2 request resolution (2026-12-07): ported `RequestResolution.swift` into `internal/variables/request.go`. A single resolver pass substitutes URL, enabled query and header rows, and text bodies; encodes path substitutions while preserving existing escapes; escapes substitutions inside JSON strings; reports invalid substituted JSON; collects ordered references and problems; masks secret previews or emits named placeholders; and redacts captured secret values in their sent forms. `CanSend` exposes the unresolved-variable gate; the later transport and CLI must enforce it before execution.

All 9 `@Test` declarations in `RequestResolutionTests.swift` have individually named Go tests in `internal/variables/request_test.go`. `go test -count=1 -v ./internal/variables -run '^Test(ABaseURLIsInsertedAsIsAndPathValuesAreEncodedOnce|QueryValuesAreEncodedExactlyOnce|ADisabledRowNeverBlocksSending|ALineBreakFromAVariableCannotInjectAHeader|JsonBodiesEscapeValuesInsideStringsOnly|InvalidJSONAfterSubstitutionIsAWarningNotAChange|TextBodiesAreSubstitutedRaw|ThePreviewMatchesTheCapturedRequest|ReportsAboutTheSentRequestRedactSecretsInEveryForm)$'` ran all nine and passed. The sandbox refused local TCP listening, so these tests use `net/http.Transport` over `net.Pipe` and parse the actual HTTP wire with `http.ReadRequest`; this verifies encoding, headers and body without a TCP socket. Header injection is rejected by `net/http` before the pipe receives a request. This test-only sender is not the future production transport.

Verification: `gofmt -l .` produced no output; `go vet ./...`, `GOOS=linux go vet ./...`, `GOOS=windows go vet ./...`, and `go test -race -count=1 ./...` passed. Cross-platform vet compiles but does not execute on Linux or Windows. Variable import, production transport, snippets and CLI remain to be ported and tested.

## Go migration, Phase 2 continued (2026-12-07)

Review of `61936d2` and `b57625e` against `VariableContext.swift` and `RequestResolution.swift`: behavior matches. The request tests' `net.Pipe` sender is replaced with a real TCP server together with the transport (below).

**Variable import** (`internal/variables/import.go`, 2 of `LocalStateTests.swift`): `.env` and flat JSON, same errors. `gofmt -l .`, `go vet ./...` (host, linux, windows) and `go test -race -count=1 ./...` passed.

**HTTP transport** (`internal/transport`, 28 `@Test` of `HTTPExecutorTests.swift` and 3 of `JSONFormatterTests.swift` under the same names, plus HTTP/2 over TLS and content decoding). The request-resolution tests now send through it to a TCP server (`internal/testsupport`, on `httptest`).

Decisions, each closest to the Swift behavior (to be listed in ADR 0010):
- Proxy: `mygo/netproxy` (system settings and PAC files, `HTTP(S)_PROXY` wins, loopback direct), as URLSession did. No proxy setting was added.
- Redirects are followed by Tavo (one `RoundTrip` per hop): 303, and 301/302 after POST, become GET without a body; credentials only on the original origin.
- Contract changes: GET/HEAD bodies are sent with a warning; repeated headers are separate lines (Cookie is still joined with "; ", with a warning); a Basic/Digest 401 keeps its body and is not resent; response headers are not merged; request headers are written in alphabetical order.
- Tavo adds `Accept: */*` (as URLSession did) and `Accept-Encoding: gzip, deflate`; it decodes gzip and deflate itself (no Brotli), and reports wire and decoded sizes. No `Accept-Language`.

Checks: `gofmt -l .` empty; `go vet ./...` (darwin, linux, windows) and `go test -race -count=1 ./...` passed. Mutation: keeping credentials across origins fails `TestCrossOriginRedirectDropsCredentials`. Not verified: a real system proxy or PAC file.

**cURL and HTTPie snippets** (`internal/transport/snippet.go`, 7 `@Test` of `RequestSnippetTests.swift`; the cURL commands run through `/bin/sh` against a TCP server). Following the transport, repeated headers are written as one `-H` per line (Cookie joined), and a GET body is allowed (`-X GET`); HEAD with a body is still refused, since curl can't send it. Checks: `gofmt -l .`, `go vet ./...` (darwin, linux, windows), `go test -race -count=1 ./...` passed. Not verified: the HTTPie commands with HTTPie (not installed).

**`tavo send`** (`cmd/tavo`, 10 `@Test` of `SendCommandTests.swift` run against the built binary). Standard `flag` package; same options and exit codes (0/1/2/3, 130 on Ctrl-C). `TestSecretsFromTheEnvironmentAreSentButNeverPrinted` now provokes its quoting warning with a repeated Cookie, since other repeated headers no longer produce one.

Real run against a Python server on 127.0.0.1:8765 with a hand-written collection: `tavo send --collection … --request 2222… --var base=http://127.0.0.1:8765 --var 'title=Du"ne' --secret-from-env token=DEMO_TOKEN` → stderr `201 Created · 6ms · 17 bytes · http/1.0`, stdout `{"created":true}`, exit 0; the server received `POST /books?q=a%20b`, `Authorization: Bearer …` and `{"title":"Du\"ne"}`. Without the variables: the three problems listed, exit 2, nothing sent.

**Phase 2 is complete.** `go test -race -count=1 ./...` and vet for darwin, linux and windows passed. Linux and Windows execution not verified.

## Go migration, Phase 3: import and export (2026-12-08)

`internal/interchange` ports `TavoKit/Sources/TavoKit/{Export,Import}`: export to Tavo, Postman, Insomnia, Bruno and cURL with the privacy review and exclusive publication; import from Tavo, Postman, Bruno, Insomnia, OpenAPI/Swagger, HAR, cURL and variable files. `internal/storage/imported.go` writes a new imported collection or adds to an open one through the journal. Fixtures in `testdata/import` are the Swift ones, unchanged. `tavo export` and `tavo import` keep the Swift options, report formats and exit codes.

Decisions, each closest to the Swift behavior (for ADR 0010):
- The `body-not-sent` and `repeated-header` findings are reworded for the Go transport (GET/HEAD bodies are sent; repeated headers are separate lines, Cookie joined).
- "Keychain" is "system keychain" and "on this Mac" is "on this computer" in findings and CLI messages.
- The cURL word splitter works on bytes, so a CRLF command splits correctly.
- Importing refuses an `environments` folder that is a symbolic link (Swift wrote through it; `TestImportNeverWritesThroughALinkedEnvironmentsFolder`).
- One authentication-name table is shared by all readers.
- Test adaptations that follow the transport: `TestTheCommandSendsWhatTavoSendsAndIgnoresTheUsersCurlrc` expects two `X-Tag` lines; `TestRequestsTavoCantSendAreRefused` uses HEAD with a body. `TestAnUnrecoveredOperationBlocks` writes the journal file by hand.

Checks (2026-12-08): `gofmt -l .` empty; `go vet ./...` for darwin, linux and windows and `go test -race -count=1 ./...` passed. `scripts/interop/bruno-reader.sh` with `TAVO_BRUNO_READER` set: `TestBrunoReaderParsesTheExport` passed (Bruno.app's own reader). `TAVO_KEYCHAIN_TESTS=1 go test ./internal/secrets/` passed against the login Keychain. Not verified: running on Windows or Linux; importing the Postman or Insomnia export into those applications.

## Go migration, Phase 4: workspace (2026-12-08)

`internal/workspace` is the app's state and rules (what `AppModel` and `RequestEditor` were), without a UI toolkit. `internal/desktop` has the folder watcher (`mygo.WatchFiles`).

Decisions:

- Tabs, windows, drafts, prompts and the session live in Go, not in the frontend (a change from the draft in the plan, section 4): windows share editors, each webview is its own JavaScript context, and the data rules stay testable in Go. The frontend keeps a copy of the draft it is typing in and takes Go's only when the editor's `Revision` changes.
- The URL field's two-way logic is in Go (`DisplayURL`, `URLShownBy`), not `lib/url.ts`, so `URLFieldTests` are Go tests.
- `session.json` keeps the Swift layout.
- macOS bookmarks are not resolved. Each entry in `local.json` also stores the folder's identity (`fileID`, ignored by the Swift app); a folder renamed in place is found by it. A folder moved elsewhere needs "Open" and Relink, as a copied one did before. The Swift `bookmark` value is kept as is.
- Finder tags are not carried over (owner decision), so `finderTagsAreAppliedToTheCollectionFolder` is not ported. `collectionsSavedByTheFirstVersionAreKept` now checks that a Swift `local.json` with a bookmark opens by its path; the `UserDefaults` list of the first version is not read.
- Secret presence ("is there a value?") is asked without reading it: `/usr/bin/security find-generic-password` on macOS, a read elsewhere. Keychain items have no custom label: MyGo's store takes none.
- Two data-safety fixes over the Swift behaviour: if writing the files fails after a secret was replaced in the credential store, the previous value is put back (Swift deleted the item); an unreadable `session.json` is renamed aside instead of being overwritten by the next autosave.
- UI copy still says "Keychain" and "this Mac", as in Swift, also on Windows and Linux.

Checks (2026-12-08): `gofmt -l .` empty; `go vet ./...` for darwin, linux and windows and `go test -race -count=1 ./...` passed. `TAVO_KEYCHAIN_TESTS=1 go test ./internal/secrets/` (now including the presence check) passed. Not verified: the watcher and folder identity on Windows and Linux.

## Swift tests and their Go counterparts

Each Swift `@Test` has a Go `func Test` with the same name; parameterized ones use subtests or a loop.

| Area | Swift file | Swift | Go | Where |
|---|---|---|---|---|
| Storage | CollectionStoreTests | 20 | 20 | internal/storage, internal/model |
| Storage | CollectionOperationsTests | 7 | 7 | internal/storage |
| Storage | EnvironmentStorageTests | 11 | 11 | internal/storage |
| Credential store | KeychainIntegrationTests | 2 | 2 (opt-in) | internal/secrets |
| Local state, variable import, watcher | LocalStateTests | 5 | 5 | internal/storage, internal/variables, internal/desktop |
| Variables | VariableResolutionTests | 14 | 14 | internal/variables |
| Variables | RequestResolutionTests | 9 | 9 | internal/variables |
| HTTP | HTTPExecutorTests | 28 | 28 | internal/transport |
| HTTP | JSONFormatterTests | 3 | 3 | internal/transport |
| Snippets | RequestSnippetTests | 7 | 7 | internal/transport |
| Export | CurlExportTests | 6 | 6 | internal/transport, internal/interchange |
| Export | NativeExportTests | 10 | 10 | internal/interchange |
| Export | ForeignExportTests | 9 | 9 (1 opt-in) | internal/interchange |
| Export | ExportPrivacyTests | 4 | 4 | internal/interchange |
| Export | ExportPublisherTests | 6 | 6 | internal/interchange |
| Import | ImportFormatTests | 11 | 11 | internal/interchange |
| Import | ImportBehaviorTests | 21 | 21 | internal/interchange |
| CLI | SendCommandTests | 10 | 10 | cmd/tavo |
| CLI | ExportCommandTests | 6 | 6 | cmd/tavo |
| CLI | ImportCommandTests | 4 | 4 | cmd/tavo |
| App | WorkflowTests | 9 | 9 | internal/workspace |
| App | VariableWorkflowTests | 13 | 13 | internal/workspace |
| App | SessionTests | 7 | 7 | internal/workspace |
| App | ExternalChangeTests | 5 | 5 | internal/workspace |
| App | ImportWorkflowTests | 4 | 4 | internal/workspace |
| App | ExportWorkflowTests | 2 | 2 | internal/workspace |
| App | ReferenceEditingTests | 3 | 3 | internal/workspace |
| App | VariableUsageTests | 3 | 3 | internal/workspace |
| App | URLFieldTests | 4 | 4 | internal/workspace |
| App | CollectionRequestCreationTests | 2 | 2 | internal/workspace |
| App | CollectionDestinationTests | 3 | 2 (Finder tags removed) | internal/workspace |
| App | HeaderMaskingTests | 2 | 2 | internal/workspace |
| App | TransportSecurityTests | 2 | 2 | internal/transport |
| App | ResponsePreviewTests | 3 | 1 (2 tokenizer tests in Phase 5) | internal/workspace |
| App | VariableSaveQueueTests | 2 | Phase 5 (frontend) | |
| App | CodeEditingTests | 10 | Phase 5 (frontend) | |
| App | BodyEditorTypingTests | 6 | Phase 5 (frontend) | |

## Go migration, Phase 5: desktop app (in progress, 2026-12-08)

Done: the Go side. `internal/workspace` builds each window's view (`view.go`; secret values never in it,
send details redacted) and the import, export and copy sheets (`sheets.go`; blockers enforced in Go);
`internal/desktop` binds the services, native menus (shortcuts reach pages only as `menuCommand`),
dialogs, context menus, windows and quit handling; `main.go` starts it.

Not done: `mygo.config.ts`, `package.json`, the React frontend, `mygo generate`, the Vitest ports of the
remaining Swift tests, running the app and the manual parity checklist. The desktop layer only compiles:
it has never been run.

Decisions: the frontend keeps no draft of its own (it sends edits in order and rereads the view);
import asks "file or folder" first (MyGo's open dialog picks one kind); on Windows and Linux closing the
last window quits first so its tabs are saved, and the Window menu is left out to keep Ctrl+W for Close
Tab; menu items stay enabled and pages ignore what does not apply.

Checked: gofmt, `go vet` (host, linux, windows), `go test -race -count=1 ./...`.

## Code review follow-up (2026-12-08)

Split `internal/workspace/variables.go` (1,082 lines) along its existing sections, without changing code: `variables.go` (context, references, usage, environment selection), `bindings.go` (saving bindings, secrets, overrides, variable import) and `environments.go`. `MIGRATION-PLAN.md` now lists every package that imports MyGo and records that the CLI links all of MyGo through `internal/secrets`. Checks: `gofmt -l .` empty; `go vet ./...` for darwin, linux and windows passed; `go test -race -count=1 ./...` → 283 passed, 3 opt-in skipped.

## Environment creation from an existing environment (Go migration)

The Variables manager can create an environment from another environment in the same collection, copying shared definitions with new IDs while leaving secrets and local overrides unset. The source's confirmation setting is retained. VAR-04; see the environments specification. Verification: `go test ./internal/workspace ./internal/desktop`, `bun run typecheck`, and `bun run build:web` passed. The web build reported a chunk-size warning; the desktop interaction was not manually exercised.
