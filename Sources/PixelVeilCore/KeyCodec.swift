import Foundation
import Security

/// 密钥规则：1–128 位 ASCII 可打印字符（字母、数字、特殊符号，0x21–0x7E，不含空格）。
/// 密钥原样参与派生（SHA256(UTF8(key))），不做大小写/字符纠错/分隔符处理。
public enum KeyCodec {
    public static let minLength = 1
    public static let maxLength = 128
    public static let defaultLength = 8

    /// 允许的 94 个字符：0x21('!') ... 0x7E('~')
    public static let alphabet: [Character] = (0x21...0x7E).map { Character(UnicodeScalar(UInt8($0))) }

    public enum KeyError: Error, LocalizedError, Equatable {
        case empty
        case invalidLength
        case tooLong
        case invalidCharacter(Character)

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "密钥不能为空"
            case .invalidLength:
                return "密钥长度需在 1–128 位之间"
            case .tooLong:
                return "密钥最长 128 位"
            case .invalidCharacter(let c):
                return "密钥只能包含字母、数字和特殊符号（不含空格），无效字符：\"\(c)\""
            }
        }
    }

    /// 去掉首尾空白后校验长度与字符集，返回密钥原样
    public static func validate(_ text: String) throws -> String {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { throw KeyError.empty }
        var count = 0
        for ch in key {
            count += 1
            if count > maxLength { throw KeyError.tooLong }
            guard let ascii = ch.asciiValue, ascii >= 0x21, ascii <= 0x7E else {
                throw KeyError.invalidCharacter(ch)
            }
        }
        return key
    }

    /// 按密钥中实际出现的不同字符数估算熵（单字符上限按 94 字符集计）
    public static func effectiveBits(_ key: String) -> Int {
        let distinct = Set(key).count
        let perChar = log2(Double(min(max(distinct, 2), alphabet.count)))
        let cap = Int(Double(maxLength) * log2(Double(alphabet.count)))
        return min(cap, Int(Double(key.count) * perChar))
    }

    /// CSPRNG + 拒绝采样，从 94 字符集中均匀抽取 length 位（默认 8 位）
    public static func generate(length: Int = defaultLength) throws -> String {
        guard length >= minLength && length <= maxLength else { throw KeyError.invalidLength }
        let charset = alphabet
        let n = UInt32(charset.count)
        let limit = (256 / n) * n // 188：只接受 0..<188，丢弃 188...255 保证均匀
        var out = ""
        out.reserveCapacity(length)
        while out.count < length {
            var bytes = [UInt8](repeating: 0, count: 64)
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            guard status == errSecSuccess else {
                throw NSError(domain: "PixelVeil", code: Int(status),
                              userInfo: [NSLocalizedDescriptionKey: "安全随机数生成失败"])
            }
            for b in bytes where out.count < length {
                if UInt32(b) < limit {
                    out.append(charset[Int(b) % charset.count])
                }
            }
        }
        return out
    }
}
