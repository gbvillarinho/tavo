# Collections and workspaces (APP-01–06, STORE-01–04, STORE-06)

Proposed baseline: directory-based JSON, UTF-8, schema version 1, canonical formatting. One file per entity; no database as source of truth. See data model for examples. Workspace is a local list of collection roots, not a requirement to create requests. Open existing folders via native file picker, with persistent access grants where sandboxed. Same collection ID opened at two distinct paths must prompt for separate local identity or move/relink; no accidental sharing of secrets or state.

## Behavior

New collections default to `Documents/Tavo/Collections/<name>`. The creation sheet shows the destination before creating anything and offers an Advanced section to choose another parent folder and optionally assign Finder tags. Names must be a single safe path component; an existing destination is never replaced. Creating the default parent happens only when the user confirms creation. Existing collections remain in their original locations.


Create, rename, duplicate, reorder, move, nest and delete folders/requests, with keyboard and context-menu access. Stable UUIDs survive rename/move, but duplication generates new IDs and remaps internal references; references outside copied scope are reported. Use human-readable safe filenames plus an ID suffix on collision; prohibit traversal, reserved metadata names and case/Unicode-normalization collisions. Physical containment defines hierarchy. An integer `order` on each folder and request defines sibling order (gaps of 1024; ties by name, then id). A new entity takes the largest order + 1024, and siblings are renumbered only when no gap is left. Duplicate IDs make every file involved read-only and are reported; originals are preserved. Favorites, tab order and active environment remain local.

## Saving and recovery

Use deterministic UTF-8/LF, two-space indent, sorted object keys, array order unchanged; omit volatile timestamps from shared definitions. Validate before writing. Replace single files atomically using same-volume temp files. Serialize mutations per root (one actor per root). Fingerprint the original content, recheck it before replacing, and read the file back after commit. These checks narrow the race with external writers but do not close it: a write by another process between the check and the rename is replaced. `NSFileCoordinator` isn't used because Git and editors don't take part in it ([ADR 0002](adr/0002-collection-storage-format.md)). Multi-file operations stage and journal recoverable intent/backups, then commit with recovery on startup; do not claim directory-wide atomicity on arbitrary filesystems. Keep recovery backups private and bounded. No success until commit completes. Detect disk-full, permission loss and missing volumes. Preserve dirty drafts in local recovery state; never overwrite external edits silently. Watch directories, debounce and rescan on external changes including Git checkout; clean tabs reload, dirty tabs show keep/edit/reload/save-as conflict options. Ignore own writes by verified fingerprints. No automatic git operations. Prefer recoverable deletion to Trash or local undo store; show confirmation for irreversible operations.

Credentials are not written by default. Saving a request with values in sensitive headers or query parameters (by name: Authorization, Cookie, token, secret, password, api-key, session, auth…) asks the user, and values that only refer to variables (`Bearer {{token}}`) don't count. The choices:
- **Store as Secrets** (default): each value goes to the Keychain as a secret collection variable, and the row refers to it;
- **Save Without Values:** rows are kept with empty values;
- **Save Including Values:** warned, because the file is plain text;
- **Cancel.**

Bodies are not scanned.

Unknown fields make a file read-only and unsendable, and it is never rewritten. Unknown schema versions open read-only or reject with explanation; migrations create recoverable backups, preserve unknown supported fields or reject unsupported semantics, and never rewrite merely on open. Validate IDs, symlinks and resolved path containment; no implicit traversal or access outside authorized directories. The root is resolved once. A symlinked request file that resolves inside the root opens read-only and is never written through. Links resolving outside the root, and symlinked folders, are reported and not loaded.

## Acceptance

Golden deterministic output; rename/duplicate/move preserve correct identities/references; Git checkout while editing triggers conflict; crash at each journal step recovers; disk full and permission failure leave prior committed state intact; a second Mac opens shared files without personal state; future-version data remains untouched.

Creating a request from a collection or folder creates a new untitled request file in that destination and opens it for editing; subsequent changes are saved normally. Name collisions use the existing safe filename rules. A missing or unwritable destination reports an error without opening a request.

## Implemented (Milestone 2, [ADR 0005](../engineering/adr/0005-watching-recovery-and-sessions.md))

- **Sidebar operations:** New Folder (⇧⌘N), Rename, Duplicate, Move To…, Move to Trash, and drag and drop within a collection. Move To… is the keyboard and accessible path.
  - Rename changes only the JSON name.
  - Moves and renumbering are journaled. New and duplicated folders are built in a staging directory.
  - Delete uses the Trash. It closes the affected tabs and cancels their requests, and the confirmation says when unsaved changes would be lost.
  - Collections can be renamed.
  - Favorites and search are not implemented yet.
- **Watching:** open collections are watched with FSEvents. Clean editors reload; an edited draft whose file changed offers Discard Mine and Reload, Save Mine as Copy, or Keep Mine; saving over a changed file offers Replace or Save as Copy. A deleted file keeps its tab and can be saved again. An unreadable file is reported.
- **Recovery:** a crash at any step of a multi-file operation is undone the next time the collection opens, except in files changed since, which are reported and left as they are. Journal records hold no file contents.
- **Identity:** opening a second copy of a known collection asks whether it is that collection moved (Use This Folder) or a separate copy.
