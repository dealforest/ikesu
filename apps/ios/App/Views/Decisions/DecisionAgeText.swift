import SwiftUI
import IkesuCore

/// 一覧の行の「経った時間」の刻み。作成時刻から、1分ごとに描き直す（行ごとに、作成時刻ちょうどの境目で替わる）。
/// 描き直すのは、この文だけ（一覧の送った位置と、行のボタンには触れない）
enum DecisionAgeSchedule {
    /// 本番の刻み（秒）。試験だけ、環境の値で短くする
    static let livePeriod: TimeInterval = 60

    /// 作成時刻（ms）から、period ごとの刻み。起点は作成時刻なので、刻みは「作成からちょうど N 分」の境目に乗る
    static func schedule(createdMs: Int64, by period: TimeInterval) -> PeriodicTimelineSchedule {
        PeriodicTimelineSchedule(from: Date(timeIntervalSince1970: TimeInterval(createdMs) / 1000), by: period)
    }
}

private struct DecisionAgePeriodKey: EnvironmentKey {
    static let defaultValue: TimeInterval = DecisionAgeSchedule.livePeriod
}

extension EnvironmentValues {
    /// 行の刻みの長さ（秒）。本番は 60。試験だけ、短い値を入れて、描き直しを見る
    var decisionAgePeriod: TimeInterval {
        get { self[DecisionAgePeriodKey.self] }
        set { self[DecisionAgePeriodKey.self] = newValue }
    }
}

/// 一覧の行の「3分前」。作成時刻が無い行には置かない（呼ぶ側で判断する）
struct DecisionAgeText: View {
    let createdMs: Int64
    /// 今の時刻（ms）。本番は app.deps.now、試験は自分で進める
    let nowMs: () -> Int64
    @Environment(\.decisionAgePeriod) private var period

    var body: some View {
        TimelineView(DecisionAgeSchedule.schedule(createdMs: createdMs, by: period)) { _ in
            if let text = DecisionAge.text(createdMs: createdMs, nowMs: nowMs()) {
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("decisions.row.age")
                    .background(TestMark(id: "mark.decisions.row.age", text: text))
            }
        }
    }
}
