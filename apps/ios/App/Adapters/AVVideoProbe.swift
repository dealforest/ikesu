import AVFoundation
import IkesuFeatures

/// 動画の確かめ。ほかのファイルを参照させない（forbidAll）ままアセットを読み、再生できるかと長さを返す。
/// 壊れたファイル・拡張子の無いファイルは、読めないので「再生できない・長さ 0」として返す（落ちない）
struct AVVideoProbe: VideoProbing {
    func probe(url: URL) async -> (playable: Bool, seconds: Double) {
        let options: [String: Any] = [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue]
        let asset = AVURLAsset(url: url, options: options)
        do {
            let (playable, duration) = try await asset.load(.isPlayable, .duration)
            return (playable, Self.seconds(of: duration))
        } catch {
            return (false, 0)
        }
    }

    /// 長さ（秒）。数として読めて、有限で 0 より大きい時だけその値を返す。それ以外（不定・無効・無限・0）は 0
    static func seconds(of duration: CMTime) -> Double {
        guard duration.isNumeric else { return 0 }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return seconds
    }
}
