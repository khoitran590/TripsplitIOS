import XCTest
import Foundation
@testable import Tripsplit

private final class HTTPFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [(data: Data, status: Int)]
    private var requests: [URLRequest] = []
    init(_ responses: [Data], statuses: [Int] = []) {
        self.responses = responses.enumerated().map { index, data in
            (data, statuses.indices.contains(index) ? statuses[index] : 200)
        }
    }
    func next(_ request: URLRequest) -> (data: Data, status: Int) {
        lock.withLock {
            requests.append(request)
            return responses.isEmpty ? (Data("[]".utf8), 200) : responses.removeFirst()
        }
    }
    var received: [URLRequest] { lock.withLock { requests } }
}

private final class FixtureRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var fixtures: [String: HTTPFixture] = [:]
    func set(_ fixture: HTTPFixture?, id: String) { lock.withLock { fixtures[id] = fixture } }
    func get(_ id: String) -> HTTPFixture? { lock.withLock { fixtures[id] } }
}

private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    static let registry = FixtureRegistry()
    override class func canInit(with request: URLRequest) -> Bool { request.value(forHTTPHeaderField: "X-Fixture") != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Fixture")!
        guard let fixture = Self.registry.get(id) else { client?.urlProtocol(self, didFailWithError: URLError(.unknown)); return }
        let response = fixture.next(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: response.status,
                            httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class RepositoryPaginationTests: XCTestCase {
    private func session(_ fixture: HTTPFixture) -> (URLSession, String) {
        let id = UUID().uuidString
        FixtureProtocol.registry.set(fixture, id: id)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        config.httpAdditionalHeaders = ["X-Fixture": id]
        return (URLSession(configuration: config), id)
    }

    private func token(_ userID: UUID) throws -> String {
        let payload = try JSONSerialization.data(withJSONObject: ["sub": userID.uuidString])
            .base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "header.\(payload).signature"
    }

    private func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    func testCommunityPublishingRecoversAnAlreadyPublishedDraftAndListsByAuthor() async throws {
        let guide = CommunityTripGuide.preview
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let row = try encoder.encode([guide])
        let fixture = try HTTPFixture([json(["message": "Duplicate key"]), row, row], statuses: [409, 200, 200])
        let (session, id) = session(fixture)
        defer { session.invalidateAndCancel(); FixtureProtocol.registry.set(nil, id: id) }
        let repository = CommunityTripsRepository(session: session)
        let token = try token(guide.authorID)
        let resumed = try await repository.insert(.init(guide: guide), authorID: guide.authorID, accessToken: token)
        XCTAssertEqual(resumed, guide)
        let page = try await repository.fetchPage(authorID: guide.authorID, accessToken: token)
        XCTAssertEqual(page.guides, [guide])
        XCTAssertEqual(fixture.received.map(\.httpMethod), ["POST", "GET", "GET"])
        let authorFilter = "author_id=eq.\(guide.authorID.uuidString.lowercased())"
        XCTAssertTrue(fixture.received.last?.url?.query?.contains(authorFilter) == true)
    }

    func testCommunityCopyChecksVisibilityByIDWithSignedInAccount() async throws {
        let guideID = UUID()
        let fixture = try HTTPFixture([json([["id": guideID.uuidString]]), json([])])
        let (session, id) = session(fixture)
        defer { session.invalidateAndCancel(); FixtureProtocol.registry.set(nil, id: id) }
        let repository = CommunityTripsRepository(session: session)
        let auth = try token(UUID())

        let visible = try await repository.isVisible(guideID: guideID, accessToken: auth)
        let removed = try await repository.isVisible(guideID: guideID, accessToken: auth)
        XCTAssertTrue(visible)
        XCTAssertFalse(removed)
        XCTAssertEqual(fixture.received.count, 2)
        for request in fixture.received {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(auth)")
            XCTAssertEqual(request.url?.query, "select=id&id=eq.\(guideID.uuidString.lowercased())")
        }
    }

    func testCommunitySearchPagesAndFetchesBookmarksByID() async throws {
        let first = CommunityTripGuide.preview
        var second = first
        second.id = UUID()
        let timestamp = "2026-11-21T16:37:00.123456+00:00"
        func row(_ guide: CommunityTripGuide) throws -> [String: Any] {
            let data = try JSONEncoder().encode(guide)
            var row = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            row["created_at"] = timestamp
            return row
        }
        let fixture = try HTTPFixture([
            json([row(first), row(second)]), json([row(second)]), json([row(first)]),
        ])
        let (session, id) = session(fixture)
        defer { session.invalidateAndCancel(); FixtureProtocol.registry.set(nil, id: id) }
        let repository = CommunityTripsRepository(session: session)
        let filters = CommunityTripsRepository.Filters(days: 4...5, styles: ["Foodie"], maxBudgetUSD: 1_500)
        let page = try await repository.fetchPage(search: "Lisbon", filters: filters, limit: 1, accessToken: nil)
        XCTAssertEqual(page.guides.map(\.id), [first.id])
        XCTAssertEqual(page.next?.createdAt, timestamp)
        let next = try await repository.fetchPage(search: "Lisbon", filters: filters, before: page.next,
                                                  limit: 1, accessToken: nil)
        XCTAssertEqual(next.guides.map(\.id), [second.id])
        XCTAssertNil(next.next)
        let saved = try await repository.fetch(ids: [first.id], accessToken: "fixture")
        XCTAssertEqual(saved.map(\.id), [first.id])
        let requests = fixture.received
        XCTAssertEqual(requests.count, 3)
        let predicate = try XCTUnwrap(URLComponents(url: try XCTUnwrap(requests[0].url), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "and" })?.value)
        XCTAssertTrue(predicate.contains("days.gte.4,days.lte.5,style.in.(\"Foodie\"),budget_usd.lte.1500.0"))
        XCTAssertTrue(requests[1].url!.absoluteString.contains("%2B"))
        XCTAssertTrue(requests[1].url!.query!.contains("id.lt.\(first.id.uuidString.lowercased())"))
        XCTAssertTrue(requests[2].url!.query!.contains("id=in.(\(first.id.uuidString.lowercased()))"))
    }

    func testSummaryRefreshReusesOnlyUnchangedServerDocuments() async throws {
        let person = Person(name: "Test", color: .blue)
        let trip = Trip(name: "Cached", currencyCode: "USD", creatorID: person.id, members: [person], budgets: [:])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let document = try JSONSerialization.jsonObject(with: encoder.encode(trip))
        var changedDocument = document as! [String: Any]
        changedDocument["name"] = "Changed"
        let firstRevision = "2026-09-01T12:00:00.123456+00:00"
        let secondRevision = "2026-09-01T12:00:00.123457+00:00"
        let summary = try json([["id": trip.id.uuidString, "updated_at": firstRevision]])
        let detail = try json([["id": trip.id.uuidString, "updated_at": firstRevision, "data": document]])
        let fixture = try HTTPFixture([
            summary, detail, summary,
            json([["id": trip.id.uuidString, "updated_at": secondRevision]]),
            json([["id": trip.id.uuidString, "updated_at": secondRevision, "data": changedDocument]])
        ])
        let (session, id) = session(fixture)
        defer { session.invalidateAndCancel(); FixtureProtocol.registry.set(nil, id: id) }
        let repository = TripsRepository(session: session)
        let auth = try token(person.id)
        let initial = try await repository.fetch(accessToken: auth, forceRefresh: true)
        let unchanged = try await repository.fetch(accessToken: auth, forceRefresh: true)
        XCTAssertEqual(initial.first?.name, "Cached")
        XCTAssertEqual(unchanged.first?.name, "Cached")
        XCTAssertEqual(fixture.received.count, 3, "Second refresh should transfer only the summary")
        try await repository.upsert(try XCTUnwrap(unchanged.first), accessToken: auth)
        XCTAssertEqual(fixture.received.count, 3, "An unchanged save should not make a network request")
        let changed = try await repository.fetch(accessToken: auth, forceRefresh: true)
        XCTAssertEqual(changed.first?.name, "Changed")
        XCTAssertEqual(fixture.received.count, 5, "Even a microsecond revision change must refetch details")
    }

    func testFeedCursorPreservesMicrosecondsAndUsesStableIDTieBreak() async throws {
        let tripID = UUID()
        let author = UUID()
        let ids = [UUID(), UUID(), UUID()].sorted { $0.uuidString > $1.uuidString }
        let timestamp = "2026-09-01T12:00:00.123456+00:00"
        func row(_ id: UUID) -> [String: Any] {
            ["id": id.uuidString, "trip_id": tripID.uuidString, "author_id": author.uuidString,
             "author_name": "Test", "body": "Place", "photo_paths": [], "created_at": timestamp,
             "location_name": "Museum", "location_latitude": 1, "location_longitude": 2]
        }
        let fixture = try HTTPFixture([json([row(ids[0]), row(ids[1])]), json([row(ids[2])])])
        let (session, id) = session(fixture)
        defer { session.invalidateAndCancel(); FixtureProtocol.registry.set(nil, id: id) }
        let repository = FeedRepository(session: session)
        let first = try await repository.fetchPage(tripID: tripID, accessToken: "fixture", locationsOnly: true, limit: 2)
        XCTAssertEqual(first.next?.createdAt, timestamp)
        XCTAssertEqual(first.next?.id, ids[1])
        XCTAssertTrue(first.posts[0].comments.isEmpty)
        let second = try await repository.fetchPage(tripID: tripID, accessToken: "fixture", before: first.next,
                                                    locationsOnly: true, limit: 2)
        XCTAssertNil(second.next)
        XCTAssertEqual((first.posts + second.posts).map(\.id), ids)
        let query = URLComponents(url: fixture.received.last!.url!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first { $0.name == "order" }?.value, "created_at.desc,id.desc")
        let cursor = query.first { $0.name == "or" }!.value!
        XCTAssertTrue(cursor.contains(timestamp))
        XCTAssertTrue(cursor.contains("id.lt.\(ids[1].uuidString)"))
        XCTAssertFalse(query.first { $0.name == "select" }!.value!.contains("comments"))
    }

    func testLargeManifestUsesMultiplePagesAndBoundedDetailBatches() async throws {
        let person = Person(name: "Test", color: .blue)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let trips = (0..<101).map { index in
            Trip(name: "Trip \(index)", currencyCode: "USD", creatorID: person.id, members: [person], budgets: [:])
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        let revision = "2026-09-01T12:00:00+00:00"
        let summaries = trips.map { ["id": $0.id.uuidString, "updated_at": revision] }
        var responses = try [json(Array(summaries.prefix(100))), json(Array(summaries.suffix(1)))]
        for start in stride(from: 0, to: trips.count, by: 25) {
            let rows: [[String: Any]] = try trips[start..<min(start + 25, trips.count)].map { trip in
                ["id": trip.id.uuidString, "updated_at": revision,
                 "data": try JSONSerialization.jsonObject(with: encoder.encode(trip))]
            }
            responses.append(try json(rows))
        }
        let fixture = HTTPFixture(responses)
        let (session, id) = session(fixture)
        defer { session.invalidateAndCancel(); FixtureProtocol.registry.set(nil, id: id) }
        let result = try await TripsRepository(session: session).fetch(accessToken: token(person.id), forceRefresh: true)
        XCTAssertEqual(Set(result.map(\.id)), Set(trips.map(\.id)))
        XCTAssertEqual(fixture.received.filter { $0.url!.path.hasSuffix("fetch_trip_summaries_v1") }.count, 2)
        XCTAssertEqual(fixture.received.filter { $0.url!.path.hasSuffix("fetch_trip_details_v1") }.count, 5)
    }
}
