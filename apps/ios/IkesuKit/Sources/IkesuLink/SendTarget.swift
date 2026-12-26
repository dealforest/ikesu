public struct SendTarget: Equatable, Sendable {   // 時間のかかる操作が、始めた時点で覚える送り先。有効かは ScreenSession.isCurrent の1か所で見る（4つの値が今と同じ。screenId が nil の target は、同じ openToken で開いた画面にだけ通用する）。openToken が進む時の全部は 設計 7.6「番号と実体の表」
    public let source: String   // PC の登録の UUID
    public let generation: Int
    public let screenId: Int?
    public let openToken: Int
    public init(source: String, generation: Int, screenId: Int?, openToken: Int) {
        self.source = source
        self.generation = generation
        self.screenId = screenId
        self.openToken = openToken
    }
}
