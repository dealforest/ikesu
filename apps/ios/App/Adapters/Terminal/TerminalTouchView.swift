import UIKit
import IkesuCore
import IkesuFeatures

/// 端末の上に重なる透明なビュー。指・ポインタの認識器を持ち、座標と量をモデル（TerminalInteractionModel）へ渡すだけ。判断はしない。
final class TerminalTouchView: UIView {
    var model: TerminalInteractionModel?
    weak var host: TerminalHostView?   // 弱く持つ（host が touch を強く持つので、強く持つと輪になる）

    private var recognizers: [UIGestureRecognizer] = []

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        beganFingers(newCount: touches.count, allCount: event?.allTouches?.count ?? touches.count)
        super.touchesBegan(touches, with: event)
    }

    /// 指が置かれた。新しい操作は、最初の指（画面に指が無かった時）だけで始める。2本目以降は、進んでいる引きずりを止めない
    /// （止めると、大きさが変わった後に、古い押した所へ続きが行くため）
    func beganFingers(newCount: Int, allCount: Int) {
        guard allCount <= newCount else { return }   // 2本目以降（ほかの指がもう置かれている）
        model?.dragBegan()   // 指を置いた時点で慣性を止める（パンの始まりは、動いてからしか届かない）
    }

    /// 外された: model を nil にし、付けた認識器を外す（このビュー自身の分だけ）
    func detach() {
        model?.terminalDetached()   // 大きさの止めを解いてから外す
        model = nil
        for r in recognizers { removeGestureRecognizer(r) }
        recognizers = []
    }

    /// 認識器を付ける。タップは3つ: 指・主ボタン用の1回と2回（待たせない・delegate も付けない）と、副ボタン用の1つ（間接のポインタだけ）
    func installRecognizers() {
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        single.numberOfTapsRequired = 1
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        let secondary = UITapGestureRecognizer(target: self, action: #selector(secondaryTapped(_:)))
        secondary.buttonMaskRequired = .secondary
        secondary.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.allowedScrollTypesMask = .all
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        let press = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        let all: [UIGestureRecognizer] = [single, double, secondary, pan, pinch, press]
        for r in all { addGestureRecognizer(r) }
        recognizers = all
    }

    /// 座標 → マス（1 から数える。余白なら nil）。包みの大きさ・セルの大きさは、包みが持つ今の値
    private func cell(at point: CGPoint) -> (col: Int, row: Int)? {
        guard let host, let layout = host.lastLayout else { return nil }
        let size = host.cellSize
        return TerminalGeometry.cellAt(x: Double(point.x), y: Double(point.y),
                                       cell: TerminalGeometry.Size(width: size.width, height: size.height),
                                       cols: layout.cols, rows: layout.rows)
    }

    @objc func tapped(_ g: UITapGestureRecognizer) {
        model?.tap(cell(at: g.location(in: self)))   // 余白（nil）も、そのまま渡す
    }

    @objc func doubleTapped(_ g: UITapGestureRecognizer) {
        model?.doubleTap()   // 座標は渡さない（1回目のマスは、モデルが覚えている）
    }

    @objc func secondaryTapped(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, let c = cell(at: g.location(in: self)) else { return }
        model?.secondaryTap(col: c.col, row: c.row)
    }

    /// 引きずり始めたマス（.began で取る）。ホイールの相手はこのマス（モデルが最初の値を固める）。余白で始めた引きずりは、何も送らない
    private var panCell: (col: Int, row: Int)?

    @objc func panned(_ g: UIPanGestureRecognizer) {
        guard let host, host.cellSize.height > 0 else { return }
        let rowHeight = host.cellSize.height
        switch g.state {
        case .began:
            panCell = cell(at: g.location(in: self))
            model?.dragBegan()   // トラックパッドのスクロールは指の通知が来ないので、ここでも呼ぶ（2回続けても同じ）
            model?.gestureScrollBegan()   // キーボードが画面に出ていれば閉じる（画面の側が決める）
            g.setTranslation(.zero, in: self)
        case .changed:
            let dy = Double(g.translation(in: self).y)
            g.setTranslation(.zero, in: self)
            guard let c = panCell else { return }
            model?.dragged(rows: dy / rowHeight, col: c.col, row: c.row)
        case .ended:
            guard let c = panCell else {
                model?.dragCancelled()   // 押した所が無い（余白の外）でも、大きさの止めを解く
                return
            }
            let v = Double(g.velocity(in: self).y)
            model?.dragEnded(velocityRows: v / rowHeight, col: c.col, row: c.row)
        case .cancelled, .failed:
            model?.dragCancelled()
        default:
            break
        }
    }

    @objc func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            model?.gestureScrollBegan()   // キーボードが画面に出ていれば閉じる（ピンチの始まりだけ）
        case .changed:
            model?.pinchChanged(scale: Double(g.scale))
        case .ended, .cancelled:
            model?.pinchEnded()
        default:
            break
        }
    }

    @objc func longPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let c = cell(at: g.location(in: self)) else { return }
        model?.longPress(col: c.col, row: c.row)   // メニューを画面に出すのは ScreenView のシート（ここでは何も出さない）
    }
}
