import Foundation
import IkesuProtocol
// OperateSigning と LinkMaking は、IkesuLink が使う境界なのでここに置く（設計 4章。T19 の Boundaries.swift では宣言し直さない）
public protocol OperateSigning: Sendable { func sign(_ message: Data, reason: String) async throws -> Data }   // reason は、認証の表示に出す文。ConnectionManager は「顔・指紋で、判断待ちの中身と操作を開きます」を渡す（K/Pairing.kt:101-103）
public enum OperateSignError: Error, Equatable { case cancelled, keyInvalidated, unavailable(String) }
/// 接続を作れなかった理由（空の値で進まない。設計 7.6 E27）
public enum LinkMakeError: Error, Equatable { case badURL, badKey, keyUnavailable(String) }
@MainActor public protocol LinkMaking: AnyObject {
    func makeLink(for machine: Machine) throws -> any RelayLinking   // URL は RelayEndpoint.appURL。タグは machine.tag。Noise の鍵は、本物の実装（T19a）が DeviceIdentity から取る。作れなければ LinkMakeError を投げる（空の値で進まない）
    func makePairingLink(code: PairingCode, noisePrivateKey: Data) throws -> any RelayLinking   // 登録用（T16）。URL は RelayEndpoint.pairURL。タグは code.tag
}
