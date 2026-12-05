# Canonical data model — proposed schema v1

Canonical directory example:

```text
identity-api/
  collection.json
  environments/development.env.json
  users/folder.json
  users/list-users.request.json
  scripts/setup.js
  assets/example.json
```

Each collection/folder/request/environment has a stable UUID and schemaVersion. Root manifest: id, name, description?, variables (ordered bindings), auth, settings, scripts. Folders and requests carry an integer `order` (gaps of 1024; ties by name, then id) instead of manifest `children` arrays, so create, delete and move each touch one file and parallel Git branches don't conflict on a shared array ([ADR 0002](adr/0002-collection-storage-format.md)). Folder adds the same inherited settings. Physical directory ancestry determines parent; do not duplicate parentId on disk unless a tested reason exists. Environment: id, name, variables, optional metadata. Request: id, name, protocol discriminator, shared variables/settings/auth/scripts, protocol-specific config. Unknown schema version must not be rewritten. JSON keys sorted; optional defaults defined in schema, arrays preserve order. No machine paths, local bookmarks, tokens or timestamps in canonical files. Relative file refs are resolved only within authorized root; external sources are machine-local references with explicit portability warning. No binary payload embedding by default.

Illustrative request (IDs here are synthetic):

```json
{
  "schemaVersion": 1,
  "id": "e452df96-94c7-4667-b746-4b98c21e2211",
  "name": "List users",
  "order": 1024,
  "protocol": "http",
  "auth": {"type": "inherit"},
  "http": {
    "method": "GET",
    "url": "{{base_url}}/v1/users",
    "query": [{"name": "limit", "value": "20", "enabled": true}],
    "headers": [],
    "body": {"type": "none"}
  }
}
```

Implemented in schema v1 so far ([ADR 0002](adr/0002-collection-storage-format.md), [ADR 0004](adr/0004-variables-secrets-and-local-state.md)):
- the collection manifest (id, name, auth, variables), the folder (id, name, order, auth) and the HTTP request shown above;
- the environment, `environments/<slug>.env.json`: id, name, order, confirmBeforeSending, variables;
- the variable binding: id, name, enabled, description, and either `value` or `"secret": true` with no value (the binding id is the Keychain reference);
- body `none` | `text` (with `contentType`); auth `inherit` | `none`.

Private local files, in `~/Library/Application Support/Tavo/` (directory 0700, files 0600):
- `local.json`: workspace entries with this Mac's id for each collection, manifest id, bookmark, path, active environment, overrides by binding id, and whether it is in the sidebar; plus global variables;
- `session.json`: windows, tabs and drafts, never with typed credentials;
- `Journal/`: records of multi-file operations in progress, holding paths and fingerprints only.

Keychain items: service `Tavo`, account `<local collection id>/<binding id>` or `global/<binding id>`.

Files are written by `JSONEncoder` (sorted keys, pretty-printed: two-space indent, `" : "` separators, trailing LF). UUIDs are written uppercase; either case is read. A file with keys Tavo doesn't know, or other union cases, opens read-only, or is reported, until its milestone; it is never rewritten.

Define structured query as authoritative if present; raw URL editor parses into that representation with explicit preservation of encoded literals and unsupported forms. Do not append duplicated query on execution. Define body tagged union none/text/structured form/multipart/file; auth tagged union per specification. Variable binding id/name/enabled/description? + value union literal or secretRef. Secret refs portable UUID; local override mapping keyed by local collection identity + binding ID. No value field for secretRef. Script refs relative and content-hashed for trust, not secret stores. Protocol config tagged unions use explicit schemas, not arbitrary unchecked dictionaries. Use typed structures with Codable or equivalent, explicit migrations and JSON schema documentation; schema validation includes semantic graph checks.

Private storage: Application Support per user for workspace references, bookmarks, active environment, UI/session recovery, local overrides, trust decisions, SQLite history/index and cache. Keychain service scoped to app/user/local collection identity; no automatic sync. Temp/response files private permissions, retention and cleanup. Index can be rebuilt; never edit canonical definitions from stale cache. Execution model: execution ID, immutable snapshot, transport events, response reference/metrics, categorized error, assertions and cancellation. Snapshot contains secrets only in memory while needed; persisted representation is redacted according to policy.

Before implementation produce formal schemas, fixture directory and migration tests for all discriminated unions, defaults, duplicate IDs, unknown fields, future versions and encoding rules. Example is illustrative, not full schema.
