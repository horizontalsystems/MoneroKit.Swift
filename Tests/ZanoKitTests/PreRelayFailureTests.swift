import XCTest
@testable import ZanoKit

final class PreRelayFailureTests: XCTestCase {
    private func isDefinite(_ message: String) -> Bool {
        guard let error = ZanoCore.preRelayFailure(message: message) else { return false }
        guard case .transactionSendFailed = error else {
            XCTFail("Unexpected error kind for \(message)")
            return false
        }
        return true
    }

    /// The separators are the literals of the bundled library's wallet RPC ("NAME: " and
    /// "NAME - "); the shape without a separator is accepted too.
    func testBuildErrorsAreDefiniteFailures() {
        let messages = [
            "WALLET_RPC_ERROR_CODE_NOT_ENOUGH_MONEY: ",
            "WALLET_RPC_ERROR_CODE_NOT_ENOUGH_MONEY: available: 1, required: 2",
            "NOT_ENOUGH_MONEY",
            "WALLET_RPC_ERROR_CODE_WRONG_ADDRESS",
            "BAD_ARG_INVALID_ADDRESS - details",
            "BAD_ARG_WRONG_AMOUNT",
            "API_RETURN_CODE_WALLET_FEE_TOO_LOW: Given fee is too low",
            "NOT_ENOUGH_OUTPUTS_FOR_MIXING",
            "WALLET_RPC_ERROR_CODE_WRONG_ARGUMENT: invalid payment id given",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: TX_IS_TOO_BIG",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: NOT_ENOUGH_MONEY",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: NOT_ENOUGH_OUTPUTS_FOR_MIXING",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: WRONG_ADDRESS",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR - TX_IS_TOO_BIG",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: NOT_ENOUGH_MONEY, available: 1",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERRORTX_IS_TOO_BIG",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERRORNOT_ENOUGH_MONEY",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: BAD_ARG_WRONG_AMOUNT",
            "WALLET_RPC_ERROR_CODE_WRONG_ADDRESS - integrated address is noit supported yet",
            "WALLET_RPC_ERROR_CODE_WRONG_ARGUMENT - Error creating proposal",
            "WALLET_RPC_ERROR_CODE_NOT_ENOUGH_MONEY,details",
            "WALLET_RPC_ERROR_CODE_NOT_ENOUGH_MONEY-details",
            "NOT_ENOUGH_MONEY,details",
            "NOT_ENOUGH_MONEY-details",
            "API_RETURN_CODE_WALLET_FEE_TOO_LOW:",
        ]

        for message in messages {
            XCTAssertTrue(isDefinite(message), message)
        }
    }

    func testRelayAndUnknownErrorsMayHaveBeenSent() {
        let messages = [
            "",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: ",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: TX_REJECTED",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: DISCONNECTED",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: DAEMON_IS_BUSY",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: TX_IS_TOO_BIG",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: something else",
            "WALLET_RPC_ERROR_CODE_DAEMON_IS_BUSY: ",
            "WALLET_RPC_ERROR_CODE_TX_FREEZE_PERIOD: ",
            "WALLET_RPC_ERROR_CODE_UNKNOWN_ERROR",
            "WALLET_RPC_ERROR_CODE_GENERIC_ERROR: TX_IS_TOO_BIG",
            "TX_REJECTED",
            "DISCONNECTED",
            "Some text NOT_ENOUGH_MONEY",
            "BUSY",
            "BAD_ARG_SOMETHING_NEW",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: BAD_ARG_SOMETHING_NEW",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERRORTX_REJECTED",
            "WALLET_RPC_ERROR_CODE_GENERIC_TRANSFER_ERROR: TX_IS_TOO_BIGGER",
            "WALLET_RPC_ERROR_CODE_WRONG_ADDRESSdetails",
            "WALLET_RPC_ERROR_CODE_NOT_ENOUGH_MONEY_SOMETHING_NEW",
            "API_RETURN_CODE_WALLET_FEE_TOO_LOWER",
        ]

        for message in messages {
            XCTAssertNil(ZanoCore.preRelayFailure(message: message), message)
        }
    }
}
