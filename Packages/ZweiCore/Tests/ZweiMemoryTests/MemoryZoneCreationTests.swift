#if canImport(CloudKit)
    import CloudKit
    import Foundation
    import Testing
    @testable import ZweiMemory

    /// A save into a Memory zone that does not exist yet must create the zone and save again, however CloudKit
    /// reports the missing zone.
    @Suite struct MemoryZoneCreationTests {
        actor Calls {
            var saves = 0
            var zonesCreated = 0
            func save() { saves += 1 }
            func createZone() { zonesCreated += 1 }
        }

        static let saved = MemoryCloudRecord(recordType: "ProposalClaim", id: "proposal-claim-x", changeTag: "v1")

        static let partialZoneNotFound = CKError(
            .partialFailure,
            userInfo: [CKPartialErrorsByItemIDKey: [
                CKRecord.ID(recordName: "proposal-claim-x"): CKError(.zoneNotFound),
            ]])

        @Test(arguments: [CKError(.zoneNotFound), partialZoneNotFound])
        func missingZoneIsCreatedAndSaveRetried(firstFailure: CKError) async throws {
            let calls = Calls()
            let result = try await CloudKitMemoryDatabase.saveCreatingZoneIfMissing(
                save: {
                    await calls.save()
                    if await calls.zonesCreated == 0 { throw firstFailure }
                    return Self.saved
                },
                ensureZone: { await calls.createZone() })
            #expect(result == Self.saved)
            #expect(await calls.zonesCreated == 1)
            #expect(await calls.saves == 2)
        }

        @Test func otherFailuresAreMappedWithoutCreatingTheZone() async {
            let calls = Calls()
            await #expect(throws: MemoryCloudError.self) {
                _ = try await CloudKitMemoryDatabase.saveCreatingZoneIfMissing(
                    save: { throw CKError(.networkUnavailable) },
                    ensureZone: { await calls.createZone() })
            }
            #expect(await calls.zonesCreated == 0)
        }
    }
#endif
