# Native interaction specification (APP, VAR, IO, RESP)

The owner supplies final visual designs. This document specifies interaction, not a finished visual identity. Use Finder/Xcode conventions. The window is a native toolbar + navigation sidebar + tabbed editor + response pane, with optional inspector. Resize/collapse panes; horizontal and vertical response layout; preserve layout per window. No mandatory onboarding. First launch presents a scratch request with obvious Open Collection and Import actions; recent collections optional, never loaded from remote services.

| Surface | Behavior and states |
|---|---|
| Main toolbar | Active collection/environment, search, visible Send/Cancel beside URL; environment editing in context; settings via native menu |
| Sidebar | Collections, nested folders/requests, protocol/method labels, search, create/import, rename, duplicate, drag/drop, favorites; empty, loading, missing folder and conflict states. A persistent New menu in the sidebar provides New Request, New Collection and Open Collection, including when no collection is open. Collections are expandable rows with a visible add menu and context actions for a new request or folder; empty collections offer Add Request. Folder context menus offer the same creation actions. |
| Tabs | Open/reorder/close/reopen, dirty/save failure indication, per-tab draft/response/scroll, multiple windows; explicit close handling for unresolved dirty state |
| No selected request | When the last tab is closed, show actions for New Request and Open Collection, with their existing shortcuts; offer Reopen Closed Tab when available. First launch continues to open a scratch request. |
| Scratch requests | A scratch request can be deleted from its sidebar context menu. Confirm before discarding edited work; deletion closes the request in every window. A restored empty window stays empty. |
| HTTP editor | Method/URL, Params, Headers, Body, Auth, Scripts, Settings; ordered editable rows and bulk paste; inline validation without modal interruption |
| Response | Status, time, size, Body/Headers/Cookies/Timeline; Pretty/Raw/Preview; search, copy, save, compare; clear partial/truncated/canceled/stale labels |
| Environment | Toolbar selector, local override/secret markers, manager table, inline variable popover showing source and edit/create action |
| Import/export | Native file picker or paste; format detection, preview counts, warnings/conflicts, destination, progress/cancel, report; do not auto-send |
| Protocol editors | GraphQL document/variables/schema; WebSocket message console; SSE event log; gRPC service/method and send/half-close controls |
| Auth/settings | Auth inheritance source, editable controls, OAuth lifecycle, client certificate and cookie managers, advanced TLS/proxy tucked into settings |
| Runner | Selection, environment, dataset/repeats, start/cancel, per-request assertions and summary, report export |
| History | Filter by date/request/status, reopen configuration if retained, inspect/delete; replay explicit only |
| Search/palette | Search requests by name/path/method and commands; keyboard navigation; no need to memorize commands to use app |
| Preferences | Native Settings window: appearance, editor, transport defaults, history/limits, privacy, shortcuts, about |

Creating a request from a collection or folder immediately writes a new untitled request in that destination and opens a pinned tab; failures remain visible and do not open a nonexistent request.

The New Collection sheet focuses the name, shows the default destination, and reveals folder selection and optional Finder tags under Advanced. Creation errors remain visible with the entered name and chosen location; cancellation creates nothing.

For each screen design include empty, loading, success, error, disabled, cancellation, partial, conflict and keyboard-focus behavior where relevant. Errors identify issue, affected field and recovery action; destructive irreversible changes confirm; reversible changes prefer undo. Use native open/save panels and context menus. Keep common commands within two deliberate actions from relevant context. Never claim saved until durable write completed. No password/account UI for Tavo. Test on 13-inch MacBook with sidebar visible and at larger window sizes; compact layouts may hide secondary inspector, not Send or environment selection.
