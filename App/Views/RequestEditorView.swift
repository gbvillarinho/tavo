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
                        Button("Show Variables") { session.showVariables() }
                        Button("Dismiss") { editor.sendProblems = [] }
                    }
                }
                RequestLine(editor: editor, fields: fields)
                RequestDetails(http: $editor.draft.http, fields: fields)
            }
            .padding(.horizontal, RequestBar.margin)
            .padding(.top, 12)
            .padding(.bottom, 8)
        } bottom: {
            ResponseView(editor: editor)
        }
        // The window keeps the request's name (Window menu, Mission Control), but the toolbar doesn't show it:
        // the selected tab already names it and marks unsaved changes, one line below.
        .navigationTitle(editor.draft.name)
        .onChange(of: editor.hasUnsavedChanges) { _, edited in if edited { session.pin(editor.item) } }
        .sheet(isPresented: $editor.isPresentingSaveSheet) {
            SaveRequestSheet(editor: editor, session: session)
        }
        .sheet(isPresented: $editor.isPresentingSnippet) {
            RequestSnippetSheet(editor: editor)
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
               code: TemplateTextView.CodeStyle? = nil, onSubmit: @escaping () -> Void = {}, onFocusChange: ((Bool) -> Void)? = nil,
               onPaste: ((String) -> (() -> Void)?)? = nil) -> TemplateTextView {
        TemplateTextView(text: text, multiline: multiline, bordered: bordered, placeholder: placeholder, accessibilityLabel: label, info: info, names: names,
                         onSubmit: onSubmit, onFocusChange: onFocusChange, details: details, onCreateVariable: createVariable, code: code, onPaste: onPaste)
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
    @State private var isSendHovered = false

    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
    private static let methodFont = Font.body.monospaced().weight(.semibold)

    var body: some View {
        // Method and URL share one quiet field, so they read as one address; Send stands beside it as
        // the only prominent control. Both share the same height and corner radius.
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
                    HStack(spacing: 8) {
                        // As wide as the longest standard method, so the URL doesn't move when the method
                        // changes; a longer custom method truncates (it stays in the tooltip and value).
                        Text("OPTIONS")
                            .font(Self.methodFont)
                            .hidden()
                            .overlay(alignment: .leading) {
                                MethodLabel(method: editor.draft.http.method, font: Self.methodFont)
                                    .truncationMode(.tail)
                            }
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(height: RequestBar.height)
                    .contentShape(.rect)
                }
                // A plain button draws the label as laid out here; the borderless menu style reordered it
                // (chevron first) and sized it to the method's name.
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.leading, 10)
                .padding(.trailing, 8)
                .help("HTTP Method: \(editor.draft.http.method)")
                .accessibilityLabel("Method")
                .accessibilityValue(editor.draft.http.method)

                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1, height: 16)
                    .accessibilityHidden(true)

                fields.field(Binding(get: { urlText }, set: { urlText = $0; editor.setDisplayURL($0) }), label: "Request URL",
                             placeholder: "Enter URL or paste text", bordered: false,
                             onSubmit: { model.send(editor) }, onFocusChange: { isURLFocused = $0 },
                             onPaste: { model.pasteCurlCommand($0, into: editor) })
                    .padding(.horizontal, 6)
                    .onChange(of: editor.displayURL, initial: true) { _, shown in
                        if !editor.isShown(by: urlText) { urlText = shown }
                    }

                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1, height: 16)
                    .accessibilityHidden(true)

                // The end of the address group: the same request as a command to copy.
                Button("Copy as Command…", systemImage: "chevron.left.forwardslash.chevron.right") { editor.isPresentingSnippet = true }
                    .buttonStyle(URLBarIconButtonStyle())
                    .help("Copy as cURL or HTTPie (⌥⌘C)")
            }
            .frame(height: RequestBar.height)
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: RequestBar.cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: RequestBar.cornerRadius)
                    .strokeBorder(isURLFocused ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor), lineWidth: isURLFocused ? 2 : 1)
            }

            if editor.isRunning {
                Button("Cancel") { editor.cancel() }
                    .buttonStyle(RequestBarButtonStyle(prominent: false))
                    .help("Cancel Request (⌘.)")
            } else {
                // ⌘↩ belongs to Request ▸ Send, so the shortcut has a single owner; the button only shows it.
                Button { model.send(editor) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Send")
                        if isSendHovered && editor.canSend {
                            Text("⌘↩")
                                .font(RequestBar.secondaryFont)
                                .opacity(0.75)
                                .transition(.opacity)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .buttonStyle(RequestBarButtonStyle(prominent: true))
                .disabled(!editor.canSend)
                .help("Send (⌘↩)")
                .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { isSendHovered = inside } }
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

/// An icon button at the end of the URL bar, inside its border: secondary, brightening on hover, with a
/// soft background while pressed. As tall as the bar, so the whole end of the group is clickable.
private struct URLBarIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyledLabel(configuration: configuration)
    }

    private struct StyledLabel: View {
        let configuration: ButtonStyleConfiguration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.callout.weight(.medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(Color.primary.opacity(configuration.isPressed ? 0.12 : isHovered ? 0.06 : 0), in: .rect(cornerRadius: 4))
                .padding(.horizontal, 5)
                .frame(height: RequestBar.height)
                .contentShape(.rect)
                .onHover { isHovered = $0 }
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
        VStack(alignment: .leading, spacing: 6) {
            SectionTabBar(label: "Section", items: Tab.allCases.map { SectionTabItem(tab: $0, title: $0.rawValue, count: count(for: $0)) }, selection: $tab)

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

    /// Rows that will be sent: enabled and not blank.
    private func count(for tab: Tab) -> Int {
        let rows = switch tab {
        case .params: http.query
        case .headers: http.headers
        case .body: [KeyValue]()
        }
        return rows.filter { $0.enabled && !($0.name.isEmpty && $0.value.isEmpty) }.count
    }
}

/// Ordered, editable name/value rows; duplicates and disabled rows are kept. Rows are separated by
/// hairlines only, without stripes or a bezel per cell; a disabled row is dimmed. A blank row always
/// follows the last one (and is all there is when there are no rows): typing in it makes it a real row
/// and a new blank row appears below, so adding needs no button and the empty state is the editor itself.
struct KeyValueList: View {
    @Binding var rows: [KeyValue]
    let kind: String
    let fields: TemplateFields
    /// The identity the blank row keeps when it becomes a real row, so its view (and the focused field
    /// in it) carries over instead of being rebuilt mid-keystroke.
    @State private var blankID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Column titles only once there are rows; the blank row's placeholders name the columns before that.
            if !rows.isEmpty {
                HStack(spacing: 0) {
                    Color.clear.frame(width: Self.toggleWidth, height: 1)
                    Text("Key").frame(maxWidth: .infinity, alignment: .leading).padding(.leading, Self.textLeading)
                    Text("Value").frame(maxWidth: .infinity, alignment: .leading).padding(.leading, Self.textLeading)
                    Color.clear.frame(width: Self.removeWidth, height: 1)
                }
                .font(RequestBar.secondaryFont)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
                .padding(.bottom, 4)
                .overlay(alignment: .bottom) { Hairline() }
                .accessibilityHidden(true)
            }

            List {
                ForEach(rows + [blankRow]) { row in
                    let isBlank = row.id == blankID
                    KeyValueRow(row: binding(for: row.id), kind: kind, isBlankRow: isBlank, fields: fields) {
                        rows.removeAll { $0.id == row.id }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .moveDisabled(isBlank)
                }
                .onMove { rows.move(fromOffsets: $0, toOffset: min($1, rows.count)) }
            }
            .listStyle(.plain)
            .alternatingRowBackgrounds(.disabled)
            .scrollContentBackground(.hidden)
            // The plain list insets its rows by 8 pt on each side; undo it so the rows start at the
            // margin of the URL bar and the tabs.
            .padding(.horizontal, -Self.listInset)
        }
    }

    private var blankRow: KeyValue {
        var row = KeyValue(name: "", value: "")
        row.id = blankID
        return row
    }

    private func binding(for id: UUID) -> Binding<KeyValue> {
        Binding {
            rows.first { $0.id == id } ?? blankRow
        } set: { row in
            if let index = rows.firstIndex(where: { $0.id == id }) {
                rows[index] = row
            } else if id == blankID, !row.name.isEmpty || !row.value.isEmpty {
                rows.append(row)
                blankID = UUID()
            }
        }
    }

    private static let listInset: CGFloat = 8
    fileprivate static let toggleWidth: CGFloat = 22
    fileprivate static let removeWidth: CGFloat = 28
    fileprivate static let cellInset: CGFloat = 6
    /// Where a cell's text starts: the cell inset plus the text view's inset (2) and line fragment padding (5) - 2.
    private static let textLeading: CGFloat = cellInset + 5
}

private struct KeyValueRow: View {
    @Binding var row: KeyValue
    let kind: String
    /// The blank row after the last one: an inactive checkbox and no remove button until typing makes it a row.
    let isBlankRow: Bool
    let fields: TemplateFields
    let remove: () -> Void
    @State private var focusedCell: Cell?
    @State private var isHovered = false

    enum Cell { case name, value }

    var body: some View {
        HStack(spacing: 0) {
            // The blank row shows a dimmed, inactive checkbox so it lines up with the rows above it and
            // reads as the next row rather than as indented text.
            Toggle("Enabled", isOn: isBlankRow ? .constant(false) : $row.enabled)
                .labelsHidden()
                .controlSize(.small)
                .disabled(isBlankRow)
                .opacity(isBlankRow ? 0.5 : 1)
                // At the leading edge, so the checkbox lines up with the URL bar and the tabs.
                .frame(width: KeyValueList.toggleWidth, alignment: .leading)
                .accessibilityLabel("Send \(row.name.isEmpty ? kind.lowercased() : row.name)")
                .accessibilityHidden(isBlankRow)
            cell(.name, $row.name, label: isBlankRow ? "New \(kind.lowercased()) name" : "\(kind) name", placeholder: "Key")
            Hairline(axis: .vertical).padding(.vertical, 6)
            cell(.value, $row.value, label: isBlankRow ? "New \(kind.lowercased()) value" : "\(kind) value", placeholder: "Value")
            if isBlankRow {
                Color.clear.frame(width: KeyValueList.removeWidth, height: 1)
            } else {
                Button("Remove \(kind)", systemImage: "minus.circle") { remove() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .frame(width: KeyValueList.removeWidth)
                    // Shown on hover or while editing the row; it stays reachable by keyboard and VoiceOver.
                    .opacity(isHovered || focusedCell != nil ? 1 : 0)
            }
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
                // In this row rather than above the editor, so the editor doesn't jump when the first character is typed.
                if case .text(let text, _) = http.body, !text.isEmpty, ["GET", "HEAD"].contains(http.method.uppercased()) {
                    Label("URLSession can't send a body with \(http.method.uppercased()). Choose another method or remove the body.", systemImage: "exclamationmark.triangle")
                        .font(RequestBar.secondaryFont)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
            if case .text(let text, let contentType) = http.body {
                fields.field(Binding(get: { text }, set: { setBodyText($0) }), label: "Request body", multiline: true,
                             code: contentType.lowercased().contains("json") ? .json : .plain)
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
