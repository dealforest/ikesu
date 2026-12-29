/// 通知・近道が、モデルへ届く、ただ1つの口。起動に失敗した時は nil のまま（何も起きない）
@MainActor enum OutsideEntry {
    static var openDecisions: (@MainActor () -> Void)?
    static var snooze: (@MainActor () async -> Void)?
    static var fired: (@MainActor () -> Void)?
}
