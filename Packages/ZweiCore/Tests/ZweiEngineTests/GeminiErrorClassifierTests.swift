import Testing
import ZweiEngine

@Suite struct GeminiErrorClassifierTests {
    @Test func classifies429AndResourceExhaustedAsRateLimited() {
        #expect(GeminiErrorClassifier.classify("HTTP 429: RESOURCE_EXHAUSTED") == .rateLimited)
        #expect(GeminiErrorClassifier.classify("Too Many Requests (RPM limit)") == .rateLimited)
        #expect(GeminiErrorClassifier.classify("Rate limit reached: test") == .rateLimited)
        #expect(GeminiErrorClassifier.classify("RATE_LIMIT_EXCEEDED: tokens per minute") == .rateLimited)
        #expect(GeminiErrorKind.rateLimited.isRetryable)
        #expect(GeminiErrorKind.rateLimited.allowsStepUp)
    }

    @Test func classifies402AndQuotaExhaustionAsQuotaExhausted() {
        #expect(GeminiErrorClassifier.classify("HTTP 402 Payment Required") == .quotaExhausted)
        #expect(
            GeminiErrorClassifier.classify(
                "429 RESOURCE_EXHAUSTED: Quota exceeded for quota metric 'GenerateRequestsPerDayPerProjectPerModel'"
            ) == .quotaExhausted)
        #expect(GeminiErrorClassifier.classify("Monthly spend cap reached") == .quotaExhausted)
        #expect(GeminiErrorClassifier.classify("BILLING_DISABLED for this project") == .quotaExhausted)
        #expect(GeminiErrorClassifier.classify("Daily quota limit reached") == .quotaExhausted)
        #expect(!GeminiErrorKind.quotaExhausted.isRetryable)
        #expect(!GeminiErrorKind.quotaExhausted.allowsStepUp)
    }

    @Test func classifiesAuthAndBadRequestAsPermanent() {
        #expect(GeminiErrorClassifier.classify("HTTP 401 UNAUTHENTICATED") == .permanent)
        #expect(GeminiErrorClassifier.classify("HTTP 403 PERMISSION_DENIED") == .permanent)
        #expect(GeminiErrorClassifier.classify("API_KEY_INVALID: API key not valid") == .permanent)
        #expect(GeminiErrorClassifier.classify("INVALID_ARGUMENT: malformed request") == .permanent)
        #expect(!GeminiErrorKind.permanent.isRetryable)
        #expect(!GeminiErrorKind.permanent.allowsStepUp)
    }

    @Test func classifiesServerAndNetworkErrorsAsTransient() {
        #expect(GeminiErrorClassifier.classify("HTTP 503 Service Unavailable") == .transient)
        #expect(GeminiErrorClassifier.classify("HTTP 500 Internal Server Error") == .transient)
        #expect(GeminiErrorClassifier.classify("Connection refused") == .transient)
        #expect(GeminiErrorKind.transient.isRetryable)
        #expect(GeminiErrorKind.transient.allowsStepUp)
    }
}
