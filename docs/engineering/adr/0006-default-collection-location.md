# ADR 0006: Default location for new collections

Status: accepted for the current native creation flow, 2026-12-05.

New collections are created under the user's Documents/Tavo/Collections directory by default. The destination remains visible in the creation sheet, and Advanced allows choosing another parent folder and assigning Finder tags. The parent directory is created only after the user confirms; an existing collection directory is never replaced. The collection remains a normal local folder and can be moved, shared, or versioned; existing collections are not relocated. A failure to add optional Finder tags is reported separately from successful collection creation.

This changes the prior save-panel-first interaction to reduce work for the common case while preserving an explicit location choice for Git and other workflows. macOS sandbox entitlements and persistent access grants for a future distributed build still require validation; this decision does not grant access outside the app's actual permissions.
