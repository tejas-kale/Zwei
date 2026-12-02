import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain

@Suite struct GitHubWatchFilterTests {
    @Test func previewAndPollingPassBothNativeNotificationFilters() async throws {
        let queries = Mutex<[[String: String]]>([])
        let client = LiveGitHubClient(tokenStore: InMemoryGitHubTokenStore(initial: "test")) { request in
            let parts = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            queries.withLock { $0.append(Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })) }
            return (Data("[]".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Last-Modified": "cursor"])!)
        }
        let poller = WatchPoller(github: client)
        let watch = WatchSpec(service: "github", sentence: "Participating", filter: "all:true participating:true")
        _ = try await poller.preview(watch)
        _ = try await poller.poll(watch, cursor: nil)
        #expect(queries.withLock { $0.map { $0["all"] } } == ["true", "true"])
        #expect(queries.withLock { $0.map { $0["participating"] } } == ["true", "true"])
    }
}
