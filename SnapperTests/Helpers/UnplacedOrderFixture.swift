import Foundation
@testable import Snapper

extension UnplacedOrder {
    /// An order that was not placed, with only the varied fields exposed.
    static func fixture(
        id: String = "command-1",
        wallet: String = "wallet-1",
        quantity: Double = 0.00006,
        price: Double? = nil,
        reason: String? = "Insufficient funds",
        createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> UnplacedOrder {
        return UnplacedOrder(
            commandPublicId: id,
            clientOrderId: "cli-\(id)",
            walletPublicId: wallet,
            exchange: "kraken",
            mode: "live",
            instrument: "BTC-USD",
            side: "buy",
            orderType: price == nil ? "market" : "limit",
            quantity: quantity,
            price: price,
            reduceOnly: false,
            status: "rejected",
            reason: reason,
            createdAt: createdAt,
            endedAt: nil
        )
    }
}
