import Foundation
import TavoKit

/// What the export sheet opens on: part of one collection and, optionally, a preselected format.
struct ExportRequest: Identifiable {
    let id = UUID()
    let collection: UUID
    let scope: ExportScope
    var format: ExportFormat?
}

extension AppModel {
    /// Edited, unsaved requests inside `scope`. Export reads the saved files, so these edits are left out.
    func editedRequestCount(in scope: ExportScope, of collection: WorkspaceCollection) -> Int {
        let ids: [UUID] = switch scope {
        case .collection: collection.snapshot?.requests.map(\.id) ?? []
        case .folder(let id), .request(let id): requestIDs(in: id, of: collection)
        case .environments: []
        }
        return ids.count { openEditor(for: .request(collection: collection.id, request: $0))?.hasUnsavedChanges == true }
    }

    /// Reads the collection again and previews the export, off the main actor. Nothing is written.
    func planExport(
        _ collection: WorkspaceCollection, scope: ExportScope, environments: EnvironmentInclusion?,
        format: ExportFormat, redact: Bool, curl: CurlValues
    ) async throws -> ExportPlan {
        let root = collection.snapshot?.root ?? URL(fileURLWithPath: collection.path)
        let journal = journalDirectory
        return try await Task.detached(priority: .userInitiated) {
            let source = try ExportSource.capture(collection: root, scope: scope, environments: environments, journalDirectory: journal)
            return try Exporter.plan(source, format: format, redact: redact, curl: curl)
        }.value
    }

    /// Publishes a previewed export to `destination` off the main actor. `replacing` is the file the user
    /// agreed to replace, as it was then: it is replaced only if unchanged; a folder never is.
    func publishExport(_ plan: ExportPlan, to destination: URL, allowLossy: Bool, replacing: Fingerprint?) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try ExportPublisher.publish(plan, to: destination, allowLossy: allowLossy, replacing: replacing)
        }.value
    }
}
