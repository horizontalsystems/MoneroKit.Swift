@testable import MoneroKit
import XCTest

/// The native wallet files hold notes, labels and transaction keys, so `Kit.init` removes them
/// only to finish a reset that cleared the storage.
final class ResetMarkerTests: XCTestCase {
    private var baseDirectoryName: String!
    private var walletDirectoryName: String!
    private var storage: GrdbStorage!

    override func setUpWithError() throws {
        baseDirectoryName = "MoneroKitTests-\(UUID().uuidString)"
        walletDirectoryName = "\(baseDirectoryName!)/monero_core"
        let baseUrl = try FileHandler.directoryURL(for: baseDirectoryName)
        storage = try GrdbStorage(databaseFilePath: baseUrl.appendingPathComponent("storage").path)

        let walletUrl = try FileHandler.directoryURL(for: walletDirectoryName)
        try Data("cache".utf8).write(to: walletUrl.appendingPathComponent("wallet"))
    }

    override func tearDownWithError() throws {
        storage = nil
        try FileHandler.remove(for: baseDirectoryName)
    }

    private var walletFileExists: Bool {
        get throws {
            try FileManager.default.fileExists(atPath: FileHandler._url(for: walletDirectoryName).appendingPathComponent("wallet").path)
        }
    }

    func testFilesStayWithoutMarker() throws {
        // A database without rows, as after a failed write or when it was recreated.
        XCTAssertFalse(try storage.isResetPending())
        XCTAssertNil(try storage.getBlockHeights())

        try Kit.finishPendingReset(storage: storage, walletDirectoryName: walletDirectoryName)

        XCTAssertTrue(try walletFileExists)
    }

    func testStartedResetRemovesFiles() throws {
        try storage.clearStorage()
        XCTAssertTrue(try storage.isResetPending())

        try Kit.finishPendingReset(storage: storage, walletDirectoryName: walletDirectoryName)

        XCTAssertFalse(try walletFileExists)
        XCTAssertFalse(try storage.isResetPending())
    }
}
