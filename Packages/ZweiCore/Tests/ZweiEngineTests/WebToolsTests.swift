import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain
@testable import ZweiEngine
import ZweiLocalModel
import ZweiSource

@Suite struct WebToolsTests {
    @Test func googleSearchToolFormatsAnswerAndSources() async throws {
        let recorded = Mutex<[String]>([])
        let tool = GeminiSearch.tool(apiKey: "unused") { query in
            recorded.withLock { $0.append(query) }
            return GeminiSearch.Answer(
                text: "Nate Wooding recommended oat milk brand Oatly.",
                sources: [
                    GeminiSearch.Source(
                        url: URL(string: "https://example.com/blog/brands")!,
                        title: "Nate Wooding's Blog"
                    )
                ],
                suggestionsHTML: nil
            )
        }

        #expect(tool.name == "google_search")
        let empty = try await tool.execute(["query": "   "], ToolContext(turn: SourceEntryID()))
        #expect(empty.text.contains("non-empty"))

        let result = try await tool.execute(
            ["query": "Nate Wooding blog brands"], ToolContext(turn: SourceEntryID()))
        #expect(recorded.withLock { $0 } == ["Nate Wooding blog brands"])
        #expect(result.text.contains("Oatly"))
        #expect(result.text.contains("Nate Wooding's Blog: https://example.com/blog/brands"))
    }

    @Test func googleSearchToolIsCallableInTurnRunnerWithGuidance() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall(GeminiSearch.toolName, ["query": "Berlin weather"]),
            .text("It is sunny in Berlin according to https://weather.example.com.")
        )
        let searchTool = GeminiSearch.tool(apiKey: "unused") { _ in
            GeminiSearch.Answer(
                text: "Sunny, 18C in Berlin.",
                sources: [
                    GeminiSearch.Source(
                        url: URL(string: "https://weather.example.com")!,
                        title: "Weather"
                    )
                ],
                suggestionsHTML: nil
            )
        }
        let harness = try await EngineHarness.make(providers: [gemini], tools: [searchTool])
        _ = try await harness.engine.send("What is the weather in Berlin?")
        let reply = try await harness.settledReply()

        #expect(reply.status == .complete)
        #expect(reply.text.contains("sunny"))
        #expect(reply.toolResults.contains { $0.toolName == GeminiSearch.toolName && $0.text.contains("18C") })
    }

    @Test func googleSearchOutputSurvivesAReplyFailure() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(
            .toolCall(GeminiSearch.toolName, ["query": "Berlin weather"]),
            .failure("The model failed after calling the tool.")
        )
        let tool = GeminiSearch.tool(apiKey: "unused") { _ in
            GeminiSearch.Answer(text: "Sunny, 18C in Berlin.", sources: [], suggestionsHTML: nil)
        }
        let harness = try await EngineHarness.make(providers: [gemini], tools: [tool])
        _ = try await harness.engine.send("What is the weather in Berlin?")
        let reply = try await harness.settledReply()

        guard case .failed = reply.status else {
            Issue.record("Expected a failed reply")
            return
        }
        #expect(reply.toolResults == [
            ToolResultRecord(toolName: GeminiSearch.toolName, text: "Sunny, 18C in Berlin.")
        ])
    }

    @Test func xToolsGuidanceDiscouragesEagerSearch() {
        #expect(XTools.citationGuidance.localizedCaseInsensitiveContains("do not search x"))
        #expect(XTools.citationGuidance.contains("google_search"))

        let tools = XTools.make(client: DummyXClient())
        let searchTool = tools.first { $0.name == "search_x_posts" }
        #expect(searchTool != nil)
        #expect(searchTool?.description.localizedCaseInsensitiveContains("do not use this for general web") == true)
        #expect(searchTool?.description.contains("google_search") == true)
    }

    @Test func webPageReaderExtractsURLsAndHTMLText() {
        let message = "Can you read https://example.com/post?id=1 and also https://example.com/post?id=1 and http://foo.test/a?"
        let urls = WebPageReader.extractURLs(from: message)
        #expect(urls == [
            URL(string: "https://example.com/post?id=1")!,
            URL(string: "http://foo.test/a")!,
        ])

        let html = """
        <!doctype html>
        <html>
        <head>
            <title>Sample &amp; Post</title>
            <style>body { color: red; }</style>
            <script>console.log("hidden");</script>
        </head>
        <body>
            <h1>Hello &mdash; World</h1>
            <p>First paragraph with <b>bold</b> &amp; entities&#39;.</p>
            <p>Second paragraph.</p>
        </body>
        </html>
        """
        let extracted = WebPageReader.extractText(fromHTML: html)
        #expect(extracted.title == "Sample & Post")
        #expect(extracted.text.contains("Hello — World"))
        #expect(extracted.text.contains("First paragraph with bold & entities'."))
        #expect(extracted.text.contains("Second paragraph."))
        #expect(!extracted.text.contains("hidden"))
        #expect(!extracted.text.contains("color: red"))
    }

    @Test func readURLToolFetchesAndFormatsPageAndHandlesErrors() async throws {
        let tool = WebPageReader.tool { url in
            if url.host == "blocked.example" {
                throw WebPageReader.Failure.httpError(403)
            }
            return WebPage(url: url, title: "Article", text: "Brand A and Brand B.")
        }

        let invalid = try await tool.execute(["url": "file:///etc/passwd"], ToolContext(turn: SourceEntryID()))
        #expect(invalid.text.contains("http://"))

        let ok = try await tool.execute(["url": "https://blog.example/post"], ToolContext(turn: SourceEntryID()))
        #expect(ok.text.contains("Title: Article"))
        #expect(ok.text.contains("URL: https://blog.example/post"))
        #expect(ok.text.contains("Brand A and Brand B."))

        let failed = try await tool.execute(["url": "https://blocked.example/post"], ToolContext(turn: SourceEntryID()))
        #expect(failed.text.contains("403"))
        #expect(failed.text.contains("google_search"))
    }

    @Test func turnRunnerPrefetchesURLsInPromptForGeminiTurns() async throws {
        let gemini = ScriptedProvider.gemini()
        gemini.script(.text("The post mentions Oatly and Alpro."))
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let fetchedURLs = Mutex<[URL]>([])
        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([gemini]),
                urlFetcher: { url in
                    fetchedURLs.withLock { $0.append(url) }
                    return WebPage(url: url, title: "Milk Post", text: "Recommended brands: Oatly and Alpro.")
                }
            )
        )
        defer { Task { try? await engine.close() } }

        let prompt = "Read https://example.com/milk and list the brands."
        _ = try await engine.send(prompt)
        let reply = try await eventually(.seconds(10)) { try source.newest(10).last { $0.kind == .reply } }

        #expect(reply.status == .complete)
        #expect(fetchedURLs.withLock { $0 } == [URL(string: "https://example.com/milk")!])
        let submitted = try #require(gemini.receivedPrompts.first)
        #expect(submitted.contains("<web_page url=\"https://example.com/milk\" title=\"Milk Post\">"))
        #expect(submitted.contains("Recommended brands: Oatly and Alpro."))
        #expect(reply.toolResults == [
            ToolResultRecord(
                toolName: WebPageReader.toolName,
                text: "Title: Milk Post\nURL: https://example.com/milk\n\nRecommended brands: Oatly and Alpro.")
        ])
        // Source preserves the user's original message unchanged.
        #expect(try source.newest(10).first { $0.kind == .message }?.text == prompt)
    }

    @Test func turnRunnerDoesNotPrefetchURLsOnPrivateTurns() async throws {
        let local = ScriptedLocalModelRuntime()
        local.script(.text("Answered locally."))
        let source = try SourceStore.open(at: nil, device: EngineHarness.device)
        let fetchedURLs = Mutex<[URL]>([])
        let engine = try await TurnRunner.open(
            TurnRunner.Configuration(
                source: source,
                providers: .scripted([ScriptedProvider.gemini()]),
                localModel: local,
                urlFetcher: { url in
                    fetchedURLs.withLock { $0.append(url) }
                    return WebPage(url: url, title: "Milk Post", text: "Should not be fetched.")
                }
            )
        )
        defer { Task { try? await engine.close() } }

        _ = try await engine.sendPrivately("Read https://example.com/milk")
        let reply = try await eventually(.seconds(10)) { try source.newest(10).last { $0.kind == .reply } }

        #expect(reply.status == .complete)
        #expect(fetchedURLs.withLock { $0 }.isEmpty)
        #expect(local.prompts.first?.messages.last?.text.contains("<web_page") == false)
    }
}

private struct DummyXClient: XClient {
    func searchRecentPosts(query: String, maxResults: Int) async throws -> [XPost] { [] }
    func userPosts(username: String, maxResults: Int) async throws -> [XPost] { [] }
    func bookmarks(maxResults: Int) async throws -> [XPost] { [] }
    func lists() async throws -> [XList] { [] }
    func listPosts(listID: String, maxResults: Int) async throws -> [XPost] { [] }
}
