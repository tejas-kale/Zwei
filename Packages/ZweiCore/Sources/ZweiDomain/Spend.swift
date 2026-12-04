import Foundation

/// High-level Spend categories shown on Settings → Spend.
public enum SpendCategory: String, Hashable, Codable, Sendable, CaseIterable {
    case chat
    case workflows
    case writer
    case routing

    public var displayName: String {
        switch self {
        case .chat: "Chat"
        case .workflows: "Workflows"
        case .writer: "Writer"
        case .routing: "Routing"
        }
    }
}

/// Model buckets for monthly totals kept forever in Activity storage.
public enum ModelBucket: String, Hashable, Codable, Sendable, CaseIterable {
    case lite
    case hydrogen
    case neon
    case routing
    /// The on-device Private Brain: its tokens are kept like any Brain's, always at zero cost.
    case `private`

    public init?(brain: Brain) {
        switch brain {
        case .lite: self = .lite
        case .hydrogen: self = .hydrogen
        case .neon: self = .neon
        case .private: self = .private
        }
    }

    public var brain: Brain? {
        switch self {
        case .lite: .lite
        case .hydrogen: .hydrogen
        case .neon: .neon
        case .routing: nil
        case .private: .private
        }
    }

    public var displayName: String {
        switch self {
        case .lite: Brain.lite.displayName
        case .hydrogen: Brain.hydrogen.displayName
        case .neon: Brain.neon.displayName
        case .routing: "Routing"
        case .private: Brain.private.displayName
        }
    }
}

/// A calendar year and month (`YYYY-MM`), used for monthly Spend summaries and permanent monthly totals.
public struct YearMonth: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    public let year: Int
    public let month: Int

    public init(year: Int, month: Int) {
        self.year = year
        self.month = min(12, max(1, month))
    }

    public init?(key: String) {
        let parts = key.split(separator: "-")
        guard parts.count == 2, let year = Int(parts[0]), let month = Int(parts[1]), (1...12).contains(month) else {
            return nil
        }
        self.year = year
        self.month = month
    }

    public static func from(_ date: Date, calendar: Calendar = .current) -> YearMonth {
        let comps = calendar.dateComponents([.year, .month], from: date)
        return YearMonth(year: comps.year ?? 2026, month: comps.month ?? 1)
    }

    /// Canonical string key, for example `"2026-12"`.
    public var key: String { String(format: "%04d-%02d", year, month) }

    public var description: String { key }

    public static func < (lhs: YearMonth, rhs: YearMonth) -> Bool {
        (lhs.year, lhs.month) < (rhs.year, rhs.month)
    }
}

/// Published list prices (USD per 1,000,000 tokens) used to estimate Gemini Spend.
///
/// Spend is always an estimate: AI Studio provides no billing API to an API key.
public enum GeminiPricing {
    /// List price rates in USD per 1,000,000 tokens.
    public struct Rates: Hashable, Sendable {
        public let inputPerMillionUSD: Double
        public let cachedInputPerMillionUSD: Double
        public let outputPerMillionUSD: Double

        public init(inputPerMillionUSD: Double, cachedInputPerMillionUSD: Double, outputPerMillionUSD: Double) {
            self.inputPerMillionUSD = inputPerMillionUSD
            self.cachedInputPerMillionUSD = cachedInputPerMillionUSD
            self.outputPerMillionUSD = outputPerMillionUSD
        }

        /// Estimated cost in USD for the given token counts (`input` = non-cached input tokens).
        public func estimateUSD(inputTokens: Int, outputTokens: Int, cachedTokens: Int = 0) -> Double {
            let inputCost = Double(max(0, inputTokens)) * inputPerMillionUSD / 1_000_000.0
            let cachedCost = Double(max(0, cachedTokens)) * cachedInputPerMillionUSD / 1_000_000.0
            let outputCost = Double(max(0, outputTokens)) * outputPerMillionUSD / 1_000_000.0
            return inputCost + cachedCost + outputCost
        }
    }

    /// List price rates for each Brain.
    public static func rates(for brain: Brain) -> Rates {
        switch brain {
        case .lite:
            Rates(inputPerMillionUSD: 0.10, cachedInputPerMillionUSD: 0.025, outputPerMillionUSD: 0.40)
        case .hydrogen:
            Rates(inputPerMillionUSD: 0.50, cachedInputPerMillionUSD: 0.125, outputPerMillionUSD: 3.00)
        case .neon:
            Rates(inputPerMillionUSD: 1.25, cachedInputPerMillionUSD: 0.3125, outputPerMillionUSD: 10.00)
        case .private:
            Rates(inputPerMillionUSD: 0, cachedInputPerMillionUSD: 0, outputPerMillionUSD: 0)
        }
    }

    /// List price rates for Decision-1 Routing calls.
    public static let routingRates = Rates(
        inputPerMillionUSD: 0.10, cachedInputPerMillionUSD: 0.025, outputPerMillionUSD: 0.40)

    /// Estimated cost in USD for one Gemini Brain call (tokens × list prices).
    public static func estimateCostUSD(
        brain: Brain, inputTokens: Int, outputTokens: Int, cachedTokens: Int = 0
    ) -> Double {
        rates(for: brain).estimateUSD(inputTokens: inputTokens, outputTokens: outputTokens, cachedTokens: cachedTokens)
    }

    /// Estimated cost in USD for one Decision-1 Routing call.
    public static func estimateRoutingCostUSD(
        inputTokens: Int, outputTokens: Int, cachedTokens: Int = 0
    ) -> Double {
        routingRates.estimateUSD(inputTokens: inputTokens, outputTokens: outputTokens, cachedTokens: cachedTokens)
    }
}

/// Permanent monthly per-Brain total kept forever even after individual Calls are pruned at 90 days.
public struct MonthlyBrainTotal: Hashable, Codable, Sendable, Identifiable {
    public let month: YearMonth
    public let bucket: ModelBucket
    public var callCount: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedTokens: Int
    public var estimatedCostUSD: Double

    public var id: String { "\(month.key)/\(bucket.rawValue)" }

    public init(
        month: YearMonth,
        bucket: ModelBucket,
        callCount: Int,
        inputTokens: Int,
        outputTokens: Int,
        cachedTokens: Int,
        estimatedCostUSD: Double
    ) {
        self.month = month
        self.bucket = bucket
        self.callCount = callCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.estimatedCostUSD = estimatedCostUSD
    }
}

/// One month's estimated Spend against the user's Budget, split by category and by Brain.
public struct SpendSummary: Hashable, Sendable {
    /// Fraction of the monthly Budget at which Zwei makes one warning Post (80%).
    public static let warningThreshold: Double = 0.80

    public let month: YearMonth
    public let budgetUSD: Double?
    public let totalEstimatedUSD: Double
    public let byCategory: [SpendCategory: Double]
    public let byBrain: [Brain: Double]
    /// The Private Brain's tokens (input, cached input and output) this month: its cost is always zero, so Spend
    /// shows the work it took off Gemini in tokens instead.
    public let privateTokens: Int
    public let routingEstimatedUSD: Double

    public init(
        month: YearMonth,
        budgetUSD: Double?,
        totalEstimatedUSD: Double,
        byCategory: [SpendCategory: Double],
        byBrain: [Brain: Double],
        privateTokens: Int = 0,
        routingEstimatedUSD: Double
    ) {
        self.month = month
        self.budgetUSD = budgetUSD
        self.totalEstimatedUSD = totalEstimatedUSD
        self.byCategory = byCategory
        self.byBrain = byBrain
        self.privateTokens = privateTokens
        self.routingEstimatedUSD = routingEstimatedUSD
    }

    /// Fraction of the monthly Budget used (`nil` if no positive Budget is configured).
    public var fractionOfBudget: Double? {
        guard let budgetUSD, budgetUSD > 0 else { return nil }
        return totalEstimatedUSD / budgetUSD
    }

    /// True once estimated Spend has reached or passed 80% of the Budget.
    public var isAtOrAboveWarningThreshold: Bool {
        guard let fraction = fractionOfBudget else { return false }
        return fraction >= Self.warningThreshold
    }
}

/// Currency formatting for Spend. The containing view labels the values as estimates once.
public enum SpendFormatter {
    /// Formats an estimated USD amount without repeating the view's estimate label.
    public static func estimatedUSD(_ amount: Double) -> String {
        if amount <= 0 {
            return "$0.00"
        }
        if amount < 0.0001 {
            return "<$0.0001"
        }
        if amount < 0.01 {
            return String(format: "$%.4f", amount)
        }
        return String(format: "$%.2f", amount)
    }

    /// Formats a Budget amount in USD (for example `"$50.00"`).
    public static func budgetUSD(_ amount: Double) -> String {
        String(format: "$%.2f", max(0, amount))
    }
}
