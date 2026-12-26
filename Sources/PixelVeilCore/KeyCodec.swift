import Foundation
import Security

public enum KeyCodec {
    public static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    public static let payloadLen = 52
    public static let prefix = "PV1"

    // MARK: - 编码

    public static func base32(_ bytes: [UInt8]) -> String {
        var bits: [UInt8] = []
        bits.reserveCapacity(bytes.count * 8 + 4)
        for b in bytes {
            var i = 7
            while i >= 0 {
                bits.append((b >> UInt8(i)) & 1)
                i -= 1
            }
        }
        while bits.count % 5 != 0 { bits.append(0) }
        var out = ""
        out.reserveCapacity(bits.count / 5)
        var i = 0
        while i < bits.count {
            var v = 0
            for k in 0..<5 { v = (v << 1) | Int(bits[i + k]) }
            out.append(alphabet[v])
            i += 5
        }
        return out
    }

    public static func checksum(_ payload: String) -> String {
        let digest = Array(KeyDerivation(payload: payload).root)
        var s = ""
        for i in 0..<4 {
            s.append(alphabet[Int(digest[i]) & 31])
        }
        return s
    }

    /// PV1-XXXXXX-...-CCCC
    public static func pretty(_ payload: String) -> String {
        var groups: [String] = []
        var i = 0
        while i < payload.count {
            let start = payload.index(payload.startIndex, offsetBy: i)
            let end = payload.index(start, offsetBy: min(6, payload.count - i))
            groups.append(String(payload[start..<end]))
            i += 6
        }
        return prefix + "-" + groups.joined(separator: "-") + "-" + checksum(payload)
    }

    // MARK: - 解析

    public struct Parsed {
        public let payload: String
        public let pretty: String
        public let bits: Int
        public let checksumValid: Bool?
    }

    public enum KeyError: Error, LocalizedError {
        case tooShort
        case checksumMismatch

        public var errorDescription: String? {
            switch self {
            case .tooShort: return "密钥长度不足：需要 52 位有效字符"
            case .checksumMismatch: return "校验位不匹配，密钥可能抄错"
            }
        }
    }

    public static func normalize(_ text: String) throws -> Parsed {
        var s = text.uppercased()
        for junk in ["PV1-", "PV1", "-", " ", "_", "\n", "\t", "\r"] {
            s = s.replacingOccurrences(of: junk, with: "")
        }
        s = s.replacingOccurrences(of: "I", with: "1")
            .replacingOccurrences(of: "L", with: "1")
            .replacingOccurrences(of: "O", with: "0")
        guard s.count >= payloadLen else { throw KeyError.tooShort }
        let payload = String(s.prefix(payloadLen))
        let tail = String(s.dropFirst(payloadLen))
        var valid: Bool? = nil
        if !tail.isEmpty {
            let expect = checksum(payload)
            valid = tail.hasPrefix(expect)
            if valid == false { throw KeyError.checksumMismatch }
            if tail.count >= 4 { valid = String(tail.prefix(4)) == expect }
        }
        return Parsed(payload: payload,
                      pretty: pretty(payload),
                      bits: effectiveBits(payload),
                      checksumValid: valid)
    }

    /// 按字符表中实际出现的符号数估算熵（52 字符 × 5 bit = 260 位上限，实际取 256）
    public static func effectiveBits(_ payload: String) -> Int {
        let distinct = Set(payload).count
        let perChar = log2(Double(max(distinct, 1)))
        return min(256, Int(Double(payload.count) * perChar))
    }

    // MARK: - 生成

    /// 256 bit CSPRNG -> 52 位 payload
    public static func generate() throws -> (payload: String, pretty: String, bytes: [UInt8]) {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw NSError(domain: "PixelVeil", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "安全随机数生成失败"])
        }
        let payload = String(base32(bytes).prefix(payloadLen))
        return (payload, pretty(payload), bytes)
    }
}
