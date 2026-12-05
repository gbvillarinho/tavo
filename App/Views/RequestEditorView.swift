import SwiftUI
import TavoKit

struct RequestEditorView: View {
    @Environment(AppModel.self) private var model
    @Bindable var editor: RequestEditor
    @Binding var selection: SidebarItem?

    var body: some View {
        VSplitView {
            VStack(alignment: .leading, spacing: 10) {
                if let restriction = editor.restriction {
                    Label("Read-only: \(restriction.description)", systemImage: "lock")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                RequestLine(editor: editor)
                RequestDetails(http: $editor.draft.http)
            }
            .padding()
            .frame(minHeight: 220)

            ResponseView(editor: editor)
                .frame(minHeight: 160)
        }
        .navigationTitle(editor.draft.name)
        .navigationSubtitle(editor.hasUnsavedChanges ? "Edited" : "")
        .sheet(isPresented: $editor.isPresentingSaveSheet) {
            SaveRequestSheet(editor: editor, selection: $selection)
        }
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(get: { isDialog(editor.savePrompt) }, set: { if !$0 { editor.savePrompt = nil } }),
            presenting: editor.savePrompt
        ) { prompt in
            switch prompt {
            case .sensitive(_, let pending):
                Button("Save Without Values") { retry(pending, .remove) }
                    .keyboardShortcut(.defaultAction)
                Button("Save Including Values", role: .destructive) { retry(pending, .include) }
            case .conflict(_, let pending):
                Button("Save as Copy") {
                    Task { if let item = await model.saveAsCopy(pending, from: editor) { selection = item } }
                }
            case .failed:
                EmptyView()
            }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            switch prompt {
            case .sensitive(let names, _):
                Text("\(names.joined(separator: ", ")) may contain credentials. Collection files are plain text and are often shared through Git. Keychain storage for secrets is not available yet.")
            case .conflict(let message, _):
                Text(message)
            case .failed(let message):
                Text(message)
            }
        }
        .alert(
            "The request could not be saved.",
            isPresented: Binding(get: { if case .failed = editor.savePrompt { true } else { false } }, set: { if !$0 { editor.savePrompt = nil } })
        ) {
            Button("OK") { editor.savePrompt = nil }
        } message: {
            if case .failed(let message) = editor.savePrompt { Text(message) }
        }
    }

    private var dialogTitle: String {
        switch editor.savePrompt {
        case .sensitive: "Save values that look like credentials?"
        case .conflict: "The file changed outside Tavo."
        default: ""
        }
    }

    private func isDialog(_ prompt: SavePrompt?) -> Bool {
        switch prompt {
        case .sensitive, .conflict: true
        default: false
        }
    }

    private func retry(_ pending: PendingSave, _ choice: SensitiveValuesChoice) {
        Task { if let item = await model.commit(pending, from: editor, sensitiveValues: choice) { selection = item } }
    }
}

/// Method, URL and Send/Cancel.
private struct RequestLine: View {
    @Bindable var editor: RequestEditor
    /// The URL field's own text, so typing is never rewritten mid-keystroke; it is parsed into the draft
    /// on every edit and replaced only when the rows change elsewhere (the Params table).
    @State private var urlText = ""
    @State private var isEditingCustomMethod = false
    @State private var customMethod = ""

    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    var body: some View {
        HStack {
            Menu(editor.draft.http.method) {
                ForEach(Self.methods, id: \.self) { method in
                    Button(method) { editor.draft.http.method = method }
                }
                Divider()
                Button("Custom…") {
                    customMethod = editor.draft.http.method
                    isEditingCustomMethod = true
                }
            }
            .fixedSize()
            .accessibilityLabel("Method")
            .accessibilityValue(editor.draft.http.method)

            TextField("URL", text: Binding(get: { urlText }, set: { urlText = $0; editor.setDisplayURL($0) }), prompt: Text("http://localhost:8080/path"))
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .accessibilityLabel("Request URL")
                .onSubmit { editor.send() }
                .onChange(of: editor.displayURL, initial: true) { _, shown in
                    if !editor.isShown(by: urlText) { urlText = shown }
                }

            if editor.isRunning {
                Button("Cancel") { editor.cancel() }
                    .help("Cancel Request (⌘.)")
            } else {
                // ⌘↩ belongs to Request ▸ Send, so the shortcut has a single owner.
                Button("Send") { editor.send() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!editor.canSend)
                    .help("Send (⌘↩)")
            }
        }
        .alert("Custom Method", isPresented: $isEditingCustomMethod) {
            TextField("Method", text: $customMethod)
            Button("Use") { editor.draft.http.method = customMethod.trimmingCharacters(in: .whitespaces) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("HTTP method names are case-sensitive, for example PROPFIND or PURGE.")
        }
    }
}

private struct RequestDetails: View {
    @Binding var http: HTTPRequest
    @State private var tab = Tab.params

    enum Tab: String, CaseIterable {
        case params = "Params", headers = "Headers", body = "Body"
    }

    var body: some View {
        VStack(alignment: .leading) {
            Picker("Section", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    Text(title(for: tab)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            switch tab {
            case .params:
                KeyValueList(rows: $http.query, kind: "Parameter")
            case .headers:
                KeyValueList(rows: $http.headers, kind: "Header")
            case .body:
                BodyEditor(http: $http)
            }
        }
    }

    private func title(for tab: Tab) -> String {
        let count = switch tab {
        case .params: http.query.filter(\.enabled).count
        case .headers: http.headers.filter(\.enabled).count
        case .body: 0
        }
        return count > 0 ? "\(tab.rawValue) (\(count))" : tab.rawValue
    }
}

/// Ordered, editable name/value rows; duplicates and disabled rows are kept.
struct KeyValueList: View {
    @Binding var rows: [KeyValue]
    let kind: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            List {
                ForEach($rows) { $row in
                    HStack {
                        Toggle("Enabled", isOn: $row.enabled)
                            .labelsHidden()
                            .accessibilityLabel("Send \(row.name.isEmpty ? kind.lowercased() : row.name)")
                        TextField("Name", text: $row.name)
                            .accessibilityLabel("\(kind) name")
                        TextField("Value", text: $row.value)
                            .accessibilityLabel("\(kind) value")
                        Button("Remove \(kind)", systemImage: "minus.circle") { rows.removeAll { $0.id == row.id } }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                    .font(.body.monospaced())
                }
                .onMove { rows.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            Button("Add \(kind)", systemImage: "plus") { rows.append(KeyValue(name: "", value: "")) }
        }
    }
}

private struct BodyEditor: View {
    @Binding var http: HTTPRequest

    private static let contentTypes = [
        ("JSON", "application/json"), ("XML", "application/xml"), ("Text", "text/plain"), ("HTML", "text/html"),
    ]

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Picker("Body", selection: Binding(get: { isText }, set: { setText($0) })) {
                    Text("None").tag(false)
                    Text("Text").tag(true)
                }
                .fixedSize()
                if case .text(_, let contentType) = http.body {
                    Picker("Content Type", selection: Binding(get: { contentType }, set: { setContentType($0) })) {
                        ForEach(Self.contentTypes, id: \.1) { Text($0.0).tag($0.1) }
                        if !Self.contentTypes.map(\.1).contains(contentType) { Text(contentType).tag(contentType) }
                    }
                    .fixedSize()
                    TextField("Content type", text: Binding(get: { contentType }, set: { setContentType($0) }))
                        .font(.body.monospaced())
                        .frame(maxWidth: 260)
                }
            }
            if case .text(let text, _) = http.body {
                if !text.isEmpty, ["GET", "HEAD"].contains(http.method.uppercased()) {
                    Label("URLSession can't send a body with \(http.method.uppercased()). Choose another method or remove the body.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                TextEditor(text: Binding(get: { text }, set: { setBodyText($0) }))
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    .accessibilityLabel("Request body")
            } else {
                Text("This request has no body.").foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private var isText: Bool {
        if case .text = http.body { return true }
        return false
    }

    private func setText(_ on: Bool) {
        http.body = on ? .text("", contentType: "application/json") : .none
    }

    private func setContentType(_ contentType: String) {
        if case .text(let text, _) = http.body { http.body = .text(text, contentType: contentType) }
    }

    private func setBodyText(_ text: String) {
        if case .text(_, let contentType) = http.body { http.body = .text(text, contentType: contentType) }
    }
}
