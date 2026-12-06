import Foundation
@testable import Snapper

/// Records, wires and responses for the pending-order store and the
/// byte-exact create transport (snapper-ios #258).
enum PendingOrderFixture {
    static let backendURL = "https://backend.example/api"
    static let identity = "user-0001"

    static var namespace: PendingOrderNamespace {
        PendingOrderNamespace(baseURL: backendURL, identity: identity)!
    }

    static let scope = PendingOrderRecord.Scope(
        username: "alice",
        delegate: nil,
        desk: "desk-1",
        wallet: "wallet-1",
        walletLabel: "Main",
        permissions: ["read:orders", "create:orders"]
    )

    /// A create envelope as the pinned encoder would emit it, but with
    /// a key order and spacing no ``JSONEncoder`` reproduces, so any
    /// re-encoding on the way out changes the bytes.
    static func wire(key: String = "key-1", wallet: String = "wallet-1") -> Data {
        Data(
            """
            {"type":"create_order_command",  "sequence_id":7,"public_id":"01961234-5678-7000-8000-000000000258",\
            "timestamp":"2026-12-06T10:00:00Z","session_id":"session-258","topic":null,\
            "payload":{"wallet_public_id":"\(wallet)","side":"buy","instrument":"BTC/USD","instrument_public_id":"inst-1",\
            "exchange":"kraken","order_type":"limit","quantity":0.5,"price":100.25,"idempotency_key":"\(key)"}}
            """.utf8
        )
    }

    static func record(
        namespace: PendingOrderNamespace = PendingOrderFixture.namespace,
        key: String = "key-1",
        wire: Data? = nil,
        createdAt: Date = Date(timeIntervalSinceReferenceDate: 818_000_000.125)
    ) -> PendingOrderRecord {
        PendingOrderRecord(
            namespace: namespace,
            scope: scope,
            idempotencyKey: key,
            wire: wire ?? Self.wire(key: key),
            createdAt: createdAt
        )
    }

    /// A ``POST /api/orders`` 201 body that decodes as
    /// ``ExecutionPlanResponse``.
    static let createdBody = Data(
        """
        {"type":"execution_plan","sequence_id":1,"public_id":"01961234-5678-7000-8000-000000000001",\
        "timestamp":"2026-12-06T10:00:01Z","session_id":"session-258","topic":null,"payload":{\
        "type":null,"sequence_id":1,"public_id":"plan-258","timestamp":"2026-12-06T10:00:01Z",\
        "session_id":"session-258","topic":null,"plan_type":"single","status":"pending",\
        "instrument_public_id":"inst-1","exchange":"kraken","mode":"live","side":"buy",\
        "total_quantity":0.5,"filled_quantity":0,"created_at":"2026-12-06T10:00:01Z",\
        "created_via":"manual","wallet_public_id":"wallet-1","operator_public_id":null,"params":{},\
        "position_cycle_public_id":null,"parent_plan_public_id":null,"last_error":null,\
        "idempotency_key":"key-1"}}
        """.utf8
    )

    static let reusedKeyBody = Data(
        #"{"detail":{"error_code":"idempotency_key_reused","message":"Idempotency key already used"}}"#.utf8
    )
}
