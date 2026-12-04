import Foundation
import ZweiConnectors
import ZweiDomain
import ZweiMemory
import ZweiSource

extension TurnRunner {
    /// Finds the newest open Proposal in Source, if any.
    func latestOpenProposal() -> SourceEntry? {
        guard let entries = try? source.newest(200) else { return nil }
        return ChatTimeline(entries).latestOpenProposal
    }

    /// Confirms an open Proposal:
    /// 1. Claims it through CloudKit (`.ifServerRecordUnchanged`) so only the first device runs its Writes.
    /// 2. Re-reads every target and makes a fresh Proposal if any target changed (zero Writes executed).
    /// 3. Appends `proposalConfirm`, runs all Writes, and appends a short `writeResult` entry with links and Undo.
    @discardableResult
    public func confirmProposal(_ proposalID: EntryID) async throws -> ProposalConfirmOutcome {
        guard let proposalEntry = try source.entry(proposalID),
            proposalEntry.kind == .proposal,
            let payload = proposalEntry.proposal
        else {
            throw WriteError.proposalNotFound
        }
        guard let registry = configuration.writeRegistry else {
            throw WriteError.noWriteRegistry
        }

        let currentTimeline = ChatTimeline((try? source.newest(200)) ?? [])
        let state = currentTimeline.proposalState(for: proposalID)
        switch state {
        case .open:
            break
        case .confirmed(let by, _):
            return .alreadyClaimed(by: by)
        case .completed(let resultEntry):
            return .completed(resultEntry)
        case .completedElsewhere(let device):
            return .completedElsewhere(by: device)
        case .partiallyFailed(let resultEntry):
            return .partiallyFailed(resultEntry)
        case .failed(let resultEntry):
            return .failed(resultEntry)
        case .cancelled, .superseded:
            throw WriteError.proposalNotOpen
        }

        let now = configuration.clock()

        // 1. Claim through CloudKit so the first device wins.
        var activeClaim: ProposalClaim?
        if let claimManager = proposalClaimManager {
            switch try await claimManager.tryClaim(proposalID: proposalID, by: source.device, at: now) {
            case .claimed(let claim):
                activeClaim = claim
            case .alreadyClaimed(let holder, let status):
                return status == "done" ? .completedElsewhere(by: holder) : .alreadyClaimed(by: holder)
            }
        }

        // 2. Re-read every target before executing any Write (all or nothing).
        if let freshProposal = try await makeFreshProposalIfTargetsChanged(
            proposalID: proposalID,
            payload: payload,
            registry: registry
        ) {
            if let claimManager = proposalClaimManager, let activeClaim {
                _ = try? await claimManager.updateStatus(activeClaim, status: "superseded")
            }
            return .targetChanged(freshProposal: freshProposal)
        }

        // 3. Record Confirm in Source, then execute all Writes.
        _ = try append(NewEntry(kind: .proposalConfirm, target: proposalID, text: "Confirmed"))

        var results: [WriteExecutionResult] = []
        results.reserveCapacity(payload.writes.count)
        for write in payload.writes {
            let outcome = await registry.execute(write, now: now)
            results.append(outcome)
        }

        let resultPayload = WriteResultPayload(proposalID: proposalID, results: results)
        let resultEntry = try append(
            NewEntry(
                kind: .writeResult,
                target: proposalID,
                text: Self.summarizeWriteResults(results),
                writeResult: resultPayload
            ))

        if let claimManager = proposalClaimManager, let activeClaim {
            let finalStatus = resultPayload.allSucceeded ? "done" : "partiallyFailed"
            _ = try? await claimManager.updateStatus(activeClaim, status: finalStatus)
        }

        if resultPayload.allSucceeded {
            return .completed(resultEntry)
        } else if resultPayload.hasPartialFailure {
            return .partiallyFailed(resultEntry)
        } else {
            return .failed(resultEntry)
        }
    }

    /// Retries only the Writes that failed in a partially or fully failed Proposal.
    @discardableResult
    public func retryProposal(_ proposalID: EntryID) async throws -> ProposalConfirmOutcome {
        guard let proposalEntry = try source.entry(proposalID),
            proposalEntry.kind == .proposal,
            let payload = proposalEntry.proposal
        else {
            throw WriteError.proposalNotFound
        }
        guard let registry = configuration.writeRegistry else {
            throw WriteError.noWriteRegistry
        }

        let targeting = try source.entries(targeting: proposalID)
        guard let latestResultEntry = targeting.last(where: { $0.kind == .writeResult }),
            let latestResult = latestResultEntry.writeResult,
            !latestResult.allSucceeded
        else {
            throw WriteError.nothingToRetry
        }

        let succeededByID = Dictionary(
            uniqueKeysWithValues: latestResult.results.filter(\.succeeded).map { ($0.id, $0) })
        let remainingWrites = payload.writes.filter { succeededByID[$0.id] == nil }
        guard !remainingWrites.isEmpty else {
            throw WriteError.nothingToRetry
        }

        let now = configuration.clock()

        var activeClaim: ProposalClaim?
        if let claimManager = proposalClaimManager {
            switch try await claimManager.tryClaim(
                proposalID: proposalID, by: source.device, at: now, allowRetryOnPartialFailure: true)
            {
            case .claimed(let claim):
                activeClaim = claim
            case .alreadyClaimed(let holder, let status):
                return status == "done" ? .completedElsewhere(by: holder) : .alreadyClaimed(by: holder)
            }
        }

        // Re-read targets for the remaining writes.
        let remainingPayload = ProposalPayload(writes: remainingWrites, supersedes: proposalID, turnID: payload.turnID)
        if let freshProposal = try await makeFreshProposalIfTargetsChanged(
            proposalID: proposalID,
            payload: remainingPayload,
            registry: registry
        ) {
            if let claimManager = proposalClaimManager, let activeClaim {
                _ = try? await claimManager.updateStatus(activeClaim, status: "superseded")
            }
            return .targetChanged(freshProposal: freshProposal)
        }

        var mergedResults: [WriteExecutionResult] = []
        mergedResults.reserveCapacity(payload.writes.count)
        for write in payload.writes {
            if let prior = succeededByID[write.id] {
                mergedResults.append(prior)
            } else {
                let outcome = await registry.execute(write, now: now)
                mergedResults.append(outcome)
            }
        }

        let mergedPayload = WriteResultPayload(proposalID: proposalID, results: mergedResults)
        let resultEntry = try append(
            NewEntry(
                kind: .writeResult,
                target: proposalID,
                text: Self.summarizeWriteResults(mergedResults),
                writeResult: mergedPayload
            ))

        if let claimManager = proposalClaimManager, let activeClaim {
            let finalStatus = mergedPayload.allSucceeded ? "done" : "partiallyFailed"
            _ = try? await claimManager.updateStatus(activeClaim, status: finalStatus)
        }

        if mergedPayload.allSucceeded {
            return .completed(resultEntry)
        } else if mergedPayload.hasPartialFailure {
            return .partiallyFailed(resultEntry)
        } else {
            return .failed(resultEntry)
        }
    }

    /// Cancels an open Proposal by appending a `proposalCancel` Source entry.
    public func cancelProposal(_ proposalID: EntryID) async throws {
        guard let proposalEntry = try source.entry(proposalID),
            proposalEntry.kind == .proposal
        else {
            throw WriteError.proposalNotFound
        }
        let currentTimeline = ChatTimeline((try? source.newest(200)) ?? [])
        guard currentTimeline.proposalState(for: proposalID).isOpen else {
            throw WriteError.proposalNotOpen
        }
        _ = try append(NewEntry(kind: .proposalCancel, target: proposalID, text: "Cancelled"))
    }

    /// Undoes one reversible Write inside `resultEntryID` within its Undo window.
    public func undoWrite(writeID: UUID, in resultEntryID: EntryID) async throws {
        guard let registry = configuration.writeRegistry else {
            throw WriteError.noWriteRegistry
        }
        guard let resultEntry = try source.entry(resultEntryID),
            resultEntry.kind == .writeResult,
            let payload = resultEntry.writeResult,
            let outcome = payload.results.first(where: { $0.id == writeID }),
            outcome.succeeded,
            let undo = outcome.undo
        else {
            throw WriteError.undoUnavailable
        }

        let now = configuration.clock()
        guard undo.isAvailable(at: now) else {
            throw WriteError.undoExpired
        }

        let existingUndos = try source.entries(targeting: resultEntryID).filter { $0.kind == .writeUndo }
        let alreadyUndone = existingUndos.contains { entry in
            entry.writeResult?.results.contains(where: { $0.id == writeID && $0.succeeded }) == true
        }
        guard !alreadyUndone else {
            throw WriteError.alreadyUndone
        }

        try await registry.executeUndo(undo)
        _ = try append(
            NewEntry(
                kind: .writeUndo,
                target: resultEntryID,
                text: "Undid: \(undo.summary)",
                writeResult: WriteResultPayload(
                    proposalID: payload.proposalID,
                    results: [WriteExecutionResult(id: writeID, summary: undo.summary, succeeded: true)]
                )
            ))
    }

    // MARK: Target re-read & formatting helpers

    private func makeFreshProposalIfTargetsChanged(
        proposalID: EntryID,
        payload: ProposalPayload,
        registry: WriteToolRegistry
    ) async throws -> SourceEntry? {
        var updatedWrites = payload.writes
        var changedTargets: [String] = []
        for index in updatedWrites.indices {
            guard let ref = updatedWrites[index].targetRef else { continue }
            guard let current = try? await registry.currentFingerprint(for: ref) else { continue }
            if current != ref.fingerprint {
                changedTargets.append(updatedWrites[index].summary)
                updatedWrites[index].targetRef = WriteTargetReference(
                    service: ref.service,
                    serviceID: ref.serviceID,
                    secondaryID: ref.secondaryID,
                    fingerprint: current,
                    account: ref.account
                )
            }
        }
        guard !changedTargets.isEmpty else { return nil }
        let reason = "Target changed since this Proposal was made: \(changedTargets.joined(separator: "; ")). Please review and Confirm again."
        return try append(
            NewEntry(
                kind: .proposal,
                target: payload.turnID,
                text: Self.summarizeProposal(updatedWrites),
                proposal: ProposalPayload(
                    writes: updatedWrites,
                    supersedes: proposalID,
                    staleReason: reason,
                    turnID: payload.turnID
                )
            ))
    }

    static func summarizeProposal(_ writes: [WriteOperation]) -> String {
        if writes.count == 1 {
            return "Proposal: \(writes[0].summary)"
        }
        return "Proposal (\(writes.count) writes): \(writes.map(\.summary).joined(separator: "; "))"
    }

    static func summarizeWriteResults(_ results: [WriteExecutionResult]) -> String {
        let succeeded = results.filter(\.succeeded)
        let failed = results.filter { !$0.succeeded }
        if failed.isEmpty {
            if succeeded.count == 1 {
                return succeeded[0].summary
            }
            return succeeded.map(\.summary).joined(separator: "; ")
        }
        if succeeded.isEmpty {
            return "\(failed.count) write\(failed.count == 1 ? "" : "s") failed"
        }
        return "\(succeeded.count) of \(results.count) writes succeeded; \(failed.count) failed"
    }
}
