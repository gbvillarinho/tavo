import AppKit
import SwiftUI
import TavoKit

/// A request or folder named in a sidebar action.
struct SidebarTarget: Identifiable {
    let collection: WorkspaceCollection
    let id: UUID
    let name: String
    let isFolder: Bool
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    let session: WindowSession
    @State private var collectionToRemove: WorkspaceCollection?
    @State private var renaming: Renaming?
    @State private var newName = ""
    @State private var moving: SidebarTarget?
    @State private var deleting: SidebarTarget?
    @State private var scratchToRemove: SidebarItem?
    @State private var creatingCollection = false
    @State private var collapsedCollections: Set<UUID> = []

    enum Renaming: Identifiable {
        case item(SidebarTarget)
        case collection(WorkspaceCollection)
        /// A new folder inside `parent` (`nil`: top level).
        case newFolder(WorkspaceCollection, parent: UUID?)

        var id: String {
            switch self {
            case .item(let target): target.id.uuidString
            case .collection(let collection): collection.id.uuidString
            case .newFolder(let collection, let parent): "new-\(collection.id)-\(parent?.uuidString ?? "")"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Collections")
                    .font(.headline)
                Spacer()
                Menu {
                    Button("New Request", systemImage: "plus") { model.newTab(in: session) }
                    Button("New Collection…", systemImage: "folder.badge.plus") {
                        creatingCollection = true
                    }
                    Divider()
                    Button("Import…", systemImage: "square.and.arrow.down") {
                        if let source = model.chooseImportSource() { session.importing = ImportSheetRequest(source: source) }
                    }
                    Button("Import from Clipboard", systemImage: "doc.on.clipboard") {
                        if let source = model.clipboardImportSource() { session.importing = ImportSheetRequest(source: source) }
                        else { model.alertMessage = "The clipboard has no text to import." }
                    }
                    Button("Open Collection…", systemImage: "folder") {
                        Task {
                            if let collection = await model.presentOpenPanel(), let first = collection.snapshot?.requests.first {
                                model.open(.request(collection: collection.id, request: first.id), in: session, preview: true)
                            }
                        }
                    }
                } label: {
                    Label("New", systemImage: "plus")
                }
                .help("Create a request or collection, or open a collection")
                .accessibilityLabel("Create or open")
            }
            // The title starts on the rows' text and the button ends on their selection's edge.
            .padding(.leading, SidebarMetrics.textInset)
            .padding(.trailing, SidebarMetrics.margin)
            .padding(.vertical, 8)
            Hairline()
            List(selection: Binding(get: { session.selection }, set: { if let item = $0 { model.open(item, in: session, preview: true) } })) {
            if !model.scratchItems.isEmpty {
              Section {
                ForEach(model.scratchItems, id: \.self) { item in
                    if let editor = model.openEditor(for: item) {
                        RequestRow(method: editor.draft.http.method, name: editor.draft.name, edited: editor.hasUnsavedChanges, selected: session.selection == item)
                            .tag(item)
                            .contextMenu {
                                Button("Delete Scratch Request", role: .destructive) {
                                    if editor.hasUnsavedChanges { scratchToRemove = item }
                                    else { model.removeScratch(item) }
                                }
                            }
                    }
                }
              } header: {
                  Text("Scratch").padding(.leading, SidebarMetrics.textInset - SidebarMetrics.systemHeaderInset)
              }
            }
            ForEach(model.collections) { collection in
                DisclosureGroup(isExpanded: Binding(
                    get: { !collapsedCollections.contains(collection.id) },
                    set: { if $0 { collapsedCollections.remove(collection.id) } else { collapsedCollections.insert(collection.id) } }
                )) {
                    if let snapshot = collection.snapshot {
                        if snapshot.children(of: nil).isEmpty && snapshot.issues.isEmpty {
                            Button("Add Request", systemImage: "plus") { newRequest(in: collection, parent: nil) }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                        }
                        CollectionChildren(collection: collection, snapshot: snapshot, parent: nil, actions: actions, selection: session.selection)
                        if !snapshot.issues.isEmpty {
                            DisclosureGroup {
                                ForEach(snapshot.issues, id: \.self) { issue in
                                    VStack(alignment: .leading) {
                                        Text(issue.path).font(.caption.monospaced())
                                        Text(issue.message).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            } label: {
                                Label("\(snapshot.issues.count) file\(snapshot.issues.count == 1 ? "" : "s") need attention", systemImage: "exclamationmark.triangle")
                            }
                        }
                    } else {
                        Label(collection.problem ?? "Not available", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                            .help(collection.path)
                    }
                } label: {
                    HStack {
                        Label(collection.name, systemImage: "folder")
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Menu {
                            collectionCreationActions(collection)
                        } label: {
                            Image(systemName: "plus")
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                                .contentShape(.rect)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .tint(.secondary)
                        .fixedSize()
                        .help("Add to \(collection.name)")
                        .accessibilityLabel("Add to \(collection.name)")
                        .disabled(collection.snapshot == nil)
                    }
                    .help(collection.path)
                    .dropDestination(for: String.self) { items, _ in drop(items, into: nil, of: collection) }
                    .contextMenu {
                        collectionCreationActions(collection)
                        Divider()
                        Button("Rename Collection…") { newName = collection.name; renaming = .collection(collection) }
                            .disabled(collection.snapshot == nil)
                        Button("Edit Variables…") { session.showVariables(collection: collection.id) }
                            .disabled(collection.snapshot == nil)
                        Button("Export Collection…") { session.exporting = ExportRequest(collection: collection.id, scope: .collection) }
                            .disabled(collection.snapshot == nil)
                        Divider()
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: collection.path)])
                        }
                        Button("Remove from Sidebar") {
                            if model.hasUnsavedChanges(in: collection) { collectionToRemove = collection } else { model.remove(collection) }
                        }
                    }
                }
            }
        }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 24)
        }
        .confirmationDialog(
            "Delete “\(scratchToRemove.flatMap(model.openEditor(for:))?.draft.name ?? "")”?",
            isPresented: Binding(get: { scratchToRemove != nil }, set: { if !$0 { scratchToRemove = nil } }),
            presenting: scratchToRemove
        ) { item in
            Button("Delete Request", role: .destructive) { model.removeScratch(item) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This scratch request and its unsaved changes will be lost in all windows.")
        }
        .confirmationDialog(
            "Remove “\(collectionToRemove?.name ?? "")” from the sidebar?",
            isPresented: Binding(get: { collectionToRemove != nil }, set: { if !$0 { collectionToRemove = nil } }),
            presenting: collectionToRemove
        ) { collection in
            Button("Discard Changes and Remove", role: .destructive) { model.remove(collection) }
        } message: { _ in
            Text("Some of its requests have unsaved changes, which will be lost. The folder on disk is not changed.")
        }
        .alert(renameTitle, isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { renaming in
            TextField("Name", text: $newName)
            Button(isNewFolder(renaming) ? "Create" : "Rename") { apply(renaming) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Move “\(deleting?.name ?? "")” to the Trash?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { target in
            Button("Move to Trash", role: .destructive) { Task { await model.delete(target.id, in: target.collection) } }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            let unsaved = model.requestIDs(in: target.id, of: target.collection).contains {
                model.openEditor(for: .request(collection: target.collection.id, request: $0))?.hasUnsavedChanges == true
            }
            Text((target.isFolder ? "The folder and everything in it move to the Trash. " : "The file moves to the Trash. ")
                 + (unsaved ? "Unsaved changes in its open requests will be lost." : "You can put it back from the Trash."))
        }
        .sheet(isPresented: $creatingCollection) {
            NewCollectionSheet { _ in }
        }
        .sheet(item: $moving) { target in
            MoveToSheet(target: target)
        }
    }

    @ViewBuilder
    private func collectionCreationActions(_ collection: WorkspaceCollection) -> some View {
        Button("New Request", systemImage: "plus") { newRequest(in: collection, parent: nil) }
            .disabled(collection.snapshot == nil)
        Button("New Folder…", systemImage: "folder.badge.plus") {
            collapsedCollections.remove(collection.id)
            newName = "New Folder"
            renaming = .newFolder(collection, parent: nil)
        }
        .disabled(collection.snapshot == nil)
    }

    private func newRequest(in collection: WorkspaceCollection, parent: UUID?) {
        collapsedCollections.remove(collection.id)
        Task { await model.createRequest(in: parent, of: collection, session: session) }
    }

    private var actions: SidebarActions {
        SidebarActions(
            newRequest: { collection, parent in newRequest(in: collection, parent: parent) },
            rename: { target in newName = target.name; renaming = .item(target) },
            newFolder: { collection, parent in newName = "New Folder"; renaming = .newFolder(collection, parent: parent) },
            move: { moving = $0 },
            delete: { deleting = $0 },
            export: { collection, scope, format in session.exporting = ExportRequest(collection: collection.id, scope: scope, format: format) },
            drop: { items, parent, collection, before in drop(items, into: parent, of: collection, before: before) }
        )
    }

    private var renameTitle: String {
        switch renaming {
        case .newFolder: "New Folder"
        case .collection: "Rename Collection"
        case .item(let target): target.isFolder ? "Rename Folder" : "Rename Request"
        case nil: ""
        }
    }

    private func isNewFolder(_ renaming: Renaming) -> Bool {
        if case .newFolder = renaming { return true }
        return false
    }

    private func apply(_ renaming: Renaming) {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        Task {
            switch renaming {
            case .item(let target):
                if target.isFolder {
                    await model.renameFolder(target.id, to: name, in: target.collection)
                } else {
                    await model.renameRequest(target.id, to: name, in: target.collection)
                }
            case .collection(let collection):
                await model.renameCollection(collection, to: name)
            case .newFolder(let collection, let parent):
                await model.createFolder(named: name, in: parent, of: collection)
            }
        }
    }

    /// Dropped sidebar items move into `parent`, before `before` or at the end. Only within a collection.
    private func drop(_ items: [String], into parent: UUID?, of collection: WorkspaceCollection, before: UUID? = nil) -> Bool {
        guard let dragged = items.first.flatMap(SidebarDrag.init), dragged.collection == collection.id else {
            if !items.isEmpty { model.alertMessage = "Requests and folders can only be moved within their collection." }
            return false
        }
        guard dragged.item != parent, dragged.item != before, let snapshot = collection.snapshot else { return false }
        let siblings = snapshot.children(of: parent).filter { $0.id != dragged.item }
        let index = before.flatMap { id in siblings.firstIndex { $0.id == id } } ?? siblings.count
        Task { await model.move(dragged.item, to: parent, at: index, in: collection) }
        return true
    }
}

/// What a dragged sidebar row carries: "<collection local id>/<item id>".
struct SidebarDrag {
    let collection: UUID
    let item: UUID

    init(collection: UUID, item: UUID) {
        self.collection = collection
        self.item = item
    }

    init?(_ text: String) {
        let parts = text.split(separator: "/")
        guard parts.count == 2, let collection = UUID(uuidString: String(parts[0])), let item = UUID(uuidString: String(parts[1])) else { return nil }
        self.init(collection: collection, item: item)
    }

    var text: String { "\(collection.uuidString)/\(item.uuidString)" }
}

struct SidebarActions {
    let newRequest: (WorkspaceCollection, UUID?) -> Void
    let rename: (SidebarTarget) -> Void
    let newFolder: (WorkspaceCollection, UUID?) -> Void
    let move: (SidebarTarget) -> Void
    let delete: (SidebarTarget) -> Void
    let export: (WorkspaceCollection, ExportScope, ExportFormat?) -> Void
    let drop: ([String], UUID?, WorkspaceCollection, UUID?) -> Bool
}

/// Folders and requests under one parent, in collection order.
private struct CollectionChildren: View {
    @Environment(AppModel.self) private var model
    let collection: WorkspaceCollection
    let snapshot: CollectionSnapshot
    let parent: UUID?
    let actions: SidebarActions
    let selection: SidebarItem?
    @State private var expandedFolders: Set<UUID> = []

    var body: some View {
        ForEach(snapshot.children(of: parent)) { node in
            switch node {
            case .folder(let folder):
                let target = SidebarTarget(collection: collection, id: folder.id, name: folder.manifest.name, isFolder: true)
                DisclosureGroup(isExpanded: Binding(
                    get: { expandedFolders.contains(folder.id) },
                    set: { if $0 { expandedFolders.insert(folder.id) } else { expandedFolders.remove(folder.id) } }
                )) {
                    CollectionChildren(collection: collection, snapshot: snapshot, parent: folder.id, actions: actions, selection: selection)
                } label: {
                    Label(folder.manifest.name, systemImage: "folder")
                        .draggable(SidebarDrag(collection: collection.id, item: folder.id).text)
                        .dropDestination(for: String.self) { items, _ in actions.drop(items, folder.id, collection, nil) }
                        .contextMenu {
                            Button("New Request") { expandedFolders.insert(folder.id); actions.newRequest(collection, folder.id) }
                            Button("New Folder…") { expandedFolders.insert(folder.id); actions.newFolder(collection, folder.id) }
                            Divider()
                            itemMenu(target, url: snapshot.root.appendingPathComponent(folder.directoryPath))
                        }
                }
            case .request(let request):
                let item = SidebarItem.request(collection: collection.id, request: request.id)
                let editor = model.openEditor(for: item)
                let target = SidebarTarget(collection: collection, id: request.id, name: request.document.name, isFolder: false)
                RequestRow(
                    method: (editor?.draft ?? request.document).http.method,
                    name: (editor?.draft ?? request.document).name,
                    edited: editor?.hasUnsavedChanges ?? false,
                    restricted: request.restriction != nil,
                    selected: selection == item
                )
                .tag(item)
                .draggable(SidebarDrag(collection: collection.id, item: request.id).text)
                .dropDestination(for: String.self) { items, _ in actions.drop(items, request.parent, collection, request.id) }
                .contextMenu {
                    itemMenu(target, url: snapshot.root.appendingPathComponent(request.relativePath))
                }
            }
        }
    }

    @ViewBuilder
    private func itemMenu(_ target: SidebarTarget, url: URL) -> some View {
        Button("Rename…") { actions.rename(target) }
        Button("Duplicate") { Task { await model.duplicate(target.id, in: collection) } }
        Button("Move To…") { actions.move(target) }
        Divider()
        if target.isFolder {
            Button("Export Folder…") { actions.export(collection, .folder(target.id), nil) }
        } else {
            Button("Export Request…") { actions.export(collection, .request(target.id), nil) }
            Button("Copy as cURL…") { actions.export(collection, .request(target.id), .curl) }
        }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Divider()
        Button("Move to Trash…", role: .destructive) { actions.delete(target) }
    }
}

/// The keyboard-accessible way to move: choose the destination folder.
private struct MoveToSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: SidebarTarget
    @State private var destination: UUID?

    var body: some View {
        let snapshot = target.collection.snapshot
        let excluded = target.isFolder ? snapshot?.folderAndDescendants(target.id) ?? [] : []
        Form {
            Picker("Move “\(target.name)” to", selection: $destination) {
                Text("Top level of “\(target.collection.name)”").tag(UUID?.none)
                ForEach(folders(snapshot, parent: nil, depth: 0).filter { !excluded.contains($0.id) }, id: \.id) { folder in
                    Text(String(repeating: "    ", count: folder.depth) + folder.name).tag(Optional(folder.id))
                }
            }
            .pickerStyle(.radioGroup)
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Move") {
                    let index = snapshot?.children(of: destination).filter { $0.id != target.id }.count ?? 0
                    Task { await model.move(target.id, to: destination, at: index, in: target.collection) }
                    dismiss()
                }
            }
        }
        .onAppear {
            destination = snapshot?.request(target.id)?.parent ?? snapshot?.folder(target.id)?.parent
        }
    }

    private func folders(_ snapshot: CollectionSnapshot?, parent: UUID?, depth: Int) -> [(id: UUID, name: String, depth: Int)] {
        guard let snapshot else { return [] }
        return snapshot.children(of: parent).flatMap { node -> [(id: UUID, name: String, depth: Int)] in
            guard case .folder(let folder) = node else { return [] }
            return [(folder.id, folder.manifest.name, depth)] + folders(snapshot, parent: folder.id, depth: depth + 1)
        }
    }
}

/// The sidebar's spacing: the list's selection sits `margin` from the sidebar's edges, and row text starts
/// `textInset` from the leading edge, `textInset - margin` inside the selection.
enum SidebarMetrics {
    static let margin: CGFloat = 10
    static let textInset: CGFloat = 22
    /// Where the sidebar list puts a row's content without extra padding.
    static let systemTextInset: CGFloat = 16
    /// Where the sidebar list puts a section header's title.
    static let systemHeaderInset: CGFloat = 13
}

struct RequestRow: View {
    let method: String
    let name: String
    var edited = false
    var restricted = false
    var selected = false

    var body: some View {
        HStack(spacing: 6) {
            Text(method.isEmpty ? "—" : method)
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(selected ? Color(nsColor: .selectedControlTextColor) : Color.method(method))
                .lineLimit(1)
                .frame(width: 36, alignment: .leading)
            Text(name).lineLimit(1)
            if restricted {
                Image(systemName: "lock").foregroundStyle(.secondary).accessibilityLabel("Read-only")
            }
            if edited {
                Circle().fill(.secondary).frame(width: 6, height: 6).accessibilityLabel("Unsaved changes")
            }
        }
        .padding(.leading, SidebarMetrics.textInset - SidebarMetrics.systemTextInset)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
