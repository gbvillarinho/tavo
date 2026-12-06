import AppKit
import SwiftUI
import TavoKit

@main
struct TavoApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        // Each window has an id, so its tabs and inspector are restored into it after a relaunch.
        WindowGroup(for: UUID.self) { $windowID in
            ContentView(windowID: windowID)
                .environment(appDelegate.model)
        } defaultValue: {
            UUID()
        }
        .commands { TavoCommands(model: appDelegate.model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            await model.restoreWorkspace()
            model.restoreSession()
        }
    }

    /// Unsaved drafts are kept for the next launch, except credential values (never written outside the
    /// Keychain): if quitting would lose some, the user is told which first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Before the last session is restored, writing would replace it with an empty one.
        guard model.isRestored else { return .terminateNow }
        let lost = model.credentialsLostOnQuit()
        if !lost.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Quit and lose credential values?"
            alert.informativeText = "Tavo keeps unsaved requests for the next launch, but never writes credentials outside the Keychain. These values will not be kept:\n"
                + lost.map { "• \($0)" }.joined(separator: "\n")
                + "\n\nTo keep them, save the request and choose Store as Secrets."
            alert.addButton(withTitle: "Cancel")
            let quit = alert.addButton(withTitle: "Quit Anyway")
            quit.hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        model.isTerminating = true
        do {
            try model.writeSession()
            return .terminateNow
        } catch {
            model.isTerminating = false
            guard model.hasUnsavedChanges else { return .terminateNow }
            let alert = NSAlert()
            alert.messageText = "Quit with unsaved requests?"
            alert.informativeText = "Tavo could not save the session (\(error.localizedDescription)), so unsaved changes are lost when it quits. Save the requests you want to keep first."
            alert.addButton(withTitle: "Cancel")
            let quit = alert.addButton(withTitle: "Quit Anyway")
            quit.hasDestructiveAction = true
            if alert.runModal() == .alertSecondButtonReturn {
                model.isTerminating = true
                return .terminateNow
            }
            return .terminateCancel
        }
    }
}

// Written out instead of @Entry, whose macro plugin ships only with Xcode.
private struct ActiveEditorKey: FocusedValueKey { typealias Value = RequestEditor }
private struct WindowSessionKey: FocusedValueKey { typealias Value = WindowSession }

extension FocusedValues {
    var activeEditor: RequestEditor? {
        get { self[ActiveEditorKey.self] }
        set { self[ActiveEditorKey.self] = newValue }
    }

    var windowSession: WindowSession? {
        get { self[WindowSessionKey.self] }
        set { self[WindowSessionKey.self] = newValue }
    }
}

struct TavoCommands: Commands {
    let model: AppModel
    @FocusedValue(\.activeEditor) private var editor
    @FocusedValue(\.windowSession) private var session
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Request") { if let session { model.newTab(in: session) } }
                .keyboardShortcut("n")
            Button("New Tab") { if let session { model.newTab(in: session) } }
                .keyboardShortcut("t")
            Button("New Window") { openWindow(value: UUID()) }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button("New Folder…") { newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(folderTarget == nil)
            Divider()
            Button("Open Collection…") {
                Task {
                    if let collection = await model.presentOpenPanel(), let session, let first = collection.snapshot?.requests.first {
                        model.open(.request(collection: collection.id, request: first.id), in: session, preview: true)
                    }
                }
            }
            .keyboardShortcut("o")
        }
        CommandGroup(replacing: .saveItem) {
            Button("Close Tab") { closeTab() }
                .keyboardShortcut("w")
            Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            Button("Reopen Closed Tab") { if let session { model.reopenClosedTab(in: session) } }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(session?.closed.isEmpty != false)
            Divider()
            Button("Save") {
                if let editor { Task { await model.save(editor) } }
            }
            .keyboardShortcut("s")
            .disabled(editor == nil)
            Divider()
            Button("Export Collection…") {
                if let session, let (collection, _) = folderTarget {
                    session.exporting = ExportRequest(collection: collection.id, scope: .collection)
                }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(folderTarget == nil || session?.exporting != nil)
            Button("Import…") {
                if let session, let source = model.chooseImportSource() {
                    session.importing = ImportSheetRequest(source: source, collection: folderTarget?.0.id)
                }
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(session == nil || session?.importing != nil)
            Button("Import from Clipboard") {
                guard let session else { return }
                if let source = model.clipboardImportSource() {
                    session.importing = ImportSheetRequest(source: source, collection: folderTarget?.0.id)
                } else {
                    model.alertMessage = "The clipboard has no text to import."
                }
            }
            .keyboardShortcut("i", modifiers: [.command, .shift, .option])
            .disabled(session == nil || session?.importing != nil)
        }
        CommandGroup(after: .sidebar) {
            Button("Environments and Variables…") { session?.showVariables() }
                .keyboardShortcut("0", modifiers: [.command, .option])
                .disabled(session == nil || session?.variablesManager != nil)
            Button("Show Next Tab") { selectTab(offset: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Show Previous Tab") { selectTab(offset: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
        }
        CommandMenu("Request") {
            Button("Send") { if let editor { model.send(editor) } }
                .keyboardShortcut(.return)
                .disabled(editor?.canSend != true)
            Button("Cancel Request") { editor?.cancel() }
                .keyboardShortcut(".")
                .disabled(editor?.isRunning != true)
            Divider()
            Button("Copy as Command…") { editor?.isPresentingSnippet = true }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(editor == nil)
        }
    }

    /// The collection and folder of the selected request, where ⇧⌘N creates a folder.
    private var folderTarget: (WorkspaceCollection, UUID?)? {
        guard case .request(let collectionID, let requestID)? = session?.selection,
              let collection = model.collection(collectionID), let snapshot = collection.snapshot else { return nil }
        return (collection, snapshot.request(requestID)?.parent)
    }

    private func newFolder() {
        guard let (collection, parent) = folderTarget else { return }
        Task { await model.createFolder(named: "New Folder", in: parent, of: collection) }
    }

    private func closeTab() {
        guard let session, let item = session.selection else {
            NSApp.keyWindow?.performClose(nil)
            return
        }
        if model.closingNeedsConfirmation(item, in: session) {
            session.closing = item
        } else {
            model.close(item, in: session)
        }
    }

    private func selectTab(offset: Int) {
        guard let session, !session.tabs.isEmpty else { return }
        let current = session.tabs.firstIndex { $0.item == session.selection } ?? 0
        session.selection = session.tabs[(current + offset + session.tabs.count) % session.tabs.count].item
    }
}
