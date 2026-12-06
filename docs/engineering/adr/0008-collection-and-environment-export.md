# ADR 0008: Collection and environment export

Status: proposed, 2026-12-05. Two product choices are owner decisions: directory-first native export, and "redact or cancel" for suspected credentials. Format targets, CLI flags and the sheet are working defaults awaiting approval.

## Context

IO-03 and IO-04 ask for failure-safe native export, cURL, and practical Postman, Bruno and Insomnia exports with documented versions and differences. Export sends collection data outside Tavo's folder, so it touches the non-negotiables: no secrets, local overrides or globals in shared files, no silent loss, no overwrite without consent.

## Constraints

- Saved, shareable definitions only: the files on disk, never unsaved drafts, Keychain values, this Mac's overrides or global variables.
- One pipeline for the app and the CLI: the same selection, privacy review, mappings, findings and publication.
- Nothing is written until the user (or the CLI flags) accepts every finding that changes what a recipient gets.

## Decision

- **Pipeline** (`TavoKit/Export`): `ExportSource.capture` reads the collection twice and requires the same result (an edit during the read is refused), resolves the selection by shared id (a folder or request brings its ancestors as context and the collection's own settings), and turns unreadable files, unknown fields, duplicate ids and unrecovered journal operations inside the selection into fatal findings. `Exporter.plan` builds the exact output in memory with every finding; `ExportPublisher.publish` writes it.
- **Findings** are fatal, security, lossy or info, each naming the entity and field, never a value. Fatal always blocks; security blocks unless the copy is redacted; lossy blocks unless accepted.
- **Privacy**: names, variable values and descriptions, header and query rows (disabled ones too), URL user information, URL query pairs and path segments, and JSON, XML and form bodies are scanned for credential patterns and credential-named fields. A value that is only a reference (`{{token}}`, or a documented scheme plus one reference) is not a credential. The redacted copy empties flagged values, drops user information and empties a flagged body; it never keeps a partial body. Secret bindings are written as names without values in every format.
- **Formats**: Tavo schema 1 (canonical files; a directory, or one `.env.json` for one environment); Bruno OpenCollection 1.0.0 unbundled YAML directory, checked with Bruno 4.4.0's own `@usebruno/filestore` reader; Postman Collection v2.1.0 plus environment files in the Postman desktop shape (12.39.6), with no fabricated `_postman_exported_at`/`_postman_exported_using`; Insomnia export format 4 JSON; cURL for one request. Output is deterministic: same files, same bytes, same findings.
- **Publication**: staged in a hidden sibling (`.<name>.<uuid>.tavo-export`) created exclusively without following links, every file `fsync`ed and read back, the directory `F_FULLFSYNC`ed, the source revalidated, then one `renameatx_np`: `RENAME_EXCL` for new output, or a plain rename only over the regular file whose fingerprint the user reviewed (its permissions are kept). Existing folders are never replaced; links, the source folder and paths inside it are refused. Cancellation or failure removes only Tavo's own stage.
- **cURL**: `curl -q --globoff --proto '=http,https' --proto-redir '=http,https' --location --max-redirs 10`, then `--url`, `-H` and `--data-raw`, each a single-quoted word. `-q` keeps the user's `.curlrc` out; `-X` is written only when curl wouldn't infer the method. The request is validated as Tavo validates a send (token method, header names, no line breaks or NUL, single-value headers, no GET/HEAD body); repeated headers are joined as URLSession sends them. References stay `{{name}}` by default; `--resolve-shared` substitutes shared literal values only (secrets stay placeholders, no Keychain read).
- **CLI**: `tavo export --collection <dir> [--folder|--request|--env …] [--include-env all|none|…] [--format tavo|bruno|postman|insomnia|curl] [--output <path>] [--check] [--report text|json] [--allow-lossy] [--redact] [--replace] [--resolve-shared]`. Exit 0 exported or check passed, 1 destination or write failure, 2 usage or unaccepted finding, 3 unreadable or inconsistent collection, 130 interrupted. The command goes to stdout; the report goes to stderr, or JSON to stdout when stdout doesn't carry the command.
- **App**: Export Collection… (sidebar collection menu, File ▸ ⇧⌘E for the selected request's collection), Export Folder…, Export Request… and Copy as cURL… (sidebar), Export Environment… / Export All Environments… (Environments and Variables, after pending variable writes finish). One sheet: format, environments to include (or, for cURL, references vs. shared values), counts, "Saved versions • N edited requests excluded", findings grouped by severity, toggles to redact and to accept differences, then a save panel, publication off the main actor and Show in Finder.

## Bruno findings (4.4.0, from its bundled sources)

Collection `opencollection.yml`, `folder.yml` per folder, one `.yml` per request, `environments/*.yml`. An environment's name is its **file name**, not its `name` key, so Tavo names the file exactly and reports when it can't. A missing `auth` means none and the string `inherit` means inherit. Collection variables live under `request.variables`; disabled rows are `disabled: true`; secret environment variables are `secret: true` without a value. Folders and requests are ordered separately (`seq`), so a request placed before a folder is a lossy finding. Dynamic values map to `{{$guid}}`, `{{$timestamp}}` and `{{$isoTimestamp}}`.

## Alternatives

- Writing straight into the destination: a failure leaves partial output. Rejected for the staged rename.
- Zip archives for native export: not versionable and not openable as a collection. Deferred.
- Exporting with secret values on request: the Keychain is the only place for secrets, and the prompt to include them invites leaks into Git. Rejected; cURL from the editor keeps its explicit Include secret values.
- A save panel accessory for all options: the findings need room and must update as options change. The sheet then a plain save panel was chosen.

## Deviations from the plan

- Artifacts are built in memory, then written, not streamed: export sizes are collection-sized, and in-memory planning lets the review show exactly what will be written.
- Postman and Insomnia output is checked only against their documented shapes: Postman bundles its collection SDK minified with no usable reader, and Insomnia is not installed here. Neither app's import was run.
- cURL follows redirects (`--location`) as Tavo does, but keeps a `-X` method on every redirect where Tavo switches to GET after 303; this is reported as a note.

## Evidence

`make test` (TavoKit 157, app 76) including native round trips, determinism, selection and revalidation, canary scans over every format and report, foreign structure and findings, YAML escaping, publication safety (existing folder, reviewed replace, changed file, overlap, link, cancellation, read-only parent), cURL argv and a local capture server with a hostile `~/.curlrc`, CLI exit codes and streams, and app tests for unsaved edits and Keychain values. `scripts/interop/bruno-reader.sh` prepares Bruno's reader from the installed app; `TAVO_BRUNO_READER=… swift test --filter brunoReaderParsesTheExport` passed against Bruno 4.4.0. Mutation: dropping ancestors fails `folderSubsetKeepsItsAncestorsAndTheCollectionSettings`; the JSON-body canary failed before the nested-object fix.

## Consequences

- Recipients get a working collection in each format, with every difference listed before export.
- `RequestSnippet`'s cURL output changed (hardened preamble, `--url`, grouped headers); its tests were updated as a contract change.
- Deferred: native ZIP, Insomnia v5 YAML, legacy `.bru`, OpenAPI and HAR export, file attachments, scripts and credential auth types (not yet in the model).
- Rollback: remove `TavoKit/Sources/TavoKit/Export`, `TavoCLI/ExportCommand.swift`, the app's `ExportSheet` and menu items, and restore the previous `curlCommand` formatting.

Requirements affected: IO-02, IO-03, IO-04, IO-06 (cURL), IO-07.
