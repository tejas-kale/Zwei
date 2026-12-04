import Foundation
import ZweiDomain

/// Where this device keeps the Private model's weights: `Zwei/LocalModels/<org>--<repo>` under Application Support
/// (inside the app's container when sandboxed). ``LocalModelManager`` downloads into it from Settings and keeps it
/// out of backups; the runtime loads from it.
public struct LocalModelFolder: Sendable, Hashable {
    public let url: URL
    public let modelID: String

    /// - Parameters:
    ///   - applicationSupport: The Application Support directory (the user's, or the app container's).
    ///   - modelID: The Hugging Face repository id; this device's Private model by default.
    public init(applicationSupport: URL, modelID: String = Brain.private.modelID) {
        self.modelID = modelID
        url = applicationSupport
            .appendingPathComponent("Zwei", isDirectory: true)
            .appendingPathComponent("LocalModels", isDirectory: true)
            .appendingPathComponent(modelID.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
    }

    /// This device's folder for its Private model.
    public static func standard() throws -> LocalModelFolder {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return LocalModelFolder(applicationSupport: support)
    }
}
