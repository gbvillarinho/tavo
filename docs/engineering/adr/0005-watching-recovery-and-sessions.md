# 0005 — External changes, multi-file recovery and session restoration

Status: accepted (implemented and tested in Milestone 2). Date: 2026-12-05. Requirements: STORE-02, STORE-04, APP-03, APP-04, APP-05, SEC-01.

## Context

Collections are edited by Git, editors and Finder while Tavo is open. Moves and reorders change several files. Unsaved work must survive a relaunch. None of this may overwrite external changes or write credentials anywhere they weren't before.

## Decision

**Fingerprints and reload.**
- Each loaded entry carries the SHA-256 of its bytes. A save is `save(…, basedOn:)` the fingerprint of the version the editor started from. This replaces M1's "last bytes the store read or wrote", which a reload could have silently blessed (regression test: `aSaveBasedOnAnOlderVersionIsRefusedAfterReload`).
- `reload()` rescans the collection. Tavo's own writes match their fingerprints and so produce no change.
- shortcut: the rescan is O(files); a per-path rescan from FSEvents paths comes with the 10k-request performance work.

**Watching.**
- `DirectoryWatcher` uses FSEvents (file events, no defer, watch root, latency 0.1 s) and feeds an `AsyncStream`. The app debounces changes for 300 ms, then refreshes.
- Spike findings, both fixed and covered by a test that fails without the fix:
  - the root's own creation event arrives just after the stream starts, so events about the root itself are ignored unless `RootChanged` is set;
  - `resolvingSymlinksInPath` drops `/private`, so the root is compared via `realpath`.
- If the folder itself is moved, the bookmark follows it.

**Reconciling open editors.**
- A clean editor takes the new version.
- A change only to name or position is taken, and the draft is kept.
- An edited draft whose file changed shows a banner with **Discard Mine and Reload**, **Save Mine as Copy** and **Keep Mine**.
- A deleted file shows a banner and keeps the tab. Save writes it again.
- An unreadable file (for example, empty mid-checkout) is reported, not treated as deleted.
- Saving over a changed file always offers **Replace**, which overwrites only when chosen, or **Save as Copy**. Variable edits that hit a conflict reload from disk, apply nothing, and say so.

**Multi-file operations: journal.**
- Covered operations:
  - **move**, between folders or within one, which is renames plus order rewrites;
  - **sibling renumbering**;
  - **environment reorder**;
  - **New Folder** and **Duplicate Folder**, which build a hidden staging directory and then do one exclusive rename;
  - **Duplicate Request**, which adds one file.
- A journal record is written before the first step, to `Application Support/Tavo/Journal/<uuid>.json` (0600, directory 0700), and removed after the last. That removal is the commit point.
- **No backup infrastructure.** The record holds paths, `order` values and fingerprints only, never file contents, so it can't hold a credential. The plan's before-image copies and `Recovered/` folder were dropped for the same reason. Order rewrites are byte-exact: only the number of the single top-level `"order"` key is replaced, so undo restores the original bytes and a reorder is a one-line Git diff.
- Every affected fingerprint is checked before the first step. A change found then means nothing is written.
- Each step checks its file again before it runs.
- If a step fails, the applied steps are undone.
- After a crash, opening the collection runs recovery:
  - the operation is kept if its last step had been applied;
  - otherwise each applied step is undone, last first, but only where the file still looks the way Tavo left it;
  - a file created, deleted, moved or edited since is left as it is and reported.
- Records exist only between the start of an operation and its commit, or, after a crash, until the collection is next opened. The CLI opens collections read-only and never recovers.
- **Rename** changes only the JSON `name`, which is a single-file save; file names stay cosmetic.
- **Delete** moves the item to the Trash after a fingerprint check. It then closes its tabs and cancels its requests in flight; the confirmation names any unsaved changes.

**Windows, tabs and session.**
- Each window has an id (`WindowGroup(for: UUID.self)`) and a `WindowSession`: Xcode-like tabs with an italic preview tab, the selection, recently closed tabs and (until ADR 0007) the inspector state. All are owned by `AppModel`.
- `session.json` (0600) holds the windows and the drafts: unsaved collection requests with their base fingerprints, and non-empty scratch requests. It is written about 1 s after a change, and again at quit.
- At launch, windows claim the saved sessions, and windows left over are opened. **Nothing is sent.** A draft whose file changed or vanished while Tavo was closed opens in the conflict or deleted state. A draft whose collection is gone becomes a scratch request.
- **Credentials and the session.** A literal credential typed into a header or query row is never written to `session.json`:
  - a value identical to the one in the saved file is recorded as "from file", and read back from the file if it is unchanged;
  - any other value is dropped, and the restored request lists what was not kept.
  - Quitting first warns about values that would be lost, and suggests Store as Secrets. Bodies are not scanned.
- Closing an edited tab asks Save / Don't Save / Cancel. Closing a window or tab without discarding keeps the draft in the model and the sidebar.

## Limits

- **An uncoordinated writer** that changes a file between Tavo's check and its rename is replaced, as in ADR 0002. Watching makes this window shorter, but it does not close it.
- **Directory-wide atomicity** is not claimed: the journal gives recovery, not atomicity, on arbitrary filesystems.
- **Not restored:** cursor positions, scroll positions and split sizes.

## Evidence

- `CollectionOperationsTests` simulates a crash after every step of seven operations. Each case recovers to the exact bytes before or after the operation, leaves no staging directory and leaves no record. It also checks that an external edit after a crash is left alone and reported, that a conflict found before the first step writes nothing, and that the record holds no contents and is 0600.
- `LocalStateTests` has the two watcher tests. `EnvironmentStorageTests` checks the reload, Git-checkout-like batch and empty-file cases.
- `ExternalChangeTests` and `SessionTests` cover the app.
- **Mutation checks:**
  - ignoring the editor's base fingerprint fails the conflict tests;
  - skipping journal undo fails the crash matrix;
  - not stripping credentials, or not writing the session, fails `SessionTests`;
  - a clean editor that doesn't take external changes fails `aCleanEditorTakesTheChangeAndAnEditedOneShowsTheConflict`.

Rollback: watching and sessions are app-side and can be switched off. Journal records are inert without the store.
