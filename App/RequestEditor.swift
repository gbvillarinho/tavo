import Foundation
import Observation
import TavoKit

/// What the sidebar can select. Requests are keyed by workspace collection, because copied
/// collections share request ids.
enum SidebarItem: Hashable {
    case scratch(UUID)
    case request(collection: UUID, request: UUID)
}

enum SavePrompt: Identifiable {
    /// Credential-like values were refused; `pending` is retried with the user's choice.
    case sensitive(names: [String], pending: PendingSave)
    case conflict(message: String, pending: PendingSave)
    case failed(String)

    var id: String {
        switch self {
        case .sensitive: "sensitive"
        case .conflict: "conflict"
        case .failed(let message): message
        }
    }
}

struct PendingSave {
    var document: RequestDocument
    var collection: UUID
    var folder: UUID?
    /// The editor's name when the save was requested. If the draft is renamed before the save
    /// completes, that newer name is kept. It differs from `document.name` for "save as copy".
    var draftName: String

    init(document: RequestDocument, collection: UUID, folder: UUID?, draftName: String? = nil) {
        self.document = document
        self.collection = collection
        self.folder = folder
        self.draftName = draftName ?? document.name
    }
}

/// One open request: its editable draft, the last saved version, and its executions.
@Observable
final class RequestEditor: Identifiable {
    enum Phase {
        case idle
        case running
        case finished
    }

    private(set) var item: SidebarItem
    var draft: RequestDocument
    /// The version on disk; `nil` for a scratch request.
    private(set) var saved: RequestDocument?
    /// Why the file can't be written (and maybe not sent); shown above the editor.
    private(set) var restriction: Restriction?

    private(set) var phase = Phase.idle
    /// The most recent execution, whatever its outcome.
    private(set) var lastExecution: HTTPExecution?
    /// The most recent execution that produced a response. Shown, labelled as previous, when a later one fails.
    private(set) var lastResponse: HTTPExecution?

    var savePrompt: SavePrompt?
    var isPresentingSaveSheet = false

    private var task: Task<Void, Never>?
    private let executor: HTTPExecutor

    var id: SidebarItem { item }

    init(item: SidebarItem, document: RequestDocument, saved: RequestDocument?, restriction: Restriction?, executor: HTTPExecutor = HTTPExecutor()) {
        self.item = item
        self.draft = document
        self.saved = saved
        self.restriction = restriction
        self.executor = executor
    }

    var isScratch: Bool { saved == nil }

    /// Scratch requests count as unsaved once they contain anything.
    var hasUnsavedChanges: Bool {
        guard let saved else { return draft.http != HTTPRequest() }
        return draft != saved
    }

    var isRunning: Bool { phase == .running }

    var canSend: Bool {
        if case .unsupportedContent = restriction { return false }
        return !isRunning
    }

    /// The result was produced by a request that differs from the current draft.
    var resultIsStale: Bool {
        guard let request = lastExecution?.request else { return false }
        return request != draft.http
    }

    /// Sends a snapshot of the draft; later edits don't affect the request in flight.
    @discardableResult
    func send() -> Task<Void, Never>? {
        guard canSend else { return nil }
        let snapshot = draft.http
        phase = .running
        let task = Task { [executor] in
            let execution = await executor.execute(snapshot)
            finish(execution)
        }
        self.task = task
        return task
    }

    func cancel() {
        task?.cancel()
    }

    private func finish(_ execution: HTTPExecution) {
        lastExecution = execution
        if execution.response != nil { lastResponse = execution }
        phase = .finished
        task = nil
    }

    /// Binds the editor to the file it was saved to. The rest of the draft is kept: it may hold values
    /// that were left out of the file (credentials) or edits made while the save was in progress.
    /// The saved name is adopted only if the draft still has `submittedName`; otherwise the user renamed
    /// the request meanwhile, and that edit wins (and shows as unsaved).
    func didSave(_ entry: RequestEntry, in collection: UUID, submittedName: String) {
        item = .request(collection: collection, request: entry.id)
        saved = entry.document
        draft.id = entry.document.id
        if draft.name == submittedName { draft.name = entry.document.name }
        draft.order = entry.document.order
        restriction = entry.restriction
    }

    // MARK: URL field

    /// The URL with the enabled query rows appended, as the URL field shows it. `&`, `#` and, in names,
    /// `=` are shown percent-encoded (as they are sent), so the text parses back into the same rows.
    var displayURL: String {
        let (base, fragment) = Self.splitFragment(draft.http.url)
        let pairs = draft.http.query.filter { $0.enabled && !Self.isBlank($0) }
            .map { Self.escape($0.name, isName: true) + "=" + Self.escape($0.value, isName: false) }
        let query = pairs.isEmpty ? "" : (base.contains("?") ? "&" : "?") + pairs.joined(separator: "&")
        return base + query + (fragment.map { "#" + $0 } ?? "")
    }

    /// Applies text typed in the URL field. Enabled rows are replaced in order. Disabled and blank rows
    /// keep their positions because the field doesn't show them.
    func setDisplayURL(_ text: String) {
        let (url, parsed) = Self.parse(text)
        if url != draft.http.url { draft.http.url = url }
        var rows: [KeyValue] = []
        var remaining = parsed[...]
        for row in draft.http.query {
            if !row.enabled || Self.isBlank(row) {
                rows.append(row)
            } else if let next = remaining.popFirst() {
                var updated = row
                updated.name = next.name
                updated.value = next.value
                rows.append(updated)
            }
        }
        rows.append(contentsOf: remaining)
        if rows != draft.http.query { draft.http.query = rows }
    }

    /// Whether `text` already describes the current URL and enabled rows, so the field can keep it as typed.
    func isShown(by text: String) -> Bool {
        let (url, parsed) = Self.parse(text)
        let shown = draft.http.query.filter { $0.enabled && !Self.isBlank($0) }
        return url == draft.http.url && parsed.map { [$0.name, $0.value] } == shown.map { [$0.name, $0.value] }
    }

    /// Splits URL text into the stored URL (without query, with fragment) and query rows, keeping
    /// duplicates, empty values and percent-encodings as typed.
    private static func parse(_ text: String) -> (url: String, rows: [KeyValue]) {
        let (withoutFragment, fragment) = splitFragment(text)
        let parts = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let url = String(parts[0]) + (fragment.map { "#" + $0 } ?? "")
        guard parts.count == 2 else { return (url, []) }
        let rows = parts[1].split(separator: "&").map { pair in
            let nameValue = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return KeyValue(name: String(nameValue[0]), value: nameValue.count > 1 ? String(nameValue[1]) : "")
        }
        return (url, rows.filter { !isBlank($0) })
    }

    private static func isBlank(_ row: KeyValue) -> Bool {
        row.name.isEmpty && row.value.isEmpty
    }

    private static func escape(_ text: String, isName: Bool) -> String {
        var escaped = text.replacingOccurrences(of: "&", with: "%26").replacingOccurrences(of: "#", with: "%23")
        if isName { escaped = escaped.replacingOccurrences(of: "=", with: "%3D") }
        return escaped
    }

    private static func splitFragment(_ url: String) -> (String, String?) {
        guard let hash = url.firstIndex(of: "#") else { return (url, nil) }
        return (String(url[..<hash]), String(url[url.index(after: hash)...]))
    }
}
