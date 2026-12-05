import AppKit
import SwiftUI
import TavoKit

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SidebarItem?
    @State private var collectionToRemove: WorkspaceCollection?

    var body: some View {
        List(selection: $selection) {
            Section("Scratch") {
                ForEach(model.scratchItems, id: \.self) { item in
                    if let editor = model.editor(for: item) {
                        RequestRow(method: editor.draft.http.method, name: editor.draft.name, edited: editor.hasUnsavedChanges)
                            .tag(item)
                    }
                }
            }
            ForEach(model.collections) { collection in
                Section {
                    if let snapshot = collection.snapshot {
                        CollectionChildren(collection: collection, snapshot: snapshot, parent: nil)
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
                } header: {
                    Text(collection.name)
                        .help(collection.path)
                        .contextMenu {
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
        .toolbar {
            ToolbarItem {
                Button("New Request", systemImage: "plus") { selection = model.newScratch() }
                    .help("New Request (⌘N)")
            }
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
    }
}

/// Folders and requests under one parent, in collection order.
private struct CollectionChildren: View {
    @Environment(AppModel.self) private var model
    let collection: WorkspaceCollection
    let snapshot: CollectionSnapshot
    let parent: UUID?

    var body: some View {
        ForEach(snapshot.children(of: parent)) { node in
            switch node {
            case .folder(let folder):
                DisclosureGroup {
                    CollectionChildren(collection: collection, snapshot: snapshot, parent: folder.id)
                } label: {
                    Label(folder.manifest.name, systemImage: "folder")
                }
            case .request(let request):
                let item = SidebarItem.request(collection: collection.id, request: request.id)
                let editor = model.openEditor(for: item)
                RequestRow(
                    method: (editor?.draft ?? request.document).http.method,
                    name: (editor?.draft ?? request.document).name,
                    edited: editor?.hasUnsavedChanges ?? false,
                    restricted: request.restriction != nil
                )
                .tag(item)
                    .contextMenu {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([snapshot.root.appendingPathComponent(request.relativePath)])
                        }
                    }
            }
        }
    }
}

struct RequestRow: View {
    let method: String
    let name: String
    var edited = false
    var restricted = false

    var body: some View {
        HStack(spacing: 6) {
            Text(method.isEmpty ? "—" : method)
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .leading)
            Text(name).lineLimit(1)
            if restricted {
                Image(systemName: "lock").foregroundStyle(.secondary).accessibilityLabel("Read-only")
            }
            if edited {
                Circle().fill(.secondary).frame(width: 6, height: 6).accessibilityLabel("Unsaved changes")
            }
        }
        .accessibilityElement(children: .combine)
    }
}
