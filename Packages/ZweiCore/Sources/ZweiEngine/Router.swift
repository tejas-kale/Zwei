import Foundation
import ZweiDomain

/// Picks the model for each call of a reply. A pure function of the chat's tier, the calls that failed so far, what
/// the user asked for and approved, and what is available; it touches nothing.
///
/// The engine asks it before a reply's first call and again after each failed call, until it answers
/// ``Route/stop``. When it answers ``Route/requestApproval(_:)``, the engine asks the user and, once they approve,
/// asks again with that model in ``Request/approved``.
///
/// - P0 and P1: Private Cloud Compute, then OpenRouter's models in order. PCC is skipped without its entitlement and
///   when the user asks for a stronger model. On OpenRouter only a rate limit moves on to the next model; a spending
///   limit or any other error ends the reply.
/// - P2: Apple's on-device model, then PCC (with its entitlement), then OpenRouter's models in order, each only
///   behind the user's approval of that one call. Any failure on-device or on PCC moves on; on OpenRouter only a
///   rate limit does. No stronger model.
public enum Router {
    /// What the router decides from.
    public struct Request: Sendable, Hashable {
        /// The chat's tier: the highest of its messages' labels and the tiers of tool results it has seen. It only
        /// rises.
        public var tier: Tier
        /// The calls this reply already made, oldest first, each of which failed.
        public var failures: [Failure]
        public var action: Action
        public var availability: Availability
        /// The model the user approved for the next call, if any. An approval covers that one call: once it is
        /// made, the model is among ``failures`` or the reply has settled.
        public var approved: ModelID?
        /// Optional user-selected preferred model from the composer picker. Placed first when available; P2
        /// privacy gates (such as OpenRouter approval) still apply.
        public var preferredModel: ModelID?

        public init(
            tier: Tier, failures: [Failure] = [], action: Action = .send, availability: Availability,
            approved: ModelID? = nil, preferredModel: ModelID? = nil
        ) {
            self.tier = tier
            self.failures = failures
            self.action = action
            self.availability = availability
            self.approved = approved
            self.preferredModel = preferredModel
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
        /// The downloaded on-device Gemma 4 model (E2B on iOS, E4B on macOS), when ready locally; `nil` otherwise.
        public var localGemmaModel: ModelID?
        /// The Mac's LM Studio model id, when LM Studio is configured and reachable; `nil` otherwise.
        public var macModel: String?
        /// OpenRouter's models, most preferred first (empty without OpenRouter). All run under zero retention.
        public var openRouterModels: [String]
        /// User-configured order of model tiers to try for Private (P2) chats.
        public var p2Order: [P2RouteStep]

        public init(
            privateCloudCompute: Bool, localGemmaModel: ModelID? = nil, macModel: String? = nil,
            openRouterModels: [String], p2Order: [P2RouteStep] = P2RouteStep.defaultOrder
        ) {
            self.privateCloudCompute = privateCloudCompute
            self.localGemmaModel = localGemmaModel
            self.macModel = macModel
            self.openRouterModels = openRouterModels
            self.p2Order = p2Order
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
            /// The prompt and history are bigger than the model's context (on-device: 8K tokens; PCC: 32K).
            case contextOverflow
            /// OpenRouter's 429.
            case rateLimited
            /// OpenRouter's out-of-credits or budget refusal: never retried.
            case spendingLimit
            /// The engine's watchdog gave up on the call.
            case timedOut
            /// Any other provider error.
            case error
            /// A tool result raised the chat's tier during the call, and the engine cut the call off before the
            /// tainted text could reach a model it may not go to (OpenRouter, unapproved, for P2).
            case tierRose
        }
    }

    public enum Route: Sendable, Hashable {
        /// Call this model next.
        case call(ModelID)
        /// The next call would send P2 text to this OpenRouter model: the user must approve that one call first.
        case requestApproval(ModelID)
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
        guard request.action == .send else { return .stop }
        let availability = request.availability
        var order: [ModelID] = []
        let steps = availability.p2Order.isEmpty ? P2RouteStep.defaultOrder : availability.p2Order
        for step in steps {
            switch step {
            case .localGemma:
                if let gemma = availability.localGemmaModel { order.append(gemma) }
            case .appleOnDevice:
                order.append(.appleOnDevice)
            case .macLMStudio:
                if let mac = availability.macModel { order.append(.lmStudio(mac)) }
            case .applePCC:
                if availability.privateCloudCompute { order.append(.applePrivateCloudCompute) }
            case .openRouter:
                order.append(contentsOf: availability.openRouterModels.map(ModelID.openRouter))
            }
        }
        if let preferred = request.preferredModel, let index = order.firstIndex(of: preferred) {
            order.remove(at: index)
            order.insert(preferred, at: 0)
        }
        if let last = request.failures.last {
            // Every failure off OpenRouter moves on; on OpenRouter only a rate limit, or a call cut off when the chat
            // became P2, does.
            let movesOn =
                last.model.provider != ModelID.openRouterProvider || last.reason == .rateLimited
                || last.reason == .tierRose
            guard movesOn else { return .stop }
        }
        let tried = Set(request.failures.map(\.model))
        guard let next = order.first(where: { !tried.contains($0) }) else { return .stop }
        guard next.provider == ModelID.openRouterProvider else { return .call(next) }
        return request.approved == next ? .call(next) : .requestApproval(next)
    }

    private static func nextForP0OrP1(_ request: Request) -> Route {
        let openRouter = request.availability.openRouterModels.map(ModelID.openRouter)
        let usePCC = request.availability.privateCloudCompute && request.action == .send
        var order = (usePCC ? [ModelID.applePrivateCloudCompute] : []) + openRouter
        if let preferred = request.preferredModel, request.action == .send {
            let available: Bool =
                switch preferred {
                case .appleOnDevice: true
                case .applePrivateCloudCompute: request.availability.privateCloudCompute
                default:
                    if preferred.provider == ModelID.localProvider {
                        request.availability.localGemmaModel == preferred
                    } else if preferred.provider == ModelID.lmStudioProvider {
                        request.availability.macModel == preferred.model
                    } else if preferred.provider == ModelID.openRouterProvider {
                        request.availability.openRouterModels.contains(preferred.model)
                    } else {
                        false
                    }
                }
            if available {
                order.removeAll { $0 == preferred }
                order.insert(preferred, at: 0)
            }
        }
        guard let last = request.failures.last else { return order.first.map(Route.call) ?? .stop }
        // A PCC or local failure escalates to the next model; on OpenRouter only a rate limit moves on.
        let movesOn = last.model.provider != ModelID.openRouterProvider || last.reason == .rateLimited
        guard movesOn else { return .stop }
        let tried = Set(request.failures.map(\.model))
        return order.first { !tried.contains($0) }.map(Route.call) ?? .stop
    }
}
