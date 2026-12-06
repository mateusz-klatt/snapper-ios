import Foundation
import Synchronization

/// What a namespace's slot holds.
enum PendingOrderSlot: Equatable, Sendable {
    /// No intent is pending.
    case empty
    /// A verified intent: its namespace, binding, wire hash and wire
    /// key and wallet all check out.
    case record(PendingOrderRecord)
    /// A file is present but fails a check (corrupt, another schema,
    /// another namespace, a broken binding or wire). It is never sent;
    /// it keeps the create gate closed until it is acknowledged.
    case unreadable
}

/// Failures of the pending-order store. Any of them means the intent is
/// NOT durably persisted, so a create that depends on it must not be
/// sent.
enum PendingOrderStoreError: Error, Equatable {
    /// A system call failed with ``errno``.
    case io(operation: String, errno: Int32)
    /// ``F_FULLFSYNC`` failed, including where the file system does not
    /// support it.
    case syncFailed(errno: Int32)
    /// The record handed to the store does not verify: its wire does not
    /// hash to ``wireSha256``, holds a duplicate JSON key, or carries
    /// another key or wallet than the record.
    case invalidRecord
    /// Reading the slot failed for a reason other than its absence,
    /// such as a file protected until first unlock. The slot is
    /// "locked", not unreadable: the create gate stays closed and the
    /// load is retried later.
    case readFailed(String)
}

/// Flushes a file or directory descriptor to stable storage.
protocol DurableSyncing: Sendable {
    func sync(descriptor: Int32, path: String) throws
}

/// ``F_FULLFSYNC``, failing closed.
///
/// Darwin ``fsync(2)`` hands the data to the drive but does not flush
/// the drive's cache, so only ``F_FULLFSYNC`` survives power loss. A
/// file system that refuses it (``ENOTSUP``, ``EINVAL``) cannot give
/// that guarantee, so the sync throws there too and the create is not
/// sent; there is deliberately no plain-``fsync`` fallback. APFS, where
/// Application Support lives on every supported device, implements
/// ``F_FULLFSYNC`` for files and directories. The system call is
/// injectable; it returns `0` or an ``errno``.
struct FullFsyncSyncer: DurableSyncing {
    let fullSync: @Sendable (Int32) -> Int32

    init(fullSync: @escaping @Sendable (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) == -1 ? errno : 0 }) {
        self.fullSync = fullSync
    }

    func sync(descriptor: Int32, path: String) throws {
        let result = fullSync(descriptor)
        guard result == 0 else {
            throw PendingOrderStoreError.syncFailed(errno: result)
        }
    }
}

/// Permission to send one create, ONCE: the namespace, key and exact
/// wire of a record the store has just written durably.
///
/// Only the store can mint one, from
/// ``PendingOrderStore/reserveIfEmpty(_:)`` for a first send or
/// ``PendingOrderStore/rearm(_:key:)`` for a retry, and
/// ``APIClient/createOrder(_:pin:)`` accepts nothing else. A record that
/// was merely loaded (for example one left behind by a write whose
/// directory sync failed) can therefore never be sent without a fresh
/// durable rewrite. The token is spent by its first use: one token is
/// one logical attempt (its internal 401 replay included), so a lost
/// response can never be followed by a second send that still claims to
/// be a first attempt, whose refusal would wrongly read as definitive.
final class DurableCreate: Sendable {
    let namespace: PendingOrderNamespace
    let idempotencyKey: String
    let wire: Data
    /// The scope the order was reviewed in; the request is built only
    /// while the signed-in user still holds it.
    let scope: PendingOrderRecord.Scope
    /// Whether an earlier attempt with this key may have reached the
    /// backend; pass it to ``CreateOrderClassifier/classifyCreate(_:isRetry:)``.
    let isRetry: Bool
    private let spent = Mutex(false)

    fileprivate init(record: PendingOrderRecord, isRetry: Bool) {
        self.namespace = PendingOrderNamespace(record: record)
        self.idempotencyKey = record.idempotencyKey
        self.wire = record.wire
        self.scope = record.scope
        self.isRetry = isRetry
    }

    /// Spend the token. Returns `true` exactly once; every later call,
    /// from any thread, returns `false`.
    func consume() -> Bool {
        spent.withLock { spent in
            guard !spent else { return false }
            spent = true
            return true
        }
    }

    /// Whether ``consume()`` has already succeeded.
    var isSpent: Bool {
        spent.withLock { $0 }
    }
}

/// Durable, per-namespace store of the one create intent that may be in
/// flight for a backend and user (snapper-ios #258).
///
/// Layout: ``<root>/orders/pending-create-v1-<sha256(namespace)>.bin``,
/// where ``root`` is Application Support in production. ``orders/`` has
/// the ``completeUntilFirstUserAuthentication`` protection class, which
/// every slot file also gets, so a settle written after the user locks
/// the phone mid-POST still succeeds; and it is excluded from backup,
/// so a record never moves to another device. There is no cipher layer:
/// the record holds order parameters, not credentials (plan section 6.2).
///
/// Every write is ``open(tmp)`` → write all → full sync → ``rename`` →
/// a full sync of EVERY directory from ``orders/`` up to and including
/// ``anchor`` (``root``'s parent by default: ``Library``, which the
/// system creates and the store never does), and any failing step
/// throws. The whole chain is synced on every write, not only after
/// creating a directory, so a directory whose ``mkdir`` succeeded but
/// whose parent sync failed is made durable by the next write, also
/// after a relaunch. The store creates nothing above ``anchor``; a
/// missing anchor fails the write. A throw
/// after the rename may leave the new record in place; a later load
/// shows it as an intent that may have been sent, and it can only be
/// sent again after ``rearm(_:key:)`` rewrites it durably.
///
/// All file I/O runs on ONE process-wide serial queue, never on the
/// main thread or the cooperative pool. Each read-check-write operation
/// (``reserveIfEmpty``, ``replace``, ``delete``) runs as a single block
/// on that queue, so two callers can never both see an empty slot. The
/// actor itself holds only the in-memory namespace claims.
actor PendingOrderStore {
    static let shared = PendingOrderStore(
        root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    )

    private static let ioQueue = DispatchQueue(label: "com.snapper.pending-order-store.io", qos: .userInitiated)

    private let files: PendingOrderFiles
    private var claims: Set<PendingOrderNamespace> = []

    /// ``protect`` applies the Data Protection class to ``orders/`` and
    /// to each slot file before it is renamed into place; it is a seam
    /// because the simulator neither enforces nor reports the class.
    /// ``anchor`` is the existing ancestor of ``root`` the sync chain
    /// ends at; it defaults to ``root``'s parent.
    init(
        root: URL,
        anchor: URL? = nil,
        syncer: DurableSyncing = FullFsyncSyncer(),
        protect: @escaping @Sendable (URL) throws -> Void = PendingOrderFiles.applyProtection
    ) {
        files = PendingOrderFiles(
            root: root,
            anchor: anchor ?? root.deletingLastPathComponent(),
            syncer: syncer,
            protect: protect
        )
    }

    /// The ``orders/`` directory the slots live in.
    nonisolated var ordersDirectory: URL {
        files.ordersDirectory
    }

    /// Read and verify ``namespace``'s slot. Throws
    /// ``PendingOrderStoreError/readFailed(_:)`` when the file exists but
    /// cannot be read now; that is not ``PendingOrderSlot/unreadable``.
    func load(_ namespace: PendingOrderNamespace) async throws -> PendingOrderSlot {
        try await perform { try $0.read(namespace) }
    }

    /// Persist ``record`` if its namespace's slot is empty and return the
    /// permission to send it once. Returns `nil`, and writes nothing,
    /// when the slot holds a record or an unreadable file. Throws
    /// ``PendingOrderStoreError/invalidRecord``, writing nothing, when
    /// ``record`` does not verify, including when its backend is not an
    /// already-normalized ``http``/``https`` URL with a host, so an
    /// undispatchable backend never occupies a slot. Throws when the
    /// write fails; nothing may be sent then.
    func reserveIfEmpty(_ record: PendingOrderRecord) async throws -> DurableCreate? {
        guard PendingOrderFiles.verifies(record) else {
            throw PendingOrderStoreError.invalidRecord
        }
        return try await perform { files in
            let namespace = PendingOrderNamespace(record: record)
            guard try files.read(namespace) == .empty else { return nil }
            try files.write(record, in: namespace)
            return DurableCreate(record: record, isRetry: false)
        }
    }

    /// Rewrite the record holding ``key`` durably, as ``sending`` with one
    /// more attempt (saturating at ``Int.max`` instead of trapping), and
    /// return the permission to send it again. This is
    /// the only way to resend a record: a load proves nothing about
    /// durability. Returns `nil`, writing nothing, when the slot does not
    /// hold a verified record with ``key`` or the record is already
    /// submitted. Throws when the rewrite fails; nothing may be sent then.
    func rearm(_ namespace: PendingOrderNamespace, key: String) async throws -> DurableCreate? {
        try await perform { files in
            guard case .record(var record) = try files.read(namespace),
                  record.idempotencyKey == key,
                  !record.alreadySubmitted else {
                return nil
            }
            record.phase = .sending
            record.attempts = record.attempts.addingReportingOverflow(1).overflow ? Int.max : record.attempts + 1
            try files.write(record, in: namespace)
            return DurableCreate(record: record, isRetry: true)
        }
    }

    /// Overwrite the slot with ``record`` only while it holds the same
    /// intent: the same key and the same wire. ``alreadySubmitted`` is
    /// never downgraded and ``attempts`` never decreases. Returns `false`
    /// when the slot is empty, unreadable or holds another intent, and
    /// throws ``PendingOrderStoreError/invalidRecord`` when ``record``
    /// does not verify.
    func replace(_ record: PendingOrderRecord) async throws -> Bool {
        guard PendingOrderFiles.verifies(record) else {
            throw PendingOrderStoreError.invalidRecord
        }
        return try await perform { files in
            let namespace = PendingOrderNamespace(record: record)
            guard case .record(let current) = try files.read(namespace),
                  current.idempotencyKey == record.idempotencyKey,
                  current.wireSha256 == record.wireSha256 else {
                return false
            }
            var merged = record
            merged.alreadySubmitted = current.alreadySubmitted || record.alreadySubmitted
            merged.attempts = max(current.attempts, record.attempts)
            try files.write(merged, in: namespace)
            return true
        }
    }

    /// Remove ``namespace``'s slot. With a ``key``, only a verified record
    /// carrying that key is removed; with `nil`, only an unreadable file
    /// is. Returns whether a file was removed.
    func delete(_ namespace: PendingOrderNamespace, key: String?) async throws -> Bool {
        try await perform { files in
            switch try files.read(namespace) {
            case .record(let current) where current.idempotencyKey == key:
                try files.remove(namespace)
                return true
            case .unreadable where key == nil:
                try files.remove(namespace)
                return true
            default:
                return false
            }
        }
    }

    /// Make an empty slot durably empty: when ``namespace``'s slot reads
    /// empty, full-sync ``orders/`` so an earlier unlink whose directory
    /// sync failed cannot come back after a power loss, and return `true`.
    /// Returns `false`, syncing nothing, when the slot holds a record or an
    /// unreadable file; throws when the sync fails. A missing ``orders/``
    /// holds nothing to sync.
    func confirmEmpty(_ namespace: PendingOrderNamespace) async throws -> Bool {
        try await perform { try $0.syncEmpty(namespace) }
    }

    /// Take the in-memory claim on ``namespace``. Send, Retry,
    /// Acknowledge and Clear each hold it while they run, so they
    /// exclude each other across view-model instances. Returns `false`
    /// when it is already held.
    func claim(_ namespace: PendingOrderNamespace) -> Bool {
        claims.insert(namespace).inserted
    }

    /// Give up the claim taken by ``claim(_:)``.
    func release(_ namespace: PendingOrderNamespace) {
        claims.remove(namespace)
    }

    /// Whether ``namespace`` is claimed.
    func isClaimed(_ namespace: PendingOrderNamespace) -> Bool {
        claims.contains(namespace)
    }

    private func perform<T: Sendable>(
        _ work: @escaping @Sendable (PendingOrderFiles) throws -> T
    ) async throws -> T {
        let files = files
        return try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
                continuation.resume(with: Result { try work(files) })
            }
        }
    }
}

extension PendingOrderNamespace {
    /// The namespace ``record`` claims to belong to.
    init(record: PendingOrderRecord) {
        self.backend = record.backend
        self.identity = record.identity
    }
}

/// The store's synchronous file layer. Only ever called on the store's
/// serial I/O queue.
struct PendingOrderFiles: Sendable {
    static let schema = 1

    /// Readable after the first unlock since boot, even while the
    /// device is locked: a settle written after the user locks the
    /// phone mid-POST, or a load during an early relaunch, still works.
    static let protectionClass = FileProtectionType.completeUntilFirstUserAuthentication

    let root: URL
    let anchor: URL
    let ordersDirectory: URL
    /// ``orders/``, ``root``, ..., ``anchor``: every directory a write
    /// syncs, bottom-up.
    let directoryChain: [URL]
    let syncer: DurableSyncing
    let protect: @Sendable (URL) throws -> Void

    init(root: URL, anchor: URL, syncer: DurableSyncing, protect: @escaping @Sendable (URL) throws -> Void) {
        self.root = root
        self.anchor = anchor.standardizedFileURL
        let orders = root.appendingPathComponent("orders", isDirectory: true)
        self.ordersDirectory = orders
        self.directoryChain = Self.chain(from: orders.standardizedFileURL, to: anchor.standardizedFileURL)
        self.syncer = syncer
        self.protect = protect
    }

    /// ``directory`` and each parent up to and including ``anchor``. Stops
    /// at the file-system root if ``anchor`` is not an ancestor.
    static func chain(from directory: URL, to anchor: URL) -> [URL] {
        var chain: [URL] = []
        var cursor = directory
        while cursor.path != anchor.path, cursor.pathComponents.count > 1 {
            chain.append(cursor)
            cursor = cursor.deletingLastPathComponent().standardizedFileURL
        }
        chain.append(cursor)
        return chain
    }

    /// Give ``url`` the ``protectionClass``.
    static func applyProtection(_ url: URL) throws {
        try FileManager.default.setAttributes([.protectionKey: protectionClass], ofItemAtPath: url.path)
    }

    /// The on-disk form of a slot.
    private struct StoredSlot: Codable {
        let schema: Int
        let binding: String
        let record: PendingOrderRecord
    }

    /// The fields of the wire body the store checks against the record.
    private struct WireKeys: Decodable {
        struct Payload: Decodable {
            let idempotencyKey: String?
            let walletPublicId: String?

            enum CodingKeys: String, CodingKey {
                case idempotencyKey = "idempotency_key"
                case walletPublicId = "wallet_public_id"
            }
        }

        let payload: Payload
    }

    /// Hash over the namespace, the key and the wire hash. It ties a
    /// slot's contents to the namespace it was written for, in place of
    /// a cipher's associated data.
    static func binding(namespace: PendingOrderNamespace, record: PendingOrderRecord) -> String {
        let material = "pending-create-v1\n\(namespace.key)\n\(record.idempotencyKey)\n\(record.wireSha256)"
        return PendingOrderDigest.sha256Hex(Data(material.utf8))
    }

    /// Whether ``record``'s backend is already in normalized form (an
    /// ``http``/``https`` URL with a host, see
    /// ``PendingOrderNamespace/normalizedBackend(_:)``) and its identity
    /// is not empty, its wire hashes to its ``wireSha256``, has no
    /// duplicate JSON key anywhere (so no reader can pick another
    /// ``payload``, wallet or key than the one checked here), and
    /// carries the record's key and wallet.
    static func verifies(_ record: PendingOrderRecord) -> Bool {
        guard !record.identity.isEmpty,
              PendingOrderNamespace.normalizedBackend(record.backend) == record.backend,
              let wire = record.verifiedWire,
              StrictJSON.isFreeOfDuplicateKeys(wire),
              let keys = try? JSONDecoder().decode(WireKeys.self, from: wire) else {
            return false
        }
        return keys.payload.idempotencyKey == record.idempotencyKey && keys.payload.walletPublicId == record.wallet
    }

    func slotURL(_ namespace: PendingOrderNamespace) -> URL {
        ordersDirectory.appendingPathComponent(namespace.fileName, isDirectory: false)
    }

    func read(_ namespace: PendingOrderNamespace) throws -> PendingOrderSlot {
        let data: Data
        do {
            data = try Data(contentsOf: slotURL(namespace))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .empty
        } catch {
            throw PendingOrderStoreError.readFailed(String(describing: error))
        }
        guard StrictJSON.isFreeOfDuplicateKeys(data),
              let stored = try? JSONDecoder().decode(StoredSlot.self, from: data),
              stored.schema == Self.schema,
              stored.record.namespaceKey == namespace.key,
              stored.binding == Self.binding(namespace: namespace, record: stored.record),
              Self.verifies(stored.record) else {
            return .unreadable
        }
        return .record(stored.record)
    }

    func write(_ record: PendingOrderRecord, in namespace: PendingOrderNamespace) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let stored = StoredSlot(
            schema: Self.schema,
            binding: Self.binding(namespace: namespace, record: record),
            record: record
        )
        try writeDurably(try encoder.encode(stored), to: slotURL(namespace))
    }

    func remove(_ namespace: PendingOrderNamespace) throws {
        guard unlink(slotURL(namespace).path) == 0 || errno == ENOENT else {
            throw PendingOrderStoreError.io(operation: "unlink", errno: errno)
        }
        try syncDirectory(ordersDirectory)
    }

    func syncEmpty(_ namespace: PendingOrderNamespace) throws -> Bool {
        guard try read(namespace) == .empty else { return false }
        guard FileManager.default.fileExists(atPath: ordersDirectory.path) else { return true }
        try syncDirectory(ordersDirectory)
        return true
    }

    private func writeDurably(_ data: Data, to destination: URL) throws {
        try prepareDirectory()
        let temporary = ordersDirectory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw PendingOrderStoreError.io(operation: "open", errno: errno)
        }
        var renamed = false
        defer {
            if !renamed {
                unlink(temporary.path)
            }
        }
        do {
            try protect(temporary)
            try Self.writeAll(data, to: descriptor)
            try syncer.sync(descriptor: descriptor, path: temporary.path)
        } catch {
            close(descriptor)
            throw error
        }
        guard close(descriptor) == 0 else {
            throw PendingOrderStoreError.io(operation: "close", errno: errno)
        }
        guard rename(temporary.path, destination.path) == 0 else {
            throw PendingOrderStoreError.io(operation: "rename", errno: errno)
        }
        renamed = true
        for directory in directoryChain {
            try syncDirectory(directory)
        }
    }

    /// Create ``orders/`` and any missing directory between it and
    /// ``anchor`` (never above it: a missing anchor throws), and (re)apply
    /// the protection class and the backup exclusion every time, so a
    /// directory created by an older build is brought in line. The new
    /// entries become durable through the chain sync at the end of every
    /// write.
    private func prepareDirectory() throws {
        guard FileManager.default.fileExists(atPath: anchor.path) else {
            throw PendingOrderStoreError.io(operation: "anchor", errno: ENOENT)
        }
        try FileManager.default.createDirectory(
            at: ordersDirectory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: Self.protectionClass]
        )
        try protect(ordersDirectory)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directory = ordersDirectory
        try directory.setResourceValues(values)
    }

    private func syncDirectory(_ directory: URL) throws {
        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw PendingOrderStoreError.io(operation: "open", errno: errno)
        }
        defer { close(descriptor) }
        try syncer.sync(descriptor: descriptor, path: directory.path)
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard var pointer = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let written = Darwin.write(descriptor, pointer, remaining)
                if written < 0 {
                    guard errno == EINTR else {
                        throw PendingOrderStoreError.io(operation: "write", errno: errno)
                    }
                    continue
                }
                remaining -= written
                pointer += written
            }
        }
    }
}
