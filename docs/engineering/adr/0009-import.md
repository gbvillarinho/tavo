# ADR 0009: Import

Status: proposed, 2026-12-06. These are working defaults awaiting owner approval: credential handling (Keychain by default, plain text only when chosen), "one new folder" when importing into an existing collection, and the import sheet's layout. They were built from the owner's import request.

## Context

IO-01, IO-02 and IO-05 ask for import from Tavo, Bruno, Postman, Insomnia, OpenAPI/Swagger, HAR, cURL and variable files. The import must report incompatibilities, never run imported content, never put recognized credentials into versionable files silently, and never harm existing collections. Imported content is untrusted input.

## Decision

- **Pipeline** (`TavoKit/Import`): `Importer.plan(source, options)` reads a file, a folder or text, detects the format from the content (or the folder's manifest), maps it into an `ImportDraft`, and has `ImportBuilder` turn that into Tavo documents plus findings. Nothing is written at this stage. `ImportPlan.prepareNewCollection` / `prepare(into:parent:variables:)` fix ids, names and conflicts. `CollectionStore.createImported` / `commitImport` write the result. The app and `tavo import` share all of it.
- **Findings** reuse export's `ExportFinding` (`typealias ImportFinding`): fatal, security, lossy and info. Each names the entity and field, never a value. The app and the CLI require lossy findings to be accepted before writing.
- **No execution**: scripts, tests, assertions and chained-response tags are reported, never imported or run. cURL is split by a POSIX-quoting tokenizer that refuses `$(…)`, backticks, `$VAR`, pipes, `;`, `&&` and redirection, and never reads `@file` arguments. OpenAPI `$ref`s resolve only inside the document (cycle- and depth-limited); external references are reported and never fetched. No network use at all.
- **Input limits**: 64 MiB per file, 20,000 directory entries, 32 levels of folders, 128 levels of JSON/YAML nesting. Files are opened with `O_NOFOLLOW` and must be regular UTF-8 files. Links and special files inside a folder are skipped and reported. Only the user's chosen top-level path is resolved. The YAML reader is a deliberate subset: block and flow collections, every scalar style, the YAML 1.2 core schema. Anchors, aliases, tags, complex keys, several documents and duplicate keys are refused with a reason.
- **Auth**: Tavo's model has only inherit/none. Bearer, Basic (literal credentials only) and API key (header or query) are converted into the equivalent header or query row on each request that inherits them, which keeps the wire meaning. Other kinds (OAuth 2, Digest, AWS, NTLM…) are reported, and the request keeps its explicit rows.
- **Unsupported bodies** (multipart, file, binary) are reported and the request is imported without a body. GraphQL bodies become their JSON POST form. Folder-level variables, which Tavo doesn't have, are reported.
- **Credentials**: rows, URL user information, URL query values, credential-named body fields and variable values are recognized by `ExportPrivacy`'s name and pattern rules, and so are values the source marks secret. The default (`.secrets`) turns a recognized row into a reference to a new secret collection variable whose value goes to the Keychain (the scheme word stays: `Bearer {{name}}`). A source-declared secret becomes a Tavo secret. Credentials that can't be turned into a reference (URL user information, body fields) are removed and reported. `.plainText` keeps everything as written and adds a security finding per value. Recognition is heuristic, and the sheet says so. The CLI has no Keychain access: secrets are created without values and the report says how many need one.
- **Destinations**:
  - **New collection**: built in a hidden staging sibling and published with one exclusive `renamex_np(RENAME_EXCL)` (shared with `CollectionStore.create`). An existing folder is never replaced; cancellation or failure removes only the stage. A Tavo collection keeps its ids, and when this Mac already knows the id it is added as a separate copy.
  - **Existing collection**: every id is regenerated. Folders and requests go into one new folder named after the import (renamed "Name 2" on a sibling clash); a single request is added as is. Environments are added with distinct names. Collection variables with the same name follow an explicit choice (keep existing, or use imported) and are listed as conflicts before Import. The new folder and environment files are one journaled operation; changed collection variables are saved first and restored if it fails. Keychain values for new secrets are written first and removed on failure; a value replacing an existing secret is written only after the files are, so a failure never loses the old value.
- **Postman export folders** (one `*.postman_collection.json` plus `*.postman_environment.json`) import as one collection with its environments.
- **Descriptions**: `description` was added to the collection, folder and request documents (written only when non-empty, so existing files keep their bytes). Exporters now write it for Postman, Bruno and Insomnia, and export's privacy review scans it.
- **App**: File ▸ Import… (⇧⌘I) and Import from Clipboard (⌥⇧⌘I), the same two items in the sidebar's New menu, `NSOpenPanel` for files and folders. One sheet shows the detected format, counts, findings by severity, the credentials choice (only when credentials were recognized), the destination (new collection with name and location, or an open collection), the conflicts with the variable policy, then success or failure. Pasting a curl command into the URL field fills the request (method, URL, query, headers, body) without sending or saving it; Edit ▸ Undo restores the previous request, and dropped parts are listed.
- **CLI**: `tavo import <path|-> (--output <dir> [--name] | --into <collection>) [--variables keep|replace] [--credentials secrets|plain] [--check] [--allow-lossy] [--report text|json]`. Exit codes: 0 imported or check passed, 1 destination or write failure, 2 usage error, unsupported input or an unaccepted finding, 3 unreadable or malformed input, 130 interrupted.

## Format versions and how they were checked

| Format | Versions | Fixture source |
|---|---|---|
| Tavo | schema 1, collection folder or `.env.json` | `ExportFixture` round trip, ids kept |
| Bruno | `.bru` (bruno.json) and OpenCollection YAML | hand-written `.bru` source re-serialized by Bruno 4.4.0's own `@usebruno/filestore` (`scripts/interop/bruno-fixtures.js`), both layouts |
| Postman | Collection v2.0.0, v2.1.0; environment and globals; v1 refused | authored from the v2.0/v2.1 schemas and the desktop export shape; the Postman app was not run |
| Insomnia | export format 4; v5 YAML `collection.insomnia.rest/5.0` and `environment.insomnia.rest/5.0` | authored from the documented shapes and Kong/insomnia's `import-v5-parser.ts`; Insomnia was not run |
| OpenAPI | 3.0.x, 3.1.x (JSON or YAML); Swagger 2.0 | Petstore-style documents |
| HAR | 1.1, 1.2 | Chrome DevTools export shape |
| cURL | one command, bash quoting | Tavo's own `snippet(.curl)` round trip plus browser-copied shapes |
| Variables | `.env`, flat JSON object | hand-written |

Round trips Tavo → Postman/Bruno/Insomnia → Tavo through the existing exporters compare what would be sent (tree, order, method, URL, query, headers, body). They differ only where the export already reported a loss: literal `\{{` in Postman/Bruno, mixed folder/request order in Bruno, and collection secrets in formats without them.

## Consequences

Inherited credential auth becomes explicit rows on each request. That keeps what is sent, but changing a token later means editing the variable, not a folder setting. When Tavo gains auth modes, the builder should map to them instead. Postman and Insomnia compatibility rests on documented structures until their apps are used to produce fixtures.

## Alternatives

- A generic import/export abstraction: rejected. The formats share only findings, templates and naming helpers, which are reused directly.
- Merging an import into the existing tree by name: rejected as silent merging. One new folder keeps everything that was there untouched.
- Storing unknown fields as inert metadata: not done. Tavo files refuse unknown keys (ADR 0002), so omissions are reported instead.
