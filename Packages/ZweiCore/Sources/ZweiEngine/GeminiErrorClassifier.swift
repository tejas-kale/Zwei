import Foundation

/// How a Gemini provider error should be handled by the Turn runner's retry and Step-up policy.
public enum GeminiErrorKind: Hashable, Sendable {
    /// Transient 429 / rate limit (RPM, TPM or spend-rate burst): retry once with backoff, then Step-up if before
    /// any output or tool call.
    case rateLimited
    /// Hard quota exhaustion, billing stop or HTTP 402 spend cap: do not retry or Step-up; fail with Retry.
    case quotaExhausted
    /// Transient network or server failure (5xx, connection error, timeout): retry once, then Step-up if before
    /// any output or tool call.
    case transient
    /// Permanent client or authentication error (400, 401, 403, invalid API key): fail immediately with Retry.
    case permanent

    /// Whether the Turn runner should automatically retry once before failing or stepping up.
    public var isRetryable: Bool {
        switch self {
        case .rateLimited, .transient: true
        case .quotaExhausted, .permanent: false
        }
    }

    /// Whether the Turn runner may Step-up to the next Brain when this failure occurs before any output or tool call.
    public var allowsStepUp: Bool {
        switch self {
        case .rateLimited, .transient: true
        case .quotaExhausted, .permanent: false
        }
    }
}

/// Classifies Gemini error messages into rate-limit, quota, transient and permanent categories.
public enum GeminiErrorClassifier {
    public static func classify(_ message: String) -> GeminiErrorKind {
        let lower = message.lowercased()

        // 1. Hard quota, billing and spend-cap stops (checked before generic 429/RESOURCE_EXHAUSTED because Gemini
        //    sometimes wraps daily quota or spend-cap stops in a 429 RESOURCE_EXHAUSTED payload).
        let quotaSignals = [
            "402",
            "payment required",
            "spend cap",
            "spending cap",
            "billing",
            "quota_exhausted",
            "quota exceeded",
            "insufficient quota",
            "per day",
            "perday",
            "daily limit",
            "daily quota",
            "monthly quota",
            "free tier",
        ]
        if quotaSignals.contains(where: { lower.contains($0) }) {
            return .quotaExhausted
        }

        // 2. Permanent authentication, permission and bad-request errors.
        let permanentSignals = [
            "401",
            "403",
            "api_key_invalid",
            "api key not valid",
            "invalid api key",
            "unauthenticated",
            "permission_denied",
            "permission denied",
            "invalid_argument",
            "400 bad request",
        ]
        if permanentSignals.contains(where: { lower.contains($0) }) {
            return .permanent
        }

        // 3. Transient 429 / RPM / TPM / spend-rate limits ($10 per 10 minutes).
        let rateLimitSignals = [
            "429",
            "resource_exhausted",
            "rate_limit",
            "rate limit",
            "too many requests",
            "requests per minute",
            "tokens per minute",
            "spend rate",
            "spend-rate",
            "per 10 minutes",
            "rpm",
            "tpm",
        ]
        if rateLimitSignals.contains(where: { lower.contains($0) }) {
            return .rateLimited
        }

        // 4. Everything else (5xx, overloaded, connection errors, timeouts) is treated as transient.
        return .transient
    }
}
