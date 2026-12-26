import IkesuFeatures

extension Live { @MainActor static func qr() -> any QRScanning { DataScannerAdapter() } }
