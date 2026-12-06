import Foundation

/// HAR 1.2 (and 1.1) logs: each entry's request becomes a request, in log order. Recorded values are
/// literal, so `{{` is escaped; headers the HTTP stack computes itself (HTTP/2 pseudo-headers, Host,
/// Content-Length, Connection, Transfer-Encoding) are dropped. Responses and timings are not imported.
enum HARImport {
    private static let computedHeaders: Set<String> = ["host", "content-length", "connection", "transfer-encoding", "keep-alive", "upgrade"]

    static func log(_ log: ImportValue, name: String, report: inout ExportReport) throws(ImportError) -> ImportDraft {
        let version = log["version"]?.text ?? "1.2"
        guard version.hasPrefix("1.") else { throw .unsupported("HAR \(version) is not supported. Tavo imports HAR 1.2.") }
        var draft = ImportDraft(name: name, formatTitle: "HAR \(version)")
        let collection = ExportEntity(kind: .collection, id: UUID(), name: name)
        let entries = log["entries"]?.array ?? []
        guard !entries.isEmpty else { throw .unsupported("The HAR file has no requests.") }
        for entry in entries {
            guard let source = entry["request"], let rawURL = source["url"]?.text else { continue }
            let method = source["method"]?.text ?? "GET"
            let (base, query) = ImportText.splitQuery(rawURL)
            let path = URLComponents(string: base).map { ($0.host ?? "") + $0.path } ?? base
            var request = ImportRequest(name: "\(method) \(path)", http: HTTPRequest(method: method, url: Template.literal(base)))
            let entity = ExportEntity(kind: .request, id: request.id, name: request.name)
            request.auth = .none
            // The raw query keeps the recorded encoding and order; `queryString` is decoded.
            request.http.query = query.map { KeyValue(name: Template.literal($0.name), value: Template.literal($0.value)) }
            var dropped: [String] = []
            for header in source["headers"]?.array ?? [] {
                guard let headerName = header["name"]?.text else { continue }
                if headerName.hasPrefix(":") || computedHeaders.contains(headerName.lowercased()) {
                    if !dropped.contains(headerName) { dropped.append(headerName) }
                    continue
                }
                request.http.headers.append(KeyValue(name: headerName, value: Template.literal(header["value"]?.text ?? "")))
            }
            if !dropped.isEmpty {
                report.add("computed-headers", .info, entity, field: "headers",
                           "Headers that the HTTP stack sets itself were left out: \(dropped.joined(separator: ", ")).")
            }
            if let postData = source["postData"] {
                let mimeType = postData["mimeType"]?.text ?? ""
                if let text = postData["text"]?.text {
                    request.http.body = .text(Template.literal(text), contentType: mimeType)
                } else if let params = postData["params"]?.array, !params.isEmpty {
                    if params.contains(where: { $0["fileName"] != nil }) || mimeType.hasPrefix("multipart/") {
                        report.unsupportedBody("Multipart form", entity)
                    } else {
                        let fields = params.map { KeyValue(name: Template.literal($0["name"]?.text ?? ""), value: Template.literal($0["value"]?.text ?? "")) }
                        request.http.body = ImportText.formBody(fields, report: &report, entity: entity)
                    }
                }
            }
            draft.items.append(.request(request))
        }
        report.add("har-responses", .info, collection, "Only requests are imported; recorded responses, cookies and timings are not.")
        return draft
    }
}

/// Tavo's own collection folders and environment files. The collection is read with the same loader that
/// opens collections, so its validation (schema version, unknown content, links, duplicate ids) applies.
enum NativeImport {
    static func collection(_ root: URL, report: inout ExportReport) throws(ImportError) -> ImportDraft {
        let snapshot: CollectionSnapshot
        do {
            snapshot = try CollectionStore.readSnapshot(at: root).snapshot
        } catch {
            throw .unreadable(error.localizedDescription)
        }
        var draft = ImportDraft(name: snapshot.manifest.name, formatTitle: "Tavo collection (schema \(supportedSchemaVersion))")
        draft.keepsIDs = true
        draft.collectionID = snapshot.manifest.id
        draft.description = snapshot.manifest.description
        draft.variables = snapshot.manifest.variables
        draft.auth = snapshot.manifest.auth == .none ? .none : .inherit
        let collection = ExportEntity(kind: .collection, id: snapshot.manifest.id, name: snapshot.manifest.name)
        for issue in snapshot.issues {
            report.add("file-skipped", .lossy, collection, field: issue.path, "Not imported: \(issue.message)")
        }
        func restricted(_ restriction: Restriction?, entity: ExportEntity, path: String) -> Bool {
            switch restriction {
            case nil:
                return false
            case .unsupportedContent(let keys):
                report.add("unknown-content", .lossy, entity, field: path,
                           "The file has content this version of Tavo doesn't understand (\(keys.joined(separator: ", "))); that part is not imported.")
                return false
            case .symbolicLink:
                report.add("link-skipped", .lossy, entity, field: path, "This is a symbolic link; Tavo doesn't follow links during import, so it was skipped.")
                return true
            case .duplicateID:
                report.add("duplicate-id", .lossy, entity, field: path, "Another file has the same id, so this one was skipped.")
                return true
            }
        }
        _ = restricted(snapshot.manifestRestriction, entity: collection, path: CollectionStore.manifestName)
        func nodes(_ parent: UUID?) -> [ImportNode] {
            snapshot.children(of: parent).compactMap { node in
                switch node {
                case .folder(let entry):
                    let entity = ExportEntity(kind: .folder, id: entry.id, name: entry.manifest.name)
                    if restricted(entry.restriction, entity: entity, path: entry.relativePath) { return nil }
                    var folder = ImportFolder(id: entry.id, name: entry.manifest.name, description: entry.manifest.description)
                    folder.auth = entry.manifest.auth == .none ? .none : .inherit
                    folder.items = nodes(entry.id)
                    return .folder(folder)
                case .request(let entry):
                    let document = entry.document
                    if restricted(entry.restriction, entity: ExportEntity(kind: .request, id: entry.id, name: document.name), path: entry.relativePath) { return nil }
                    return .request(ImportRequest(id: document.id, name: document.name, description: document.description,
                                                  auth: document.auth == .none ? .none : .inherit, http: document.http))
                }
            }
        }
        draft.items = nodes(nil)
        draft.environments = snapshot.environments.compactMap { entry in
            restricted(entry.restriction, entity: ExportEntity(kind: .environment, id: entry.id, name: entry.document.name), path: entry.relativePath) ? nil : entry.document
        }
        return draft
    }

    static func environment(_ data: Data, report: inout ExportReport) throws(ImportError) -> ImportDraft {
        let decoded: (value: EnvironmentDocument, unknownKeys: [String])
        do {
            decoded = try CollectionFile.decode(EnvironmentDocument.self, from: data)
        } catch {
            switch error {
            case .newerSchema(let version): throw .unsupported("This environment uses schema \(version), which is newer than this version of Tavo supports.")
            case .invalid(let reason): throw .malformed(reason)
            }
        }
        var draft = ImportDraft(name: decoded.value.name, formatTitle: "Tavo environment (schema \(supportedSchemaVersion))")
        draft.environments = [decoded.value]
        if !decoded.unknownKeys.isEmpty {
            report.add("unknown-content", .lossy, ExportEntity(kind: .environment, id: decoded.value.id, name: decoded.value.name),
                       "The file has content this version of Tavo doesn't understand (\(decoded.unknownKeys.joined(separator: ", "))); that part is not imported.")
        }
        return draft
    }
}
