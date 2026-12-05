# 0004 — Variables, secrets and local state

Status: accepted (implemented and tested in Milestone 2). Date: 2026-12-05. Requirements: VAR-01–06, VAR-08, SEC-01, STORE-01, STORE-03, APP-02.

## Context

Requests need values that differ per machine and per target (hosts, tokens), without putting credentials in files shared through Git. The resolver must be the same for the preview, Send and `tavo send`. Collections are opened by path, and a copy of a collection can sit next to the original, so machine-local state needs an identity that is not the folder path or the shared collection id.

## Decision

**One resolver.** `VariableContext.assemble(collection:environmentID:overrides:globals:temporary:)` builds the scopes, highest first: temporary (CLI `--var`) > selected environment > collection > global. Both the app and the CLI call it, and `VariableContext.resolve(_:secrets:)` produces the request that is sent. Folder and request-local scopes are deferred to M3, together with folder settings; the scope list is ordered data, so they slot in without changing the resolver.
- Grammar: `{{name}}`, where names match `[A-Za-z_][A-Za-z0-9_.-]*`. `\{{` gives a literal `{{`. `{{ name }}` with spaces is text, not a reference. Dynamic values: `{{$uuid}}`, `{{$timestamp}}` and `{{$isoTimestamp}}`. Each distinct one gets a single value per send; an unknown `$name` is an error.
- Resolution: recursive, with cycle detection, depth limit 32 and a 1 MiB cap per expanded value. In a scope, the first enabled binding with a name wins; disabled bindings are ignored; an enabled empty value is valid. A machine-local override replaces the value of its own binding where it sits.
- Problems: missing, only disabled, secret not set on this Mac, Keychain unavailable, cycle, limit and the selected environment missing are distinct. **Any problem blocks Send** in the app and makes `tavo send` exit with 2. This is an owner-approved deviation from sending unresolved text verbatim. A selected secret that has no value shadows lower scopes; it does not fall through.
- Field-aware substitution:
  - in the URL before the path, raw;
  - in the path, `?`, `#`, spaces, non-ASCII and lone `%` are encoded, and valid `%XX` sequences are kept;
  - query rows are encoded once, by the existing encoder;
  - headers keep the CR/LF/NUL rejection;
  - JSON bodies are escaped inside string literals and inserted raw outside them, with a warning if the result isn't valid JSON;
  - other text bodies are substituted raw.

  **Owner-approved behavior change:** saved M1 requests whose text contains `{{name}}` or `\{{` now resolve, or are blocked.
- `RequestResolution` carries the request to send, a display copy (secret values masked, dynamic values as frozen), the references, the problems and warnings. `redact(_:)` masks every secret value in its raw, path-encoded, query-encoded, JSON-escaped and fully percent-encoded forms. The app and the CLI use it for every URL, header, redirect, warning and error they show. Responses are shown as received: a server can echo a secret, and Tavo does not claim otherwise.

**One frozen snapshot per Send.** On Send the model captures the draft, the assembled context (environment, bindings, overrides) and fresh dynamic values. Keychain values are then read off the main actor, and the request is resolved and executed. Switching environment, in any window, during a send changes nothing for it. The result keeps the resolution and the environment name it used, and the response, timeline and sent headers are shown from it.

**Shared schema v1 additions.** These are still v1, because nothing has been released.
- `VariableBinding {id, name, enabled, description, value | secret: true}`. A secret binding has no `value` key. A file that has one is read-only.
- `collection.json` gains `variables`. The golden bytes changed: a documented contract change.
- Environments are `environments/<slug>.env.json`: `{id, name, order, confirmBeforeSending, variables}`. A folder named `environments` is reported, not loaded.
- A value that only refers to variables, plus at most one scheme word (`Bearer {{token}}`), is not a credential, so saving it is never refused.

**Local state, private.** `~/Library/Application Support/Tavo/` is named after the product, not the bundle id. The directory is 0700 and each file 0600, written atomically.
- `local.json` holds, for each collection known to this Mac: its local id, manifest id, bookmark, path, active environment, overrides, and whether it is in the sidebar. It also holds the global variables. Removed collections are remembered, so adding one again finds its Keychain values.
- It is migrated once from M1's `UserDefaults` bookmarks. If it exists but can't be read, it is never overwritten and the user is told where it is.
- Opening a folder whose collection id this Mac already knows:
  - if the known entry's folder is missing, Tavo offers **Use This Folder** (relink), which keeps its Keychain values, overrides and environment;
  - if the known copy is still open, Tavo offers **Open as a Separate Copy**, which starts with none of them.
- **Active environment per collection, shared by all windows.** Owner-approved deviation from "per collection/window": per-window selection would let two windows send the same request to different targets. A scratch request can borrow an open collection's variables.
- Credential-looking values are never written silently to `local.json`. A global variable or local override whose name looks sensitive asks first: Store in Keychain, or plain text on this Mac only.

**Keychain.**
- Generic passwords in the login keychain: service `Tavo`; account `<localCollectionID>/<bindingID>` or `global/<bindingID>`; a readable label.
- `SecretStore` is a struct of four closures, the only new seam. It lets tests use an in-memory store and force failures.
- Presence checks (`contains`) don't read the value, so previews show `••••` without a prompt; values are read only for Send and Reveal.
- Order of operations, so a failure never loses a value or leaves half-done state:
  - **Marking a variable secret:** the Keychain write comes first, then the file is rewritten without the value. If the file write fails (for example on a conflict), the new Keychain items are deleted. Afterwards a warning says the old value may remain in Git history and should be rotated.
  - **Making a secret plain again:** the file is written first, then the Keychain item is deleted. If the delete fails, an unused item is left behind, and the user is told.
  - **Deleting an environment:** its Keychain items are kept, so restoring the file from the Trash restores the environment.
  - **Duplicating an environment:** the copy gets new ids, and copies secret values only when asked.
- The M1 credentials prompt gains **Store as Secrets**, which is now the default button. Each credential header or query value becomes a secret collection variable (Keychain first). The row then refers to it, keeping a scheme word (`Bearer {{authorization}}`), and the request is saved.

**CLI.**
- `tavo send` takes:
  - `--env NAME|ID`, which is an error with exit 2 if ambiguous or unknown;
  - `--var name=value`, which can be repeated;
  - `--secret-from-env name=ENV_VAR`, the path for CI.
- It reads `local.json` and never writes it.
- Overrides, globals and Keychain values apply only to collections the app knows. Secret values are never printed.

## Alternatives

- **Data-protection keychain:** fails without an entitlement backed by a provisioning profile (measured below).
- **Bundle id as the Keychain service:** the bundle id is still a placeholder, and renaming it would orphan every item.
- **Per-window active environment:** described above.
- **Sending unresolved `{{x}}` text verbatim:** hides mistakes, and was rejected by the owner.

## Evidence

- **Keychain spike, 2026-12-05, unsigned `swift test` runner, GUI login session:**
  - the login keychain write, read, presence check and delete all worked with no prompt, and the test items were removed;
  - the data-protection keychain (`kSecUseDataProtectionKeychain`) failed with -34018, "A required entitlement isn't present".
- **Tests:**
  - `VariableResolutionTests` and `RequestResolutionTests` cover precedence, overrides, empty, disabled and duplicate bindings, problem kinds, nesting, cycles, limits, escapes, dynamic values and field encoding, all against a capture server. They also check that the preview equals the captured request, and that redaction covers every encoded form.
  - `EnvironmentStorageTests`, `LocalStateTests`, `SendCommandTests` (CLI parity, exit 2, `--env` errors, secrets never printed), and `VariableWorkflowTests` (app).
  - `KeychainIntegrationTests` runs against the real login keychain with a unique service, only when `TAVO_KEYCHAIN_TESTS=1`.
- **Mutation checks:**
  - swapping precedence fails `higherScopesWinInOrder`, `aLocalOverrideReplacesItsBindingWhereItSits` and the CLI parity test;
  - disabling redaction fails the redaction tests;
  - skipping the Keychain rollback fails `aFileConflictAfterTheKeychainWriteRemovesTheNewKeychainItem`;
  - not freezing dynamic values fails `aDynamicValueIsGeneratedOncePerSendAndShownAsSent`.

## Consequences and limits

- **Keychain prompts:** an ad-hoc-signed app rebuilt with a different signature, and the `tavo` CLI (a different binary), may get a macOS Keychain access prompt for items another binary created. With no GUI session the read fails and is reported as "unavailable". This is **not yet measured** across binaries.
- **Credential detection** is a name heuristic; bodies are not scanned.
- Rollback: the resolver is pure and the schema additions are optional keys, so reverting means removing the `variables` keys and `environments/`.
