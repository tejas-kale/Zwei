import Foundation
import Testing
import ZweiDomain
import ZweiEngine
import ZweiMemory

@Suite struct WorkflowClaimTests {
    let mac = DeviceID("mac")
    let iphone = DeviceID("iphone")
    let due = Date(timeIntervalSince1970: 1_800_000_000)
    let cloud = InMemoryMemoryCloudDatabase()
    var claims: WorkflowClaimManager { WorkflowClaimManager(cloud: cloud) }

    func claimed(_ result: WorkflowClaimManager.ClaimResult) -> WorkflowClaim? {
        if case .claimed(let claim) = result { return claim }
        return nil
    }

    @Test func oneDeviceHoldsTheClaimForFiveMinutesAndRenewsIt() async throws {
        let claim = try #require(claimed(try await claims.tryClaim(workflowID: "brief", due: due, by: mac, now: due)))
        #expect(claim.dueAt == due)
        #expect(claim.holder == mac)
        #expect(claim.expiresAt == due.addingTimeInterval(300))
        #expect(claim.attempts == 1)
        #expect(claim.nextRetryAt == nil)

        #expect(try await claims.tryClaim(workflowID: "brief", due: due, by: iphone, now: due.addingTimeInterval(60))
            == .heldByOther(mac))

        let renewed = try await claims.renew(claim, now: due.addingTimeInterval(60))
        #expect(renewed.expiresAt == due.addingTimeInterval(360))
    }

    @Test func aClaimLeftByADeadRunIsTakenOnceItExpires() async throws {
        _ = try await claims.tryClaim(workflowID: "brief", due: due, by: mac, now: due)
        let taken = try #require(
            claimed(try await claims.tryClaim(workflowID: "brief", due: due, by: iphone, now: due.addingTimeInterval(301))))
        #expect(taken.holder == iphone)
        #expect(taken.attempts == 2)
    }

    @Test func aFinishedRunIsNotRunAgainUntilTheNextDueTime() async throws {
        let claim = try #require(claimed(try await claims.tryClaim(workflowID: "brief", due: due, by: mac, now: due)))
        try await claims.finish(claim, now: due.addingTimeInterval(30))

        #expect(try await claims.tryClaim(workflowID: "brief", due: due, by: iphone, now: due.addingTimeInterval(60))
            == .alreadyDone)
        let tomorrow = due.addingTimeInterval(86_400)
        let next = try #require(claimed(try await claims.tryClaim(workflowID: "brief", due: tomorrow, by: iphone, now: tomorrow)))
        #expect(next.attempts == 1)
    }

    @Test func failedRunsBackOffForAboutAnHourThenTheLastToFailGivesUp() async throws {
        let policy = WorkflowRetryPolicy()
        #expect(policy.delays.reduce(0, +) >= 55 * 60)
        #expect(policy.delays.reduce(0, +) <= 65 * 60)

        var now = due
        var gaveUp = false
        var attempts = 0
        while !gaveUp {
            let claim = try #require(claimed(try await claims.tryClaim(workflowID: "brief", due: due, by: mac, now: now)))
            attempts += 1
            #expect(claim.attempts == attempts)
            switch try await claims.fail(claim, now: now, policy: policy) {
            case .willRetry(let at):
                #expect(at == now.addingTimeInterval(policy.delays[attempts - 1]))
                // Nobody may take it before then, this device included.
                #expect(try await claims.tryClaim(workflowID: "brief", due: due, by: iphone, now: at.addingTimeInterval(-1))
                    == .waitingForRetry(until: at))
                now = at
            case .gaveUp:
                gaveUp = true
            }
        }
        #expect(attempts == policy.delays.count + 1)
        #expect(try await claims.tryClaim(workflowID: "brief", due: due, by: iphone, now: now) == .alreadyDone)
    }

    @Test func twoDevicesRacingForTheSameClaimGetOneWinner() async throws {
        let device1 = WorkflowClaimManager(cloud: cloud)
        let device2 = WorkflowClaimManager(cloud: cloud)
        async let first = device1.tryClaim(workflowID: "brief", due: due, by: mac, now: due)
        async let second = device2.tryClaim(workflowID: "brief", due: due, by: iphone, now: due)
        let results = try await [first, second]
        #expect(results.compactMap(claimed).count == 1)
    }
}

@Suite struct WatchClaimTests {
    @Test func aPendingBatchSurvivesFailureWithoutAdvancingProgress() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let claims = WorkflowClaimManager(cloud: cloud)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        guard case .claimed(let claim) = try await claims.tryClaim(workflowID: "watch", due: now, by: DeviceID("mac"), now: now) else { Issue.record("Claim failed"); return }
        let pending = WatchPending(spec: WatchSpec(service: "gmail", sentence: "Anna", filter: "from:anna"), cursor: "200", items: [])
        let staged = try await claims.stageWatch(claim, pending: pending)
        _ = try await claims.fail(staged, now: now, policy: WorkflowRetryPolicy(delays: [60]))
        let retry = now.addingTimeInterval(60)
        guard case .claimed(let next) = try await claims.tryClaim(workflowID: "watch", due: retry, by: DeviceID("iphone"), now: retry, preserveUnfinished: true) else { Issue.record("Retry failed"); return }
        #expect(next.watchPending == pending)
        #expect(next.watchState == nil)
    }

    @Test func aLaterPollCannotBypassAnUnfinishedRetry() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let claims = WorkflowClaimManager(cloud: cloud)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        guard case .claimed(let claim) = try await claims.tryClaim(workflowID: "watch", due: now, by: DeviceID("mac"), now: now) else { Issue.record("Claim failed"); return }
        _ = try await claims.fail(claim, now: now, policy: WorkflowRetryPolicy(delays: [300]))
        let later = now.addingTimeInterval(60)
        #expect(try await claims.tryClaim(workflowID: "watch", due: later, by: DeviceID("iphone"), now: later, preserveUnfinished: true) == .waitingForRetry(until: now.addingTimeInterval(300)))
    }

    @Test func cursorAndHandledVersionsAdvanceOnlyOnFinishAndSurviveNextClaim() async throws {
        let cloud = InMemoryMemoryCloudDatabase()
        let claims = WorkflowClaimManager(cloud: cloud)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        guard case .claimed(let claim) = try await claims.tryClaim(workflowID: "watch", due: now, by: DeviceID("mac"), now: now) else { Issue.record("Claim failed"); return }
        let state = WatchState(cursor: "history-2", handled: [WatchHandled(key: "gmail:1", version: "v1")])
        #expect(try await claims.fetch(workflowID: "watch")?.watchState == nil)
        try await claims.finish(claim, now: now, watchState: state)
        let later = now.addingTimeInterval(300)
        guard case .claimed(let next) = try await claims.tryClaim(workflowID: "watch", due: later, by: DeviceID("iphone"), now: later) else { Issue.record("Next claim failed"); return }
        #expect(next.watchState == state)
    }
}
