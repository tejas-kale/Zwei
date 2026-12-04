import Foundation
import ZweiConnectors
import ZweiDomain
import ZweiLocalMLX
import ZweiLocalModel

/// This device's Private model: MLX on the weights ``LocalModelManager`` downloads into ``LocalModelFolder``, loaded
/// and unloaded by the manager. Kept out of `AppModel` so the app-model tests compile without MLX.
enum LocalModelSetup {
    static let huggingFaceTokenStore = KeychainStringStore(
        service: "com.tejaskale.zwei.huggingface", account: "user-access-token")

    /// The runtime Private Turns use (each call waits for the manager to load the model) and the manager that
    /// downloads, loads and unloads it; `nil` when there is no Application Support folder.
    @MainActor
    static func make() -> (runtime: any LocalModelRuntime, manager: LocalModelManager)? {
        guard let folder = try? LocalModelFolder.standard() else { return nil }
        // The Mac's model reasons before answering; the iPhone's answers straight away.
        let mlx = MLXLocalModelRuntime(folder: folder.url, thinking: PrivateModelProfile.thisDevice.thinks)
        let downloader = HuggingFaceDownloader.standard(token: { try? await huggingFaceTokenStore.load() })
        guard let manager = try? LocalModelManager.standard(downloader: downloader, loader: mlx) else { return nil }
        return (manager.runtime(mlx), manager)
    }
}
