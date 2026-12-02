import Foundation

/// Where Core sits in each Turn's working context ("Memory in prompt" setting, §3.8).
public enum CorePlacement: String, Hashable, Codable, Sendable, CaseIterable {
    /// Core sits in the appended "memory updated" entry (B, default). Keeps Gemini's implicit-cache prefix stable.
    case memoryUpdatedEntry = "memoryUpdatedEntry"
    /// Core sits in the system text (A). Loses Gemini's implicit cache after each Writer run.
    case systemText = "systemText"

    /// Default placement: B (Core in the "memory updated" entry), keeping the cache warm.
    public static let `default`: CorePlacement = .memoryUpdatedEntry

    /// Label shown in Settings → "Memory in prompt".
    public var displayName: String {
        switch self {
        case .memoryUpdatedEntry: "Memory updated entry (B)"
        case .systemText: "System text (A)"
        }
    }

    /// Compact label shown in the Brain dot pop-up.
    public var shortLabel: String {
        switch self {
        case .memoryUpdatedEntry: "Entry (B)"
        case .systemText: "System (A)"
        }
    }
}
