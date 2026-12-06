import Foundation
import Observation
import TavoKit

/// One window: its tabs, the selected one, recently closed tabs and the Environments and Variables sheet.
@Observable
final class WindowSession: Identifiable {
    struct Tab: Codable, Hashable {
        var item: SidebarItem
        /// Replaced by the next item opened from the sidebar, until edited or kept.
        var isPreview: Bool
    }

    let id: UUID
    var tabs: [Tab] = []
    var selection: SidebarItem?
    /// Most recent last; for Reopen Closed Tab.
    var closed: [SidebarItem] = []
    /// The Environments and Variables sheet, while it is open. Not restored at launch: it is modal.
    var variablesManager: VariablesManagerRequest?
    /// A tab waiting for Save / Don't Save before it closes.
    var closing: SidebarItem?
    /// The export sheet, while it is open.
    var exporting: ExportRequest?
    /// The import sheet, while it is open.
    var importing: ImportSheetRequest?

    init(id: UUID) {
        self.id = id
    }

    /// Opens the Environments and Variables sheet on a collection (nil: the current request's) and,
    /// optionally, one of its scopes.
    func showVariables(collection: UUID? = nil, scope: VariableScope? = nil) {
        variablesManager = VariablesManagerRequest(collection: collection, scope: scope)
    }

    func pin(_ item: SidebarItem) {
        if let index = tabs.firstIndex(where: { $0.item == item }), tabs[index].isPreview { tabs[index].isPreview = false }
    }
}

/// What the Environments and Variables sheet opens on.
struct VariablesManagerRequest: Identifiable {
    let id = UUID()
    /// Nil: the collection of the window's current request.
    var collection: UUID?
    var scope: VariableScope?
}

/// What is restored at the next launch: windows, tabs and unsaved drafts. Credential values typed into
/// headers and query parameters are never written here (see `strippingCredentials`).
struct SessionFile: Codable {
    struct Window: Codable {
        var id: UUID
        var tabs: [WindowSession.Tab]
        var selection: SidebarItem?
        // Files written before the sheet replaced the inspector also have `showsInspector`; it is ignored.
    }

    struct Draft: Codable {
        var item: SidebarItem
        var document: RequestDocument
        /// The file version the draft was based on.
        var base: Fingerprint?
        var variableCollection: UUID?
        /// Credential values left out, as labels ("Authorization (header)").
        var droppedCredentials: [String]
        /// Credential rows whose value was the one in the saved file; restored from the file.
        var fromFile: [CredentialRow]
    }

    struct CredentialRow: Codable, Hashable {
        var isQuery: Bool
        var index: Int
    }

    var windows: [Window]
    var drafts: [Draft]

    static let fileName = "session.json"
}

extension AppModel {
    // MARK: Windows

    /// The session for a window. A new window takes over a window left from the last launch, if any,
    /// otherwise it starts with a scratch request.
    func session(for windowID: UUID) -> WindowSession {
        if let session = sessions.first(where: { $0.id == windowID }) { return session }
        let session = WindowSession(id: windowID)
        let saved = pendingWindows.firstIndex { $0.id == windowID } ?? (pendingWindows.isEmpty ? nil : 0)
        if let saved {
            let window = pendingWindows.remove(at: saved)
            session.tabs = window.tabs.filter { editor(for: $0.item) != nil }
            session.selection = session.tabs.contains { $0.item == window.selection } ? window.selection : session.tabs.last?.item
        }
        if saved == nil && session.tabs.isEmpty {
            let open = Set(sessions.flatMap { $0.tabs.map(\.item) })
            let item = scratchItems.first { !open.contains($0) && editors[$0]?.hasUnsavedChanges == false } ?? newScratch()
            session.tabs = [WindowSession.Tab(item: item, isPreview: false)]
            session.selection = item
        }
        sessions.append(session)
        return session
    }

    /// Windows from the last launch not yet claimed by an open window.
    func takePendingWindowIDs() -> [UUID] {
        pendingWindows.map(\.id)
    }

    func windowClosed(_ windowID: UUID) {
        guard !isTerminating else { return }
        sessions.removeAll { $0.id == windowID }
    }

    // MARK: Tabs

    /// Shows an item in the window: selects its tab, or opens one. From the sidebar (`preview`) it
    /// replaces the preview tab, unless that tab has been edited.
    func open(_ item: SidebarItem, in session: WindowSession, preview: Bool) {
        guard editor(for: item) != nil else { return }
        if session.tabs.contains(where: { $0.item == item }) {
            if !preview { session.pin(item) }
        } else if preview, let index = session.tabs.firstIndex(where: { $0.isPreview && editors[$0.item]?.hasUnsavedChanges != true }) {
            let replaced = session.tabs[index].item
            session.tabs[index] = WindowSession.Tab(item: item, isPreview: true)
            forgetIfUnused(replaced)
        } else {
            let at = session.selection.flatMap { selected in session.tabs.firstIndex { $0.item == selected } }.map { $0 + 1 } ?? session.tabs.endIndex
            session.tabs.insert(WindowSession.Tab(item: item, isPreview: preview), at: at)
        }
        session.selection = item
    }

    func newTab(in session: WindowSession) {
        open(newScratch(), in: session, preview: false)
    }

    /// Removes a scratch request from every window. The caller confirms loss of edited work first.
    func removeScratch(_ item: SidebarItem) {
        guard case .scratch = item, editors[item] != nil else { return }
        for session in sessions where session.tabs.contains(where: { $0.item == item }) {
            close(item, in: session, discarding: true)
        }
        discardEditor(item)
    }

    /// Whether closing the tab needs the Save / Don't Save choice: it has unsaved changes that would be
    /// lost, because no other window shows them.
    func closingNeedsConfirmation(_ item: SidebarItem, in session: WindowSession) -> Bool {
        guard let editor = editors[item], editor.hasUnsavedChanges else { return false }
        return !sessions.contains { $0.id != session.id && $0.tabs.contains { $0.item == item } }
    }

    /// Closes a tab. With `discarding`, unsaved changes are dropped (Don't Save); the caller has asked.
    func close(_ item: SidebarItem, in session: WindowSession, discarding: Bool = false) {
        guard let index = session.tabs.firstIndex(where: { $0.item == item }) else { return }
        session.tabs.remove(at: index)
        if case .request = item {
            session.closed.removeAll { $0 == item }
            session.closed.append(item)
            if session.closed.count > 20 { session.closed.removeFirst() }
        }
        if session.selection == item {
            session.selection = session.tabs.indices.contains(index) ? session.tabs[index].item : session.tabs.last?.item
        }
        if discarding { forgetIfUnused(item, discarding: true) } else { forgetIfUnused(item) }
    }

    func reopenClosedTab(in session: WindowSession) {
        while let item = session.closed.popLast() {
            if editor(for: item) != nil {
                open(item, in: session, preview: false)
                return
            }
        }
    }

    /// Drops an editor no window shows. Unsaved work is kept (it stays listed in the sidebar) unless discarded.
    private func forgetIfUnused(_ item: SidebarItem, discarding: Bool = false) {
        guard !sessions.contains(where: { $0.tabs.contains { $0.item == item } }), let editor = editors[item] else { return }
        if editor.hasUnsavedChanges && !discarding { return }
        if editor.isRunning && !discarding { return }
        discardEditor(item)
    }

    // MARK: Persistence

    /// The session as it would be written now.
    func makeSessionFile() -> SessionFile {
        let windows = sessions.map {
            SessionFile.Window(id: $0.id, tabs: $0.tabs, selection: $0.selection)
        }
        let requestItems = editors.keys.filter { if case .request = $0 { true } else { false } }
            .sorted { "\($0)" < "\($1)" }
        var drafts: [SessionFile.Draft] = []
        for item in scratchItems + requestItems {
            guard let editor = editors[item], editor.isScratch || editor.hasUnsavedChanges else { continue }
            drafts.append(Self.draft(of: editor))
        }
        return SessionFile(windows: windows, drafts: drafts)
    }

    /// A draft with literal credentials in headers and query parameters left out. Values identical to
    /// the saved file are recorded as such and read back from the file; the others are listed, so the
    /// restored request can say what was not kept. Bodies are not scanned.
    static func draft(of editor: RequestEditor) -> SessionFile.Draft {
        var document = editor.draft
        var dropped: [String] = []
        var fromFile: [SessionFile.CredentialRow] = []
        func strip(_ rows: inout [KeyValue], saved: [KeyValue]?, isQuery: Bool) {
            for index in rows.indices where HTTPRequest.isSensitiveName(rows[index].name) && HTTPRequest.holdsLiteralCredential(rows[index].value) {
                if let saved, saved.indices.contains(index), saved[index].name == rows[index].name, saved[index].value == rows[index].value {
                    fromFile.append(SessionFile.CredentialRow(isQuery: isQuery, index: index))
                } else {
                    dropped.append("\(rows[index].name) (\(isQuery ? "query parameter" : "header"))")
                }
                rows[index].value = ""
            }
        }
        strip(&document.http.headers, saved: editor.saved?.http.headers, isQuery: false)
        strip(&document.http.query, saved: editor.saved?.http.query, isQuery: true)
        return SessionFile.Draft(item: editor.item, document: document, base: editor.base, variableCollection: editor.variableCollection,
                                 droppedCredentials: dropped, fromFile: fromFile)
    }

    func writeSession() throws {
        try LocalStorage.write(makeSessionFile(), named: SessionFile.fileName, in: supportDirectory)
    }

    /// Credential values that quitting now would not keep, with the request each is in.
    func credentialsLostOnQuit() -> [String] {
        makeSessionFile().drafts.flatMap { draft in
            draft.droppedCredentials.map { "\($0) in “\(draft.document.name)”" }
        }
    }

    /// Recreates drafts and remembers the last windows, after the workspace is open. Nothing is sent.
    func restoreSession() {
        defer {
            isRestored = true
            startSessionAutosave()
        }
        let file: SessionFile?
        do {
            file = try LocalStorage.read(SessionFile.self, named: SessionFile.fileName, in: supportDirectory)
        } catch {
            alertMessage = "The last session could not be restored: \(error.localizedDescription)"
            return
        }
        guard let file else { return }
        for draft in file.drafts { restore(draft) }
        pendingWindows = file.windows
    }

    private func restore(_ draft: SessionFile.Draft) {
        var document = draft.document
        var dropped = draft.droppedCredentials
        switch draft.item {
        case .scratch:
            let editor = RequestEditor(item: draft.item, document: document, saved: nil, restriction: nil)
            editor.variableCollection = draft.variableCollection
            editor.droppedCredentials = dropped
            editors[draft.item] = editor
            scratchItems.append(draft.item)
        case .request(let collectionID, let requestID):
            guard let collection = collection(collectionID), let snapshot = collection.snapshot else {
                // Its collection is gone from the workspace: keep the work as a scratch request.
                document.id = UUID()
                let item = SidebarItem.scratch(document.id)
                let editor = RequestEditor(item: item, document: document, saved: nil, restriction: nil)
                editor.droppedCredentials = dropped + draft.fromFile.map { "\($0.isQuery ? "query parameter" : "header") \($0.index + 1)" }
                editors[item] = editor
                scratchItems.append(item)
                return
            }
            let entry = snapshot.request(requestID)
            let unchanged = entry != nil && entry?.fingerprint == draft.base
            for row in draft.fromFile {
                let saved = unchanged ? (row.isQuery ? entry!.document.http.query : entry!.document.http.headers) : []
                if row.isQuery, saved.indices.contains(row.index), document.http.query.indices.contains(row.index) {
                    document.http.query[row.index].value = saved[row.index].value
                } else if !row.isQuery, saved.indices.contains(row.index), document.http.headers.indices.contains(row.index) {
                    document.http.headers[row.index].value = saved[row.index].value
                } else {
                    let rows = row.isQuery ? document.http.query : document.http.headers
                    let name = rows.indices.contains(row.index) ? rows[row.index].name : "A credential"
                    dropped.append("\(name) (\(row.isQuery ? "query parameter" : "header"))")
                }
            }
            let editor = RequestEditor(item: draft.item, document: document, saved: entry?.document, restriction: entry?.restriction,
                                       base: draft.base, relativePath: entry?.relativePath)
            editor.droppedCredentials = dropped
            if entry == nil {
                editor.restoreAsConflicting(.deleted)
            } else if !unchanged {
                editor.restoreAsConflicting(.changedOnDisk)
            }
            editors[draft.item] = editor
        }
    }

    /// Writes the session about a second after anything in it changes.
    private func startSessionAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let model = self else { return }
                await model.nextSessionChange()
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, !model.isTerminating else { return }
                try? model.writeSession()
            }
        }
    }

    private func nextSessionChange() async {
        await withCheckedContinuation { continuation in
            withObservationTracking {
                _ = makeSessionFile()
            } onChange: {
                continuation.resume()
            }
        }
    }
}
