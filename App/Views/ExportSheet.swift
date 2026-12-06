import AppKit
import SwiftUI
import TavoKit

/// Export of a collection, folder, request or environments, shared by the sidebar, the Environments and
/// Variables sheet and the File menu. It previews the exact output from the saved files, lists what a
/// recipient would see differently, and publishes only after the user accepts each kind of finding:
/// suspected credentials by exporting a redacted copy, differences by accepting them. A temporary native
/// layout until the owner's design arrives.
struct ExportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: ExportRequest

    @State private var format: ExportFormat
    /// Environments included with a collection, folder or request.
    @State private var included: Set<UUID>
    @State private var resolvesShared = false
    @State private var curlEnvironment: UUID?
    @State private var redact = false
    @State private var acceptsDifferences = false
    @State private var plan: ExportPlan?
    @State private var problem: String?
    @State private var publishing = false
    @State private var published: URL?
    @State private var copied = false

    init(request: ExportRequest, collection: WorkspaceCollection?) {
        self.request = request
        let formats = ExportFormat.available(for: request.scope)
        _format = State(initialValue: request.format.flatMap { formats.contains($0) ? $0 : nil } ?? .tavo)
        let environments = collection?.snapshot?.environments.map(\.id) ?? []
        _included = State(initialValue: request.scope == .collection ? Set(environments) : [])
        _curlEnvironment = State(initialValue: collection?.activeEnvironmentEntry?.id)
    }

    private var collection: WorkspaceCollection? { model.collection(request.collection) }
    private var environments: [EnvironmentEntry] { collection?.snapshot?.environments ?? [] }
    private var blockers: [ExportFinding] { plan?.blockers(allowLossy: acceptsDifferences) ?? [] }

    /// Everything the preview depends on; a change previews again.
    private struct Options: Equatable {
        var format: ExportFormat
        var included: Set<UUID>
        var resolvesShared: Bool
        var curlEnvironment: UUID?
        var redact: Bool
    }

    private var options: Options {
        Options(format: format, included: included, resolvesShared: resolvesShared, curlEnvironment: curlEnvironment, redact: redact)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let published {
                done(published)
            } else {
                header
                settings
                Divider()
                summary
                findings
                footer
            }
        }
        .padding(20)
        .frame(width: 600)
        .task(id: options) { await preview() }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text("Exports the saved files. Secrets, local values and global variables are never included.")
                .font(RequestBar.secondaryFont)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var settings: some View {
        Form {
            Picker("Format", selection: $format) {
                ForEach(ExportFormat.available(for: request.scope), id: \.self) { Text($0.title).tag($0) }
            }
            if format == .curl {
                Picker("Variables", selection: $resolvesShared) {
                    Text("Keep references ({{name}})").tag(false)
                    Text("Use shared values").tag(true)
                }
                if resolvesShared {
                    Picker("Environment", selection: $curlEnvironment) {
                        Text("None").tag(UUID?.none)
                        ForEach(environments) { Text($0.document.name).tag(Optional($0.id)) }
                    }
                }
            } else if request.scope.includesCollectionContent && !environments.isEmpty {
                LabeledContent("Environments") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(environments) { entry in
                            Toggle(entry.document.name, isOn: Binding(
                                get: { included.contains(entry.id) },
                                set: { if $0 { included.insert(entry.id) } else { included.remove(entry.id) } }
                            ))
                        }
                    }
                }
            }
        }
        .formStyle(.columns)
    }

    @ViewBuilder
    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let plan {
                Text(Self.describe(plan.summary)).font(RequestBar.secondaryFont)
            } else if problem == nil {
                ProgressView().controlSize(.small)
            }
            if let collection, case let edited = model.editedRequestCount(in: request.scope, of: collection), edited > 0 {
                Text("Saved versions • \(edited) edited request\(edited == 1 ? "" : "s") excluded")
                    .font(RequestBar.secondaryFont)
                    .foregroundStyle(.secondary)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(RequestBar.secondaryFont)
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
            .frame(maxHeight: 260)
            .fixedSize(horizontal: false, vertical: true)
        }
        if let plan {
            VStack(alignment: .leading, spacing: 4) {
                if plan.hasSecurityFindings || redact {
                    Toggle("Export a redacted copy, without values that look like credentials", isOn: $redact)
                }
                if plan.hasLossyFindings {
                    Toggle("Accept the differences listed above", isOn: $acceptsDifferences)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            if format == .curl {
                Button { copy() } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc").frame(minWidth: 72)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan?.artifact.text == nil || !blockers.isEmpty)
            } else {
                Button(publishing ? "Exporting…" : "Export…") { Task { await export() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(plan == nil || !blockers.isEmpty || publishing)
            }
        }
    }

    private func done(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Exported “\(url.lastPathComponent)”", systemImage: "checkmark.circle").font(.headline)
            Text(url.deletingLastPathComponent().path).font(RequestBar.secondaryFont).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Spacer()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: Actions

    private func preview() async {
        guard let collection else { problem = "The collection is no longer open."; return }
        copied = false
        let inclusion: EnvironmentInclusion? = switch request.scope {
        case .environments: nil
        case _ where format == .curl: .only(resolvesShared ? curlEnvironment.map { [$0] } ?? [] : [])
        default: .only(environments.map(\.id).filter(included.contains))
        }
        let curl: CurlValues = resolvesShared ? .sharedValues(environment: curlEnvironment) : .template
        do {
            let result = try await model.planExport(collection, scope: request.scope, environments: inclusion, format: format, redact: redact, curl: curl)
            guard !Task.isCancelled else { return }
            plan = result
            problem = nil
        } catch is CancellationError {
        } catch {
            plan = nil
            problem = error.localizedDescription
        }
    }

    private func export() async {
        guard let plan else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = plan.artifact.suggestedName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.message = plan.artifact.layout == .directory
            ? "Export creates a new folder. An existing folder is never replaced."
            : "Export creates a new file, or replaces the file you confirm."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // The panel has asked before replacing a file: replace it only as it is now.
        var reviewed: Fingerprint?
        switch ExportPublisher.inspect(url) {
        case .existingFile(let fingerprint) where plan.artifact.layout == .file: reviewed = fingerprint
        case .existingFile, .existingDirectory:
            problem = "“\(url.lastPathComponent)” already exists, and Tavo never replaces a folder or puts a folder in place of a file. Choose another name."
            return
        case .unusable(let reason):
            problem = "“\(url.lastPathComponent)” can't be used: \(reason)"
            return
        case .available: break
        }
        publishing = true
        defer { publishing = false }
        do {
            published = try await model.publishExport(plan, to: url, allowLossy: acceptsDifferences, replacing: reviewed)
            AccessibilityNotification.Announcement("Exported \(url.lastPathComponent)").post()
        } catch {
            problem = error.localizedDescription
            // The collection may have changed: preview again so the findings match what would be written.
            if case ExportError.sourceChanged = error { await preview() }
        }
    }

    private func copy() {
        guard let text = plan?.artifact.text, blockers.isEmpty else { return }
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(text.hasSuffix("\n") ? String(text.dropLast()) : text, forType: .string)
        AccessibilityNotification.Announcement("cURL command copied").post()
    }

    // MARK: Text

    private var title: String {
        let snapshot = collection?.snapshot
        return switch request.scope {
        case .collection: "Export “\(collection?.name ?? "Collection")”"
        case .folder(let id): "Export Folder “\(snapshot?.folder(id)?.manifest.name ?? "")”"
        case .request(let id) where format == .curl: "Copy “\(snapshot?.request(id)?.document.name ?? "")” as cURL"
        case .request(let id): "Export Request “\(snapshot?.request(id)?.document.name ?? "")”"
        case .environments(let ids) where ids.count == 1: "Export Environment “\(snapshot?.environment(ids[0])?.document.name ?? "")”"
        case .environments: "Export Environments"
        }
    }

    private func heading(_ severity: ExportFinding.Severity, count: Int) -> String {
        switch severity {
        case .fatal: "Can't export"
        case .security: redact ? "Removed from the copy" : "Possible credentials"
        case .lossy: "Differences in \(format.title)"
        case .info: count == 1 ? "Note" : "Notes"
        }
    }

    static func describe(_ s: ExportSummary) -> String {
        func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        var parts: [String] = []
        if s.requests > 0 || s.folders > 0 { parts += [count(s.requests, "request"), count(s.folders, "folder")] }
        parts.append(count(s.environments, "environment"))
        var text = parts.joined(separator: ", ")
        if s.contextFolders > 0 { text += " (+\(count(s.contextFolders, "ancestor folder")) as context)" }
        return text
    }
}

/// One finding; also used by the import sheet.
struct FindingRow: View {
    let finding: ExportFinding
    let isBlocking: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(finding.entity.label + (finding.field.map { ", \($0)" } ?? ""))
                .font(RequestBar.secondaryFont.weight(.medium))
            Text(finding.message + (isBlocking ? finding.remedy.map { " \($0)" } ?? "" : ""))
                .font(RequestBar.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
