# Variables (VAR-01–08)

One pure resolver used by GUI, CLI and runner. Proposed syntax `{{name}}`, case-sensitive, names `[A-Za-z_][A-Za-z0-9_.-]*`; dots are literal name characters, not object paths. `\{{name}}` is literal interpolation syntax; define backslash escaping in tokenizer and test parity. No expression evaluation or network side effects in resolver. Resolve recursively with cycle detection, max depth 32 and bounded expansion (initial cap 1 MiB per expanded scalar, configurable within limits). Missing/disabled/secret unavailable are distinguishable. Disabled bindings are ignored; enabled empty string is a valid value.

Precedence highest first: execution temporary > request-local > nearest folder > selected environment > collection > global. Machine-local override replaces the value of its own binding, not a separate global precedence tier. A selected missing secret shadows lower scopes and fails. Explicitly qualified references, if added, must have documented grammar; baseline does not invent them. Global values and request-local values that are not shared are in private local storage. Shared folder variables are in folder manifest. Scope/origin is traceable for every substitution.

Dynamic tokens `{{$uuid}}`, `{{$timestamp}}` (Unix seconds), `{{$isoTimestamp}}` use one generated value per distinct dynamic token per snapshot. New execution generates new values; preview is clearly illustrative until frozen. Resolve raw values first then encode according to field: URL path segments and structured query items once; raw URL preserved except substitutions using component-aware encoding; headers reject CR/LF; JSON templates support typed insertion only in an explicit mode, otherwise string escaping within JSON strings and validate final JSON. No accidental double percent-encoding. Binary body bytes are not interpolated. Preserve raw mode for deliberate malformed payload tests without silently changing content.

Response extraction: explicit JSONPath/header selection, preview value, choose temporary or persistent scope and secret handling; no implicit resend. Persisted extraction requires authorized scope mutation, atomic save, and visible errors. Resolver traces mask values marked secret and propagated secret-derived values. Never cache secrets in shared artifacts. On Send freeze selected environment, bindings, auth/settings, dynamic values and referenced payload state; file uploads use an opened/staged source and detect invalidation. Pre-request script operates only on its execution copy; final preview/diagnostics distinguish planned and actual data.

Tests: precedence across every scope; empty/disabled; nested/cyclic; escaping, Unicode, percent encoding and injection; deterministic fixed clock/RNG; GUI/CLI parity; concurrent edits; unavailable Keychain; redaction of derived values.

## Implemented (Milestone 2, [ADR 0004](../engineering/adr/0004-variables-secrets-and-local-state.md))

- **Scopes:** temporary (CLI `--var`) > selected environment > collection > global, with local overrides. Request-local and folder scopes arrive with folder settings in M3.
- **Grammar, limits and dynamic values:** as above. Each distinct dynamic value is generated once per send, and previews show it as written.
- **Unresolved references block Send.** This is an owner-approved decision. The message names each variable and why it failed: missing, disabled, secret not set on this Mac, Keychain unavailable, cycle, limit, or the selected environment deleted. In the CLI the same cases exit with 2.
- **Encoding:** values before the URL path are inserted raw; path values are encoded without double-encoding valid `%XX` sequences; query rows are encoded once; headers reject CR/LF; JSON bodies are escaped inside strings, with a warning when the result is not valid JSON; other text is substituted raw. Typed JSON insertion and raw mode are not implemented.
- **Saved requests from M1:** text containing `{{name}}` or `\{{` is now interpreted. This is an owner-approved change.
- **Where it shows in the app:**
  - URL, header, parameter and body fields underline references; a dotted red underline marks a problem. Hovering shows the value (masked if secret) and its source.
  - Typing `{{` completes names.
  - Clicking a reference shows its details, Reveal, or Set Value for a missing secret.
  - "Create Variable from Selection…" turns selected text into a variable.
  - The Variables inspector (⌥⌘0) has editable sections for the selected environment, the collection's other environments (collapsed into one line), the collection and globals. Rows the request reads are marked in place: the dot's tooltip gives the value sent and its source, or why a definition is not sent (shadowed, disabled, or another environment). References that no visible scope defines are listed above the sections, with Create Variable. The selected environment alone supplies environment values when sending; Global is collapsed by default.
- **Snapshot:** Send freezes the variables in effect and the dynamic values. The response keeps the resolution it was sent with, and everything shown from it masks secret values and their encoded forms. A response body is shown as received: a server can echo a secret.
- **Not yet implemented:** response extraction (VAR-07), scripts, and the runner.
