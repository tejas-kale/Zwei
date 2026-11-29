import Testing
import ZweiDomain
import ZweiEngine

/// The router on its own: a pure function from tier, failures, action and availability to the next route.
@Suite struct RouterTests {
    static let everything = Router.Availability(privateCloudCompute: true, openRouterModels: ["a/one", "b/two"])

    static func next(
        _ tier: Tier, _ failures: [(ModelID, Router.Failure.Reason)] = [], action: Router.Action = .send,
        availability: Router.Availability = everything, approved: ModelID? = nil
    ) -> Router.Route {
        Router.next(
            Router.Request(
                tier: tier, failures: failures.map { Router.Failure(model: $0.0, reason: $0.1) }, action: action,
                availability: availability, approved: approved))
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

    @Test func p2GoesOnDeviceThenMacThenPCCOnAnyFailure() {
        let withMac = Router.Availability(
            privateCloudCompute: true, macModel: "qwen2.5-14b", openRouterModels: ["a/one", "b/two"])
        #expect(Self.next(.p2, availability: withMac) == .call(.appleOnDevice))
        for reason in [Router.Failure.Reason.contextOverflow, .error, .timedOut] {
            #expect(Self.next(.p2, [(.appleOnDevice, reason)], availability: withMac) == .call(.lmStudio("qwen2.5-14b")))
            #expect(
                Self.next(
                    .p2, [(.appleOnDevice, .contextOverflow), (.lmStudio("qwen2.5-14b"), reason)],
                    availability: withMac) == .call(.applePrivateCloudCompute))
        }
    }

    @Test func p2SkipsMacWhenNotReachable() {
        #expect(Self.next(.p2) == .call(.appleOnDevice))
        for reason in [Router.Failure.Reason.contextOverflow, .error, .timedOut] {
            #expect(Self.next(.p2, [(.appleOnDevice, reason)]) == .call(.applePrivateCloudCompute))
        }
    }

    @Test func p0AndP1NeverRouteToMac() {
        let withMac = Router.Availability(
            privateCloudCompute: true, macModel: "qwen2.5-14b", openRouterModels: ["a/one"])
        for tier in [Tier.p0, .p1] {
            #expect(Self.next(tier, availability: withMac) == .call(.applePrivateCloudCompute))
            #expect(
                Self.next(tier, [(.applePrivateCloudCompute, .error)], availability: withMac)
                    == .call(.openRouter("a/one")))
        }
    }

    @Test func withoutPCCP2TriesMacBeforeAskingForOpenRouter() {
        let macOnly = Router.Availability(
            privateCloudCompute: false, macModel: "qwen2.5-14b", openRouterModels: ["a/one"])
        #expect(Self.next(.p2, [(.appleOnDevice, .error)], availability: macOnly) == .call(.lmStudio("qwen2.5-14b")))
        #expect(
            Self.next(.p2, [(.appleOnDevice, .error), (.lmStudio("qwen2.5-14b"), .timedOut)], availability: macOnly)
                == .requestApproval(.openRouter("a/one")))
    }

    @Test func p2ReachesOpenRouterOnlyThroughAnApprovalOfThatOneModel() {
        let failed: [(ModelID, Router.Failure.Reason)] = [
            (.appleOnDevice, .contextOverflow), (.applePrivateCloudCompute, .error),
        ]
        #expect(Self.next(.p2, failed) == .requestApproval(.openRouter("a/one")))
        #expect(Self.next(.p2, failed, approved: .openRouter("a/one")) == .call(.openRouter("a/one")))
        // Approving one model does not approve another.
        #expect(Self.next(.p2, failed, approved: .openRouter("b/two")) == .requestApproval(.openRouter("a/one")))
        // A rate limit moves on to the next model, which needs its own approval.
        let rateLimited = failed + [(.openRouter("a/one"), .rateLimited)]
        #expect(Self.next(.p2, rateLimited, approved: .openRouter("a/one")) == .requestApproval(.openRouter("b/two")))
        #expect(Self.next(.p2, failed + [(.openRouter("a/one"), .spendingLimit)]) == .stop)
    }

    @Test func withoutPCCP2AsksToUseOpenRouterAfterOnDevice() {
        let noPCC = Router.Availability(privateCloudCompute: false, openRouterModels: ["a/one"])
        #expect(Self.next(.p2, [(.appleOnDevice, .error)], availability: noPCC) == .requestApproval(.openRouter("a/one")))
        let nothing = Router.Availability(privateCloudCompute: false, openRouterModels: [])
        #expect(Self.next(.p2, [(.appleOnDevice, .error)], availability: nothing) == .stop)
    }

    /// A P1 call to OpenRouter that a P2 tool result cut off starts again at P2: on-device first.
    @Test func aCallCutOffWhenTheChatBecameP2MovesOnToOnDevice() {
        #expect(Self.next(.p2, [(.openRouter("a/one"), .tierRose)]) == .call(.appleOnDevice))
    }

    @Test func p2HasNoStrongerModel() {
        #expect(Self.next(.p2, action: .askStronger) == .stop)
    }

    /// Whatever failed before, every call a P2 request routes to is on-device, Mac or PCC: OpenRouter only ever comes
    /// as an approval request.
    @Test func p2NeverCallsOpenRouterUnapproved() {
        let withMac = Router.Availability(
            privateCloudCompute: true, macModel: "qwen2.5-14b", openRouterModels: ["a/one", "b/two"])
        let models: [ModelID] = [
            .appleOnDevice, .lmStudio("qwen2.5-14b"), .applePrivateCloudCompute, .openRouter("a/one"),
            .openRouter("b/two"),
        ]
        let reasons: [Router.Failure.Reason] = [
            .quotaReached, .contextOverflow, .rateLimited, .spendingLimit, .timedOut, .error, .tierRose,
        ]
        var histories: [[(ModelID, Router.Failure.Reason)]] = [[]]
        for _ in 0..<3 {
            histories = histories.flatMap { history in
                [history] + models.flatMap { model in reasons.map { history + [(model, $0)] } }
            }
        }
        for history in histories {
            for action in [Router.Action.send, .askStronger] {
                if case .call(let model) = Self.next(.p2, history, action: action, availability: withMac) {
                    #expect(model.provider != ModelID.openRouterProvider, "\(history)")
                }
            }
        }
    }
}
