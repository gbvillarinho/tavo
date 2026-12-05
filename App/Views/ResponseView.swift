import SwiftUI
import TavoKit

struct ResponseView: View {
    let editor: RequestEditor

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if editor.isRunning {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Sending…")
                    Button("Cancel") { editor.cancel() }
                }
                .padding()
                Divider()
            }
            if let execution = editor.lastExecution {
                if let failure = execution.failure {
                    FailureBanner(failure: failure, execution: execution)
                    if let previous = editor.lastResponse {
                        ExecutionDetail(execution: previous, label: "Previous response, received \(previous.startedAt.formatted(date: .omitted, time: .standard)), not from the last send")
                    }
                } else {
                    ExecutionDetail(execution: execution, label: editor.resultIsStale ? "The request was edited after this response was received." : nil)
                }
            } else if !editor.isRunning {
                ContentUnavailableView("No Response", systemImage: "paperplane", description: Text("Send the request to see the response."))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: editor.lastExecution?.id) {
            guard let execution = editor.lastExecution else { return }
            AccessibilityNotification.Announcement(announcement(for: execution)).post()
        }
    }

    private func announcement(for execution: HTTPExecution) -> String {
        switch execution.outcome {
        case .response(let response): "Response \(response.statusCode) \(response.standardReason)".trimmingCharacters(in: .whitespaces)
        case .failure(let failure): "Request failed: \(failure.title)"
        }
    }
}

private struct FailureBanner: View {
    let failure: HTTPFailure
    let execution: HTTPExecution

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(failure.title, systemImage: failure.category == .canceled ? "xmark.circle" : "exclamationmark.octagon")
                .font(.headline)
                .foregroundStyle(failure.category == .canceled ? Color.secondary : Color.red)
            Text(failure.message).textSelection(.enabled)
            Text("\(execution.request.method) \(execution.url?.absoluteString ?? execution.request.url) · \(execution.duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        Divider()
    }
}

private struct ExecutionDetail: View {
    let execution: HTTPExecution
    let label: String?
    @State private var tab = Tab.body

    enum Tab: String, CaseIterable {
        case body = "Body", headers = "Headers", timeline = "Timeline"
    }

    var body: some View {
        if let response = execution.response {
            VStack(alignment: .leading, spacing: 8) {
                StatusLine(execution: execution, response: response)
                if let label {
                    Label(label, systemImage: "clock.arrow.circlepath").font(.callout).foregroundStyle(.orange)
                }
                ForEach(execution.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                }
                Picker("Response section", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                switch tab {
                case .body: BodyView(response: response, executionID: execution.id)
                case .headers: HeadersView(execution: execution, response: response).id(execution.id)
                case .timeline: TimelineView(execution: execution)
                }
            }
            .padding()
        }
    }
}

private struct StatusLine: View {
    let execution: HTTPExecution
    let response: HTTPResponse

    var body: some View {
        HStack(spacing: 12) {
            Text("\(response.statusCode) \(response.standardReason)".trimmingCharacters(in: .whitespaces))
                .font(.headline.monospaced())
                .foregroundStyle(color)
            Text(execution.duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))
            Text(ByteCountFormatter.string(fromByteCount: Int64(response.body.count), countStyle: .file))
                .help("Decoded body size")
            if let protocolName = execution.metrics?.protocolName {
                Text(protocolName).foregroundStyle(.secondary)
            }
        }
        .font(.callout.monospacedDigit())
        .accessibilityElement(children: .combine)
    }

    // Supplements the status text; never the only cue.
    private var color: Color {
        switch response.statusCode {
        case 200..<300: .green
        case 300..<400: .blue
        case 400..<500: .orange
        default: .red
        }
    }
}

private struct BodyView: View {
    let response: HTTPResponse
    let executionID: UUID
    @State private var pretty = true
    @State private var preview: BodyPreview?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !response.bodyAvailable {
                Text("URLSession did not provide the body of this response.").foregroundStyle(.secondary)
            } else {
                HStack {
                    Picker("Format", selection: $pretty) {
                        Text("Pretty").tag(true)
                        Text("Raw").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    if let truncation = response.truncation {
                        Label("Only the first \(ByteCountFormatter.string(fromByteCount: Int64(truncation.limit), countStyle: .file)) were received; reading stopped at the size limit.", systemImage: "scissors")
                            .foregroundStyle(.orange)
                    }
                    if let note = preview?.note {
                        Text(note).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                TextViewer(text: preview?.text ?? "")
            }
        }
        .task(id: "\(executionID)-\(pretty)") {
            preview = await BodyPreview.make(body: response.body, pretty: pretty)
        }
    }
}

/// Built off the main actor: decoding and pretty-printing a multi-megabyte body would stall the UI.
nonisolated struct BodyPreview {
    static let limit = 2 << 20

    let text: String
    let note: String?

    @concurrent
    static func make(body: Data, pretty: Bool) async -> BodyPreview {
        if body.isEmpty { return BodyPreview(text: "", note: "Empty body.") }
        if body.count > limit {
            let text = String(decoding: body.prefix(limit), as: UTF8.self)
            return BodyPreview(text: text, note: "Showing the first 2 MB of \(ByteCountFormatter.string(fromByteCount: Int64(body.count), countStyle: .file)), unformatted.")
        }
        guard let text = String(data: body, encoding: .utf8) else {
            return BodyPreview(text: "", note: "The body is not UTF-8 text (\(body.count) bytes); it can't be shown here yet.")
        }
        if pretty, let formatted = JSONFormatter.prettyPrinted(body) {
            return BodyPreview(text: formatted, note: nil)
        }
        return BodyPreview(text: text, note: pretty ? "Not JSON; shown as received." : nil)
    }
}

private struct HeadersView: View {
    let execution: HTTPExecution
    let response: HTTPResponse

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HeaderTable(title: "Response headers", fields: response.headers)
                Text("URLSession combines repeated header fields into one and does not preserve their order.")
                    .font(.caption).foregroundStyle(.secondary)
                HeaderTable(
                    title: "Request headers sent",
                    fields: execution.metrics?.sentHeaders ?? execution.configuredHeaders
                )
                Text(execution.metrics == nil
                     ? "As configured; URLSession did not report what it sent."
                     : "As reported by URLSession, including fields it adds (Host, Accept, Accept-Language, Accept-Encoding, Connection).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Header values that usually carry credentials (Authorization, Cookie, Set-Cookie, …) are hidden until
/// the user reveals that row, so they are not exposed to anyone who can see the screen.
private struct HeaderTable: View {
    let title: String
    let fields: [HeaderField]
    @State private var revealed: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                ForEach(Array(fields.enumerated()), id: \.offset) { index, field in
                    let isShown = revealed.contains(index)
                    GridRow {
                        Text(field.name).foregroundStyle(.secondary)
                        if field.isSensitive && !isShown {
                            Text(field.displayValue(revealed: false)).accessibilityLabel("Hidden value")
                        } else {
                            // Selectable only once visible, so the masked text can't be copied by accident.
                            Text(field.displayValue(revealed: true)).textSelection(.enabled)
                        }
                        if field.isSensitive {
                            Button(isShown ? "Hide" : "Show", systemImage: isShown ? "eye.slash" : "eye") {
                                if isShown { revealed.remove(index) } else { revealed.insert(index) }
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help(isShown ? "Hide \(field.name) value" : "Show \(field.name) value")
                            .accessibilityLabel(isShown ? "Hide \(field.name) value" : "Show \(field.name) value")
                        }
                    }
                    .font(.callout.monospaced())
                }
            }
        }
    }
}

extension HeaderField {
    /// Name-based, like the save check: it cannot recognize credentials under arbitrary names.
    var isSensitive: Bool { HTTPRequest.isSensitiveName(name) && !value.isEmpty }

    /// The value as the headers table shows it: credentials are masked unless revealed.
    func displayValue(revealed: Bool) -> String {
        isSensitive && !revealed ? "••••••••" : value
    }
}

private struct TimelineView: View {
    let execution: HTTPExecution

    var body: some View {
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                row("Started", execution.startedAt.formatted(date: .abbreviated, time: .standard))
                row("URL", execution.url?.absoluteString)
                ForEach(Array(execution.redirects.enumerated()), id: \.offset) { index, redirect in
                    row("Redirect \(index + 1)", "\(redirect.statusCode) → \(redirect.method ?? "") \(redirect.to?.absoluteString ?? "")"
                        + (redirect.removedHeaders.isEmpty ? "" : " (removed \(redirect.removedHeaders.joined(separator: ", ")))"))
                }
                row("Remote address", execution.metrics?.remoteAddress)
                row("Protocol", execution.metrics?.protocolName)
                row("TLS", execution.metrics?.tlsVersion)
                row("Reused connection", execution.metrics.map { $0.reusedConnection ? "Yes" : "No" })
                row("DNS lookup", execution.metrics?.dnsLookup)
                row("Connect", execution.metrics?.connect)
                row("TLS handshake", execution.metrics?.tlsHandshake)
                row("Waiting (first byte)", execution.metrics?.timeToFirstByte)
                row("Download", execution.metrics?.download)
                row("Total", execution.duration)
                row("Received body", execution.metrics.map { "\($0.responseBodyBytes) bytes transferred, \($0.responseBodyBytesDecoded) decoded" })
            }
            .font(.callout.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("“—” means URLSession did not report the value.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ title: String, _ value: String?) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value ?? "—").textSelection(.enabled)
        }
    }

    private func row(_ title: String, _ value: Duration?) -> some View {
        row(title, value.map { $0.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow, fractionalPart: .show(length: 1))) })
    }
}
