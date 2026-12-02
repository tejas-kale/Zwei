import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain

/// Wire-level tests for `HTTPCalendarClient`, `FakeCalendarClient`, `CalendarPoller` and `CalendarTools`.
@Suite struct CalendarClientTests {
    static func makeOAuthClient(
        token: String = "ya29.cal-token",
        scope: String = GmailOAuth.defaultScopes.joined(separator: " ")
    ) -> GmailOAuthClient {
        let store = InMemoryGmailTokenStore(
            tokens: GmailTokens(
                accessToken: token,
                refreshToken: "1//refresh",
                expiresAt: Date().addingTimeInterval(3600),
                scope: scope))
        return GmailOAuthClient(
            configuration: GmailOAuthConfiguration(clientID: "test-client.apps.googleusercontent.com"),
            tokenStore: store)
    }

    @Test func httpClientListsAndDecodesTimedAndAllDayEvents() async throws {
        let server = MockCalendarServer()
        server.route("/calendar/v3/calendars/primary/events") { _ in
            (
                200,
                [
                    "items": [
                        [
                            "id": "evt-1",
                            "summary": "Design review",
                            "description": "Walk through Pivot 07.",
                            "location": "Room 4",
                            "status": "confirmed",
                            "htmlLink": "https://calendar.google.com/calendar/event?eid=evt-1",
                            "hangoutLink": "https://meet.google.com/abc-defg-hij",
                            "updated": "2026-12-01T10:00:00Z",
                            "start": ["dateTime": "2026-12-03T10:00:00Z"],
                            "end": ["dateTime": "2026-12-03T11:00:00Z"],
                            "organizer": ["email": "alice@example.com", "displayName": "Alice"],
                            "attendees": [
                                ["email": "alice@example.com", "displayName": "Alice", "responseStatus": "accepted"],
                                ["email": "bob@example.com", "responseStatus": "tentative"],
                            ],
                            "attachments": [
                                [
                                    "title": "Agenda.pdf",
                                    "mimeType": "application/pdf",
                                    "fileUrl": "https://drive.google.com/file/d/123/view",
                                ]
                            ],
                        ],
                        [
                            "id": "evt-2",
                            "summary": "Bank holiday",
                            "status": "confirmed",
                            "start": ["date": "2026-12-25"],
                            "end": ["date": "2026-12-26"],
                        ],
                    ]
                ]
            )
        }

        let oauth = Self.makeOAuthClient()
        let client = HTTPCalendarClient(oauth: oauth, session: server.session)
        let timeMin = ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")
        let timeMax = ISO8601DateFormatter().date(from: "2026-12-31T23:59:59Z")
        let events = try await client.listEvents(
            calendarID: "primary",
            timeMin: timeMin,
            timeMax: timeMax,
            query: "review",
            maxResults: 10
        )

        #expect(events.count == 2)
        let first = events[0]
        #expect(first.id == "evt-1")
        #expect(first.summary == "Design review")
        #expect(first.description == "Walk through Pivot 07.")
        #expect(first.location == "Room 4")
        #expect(!first.isAllDay)
        #expect(first.start == "2026-12-03T10:00:00Z")
        #expect(first.end == "2026-12-03T11:00:00Z")
        #expect(first.organizer == "Alice <alice@example.com>")
        #expect(first.attendees.count == 2)
        #expect(first.htmlLink?.absoluteString == "https://calendar.google.com/calendar/event?eid=evt-1")
        #expect(first.hangoutLink?.absoluteString == "https://meet.google.com/abc-defg-hij")
        #expect(first.attachments == [
            CalendarAttachment(
                title: "Agenda.pdf",
                mimeType: "application/pdf",
                fileURL: "https://drive.google.com/file/d/123/view"
            )
        ])

        let second = events[1]
        #expect(second.id == "evt-2")
        #expect(second.isAllDay)
        #expect(second.start == "2026-12-25")
        #expect(second.end == "2026-12-26")

        let req = try #require(server.requests.first)
        #expect(req.method == "GET")
        #expect(req.authorization == "Bearer ya29.cal-token")
        #expect(req.query?.contains("singleEvents=true") == true)
        #expect(req.query?.contains("orderBy=startTime") == true)
        #expect(req.query?.contains("q=review") == true)
    }

    @Test func httpClientGetsSingleEventAndMaps404ToNotFound() async throws {
        let server = MockCalendarServer()
        server.route("/calendar/v3/calendars/primary/events/evt-9") { _ in
            (
                200,
                [
                    "id": "evt-9",
                    "summary": "1:1 with Sam",
                    "start": ["dateTime": "2026-12-04T15:00:00Z"],
                    "end": ["dateTime": "2026-12-04T15:30:00Z"],
                ]
            )
        }
        server.route("/calendar/v3/calendars/primary/events/missing") { _ in
            (404, ["error": ["message": "Not Found"]])
        }

        let client = HTTPCalendarClient(oauth: Self.makeOAuthClient(), session: server.session)
        let event = try await client.getEvent(calendarID: "primary", eventID: "evt-9")
        #expect(event.id == "evt-9")
        #expect(event.summary == "1:1 with Sam")

        await #expect(throws: CalendarError.eventNotFound("missing")) {
            _ = try await client.getEvent(calendarID: "primary", eventID: "missing")
        }
    }

    @Test func httpClientSyncsWithSyncTokenAcrossPagesAndRecoversFrom410Gone() async throws {
        let server = MockCalendarServer()
        server.route("/calendar/v3/calendars/primary/events") { req in
            let query = req.query ?? ""
            if query.contains("syncToken=expired-token") {
                return (410, ["error": ["message": "Sync token is no longer valid, a full sync is required."]])
            }
            if query.contains("syncToken=tok-1") {
                return (
                    200,
                    [
                        "items": [
                            [
                                "id": "evt-updated",
                                "summary": "Moved meeting",
                                "status": "confirmed",
                                "start": ["dateTime": "2026-12-05T14:00:00Z"],
                                "end": ["dateTime": "2026-12-05T15:00:00Z"],
                            ]
                        ],
                        "nextSyncToken": "tok-2",
                    ]
                )
            }
            if query.contains("pageToken=page-2") {
                return (
                    200,
                    [
                        "items": [
                            [
                                "id": "evt-b",
                                "summary": "Second page event",
                                "start": ["dateTime": "2026-12-04T09:00:00Z"],
                                "end": ["dateTime": "2026-12-04T10:00:00Z"],
                            ]
                        ],
                        "nextSyncToken": "tok-1",
                    ]
                )
            }
            // Initial full sync page 1.
            return (
                200,
                [
                    "items": [
                        [
                            "id": "evt-a",
                            "summary": "First page event",
                            "start": ["dateTime": "2026-12-03T09:00:00Z"],
                            "end": ["dateTime": "2026-12-03T10:00:00Z"],
                        ]
                    ],
                    "nextPageToken": "page-2",
                ]
            )
        }

        let client = HTTPCalendarClient(oauth: Self.makeOAuthClient(), session: server.session)

        // Initial full sync paginates and yields nextSyncToken.
        let initial = try await client.syncEvents(calendarID: "primary", syncToken: nil)
        #expect(initial.didFullSync)
        #expect(initial.events.map(\.id) == ["evt-a", "evt-b"])
        #expect(initial.nextSyncToken == "tok-1")

        // Incremental poll with syncToken returns only changed events.
        let delta = try await client.syncEvents(calendarID: "primary", syncToken: initial.nextSyncToken)
        #expect(!delta.didFullSync)
        #expect(delta.events.map(\.id) == ["evt-updated"])
        #expect(delta.nextSyncToken == "tok-2")

        // 410 Gone triggers automatic full re-sync and returns fresh nextSyncToken.
        let recovered = try await client.syncEvents(calendarID: "primary", syncToken: "expired-token")
        #expect(recovered.didFullSync)
        #expect(recovered.events.map(\.id) == ["evt-a", "evt-b"])
        #expect(recovered.nextSyncToken == "tok-1")
    }

    @Test func httpClientRequiresCalendarScopeAndReportsNotConnected() async throws {
        let server = MockCalendarServer()
        // Connected with Gmail-only scope -> must throw reconsentRequired without hitting network.
        let gmailOnlyOAuth = Self.makeOAuthClient(scope: GmailOAuth.gmailReadOnlyScope)
        let gmailOnlyClient = HTTPCalendarClient(oauth: gmailOnlyOAuth, session: server.session)

        await #expect(throws: CalendarError.reconsentRequired) {
            _ = try await gmailOnlyClient.listEvents(
                calendarID: "primary", timeMin: nil, timeMax: nil, query: nil, maxResults: 10)
        }
        #expect(server.requests.isEmpty)

        // Not connected at all -> must throw notConnected.
        let emptyOAuth = GmailOAuthClient(
            configuration: GmailOAuthConfiguration(clientID: "test"),
            tokenStore: InMemoryGmailTokenStore())
        let disconnectedClient = HTTPCalendarClient(oauth: emptyOAuth, session: server.session)

        await #expect(throws: CalendarError.notConnected) {
            _ = try await disconnectedClient.syncEvents(calendarID: "primary", syncToken: nil)
        }
    }

    @Test func fakeCalendarClientSupportsSyncTokenPollingAndPollerPersistsCursor() async throws {
        let evt1 = CalendarEvent(
            id: "evt-1",
            summary: "Stand-up",
            start: "2026-12-03T09:00:00Z",
            end: "2026-12-03T09:15:00Z"
        )
        let evt2 = CalendarEvent(
            id: "evt-2",
            summary: "Dentist",
            location: "High Street Clinic",
            start: "2026-12-04T14:00:00Z",
            end: "2026-12-04T15:00:00Z"
        )
        let fake = FakeCalendarClient(events: [evt1])
        let tokenStore = InMemoryCalendarSyncTokenStore()
        let poller = CalendarPoller(client: fake, tokenStore: tokenStore)

        // First poll does a full sync and persists the syncToken.
        let poll1 = try await poller.poll(calendarID: "primary")
        #expect(poll1.page.didFullSync)
        #expect(poll1.items.count == 1)
        #expect(poll1.items[0].service == .calendar)
        #expect(poll1.items[0].kind == .event)
        #expect(poll1.items[0].serviceID == "evt-1")
        let token1 = try #require(try await tokenStore.syncToken(for: "primary"))
        #expect(poll1.page.nextSyncToken == token1)

        // Second poll with no changes returns empty delta.
        let poll2 = try await poller.poll(calendarID: "primary")
        #expect(!poll2.page.didFullSync)
        #expect(poll2.items.isEmpty)

        // Adding a new event shows up on the next incremental poll.
        fake.upsert(evt2)
        let poll3 = try await poller.poll(calendarID: "primary")
        #expect(!poll3.page.didFullSync)
        #expect(poll3.items.map(\.serviceID) == ["evt-2"])
        #expect(poll3.items[0].title == "Dentist")

        // Invalidating sync tokens forces a full re-sync on next poll.
        fake.invalidateSyncTokens()
        let poll4 = try await poller.poll(calendarID: "primary")
        #expect(poll4.page.didFullSync)
        #expect(Set(poll4.items.map(\.serviceID)) == Set(["evt-1", "evt-2"]))
    }

    @Test func calendarToolsProduceEventItemDrafts() async throws {
        let event = CalendarEvent(
            id: "evt-42",
            summary: "Architecture sync",
            description: "Discuss calendar syncToken polling and Items.",
            location: "Studio B",
            start: "2026-12-03T11:00:00Z",
            end: "2026-12-03T12:00:00Z",
            organizer: "Alice <alice@example.com>",
            attendees: [CalendarAttendee(email: "bob@example.com", displayName: "Bob", responseStatus: "accepted")],
            htmlLink: URL(string: "https://calendar.google.com/calendar/event?eid=evt-42")!,
            attachments: [
                CalendarAttachment(title: "Slides.pdf", mimeType: "application/pdf", fileURL: "https://drive.google.com/slides")
            ]
        )
        let fake = FakeCalendarClient(events: [event])
        let fixedNow = ISO8601DateFormatter().date(from: "2026-12-02T00:00:00Z")!
        let tools = CalendarTools.tools(client: fake, now: { fixedNow })
        #expect(tools.map(\.name) == ["calendar_list_events", "calendar_get_event"])

        let listTool = try #require(tools.first { $0.name == "calendar_list_events" })
        let listOut = try await listTool.execute(
            ["time_min": "2026-12-02T00:00:00Z", "time_max": "2026-12-09T00:00:00Z", "query": ""],
            ToolContext(turn: EntryID())
        )
        #expect(listOut.items.count == 1)
        let draft = listOut.items[0]
        #expect(draft.service == .calendar)
        #expect(draft.kind == .event)
        #expect(draft.serviceID == "evt-42")
        #expect(draft.title == "Architecture sync")
        #expect(draft.url?.absoluteString == "https://calendar.google.com/calendar/event?eid=evt-42")
        #expect(draft.attachments == [
            ItemAttachment(name: "Slides.pdf", mimeType: "application/pdf", reference: "https://drive.google.com/slides")
        ])

        let getTool = try #require(tools.first { $0.name == "calendar_get_event" })
        let getOut = try await getTool.execute(["event_id": "evt-42"], ToolContext(turn: EntryID()))
        #expect(getOut.items.count == 1)
        #expect(getOut.items[0].fullText.contains("Discuss calendar syncToken polling and Items."))
        #expect(getOut.items[0].fullText.contains("Studio B"))
    }
}

/// Minimal URLProtocol mock for Google Calendar REST API tests.
final class MockCalendarServer: Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let query: String?
        let authorization: String?
    }

    let id = UUID().uuidString
    private let state = Mutex<State>(State())

    private struct State {
        var routes: [String: @Sendable (RecordedRequest) -> (Int, [String: Any])] = [:]
        var requests: [RecordedRequest] = []
    }

    func route(_ path: String, handler: @escaping @Sendable (RecordedRequest) -> (Int, [String: Any])) {
        state.withLock { $0.routes[path] = handler }
    }

    var requests: [RecordedRequest] { state.withLock { $0.requests } }

    var session: URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockCalendarProtocol.self]
        MockCalendarProtocol.register(self)
        cfg.httpAdditionalHeaders = [MockCalendarProtocol.header: id]
        return URLSession(configuration: cfg)
    }

    fileprivate func handle(_ recorded: RecordedRequest) -> (Int, Data) {
        let handler = state.withLock { s -> (@Sendable (RecordedRequest) -> (Int, [String: Any]))? in
            s.requests.append(recorded)
            return s.routes[recorded.path]
        }
        guard let handler else { return (404, Data(#"{"error":{"message":"not found"}}"#.utf8)) }
        let (status, json) = handler(recorded)
        let data = try! JSONSerialization.data(withJSONObject: json)
        return (status, data)
    }
}

final class MockCalendarProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-Zwei-Mock-Calendar"
    private static let servers = Mutex<[String: WeakBox]>([:])

    private struct WeakBox: @unchecked Sendable { weak var server: MockCalendarServer? }

    static func register(_ server: MockCalendarServer) {
        servers.withLock { $0[server.id] = WeakBox(server: server) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: Self.header) ?? ""
        let server = Self.servers.withLock { $0[id]?.server }
        let recorded = MockCalendarServer.RecordedRequest(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            query: request.url?.query,
            authorization: request.value(forHTTPHeaderField: "Authorization"))
        let (status, data) = server?.handle(recorded) ?? (500, Data())
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
