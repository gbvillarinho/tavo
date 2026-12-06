# Interoperability (IO-01–07)

Pipeline: detect format/version from content or directory manifest → parse into untrusted intermediate representation → validate limits/paths → map to canonical data model → build warnings and conflicts → show counts and preview → explicit destination/confirmation → staged commit → report result. No script execution, shell evaluation or schema fetch during preview. Reject archive traversal, symlinks outside root, recursive references and resource exhaustion. Use local schema references within authorized roots; remote references require explicit fetch or remain unresolved. For a new collection commit via same-volume staged directory rename; merging existing collections uses storage journal and conflict checks. Cancellation removes staging without harming originals. No partial import marked success.

| Format | Proposed support baseline |
|---|---|
| Tavo | version 1, semantic lossless native round trip; default excludes local state and secret values |
| Postman | collection v2.1 and v2.0 where fixtures verify mappings; companion environments; auth, disabled fields and scripts; export v2.1 |
| Bruno | versioned directory formats verified against upstream fixtures; preserve ordering, environments, auth and scripts; export supported subset |
| Insomnia | documented JSON export variants verified by fixtures; resources and parent IDs; export chosen compatible version |
| OpenAPI | 3.0/3.1 and Swagger 2.0 import; paths, methods, parameters, examples, servers, security and body media types; document unsupported constructs |
| HAR | 1.2 request/response mapping; sensitive fields warned/redacted by default; export explicit selected executions |
| cURL | parse supported flags/quoting without a shell; paste into URL offers conversion; no command substitution, pipes, shell execution, arbitrary @file reads |

Do not promise compatibility with untested variants. Maintain a per-field mapping matrix and fixture for each supported version, including duplicate keys where representable, query ordering, auth inheritance, multipart/file references, disabled rows and script compatibility. Unsupported data preserved as inert source metadata only if safe, otherwise report omission and affected entity. Imported literal credentials require explicit review and conversion to local secret references; do not blindly copy headers/body containing credentials into a shared folder. Preserve original input outside output only with permission. Warnings classify fatal, lossy, security and informational; show request/path, original field and recommended remedy. Export warns before overwrite, uses temp file + replace, and validates written result. Native and foreign round trips compare normalized semantic projections, not arbitrary byte equality. Never claim foreign export is lossless for incompatible features.

Generate cURL and Go/Swift/Python/JavaScript snippets with correct quoting, content type and disabled field behavior; placeholders for secrets by default. Include explicit warning if copying resolved credentials. Test malformed files, large fixtures, duplicate IDs, unsupported versions, canceled/failed commit, order preservation, binary file mappings and no network activity.

## Export (implemented, ADR 0008)

Export writes saved definitions only, from a snapshot read twice and checked again before publication. Secrets, this Mac's overrides and global variables are never written; secret bindings keep their names without values. Suspected credentials (values, disabled rows, URL user information and query, credential-named body fields, names) block export until the user exports a redacted copy; differences block until accepted; fatal findings (unreadable or unknown content, duplicate ids, interrupted operations in the selection) always block. Output is published by one rename from a staged sibling: new output exclusively, an existing file only as reviewed, an existing folder never.

Legend: **L** lossless, **C** converted with the same meaning, **W** written with a lossy finding, **U** unsupported (finding, value dropped), **X** never exported.

| Tavo | Tavo 1 | Bruno OpenCollection 1.0.0 | Postman v2.1.0 | Insomnia v4 | cURL |
|---|---|---|---|---|---|
| Hierarchy, ids | L | C (folders by directory, no ids) | L (`id`) | C (`fld_`/`req_` ids from Tavo ids) | n/a |
| Mixed folder/request order | L | W when a request precedes a folder | L | L (`metaSortKey`) | n/a |
| Method (custom, case) | L | C; W if not upper case | C; W if not upper case | C; W if not upper case | L |
| URL with references | L | C | C; W for path references | C (`{{ _.name }}`) | L, or shared values |
| Query rows, duplicates, disabled | L | C into URL + params | L | L | enabled rows only |
| Headers, duplicates, disabled | L | L | L | L | joined like URLSession |
| Text body and content type | L | C (json/xml/text, explicit header if needed) | C (raw + language, explicit header if needed) | L (`mimeType`) | `--data-raw` |
| Auth none / inherit | L | L | C (`noauth` / absent) | C (`{type: none}` / `{}`) | n/a |
| Collection variables | L | C (`request.variables`); W duplicates | C (`variable`); W duplicates | C (base environment); W disabled, duplicates | shared values only |
| Environments, order | L | C (file name is the name); W order | C (one file each); W order | C (sub-environments) | one, shared values only |
| Secret bindings | name only | `secret: true`, no value | `type: secret`, empty | empty; W | placeholder |
| Variable descriptions | L | L | L in the collection; W in environments | W dropped | n/a |
| Confirm before sending | L | W | W | W | n/a |
| Dynamic values | L | C (`$guid`, `$timestamp`, `$isoTimestamp`) | C | C (`{% uuid %}`, `{% now %}`) | template, or one snapshot |
| Literal `\{{` text | L | W ambiguous | W ambiguous | C (`{% raw %}`); fatal if impossible | written as sent |
| Keychain values, overrides, globals | X | X | X | X | X |

Formats checked: Bruno with its own 4.4.0 reader (opt-in test, `scripts/interop/bruno-reader.sh`). Postman (12.39.6 desktop shape) and Insomnia (format 4) only against their documented structures; their importers have not been run. Deferred for export: native ZIP, Insomnia v5, legacy `.bru`, attachments, scripts and credential auth types.

## Import (implemented, ADR 0009)

Import reads a file, a folder or clipboard text, detects the format from the content, and previews counts and findings before anything is written. Nothing in the input is run, fetched or sent. Recognized credentials become secret variables with Keychain values by default, or stay as text only when chosen (security finding). Recognition is heuristic. A new collection appears by one exclusive rename from a staged sibling. An import into an open collection adds one new folder (or one request) and its environments in one journaled operation, with fresh ids, distinct environment names and an explicit choice for collection variables with the same name.

Legend: **L** kept, **C** converted with the same meaning, **W** imported with a lossy finding, **U** not imported (finding), **X** never imported.

| Source | Tavo 1 | Bruno `.bru` / OpenCollection YAML | Postman v2.0 / v2.1 | Insomnia v4 / v5 | OpenAPI 3.0–3.1, Swagger 2.0 | HAR 1.2 | cURL |
|---|---|---|---|---|---|---|---|
| Hierarchy, order | L, ids kept | C; folders before requests, by `seq` | L | C (`metaSortKey` / `sortKey`) | C: one folder per first tag | flat, log order | one request |
| Names, descriptions | L | C (`docs`) | L | L (`description` / `meta.description`) | C (summary or operationId, description) | C (method + host/path) | C |
| Method, URL | L | L | L; path variables written into the URL | L; `pathParameters` written into the URL | C: `{{baseUrl}}` + path, `{{param}}` path variables | L (literal) | L; schemeless gets `http://` |
| Query rows, duplicates, disabled | L | L | L | L | C: required or exemplified rows enabled | L (recorded encoding) | L |
| Headers, duplicates, disabled | L | L; collection/folder headers prepended (W) | L | L; folder headers prepended (W) | C from parameters | L minus Host, Content-Length, pseudo-headers (info) | L |
| Text, JSON, XML, form bodies | L | C | C (raw, urlencoded); disabled form fields W | C (`mimeType`, params) | C from examples only | L | C (`-d`, `--data-raw`, `--json`, `--data-urlencode`) |
| GraphQL body | n/a | C (JSON POST) | C | C | n/a | n/a | n/a |
| Multipart, file, binary bodies | n/a | U | U | U | U | U | U (`-F`, `-T`, `@file`) |
| Auth none / inherit | L | L | L (`noauth` / absent) | L | C (`security: []`) | none | none |
| Bearer, Basic, API key | n/a | C to header/query rows | C | C | C to rows referencing secret variables | n/a | C (`-u`, `--oauth2-bearer`) |
| OAuth 2, Digest, AWS, NTLM… | n/a | U | U | U | W (OAuth 2 / OIDC as Bearer) | n/a | U |
| Collection variables | L | L (disabled kept) | L | C (base environment, nested names flattened) | C (servers, path parameters, security) | none | none |
| Environments | L | L (named by file) | C (companion files in an export folder) | C (sub-environments) | C (one per server) | none | none |
| Secrets | L (names; values never in files) | C (`vars:secret`, `secret: true`), no value | C (`type: secret`) | C (`confidentialKeys`) | C (no value) | n/a | n/a |
| Dynamic values | L | C (`$guid`, `$timestamp`, `$isoTimestamp`) | C | C (`{% uuid %}`, `{% now %}`) | n/a | n/a | n/a |
| Other template tags, `process.env` | n/a | W | W | W (escaped as literal text) | n/a | n/a | n/a |
| Scripts, tests, assertions, examples | n/a | X (finding) | X (finding) | X (finding) | n/a | X | n/a |
| Saved responses, cookies, timings | n/a | U | U (info) | U (info) | n/a | U (info) | n/a |

How each version was checked is in ADR 0009. Postman and Insomnia fixtures were written from their documented structures; neither application was run to produce them.
