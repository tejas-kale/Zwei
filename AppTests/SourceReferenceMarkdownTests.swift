import Foundation
import Testing
import ZweiDomain
import ZweiMemory
import ZweiSource

@MainActor @Suite struct SourceReferenceMarkdownTests {
    @Test func anAssistantReplyPreviewRendersEmphasisAndListMarkers() throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("test"))
        let entry = try source.append(NewEntry(kind: .reply, text: "Draft **Morning brief**\n\n- **Schedule:** Daily"))
        let preview = MarkdownFormatting.sourcePreview(entry)

        #expect(String(preview.characters) == "Draft Morning brief\n\n• Schedule: Daily")
        #expect(preview.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }

    @Test func anAssistantReplyPreviewStripsBlockquoteMarkers() throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("test"))
        let entry = try source.append(NewEntry(kind: .reply, text: "> **Quoted** text\n>\n> - Item"))
        let preview = MarkdownFormatting.sourcePreview(entry)

        #expect(String(preview.characters) == "Quoted text\n\n• Item")
        #expect(preview.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }

    @Test func googleSearchSourcesUseShortLabelsAndKeepExactRedirectURLs() throws {
        let redirect = "https://vertexaisearch.cloud.google.com/grounding-api-redirect/"
        let first = redirect + String(repeating: "abc", count: 40) + "=="
        let second = redirect + String(repeating: "xyz", count: 40) + "="
        let text = "Search result.\n\nSources:\n- github.com: \(first)\n- github.com: \(second)"

        let search = try #require(MarkdownFormatting.googleSearchOutput(text))
        let output = MarkdownFormatting.searchSourceLinks(search.sources, resolvedGitHubURLs: [:])

        #expect(search.body == "Search result.")
        #expect(String(output.characters) == "Sources\n1. github.com\n2. github.com")
        #expect(output.runs.compactMap { $0.link?.absoluteString } == [first, second])
    }

    @Test func githubSourceLabelsUseTheRepositoryAndKeepTheOriginalLink() throws {
        let redirect = try #require(URL(string: "https://vertexaisearch.cloud.google.com/grounding-api-redirect/opaque=="))
        let github = try #require(URL(string: "https://github.com/googlecolab/colabtools/issues/6377"))
        let text = """
            Search result.

            Sources:
            - github.com: \(redirect.absoluteString)
            - Source: \(github.absoluteString)
            - GitHub Topics: https://github.com/topics/swift
            """
        let search = try #require(MarkdownFormatting.googleSearchOutput(text))
        let output = MarkdownFormatting.searchSourceLinks(search.sources, resolvedGitHubURLs: [redirect: github])

        #expect(String(output.characters) ==
            "Sources\n1. GitHub - googlecolab/colabtools\n2. GitHub - googlecolab/colabtools\n3. GitHub Topics")
        #expect(output.runs.compactMap { $0.link?.absoluteString } ==
            [redirect.absoluteString, github.absoluteString, "https://github.com/topics/swift"])
        #expect(search.sources.filter(\.needsGitHubDestination).map(\.url) == [redirect])
    }

    @Test func googleRedirectOnlyUsesGitHubRepositoryDestinationsFromRedirectHeaders() throws {
        let google = try #require(URL(string: "https://vertexaisearch.cloud.google.com/grounding-api-redirect/token"))
        let github = try #require(URL(string: "https://github.com/owner/repo"))
        let redirect = HTTPURLResponse(
            url: google, statusCode: 302, httpVersion: nil, headerFields: ["Location": github.absoluteString])
        let wrongHost = HTTPURLResponse(
            url: google, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://github.com.example/owner/repo"])
        let nonRedirect = HTTPURLResponse(
            url: google, statusCode: 200, httpVersion: nil, headerFields: ["Location": github.absoluteString])

        #expect(GoogleSourceRedirects.githubDestination(from: redirect) == github)
        #expect(GoogleSourceRedirects.githubDestination(from: wrongHost) == nil)
        #expect(GoogleSourceRedirects.githubDestination(from: nonRedirect) == nil)
    }

    @Test func toolOutputShortensLongInlineURLsAndPreservesSurroundingText() {
        let url = "https://example.com/" + String(repeating: "abc", count: 30) + "?ref=a%2Bb"
        let github = "https://github.com/owner/repo/pull/42"
        let text = "Read (\(url)), then visit \(github).\nfile:///tmp/report"

        let output = MarkdownFormatting.toolInlineContent(text)

        #expect(String(output.characters) ==
            "Read (\(url.prefix(48))…\(url.suffix(18))), then visit GitHub - owner/repo.\nfile:///tmp/report")
        #expect(output.runs.compactMap { $0.link?.absoluteString } == [url, github])
    }

    @Test func toolMarkdownRendersEmphasisAndPreservesExplicitLinksAndCode() {
        let github = "https://github.com/owner/repo/pull/42"
        let text = "**Result**: [Pull request](\(github)) and `\(github)`. Visit **\(github)**. [Local file](file:///tmp/report)"

        let output = MarkdownFormatting.toolInlineContent(text)
        let links = output.runs.filter { $0.link != nil }

        #expect(String(output.characters) == "Result: Pull request and \(github). Visit GitHub - owner/repo. Local file")
        #expect(links.map { $0.link?.absoluteString } == [github, github])
        #expect(links.last?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        #expect(output.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true && $0.link == nil })
    }

    @Test func markdownRecognizesThematicBreaksAlongsideHeadingsAndQuotes() {
        let blocks = MarkdownFormatting.parseBlocks("Before\n\n---\n\n### Results\n> Quoted\n\n- Item")
        #expect(blocks == [.text("Before"), .thematicBreak, .heading(level: 3, text: "Results"), .quote("Quoted"), .text("• Item")])
        #expect(MarkdownFormatting.parseBlocks("```\n---\n```") == [.code(language: nil, content: "---")])
    }

    @Test func parseBlockquotePrefixHandlesSingleNestedAndBlankQuotes() {
        #expect(MarkdownFormatting.parseBlockquotePrefix("> Hello") == (1, "Hello"))
        #expect(MarkdownFormatting.parseBlockquotePrefix(">Hello") == (1, "Hello"))
        #expect(MarkdownFormatting.parseBlockquotePrefix(">") == (1, ""))
        #expect(MarkdownFormatting.parseBlockquotePrefix("> ") == (1, ""))
        #expect(MarkdownFormatting.parseBlockquotePrefix("> > Nested") == (2, "Nested"))
        #expect(MarkdownFormatting.parseBlockquotePrefix(">> Nested") == (2, "Nested"))
        #expect(MarkdownFormatting.parseBlockquotePrefix("  > Indented quote") == (1, "Indented quote"))
        #expect(MarkdownFormatting.parseBlockquotePrefix("Plain text") == (0, "Plain text"))
        #expect(MarkdownFormatting.parseBlockquotePrefix("a > b") == (0, "a > b"))
    }

    @Test func parseBlocksGroupsMultiParagraphAndNestedBlockquotes() {
        let markdown = """
            Summary line

            > First paragraph
            >
            > Second paragraph
            > > Nested line

            After quote
            """

        let blocks = MarkdownFormatting.parseBlocks(markdown)
        #expect(blocks == [
            .text("Summary line"),
            .quote("First paragraph\n\nSecond paragraph\n> Nested line"),
            .text("After quote"),
        ])

        if case .quote(let inner) = blocks[1] {
            let innerBlocks = MarkdownFormatting.parseBlocks(inner)
            #expect(innerBlocks == [
                .text("First paragraph\n\nSecond paragraph"),
                .quote("Nested line"),
            ])
        } else {
            Issue.record("Expected second block to be a quote")
        }
    }

    @Test func noteLineMarkdownParsesQuotedTextBlankQuotesListsHeadingsAndLinks() {
        let now = Date()
        let note = TopicNote(
            id: "saved-readings",
            title: "Saved Readings",
            body: """
                - Summary: Overview
                > First quoted paragraph.
                >
                > - Quoted bullet
                > ### Quoted heading
                > > Nested quote about [[Other Note]]
                """,
            updatedAt: now
        )
        let links = LinksView(
            incomingNotes: [:],
            titlesByID: ["other-note": "Other Note"]
        )
        let document = NoteDocument.parse(note: note, links: links) { _ in nil }

        let parsed = document.lines.map(NoteLineMarkdown.parse)

        #expect(parsed[0].quoteLevel == 0)
        #expect(parsed[0].marker == "•")
        #expect(parsed[0].content == "Summary: Overview")

        #expect(parsed[1].quoteLevel == 1)
        #expect(!parsed[1].isBlankQuoteLine)
        #expect(parsed[1].content == "First quoted paragraph.")

        #expect(parsed[2].quoteLevel == 1)
        #expect(parsed[2].isBlankQuoteLine)

        #expect(parsed[3].quoteLevel == 1)
        #expect(parsed[3].marker == "•")
        #expect(parsed[3].content == "Quoted bullet")

        #expect(parsed[4].quoteLevel == 1)
        #expect(parsed[4].isHeading)
        #expect(parsed[4].headingLevel == 3)
        #expect(parsed[4].content == "Quoted heading")

        #expect(parsed[5].quoteLevel == 2)
        #expect(parsed[5].content == "Nested quote about Other Note")
    }

    @Test func noteBodyBlockGroupsConsecutiveQuotesAndSplitsOnBlankLines() {
        let now = Date()
        let note = TopicNote(
            id: "saved-readings",
            title: "Saved Readings",
            body: """
                Intro
                > Quote A1
                >
                > Quote A2

                > Quote B1
                Outro
                """,
            updatedAt: now
        )
        let document = NoteDocument.parse(note: note, links: LinksView(incomingNotes: [:], titlesByID: [:])) { _ in nil }
        let blocks = NoteBodyBlock.group(document.lines)

        #expect(blocks.count == 5)
        if case .line(let intro) = blocks[0] {
            #expect(intro.editableText == "Intro")
        } else {
            Issue.record("Expected line block at index 0")
        }
        if case .quote(let quoteA) = blocks[1] {
            #expect(quoteA.count == 3)
        } else {
            Issue.record("Expected quote block at index 1")
        }
        if case .blank = blocks[2] {
            // Expected blank separator between separate blockquotes.
        } else {
            Issue.record("Expected blank block at index 2")
        }
        if case .quote(let quoteB) = blocks[3] {
            #expect(quoteB.count == 1)
        } else {
            Issue.record("Expected quote block at index 3")
        }
        if case .line(let outro) = blocks[4] {
            #expect(outro.editableText == "Outro")
        } else {
            Issue.record("Expected line block at index 4")
        }
    }
}
