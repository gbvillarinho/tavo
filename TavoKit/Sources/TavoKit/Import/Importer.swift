import Foundation

/// Reads, detects and previews an import (IO-01). One implementation for the app and the CLI. It never
/// runs scripts or shell code, never follows links inside a chosen folder, never fetches anything, and
/// never writes to the source.
public enum Importer {
    public static func plan(_ source: ImportSource, options: ImportOptions = ImportOptions()) throws(ImportError) -> ImportPlan {
        do {
            try Task.checkCancellation()
        } catch {
            throw .cancelled
        }
        let (draft, format, report) = try read(source)
        var findings = report
        let plan = ImportBuilder.finish(draft, format: format, options: options, report: &findings)
        if Task.isCancelled { throw .cancelled }
        return plan
    }

    private static func read(_ source: ImportSource) throws(ImportError) -> (ImportDraft, ImportFormat, ExportReport) {
        switch source {
        case .text(let text, let name):
            guard text.utf8.count <= ImportInput.maximumFileSize else { throw ImportInput.tooLarge(name) }
            return try detect(text, name: name)
        case .url(let url):
            // The item the user chose is resolved once; nothing inside a chosen folder is followed.
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            var info = stat()
            guard lstat(resolved.path, &info) == 0 else { throw .unreadable("“\(url.lastPathComponent)” can't be read: \(String(cString: strerror(errno))).") }
            if info.st_mode & S_IFMT == S_IFDIR { return try readDirectory(resolved) }
            let text = try ImportInput.readFile(resolved)
            return try detect(text, name: resolved.deletingPathExtension().lastPathComponent)
        }
    }

    private static func readDirectory(_ root: URL) throws(ImportError) -> (ImportDraft, ImportFormat, ExportReport) {
        let has = { (name: String) in FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }
        if has(CollectionStore.manifestName) {
            var report = ExportReport(formatName: "Tavo")
            return (try NativeImport.collection(root, report: &report), .tavo, report)
        }
        if has("opencollection.yml") || has("opencollection.yaml") || has("bruno.json") {
            var report = ExportReport(formatName: "Bruno")
            return (try BrunoImport.collection(root, report: &report), .bruno, report)
        }
        // A Postman export folder: one collection file and its environment files side by side.
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted()
        let collections = names.filter { $0.hasSuffix(".postman_collection.json") }
        if collections.count == 1 {
            let (draft, format, report) = try detect(try ImportInput.readFile(root.appendingPathComponent(collections[0])), name: String(collections[0].dropLast(24)))
            guard format == .postman else { throw .unsupported("“\(collections[0])” is not a Postman collection.") }
            var merged = draft, mergedReport = report
            for name in names where name.hasSuffix(".postman_environment.json") {
                let url = root.appendingPathComponent(name)
                guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else {
                    mergedReport.add("link-skipped", .lossy, ExportEntity(kind: .collection, id: UUID(), name: draft.name), field: name,
                                     "This is a symbolic link; Tavo doesn't follow links during import, so it was skipped.")
                    continue
                }
                let (environment, environmentFormat, environmentReport) = try detect(try ImportInput.readFile(url), name: String(name.dropLast(25)))
                guard environmentFormat == .postmanEnvironment else { throw .unsupported("“\(name)” is not a Postman environment.") }
                merged.environments += environment.environments
                merged.declaredSecrets.formUnion(environment.declaredSecrets)
                for finding in environmentReport.findings {
                    mergedReport.add(finding.code, finding.severity, finding.entity, field: finding.field, finding.message, remedy: finding.remedy)
                }
            }
            return (merged, .postman, mergedReport)
        }
        throw .unsupported("“\(root.lastPathComponent)” is not a collection folder Tavo can import. Choose the folder that contains collection.json, bruno.json, opencollection.yml or one Postman collection file, or choose an exported file.")
    }

    /// Recognizes `text` by its content.
    static func detect(_ text: String, name: String) throws(ImportError) -> (ImportDraft, ImportFormat, ExportReport) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if CurlImport.looksLikeCommand(trimmed) {
            var report = ExportReport(formatName: "cURL")
            let request = try CurlImport.parse(trimmed, report: &report)
            var draft = ImportDraft(name: name, formatTitle: "cURL command")
            draft.items = [.request(request)]
            return (draft, .curl, report)
        }
        let value: ImportValue
        do {
            value = try ImportValue.parse(text)
        } catch {
            // `.env` text is not YAML-shaped (NAME=value); try it before reporting the parse error.
            if let variables = try? VariableImport.parse(text), !variables.isEmpty, !trimmed.hasPrefix("{") {
                return (variablesDraft(variables, name: name), .variables, ExportReport(formatName: "Variables"))
            }
            throw error
        }
        if case .string = value, let variables = try? VariableImport.parse(text), !variables.isEmpty {
            return (variablesDraft(variables, name: name), .variables, ExportReport(formatName: "Variables"))
        }
        guard value.isObject else { throw .unsupported("Tavo couldn't recognize this content. Supported: Tavo, Postman, Bruno, Insomnia, OpenAPI, Swagger, HAR, cURL, and variables as JSON or .env.") }

        if let schema = value["info"]?["schema"]?.string, schema.contains("/json/collection/v") {
            var report = ExportReport(formatName: "Postman")
            return (try PostmanImport.collection(value, schema: schema, report: &report), .postman, report)
        }
        if value["requests"]?.array != nil, value["order"] != nil, value["info"] == nil {
            throw .unsupported("Postman Collection v1 is not supported. In Postman, export the collection as v2.1.")
        }
        if let scope = value["_postman_variable_scope"]?.string, scope == "environment" || scope == "globals" {
            var report = ExportReport(formatName: "Postman")
            return (PostmanImport.environment(value, name: name, report: &report), .postmanEnvironment, report)
        }
        if value["__export_format"] != nil {
            var report = ExportReport(formatName: "Insomnia")
            return (try InsomniaImport.v4(value, name: name, report: &report), .insomnia, report)
        }
        if let type = value["type"]?.string, type.hasSuffix(".insomnia.rest/5.0") || type.hasPrefix("collection.insomnia.rest/") {
            var report = ExportReport(formatName: "Insomnia")
            return (try InsomniaImport.v5(value, name: name, report: &report), .insomnia, report)
        }
        if value["openapi"] != nil || value["swagger"] != nil {
            var report = ExportReport(formatName: "OpenAPI")
            return (try OpenAPIImport.document(value, name: name, report: &report), .openAPI, report)
        }
        if let log = value["log"], log["entries"]?.array != nil {
            var report = ExportReport(formatName: "HAR")
            return (try HARImport.log(log, name: name, report: &report), .har, report)
        }
        if value["schemaVersion"] != nil, value["variables"] != nil, value["id"] != nil {
            var report = ExportReport(formatName: "Tavo")
            return (try NativeImport.environment(Data(text.utf8), report: &report), .tavoEnvironment, report)
        }
        if value["opencollection"] != nil {
            throw .unsupported("Single-file OpenCollection documents are not supported yet. Import the Bruno collection folder instead.")
        }
        if let members = value.members, members.allSatisfy({ $0.1.text != nil || $0.1 == .null }) {
            do {
                return (variablesDraft(try VariableImport.parse(text), name: name), .variables, ExportReport(formatName: "Variables"))
            } catch {
                throw .malformed(error.message)
            }
        }
        throw .unsupported("Tavo couldn't recognize this content. Supported: Tavo, Postman, Bruno, Insomnia, OpenAPI, Swagger, HAR, cURL, and variables as JSON or .env.")
    }

    /// Name/value pairs become one environment named after the source.
    private static func variablesDraft(_ variables: [ImportedVariable], name: String) -> ImportDraft {
        var draft = ImportDraft(name: name, formatTitle: "Variables")
        let label = name.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).isEmpty ? "Imported" : name.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        draft.environments = [EnvironmentDocument(name: label, variables: variables.map { VariableBinding(name: $0.name, value: .literal($0.value)) })]
        return draft
    }
}

/// Bounded, link-refusing reads of imported files and folders.
enum ImportInput {
    static let maximumFileSize = 64 << 20
    static let maximumEntries = 20_000
    static let maximumDepth = 32

    static func tooLarge(_ name: String) -> ImportError {
        .tooLarge("“\(name)” is larger than \(maximumFileSize >> 20) MB, the most Tavo imports from one file.")
    }

    /// The UTF-8 text of a regular file, read without following a link.
    static func readFile(_ url: URL) throws(ImportError) -> String {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw .unreadable(errno == ELOOP ? "“\(url.lastPathComponent)” is a symbolic link, which Tavo doesn't follow during import."
                              : "“\(url.lastPathComponent)” can't be read: \(String(cString: strerror(errno))).")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw .unreadable("“\(url.lastPathComponent)” is not a regular file.") }
        guard info.st_size <= maximumFileSize else { throw tooLarge(url.lastPathComponent) }
        let data: Data
        do {
            data = try handle.read(upToCount: maximumFileSize + 1) ?? Data()
        } catch {
            throw .unreadable("“\(url.lastPathComponent)” can't be read: \(error.localizedDescription)")
        }
        guard data.count <= maximumFileSize else { throw tooLarge(url.lastPathComponent) }
        guard var text = String(data: data, encoding: .utf8) else { throw .malformed("“\(url.lastPathComponent)” is not UTF-8 text.") }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    /// Regular files and folders inside `root`, as relative paths, sorted. Hidden entries are skipped;
    /// links and other special files are reported and skipped.
    static func listDirectory(_ root: URL, report: inout ExportReport, entity: ExportEntity) throws(ImportError) -> (files: [String], folders: [String]) {
        var files: [String] = [], folders: [String] = []
        func walk(_ relative: String, depth: Int) throws(ImportError) {
            guard depth <= maximumDepth else { throw .unsupported("The folder is nested more than \(maximumDepth) levels deep.") }
            let directory = relative.isEmpty ? root : root.appendingPathComponent(relative)
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            } catch {
                throw .unreadable("“\(relative.isEmpty ? root.lastPathComponent : relative)” can't be read: \(error.localizedDescription)")
            }
            for name in names where !name.hasPrefix(".") && name != "node_modules" {
                let path = relative.isEmpty ? name : "\(relative)/\(name)"
                guard files.count + folders.count < maximumEntries else { throw .tooLarge("The folder has more than \(maximumEntries) items.") }
                var info = stat()
                guard lstat(root.appendingPathComponent(path).path, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    folders.append(path)
                    try walk(path, depth: depth + 1)
                case S_IFREG:
                    files.append(path)
                case S_IFLNK:
                    report.add("link-skipped", .lossy, entity, field: path, "This is a symbolic link; Tavo doesn't follow links during import, so it was skipped.")
                default:
                    report.add("file-skipped", .lossy, entity, field: path, "This is not a regular file, so it was skipped.")
                }
            }
        }
        try walk("", depth: 0)
        return (files, folders)
    }
}
