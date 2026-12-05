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
