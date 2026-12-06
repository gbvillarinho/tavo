import AppKit
import SwiftUI
import TavoKit

/// The request as a cURL or HTTPie command, to paste into a terminal, a message or a chat. Variables are
/// resolved as they are now; secret values stay `{{name}}` placeholders unless the user includes them.
struct RequestSnippetSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let editor: RequestEditor

    @AppStorage("snippetFormat") private var format = SnippetFormat.curl
    @State private var includeSecrets = false
    @State private var request: HTTPRequest?
    @State private var usesSecrets = false
    @State private var problems: [VariableProblem] = []
    @State private var copied = false

    private var snippet: String { request?.snippet(format) ?? "" }
    private static var lineHeight: CGFloat { ceil(CodeTheme.font.ascender - CodeTheme.font.descender + CodeTheme.font.leading) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Copy as Command").font(.headline)
                    Text("Run it in a terminal or share it. Variables use their current values.")
                        .font(RequestBar.secondaryFont)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
                QuietPicker(label: "Format", options: SnippetFormat.allCases.map { ($0, $0.title) }, selection: $format)
            }

            TextViewer(text: snippet, tokens: ShellToken.scan(snippet), wrap: false, accessibilityLabel: "\(format.title) command")
                // As tall as the command, within limits, so a short one doesn't sit in an empty box.
                .frame(height: min(max(CGFloat(snippet.split(separator: "\n", omittingEmptySubsequences: false).count) * Self.lineHeight + 14, 96), 360))

            VStack(alignment: .leading, spacing: 6) {
                if usesSecrets {
                    Toggle("Include secret values", isOn: $includeSecrets)
                    if includeSecrets {
                        Label("The command contains secret values. Anyone who sees it can use them.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    } else {
                        Label("Secret values are shown as {{name}} placeholders.", systemImage: "lock")
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(problems, id: \.self) { problem in
                    Label("\(problem.description) It's left as written.", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .font(RequestBar.secondaryFont)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button { copy() } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(minWidth: 72)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(request == nil)
            }
        }
        .padding(20)
        .frame(width: 640)
        .task(id: includeSecrets) {
            let result = await model.snippetRequest(for: editor, includingSecrets: includeSecrets)
            request = result.request
            usesSecrets = result.usesSecrets
            problems = result.problems
        }
        .onChange(of: snippet) { copied = false }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(snippet, forType: .string)
        AccessibilityNotification.Announcement("\(format.title) command copied").post()
    }
}

/// Colors for a generated shell command: options in the key color, quoted arguments in the string color,
/// line continuations dimmed. Only for the commands Tavo writes, whose arguments are all single-quoted.
enum ShellToken {
    static func scan(_ text: String) -> [JSONToken] {
        // A quoted argument may contain '\'' (an escaped quote), which joins two quoted runs.
        let pattern = #"'[^']*'(?:\\''[^']*')*|(?<=\s)--?[A-Za-z][A-Za-z-]*|\\$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            let value = source.substring(with: match.range)
            let kind: JSONToken.Kind = value.hasPrefix("'") ? .string : value == "\\" ? .punctuation : .key
            return JSONToken(range: match.range, kind: kind)
        }
    }
}
