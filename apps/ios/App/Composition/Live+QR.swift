import IkesuFeatures

/// 「使えない」を返す実装。QR の実装が入って Live.qr() がそれを返すようになったら、この型は使われなくなる
@MainActor final class NoQRScanner: QRScanning {
    /// この実装は読み取りが使えないと答える
    func prepare() async -> QRReadiness { .unsupported }
    /// 始められないので、onFailure を1回だけ返す（動いたふりをしない）
    func start(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) { onFailure() }
    func stop() {}
}

extension Live { @MainActor static func qr() -> any QRScanning { NoQRScanner() } }
