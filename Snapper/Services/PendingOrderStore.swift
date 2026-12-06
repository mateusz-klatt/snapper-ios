import Foundation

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
    /// ``F_FULLFSYNC`` and the ``fsync`` fallback both failed.
    case syncFailed(errno: Int32)
    /// The record handed to ``PendingOrderStore/reserveIfEmpty(_:)``
    /// does not verify: its wire does not hash to ``wireSha256``, or the
    /// wire's key or wallet differs from the record's.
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

/// ``F_FULLFSYNC`` with an ``fsync`` fallback.
///
/// Darwin ``fsync(2)`` hands the data to the drive but does not flush
/// the drive's cache, so only ``F_FULLFSYNC`` survives power loss. Some
/// file systems refuse it (``ENOTSUP``, ``EINVAL``); there, and only
/// there, plain ``fsync`` is the best available. The system calls are
/// injectable so both paths are testable; each returns `0` or an
/// ``errno``.
struct FullFsyncSyncer: DurableSyncing {
    let fullSync: @Sendable (Int32) -> Int32
    let plainSync: @Sendable (Int32) -> Int32

    init(
        fullSync: @escaping @Sendable (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) == -1 ? errno : 0 },
        plainSync: @escaping @Sendable (Int32) -> Int32 = { fsync($0) == -1 ? errno : 0 }
    ) {
        self.fullSync = fullSync
        self.plainSync = plainSync
    }

    func sync(descriptor: Int32, path: String) throws {
        let full = fullSync(descriptor)
        guard full != 0 else { return }
        guard full == ENOTSUP || full == EINVAL else {
            throw PendingOrderStoreError.syncFailed(errno: full)
        }
        let plain = plainSync(descriptor)
        guard plain == 0 else {
            throw PendingOrderStoreError.syncFailed(errno: plain)
        }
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
/// full sync of ``orders/`` → full sync of ``root``, and any failing
/// step throws. A throw after the rename may leave the new record in
/// place; it is then found on the next load as an intent that may have
/// been sent, which is the safe reading.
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
    init(
        root: URL,
        syncer: DurableSyncing = FullFsyncSyncer(),
        protect: @escaping @Sendable (URL) throws -> Void = PendingOrderFiles.applyProtection
    ) {
        files = PendingOrderFiles(root: root, syncer: syncer, protect: protect)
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

    /// Persist ``record`` if its namespace's slot is empty. Returns
    /// `false`, and writes nothing, when the slot holds a record or an
    /// unreadable file. Throws when ``record`` does not verify or the
    /// write fails; a create must then not be sent.
    func reserveIfEmpty(_ record: PendingOrderRecord) async throws -> Bool {
        guard PendingOrderFiles.verifies(record) else {
            throw PendingOrderStoreError.invalidRecord
        }
        return try await perform { files in
            let namespace = PendingOrderNamespace(record: record)
            guard try files.read(namespace) == .empty else { return false }
            try files.write(record, in: namespace)
            return true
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
    let ordersDirectory: URL
    let syncer: DurableSyncing
    let protect: @Sendable (URL) throws -> Void

    init(root: URL, syncer: DurableSyncing, protect: @escaping @Sendable (URL) throws -> Void) {
        self.root = root
        self.ordersDirectory = root.appendingPathComponent("orders", isDirectory: true)
        self.syncer = syncer
        self.protect = protect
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

    /// Whether ``record``'s wire hashes to its ``wireSha256`` and carries
    /// its key and wallet.
    static func verifies(_ record: PendingOrderRecord) -> Bool {
        guard let wire = record.verifiedWire,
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
        guard let stored = try? JSONDecoder().decode(StoredSlot.self, from: data),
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
        try syncDirectory(ordersDirectory)
        try syncDirectory(root)
    }

    /// Create ``orders/`` (and ``root``) when missing, and (re)apply the
    /// protection class and the backup exclusion every time, so a
    /// directory created by an older build is brought in line.
    private func prepareDirectory() throws {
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
