import SwiftUI
import WebKit
import ZweiDomain
import ZweiEngine

/// A search launched from chat with only the question shown here as context.
struct GeminiSearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var prompt: String
    @State private var submittedPrompt: String?
    @State private var answer: GeminiSearch.Answer?
    @State private var error: String?
    let brain: Brain

    init(prompt: String, brain: Brain) {
        _prompt = State(initialValue: prompt)
        self.brain = brain
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextField("Ask a question about the web", text: $prompt, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)
                    .disabled(submittedPrompt != nil)
                HStack {
                    Text("Sends this question to Google. Zwei discards the result when you close this sheet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if submittedPrompt != nil {
                        Button("Stop", role: .cancel) { submittedPrompt = nil }
                    } else {
                        Button("Search", action: search)
                            .buttonStyle(.borderedProminent)
                            .disabled(trimmedPrompt.isEmpty)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
                Divider()
                if submittedPrompt != nil {
                    ProgressView("Searching with Gemini…")
                    Spacer(minLength: 0)
                } else if let error {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                } else if let answer {
                    result(answer)
                } else {
                    Spacer(minLength: 0)
                }
            }
            .padding()
            .navigationTitle("Web Search")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
            .frame(width: 620, height: 560)
        #endif
        .task(id: submittedPrompt) {
            guard let submittedPrompt else { return }
            do {
                let result = try await model.searchWeb(submittedPrompt, brain: brain)
                try Task.checkCancellation()
                answer = result
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            self.submittedPrompt = nil
        }
    }

    private var trimmedPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func search() {
        answer = nil
        error = nil
        submittedPrompt = trimmedPrompt
    }

    private func result(_ answer: GeminiSearch.Answer) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                MarkdownText(text: answer.text)
                if let html = answer.suggestionsHTML, !html.isEmpty {
                    GoogleSearchSuggestions(html: html)
                        .id(html)
                        .frame(height: 110)
                        .accessibilityLabel("Google Search suggestions")
                }
                if !answer.sources.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Sources").font(.headline)
                        ForEach(answer.sources, id: \.url) { source in
                            Link(source.title, destination: source.url)
                        }
                    }
                }
                if answer.sources.isEmpty && answer.suggestionsHTML?.isEmpty != false {
                    Text("Gemini returned no web sources.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

#if os(macOS)
    private typealias SearchSuggestionsRepresentable = NSViewRepresentable
#else
    private typealias SearchSuggestionsRepresentable = UIViewRepresentable
#endif

private struct GoogleSearchSuggestions: SearchSuggestionsRepresentable {
    @Environment(\.openURL) private var openURL
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator(openURL: openURL) }

    #if os(macOS)
        func makeNSView(context: Context) -> WKWebView { makeWebView(coordinator: context.coordinator) }
        func updateNSView(_ view: WKWebView, context: Context) {}
    #else
        func makeUIView(context: Context) -> WKWebView { makeWebView(coordinator: context.coordinator) }
        func updateUIView(_ view: WKWebView, context: Context) {}
    #endif

    private func makeWebView(coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = coordinator
        view.loadHTMLString("""
            <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data: https:">
            \(html)
            """, baseURL: nil)
        return view
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let openURL: OpenURLAction

        init(openURL: OpenURLAction) { self.openURL = openURL }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if action.navigationType == .linkActivated, url.scheme == "https" {
                openURL(url)
            }
            return url.absoluteString == "about:blank" ? .allow : .cancel
        }
    }
}
