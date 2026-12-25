import Foundation
public enum Hex {
    public static func lower(_ data: Data) -> String {        // 小文字の16進
        data.map { String(format: "%02x", UInt32($0)) }.joined()
    }

    public static func isLower64(_ text: String) -> Bool {    // ^[0-9a-f]{64}$（media_end.sha256 と中継のタグ。設計 8.2）
        text.utf8.count == 64 && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }
}
