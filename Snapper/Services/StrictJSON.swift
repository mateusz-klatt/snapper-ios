import Foundation

/// Duplicate-key check for JSON the pending-order store accepts.
///
/// ``JSONDecoder`` and ``JSONSerialization`` silently keep one of two
/// members with the same name, and a backend parser may keep the other.
/// A wire such as ``{"payload":{"wallet_public_id":"wallet-1",
/// "wallet_public_id":"wallet-2"}}`` could then pass the store's wallet
/// check and execute against another wallet. The store therefore
/// accepts a wire or a slot file only when no object in it repeats a
/// member name, compared after unescaping, so ``"wallet_public_id"``
/// counts as ``"wallet_public_id"``.
enum StrictJSON {
    /// Deepest nesting accepted; deeper input is refused rather than
    /// risking the stack.
    static let maximumDepth = 64

    /// `true` when ``data`` is one JSON value, optionally surrounded by
    /// whitespace, in which no object repeats a member name. Malformed
    /// input is `false`.
    static func isFreeOfDuplicateKeys(_ data: Data) -> Bool {
        var scanner = Scanner(bytes: Array(data))
        do {
            try scanner.value(depth: 0)
            scanner.skipWhitespace()
            return scanner.isAtEnd
        } catch {
            return false
        }
    }

    private struct Refused: Error {}

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        var isAtEnd: Bool {
            index == bytes.count
        }

        mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
                index += 1
            }
        }

        mutating func peek() throws -> UInt8 {
            skipWhitespace()
            guard index < bytes.count else { throw Refused() }
            return bytes[index]
        }

        mutating func expect(_ byte: UInt8) throws {
            guard try peek() == byte else { throw Refused() }
            index += 1
        }

        mutating func value(depth: Int) throws {
            guard depth <= StrictJSON.maximumDepth else { throw Refused() }
            switch try peek() {
            case UInt8(ascii: "{"):
                try object(depth: depth + 1)
            case UInt8(ascii: "["):
                try array(depth: depth + 1)
            case UInt8(ascii: "\""):
                _ = try string()
            case UInt8(ascii: "t"):
                try literal("true")
            case UInt8(ascii: "f"):
                try literal("false")
            case UInt8(ascii: "n"):
                try literal("null")
            default:
                try number()
            }
        }

        mutating func object(depth: Int) throws {
            try expect(UInt8(ascii: "{"))
            var names = Set<String>()
            if try peek() == UInt8(ascii: "}") {
                index += 1
                return
            }
            while true {
                guard try peek() == UInt8(ascii: "\""), names.insert(try string()).inserted else {
                    throw Refused()
                }
                try expect(UInt8(ascii: ":"))
                try value(depth: depth)
                let next = try peek()
                index += 1
                if next == UInt8(ascii: "}") { return }
                guard next == UInt8(ascii: ",") else { throw Refused() }
            }
        }

        mutating func array(depth: Int) throws {
            try expect(UInt8(ascii: "["))
            if try peek() == UInt8(ascii: "]") {
                index += 1
                return
            }
            while true {
                try value(depth: depth)
                let next = try peek()
                index += 1
                if next == UInt8(ascii: "]") { return }
                guard next == UInt8(ascii: ",") else { throw Refused() }
            }
        }

        mutating func literal(_ word: String) throws {
            let expected = Array(word.utf8)
            guard index + expected.count <= bytes.count,
                  Array(bytes[index..<index + expected.count]) == expected else {
                throw Refused()
            }
            index += expected.count
        }

        /// A number's characters, with at least one digit. The grammar is
        /// left loose on purpose: ``JSONDecoder`` validates numbers; this
        /// scan only has to find where the value ends.
        mutating func number() throws {
            let allowed = Set("+-0123456789.eE".utf8)
            var sawDigit = false
            while index < bytes.count, allowed.contains(bytes[index]) {
                sawDigit = sawDigit || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index])
                index += 1
            }
            guard sawDigit else { throw Refused() }
        }

        /// The unescaped string at ``index``.
        mutating func string() throws -> String {
            try expect(UInt8(ascii: "\""))
            var units: [UInt16] = []
            var run: [UInt8] = []
            func flush() {
                units.append(contentsOf: String(decoding: run, as: UTF8.self).utf16)
                run.removeAll()
            }
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                switch byte {
                case UInt8(ascii: "\""):
                    flush()
                    return String(decoding: units, as: UTF16.self)
                case UInt8(ascii: "\\"):
                    flush()
                    units.append(try escape())
                case 0x00..<0x20:
                    throw Refused()
                default:
                    run.append(byte)
                }
            }
            throw Refused()
        }

        mutating func escape() throws -> UInt16 {
            guard index < bytes.count else { throw Refused() }
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"):
                return UInt16(byte)
            case UInt8(ascii: "b"): return 0x08
            case UInt8(ascii: "f"): return 0x0C
            case UInt8(ascii: "n"): return 0x0A
            case UInt8(ascii: "r"): return 0x0D
            case UInt8(ascii: "t"): return 0x09
            case UInt8(ascii: "u"):
                guard index + 4 <= bytes.count,
                      let unit = UInt16(String(decoding: bytes[index..<index + 4], as: UTF8.self), radix: 16) else {
                    throw Refused()
                }
                index += 4
                return unit
            default:
                throw Refused()
            }
        }
    }
}
