# Glossary

- Workspace: local grouping of references to collection directories, with machine-specific state.
- Collection: portable directory containing canonical request definitions, folders, environments and shared settings.
- Request: persisted protocol-specific configuration, identified independently of its name/path.
- Scratch request: local draft that does not belong to a collection until saved.
- Environment: named set of variables selectable per collection/window context.
- Local override: machine-private value, not part of the shared collection.
- Secret reference: portable opaque identifier with a machine-local Keychain value.
- Execution snapshot: immutable effective configuration at the point Send/Run is initiated.
- Execution: one invocation or streaming session, independent of mutable editor state.
- History: optional machine-local execution metadata and explicitly retained bodies.
- Import plan: validated staged conversion with conflicts and warnings, before commit.
- Capability: supported behavior of a selected transport or interchange format; absence must be visible.
