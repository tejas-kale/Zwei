import Foundation
import ZweiLocalMLX
import ZweiLocalModel

/// This device's Private model: MLX on the weights ``LocalModelManager`` downloads into ``LocalModelFolder``. Kept out of `AppModel` so the
/// app-model tests compile without MLX.
enum LocalModelSetup {
    /// The runtime for this device, or `nil` when there is no Application Support folder. The weights load on the
    /// first Private send and stay loaded (lifecycle comes with #98).
    static func runtime() -> (any LocalModelRuntime)? {
        guard let folder = try? LocalModelFolder.standard() else { return nil }
        #if os(macOS)
            // The Mac's model reasons before answering; the iPhone's answers straight away.
            return MLXLocalModelRuntime(folder: folder.url, thinking: true)
        #else
            return MLXLocalModelRuntime(folder: folder.url, thinking: false)
        #endif
    }
}
