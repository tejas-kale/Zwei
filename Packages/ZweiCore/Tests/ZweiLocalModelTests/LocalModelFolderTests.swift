import Foundation
import Testing
import ZweiDomain
import ZweiLocalModel

@Suite struct LocalModelFolderTests {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func folderSitsUnderApplicationSupportNamedForTheModel() throws {
        let root = try temporaryRoot()
        let folder = LocalModelFolder(applicationSupport: root, modelID: "mlx-community/Qwen3.5-35B-A3B-OptiQ-4bit")

        #expect(folder.url.path == root.appendingPathComponent("Zwei/LocalModels/mlx-community--Qwen3.5-35B-A3B-OptiQ-4bit").path)
        #expect(LocalModelFolder(applicationSupport: root).url.lastPathComponent == Brain.private.modelID
            .replacingOccurrences(of: "/", with: "--"))
    }

    @Test func eachDeviceDownloadsItsOwnPrivateModelPinnedToACommit() {
        #expect(LocalModelRepository.macOS.modelID == Brain.macOSPrivateModelID)
        #expect(LocalModelRepository.iOS.modelID == Brain.iOSPrivateModelID)
        #expect(LocalModelRepository.private.modelID == Brain.private.modelID)
        #expect(LocalModelRepository.macOS.revision.count == 40)
        #expect(LocalModelRepository.iOS.revision.count == 40)
    }
}
