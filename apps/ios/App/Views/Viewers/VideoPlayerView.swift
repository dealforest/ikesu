import SwiftUI
import AVFoundation
import AVKit

/// 動画を見る（AVPlayerViewController）。すぐ再生し、くり返し、音なしで始める。音を出すボタンで音を出す。AirPlay と PiP は切る。
/// 再生できるかと長さは、ViewerModel.open が確かめ済み（長さ 0 の項目で AVPlayerLooper を作ると例外になる）
struct VideoPlayerView: View {
    let url: URL
    @State private var sound = false
    var body: some View {
        // 「音を出す」は、プレイヤーの下の段に置く（動画の上に重ねない。中の知らせと重ならないように）
        VStack(spacing: 12) {
            PlayerRepresentable(url: url, muted: !sound)
                .frame(maxHeight: .infinity)
                .background(TestMark(id: "mark.viewer.player"))
            Button(sound ? "音を消す" : "音を出す") { sound.toggle() }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("viewer.sound")
                .background(TestMark(id: "mark.viewer.sound"))
                .padding(.bottom, 8)
        }
    }
}

/// AVPlayerViewController の包み。プレイヤーとくり返しの係（AVPlayerLooper）は、表示の間だけ持つ
private struct PlayerRepresentable: UIViewControllerRepresentable {
    let url: URL
    let muted: Bool
    @MainActor final class Holder {
        var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
    }
    func makeCoordinator() -> Holder { Holder() }
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let options: [String: Any] = [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue]
        let asset = AVURLAsset(url: url, options: options)
        let template = AVPlayerItem(asset: asset)
        let player = AVQueuePlayer()
        let looper = AVPlayerLooper(player: player, templateItem: template)
        player.allowsExternalPlayback = false
        player.isMuted = muted
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = false
        context.coordinator.player = player
        context.coordinator.looper = looper
        player.play()
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.player?.isMuted = muted
    }
    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Holder) {
        coordinator.player?.pause()
        controller.player = nil
        coordinator.looper = nil
        coordinator.player = nil
    }
}
