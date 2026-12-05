import Foundation
import TalaDBFFI
import XCTest

@testable import TalaDB

/// closeChecked() and search-option checks (0.3.0).
///
/// Failure tests here are simulated: `nativeClose` runs the real
/// `taladb_close` and then a failing engine call on the same thread, which
/// leaves a real coded engine error in the thread-local slot — the slot a
/// failed final flush leaves. Genuine storage failure (a volume removed under
/// an open database) is not reproducible in CI and is not tested here.
final class CloseCheckedTests: DatabaseTestCase {
    // MARK: - Success

    func testCloseCheckedClosesTheDatabase() async throws {
        let db = try await TalaDB.open(at: file())
        try await db.collection("notes", as: Note.self).insert(Note(title: "a"))
        try db.closeChecked()
        XCTAssertTrue(db.isClosed)
    }

    func testEventualDurabilityWritesSurviveCloseCheckedAndReopen() async throws {
        let config = TalaDBConfig(flushEveryWrite: false)
        let db = try await TalaDB.open(at: file(), config: config)
        let notes = db.collection("notes", as: Note.self)
        for i in 0..<100 { try await notes.insert(Note(title: "n\(i)", stars: i)) }
        try db.closeChecked()

        let reopened = try await TalaDB.open(at: file(), config: config)
        defer { reopened.close() }
        let count = try await reopened.collection("notes", as: Note.self).count()
        XCTAssertEqual(count, 100)
    }

    /// taladb_close clears the slot before closing, and closeChecked reads it
    /// only after: an error an earlier call left on the same thread is not
    /// reported as a close failure.
    func testAnEarlierErrorOnTheClosingThreadIsNotReported() async throws {
        let db = try await TalaDB.open(at: file())
        let leftOver = Locked<TalaDBError?>(nil)
        db.nativeClose = { [directory] handle in
            leaveEngineError(in: directory!)
            leftOver.value = lastEngineError()
            taladb_close(handle)
        }
        try db.closeChecked()
        XCTAssertNotNil(leftOver.value, "the seam must have left an error to ignore")
        XCTAssertTrue(db.isClosed)
    }

    // MARK: - Failure (simulated)

    func testAFailedCloseThrowsTheEngineErrorAndCode() async throws {
        let db = try await TalaDB.open(at: file())
        let closes = failingClose(db)
        XCTAssertThrowsError(try db.closeChecked()) { error in
            guard case TalaDBError.engine(let message, let code) = error else {
                return XCTFail("expected an engine error, got \(error)")
            }
            XCTAssertFalse(message.isEmpty)
            XCTAssertEqual(code, TalaDBErrorCode.storage)
        }
        XCTAssertEqual(closes.value, 1)
    }

    func testTheDatabaseStaysClosedAfterAFailedClose() async throws {
        let db = try await TalaDB.open(at: file())
        let notes = db.collection("notes", as: Note.self)
        try await notes.insert(Note(title: "a"))
        let closes = failingClose(db)
        XCTAssertThrowsError(try db.closeChecked())

        XCTAssertTrue(db.isClosed)
        let isClosed: (Error) -> Bool = { ($0 as? TalaDBError) == .closed }
        await assertThrowsAsync(try await notes.count(), isClosed)
        await assertThrowsAsync(try await notes.insert(Note(title: "b")), isClosed)
        await assertThrowsAsync(try await db.flush(), isClosed)
        var iterator = notes.watch().makeAsyncIterator()
        await assertThrowsAsync(try await iterator.next(), isClosed)
        XCTAssertEqual(closes.value, 1)

        // The file was released: the native handle was freed.
        let reopened = try await TalaDB.open(at: file())
        defer { reopened.close() }
        let count = try await reopened.collection("notes", as: Note.self).count()
        XCTAssertEqual(count, 1)
    }

    func testASecondCloseCheckedIsANoOp() async throws {
        let db = try await TalaDB.open(at: file())
        let closes = failingClose(db)
        XCTAssertThrowsError(try db.closeChecked())
        XCTAssertNoThrow(try db.closeChecked())
        db.close()
        XCTAssertEqual(closes.value, 1, "the native handle must be closed exactly once")
    }

    /// close() keeps its 0.2.x contract: it never throws, even when the
    /// engine reports a failure, and it still closes.
    func testCloseStaysNonThrowingWhenTheEngineReportsAFailure() async throws {
        let db = try await TalaDB.open(at: file())
        let closes = failingClose(db)
        db.close()
        XCTAssertTrue(db.isClosed)
        XCTAssertNoThrow(try db.closeChecked())
        XCTAssertEqual(closes.value, 1)
    }

    // MARK: - Concurrency and live queries

    /// Operations racing several closeChecked() calls each complete or throw
    /// `.closed`; one close frees the handle and the others are no-ops.
    func testConcurrentOperationsAndCloseChecked() async throws {
        let db = try await TalaDB.open(at: file(), config: TalaDBConfig(flushEveryWrite: false))
        let notes = db.collection("notes", as: Note.self)
        let closes = Locked(0)
        db.nativeClose = { handle in
            closes.mutate { $0 += 1 }
            taladb_close(handle)
        }
        let closeErrors = Locked<[Error]>([])
        let results = await withTaskGroup(of: Error?.self) { group -> [Error?] in
            for i in 0..<64 {
                group.addTask {
                    do {
                        if i.isMultiple(of: 2) {
                            try await notes.insert(Note(title: "n\(i)"))
                        } else {
                            _ = try await notes.find()
                        }
                        return nil
                    } catch { return error }
                }
            }
            DispatchQueue.concurrentPerform(iterations: 4) { _ in
                do { try db.closeChecked() } catch { closeErrors.mutate { $0.append(error) } }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        for case let error? in results {
            XCTAssertEqual(error as? TalaDBError, .closed)
        }
        XCTAssertTrue(closeErrors.value.isEmpty, "\(closeErrors.value)")
        XCTAssertEqual(closes.value, 1)
    }

    /// A live query ends with `.closed` and releases the file whether the
    /// close succeeds or fails. Live queries are torn down before the native
    /// close, so the failing variant guards that order.
    func testCloseCheckedEndsLiveQueries() async throws {
        for fail in [false, true] {
            let url = file("watch-\(fail).db")
            let db = try await TalaDB.open(at: url)
            let notes = db.collection("notes", as: Note.self)
            var first = notes.watch().makeAsyncIterator()
            var second = notes.watch(["stars": 1]).makeAsyncIterator()
            _ = try await first.next()
            _ = try await second.next()

            if fail {
                _ = failingClose(db)
                XCTAssertThrowsError(try db.closeChecked())
            } else {
                try db.closeChecked()
            }
            for var iterator in [first, second] {
                do {
                    while try await iterator.next() != nil {}
                    XCTFail("the stream must end by throwing (fail: \(fail))")
                } catch {
                    XCTAssertEqual(error as? TalaDBError, .closed)
                }
            }
            let reopened = try await TalaDB.open(at: url)
            reopened.close()
        }
    }

    // MARK: - Compatibility

    /// The 0.2.3 shapes still compile and behave the same.
    func testTheExistingCloseAPIsKeepTheirShape() async throws {
        let db = try await TalaDB.open(at: file())
        let close: () -> Void = db.close
        close()
        close()
        XCTAssertTrue(db.isClosed)
        let checked: () throws -> Void = db.closeChecked
        XCTAssertNoThrow(try checked())
    }

    // MARK: - Search options

    func testNegativeCandidatesAreRejectedBeforeTheEngine() async throws {
        let db = try await TalaDB.open(at: file())
        defer { db.close() }
        let docs = try await searchableDocs(db)
        await assertThrowsAsync(
            try await docs.hybridSearch(
                textField: "text", text: "local", vectorField: "embedding", vector: [1, 0], topK: 3,
                options: HybridOptions(candidates: -1))
        ) { ($0 as? TalaDBError) == .invalidArgument("candidates must not be negative") }
    }

    /// Non-finite numbers cannot be written as JSON, so they fail as an
    /// invalid argument before reaching the engine — the same as a
    /// non-finite vector.
    func testNonFiniteSearchOptionsAreInvalidArguments() async throws {
        let db = try await TalaDB.open(at: file())
        defer { db.close() }
        let docs = try await searchableDocs(db)
        let isInvalid: (Error) -> Bool = {
            if case TalaDBError.invalidArgument = $0 { return true }
            return false
        }
        for bm25 in [Bm25Options(k1: .nan), Bm25Options(b: .infinity), Bm25Options(k1: -.infinity)] {
            await assertThrowsAsync(
                try await docs.searchText("text", query: "local", topK: 3, options: bm25), isInvalid)
        }
        for options in [
            HybridOptions(rrfK: .nan), HybridOptions(textWeight: .infinity),
            HybridOptions(vectorWeight: -.infinity), HybridOptions(bm25: Bm25Options(k1: .nan)),
        ] {
            await assertThrowsAsync(
                try await docs.hybridSearch(
                    textField: "text", text: "local", vectorField: "embedding", vector: [1, 0], topK: 3,
                    options: options),
                isInvalid)
        }
    }

    func testValidSearchOptionsStillWork() async throws {
        let db = try await TalaDB.open(at: file())
        defer { db.close() }
        let docs = try await searchableDocs(db)
        let text = try await docs.searchText(
            "text", query: "local database", topK: 3, options: Bm25Options(k1: 1.2, b: 0.75))
        XCTAssertEqual(text.first?.document.title, "both")
        for candidates in [0, 1, 10] {
            let hits = try await docs.hybridSearch(
                textField: "text", text: "local database", vectorField: "embedding", vector: [1, 0], topK: 3,
                options: HybridOptions(
                    rrfK: 10, textWeight: 2, vectorWeight: 0.5, candidates: candidates,
                    bm25: Bm25Options(k1: 1.2, b: 0.75)))
            if candidates >= 1 { XCTAssertEqual(hits.first?.document.title, "both", "candidates: \(candidates)") }
        }
    }

    // MARK: - Helpers

    /// Replace `db`'s native close with the real one followed by a failure
    /// left in this thread's error slot; returns how often it ran.
    private func failingClose(_ db: TalaDB) -> Locked<Int> {
        let closes = Locked(0)
        db.nativeClose = { [directory] handle in
            closes.mutate { $0 += 1 }
            taladb_close(handle)
            leaveEngineError(in: directory!)
        }
        return closes
    }

    private func searchableDocs(_ db: TalaDB) async throws -> TalaCollection<Doc> {
        let docs = db.collection("docs", as: Doc.self)
        try await docs.createFtsIndex("text")
        try await docs.createVectorIndex("embedding", dimensions: 2)
        try await docs.insertMany([
            Doc(title: "both", text: "local first database", embedding: [1, 0]),
            Doc(title: "text", text: "local first sync", embedding: [0, 1]),
            Doc(title: "vector", text: "unrelated words", embedding: [0.9, 0.1]),
        ])
        return docs
    }
}

/// Make a real engine call fail with a storage error on this thread: open a
/// database inside a directory that does not exist.
private func leaveEngineError(in directory: URL) {
    let path = directory.appendingPathComponent("missing/dir/x.db").path
    if let handle = path.withCString({ taladb_open($0) }) { taladb_close(handle) }
}

/// A value shared with a closure that runs on another thread.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.locked { stored } }
        set { lock.locked { stored = newValue } }
    }
    func mutate(_ body: (inout Value) -> Void) { lock.locked { body(&stored) } }
}
