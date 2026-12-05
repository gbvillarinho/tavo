# ADR 0007: Environments and Variables in a sheet

Status: accepted, owner decision, 2026-12-05. Supersedes the "manager in the Variables inspector" part of [ADR 0004](0004-variables-secrets-and-local-state.md) and of the M2 environment spec.

## Context

The Variables inspector (a trailing column, 280–520 pt) held every environment of the request's collection, the collection's variables and Global, stacked. At that width values were truncated, each environment was a nested list, and only the current request's collection could be managed. The owner asked for a larger, global manager that disables the toolbar's environment menu while it is open and has its own collection selector.

## Decision

- Environments and variables are managed in a window-modal **sheet** (`VariablesManager`), opened from the toolbar (curly-braces button), View ▸ Environments and Variables… (⌥⌘0), the environment menu's Manage Environments…, a sidebar collection's Edit Variables… (on that collection), a reference popover's Manage Variables…, and the Show Variables button of a blocked send. It opens on the request's collection and, from a reference, on the scope that supplies it.
- Layout: a collection menu and a filter at the top; on the left the collection's environments (+ below the list to add, as in other macOS lists, since a button in a sidebar section header is out of reach of the keyboard and VoiceOver; drag or Move Up/Down to reorder; a context menu), then Collection Variables and Global; on the right the chosen scope's variables in Name/Value columns ending in a blank row that adds a variable. The environment the toolbar selects carries a check. Edits are written as before (on submit or focus loss), so the sheet has Done and no Cancel.
- A native sheet, without a custom blur: it makes the window behind it inactive, toolbar included, which is what disables the environment menu; it keeps Escape/Return, focus containment and VoiceOver behavior.
- The inspector is removed. What it gave beside the request moves to the reference popover: a plain-text value is edited in place and written where the value that is sent comes from (the selected environment, the collection, Global, or this Mac's override). Unresolved references stay visible through the red underline, the popover's Create Variable and the blocked-send banner; rows the request reads are still marked inside the sheet for its own collection and Global.
- Questions and notices about variables are presented on the sheet while it is open, since the window behind it can't present them.
- Variable rows are a stack, not a List, so Tab reaches every field (a table view breaks the key view loop).
- The sheet is not restored at launch. Session files written with the old `showsInspector` key still load; the key is ignored.

## Alternatives

- Keep the inspector and add the sheet: two places to edit the same values. Rejected for repetition, which the owner had already removed from the inspector.
- A separate (utility) window: keeps the request visible but does not disable the environment menu and can drift out of sync with the window it belongs to.
- A custom overlay with blur: looks like a web modal and loses native sheet behavior.

## Consequences

- The request is hidden while managing variables; quick edits happen in the popover instead.
- Spec acceptance "edit without losing editor selection" holds: the sheet doesn't change the editor's selection, and the popover edits beside it.
- Rollback: restore `VariablesInspector` from git history (it was renamed to `VariablesManager.swift`) and `WindowSession.showsInspector`.

Requirements affected: VAR-02, VAR-04, VAR-05, VAR-08.
