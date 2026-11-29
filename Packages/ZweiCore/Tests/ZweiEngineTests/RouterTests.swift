import Testing
import ZweiDomain
import ZweiEngine

/// The router on its own: a pure function from tier, failures, action and availability to the next route.
@Suite struct RouterTests {
    static let everything = Router.Availability(privateCloudCompute: true, openRouterModels: ["a/one", "b/two"])

    static func next(
        _ tier: Tier, _ failures: [(ModelID, Router.Failure.Reason)] = [], action: Router.Action = .send,
        availability: Router.Availability = everything
    ) -> Router.Route {
        Router.next(
            Router.Request(
                tier: tier, failures: failures.map { Router.Failure(model: $0.0, reason: $0.1) }, action: action,
                availability: availability))
    }

    @Test func p0AndP1TryPCCThenEachOpenRouterModelOnRateLimits() {
        for tier in [Tier.p0, .p1] {
            #expect(Self.next(tier) == .call(.applePrivateCloudCompute))
            #expect(Self.next(tier, [(.applePrivateCloudCompute, .quotaReached)]) == .call(.openRouter("a/one")))
            #expect(
                Self.next(tier, [(.applePrivateCloudCompute, .contextOverflow), (.openRouter("a/one"), .rateLimited)])
                    == .call(.openRouter("b/two")))
            #expect(
                Self.next(
                    tier,
                    [(.applePrivateCloudCompute, .error), (.openRouter("a/one"), .rateLimited),
                        (.openRouter("b/two"), .rateLimited)]) == .stop)
        }
    }

    @Test(arguments: [Router.Failure.Reason.spendingLimit, .error, .timedOut])
    func anOpenRouterFailureOtherThanARateLimitStops(_ reason: Router.Failure.Reason) {
        #expect(Self.next(.p1, [(.applePrivateCloudCompute, .error), (.openRouter("a/one"), reason)]) == .stop)
    }

    @Test func askingStrongerSkipsPCC() {
        #expect(Self.next(.p1, action: .askStronger) == .call(.openRouter("a/one")))
    }

    @Test func withoutTheEntitlementP1StartsOnOpenRouter() {
        let noPCC = Router.Availability(privateCloudCompute: false, openRouterModels: ["a/one"])
        #expect(Self.next(.p1, availability: noPCC) == .call(.openRouter("a/one")))
        #expect(
            Self.next(.p1, availability: Router.Availability(privateCloudCompute: false, openRouterModels: [])) == .stop)
    }

    @Test func p2StaysOnDeviceAndNeverReachesOpenRouter() {
        #expect(Self.next(.p2) == .call(.appleOnDevice))
        #expect(Self.next(.p2, [(.appleOnDevice, .contextOverflow)]) == .stop)
        #expect(Self.next(.p2, action: .askStronger) == .stop)
    }
}
