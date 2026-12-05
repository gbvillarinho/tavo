# 0002 — Collection storage format and write safety

Status: accepted (implemented and tested for HTTP requests, folders and the collection manifest). Date: 2026-12-04. Requirements: STORE-01, STORE-02, STORE-06, APP-01–03, SEC-01.

## Decision

- **Layout:** `collection.json` at the root; one directory per folder containing `folder.json`; one `<slug>.request.json` per request. Physical containment defines the hierarchy. The JSON `name` is authoritative; the file name is cosmetic: a lowercase ASCII slug of at most 64 characters, diacritics folded, with an `-<id8>` and then `-<id>` suffix on case-insensitive collision.
- **Order:** each folder and request has an integer `order`, in steps of 1024. Siblings sort by `order`, then name, then id. This replaces manifest `children` arrays. With arrays, every create, delete or move rewrites two files, and two Git branches adding requests to the same folder always conflict. Bruno (`seq`) and Yaak (`sortPriority`) work the same way. Siblings are renumbered only when no gap is left; that operation is multi-file and arrives with the M2 journal.
- **Encoding:**
  - `JSONEncoder` with `[.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]`, plus a trailing LF. A golden test pins the exact bytes.
  - UUIDs are written as `JSONEncoder` writes them (uppercase); either case is read.
  - No custom writer. The owner asked to prove a need first, and none has been shown on this machine.
  - Risk: the format comes from the OS's Foundation, and a change between macOS releases would cause Git churn. The golden test detects that on any machine that runs it; if it happens, introduce a writer. The format has not been checked on macOS 15.
- **Content Tavo doesn't understand:** `Codable` drops unknown keys, so saving would destroy data.
  - A file with unknown keys (key-set comparison via `JSONSerialization`) loads **read-only**: it can't be saved, and it can't be sent, because the unknown part could change what is sent.
  - Unknown discriminators, a `schemaVersion` above 1, and malformed JSON are reported as issues, and the file is not loaded.
  - Tavo never rewrites any of these files.
- **Single-file write:** the actor holding the collection checks that the bytes on disk still match the fingerprint of the version the caller edited (since M2, [ADR 0005](0005-watching-recovery-and-sessions.md); before, the last bytes the actor read or wrote). It then writes a temp file in the same directory, issues `F_FULLFSYNC` (falling back to `fsync`), and `renamex_np`s it into place (`RENAME_EXCL` for new files). Finally it reads the file back to verify. New files are created owner-only (0600); a replaced file keeps its permission bits, so a save never widens access. Opening is read-only: hidden entries, including `*.tavo-tmp` files left by a crash mid-save, are ignored and never deleted, because a matching name does not prove Tavo created the file. A crash can therefore leave a hidden temp file behind. A new collection is built in a staging directory and moved into place with one exclusive rename.
- **Symlinks:** the root is resolved once. A symlinked request file that resolves inside the root loads read-only and is never written through. Links that resolve outside the root, and symlinked folders, are reported and not loaded.
- **Credentials:** `save` refuses non-empty values in sensitive headers and query parameters unless the caller passes `allowingSensitiveValues`. Sensitive means Authorization, Proxy-Authorization, Cookie, Set-Cookie, or a name containing token, secret, password, passwd, apikey/api-key/api_key, session or auth. The app asks: **Store as Secrets** (default since M2: Keychain plus a variable reference, [ADR 0004](0004-variables-secrets-and-local-state.md)), **Save Without Values** (the entries are kept with empty values), **Save Including Values**, or Cancel. Values that only refer to variables are not credentials. Detection is a name heuristic; bodies are not scanned.

## Limits, stated plainly

The fingerprint check and atomic rename narrow the race with external writers but do not close it. A write by Git or an editor that lands between Tavo's check and its rename is replaced. Tavo detects that afterwards only if the file changes again before its next save. `NSFileCoordinator` isn't used because Git and editors don't take part in it. Since M2, open collections are watched and editors are reconciled ([ADR 0005](0005-watching-recovery-and-sessions.md)). A save over a changed file is still refused with a conflict, and nothing is overwritten unless the user chooses Replace; the app also offers Save as Copy.

## Evidence

`CollectionStoreTests`, 18 tests run against real temporary directories:
- the golden bytes and a hand-written minimal file;
- round trip;
- an external edit and an external delete, with bytes unchanged;
- seven unreadable-file cases;
- unknown fields leading to read-only;
- duplicate ids;
- symlinks inside and outside the root;
- credentials: refused, stripped, or allowed;
- file-name safety and case collisions;
- a leftover temp file and an unrelated user file with the same suffix, both left untouched;
- permissions: new files 0600, replaced files keep 0600/0640/0644.

Mutation check: with the fingerprint check removed, `externalEditIsNotOverwritten` fails; with the unknown-key check removed, `unknownFieldsMakeTheFileReadOnlyAndUnsendable` fails.

## Consequences

Create, delete and single-request edits are one atomic file operation each. Renames change only the JSON name. Moves, duplicates and renumbering are multi-file and go through the M2 journal and recovery ([ADR 0005](0005-watching-recovery-and-sessions.md)).
