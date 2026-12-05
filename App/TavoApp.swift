import AppKit
import SwiftUI
import TavoKit

@main
struct TavoApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .environment(appDelegate.model)
        }
        .commands { TavoCommands(model: appDelegate.model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await model.restoreWorkspace() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.hasUnsavedChanges else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit with unsaved requests?"
        alert.informativeText = "Unsaved changes are lost when Tavo quits. Save the requests you want to keep first."
        alert.addButton(withTitle: "Cancel")
        let quit = alert.addButton(withTitle: "Quit Anyway")
        quit.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

// Written out instead of @Entry, whose macro plugin ships only with Xcode.
private struct ActiveEditorKey: FocusedValueKey { typealias Value = RequestEditor }
private struct SidebarSelectionKey: FocusedValueKey { typealias Value = Binding<SidebarItem?> }

extension FocusedValues {
    var activeEditor: RequestEditor? {
        get { self[ActiveEditorKey.self] }
        set { self[ActiveEditorKey.self] = newValue }
    }

    var sidebarSelection: Binding<SidebarItem?>? {
        get { self[SidebarSelectionKey.self] }
        set { self[SidebarSelectionKey.self] = newValue }
    }
}

struct TavoCommands: Commands {
    let model: AppModel
    @FocusedValue(\.activeEditor) private var editor
    @FocusedValue(\.sidebarSelection) private var selection
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Request") {
                let item = model.newScratch()
                selection?.wrappedValue = item
            }
            .keyboardShortcut("n")
            Button("New Window") { openWindow(id: "main") }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Divider()
            Button("Open Collection…") {
                Task {
                    if let collection = await model.presentOpenPanel(), let first = collection.snapshot?.requests.first {
                        selection?.wrappedValue = .request(collection: collection.id, request: first.id)
                    }
                }
            }
            .keyboardShortcut("o")
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") {
                if let editor { Task { await model.save(editor) } }
            }
            .keyboardShortcut("s")
            .disabled(editor == nil)
        }
        CommandMenu("Request") {
            Button("Send") { editor?.send() }
                .keyboardShortcut(.return)
                .disabled(editor?.canSend != true)
            Button("Cancel Request") { editor?.cancel() }
                .keyboardShortcut(".")
                .disabled(editor?.isRunning != true)
        }
    }
}
