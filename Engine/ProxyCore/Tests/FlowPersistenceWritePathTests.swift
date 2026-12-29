import Testing
import Foundation
import SQLite3
@testable import LoomProxyCore
import LoomSharedModels

/// The write path is on the capture hot path: every completed flow lands here.
/// It used to re-`prepare` a statement per row, run each row as its own
/// transaction, and execute a full `ORDER BY startedAt` prune scan *per write*.
/// Batching those makes the behaviour observable only through the guarantees
/// pinned here — a save must still be visible to the very next read, the cap must
/// still hold, and a quit must not lose a batch still inside its window.
@Suite("Flow persistence write path", .timeLimit(.minutes(1)))
final class FlowPersistenceWritePathTests {
    private let fileURL: URL

    init() {
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("loom-writepath-\(UUID())", isDirectory: true)
            .appendingPathComponent("flows.sqlite")
    }

    deinit {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    private func flow(_ n: Int) -> Flow {
        Flow(
            id: UUID(),
            request: CapturedRequest(method: "GET", url: "https://api.test/\(n)", headers: []),
            startedAt: Date(timeIntervalSince1970: TimeInterval(n)),
            outcome: .completed(
                CapturedResponse(statusCode: 200, headers: [], body: Data("body\(n)".utf8)),
                at: Date(timeIntervalSince1970: TimeInterval(n) + 0.1)
            )
        )
    }

    /// Batching must be invisible: a read drains anything still queued rather than
    /// returning a view that's missing the rows just written.
    @Test func saveThenImmediateRead_seesTheRow() throws {
        let store = try #require(FlowPersistence(fileURL: fileURL))
        let saved = flow(1)
        store.save(saved)
        #expect(store.recent(limit: 10).count == 1, "a batched save must be visible to the next read")
        #expect(store.flow(id: saved.id) != nil)
        #expect(store.bodies(id: saved.id)?.response == Data("body1".utf8))
    }

    @Test func batchOfManySaves_allLand_inOrder() throws {
        let store = try #require(FlowPersistence(fileURL: fileURL))
        for index in 1 ... 300 { store.save(flow(index)) }
        let recent = store.recent(limit: 500)
        #expect(recent.count == 300)
        #expect(recent.first?.request.url == "https://api.test/300", "newest first")
        #expect(recent.last?.request.url == "https://api.test/1")
    }

    private func bodied(_ n: Int, bytes: Int) -> Flow {
        var flow = flow(n)
        flow.outcome = .completed(
            CapturedResponse(statusCode: 200, headers: [], body: Data(repeating: 0x61, count: bytes)),
            at: Date(timeIntervalSince1970: TimeInterval(n) + 0.1)
        )
        return flow
    }

    /// `DELETE` alone leaves the file its size, with the cleared bodies still in it.
    @Test func clearing_givesTheDiskBack() throws {
        let store = try #require(FlowPersistence(fileURL: fileURL))
        for index in 1 ... 40 { store.save(bodied(index, bytes: 100_000)) }
        store.flush()
        store.deleteAll()
        store.flush()
        let sizes = try ["", "-wal"].map { suffix in
            try FileManager.default.attributesOfItem(atPath: fileURL.path + suffix)[.size] as? Int ?? 0
        }
        #expect(sizes.reduce(0, +) < 200_000, "4 MB were cleared, \(sizes) remain")
        store.save(flow(99))
        #expect(store.recent(limit: 10).count == 1, "the store still works after the rewrite")
    }

    /// The byte counter used to survive a clear, so the flows captured next lost their
    /// bodies to a budget that was almost empty.
    @Test func bodiesCapturedAfterAClear_areNotEvicted() throws {
        let store = try #require(FlowPersistence(fileURL: fileURL, maxBodyBytes: 100_000, protectedNewest: 2))
        for index in 1 ... 98 { store.save(bodied(index, bytes: 1_000)) }
        store.deleteAll()
        let kept = (101 ... 112).map { bodied($0, bytes: 1_000) }
        kept.forEach(store.save)
        #expect(kept.allSatisfy { store.bodies(id: $0.id)?.response != nil })
    }

    /// Same counter, other way in: pruned rows took their bodies with them.
    @Test func bodiesOfRowsUnderBudget_surviveARunOfPruning() throws {
        let store = try #require(FlowPersistence(
            fileURL: fileURL, maxRows: 20, pruneSlack: 0, maxBodyBytes: 100_000, protectedNewest: 2
        ))
        for index in 1 ... 400 {
            store.save(bodied(index, bytes: 1_000))
            if index % 5 == 0 {
                store.flush()
                let lost = store.recent(limit: 100).filter { store.bodies(id: $0.id)?.response == nil }
                #expect(lost.isEmpty, "\(lost.count) bodies evicted at \(index), with ~20 KB of 100 KB in use")
            }
        }
    }

    /// A write that cannot land reaches the agent, not only the log.
    @Test func aBatchThatCannotBeWritten_isReported() throws {
        let log = DegradationLog()
        let store = try #require(FlowPersistence(fileURL: fileURL, degradations: log))
        var other: OpaquePointer?
        #expect(sqlite3_open(fileURL.path, &other) == SQLITE_OK)
        defer { sqlite3_close(other) }
        #expect(sqlite3_exec(other, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK)
        store.save(flow(1))
        store.flush()
        #expect(log.current.map(\.kind) == [.flowHistoryIncomplete])
        #expect(store.approximateStoredRowCount == 0, "a row that did not land is not counted")

        #expect(sqlite3_exec(other, "COMMIT;", nil, nil, nil) == SQLITE_OK)
        store.save(flow(2))
        #expect(store.recent(limit: 10).count == 1)
    }

    /// The prune now runs on a counter rather than on every write; the cap must
    /// still be enforced, and the survivors must be the newest.
    @Test func rowCap_isEnforced_droppingOldest() throws {
        let store = try #require(FlowPersistence(fileURL: fileURL, maxRows: 10, pruneSlack: 0))
        for index in 1 ... 600 { store.save(flow(index)) }
        let recent = store.recent(limit: 1_000)
        #expect(recent.count <= 10, "the cap holds (got \(recent.count))")
        #expect(recent.first?.request.url == "https://api.test/600", "the newest survive")
    }

    /// With slack, the file is allowed to drift above the cap between prunes — but
    /// only by the slack, never unboundedly. This is the cost of not scanning per
    /// write, and it is stated rather than assumed.
    @Test func rowCap_withSlack_staysWithinCapPlusSlack() throws {
        let store = try #require(FlowPersistence(fileURL: fileURL, maxRows: 10, pruneSlack: 100))
        for index in 1 ... 2_000 { store.save(flow(index)) }
        let count = store.recent(limit: 5_000).count
        #expect(count <= 110, "bounded by cap + slack (got \(count))")
    }

    private func tunnel(_ n: Int) -> Flow {
        Flow(
            request: CapturedRequest(method: "CONNECT", url: "https://relay.test:443", headers: []),
            startedAt: Date(timeIntervalSince1970: TimeInterval(n)),
            outcome: .completed(CapturedResponse(statusCode: 200, headers: []), at: Date(timeIntervalSince1970: TimeInterval(n))),
            tunnelDiagnostic: Flow.TunnelDiagnostic(host: "relay.test", port: 443, reason: .notInScope)
        )
    }

    /// Relayed connections arrive whether or not anyone is debugging; they must not
    /// push out the exchanges somebody was.
    @Test func tunnelsHaveTheirOwnCap_andNeverPushOutAnExchange() throws {
        let store = try #require(FlowPersistence(fileURL: fileURL, maxRows: 100, maxTunnelRows: 10, pruneSlack: 5))
        for index in 1 ... 20 { store.save(flow(index)) }
        for index in 21 ... 600 { store.save(tunnel(index)); if index % 7 == 0 { store.flush() } }

        let kept = store.recent(limit: 1_000)
        let tunnels = kept.filter { $0.recordKind == .tunnel }
        #expect(kept.count - tunnels.count == 20, "every exchange is still there")
        #expect((10 ... 15).contains(tunnels.count), "cap plus slack (got \(tunnels.count))")
        #expect(tunnels.first?.startedAt == Date(timeIntervalSince1970: 600), "the newest survive")
    }

    @Test func aStoreFromBeforeTheTunnelCap_isTrimmedOnOpen_andSoIsItsCount() throws {
        do {
            let store = try #require(FlowPersistence(fileURL: fileURL))
            for index in 1 ... 20 { store.save(flow(index)) }
            for index in 21 ... 80 { store.save(tunnel(index)) }
            store.flush()
        }
        let store = try #require(FlowPersistence(fileURL: fileURL, maxTunnelRows: 10, pruneSlack: 0))
        #expect(store.recent(limit: 1_000).count == 30)
        #expect(store.approximateStoredRowCount == 30)
        #expect(store.aggregate().connectionCount == 10)
    }

    /// A reopened store must re-anchor its row count from the file, or the first
    /// prune after a relaunch would be mis-timed.
    @Test func capHolds_acrossReopen() throws {
        do {
            let store = try #require(FlowPersistence(fileURL: fileURL, maxRows: 10, pruneSlack: 0))
            for index in 1 ... 600 { store.save(flow(index)) }
            store.flush()
        }
        let reopened = try #require(FlowPersistence(fileURL: fileURL, maxRows: 10, pruneSlack: 0))
        for index in 601 ... 1_200 { reopened.save(flow(index)) }
        let recent = reopened.recent(limit: 1_000)
        #expect(recent.count <= 10)
        #expect(recent.first?.request.url == "https://api.test/1200")
    }

    /// `flush()` is what the terminate handler relies on: rows still inside the
    /// batch window must reach the file, not die with the process.
    @Test func flush_drainsAPendingBatch() throws {
        do {
            let store = try #require(FlowPersistence(fileURL: fileURL))
            store.save(flow(1))
            store.save(flow(2))
            store.flush()
        }
        let reopened = try #require(FlowPersistence(fileURL: fileURL))
        #expect(reopened.recent(limit: 10).count == 2)
    }

    /// Dropping the store without an explicit flush must not lose a batch either.
    ///
    /// Polled rather than read once: `save` hands the row to a serial queue, and the
    /// last release (hence `deinit`, hence the flush) happens whenever that closure
    /// finishes — so "has it landed yet" is genuinely asynchronous. The assertion is
    /// "it lands", not "it has already landed by the next statement".
    @Test func deinit_writesAPendingBatch() async throws {
        do {
            let store = try #require(FlowPersistence(fileURL: fileURL))
            store.save(flow(1))
        } // release here; deinit flushes once the queued save has run
        let reopened = try #require(FlowPersistence(fileURL: fileURL))

        var count = 0
        for _ in 0 ..< 200 {
            count = reopened.recent(limit: 10).count
            if count == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(count == 1, "a batch pending at release must still reach the file")
    }

    @Test func deleteAll_discardsPendingRowsToo() throws {
        let store = try #require(FlowPersistence(fileURL: fileURL))
        store.save(flow(1))
        store.deleteAll()
        #expect(store.recent(limit: 10).isEmpty)
        // And the store keeps working afterwards.
        store.save(flow(2))
        #expect(store.recent(limit: 10).count == 1)
    }

    /// Re-saving the same flow (the finalize-on-quit path) must update, not
    /// duplicate — the insert is an upsert on the id primary key.
    @Test func resavingSameID_updatesRatherThanDuplicates() throws {
        let store = try #require(FlowPersistence(fileURL: fileURL))
        var subject = flow(1)
        store.save(subject)
        subject.outcome = .failed(FlowError("interrupted"), at: Date(timeIntervalSince1970: 2), partialResponse: nil)
        store.save(subject)
        let recent = store.recent(limit: 10)
        #expect(recent.count == 1)
        #expect(recent.first?.error == "interrupted")
    }
}
