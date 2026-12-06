import Foundation
import Observation
import TavoKit

/// What the sidebar can select. Requests are keyed by workspace collection, because copied
/// collections share request ids.
enum SidebarItem: Hashable, Codable {
    case scratch(UUID)
    case request(collection: UUID, request: UUID)
}

enum SavePrompt: Identifiable {
    /// Credential-like values were refused; `pending` is retried with the user's choice.
    case sensitive(names: [String], pending: PendingSave)
    /// The file changed (or disappeared) since this editor loaded it; `canReplace` when it still exists.
    case conflict(message: String, pending: PendingSave, canReplace: Bool)
    case failed(String)

    var id: String {
        switch self {
        case .sensitive: "sensitive"
        case .conflict: "conflict"
        case .failed(let message): message
        }
    }
}

/// Text selected in a field, to become a variable; `replace` puts the reference in its place.
struct CreateVariableRequest: Identifiable {
    let id = UUID()
    let value: String
    let replace: (String) -> Void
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

    /// How the file this editor was loaded from compares with the disk.
    enum FileState: Equatable {
        case current
        /// Changed outside Tavo while this editor has unsaved changes.
        case changedOnDisk
        case deleted
        /// Present but can't be read right now (for example, mid-way through a Git checkout).
        case unreadable(String)
    }

    /// One Send and the context it was made in. `resolution` is the frozen snapshot: the request as
    /// sent, its masked display copy, and the secrets to redact from what Tavo shows about it.
    struct Result {
        let execution: HTTPExecution
        /// The draft as it was when Send was pressed, before variables were substituted.
        let draft: HTTPRequest
        let resolution: RequestResolution
        /// The environment in effect, or `nil` for none.
        let environment: String?
    }

    private(set) var item: SidebarItem
    var draft: RequestDocument
    /// The version on disk; `nil` for a scratch request.
    private(set) var saved: RequestDocument?
    /// The file `saved` was read from, at that moment. Saves are refused if the file no longer matches it.
    private(set) var base: Fingerprint?
    var relativePath: String?
    /// Why the file can't be written (and maybe not sent); shown above the editor.
    private(set) var restriction: Restriction?
    var fileState = FileState.current
    /// "Keep Mine" was chosen for the current external change: the banner is hidden until the next one.
    var keepsMineOverDisk = false
    /// Credential values typed into this draft that were not kept when Tavo last quit.
    var droppedCredentials: [String] = []
    /// For a scratch request, the collection whose variables and environment it uses.
    var variableCollection: UUID?

    private(set) var phase = Phase.idle
    /// The most recent send, whatever its outcome.
    private(set) var lastResult: Result?
    /// The most recent send that produced a response. Shown, labelled as previous, when a later one fails.
    private(set) var lastResponseResult: Result?
    /// Why the last Send was not made; cleared by the next one.
    var sendProblems: [VariableProblem] = []
    /// The environment asking for confirmation before this request is sent.
    var confirmingSendIn: String?
    /// "Create Variable from Selection…" in progress.
    var creatingVariable: CreateVariableRequest?

    var savePrompt: SavePrompt?
    var isPresentingSaveSheet = false
    /// The request as a cURL or HTTPie command, to copy.
    var isPresentingSnippet = false

    private var task: Task<Void, Never>?
    private let executor: HTTPExecutor

    var id: SidebarItem { item }
    var lastExecution: HTTPExecution? { lastResult?.execution }
    var lastResponse: HTTPExecution? { lastResponseResult?.execution }

    init(item: SidebarItem, document: RequestDocument, saved: RequestDocument?, restriction: Restriction?, base: Fingerprint? = nil,
         relativePath: String? = nil, executor: HTTPExecutor = HTTPExecutor()) {
        self.item = item
        self.draft = document
        self.saved = saved
        self.restriction = restriction
        self.base = base
        self.relativePath = relativePath
        self.executor = executor
    }

    convenience init(item: SidebarItem, entry: RequestEntry) {
        self.init(item: item, document: entry.document, saved: entry.document, restriction: entry.restriction,
                  base: entry.fingerprint, relativePath: entry.relativePath)
    }

    var isScratch: Bool {
        if case .scratch = item { return true }
        return false
    }

    /// Scratch requests count as unsaved once they contain anything. A collection request with no
    /// known saved version (its file is gone, or changed while Tavo was closed) is always unsaved.
    var hasUnsavedChanges: Bool {
        guard let saved else { return isScratch ? draft.http != HTTPRequest() : true }
        return draft != saved
    }

    var isRunning: Bool { phase == .running }

    var canSend: Bool {
        if case .unsupportedContent = restriction { return false }
        return !isRunning
    }

    /// The result was produced by a request that differs from the current draft.
    var resultIsStale: Bool {
        guard let sent = lastResult?.draft else { return false }
        return sent != draft.http
    }

    /// Sends a snapshot of the draft, resolved in `context`; later edits and environment changes don't
    /// affect the request in flight. Dynamic values are generated now, once. Secret values are read off
    /// the main actor (the Keychain may block), and the send is abandoned if one can't be read.
    @discardableResult
    func send(context: VariableContext = VariableContext(definitions: []),
              secrets: @escaping @Sendable (SecretRef) -> SecretLookup = { _ in .missing }) -> Task<Void, Never>? {
        guard canSend else { return nil }
        let snapshot = draft.http
        var context = context
        context.dynamic = DynamicValues()
        phase = .running
        sendProblems = []
        let task = Task { [executor] in
            let resolution = await Self.resolve(snapshot, in: context, secrets: secrets)
            guard resolution.canSend else {
                sendProblems = resolution.problems
                phase = lastResult == nil ? .idle : .finished
                self.task = nil
                return
            }
            let execution = await executor.execute(resolution.request)
            finish(Result(execution: execution, draft: snapshot, resolution: resolution, environment: context.environment?.name))
        }
        self.task = task
        return task
    }

    @concurrent
    nonisolated private static func resolve(_ request: HTTPRequest, in context: VariableContext,
                                            secrets: @Sendable (SecretRef) -> SecretLookup) async -> RequestResolution {
        context.resolve(request, secrets: secrets)
    }

    func cancel() {
        task?.cancel()
    }

    private func finish(_ result: Result) {
        lastResult = result
        if result.execution.response != nil { lastResponseResult = result }
        phase = .finished
        task = nil
    }

    // MARK: File

    /// Takes the version on disk, discarding the draft (the caller makes sure that is wanted).
    func adopt(_ entry: RequestEntry) {
        saved = entry.document
        draft = entry.document
        rebase(on: entry)
    }

    /// The file changed only in ways the draft doesn't conflict with (its position, or a rename made
    /// from the sidebar): take those fields and keep the rest of the draft.
    func rebase(on entry: RequestEntry) {
        if let saved, draft.name == saved.name { draft.name = entry.document.name }
        draft.order = entry.document.order
        saved = entry.document
        base = entry.fingerprint
        relativePath = entry.relativePath
        restriction = entry.restriction
        fileState = .current
        keepsMineOverDisk = false
    }

    /// Whether `entry` differs from the saved version only in name and position.
    func differsOnlyInPlacement(_ entry: RequestEntry) -> Bool {
        guard var saved else { return false }
        saved.name = entry.document.name
        saved.order = entry.document.order
        return saved == entry.document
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
        base = entry.fingerprint
        relativePath = entry.relativePath
        fileState = .current
        keepsMineOverDisk = false
        variableCollection = nil
    }

    /// A draft restored from the last session whose file changed (or vanished) while Tavo was closed:
    /// the version it was based on is unknown, so it is shown as conflicting with the disk.
    func restoreAsConflicting(_ state: FileState) {
        saved = nil
        fileState = state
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
