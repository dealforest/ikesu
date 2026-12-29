/// 作り終えた縮小を画面に載せてよいかを決める。値だけで決める（画面の側は、今の値を読んで渡すだけ）。
/// 全部そろった時だけ載せる: 取り消されていない・今の詳細である・鍵が掛かっていない・写真がまだある・写真の中身が縮小に使った物と同じ。
public enum ThumbnailRule {
    public static func accepts(cancelled: Bool, isCurrent: Bool, locked: Bool, photoStillThere: Bool, sameData: Bool) -> Bool {
        !cancelled && isCurrent && !locked && photoStillThere && sameData
    }
}
