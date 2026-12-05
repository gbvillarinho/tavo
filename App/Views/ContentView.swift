import SwiftUI
import TavoKit

/// Temporary native layout (sidebar + editor + response) until the owner's designs arrive.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: SidebarItem?

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView(selection: $selection)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if let item = selection, let editor = model.editor(for: item) {
                RequestEditorView(editor: editor, selection: $selection)
                    .id(item)
                    .focusedSceneValue(\.activeEditor, editor)
            } else {
                ContentUnavailableView(
                    "No Request Selected",
                    systemImage: "arrow.left.arrow.right",
                    description: Text("Choose a request in the sidebar, or press ⌘N for a new one.")
                )
            }
        }
        .focusedSceneValue(\.sidebarSelection, $selection)
        .onAppear {
            if selection == nil { selection = model.scratchItems.first }
        }
        .alert("Tavo", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("OK") { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}
