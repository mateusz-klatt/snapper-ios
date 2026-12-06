import Foundation
import Synchronization
@testable import Snapper

/// A syncer that succeeds until ``failing`` is set, then throws
/// ``PendingOrderStoreError/syncFailed(errno:)`` for every sync.
final class SwitchableSyncer: DurableSyncing {
    private let state = Mutex(false)

    var failing: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    func sync(descriptor: Int32, path: String) throws {
        if failing {
            throw PendingOrderStoreError.syncFailed(errno: EIO)
        }
    }
}

/// An ``OrderSubmitter`` over a real file store in a temporary
/// directory, a ``MockAPIClient`` and a session the test controls.
@MainActor
final class OrderSubmitterHarness {
    static let pin = SessionPin(epoch: 1, generation: 1, baseURL: PendingOrderFixture.backendURL)

    let directory: URL
    let syncer = SwitchableSyncer()
    let store: PendingOrderStore
    let api: MockAPIClient
    var session: OrderSession?
    var clock = Date(timeIntervalSinceReferenceDate: 818_000_000)
    private(set) var submitter: OrderSubmitter!

    init(api: MockAPIClient = MockAPIClient(), session: OrderSession? = OrderSubmitterHarness.session()) {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrderSubmitterHarness-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = PendingOrderStore(
            root: directory.appendingPathComponent("Application Support", isDirectory: true),
            anchor: directory,
            syncer: syncer,
            protect: { _ in }
        )
        self.api = api
        self.session = session
        let fixed = clock
        submitter = OrderSubmitter(
            store: store,
            api: api,
            session: { [weak self] in self?.session },
            now: { fixed }
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A session in ``namespace`` with ``PendingOrderFixture/scope``,
    /// overridable field by field.
    static func session(
        namespace: PendingOrderNamespace = PendingOrderFixture.namespace,
        pin: SessionPin = OrderSubmitterHarness.pin,
        wallet: String = "wallet-1",
        desk: String? = "desk-1",
        permissions: [String] = ["read:orders", "create:orders"]
    ) -> OrderSession {
        OrderSession(
            pin: pin,
            namespace: namespace,
            scope: PendingOrderRecord.Scope(
                username: "alice",
                delegate: nil,
                desk: desk,
                wallet: wallet,
                walletLabel: "Main",
                permissions: permissions
            )
        )
    }

    /// A market buy of 0.5 BTC/USD in ``wallet`` with ``key``.
    static func body(key: String = "key-1", wallet: String = "wallet-1") -> CreateOrderBody {
        CreateOrderBody(
            instrument: "BTC/USD",
            instrumentPublicId: "inst-1",
            exchange: "kraken",
            mode: "live",
            side: "buy",
            orderType: "market",
            quantity: 0.5,
            price: nil,
            stopPrice: nil,
            timeInForce: "GTC",
            postOnly: false,
            leverage: nil,
            reduceOnly: false,
            walletPublicId: wallet,
            operatorPublicId: nil,
            idempotencyKey: key,
            aiReviewPublicId: nil
        )
    }

    /// A review of ``body`` in ``session`` (the harness's current one by
    /// default), with its wire encoded the way Review encodes it.
    func review(
        body: CreateOrderBody = OrderSubmitterHarness.body(),
        session: OrderSession? = nil,
        token: Int = 1
    ) throws -> OrderReview {
        let reviewed = session ?? self.session ?? Self.session()
        let command = NewOrderSheetViewModel.makeCommand(
            body: body,
            provenance: EnvelopeMinter.Provenance(
                publicId: "01961234-5678-7000-8000-000000000258",
                sessionId: "session-258",
                sequenceId: 7,
                timestamp: Date(timeIntervalSince1970: 1_796_000_000),
                timestampString: "2026-12-30T00:53:20Z"
            )
        )
        return OrderReview(token: token, body: body, wire: try OrderWire.encode(command), session: reviewed)
    }

    /// A 201 whose body decodes as a plan.
    nonisolated static let created = CreateAttempt.response(statusCode: 201, body: PendingOrderFixture.createdBody)
}

/// A deterministic API suspension that ignores caller cancellation.
actor SendGate {
    private var started = false
    private var released = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markStartedAndWait() async {
        started = true
        for waiter in startedWaiters { waiter.resume() }
        startedWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func awaitStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        released = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }
}

/// Signed-in user profiles for order-flow tests.
enum UserProfileFixture {
    static func make(
        publicId: String,
        username: String,
        activeWallet: String? = nil,
        permissions: [Permission] = [.readOrders, .createOrders]
    ) throws -> UserProfile {
        let timestamp = Date(timeIntervalSince1970: 1_796_000_000)
        return UserProfile(
            type: nil,
            sequenceId: 1,
            publicId: publicId,
            timestamp: timestamp,
            sessionId: "session-258",
            topic: nil,
            username: username,
            email: nil,
            role: .operatorRole,
            isActive: true,
            createdAt: timestamp,
            operatorPublicIds: nil,
            primaryOperatorPublicId: nil,
            activeWalletPublicId: activeWallet,
            defaultLanguage: nil,
            effectivePermissions: permissions,
            delegatePublicId: nil
        )
    }
}

/// Wallets for order-flow tests.
enum WalletInfoFixture {
    static func make(publicId: String, label: String, isPaper: Bool = false) -> WalletInfo {
        WalletInfo(
            type: "wallet_info",
            sequenceId: 1,
            publicId: publicId,
            timestamp: Date(timeIntervalSince1970: 1_796_000_000),
            sessionId: "session-258",
            topic: nil,
            label: label,
            description: nil,
            isPaper: isPaper
        )
    }
}
