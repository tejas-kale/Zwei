import Foundation
import Synchronization
import Testing
import ZweiLocalModel

/// Private on the iPhone (#101): the model downloads only on Wi-Fi, and leaves memory when Zwei goes to the
/// background, coming back on the next Private send.
/// Whether the fake device is on Wi-Fi.
final class WiFi: Sendable {
    private let state = Mutex(false)
    var isOn: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

@MainActor
@Suite struct PrivateOnIPhoneTests {
    let repository = LocalModelRepository(modelID: "org/model", revision: "abc123", approximateBytes: 30)
    let files = ["config.json": "{}", "model.safetensors": "weights weights"]
    var totalBytes: Int64 { Int64(files.values.map(\.utf8.count).reduce(0, +)) }

    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func iPhoneManager(
        _ downloader: FakeDownloader, onWiFi: WiFi? = nil, loader: FakeLoader? = nil
    ) -> LocalModelManager {
        let wifi = onWiFi
        return LocalModelManager(
            repository: repository, folder: folder(), downloader: downloader, safetyMargin: 0,
            freeSpace: { _ in 1_000_000_000 }, loader: loader, requiresWiFi: true,
            isOnWiFi: { wifi?.isOn ?? true }, unloadsInBackground: true)
    }

    @Test func theIPhoneRefusesToDownloadWithoutWiFi() async {
        let downloader = FakeDownloader(files)
        let wifi = WiFi()
        let manager = iPhoneManager(downloader, onWiFi: wifi)

        await manager.download()

        #expect(manager.state == .failed(.wifiRequired))
        #expect(!manager.isModelAvailable)
        #expect(downloader.state.withLock { $0.requests.isEmpty && $0.listings == 0 }, "nothing was fetched")
        #expect(LocalModelFailure.wifiRequired.message.contains("Wi-Fi"))

        // Back on Wi-Fi, Retry downloads.
        wifi.isOn = true
        await manager.download()
        #expect(manager.state == .downloaded(bytes: totalBytes))
    }

    @Test func theIPhonesDownloadNeverFallsBackToMobileData() {
        let wifiOnly = HuggingFaceDownloader.configuration(wifiOnly: true)
        #expect(!wifiOnly.allowsCellularAccess)
        #expect(!wifiOnly.allowsExpensiveNetworkAccess)
        #expect(!wifiOnly.allowsConstrainedNetworkAccess)

        let anyNetwork = HuggingFaceDownloader.configuration(wifiOnly: false)
        #expect(anyNetwork.allowsCellularAccess)
        #expect(anyNetwork.allowsConstrainedNetworkAccess)
    }

    @Test func theMacDownloadsWithoutAskingAboutWiFi() async {
        let manager = LocalModelManager(
            repository: repository, folder: folder(), downloader: FakeDownloader(files), safetyMargin: 0,
            freeSpace: { _ in 1_000_000_000 }, requiresWiFi: false, isOnWiFi: { false })

        await manager.download()

        #expect(manager.state == .downloaded(bytes: totalBytes))
    }

    @Test func backgroundingUnloadsAndTheNextSendReloads() async throws {
        let loader = FakeLoader()
        let manager = iPhoneManager(FakeDownloader(files), loader: loader)
        await manager.download()
        try await manager.load()
        #expect(manager.state == .loaded(bytes: totalBytes))

        await manager.enteredBackground()

        #expect(manager.state == .downloaded(bytes: totalBytes))
        #expect(!loader.isLoaded)
        #expect(manager.isModelAvailable, "Private stays switchable")

        try await manager.prepareForCall()
        #expect(manager.state == .loaded(bytes: totalBytes))
        #expect(loader.loads == 2)
        manager.callFinished()
    }

    @Test func backgroundingDuringAWarmUpLeavesNothingInMemory() async {
        let loader = FakeLoader()
        let manager = iPhoneManager(FakeDownloader(files), loader: loader)
        await manager.download()
        loader.state.withLock { $0.holding = true }
        manager.warmUp()
        #expect(manager.state == .loading(bytes: totalBytes))

        await manager.enteredBackground()
        loader.state.withLock { $0.holding = false }

        await eventually { !loader.isLoaded && loader.loads == 1 }
        #expect(manager.state == .downloaded(bytes: totalBytes))
    }

    @Test func theMacKeepsTheModelLoadedInTheBackground() async throws {
        let loader = FakeLoader()
        let manager = LocalModelManager(
            repository: repository, folder: folder(), downloader: FakeDownloader(files), safetyMargin: 0,
            freeSpace: { _ in 1_000_000_000 }, loader: loader, unloadsInBackground: false)
        await manager.download()
        try await manager.load()

        await manager.enteredBackground()

        #expect(manager.state == .loaded(bytes: totalBytes))
        #expect(loader.isLoaded)
    }
}
