import Foundation

/// Turns a reader's draft into Tavo documents, shared by every format so behavior that Tavo's model
/// can't hold is converted or reported the same way:
/// - authentication with a fixed wire form (bearer, basic with literal values, API key) becomes a header
///   or query row on each request that uses it, inherited or not; other kinds are reported;
/// - collection and folder headers are copied into the requests below them (a request's own header wins);
/// - recognized credentials become secret variables, or are kept as written when the user chooses so;
/// - siblings get Tavo's `order` steps in the source order.
enum ImportBuilder {
    static func finish(_ draft: ImportDraft, format: ImportFormat, options: ImportOptions, report: inout ExportReport) -> ImportPlan {
        var state = State(options: options, report: report, draft: draft)
        let manifestID = draft.keepsIDs ? (draft.collectionID ?? UUID()) : UUID()
        state.collection = ExportEntity(kind: .collection, id: manifestID, name: draft.name)

        let collectionAuth: (ImportedAuth, String) = (draft.auth == .inherit ? .none : draft.auth, "the collection")
        let collectionHeaders = draft.headers.map { ($0, "the collection") }
        if !draft.headers.isEmpty {
            state.report.add("inherited-headers", .lossy, state.collection, field: "headers",
                             "Tavo has no collection headers, so they were added to every request (a request's own header with the same name wins).")
        }
        let nodes = state.nodes(draft.items, auth: collectionAuth, headers: collectionHeaders)

        var manifest = CollectionManifest(id: manifestID, name: draft.name.isEmpty ? "Imported Collection" : draft.name,
                                          variables: draft.variables, description: draft.description)
        manifest.variables = state.reviewBindings(manifest.variables, entity: state.collection, scope: "collection")
        var environments = draft.environments
        for index in environments.indices {
            environments[index].order = (index + 1) * CollectionStore.orderStep
            if environments[index].name.isEmpty { environments[index].name = "Environment \(index + 1)" }
            let environment = environments[index]
            environments[index].variables = state.reviewBindings(environment.variables,
                                                                 entity: ExportEntity(kind: .environment, id: environment.id, name: environment.name),
                                                                 scope: "environment")
        }
        manifest.variables += state.createdSecrets
        if state.reviewDescription(manifest.description, entity: state.collection) { manifest.description = "" }

        report = state.report
        return ImportPlan(
            format: format, formatTitle: draft.formatTitle, options: options,
            content: ImportedCollection(manifest: manifest, nodes: nodes, environments: environments),
            findings: ExportFinding.ordered(report.findings), hasCredentials: state.hasCredentials,
            secretValues: state.secretValues, keepsIDs: draft.keepsIDs
        )
    }

    private struct State {
        let options: ImportOptions
        var report: ExportReport
        var collection = ExportEntity(kind: .collection, id: UUID(), name: "")
        var taken: Set<String>
        var createdSecrets: [VariableBinding] = []
        /// One secret per distinct field name and value, so a token copied into many requests is one variable.
        var secretsByValue: [String: String] = [:]
        var secretValues: [UUID: String] = [:]
        var hasCredentials = false
        let declaredSecrets: Set<UUID>

        init(options: ImportOptions, report: ExportReport, draft: ImportDraft) {
            self.options = options
            self.report = report
            declaredSecrets = draft.declaredSecrets
            taken = options.takenVariableNames.union(draft.variables.map(\.name)).union(draft.environments.flatMap { $0.variables.map(\.name) })
        }

        // MARK: Tree

        mutating func nodes(_ items: [ImportNode], auth: (ImportedAuth, String), headers: [(KeyValue, String)]) -> [ImportedNode] {
            items.enumerated().map { index, item in
                let order = (index + 1) * CollectionStore.orderStep
                switch item {
                case .folder(let folder):
                    let entity = ExportEntity(kind: .folder, id: folder.id, name: folder.name)
                    if !folder.headers.isEmpty {
                        report.add("inherited-headers", .lossy, entity, field: "headers",
                                   "Tavo has no folder headers, so they were added to each request in the folder (a request's own header with the same name wins).")
                    }
                    let label = "folder “\(folder.name)”"
                    let effective = folder.auth == .inherit ? auth : (folder.auth, label)
                    let children = nodes(folder.items, auth: effective, headers: headers + folder.headers.map { ($0, label) })
                    var manifest = FolderManifest(id: folder.id, name: folder.name.isEmpty ? "Untitled Folder" : folder.name, order: order,
                                                  auth: folder.auth == .none ? .none : .inherit, description: folder.description)
                    if reviewDescription(manifest.description, entity: entity) { manifest.description = "" }
                    return .folder(manifest, children)
                case .request(let request):
                    return .request(document(request, order: order, auth: auth, headers: headers))
                }
            }
        }

        mutating func document(_ request: ImportRequest, order: Int, auth: (ImportedAuth, String), headers: [(KeyValue, String)]) -> RequestDocument {
            let name = request.name.isEmpty ? "Untitled Request" : request.name
            let entity = ExportEntity(kind: .request, id: request.id, name: name)
            var http = request.http
            // Inherited headers come first, as collection and folder headers do in Bruno and Insomnia.
            let own = Set(http.headers.filter(\.enabled).map { $0.name.lowercased() })
            let inherited = headers.map(\.0).filter { !own.contains($0.name.lowercased()) }
            http.headers = inherited + http.headers

            let (effective, origin) = request.auth == .inherit ? auth : (request.auth, "the request")
            apply(effective, origin: origin, to: &http, entity: entity)
            var document = RequestDocument(id: request.id, name: name, order: order, auth: request.auth == .none ? .none : .inherit,
                                           http: http, description: request.description)
            document.http = reviewRequest(document.http, entity: entity)
            if reviewDescription(document.description, entity: entity) { document.description = "" }
            return document
        }

        mutating func apply(_ auth: ImportedAuth, origin: String, to http: inout HTTPRequest, entity: ExportEntity) {
            let inherited = origin != "the request"
            let severity: ExportFinding.Severity = inherited ? .lossy : .info
            let source = inherited ? " It is inherited from \(origin); Tavo has no inherited authentication yet, so a later change there won't reach this request." : ""
            func add(_ row: KeyValue, inQuery: Bool, kind: String) {
                let rows = inQuery ? http.query : http.headers
                if rows.contains(where: { $0.enabled && $0.name.caseInsensitiveCompare(row.name) == .orderedSame }) {
                    report.add("auth-shadowed", .info, entity, field: "authentication",
                               "\(kind) authentication was not added because the request already sets “\(row.name)”.")
                    return
                }
                if inQuery { http.query.append(row) } else { http.headers.append(row) }
                report.add("auth-converted", severity, entity, field: "authentication",
                           "\(kind) authentication became the \(inQuery ? "query parameter" : "header") “\(row.name)”.\(source)")
            }
            switch auth {
            case .inherit, .none:
                break
            case .bearer(let token, let prefix):
                add(KeyValue(name: "Authorization", value: prefix.isEmpty ? token : "\(prefix) \(token)"), inQuery: false, kind: "Bearer")
            case .basic(let username, let password):
                guard !Template.containsSyntax(username + password) else {
                    report.add("auth-unsupported", .lossy, entity, field: "authentication",
                               "Basic authentication built from variables can't be converted: Tavo has no Basic authentication yet. The request is imported without it.",
                               remedy: "Add an Authorization header with the encoded credentials.")
                    return
                }
                add(KeyValue(name: "Authorization", value: "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()), inQuery: false, kind: "Basic")
            case .apiKey(let name, let value, let inQuery):
                guard !name.isEmpty else { return }
                add(KeyValue(name: name, value: value), inQuery: inQuery, kind: "API key")
            case .unsupported(let kind):
                report.add("auth-unsupported", .lossy, entity, field: "authentication",
                           "\(kind) authentication is not supported yet; the request is imported without it.\(inherited ? " It is inherited from \(origin)." : "")",
                           remedy: "Add the credentials as headers or wait for Tavo's authentication support.")
            }
        }

        // MARK: Credentials

        static func isCredential(name: String, value: String) -> Bool {
            guard !value.isEmpty, !ExportPrivacy.isReferenceOnly(value) else { return false }
            return (HTTPRequest.isSensitiveName(name) && HTTPRequest.holdsLiteralCredential(value)) || CredentialPatterns.matches(value)
        }

        /// The reference for a credential, creating its secret variable the first time.
        mutating func secretReference(field: String, value: String) -> String {
            let key = field.lowercased() + "\u{0}" + value
            if let name = secretsByValue[key] { return name }
            let name = Template.variableName(for: field, avoiding: taken)
            taken.insert(name)
            let binding = VariableBinding(name: name, value: .secret, description: "Imported credential")
            createdSecrets.append(binding)
            secretValues[binding.id] = value
            secretsByValue[key] = name
            return name
        }

        mutating func reviewRequest(_ http: HTTPRequest, entity: ExportEntity) -> HTTPRequest {
            var http = http
            let secrets = options.credentials == .secrets
            func rows(_ rows: inout [KeyValue], kind: String) {
                for index in rows.indices where Self.isCredential(name: rows[index].name, value: rows[index].value) {
                    hasCredentials = true
                    let field = "\(kind) “\(rows[index].name)”"
                    guard secrets else {
                        report.add("credential-plain-text", .security, entity, field: field, "A value that looks like a credential is kept in the collection files.")
                        continue
                    }
                    let value = rows[index].value
                    // Keep an authorization scheme: "Bearer abc" → "Bearer {{authorization}}".
                    let parts = value.split(separator: " ", maxSplits: 1)
                    let scheme = parts.count == 2 && parts[0].count <= 12 && parts[0].allSatisfy(\.isLetter) ? String(parts[0]) : nil
                    let name = secretReference(field: rows[index].name, value: scheme.map { _ in String(parts[1]) } ?? value)
                    rows[index].value = (scheme.map { "\($0) " } ?? "") + "{{\(name)}}"
                    report.add("credential-secret", .security, entity, field: field,
                               "A value that looks like a credential is now the secret variable “\(name)”, stored in the Keychain.")
                }
            }
            rows(&http.headers, kind: "header")
            rows(&http.query, kind: "query parameter")

            if let schemeEnd = http.url.range(of: "://") {
                let authorityEnd = http.url[schemeEnd.upperBound...].firstIndex { "/?#".contains($0) } ?? http.url.endIndex
                if let at = http.url[schemeEnd.upperBound..<authorityEnd].lastIndex(of: "@"), !ExportPrivacy.isReferenceOnly(String(http.url[schemeEnd.upperBound..<at])) {
                    hasCredentials = true
                    if secrets {
                        http.url.removeSubrange(schemeEnd.upperBound...at)
                        report.add("credential-removed", .security, entity, field: "URL user information",
                                   "The URL contained a user name or password, which was removed.", remedy: "Add the credentials as a secret variable in an Authorization header.")
                    } else {
                        report.add("credential-plain-text", .security, entity, field: "URL user information", "The URL keeps a user name or password in the collection files.")
                    }
                }
            }
            if CredentialPatterns.matches(http.url) {
                hasCredentials = true
                if secrets {
                    http.url = ""
                    report.add("credential-removed", .security, entity, field: "URL",
                               "The URL contains text that looks like a credential and Tavo can't remove just that part, so the URL was left empty.",
                               remedy: "Enter the URL again with a secret variable in place of the credential.")
                } else {
                    report.add("credential-plain-text", .security, entity, field: "URL", "The URL keeps text that looks like a credential in the collection files.")
                }
            }
            if case .text(let text, let contentType) = http.body, !text.isEmpty {
                let fields = ExportPrivacy.bodyCredentialFields(text, contentType: contentType)
                if !fields.isEmpty {
                    hasCredentials = true
                    if secrets { http.body = .text("", contentType: contentType) }
                    for field in fields {
                        if secrets {
                            report.add("credential-removed", .security, entity, field: field.label,
                                       "\(field.reason) Tavo can't move part of a body into a secret, so the body was left empty.",
                                       remedy: "Import with credentials kept in plain text and replace them with secret variables, or enter the body again.")
                        } else {
                            report.add("credential-plain-text", .security, entity, field: field.label, "\(field.reason) It is kept in the collection files.")
                        }
                    }
                }
            }
            return http
        }

        mutating func reviewBindings(_ bindings: [VariableBinding], entity: ExportEntity, scope: String) -> [VariableBinding] {
            bindings.map { binding in
                var binding = binding
                guard let value = binding.literal else { return binding }
                let declared = declaredSecrets.contains(binding.id)
                guard declared || Self.isCredential(name: binding.name, value: value) else { return binding }
                if value.isEmpty {
                    binding.value = .secret
                    return binding
                }
                hasCredentials = true
                let field = "\(scope) variable “\(binding.name)”"
                if options.credentials == .secrets {
                    binding.value = .secret
                    secretValues[binding.id] = value
                    report.add("credential-secret", .security, entity, field: field,
                               "\(declared ? "The source marks it secret" : "Its value looks like a credential"); it is now a secret, stored in the Keychain.")
                } else {
                    report.add("credential-plain-text", .security, entity, field: field,
                               "\(declared ? "The source marks it secret, but" : "Its value looks like a credential and") it is kept in the collection files.")
                }
                return binding
            }
        }

        /// Whether a description must be emptied (it holds something that looks like a credential).
        mutating func reviewDescription(_ text: String, entity: ExportEntity) -> Bool {
            guard CredentialPatterns.matches(text) else { return false }
            hasCredentials = true
            if options.credentials == .secrets {
                report.add("credential-removed", .security, entity, field: "description",
                           "The description contains text that looks like a credential, so it was left out.")
                return true
            }
            report.add("credential-plain-text", .security, entity, field: "description", "The description keeps text that looks like a credential.")
            return false
        }
    }
}

extension ExportFinding {
    /// Most severe first, then grouped by entity (collection, environments, folders, requests), stable within.
    static func ordered(_ findings: [ExportFinding]) -> [ExportFinding] {
        let kindRank: [ExportEntity.Kind: Int] = [.collection: 0, .environment: 1, .folder: 2, .request: 3]
        return findings.enumerated().sorted { a, b in
            let x = a.element, y = b.element
            if x.severity != y.severity { return x.severity < y.severity }
            if x.entity.kind != y.entity.kind { return kindRank[x.entity.kind]! < kindRank[y.entity.kind]! }
            if x.entity.id != y.entity.id { return x.entity.name.localizedStandardCompare(y.entity.name) == .orderedAscending }
            return a.offset < b.offset
        }.map(\.element)
    }
}
