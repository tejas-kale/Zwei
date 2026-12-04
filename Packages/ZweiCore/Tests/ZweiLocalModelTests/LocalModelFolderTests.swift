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

    private func touch(_ names: [String], in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in names { try Data("x".utf8).write(to: folder.appendingPathComponent(name)) }
    }

    @Test func folderSitsUnderApplicationSupportNamedForTheModel() throws {
        let root = try temporaryRoot()
        let folder = LocalModelFolder(applicationSupport: root, modelID: "mlx-community/Qwen3.5-35B-A3B-OptiQ-4bit")

        #expect(folder.url.path == root.appendingPathComponent("Zwei/LocalModels/mlx-community--Qwen3.5-35B-A3B-OptiQ-4bit").path)
        #expect(LocalModelFolder(applicationSupport: root).url.lastPathComponent == Brain.private.modelID
            .replacingOccurrences(of: "/", with: "--"))
    }

    @Test func modelIsInstalledOnlyWhenConfigTokenizerAndWeightsArePresent() throws {
        let root = try temporaryRoot()
        let folder = LocalModelFolder(applicationSupport: root, modelID: "org/model")
        #expect(!folder.isInstalled)

        try touch(["config.json", "tokenizer.json"], in: folder.url)
        #expect(!folder.isInstalled, "no weights yet")

        try touch(["model-00001-of-00002.safetensors"], in: folder.url)
        #expect(folder.isInstalled)
    }
}
