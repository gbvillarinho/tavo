import AppKit
import SwiftUI
import TavoKit

/// Import of a file, folder or clipboard text, from the File menu and the sidebar. It previews what
/// would be created (detected format, counts and every finding), asks how to handle recognized
/// credentials only when there are some, and writes nothing until Import: either a new collection, or one
/// new folder in an open collection with its conflicts listed. A temporary native layout until the
/// owner's design arrives.
struct ImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: ImportSheetRequest

    private enum Destination: Hashable {
        case newCollection
        case collection(UUID)
    }

    @State private var credentials = ImportCredentials.secrets
    @State private var destination: Destination
    @State private var name = ""
    @State private var parent = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appending(path: "Tavo/Collections", directoryHint: .isDirectory)
    @State private var usesDefaultLocation = true
    @State private var variablePolicy = ImportVariableConflicts.keepExisting
    @State private var acceptsDifferences = false
    @State private var plan: ImportPlan?
    @State private var problem: String?
    @State private var importing = false
    @State private var done: String?

    init(request: ImportSheetRequest) {
        self.request = request
        _destination = State(initialValue: request.collection.map(Destination.collection) ?? .newCollection)
    }

    private var targetCollection: WorkspaceCollection? {
        if case .collection(let id) = destination { model.collection(id) } else { nil }
    }

    /// The import as it would be added to the chosen open collection, with its conflicts.
    private var prepared: PreparedImport? {
        guard let plan, let snapshot = targetCollection?.snapshot else { return nil }
        return plan.prepare(into: snapshot, parent: nil, variables: variablePolicy)
    }

    private var blockers: [ImportFinding] {
        plan?.findings.filter { $0.severity == .fatal || ($0.severity == .lossy && !acceptsDifferences) } ?? []
    }

    private var nameProblem: String? {
        destination == .newCollection ? CollectionDestination.validationError(name) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let done {
                finished(done)
            } else {
                header
                Divider()
                summary
                findings
                if plan != nil {
                    settings
                    conflicts
                }
                footer
            }
        }
        .padding(20)
        .frame(width: 600)
        .interactiveDismissDisabled(importing)
        .task(id: credentials) { await preview() }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text("Nothing in the import is run or sent, and the original is not changed.")
                .font(RequestBar.secondaryFont)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let plan {
                Text(plan.formatTitle).font(RequestBar.secondaryFont.weight(.medium))
                Text(Self.describe(plan.summary)).font(RequestBar.secondaryFont)
            } else if problem == nil {
                ProgressView().controlSize(.small)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(RequestBar.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var findings: some View {
        if let plan, !plan.findings.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(ExportFinding.Severity.allCases, id: \.self) { severity in
                        let group = plan.findings.filter { $0.severity == severity }
                        if !group.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(heading(severity, count: group.count)).font(.subheadline.weight(.semibold))
                                ForEach(group) { FindingRow(finding: $0, isBlocking: blockers.contains($0)) }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            if plan.findings.contains(where: { $0.severity == .lossy }) {
                Toggle("Import with the differences listed above", isOn: $acceptsDifferences)
            }
        }
    }

    @ViewBuilder
    private var settings: some View {
        Form {
            if plan?.hasCredentials == true {
                Picker("Credentials", selection: $credentials) {
                    Text("Store in the Keychain as secret variables").tag(ImportCredentials.secrets)
                    Text("Keep as text in the collection files").tag(ImportCredentials.plainText)
                }
                Text("Credentials are recognized by name and pattern, which can miss some. Review the imported requests before sharing the collection.")
                    .font(RequestBar.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker("Destination", selection: $destination) {
                Text("New collection").tag(Destination.newCollection)
                if !model.collections.filter({ $0.store != nil }).isEmpty {
                    Divider()
                    ForEach(model.collections.filter { $0.store != nil }, id: \.id) { Text($0.name).tag(Destination.collection($0.id)) }
                }
            }
            if destination == .newCollection {
                TextField("Name", text: $name)
                LabeledContent("Location") {
                    HStack {
                        Text(parent.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Button("Choose…", action: chooseFolder)
                    }
                }
            }
        }
        .formStyle(.columns)
        .disabled(importing)
    }

    @ViewBuilder
    private var conflicts: some View {
        if let prepared, !prepared.conflicts.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Already in “\(targetCollection?.name ?? "")”").font(.subheadline.weight(.semibold))
                if prepared.conflicts.contains(where: { $0.kind == .variable }) {
                    Picker("Collection variables with the same name", selection: $variablePolicy) {
                        Text("Keep the existing values").tag(ImportVariableConflicts.keepExisting)
                        Text("Use the imported values").tag(ImportVariableConflicts.useImported)
                    }
                    .fixedSize()
                }
                ForEach(prepared.conflicts) { conflict in
                    Text(conflict.message).font(RequestBar.secondaryFont).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(importing)
            Button(importing ? "Importing…" : "Import") { Task { await commit() } }
                .keyboardShortcut(.defaultAction)
                .disabled(plan == nil || !blockers.isEmpty || importing || nameProblem != nil || (destination != .newCollection && prepared == nil))
        }
    }

    private func finished(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(message, systemImage: "checkmark.circle").font(.headline)
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(RequestBar.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: Actions

    private func preview() async {
        let taken = Set(targetCollection?.snapshot?.manifest.variables.map(\.name) ?? [])
        do {
            let result = try await model.planImport(request.source, credentials: credentials, takenVariableNames: taken)
            guard !Task.isCancelled else { return }
            if plan == nil || name.isEmpty { name = result.suggestedName }
            plan = result
            problem = nil
        } catch is CancellationError {
        } catch {
            plan = nil
            problem = error.localizedDescription
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Collection Location"
        panel.message = "Choose the folder where the imported collection will be created."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            parent = url
            usesDefaultLocation = false
        }
    }

    private func commit() async {
        guard let plan else { return }
        importing = true
        defer { importing = false }
        let summary = Self.describe(plan.summary)
        do {
            switch destination {
            case .newCollection:
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                do {
                    let collection = try await model.importAsNewCollection(plan, named: trimmed, in: parent, createsParent: usesDefaultLocation)
                    done = "Imported “\(collection.name)”: \(summary)"
                } catch ImportError.writeFailed(let reason) where reason.hasPrefix("the Keychain") {
                    done = "Imported “\(trimmed)”: \(summary)"
                    problem = reason.prefix(1).uppercased() + reason.dropFirst()
                }
            case .collection:
                guard let prepared, let collection = targetCollection else { return }
                try await model.importIntoCollection(prepared, collection: collection)
                done = "Imported into “\(collection.name)”: \(summary)"
            }
            AccessibilityNotification.Announcement(done ?? "Imported").post()
        } catch {
            problem = error.localizedDescription
        }
    }

    // MARK: Text

    private var title: String {
        switch request.source {
        case .url(let url): "Import “\(url.lastPathComponent)”"
        case .text: "Import from Clipboard"
        }
    }

    private func heading(_ severity: ExportFinding.Severity, count: Int) -> String {
        switch severity {
        case .fatal: "Can't import"
        case .security: "Credentials"
        case .lossy: "Not imported exactly"
        case .info: count == 1 ? "Note" : "Notes"
        }
    }

    static func describe(_ s: ImportSummary) -> String {
        func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        var parts = [count(s.requests, "request"), count(s.folders, "folder"), count(s.environments, "environment"), count(s.variables, "variable")]
        if s.secrets > 0 { parts.append("\(s.secrets) secret") }
        return parts.joined(separator: ", ")
    }
}
