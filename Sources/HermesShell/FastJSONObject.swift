import Foundation

/// Fast path for small, flat JSON objects on the streaming hot path.
///
/// Nested values deliberately fall back to Foundation. Streamed token payloads
/// are flat in production, while terminal/control frames can contain arbitrary
/// nested data that must retain Foundation's complete JSON semantics.
enum FastJSONObject {
    enum Value {
        case string(String)
        case boolean(Bool)
        case number
        case null
    }

    static func scalarObject(_ source: String) -> [String: Value]? {
        let bytes = Array(source.utf8)
        var index = 0
        skipWhitespace(bytes, &index)
        guard consume(0x7B, bytes, &index) else { return nil }
        skipWhitespace(bytes, &index)
        if consume(0x7D, bytes, &index) {
            skipWhitespace(bytes, &index)
            return index == bytes.count ? [:] : nil
        }

        var values: [String: Value] = [:]
        while true {
            guard let key = decodeString(bytes, &index) else { return nil }
            skipWhitespace(bytes, &index)
            guard consume(0x3A, bytes, &index) else { return nil }
            skipWhitespace(bytes, &index)
            guard let value = decodeScalar(bytes, &index) else { return nil }
            values[key] = value
            skipWhitespace(bytes, &index)
            if consume(0x7D, bytes, &index) {
                skipWhitespace(bytes, &index)
                return index == bytes.count ? values : nil
            }
            guard consume(0x2C, bytes, &index) else { return nil }
            skipWhitespace(bytes, &index)
        }
    }

    static func string(_ source: String, key: String) -> String? {
        guard case .string(let value)? = scalarObject(source)?[key] else { return nil }
        return value
    }

    static func boolean(_ source: String, key: String) -> Bool? {
        guard case .boolean(let value)? = scalarObject(source)?[key] else { return nil }
        return value
    }

    /// Encode the one-field token envelope without constructing an NSDictionary.
    static func textEnvelope(_ text: String) -> String {
        var output = "{\"text\":"
        output.reserveCapacity(output.utf8.count + text.utf8.count + 3)
        appendQuoted(text, to: &output)
        output.append("}")
        return output
    }

    private static func decodeScalar(_ bytes: [UInt8], _ index: inout Int) -> Value? {
        guard index < bytes.count else { return nil }
        switch bytes[index] {
        case 0x22:
            return decodeString(bytes, &index).map(Value.string)
        case 0x74:
            return consumeLiteral("true", bytes, &index) ? .boolean(true) : nil
        case 0x66:
            return consumeLiteral("false", bytes, &index) ? .boolean(false) : nil
        case 0x6E:
            return consumeLiteral("null", bytes, &index) ? .null : nil
        case 0x2D, 0x30...0x39:
            return skipNumber(bytes, &index) ? .number : nil
        default:
            return nil
        }
    }

    private static func decodeString(_ bytes: [UInt8], _ index: inout Int) -> String? {
        guard consume(0x22, bytes, &index) else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(32)
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case 0x22:
                return String(decoding: output, as: UTF8.self)
            case 0x5C:
                guard index < bytes.count else { return nil }
                let escaped = bytes[index]
                index += 1
                switch escaped {
                case 0x22, 0x5C, 0x2F: output.append(escaped)
                case 0x62: output.append(0x08)
                case 0x66: output.append(0x0C)
                case 0x6E: output.append(0x0A)
                case 0x72: output.append(0x0D)
                case 0x74: output.append(0x09)
                case 0x75:
                    var scalarValue: UInt32
                    guard let first = readHex4(bytes, &index) else { return nil }
                    if (0xD800...0xDBFF).contains(first) {
                        guard consume(0x5C, bytes, &index),
                              consume(0x75, bytes, &index),
                              let second = readHex4(bytes, &index),
                              (0xDC00...0xDFFF).contains(second) else { return nil }
                        scalarValue = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
                    } else {
                        guard !(0xDC00...0xDFFF).contains(first) else { return nil }
                        scalarValue = first
                    }
                    guard let scalar = Unicode.Scalar(scalarValue) else { return nil }
                    output.append(contentsOf: String(scalar).utf8)
                default:
                    return nil
                }
            case 0x00...0x1F:
                return nil
            default:
                output.append(byte)
            }
        }
        return nil
    }

    private static func appendQuoted(_ value: String, to output: inout String) {
        output.append("\"")
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: output.append("\\\"")
            case 0x5C: output.append("\\\\")
            case 0x08: output.append("\\b")
            case 0x0C: output.append("\\f")
            case 0x0A: output.append("\\n")
            case 0x0D: output.append("\\r")
            case 0x09: output.append("\\t")
            case 0x00...0x1F:
                output.append(String(format: "\\u%04x", scalar.value))
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        output.append("\"")
    }

    private static func readHex4(_ bytes: [UInt8], _ index: inout Int) -> UInt32? {
        guard index + 4 <= bytes.count else { return nil }
        var value: UInt32 = 0
        for _ in 0..<4 {
            let byte = bytes[index]
            index += 1
            let digit: UInt32
            switch byte {
            case 0x30...0x39: digit = UInt32(byte - 0x30)
            case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
            case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
            default: return nil
            }
            value = value << 4 | digit
        }
        return value
    }

    private static func skipNumber(_ bytes: [UInt8], _ index: inout Int) -> Bool {
        let start = index
        if index < bytes.count, bytes[index] == 0x2D { index += 1 }
        guard index < bytes.count else { return false }
        if bytes[index] == 0x30 {
            index += 1
        } else if (0x31...0x39).contains(bytes[index]) {
            repeat { index += 1 } while index < bytes.count && (0x30...0x39).contains(bytes[index])
        } else {
            return false
        }
        if index < bytes.count, bytes[index] == 0x2E {
            index += 1
            let fraction = index
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            if fraction == index { return false }
        }
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
            let exponent = index
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            if exponent == index { return false }
        }
        return index > start
    }

    private static func consumeLiteral(_ value: StaticString, _ bytes: [UInt8],
                                       _ index: inout Int) -> Bool {
        let literal = Array(String(describing: value).utf8)
        guard index + literal.count <= bytes.count else { return false }
        guard bytes[index..<(index + literal.count)].elementsEqual(literal) else { return false }
        index += literal.count
        return true
    }

    private static func skipWhitespace(_ bytes: [UInt8], _ index: inout Int) {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    private static func consume(_ byte: UInt8, _ bytes: [UInt8],
                                _ index: inout Int) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }
}
