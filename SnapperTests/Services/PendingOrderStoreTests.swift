import XCTest
@testable import Snapper

/// ``PendingOrderStore``: one durable create intent per backend and
/// user, written atomically and durably, checked three ways against its
/// namespace, and never touched from the main thread (snapper-ios #258).
@MainActor
final class PendingOrderStoreTests: XCTestCase {

    /// XCTest makes one instance per test, so every test gets its own
    /// directory.
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("PendingOrderStoreTests-\(UUID().uuidString)", isDirectory: true)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }


    func testReserveIfEmptyPersistsTheExactRecord() async throws {
        let store = PendingOrderStore(root: root)
        let record = PendingOrderFixture.record()

        let reserved = try await store.reserveIfEmpty(record)
        let slot = try await PendingOrderStore(root: root).load(PendingOrderFixture.namespace)

        XCTAssertEqual(reserved?.wire, record.wire)
        XCTAssertEqual(reserved?.idempotencyKey, "key-1")
        XCTAssertEqual(reserved?.namespace, PendingOrderFixture.namespace)
        XCTAssertEqual(reserved?.isRetry, false)
        XCTAssertEqual(slot, .record(record), "A fresh store instance must read back the same record.")
        guard case .record(let loaded) = slot else { return }
        XCTAssertEqual(loaded.verifiedWire, PendingOrderFixture.wire(), "The wire bytes must round-trip exactly.")
        XCTAssertEqual(loaded.phase, .sending)
        XCTAssertEqual(loaded.permissions, ["create:orders", "read:orders"], "Permissions are stored sorted.")
    }

    func testLoadOfAnEmptySlotIsEmpty() async throws {
        let slot = try await PendingOrderStore(root: root).load(PendingOrderFixture.namespace)

        XCTAssertEqual(slot, .empty)
    }

    func testReserveIfEmptyRefusesAnOccupiedSlot() async throws {
        let store = PendingOrderStore(root: root)
        let first = PendingOrderFixture.record(key: "key-1")
        _ = try await store.reserveIfEmpty(first)

        let second = try await store.reserveIfEmpty(PendingOrderFixture.record(key: "key-2"))
        let slot = try await store.load(PendingOrderFixture.namespace)

        XCTAssertNil(second)
        XCTAssertEqual(slot, .record(first), "The first intent must survive a second reserve.")
    }

    func testReserveIfEmptyRefusesAnUnreadableSlot() async throws {
        let store = PendingOrderStore(root: root)
        try writeRaw(Data("garbage".utf8), for: PendingOrderFixture.namespace)

        let reserved = try await store.reserveIfEmpty(PendingOrderFixture.record())

        XCTAssertNil(reserved)
        let slot = try await store.load(PendingOrderFixture.namespace)
        XCTAssertEqual(slot, .unreadable)
    }

    func testConcurrentReservesLetExactlyOneWin() async throws {
        let store = PendingOrderStore(root: root)

        let results = try await withThrowingTaskGroup(of: Bool.self) { group in
            for index in 0..<8 {
                group.addTask {
                    try await store.reserveIfEmpty(PendingOrderFixture.record(key: "key-\(index)")) != nil
                }
            }
            var collected: [Bool] = []
            for try await result in group {
                collected.append(result)
            }
            return collected
        }

        XCTAssertEqual(results.filter { $0 }.count, 1)
    }

    func testReserveRejectsARecordWhoseWireDoesNotVerify() async throws {
        let store = PendingOrderStore(root: root)
        let wrongKey = PendingOrderFixture.record(key: "key-1", wire: PendingOrderFixture.wire(key: "other"))
        let wrongWallet = PendingOrderFixture.record(wire: PendingOrderFixture.wire(wallet: "wallet-2"))
        let notJSON = PendingOrderFixture.record(wire: Data("not json".utf8))

        for record in [wrongKey, wrongWallet, notJSON] {
            do {
                _ = try await store.reserveIfEmpty(record)
                XCTFail("A record whose wire does not verify must not be reserved.")
            } catch {
                XCTAssertEqual(error as? PendingOrderStoreError, .invalidRecord)
            }
        }
        let slot = try await store.load(PendingOrderFixture.namespace)
        XCTAssertEqual(slot, .empty)
    }

    func testReplaceUpdatesOnlyTheSameIntent() async throws {
        let store = PendingOrderStore(root: root)
        let record = PendingOrderFixture.record()
        _ = try await store.reserveIfEmpty(record)
        var unknown = record
        unknown.phase = .unknown
        unknown.attempts = 1

        let replaced = try await store.replace(unknown)
        let otherKey = try await store.replace(PendingOrderFixture.record(key: "key-2"))
        let slot = try await store.load(PendingOrderFixture.namespace)

        XCTAssertTrue(replaced)
        XCTAssertFalse(otherKey, "A record with another key must not overwrite the slot.")
        XCTAssertEqual(slot, .record(unknown))
    }

    func testReplaceRefusesAnEmptySlot() async throws {
        let replaced = try await PendingOrderStore(root: root).replace(PendingOrderFixture.record())

        XCTAssertFalse(replaced)
        let slot = try await PendingOrderStore(root: root).load(PendingOrderFixture.namespace)
        XCTAssertEqual(slot, .empty)
    }

    func testReplaceRefusesTheSameKeyWithOtherBytes() async throws {
        let store = PendingOrderStore(root: root)
        let record = PendingOrderFixture.record()
        _ = try await store.reserveIfEmpty(record)
        var padded = PendingOrderFixture.wire()
        padded.append(Data(" ".utf8))
        let rewired = PendingOrderFixture.record(wire: padded)

        let replaced = try await store.replace(rewired)

        XCTAssertFalse(replaced, "The bytes stored for a key must never change.")
        let slot = try await store.load(PendingOrderFixture.namespace)
        XCTAssertEqual(slot, .record(record))
    }

    func testReplaceRejectsARecordWhoseWireDoesNotVerify() async throws {
        let store = PendingOrderStore(root: root)
        let record = PendingOrderFixture.record()
        _ = try await store.reserveIfEmpty(record)
        let otherWallet = PendingOrderRecord(
            namespace: PendingOrderFixture.namespace,
            scope: PendingOrderRecord.Scope(
                username: "alice",
                delegate: nil,
                desk: "desk-1",
                wallet: "wallet-2",
                walletLabel: nil,
                permissions: []
            ),
            idempotencyKey: "key-1",
            wire: PendingOrderFixture.wire(),
            createdAt: record.createdAt
        )

        do {
            _ = try await store.replace(otherWallet)
            XCTFail("A record whose wallet differs from its wire must not be written.")
        } catch {
            XCTAssertEqual(error as? PendingOrderStoreError, .invalidRecord)
        }
        let slot = try await store.load(PendingOrderFixture.namespace)
        XCTAssertEqual(slot, .record(record))
    }

    func testReplaceNeverDowngradesAlreadySubmittedOrAttempts() async throws {
        let store = PendingOrderStore(root: root)
        var record = PendingOrderFixture.record()
        _ = try await store.reserveIfEmpty(record)
        record.alreadySubmitted = true
        record.attempts = 2
        _ = try await store.replace(record)
        var stale = record
        stale.alreadySubmitted = false
        stale.attempts = 1
        stale.phase = .unknown

        _ = try await store.replace(stale)
        let slot = try await store.load(PendingOrderFixture.namespace)

        guard case .record(let loaded) = slot else {
            return XCTFail("Expected a record, got \(slot).")
        }
        XCTAssertTrue(loaded.alreadySubmitted)
        XCTAssertEqual(loaded.attempts, 2)
        XCTAssertEqual(loaded.phase, .unknown)
    }

    func testDeleteRemovesOnlyTheMatchingKey() async throws {
        let store = PendingOrderStore(root: root)
        _ = try await store.reserveIfEmpty(PendingOrderFixture.record())

        let wrongKey = try await store.delete(PendingOrderFixture.namespace, key: "key-2")
        let nilKey = try await store.delete(PendingOrderFixture.namespace, key: nil)
        let afterRefusals = try await store.load(PendingOrderFixture.namespace)
        let deleted = try await store.delete(PendingOrderFixture.namespace, key: "key-1")
        let again = try await store.delete(PendingOrderFixture.namespace, key: "key-1")
        let afterDelete = try await store.load(PendingOrderFixture.namespace)

        XCTAssertFalse(wrongKey)
        XCTAssertFalse(nilKey, "A nil key deletes only an unreadable slot.")
        XCTAssertEqual(afterRefusals, .record(PendingOrderFixture.record()))
        XCTAssertTrue(deleted)
        XCTAssertFalse(again)
        XCTAssertEqual(afterDelete, .empty)
    }

    func testNilKeyDeletesAnUnreadableSlot() async throws {
        let store = PendingOrderStore(root: root)
        try writeRaw(Data("garbage".utf8), for: PendingOrderFixture.namespace)

        let withKey = try await store.delete(PendingOrderFixture.namespace, key: "key-1")
        let withoutKey = try await store.delete(PendingOrderFixture.namespace, key: nil)
        let slot = try await store.load(PendingOrderFixture.namespace)

        XCTAssertFalse(withKey)
        XCTAssertTrue(withoutKey)
        XCTAssertEqual(slot, .empty)
    }


    func testAnotherUserOrBackendSeesNothing() async throws {
        let store = PendingOrderStore(root: root)
        _ = try await store.reserveIfEmpty(PendingOrderFixture.record())
        let otherUser = try XCTUnwrap(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002"))
        let otherBackend = try XCTUnwrap(PendingOrderNamespace(baseURL: "https://other.example/api", identity: PendingOrderFixture.identity))
        let otherPath = try XCTUnwrap(PendingOrderNamespace(baseURL: "https://backend.example/other", identity: PendingOrderFixture.identity))

        let userSlot = try await store.load(otherUser)
        let backendSlot = try await store.load(otherBackend)
        let pathSlot = try await store.load(otherPath)

        XCTAssertEqual(userSlot, .empty)
        XCTAssertEqual(backendSlot, .empty)
        XCTAssertEqual(pathSlot, .empty, "Another path on the same origin is another backend.")
    }

    func testARecordCopiedIntoAnotherNamespaceIsUnreadable() async throws {
        let store = PendingOrderStore(root: root)
        _ = try await store.reserveIfEmpty(PendingOrderFixture.record())
        let other = try XCTUnwrap(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002"))
        let bytes = try Data(contentsOf: slotURL(PendingOrderFixture.namespace))
        try writeRaw(bytes, for: other)

        let slot = try await store.load(other)

        XCTAssertEqual(slot, .unreadable, "The stored backend and user must match the namespace.")
    }

    func testABrokenBindingIsUnreadable() async throws {
        try await tamper { $0["binding"] = String(repeating: "0", count: 64) }
    }

    func testAnotherSchemaIsUnreadable() async throws {
        try await tamper { $0["schema"] = 2 }
    }

    func testAModifiedWireIsUnreadable() async throws {
        try await tamper { stored in
            var record = stored["record"] as? [String: Any] ?? [:]
            record["wire"] = PendingOrderFixture.wire(key: "key-9").base64EncodedString()
            stored["record"] = record
        }
    }

    func testARebindedWireWithAnotherKeyIsUnreadable() async throws {
        let forged = PendingOrderFixture.record(key: "key-1", wire: PendingOrderFixture.wire(key: "key-9"))
        try await tamper { stored in
            var record = stored["record"] as? [String: Any] ?? [:]
            record["wire"] = forged.wire.base64EncodedString()
            record["wireSha256"] = forged.wireSha256
            stored["record"] = record
            stored["binding"] = PendingOrderFiles.binding(namespace: PendingOrderFixture.namespace, record: forged)
        }
    }

    func testAFileThatCannotBeReadIsNotUnreadable() async throws {
        try FileManager.default.createDirectory(at: slotURL(PendingOrderFixture.namespace), withIntermediateDirectories: true)

        do {
            _ = try await PendingOrderStore(root: root).load(PendingOrderFixture.namespace)
            XCTFail("A read failure must throw, not report an unreadable record.")
        } catch {
            guard case .readFailed = error as? PendingOrderStoreError else {
                return XCTFail("Unexpected error \(error).")
            }
        }
    }

    func testNamespaceKeyFileNameAndNormalization() throws {
        let namespace = PendingOrderFixture.namespace
        let ipv6 = try XCTUnwrap(PendingOrderNamespace(baseURL: "http://[0:0:0:0:0:0:0:1]:8000/api", identity: "u"))
        let customPort = try XCTUnwrap(PendingOrderNamespace(baseURL: "https://backend.example:8443/api", identity: "u"))
        let rootPath = try XCTUnwrap(PendingOrderNamespace(baseURL: "https://backend.example/", identity: "u"))
        let queryAndFragment = try XCTUnwrap(PendingOrderNamespace(baseURL: "https://backend.example/api?x=1#top", identity: "u"))

        XCTAssertEqual(namespace.key, "https://backend.example/api|user-0001")
        XCTAssertEqual(namespace.fileName, "pending-create-v1-\(PendingOrderDigest.sha256Hex(Data(namespace.key.utf8))).bin")
        XCTAssertEqual(ipv6.backend, "http://[::1]:8000/api")
        XCTAssertEqual(customPort.backend, "https://backend.example:8443/api")
        XCTAssertEqual(rootPath.backend, "https://backend.example")
        XCTAssertEqual(queryAndFragment.backend, "https://backend.example/api")
        XCTAssertNil(PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: ""))
        XCTAssertNil(PendingOrderNamespace(baseURL: "/relative/only", identity: "u"))
        for invalid in ["ftp://backend.example/api", "https:///api", "mailto:ops@backend.example", "file:///tmp/api", "backend.example/api"] {
            XCTAssertNil(PendingOrderNamespace(baseURL: invalid, identity: "u"), invalid)
        }
    }

    /// Escapes are decoded BEFORE dot segments are removed, so an encoded
    /// ``..`` cannot survive as a segment a proxy would resolve later.
    func testEncodedDotSegmentsAreRemovedAfterDecoding() {
        let expectations = [
            "https://backend.example/a/%2e%2e/b": "https://backend.example/b",
            "https://backend.example/a/%2E%2E/b": "https://backend.example/b",
            "https://backend.example/a/./b": "https://backend.example/a/b",
            "https://backend.example/a/.%2e/b": "https://backend.example/b",
            "https://backend.example/a/%2E./b/%2e/": "https://backend.example/b",
            "https://backend.example/a/b/..": "https://backend.example/a",
            "https://backend.example/%2e%2e/%2e%2e/b": "https://backend.example/b",
            "https://backend.example/a/%2e%2ex/b": "https://backend.example/a/..x/b",
        ]
        for (input, expected) in expectations {
            XCTAssertEqual(PendingOrderNamespace.normalizedBackend(input), expected, input)
        }
        XCTAssertEqual(PendingOrderNamespace.removingDotSegments("relative/../x"), "relative/../x")
    }

    /// RFC 3986 section 6.2.2: unreserved characters are decoded, other
    /// percent-encodings only upper-cased, and a stray ``%`` is kept.
    func testPercentEncodingNormalization() {
        XCTAssertEqual(PendingOrderNamespace.normalizedPercentEncoding("/team%2Da/%7euser"), "/team-a/~user")
        XCTAssertEqual(PendingOrderNamespace.normalizedPercentEncoding("/a%2fb%3a"), "/a%2Fb%3A")
        XCTAssertEqual(PendingOrderNamespace.normalizedPercentEncoding("/100%/x%4"), "/100%/x%4")
        XCTAssertEqual(PendingOrderNamespace.normalizedPercentEncoding("/%zz%41%30%5F%2E"), "/%zzA0_.")
        XCTAssertEqual(
            PendingOrderNamespace.normalizedBackend("https://backend.example/team%2Da"),
            PendingOrderNamespace.normalizedBackend("https://backend.example/team-a")
        )
        XCTAssertNotEqual(
            PendingOrderNamespace.normalizedBackend("https://backend.example/a%2Fb"),
            PendingOrderNamespace.normalizedBackend("https://backend.example/a/b"),
            "An encoded slash is reserved and stays distinct."
        )
    }

    func testTwoBackendsOnOneOriginGetDifferentSlots() async throws {
        let first = try XCTUnwrap(PendingOrderNamespace(baseURL: "https://backend.example/team-a", identity: "u"))
        let second = try XCTUnwrap(PendingOrderNamespace(baseURL: "https://backend.example/team-b", identity: "u"))
        let firstRecord = PendingOrderFixture.record(namespace: first)
        let secondRecord = PendingOrderFixture.record(namespace: second)
        let store = PendingOrderStore(root: root)

        _ = try await store.reserveIfEmpty(firstRecord)
        let secondReserved = try await store.reserveIfEmpty(secondRecord)
        let firstSlot = try await store.load(first)
        let secondSlot = try await store.load(second)

        XCTAssertNotEqual(first.fileName, second.fileName)
        XCTAssertNotEqual(
            PendingOrderFiles.binding(namespace: first, record: firstRecord),
            PendingOrderFiles.binding(namespace: second, record: secondRecord)
        )
        XCTAssertNotNil(secondReserved, "Another path on the same origin is another backend with its own slot.")
        XCTAssertEqual(firstSlot, .record(firstRecord))
        XCTAssertEqual(secondSlot, .record(secondRecord))
    }

    func testEquivalentSpellingsShareOneSlot() async throws {
        let store = PendingOrderStore(root: root)
        let record = PendingOrderFixture.record()
        _ = try await store.reserveIfEmpty(record)
        let spellings = [
            "https://BACKEND.example/api",
            "HTTPS://backend.example:443/api",
            "https://backend.example/api/",
            "https://Backend.Example:443/api/",
            "https://backend.example/%61pi",
            "https://backend.example/a%70i/",
            "https://backend.example/x/../api",
            "https://backend.example/./api",
            "https://backend.example/x/%2e%2e/api",
            "https://backend.example/x/%2E%2E/api",
            "https://backend.example/x/.%2E/api",
            "https://backend.example/%2e/api",
        ]

        for spelling in spellings {
            let namespace = try XCTUnwrap(PendingOrderNamespace(baseURL: spelling, identity: PendingOrderFixture.identity))
            let slot = try await store.load(namespace)

            XCTAssertEqual(namespace, PendingOrderFixture.namespace, spelling)
            XCTAssertEqual(namespace.fileName, PendingOrderFixture.namespace.fileName, spelling)
            XCTAssertEqual(slot, .record(record), spelling)
        }
    }


    func testOrdersDirectoryAndEverySlotFileGetTheProtectionClass() async throws {
        let protected = PathRecorder()
        let store = PendingOrderStore(root: root, protect: { url in
            protected.append(url.path)
            try PendingOrderFiles.applyProtection(url)
        })
        let orders = store.ordersDirectory.path

        _ = try await store.reserveIfEmpty(PendingOrderFixture.record())

        let paths = protected.paths
        XCTAssertEqual(PendingOrderFiles.protectionClass, .completeUntilFirstUserAuthentication)
        XCTAssertEqual(paths.count, 2)
        XCTAssertEqual(paths.first, orders)
        XCTAssertTrue(paths.last?.hasPrefix(orders + "/.") == true, "The file is protected before its rename.")
    }

    func testAFailingProtectionFailsTheWrite() async throws {
        let store = PendingOrderStore(root: root, protect: { url in
            guard url.lastPathComponent != "orders" else { return }
            throw CocoaError(.fileWriteNoPermission)
        })

        do {
            _ = try await store.reserveIfEmpty(PendingOrderFixture.record())
            XCTFail("A write whose file cannot be protected must fail.")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission)
        }
        let slot = try await store.load(PendingOrderFixture.namespace)
        XCTAssertEqual(slot, .empty)
    }

    func testOrdersDirectoryIsExcludedFromBackupAndSlotFilesAreOwnerOnly() async throws {
        let store = PendingOrderStore(root: root)
        _ = try await store.reserveIfEmpty(PendingOrderFixture.record())

        let values = try store.ordersDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: slotURL(PendingOrderFixture.namespace).path)

        XCTAssertEqual(values.isExcludedFromBackup, true)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testEveryWriteFullySyncsTheFileOrdersAndItsParentOffTheMainThread() async throws {
        let syncer = RecordingSyncer()
        let store = PendingOrderStore(root: root, syncer: syncer)
        let orders = store.ordersDirectory.path
        var record = PendingOrderFixture.record()

        _ = try await store.reserveIfEmpty(record)
        record.phase = .unknown
        _ = try await store.replace(record)
        _ = try await store.delete(PendingOrderFixture.namespace, key: "key-1")

        let calls = syncer.calls
        XCTAssertEqual(
            calls.map(\.target),
            [.file, .orders, .root, .root, .file, .orders, .root, .root, .orders],
            "Every write syncs the file, then orders/, root and the anchor; a delete syncs orders/."
        )
        XCTAssertEqual(calls[2].path, root.standardizedFileURL.path)
        XCTAssertEqual(calls[3].path, root.deletingLastPathComponent().standardizedFileURL.path)
        XCTAssertEqual(calls[6].path, root.standardizedFileURL.path, "The chain is synced again on a write to existing directories.")
        XCTAssertEqual(calls[7].path, root.deletingLastPathComponent().standardizedFileURL.path)
        XCTAssertTrue(calls.filter { $0.target == .file }.allSatisfy { $0.path.hasPrefix(orders + "/.") })
        XCTAssertTrue(calls.allSatisfy { !$0.onMainThread }, "Store I/O must never run on the main thread.")
    }

    func testAFailingFileSyncThrowsAndLeavesNoRecord() async throws {
        let store = PendingOrderStore(root: root, syncer: RecordingSyncer(failing: .file))

        do {
            _ = try await store.reserveIfEmpty(PendingOrderFixture.record())
            XCTFail("A failed sync must fail the reserve.")
        } catch {
            XCTAssertEqual(error as? PendingOrderStoreError, .syncFailed(errno: EIO))
        }
        let slot = try await store.load(PendingOrderFixture.namespace)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.ordersDirectory.path)
        XCTAssertEqual(slot, .empty)
        XCTAssertEqual(leftovers, [], "The temporary file must be removed.")
    }

    func testAFailingDirectorySyncThrows() async throws {
        for target in [RecordingSyncer.Target.orders, .root] {
            let store = PendingOrderStore(root: root, syncer: RecordingSyncer(failing: target))
            do {
                _ = try await store.reserveIfEmpty(PendingOrderFixture.record(key: "key-\(target)"))
                XCTFail("A failed directory sync must fail the write.")
            } catch {
                XCTAssertEqual(error as? PendingOrderStoreError, .syncFailed(errno: EIO))
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// A directory sync that fails after the rename leaves the record
    /// visible and the slot occupied, but nothing may send it until a
    /// rearm rewrites it durably.
    func testARecordLeftByAFailedDirectorySyncNeedsADurableRearmBeforeSending() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("orders"), withIntermediateDirectories: true)
        let failing = PendingOrderStore(root: root, syncer: RecordingSyncer(failing: .orders))
        let record = PendingOrderFixture.record()
        do {
            _ = try await failing.reserveIfEmpty(record)
            XCTFail("The reserve must report the failed directory sync.")
        } catch {
            XCTAssertEqual(error as? PendingOrderStoreError, .syncFailed(errno: EIO))
        }
        let store = PendingOrderStore(root: root)

        let visible = try await store.load(PendingOrderFixture.namespace)
        let secondReserve = try await store.reserveIfEmpty(PendingOrderFixture.record(key: "key-2"))
        let failedRearm = try? await failing.rearm(PendingOrderFixture.namespace, key: "key-1")
        let rearmed = try await store.rearm(PendingOrderFixture.namespace, key: "key-1")
        let after = try await store.load(PendingOrderFixture.namespace)

        XCTAssertEqual(visible, .record(record))
        XCTAssertNil(secondReserve, "The occupied slot must refuse a fresh reserve.")
        XCTAssertNil(failedRearm, "A rearm whose directory sync fails yields no permission to send.")
        XCTAssertEqual(rearmed?.wire, record.wire)
        XCTAssertEqual(rearmed?.isRetry, true)
        guard case .record(let rewritten) = after else {
            return XCTFail("Expected a record, got \(after).")
        }
        XCTAssertEqual(rewritten.phase, .sending)
        XCTAssertEqual(rewritten.attempts, 2, "Each rearm, including the one whose sync failed, counts an attempt.")
    }

    func testRearmRefusesAnotherKeyAnEmptySlotAndAnAlreadySubmittedRecord() async throws {
        let store = PendingOrderStore(root: root)
        let emptyRearm = try await store.rearm(PendingOrderFixture.namespace, key: "key-1")
        var record = PendingOrderFixture.record()
        _ = try await store.reserveIfEmpty(record)
        let otherKey = try await store.rearm(PendingOrderFixture.namespace, key: "key-2")
        record.alreadySubmitted = true
        _ = try await store.replace(record)
        let submitted = try await store.rearm(PendingOrderFixture.namespace, key: "key-1")
        let slot = try await store.load(PendingOrderFixture.namespace)

        XCTAssertNil(emptyRearm)
        XCTAssertNil(otherKey)
        XCTAssertNil(submitted, "An already submitted record is never sent again.")
        XCTAssertEqual(slot, .record(record))
    }

    func testEveryWriteSyncsTheWholeChainUpToTheAnchor() async throws {
        let anchor = root
        let deep = root.appendingPathComponent("a/b", isDirectory: true)
        try FileManager.default.createDirectory(at: anchor, withIntermediateDirectories: true)
        let syncer = RecordingSyncer()
        let store = PendingOrderStore(root: deep, anchor: anchor, syncer: syncer)

        _ = try await store.reserveIfEmpty(PendingOrderFixture.record())

        XCTAssertEqual(Array(syncer.calls.dropFirst().map(\.path)), [
            deep.appendingPathComponent("orders").standardizedFileURL.path,
            deep.standardizedFileURL.path,
            root.appendingPathComponent("a").standardizedFileURL.path,
            anchor.standardizedFileURL.path,
        ])
    }

    /// The directories exist after a ``mkdir`` whose write then failed;
    /// the retried reserve must still sync the whole chain, because the
    /// first attempt never made those entries durable.
    func testARetriedReserveAfterAFailedSyncStillSyncsTheWholeChain() async throws {
        let failing = PendingOrderStore(root: root, syncer: RecordingSyncer(failing: .file))
        do {
            _ = try await failing.reserveIfEmpty(PendingOrderFixture.record())
            XCTFail("The first reserve must fail.")
        } catch {
            XCTAssertEqual(error as? PendingOrderStoreError, .syncFailed(errno: EIO))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: failing.ordersDirectory.path), "mkdir succeeded.")
        let syncer = RecordingSyncer()
        let store = PendingOrderStore(root: root, syncer: syncer)

        let retried = try await store.reserveIfEmpty(PendingOrderFixture.record())

        XCTAssertNotNil(retried)
        XCTAssertEqual(syncer.calls.map(\.path).dropFirst(), [
            store.ordersDirectory.standardizedFileURL.path,
            root.standardizedFileURL.path,
            root.deletingLastPathComponent().standardizedFileURL.path,
        ])
    }

    func testAMissingAnchorFailsTheWriteAndCreatesNothing() async throws {
        let anchor = root.appendingPathComponent("missing", isDirectory: true)
        let store = PendingOrderStore(root: anchor.appendingPathComponent("support"), anchor: anchor)

        do {
            _ = try await store.reserveIfEmpty(PendingOrderFixture.record())
            XCTFail("The store must not create directories above its anchor.")
        } catch {
            XCTAssertEqual(error as? PendingOrderStoreError, .io(operation: "anchor", errno: ENOENT))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: anchor.path))
    }

    func testAnUndispatchableBackendNeverCreatesASlot() async throws {
        let store = PendingOrderStore(root: root)
        for backend in ["ftp://backend.example/api", "https://Backend.Example/api", "https://backend.example/api/", "not a url"] {
            let record = try Self.record(withBackend: backend)

            do {
                _ = try await store.reserveIfEmpty(record)
                XCTFail("Reserve must refuse backend \(backend).")
            } catch {
                XCTAssertEqual(error as? PendingOrderStoreError, .invalidRecord, backend)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.ordersDirectory.path), "Nothing may be written.")
    }

    func testRearmSaturatesAttemptsInsteadOfTrapping() async throws {
        let store = PendingOrderStore(root: root)
        var record = PendingOrderFixture.record()
        _ = try await store.reserveIfEmpty(record)
        record.attempts = Int.max
        _ = try await store.replace(record)

        let rearmed = try await store.rearm(PendingOrderFixture.namespace, key: "key-1")
        let slot = try await store.load(PendingOrderFixture.namespace)

        XCTAssertNotNil(rearmed)
        guard case .record(let saturated) = slot else {
            return XCTFail("Expected a record, got \(slot).")
        }
        XCTAssertEqual(saturated.attempts, Int.max)
    }

    /// The anchor stands for ``Library``: when its sync fails after the
    /// rename, the reserve issues no token, the occupied slot refuses a
    /// fresh reserve, a rearm that hits the same failure issues none
    /// either, and only a rearm whose whole chain, Library included,
    /// syncs yields a token.
    func testALibrarySyncFailureIssuesNoTokenUntilARearmSyncs() async throws {
        let library = root.appendingPathComponent("Library", isDirectory: true)
        let support = library.appendingPathComponent("Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let libraryPath = library.standardizedFileURL.path
        let failing = PendingOrderStore(root: support, syncer: RecordingSyncer(failingPath: libraryPath))

        var reserveToken: DurableCreate?
        do {
            reserveToken = try await failing.reserveIfEmpty(PendingOrderFixture.record())
            XCTFail("A failed Library sync must fail the reserve.")
        } catch {
            XCTAssertEqual(error as? PendingOrderStoreError, .syncFailed(errno: EIO))
        }
        let blocked = try await failing.reserveIfEmpty(PendingOrderFixture.record(key: "key-2"))
        let failedRearm = try? await failing.rearm(PendingOrderFixture.namespace, key: "key-1")
        let syncer = RecordingSyncer()
        let healthy = PendingOrderStore(root: support, syncer: syncer)
        let rearmed = try await healthy.rearm(PendingOrderFixture.namespace, key: "key-1")

        XCTAssertNil(reserveToken)
        XCTAssertNil(blocked)
        XCTAssertNil(failedRearm)
        XCTAssertNotNil(rearmed)
        XCTAssertEqual(rearmed?.isRetry, true)
        XCTAssertEqual(syncer.calls.last?.path, libraryPath, "The token comes only after Library itself synced.")
    }

    func testATokenIsSpentOnce() async throws {
        let store = PendingOrderStore(root: root)
        let token = try await store.reserveIfEmpty(PendingOrderFixture.record())
        let create = try XCTUnwrap(token)

        XCTAssertFalse(create.isSpent)
        XCTAssertTrue(create.consume())
        XCTAssertFalse(create.consume())
        XCTAssertTrue(create.isSpent)
        let rearmed = try await store.rearm(PendingOrderFixture.namespace, key: "key-1")
        XCTAssertEqual(rearmed?.isSpent, false, "A rearm mints a fresh token for the next attempt.")
    }

    /// ``PendingOrderFixture.record()`` with its stored backend replaced,
    /// built through ``Codable`` because the namespace initializer refuses
    /// such backends.
    private static func record(withBackend backend: String) throws -> PendingOrderRecord {
        let encoded = try JSONEncoder().encode(PendingOrderFixture.record())
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["backend"] = backend
        return try JSONDecoder().decode(PendingOrderRecord.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testDuplicateKeysInTheWireAreRefused() async throws {
        let store = PendingOrderStore(root: root)
        let duplicates = [
            #"{"payload":{"wallet_public_id":"wallet-1","wallet_public_id":"wallet-2","idempotency_key":"key-1"}}"#,
            #"{"payload":{"wallet_public_id":"wallet-1","idempotency_key":"key-1","idempotency_key":"key-2"}}"#,
            #"{"payload":{"wallet_public_id":"wallet-1","idempotency_key":"key-1"},"payload":{"wallet_public_id":"wallet-2","idempotency_key":"key-1"}}"#,
            #"{"payload":{"wallet_public_id":"wallet-1","wallet"#
                + Self.escapedUnderscore
                + #"public_id":"wallet-2","idempotency_key":"key-1"}}"#,
        ]
        XCTAssertTrue(Data(duplicates[3].utf8).range(of: Data([0x5C, 0x75, 0x30, 0x30, 0x35, 0x66])) != nil, "The fixture must hold a real JSON escape.")

        for wire in duplicates {
            do {
                _ = try await store.reserveIfEmpty(PendingOrderFixture.record(wire: Data(wire.utf8)))
                XCTFail("A wire with a duplicate key must be refused: \(wire)")
            } catch {
                XCTAssertEqual(error as? PendingOrderStoreError, .invalidRecord, wire)
            }
        }
    }

    func testDuplicateKeysInTheSlotFileMakeItUnreadable() async throws {
        let store = PendingOrderStore(root: root)
        _ = try await store.reserveIfEmpty(PendingOrderFixture.record())
        let url = slotURL(PendingOrderFixture.namespace)
        var text = try String(contentsOf: url, encoding: .utf8)
        text = text.replacingOccurrences(of: #""wallet":"wallet-1""#, with: #""wallet":"wallet-1","wallet":"wallet-2""#)
        try Data(text.utf8).write(to: url)

        let slot = try await store.load(PendingOrderFixture.namespace)

        XCTAssertTrue(text.contains(#""wallet":"wallet-2""#))
        XCTAssertEqual(slot, .unreadable)
    }

    func testAFailingDeleteSyncThrows() async throws {
        _ = try await PendingOrderStore(root: root).reserveIfEmpty(PendingOrderFixture.record())
        let store = PendingOrderStore(root: root, syncer: RecordingSyncer(failing: .orders))

        do {
            _ = try await store.delete(PendingOrderFixture.namespace, key: "key-1")
            XCTFail("A failed directory sync must fail the delete.")
        } catch {
            XCTAssertEqual(error as? PendingOrderStoreError, .syncFailed(errno: EIO))
        }
    }


    func testClaimsExcludeEachOther() async {
        let store = PendingOrderStore(root: root)
        let namespace = PendingOrderFixture.namespace
        let other = PendingOrderNamespace(baseURL: PendingOrderFixture.backendURL, identity: "user-0002")!

        let first = await store.claim(namespace)
        let second = await store.claim(namespace)
        let otherClaim = await store.claim(other)
        let claimed = await store.isClaimed(namespace)
        await store.release(namespace)
        let released = await store.isClaimed(namespace)
        let third = await store.claim(namespace)

        XCTAssertTrue(first)
        XCTAssertFalse(second)
        XCTAssertTrue(otherClaim, "Claims are per namespace.")
        XCTAssertTrue(claimed)
        XCTAssertFalse(released)
        XCTAssertTrue(third)
    }

    func testSharedStoreLivesInApplicationSupport() {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

        XCTAssertEqual(
            PendingOrderStore.shared.ordersDirectory.standardizedFileURL,
            applicationSupport.appendingPathComponent("orders", isDirectory: true).standardizedFileURL
        )
    }


    /// The six bytes of the JSON escape for ``_`` (backslash, ``u005f``),
    /// built from the backslash's code point so no tool or compiler step
    /// can unescape the fixture before the scanner sees it.
    static let escapedUnderscore = String(UnicodeScalar(UInt8(0x5C))) + "u005f"

    private func slotURL(_ namespace: PendingOrderNamespace) -> URL {
        root.appendingPathComponent("orders", isDirectory: true).appendingPathComponent(namespace.fileName)
    }

    private func writeRaw(_ data: Data, for namespace: PendingOrderNamespace) throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("orders", isDirectory: true),
            withIntermediateDirectories: true
        )
        try data.write(to: slotURL(namespace))
    }

    /// Reserve the fixture record, edit its stored JSON with ``edit``,
    /// and assert the slot then loads as unreadable.
    private func tamper(
        _ edit: (inout [String: Any]) -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let store = PendingOrderStore(root: root)
        _ = try await store.reserveIfEmpty(PendingOrderFixture.record())
        let url = slotURL(PendingOrderFixture.namespace)
        var stored = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        edit(&stored)
        try JSONSerialization.data(withJSONObject: stored).write(to: url)

        let slot = try await store.load(PendingOrderFixture.namespace)

        XCTAssertEqual(slot, .unreadable, file: file, line: line)
    }
}

/// ``F_FULLFSYNC`` fails closed: no plain-``fsync`` fallback, because
/// only a full sync survives power loss.
final class FullFsyncSyncerTests: XCTestCase {

    func testFullSyncSuccessPasses() throws {
        try FullFsyncSyncer(fullSync: { _ in 0 }).sync(descriptor: 3, path: "/x")
    }

    func testUnsupportedFullSyncFailsClosed() {
        for refusal in [ENOTSUP, EINVAL, EIO] {
            XCTAssertThrowsError(try FullFsyncSyncer(fullSync: { _ in refusal }).sync(descriptor: 3, path: "/x")) { error in
                XCTAssertEqual(error as? PendingOrderStoreError, .syncFailed(errno: refusal))
            }
        }
    }

    func testTheDefaultSyncerSyncsARealFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FullFsyncSyncerTests-\(UUID().uuidString)")
        try Data("x".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let descriptor = open(url.path, O_RDWR)
        defer { close(descriptor) }

        XCTAssertNoThrow(try FullFsyncSyncer().sync(descriptor: descriptor, path: url.path))
        XCTAssertThrowsError(try FullFsyncSyncer().sync(descriptor: -1, path: "/bad"))
    }
}

/// A ``DurableSyncing`` that records each call and can fail one target
/// with ``EIO``.
private final class RecordingSyncer: DurableSyncing, @unchecked Sendable {
    enum Target: Equatable, CustomStringConvertible {
        case file
        case orders
        case root

        var description: String {
            switch self {
            case .file: return "file"
            case .orders: return "orders"
            case .root: return "root"
            }
        }
    }

    struct Call {
        let path: String
        let target: Target
        let onMainThread: Bool
    }

    private let lock = NSLock()
    private var stored: [Call] = []
    private let failing: Target?
    private let failingPath: String?

    init(failing: Target? = nil, failingPath: String? = nil) {
        self.failing = failing
        self.failingPath = failingPath
    }

    var calls: [Call] {
        lock.withLock { stored }
    }

    func sync(descriptor: Int32, path: String) throws {
        let target: Target
        if path.hasSuffix("/orders") {
            target = .orders
        } else if path.hasSuffix(".tmp") {
            target = .file
        } else {
            target = .root
        }
        lock.withLock { stored.append(Call(path: path, target: target, onMainThread: Thread.isMainThread)) }
        if target == failing || path == failingPath {
            throw PendingOrderStoreError.syncFailed(errno: EIO)
        }
    }
}

/// Thread-safe list of paths handed to a protection closure.
private final class PathRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var paths: [String] {
        lock.withLock { stored }
    }

    func append(_ path: String) {
        lock.withLock { stored.append(path) }
    }
}
