import SwiftUI
import TavoKit

struct RequestEditorView: View {
    @Environment(AppModel.self) private var model
    @Bindable var editor: RequestEditor
    let session: WindowSession

    var body: some View {
        let fields = TemplateFields(model: model, editor: editor, session: session)
        // Not VSplitView: inside the detail column it inflated the window's minimum width (twice the
        // inspector's width when the inspector was shown), so the window outgrew the screen in full screen.
        EditorResponseSplit {
            VStack(alignment: .leading, spacing: 12) {
                if let restriction = editor.restriction {
                    Label("Read-only: \(restriction.description)", systemImage: "lock")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                FileStateBanner(editor: editor, session: session)
                if !editor.droppedCredentials.isEmpty {
                    Banner(systemImage: "key", text: "These credential values were not kept when Tavo quit, because Tavo never writes them to disk outside the Keychain: \(editor.droppedCredentials.joined(separator: ", ")).") {
                        Button("Dismiss") { editor.droppedCredentials = [] }
                    }
                }
                if !editor.sendProblems.isEmpty {
                    Banner(systemImage: "exclamationmark.triangle", text: "Not sent. " + editor.sendProblems.map(\.description).joined(separator: " "), tint: .red) {
                        Button("Show Variables") { session.showsInspector = true }
                        Button("Dismiss") { editor.sendProblems = [] }
                    }
                }
                RequestLine(editor: editor, fields: fields)
                RequestDetails(http: $editor.draft.http, fields: fields)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)
        } bottom: {
            ResponseView(editor: editor)
        }
        .navigationTitle(editor.draft.name)
        .navigationSubtitle(editor.hasUnsavedChanges ? "Edited" : "")
        .onChange(of: editor.hasUnsavedChanges) { _, edited in if edited { session.pin(editor.item) } }
        .sheet(isPresented: $editor.isPresentingSaveSheet) {
            SaveRequestSheet(editor: editor, session: session)
        }
        .sheet(item: $editor.creatingVariable) { request in
            CreateVariableSheet(value: request.value, editor: editor) { name in request.replace(name) }
        }
        .confirmationDialog(
            "Send to “\(editor.confirmingSendIn ?? "")”?",
            isPresented: Binding(get: { editor.confirmingSendIn != nil }, set: { if !$0 { editor.confirmingSendIn = nil } })
        ) {
            Button("Send") { model.send(editor, confirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This environment asks for confirmation before each request is sent.")
        }
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(get: { isDialog(editor.savePrompt) }, set: { if !$0 { editor.savePrompt = nil } }),
            presenting: editor.savePrompt
        ) { prompt in
            switch prompt {
            case .sensitive(_, let pending):
                Button("Store as Secrets") {
                    Task { if let item = await model.storeCredentialsAsSecrets(pending, from: editor) { model.open(item, in: session, preview: false) } }
                }
                .keyboardShortcut(.defaultAction)
                Button("Save Without Values") { retry(pending, .remove) }
                Button("Save Including Values", role: .destructive) { retry(pending, .include) }
            case .conflict(_, let pending, let canReplace):
                Button("Save as Copy") {
                    Task { if let item = await model.saveAsCopy(pending, from: editor) { model.open(item, in: session, preview: false) } }
                }
                if canReplace {
                    Button("Replace", role: .destructive) {
                        Task { await model.commit(pending, from: editor, replacing: true) }
                    }
                }
            case .failed:
                EmptyView()
            }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            switch prompt {
            case .sensitive(let names, _):
                Text("\(names.joined(separator: ", ")) may contain credentials. Collection files are plain text and are often shared through Git. Store as Secrets keeps the values in this Mac's Keychain and saves references to them instead.")
            case .conflict(let message, _, let canReplace):
                Text(message + (canReplace ? " Replace overwrites the version on disk with yours." : ""))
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
        Task { await model.commit(pending, from: editor, sensitiveValues: choice) }
    }
}

/// The editor above the response, with a draggable 1 px divider between them.
private struct EditorResponseSplit<Top: View, Bottom: View>: View {
    @ViewBuilder let top: Top
    @ViewBuilder let bottom: Bottom
    /// The editor's share of the height.
    @State private var fraction: CGFloat = 0.45
    @State private var dragStart: CGFloat?

    private static var minTop: CGFloat { 220 }
    private static var minBottom: CGFloat { 160 }

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            let topHeight = clamped(fraction * height, in: height)
            VStack(spacing: 0) {
                top.frame(maxWidth: .infinity, maxHeight: topHeight, alignment: .top).frame(height: topHeight, alignment: .top).clipped()
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(height: 1)
                    .overlay {
                        Capsule()
                            .fill(Color(nsColor: .tertiaryLabelColor))
                            .frame(width: 28, height: 3)
                            .allowsHitTesting(false)
                    }
                    .overlay {
                        // A wider, invisible handle than the visible line it moves.
                        Color.clear
                            .frame(height: 9)
                            .contentShape(.rect)
                            .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("split"))
                                .onChanged { value in
                                    let start = dragStart ?? topHeight
                                    dragStart = start
                                    fraction = clamped(start + value.translation.height, in: height) / max(height, 1)
                                }
                                .onEnded { _ in dragStart = nil })
                    }
                    .zIndex(1)
                    .accessibilityElement()
                    .accessibilityLabel("Response divider")
                    .accessibilityValue("\(Int(fraction * 100)) percent")
                    .accessibilityAdjustableAction { direction in
                        let step: CGFloat = direction == .increment ? 0.05 : -0.05
                        fraction = clamped((fraction + step) * height, in: height) / max(height, 1)
                    }
                bottom.frame(maxHeight: .infinity).clipped()
            }
            .coordinateSpace(.named("split"))
        }
        // No minimum width: any minimum here is counted twice toward the window's while the inspector is shown.
        .frame(minHeight: Self.minTop + Self.minBottom)
    }

    private func clamped(_ value: CGFloat, in height: CGFloat) -> CGFloat {
        min(max(value, Self.minTop), max(height - Self.minBottom, Self.minTop))
    }
}

/// What the request's template fields need: how each reference looks, the names to complete, and
/// what clicking or creating a variable does. Built once per update of the editor view.
struct TemplateFields {
    let info: (String) -> TokenInfo
    let names: [String]
    let details: (String) -> AnyView
    let createVariable: (String, @escaping (String) -> Void) -> Void

    @MainActor
    init(model: AppModel, editor: RequestEditor, session: WindowSession) {
        let context = model.variableContext(for: editor)
        let lookup = model.previewLookup(for: editor)
        info = { name in model.tokenInfo(name, in: context, secrets: lookup) }
        names = model.completionNames(in: context)
        details = { name in AnyView(ReferenceDetails(name: name, editor: editor, session: session).environment(model)) }
        createVariable = { selection, replace in
            editor.creatingVariable = CreateVariableRequest(value: selection, replace: replace)
        }
    }

    func field(_ text: Binding<String>, label: String, placeholder: String = "", multiline: Bool = false, bordered: Bool = true,
               onSubmit: @escaping () -> Void = {}, onFocusChange: ((Bool) -> Void)? = nil) -> TemplateTextView {
        TemplateTextView(text: text, multiline: multiline, bordered: bordered, placeholder: placeholder, accessibilityLabel: label, info: info, names: names,
                         onSubmit: onSubmit, onFocusChange: onFocusChange, details: details, onCreateVariable: createVariable)
    }
}

/// Shown above the editor when its file changed, disappeared or can't be read.
private struct FileStateBanner: View {
    @Environment(AppModel.self) private var model
    let editor: RequestEditor
    let session: WindowSession

    var body: some View {
        switch editor.fileState {
        case .current:
            EmptyView()
        case .changedOnDisk where !editor.keepsMineOverDisk:
            Banner(systemImage: "arrow.triangle.2.circlepath", text: "This request was changed outside Tavo, and you have unsaved changes. Nothing is overwritten unless you choose to.", tint: .orange) {
                Button("Discard Mine and Reload") { model.reloadFromDisk(editor) }
                Button("Save Mine as Copy") {
                    if case .request(let collection, _) = editor.item {
                        let folder = model.collection(collection)?.snapshot?.request(editor.draft.id)?.parent
                        Task { if let item = await model.saveAsCopy(PendingSave(document: editor.draft, collection: collection, folder: folder), from: editor) { model.open(item, in: session, preview: false) } }
                    }
                }
                Button("Keep Mine") { editor.keepsMineOverDisk = true }
            }
        case .changedOnDisk:
            EmptyView()
        case .deleted:
            Banner(systemImage: "trash", text: "The file of this request was deleted or moved outside Tavo. Save to write it again, or close the tab.", tint: .orange) {
                Button("Close Tab") { model.close(editor.item, in: session, discarding: true) }
            }
        case .unreadable(let reason):
            Banner(systemImage: "exclamationmark.triangle", text: "The file of this request can't be read right now: \(reason)", tint: .orange) {}
        }
    }
}

struct Banner<Actions: View>: View {
    let systemImage: String
    let text: String
    var tint: Color = .secondary
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Label(text, systemImage: systemImage)
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            actions
        }
        .font(.callout)
        .padding(8)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .contain)
    }
}

/// Method, URL and Send/Cancel.
private struct RequestLine: View {
    @Environment(AppModel.self) private var model
    @Bindable var editor: RequestEditor
    let fields: TemplateFields
    /// The URL field's own text, so typing is never rewritten mid-keystroke; it is parsed into the draft
    /// on every edit and replaced only when the rows change elsewhere (the Params table).
    @State private var urlText = ""
    @State private var isEditingCustomMethod = false
    @State private var customMethod = ""
    @State private var isURLFocused = false

    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    var body: some View {
        // Method and URL share one quiet field, so they read as one address; Send stands beside it as
        // the only prominent control. Both are 28 pt high (large control size) and share a baseline.
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                Menu {
                    ForEach(Self.methods, id: \.self) { method in
                        Button(method) { editor.draft.http.method = method }
                    }
                    Divider()
                    Button("Custom…") {
                        customMethod = editor.draft.http.method
                        isEditingCustomMethod = true
                    }
                } label: {
                    MethodLabel(method: editor.draft.http.method, font: .body.monospaced().weight(.semibold))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .fixedSize()
                // Room for DELETE/OPTIONS, so the URL doesn't shift when the method changes.
                .frame(minWidth: 70, alignment: .leading)
                .padding(.leading, 10)
                .padding(.trailing, 6)
                .accessibilityLabel("Method")
                .accessibilityValue(editor.draft.http.method)

                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1, height: 16)
                    .accessibilityHidden(true)

                fields.field(Binding(get: { urlText }, set: { urlText = $0; editor.setDisplayURL($0) }), label: "Request URL",
                             placeholder: "Enter request URL", bordered: false,
                             onSubmit: { model.send(editor) }, onFocusChange: { isURLFocused = $0 })
                    .padding(.horizontal, 6)
                    .onChange(of: editor.displayURL, initial: true) { _, shown in
                        if !editor.isShown(by: urlText) { urlText = shown }
                    }
            }
            .frame(height: 28)
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(isURLFocused ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor), lineWidth: isURLFocused ? 2 : 1)
            }

            Group {
                if editor.isRunning {
                    Button("Cancel") { editor.cancel() }
                        .help("Cancel Request (⌘.)")
                } else {
                    // ⌘↩ belongs to Request ▸ Send, so the shortcut has a single owner.
                    Button("Send") { model.send(editor) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!editor.canSend)
                        .help("Send (⌘↩)")
                }
            }
            .controlSize(.large)
            // Same width for Send and Cancel, so the URL field doesn't jump when a request starts.
            .frame(minWidth: 72)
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
    let fields: TemplateFields
    @State private var tab = Tab.params

    enum Tab: String, CaseIterable {
        case params = "Params", headers = "Headers", body = "Body"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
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
                KeyValueList(rows: $http.query, kind: "Parameter", fields: fields)
            case .headers:
                KeyValueList(rows: $http.headers, kind: "Header", fields: fields)
            case .body:
                BodyEditor(http: $http, fields: fields)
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

/// Ordered, editable name/value rows; duplicates and disabled rows are kept. Rows are separated by
/// hairlines only, without stripes or a bezel per cell; a disabled row is dimmed.
struct KeyValueList: View {
    @Binding var rows: [KeyValue]
    let kind: String
    let fields: TemplateFields

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Column titles only once there are columns to name.
            if !rows.isEmpty {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Color.clear.frame(width: Self.toggleWidth, height: 1)
                        Text("Name").frame(maxWidth: .infinity, alignment: .leading).padding(.leading, Self.textLeading)
                        Text("Value").frame(maxWidth: .infinity, alignment: .leading).padding(.leading, Self.textLeading)
                        Color.clear.frame(width: Self.removeWidth, height: 1)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)
                    .accessibilityHidden(true)
                    Hairline()
                }
                // The plain list insets its rows by 8 pt on each side; the header and its line follow them.
                .padding(.horizontal, Self.listInset)
            }

            if rows.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(kind == "Header" ? "No headers" : "No query parameters")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(kind == "Header" ? "Add headers to send with this request." : "Add a parameter or enter it in the URL.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Self.listInset)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .accessibilityElement(children: .combine)
            } else {
                List {
                    ForEach($rows) { $row in
                        KeyValueRow(row: $row, kind: kind, fields: fields) { rows.removeAll { $0.id == row.id } }
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                    }
                    .onMove { rows.move(fromOffsets: $0, toOffset: $1) }
                }
                .listStyle(.plain)
                .alternatingRowBackgrounds(.disabled)
                .scrollContentBackground(.hidden)
            }

            Button("Add \(kind)", systemImage: "plus") { rows.append(KeyValue(name: "", value: "")) }
                .buttonStyle(.borderless)
                .padding(.top, 6)
                .padding(.leading, Self.listInset)
        }
    }

    private static let listInset: CGFloat = 8
    fileprivate static let toggleWidth: CGFloat = 28
    fileprivate static let removeWidth: CGFloat = 28
    fileprivate static let cellInset: CGFloat = 6
    /// Where a cell's text starts: the cell inset plus the text view's inset (2) and line fragment padding (5) - 2.
    private static let textLeading: CGFloat = cellInset + 5
}

private struct KeyValueRow: View {
    @Binding var row: KeyValue
    let kind: String
    let fields: TemplateFields
    let remove: () -> Void
    @State private var focusedCell: Cell?
    @State private var isHovered = false

    enum Cell { case name, value }

    var body: some View {
        HStack(spacing: 0) {
            Toggle("Enabled", isOn: $row.enabled)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: KeyValueList.toggleWidth)
                .accessibilityLabel("Send \(row.name.isEmpty ? kind.lowercased() : row.name)")
            cell(.name, $row.name, label: "\(kind) name", placeholder: "Name")
            Hairline(axis: .vertical).padding(.vertical, 6)
            cell(.value, $row.value, label: "\(kind) value", placeholder: "Value")
            Button("Remove \(kind)", systemImage: "minus.circle") { remove() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .frame(width: KeyValueList.removeWidth)
                // Shown on hover or while editing the row; it stays reachable by keyboard and VoiceOver.
                .opacity(isHovered || focusedCell != nil ? 1 : 0)
        }
        .padding(.vertical, 4)
        .overlay(alignment: .bottom) { Hairline() }
        .contentShape(.rect)
        .onHover { isHovered = $0 }
    }

    private func cell(_ cell: Cell, _ text: Binding<String>, label: String, placeholder: String) -> some View {
        fields.field(text, label: label, placeholder: placeholder, bordered: false,
                     onFocusChange: { focused in
                         if focused { focusedCell = cell } else if focusedCell == cell { focusedCell = nil }
                     })
            .opacity(row.enabled ? 1 : 0.5)
            .padding(.horizontal, KeyValueList.cellInset - 2)
            .background(focusedCell == cell ? Color.primary.opacity(0.05) : .clear, in: .rect(cornerRadius: 4))
    }
}

private struct BodyEditor: View {
    @Binding var http: HTTPRequest
    let fields: TemplateFields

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
                fields.field(Binding(get: { text }, set: { setBodyText($0) }), label: "Request body", multiline: true)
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
