import Foundation
import ZweiDomain

/// Picks the model for each call of a reply. A pure function of the chat's tier, the calls that failed so far, what
/// the user asked for and what is available; it touches nothing.
///
/// The engine asks it before a reply's first call and again after each failed call, until it answers
/// ``Route/stop``.
///
/// - P0 and P1: Private Cloud Compute, then OpenRouter's models in order. PCC is skipped without its entitlement and
///   when the user asks for a stronger model. On OpenRouter only a rate limit moves on to the next model; a spending
///   limit or any other error ends the reply.
/// - P2: Apple's on-device model only, for now; no stronger model.
///
/// Later routing (P2's Mac and PCC steps, approval before OpenRouter) adds cases to ``Route``, ``Availability`` and
/// the P2 branch; the shape of the function stays.
public enum Router {
    /// What the router decides from.
    public struct Request: Sendable, Hashable {
        /// The chat's tier: the prompt's label for now, the chat's taint once taint exists.
        public var tier: Tier
        /// The calls this reply already made, oldest first, each of which failed.
        public var failures: [Failure]
        public var action: Action
        public var availability: Availability

        public init(tier: Tier, failures: [Failure] = [], action: Action = .send, availability: Availability) {
            self.tier = tier
            self.failures = failures
            self.action = action
            self.availability = availability
        }
    }

    /// What the user did to start the reply.
    public enum Action: Sendable, Hashable {
        /// Sent a message, or retried a reply: the default route.
        case send
        /// Tapped "ask a stronger model" on an answer.
        case askStronger
    }

    /// The models the router may choose from.
    public struct Availability: Sendable, Hashable {
        /// Whether the app holds Apple's Private Cloud Compute entitlement.
        public var privateCloudCompute: Bool
        /// OpenRouter's models, most preferred first (empty without OpenRouter). All run under zero retention.
        public var openRouterModels: [String]

        public init(privateCloudCompute: Bool, openRouterModels: [String]) {
            self.privateCloudCompute = privateCloudCompute
            self.openRouterModels = openRouterModels
        }
    }

    /// A call that failed, and how.
    public struct Failure: Sendable, Hashable {
        public var model: ModelID
        public var reason: Reason

        public init(model: ModelID, reason: Reason) {
            self.model = model
            self.reason = reason
        }

        public enum Reason: Sendable, Hashable {
            /// PCC's daily quota is used up.
            case quotaReached
            /// The prompt and history are bigger than the model's context (PCC: 32K tokens).
            case contextOverflow
            /// OpenRouter's 429.
            case rateLimited
            /// OpenRouter's out-of-credits or budget refusal: never retried.
            case spendingLimit
            /// The engine's watchdog gave up on the call.
            case timedOut
            /// Any other provider error.
            case error
        }
    }

    public enum Route: Sendable, Hashable {
        /// Call this model next.
        case call(ModelID)
        /// No further call: the reply settles with the last failure, or as having no model when nothing was called.
        case stop
    }

    public static func next(_ request: Request) -> Route {
        switch request.tier {
        case .p0, .p1: return nextForP0OrP1(request)
        case .p2: return nextForP2(request)
        }
    }

    private static func nextForP2(_ request: Request) -> Route {
        // A stronger model for P2 needs the user's approval of that one call, which does not exist yet.
        guard request.action == .send, request.failures.isEmpty else { return .stop }
        return .call(.appleOnDevice)
    }

    private static func nextForP0OrP1(_ request: Request) -> Route {
        let openRouter = request.availability.openRouterModels.map(ModelID.openRouter)
        let usePCC = request.availability.privateCloudCompute && request.action == .send
        let order = (usePCC ? [ModelID.applePrivateCloudCompute] : []) + openRouter
        guard let last = request.failures.last else { return order.first.map(Route.call) ?? .stop }
        // A PCC failure of any kind escalates to OpenRouter; on OpenRouter only a rate limit moves on.
        let movesOn = last.model == .applePrivateCloudCompute || last.reason == .rateLimited
        guard movesOn else { return .stop }
        let tried = Set(request.failures.map(\.model))
        return order.first { !tried.contains($0) }.map(Route.call) ?? .stop
    }
}
