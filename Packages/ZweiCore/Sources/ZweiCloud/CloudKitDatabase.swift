#if canImport(CloudKit)
    import CloudKit
    import Foundation

    /// Zwei's zone (`Chats`) in the user's iCloud private database.
    ///
    /// Plain fields go through `CKRecord`'s subscript, encrypted fields through `CKRecord.encryptedValues`, so content
    /// is end-to-end encrypted with the user's iCloud keys whether or not Advanced Data Protection is on.
    ///
    /// Unverified: nothing here has run against real CloudKit. It needs a signed app with the iCloud entitlement and
    /// container, and a signed-in iCloud account.
    public actor CloudKitDatabase: CloudDatabase {
        public static let zoneName = "Chats"

        private let database: CKDatabase
        private let zoneID: CKRecordZone.ID
        private var zoneReady = false

        /// - Parameter containerIdentifier: For example `iCloud.com.tejaskale.zwei`. The app must be entitled to it;
        ///   CloudKit raises an exception otherwise.
        public init(containerIdentifier: String) {
            database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
            zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        }

        /// Whether an iCloud account is signed in and usable.
        public static func isAccountAvailable(containerIdentifier: String) async -> Bool {
            (try? await CKContainer(identifier: containerIdentifier).accountStatus()) == .available
        }

        public func modify(saving: [CloudRecord], deleting: [CloudRecordID]) async throws {
            try await ensureZone()
            // Last writer wins: one person's devices, and every save carries the whole record.
            for batch in Self.batches(of: saving.map(ckRecord), deleting.map(ckID)) {
                let (saved, deleted) = try await database.modifyRecords(
                    saving: batch.saving, deleting: batch.deleting, savePolicy: .allKeys, atomically: false)
                for result in saved.values { _ = try result.get() }
                for (_, result) in deleted {
                    do { try result.get() } catch let error as CKError where error.code == .unknownItem {}
                }
            }
        }

        public func changes(since token: CloudChangeToken?) async throws -> CloudChanges {
            try await ensureZone()
            var serverToken = try token.flatMap {
                try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0.data)
            }
            var saved: [CloudRecord] = []
            var deleted: [CloudRecordID] = []
            while true {
                let page: (
                    modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, any Error>],
                    deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken, moreComing: Bool
                )
                do {
                    page = try await database.recordZoneChanges(inZoneWith: zoneID, since: serverToken)
                } catch let error as CKError where error.code == .changeTokenExpired {
                    serverToken = nil
                    saved = []
                    deleted = []
                    continue
                } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
                    zoneReady = false
                    throw error
                }
                for result in page.modificationResultsByID.values {
                    if let record = try? result.get().record { saved.append(cloudRecord(record)) }
                }
                deleted += page.deletions.map { CloudRecordID(type: $0.recordType, name: $0.recordID.recordName) }
                serverToken = page.changeToken
                if !page.moreComing { break }
            }
            let data = try serverToken.map { try NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
            return CloudChanges(saved: saved, deleted: deleted, token: CloudChangeToken(data ?? Data()))
        }

        // MARK: Mapping

        private func ckID(_ id: CloudRecordID) -> CKRecord.ID {
            CKRecord.ID(recordName: id.name, zoneID: zoneID)
        }

        private func ckRecord(_ record: CloudRecord) -> CKRecord {
            let ck = CKRecord(recordType: record.id.type, recordID: ckID(record.id))
            for field in PlainField.allCases {
                ck[field.rawValue] = record[plain: field].map(Self.ckValue)
            }
            for field in EncryptedField.allCases {
                ck.encryptedValues[field.rawValue] = record[encrypted: field].map(Self.ckValue)
            }
            return ck
        }

        private func cloudRecord(_ ck: CKRecord) -> CloudRecord {
            var record = CloudRecord(id: CloudRecordID(type: ck.recordType, name: ck.recordID.recordName))
            for field in PlainField.allCases {
                record[plain: field] = Self.cloudValue(ck[field.rawValue])
            }
            for field in EncryptedField.allCases {
                record[encrypted: field] = Self.cloudValue(ck.encryptedValues[field.rawValue])
            }
            return record
        }

        private static func ckValue(_ value: CloudValue) -> any __CKRecordObjCValue {
            switch value {
            case .string(let string): string as NSString
            case .int(let int): NSNumber(value: int)
            case .date(let date): date as NSDate
            }
        }

        private static func cloudValue(_ value: (any __CKRecordObjCValue)?) -> CloudValue? {
            switch value {
            case let string as String: .string(string)
            case let date as Date: .date(date)
            case let number as NSNumber: .int(number.intValue)
            default: nil
            }
        }

        // MARK: Zone

        private func ensureZone() async throws {
            guard !zoneReady else { return }
            let (saved, _) = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
            for result in saved.values { _ = try result.get() }
            zoneReady = true
        }

        /// CloudKit takes at most 400 items per modify request.
        private static func batches(of saving: [CKRecord], _ deleting: [CKRecord.ID])
            -> [(saving: [CKRecord], deleting: [CKRecord.ID])]
        {
            let limit = 400
            var batches: [(saving: [CKRecord], deleting: [CKRecord.ID])] = []
            var index = 0
            while index < saving.count {
                batches.append((Array(saving[index..<min(index + limit, saving.count)]), []))
                index += limit
            }
            index = 0
            while index < deleting.count {
                batches.append(([], Array(deleting[index..<min(index + limit, deleting.count)])))
                index += limit
            }
            return batches
        }
    }
#endif
