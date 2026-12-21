import XCTest
@testable import ZanoKit

final class ZanoTransactionParsingTests: XCTestCase {
    private let assetId = "86143388bd056a8f0bab669f78f14873fac8e2dd8d57898cdb725a2d5e2e4f8f"
    private let fee: UInt64 = 10_000_000_000

    // Through JSON, as the amounts arrive from the core.
    private func entries(receive: [(String?, UInt64)], spent: [(String?, UInt64)]) throws -> [String: Any] {
        func list(_ items: [(String?, UInt64)]) -> String {
            items.map { assetId, amount in
                assetId.map { "{\"asset_id\": \"\($0)\", \"amount\": \(amount)}" } ?? "{\"amount\": \(amount)}"
            }.joined(separator: ",")
        }

        let json = "{\"receive\": [\(list(receive))], \"spent\": [\(list(spent))]}"
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func selfSend(_ entries: [String: Any], sentTransfer: ZanoCore.SendResult? = nil) -> ZanoCore.Transaction? {
        ZanoCore.selfSendTransaction(txHash: "hash", employedEntries: entries, fee: fee, height: 100, timestamp: 1, comment: nil, sentTransfer: sentTransfer, walletAddress: "address")
    }

    func testNormalSelfSend() throws {
        let native = try XCTUnwrap(selfSend(entries(receive: [(nil, 300), (nil, 700)], spent: [(nil, 1000 + fee)])))
        XCTAssertEqual(native.assetId, ZanoAssetId)
        XCTAssertEqual(native.type, .sentToSelf)
        XCTAssertEqual(native.amount, 300)
        XCTAssertEqual(native.recipientAddress, "address")

        // The asset is preferred over the native coin that pays the fee.
        let asset = try XCTUnwrap(selfSend(
            entries(receive: [(nil, 5), (assetId, 40), (assetId, 60)], spent: [(nil, 5 + fee), (assetId, 100)]),
            sentTransfer: .init(txHash: "hash", assetId: assetId, amount: 60, address: "address")
        ))
        XCTAssertEqual(asset.assetId, assetId)
        XCTAssertEqual(asset.amount, 60)
    }

    func testUnbalancedEntriesAreNotSelfSend() throws {
        XCTAssertNil(try selfSend(entries(receive: [(assetId, 40)], spent: [(assetId, 100)])))
        XCTAssertNil(try selfSend(entries(receive: [], spent: [(assetId, 100)])))
    }

    func testAmountAboveInt64MaxIsClamped() throws {
        let transaction = try XCTUnwrap(selfSend(entries(receive: [(assetId, .max)], spent: [(assetId, .max)])))
        XCTAssertEqual(transaction.amount, .max)
    }

    func testOverflowingSumsDoNotTrap() throws {
        XCTAssertNil(try selfSend(entries(receive: [(assetId, .max), (assetId, 1)], spent: [(assetId, .max), (assetId, 1)])))
        // The received amount plus the fee does not fit either.
        XCTAssertNil(try selfSend(entries(receive: [(nil, .max)], spent: [(nil, .max)])))
    }

    func testLegacyAmount() {
        XCTAssertEqual(ZanoCore.legacyAmount(NSNumber(value: 500), fee: 100, isIncome: true), 500)
        XCTAssertEqual(ZanoCore.legacyAmount(NSNumber(value: -500), fee: 100, isIncome: false), 400)
        XCTAssertEqual(ZanoCore.legacyAmount(NSNumber(value: Int64.min), fee: 0, isIncome: true), .max)
        XCTAssertEqual(ZanoCore.legacyAmount(NSNumber(value: 0), fee: .max, isIncome: false), -.max)
    }
}
