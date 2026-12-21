import GRDB
@testable import MoneroKit
import XCTest

final class GrdbStorageInitTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testMissingDirectoryThrows() {
        let path = directory.appendingPathComponent("missing/storage").path

        XCTAssertThrowsError(try GrdbStorage(databaseFilePath: path))
    }

    func testCorruptFileThrowsAndIsKept() throws {
        let url = directory.appendingPathComponent("storage")
        let garbage = Data(repeating: 0xAB, count: 4096)
        try garbage.write(to: url)

        XCTAssertThrowsError(try GrdbStorage(databaseFilePath: url.path))
        XCTAssertEqual(try Data(contentsOf: url), garbage)
    }

    // A kit being deinited can still be writing when the next one opens the same file. The file
    // is not migrated yet, so the new storage must write (migrate) and wait for the lock: this
    // fails without the busy timeout.
    func testOpenWaitsForAWriteInProgress() throws {
        let path = directory.appendingPathComponent("storage").path
        let other = try DatabasePool(path: path)
        let writing = DispatchSemaphore(value: 0)
        let done = expectation(description: "write finished")

        DispatchQueue.global().async {
            do {
                try other.write { db in
                    try db.execute(sql: "CREATE TABLE other (id INTEGER)")
                    writing.signal()
                    // Shorter than the busy timeout of one second.
                    Thread.sleep(forTimeInterval: 0.3)
                }
            } catch {
                XCTFail("Write failed: \(error)")
                writing.signal()
            }
            done.fulfill()
        }

        writing.wait()
        XCTAssertNoThrow(try GrdbStorage(databaseFilePath: path))
        wait(for: [done], timeout: 5)
    }
}
