import Foundation

/// Finds a key that appears twice in one JSON object. Foundation's parser
/// accepts such documents and keeps the first value; JavaScript keeps the
/// last. Run only over data `JSONSerialization` already accepted, so the
/// scan can rely on well-formed structure.
enum JSONDuplicateKeyScanner {
    static func firstDuplicateKey(in data: Data) throws -> String? {
        let bytes = [UInt8](data)
        // One entry per open container: the keys seen so far for an object,
        // nil for an array.
        var containers: [Set<[UInt16]>?] = []
        var expectingKey = false
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "{"):
                containers.append([])
                expectingKey = true
            case UInt8(ascii: "["):
                containers.append(nil)
                expectingKey = false
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                _ = containers.popLast()
                expectingKey = false
            case UInt8(ascii: ","):
                expectingKey = containers.last.map { $0 != nil } ?? false
            case UInt8(ascii: "\""):
                let end = closingQuote(in: bytes, from: index)
                if expectingKey, var keys = containers.last ?? nil {
                    let key = try decodedString(bytes[index...end])
                    // UTF-16 code units, as JavaScript compares keys: Swift's
                    // String equality would merge canonically equivalent keys
                    // that JavaScript keeps apart.
                    guard keys.insert(Array(key.utf16)).inserted else { return key }
                    containers[containers.count - 1] = keys
                    expectingKey = false
                }
                index = end
            default:
                break
            }
            index += 1
        }
        return nil
    }

    private static func closingQuote(in bytes: [UInt8], from opening: Int) -> Int {
        var index = opening + 1
        while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
            index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
        }
        return min(index, bytes.count - 1)
    }

    /// The key with its escapes resolved, so an escaped spelling of a key
    /// collides with the plain one.
    private static func decodedString(_ literal: ArraySlice<UInt8>) throws -> String {
        guard let key = try JSONSerialization.jsonObject(
            with: Data(literal),
            options: .fragmentsAllowed
        ) as? String else {
            throw ClaudeSettingsError(reason: "the file is not valid JSON")
        }
        return key
    }
}
