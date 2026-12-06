import AppKit
import SwiftUI
import TavoKit

struct ResponseView: View {
    let editor: RequestEditor

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Response").font(.callout.weight(.semibold))
                Spacer()
                if editor.lastResult == nil && !editor.isRunning {
                    Text("⌘ Return to send").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, RequestBar.margin)
            .frame(height: RequestBar.barHeight)
            Hairline()
            if editor.isRunning {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Sending…")
                    Button("Cancel") { editor.cancel() }
                }
                .padding(.horizontal, RequestBar.margin)
                .padding(.vertical, 10)
                Hairline()
            }
            if let result = editor.lastResult {
                if let failure = result.execution.failure {
                    FailureBanner(failure: failure, result: result)
                    if let previous = editor.lastResponseResult {
                        ExecutionDetail(result: previous, label: "Previous response, received \(previous.execution.startedAt.formatted(date: .omitted, time: .standard)), not from the last send")
                    }
                } else {
                    ExecutionDetail(result: result, label: editor.resultIsStale ? "The request was edited after this response was received." : nil)
                }
            } else if !editor.isRunning {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.down.doc")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("No response yet")
                        .font(.callout.weight(.medium))
                    Text("Send a request to see its response here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .accessibilityElement(children: .combine)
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
    let result: RequestEditor.Result

    var body: some View {
        let execution = result.execution
        let redact = result.resolution.redact
        VStack(alignment: .leading, spacing: 4) {
            Label(failure.title, systemImage: failure.category == .canceled ? "xmark.circle" : "exclamationmark.octagon")
                .font(.headline)
                .foregroundStyle(failure.category == .canceled ? Color.secondary : Color.red)
            Text(redact(failure.message)).textSelection(.enabled)
            Text("\(execution.request.method) \(redact(execution.url?.absoluteString ?? execution.request.url)) · \(environmentLabel(result.environment)) · \(execution.duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(RequestBar.margin)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        Hairline()
    }
}

/// "Environment: Staging" or "No Environment" (as the toolbar's environment menu says), for what a send used.
func environmentLabel(_ name: String?) -> String {
    name.map { "Environment: \($0)" } ?? "No Environment"
}

private struct ExecutionDetail: View {
    let result: RequestEditor.Result
    let label: String?
    @State private var tab = Tab.body
    @State private var copied = false
    @State private var copyError = false
    @State private var wrap = false
    @State private var pretty = true

    private var execution: HTTPExecution { result.execution }

    enum Tab: String, CaseIterable {
        case body = "Body", headers = "Headers", timeline = "Timeline"
    }

    var body: some View {
        if let response = execution.response {
            VStack(alignment: .leading, spacing: 10) {
                StatusLine(execution: execution, response: response, environment: result.environment)
                if copyError {
                    Text("The response could not be copied as UTF-8 text.").font(RequestBar.secondaryFont).foregroundStyle(.secondary)
                }
                if let label {
                    Label(label, systemImage: "clock.arrow.circlepath").font(RequestBar.secondaryFont).foregroundStyle(.orange)
                }
                ForEach((result.resolution.warnings + execution.warnings).map(result.resolution.redact), id: \.self) { warning in
                    Label(warning, systemImage: "info.circle").font(RequestBar.secondaryFont).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    SectionTabBar(label: "Response section", items: Tab.allCases.map { SectionTabItem(tab: $0, title: $0.rawValue) }, selection: $tab) {
                        if tab == .body && response.bodyAvailable {
                            QuietPicker(label: "Format", options: [(true, "Pretty"), (false, "Raw")], selection: $pretty)
                            Button("Wrap") { wrap.toggle() }
                                .buttonStyle(QuietButtonStyle(isOn: wrap))
                                .help("Wrap response body lines")
                                .accessibilityLabel("Wrap Lines")
                                .accessibilityValue(wrap ? "On" : "Off")
                            Button { Task { await copyResponse(response.body) } } label: {
                                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(QuietButtonStyle())
                            .disabled(response.body.isEmpty)
                            .help("Copy the received response body as UTF-8 text")
                            .accessibilityLabel(copied ? "Copied" : "Copy Response")
                        }
                    }

                    switch tab {
                    case .body: BodyView(response: response, executionID: execution.id, pretty: pretty, wrap: wrap)
                    case .headers: HeadersView(result: result, response: response).id(execution.id)
                    case .timeline: TimelineView(result: result)
                    }
                }
            }
            .padding(.horizontal, RequestBar.margin)
            .padding(.top, 12)
            .padding(.bottom, RequestBar.margin)
            .onChange(of: execution.id) { copied = false; copyError = false }
        }
    }

    private func copyResponse(_ body: Data) async {
        let text = await Self.decode(body)
        guard let text else { copyError = true; copied = false; return }
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(text, forType: .string)
        copyError = !copied
    }

    @concurrent private static func decode(_ body: Data) async -> String? {
        String(data: body, encoding: .utf8)
    }
}

private struct StatusLine: View {
    let execution: HTTPExecution
    let response: HTTPResponse
    let environment: String?

    var body: some View {
        // The status as a quiet badge, then the measurements, evenly spaced between short rules.
        HStack(spacing: 10) {
            Text("\(response.statusCode) \(response.standardReason)".trimmingCharacters(in: .whitespaces))
                .font(RequestBar.secondaryFont.monospaced().weight(.semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(color.opacity(0.14), in: .rect(cornerRadius: 5))
            Text(execution.duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))
            InlineSeparator()
            Text(ByteCountFormatter.string(fromByteCount: Int64(response.body.count), countStyle: .file))
                .help("Decoded body size")
            if let protocolName = execution.metrics?.protocolName {
                InlineSeparator()
                Text(protocolName)
            }
            InlineSeparator()
            // The same name and symbol as the toolbar's environment menu.
            Label(environment ?? "No Environment", systemImage: "square.stack.3d.up")
                .help(environmentLabel(environment))
        }
        .font(RequestBar.secondaryFont)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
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
    let pretty: Bool
    let wrap: Bool
    @State private var preview: BodyPreview?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !response.bodyAvailable {
                Text("URLSession did not provide the body of this response.").foregroundStyle(.secondary)
            } else {
                if let truncation = response.truncation {
                    Label("Only the first \(ByteCountFormatter.string(fromByteCount: Int64(truncation.limit), countStyle: .file)) were received; reading stopped at the size limit.", systemImage: "scissors")
                        .font(RequestBar.secondaryFont)
                        .foregroundStyle(.orange)
                }
                if let note = preview?.note {
                    Text(note).font(RequestBar.secondaryFont).foregroundStyle(.secondary)
                }
                TextViewer(text: preview?.text ?? "", tokens: preview?.tokens ?? [], wrap: wrap)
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
    var tokens: [JSONToken] = []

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
            return BodyPreview(text: formatted, note: nil, tokens: JSONToken.scan(formatted))
        }
        return BodyPreview(text: text, note: pretty ? "Not JSON; shown as received." : nil)
    }
}

private struct HeadersView: View {
    let result: RequestEditor.Result
    let response: HTTPResponse

    private var execution: HTTPExecution { result.execution }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HeaderTable(title: "Response headers", fields: response.headers)
                Text("URLSession combines repeated header fields into one and does not preserve their order. Responses are shown as received: a server can return secret values, and Tavo does not hide them there.")
                    .font(.caption).foregroundStyle(.secondary)
                // What was sent can hold secret values from variables: they are redacted, not just hidden.
                HeaderTable(
                    title: "Request headers sent",
                    fields: (execution.metrics?.sentHeaders ?? execution.configuredHeaders)
                        .map { HeaderField(name: $0.name, value: result.resolution.redact($0.value)) }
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
    let result: RequestEditor.Result

    private var execution: HTTPExecution { result.execution }

    var body: some View {
        let redact = result.resolution.redact
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                row("Started", execution.startedAt.formatted(date: .abbreviated, time: .standard))
                row("Environment", result.environment ?? "None")
                row("URL", execution.url.map { redact($0.absoluteString) })
                ForEach(Array(execution.redirects.enumerated()), id: \.offset) { index, redirect in
                    row("Redirect \(index + 1)", "\(redirect.statusCode) → \(redirect.method ?? "") \(redact(redirect.to?.absoluteString ?? ""))"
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
