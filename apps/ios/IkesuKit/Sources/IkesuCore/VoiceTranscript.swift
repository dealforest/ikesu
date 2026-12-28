/// 認識の結果の1区間。start・end は、録音の始めからの秒（認識の部品が時刻を返さない時は nil）
public struct VoicePiece: Equatable, Sendable {
    public let text: String
    public let start: Double?
    public let end: Double?
    public let isFinal: Bool          // true = 確定した。false = まだ変わる
    public init(text: String, start: Double?, end: Double?, isFinal: Bool) {
        self.text = text
        self.start = start
        self.end = end
        self.isFinal = isFinal
    }
}

/// 認識の途中と確定を組み立てる値。確定の文字だけが、PC・下書きへ渡る
public struct VoiceTranscript: Equatable, Sendable {
    public init() {}
    /// 確定した文字（確定した区間を、届いた順につないだ物）。PC・下書きへ渡すのは、これだけ
    public private(set) var confirmed = ""
    /// まだ変わる文字（最後に届いた1つだけ）
    private var volatile = ""
    /// 確定した区間の終わり（時刻が分かる時だけ）
    private var confirmedEnd: Double?
    /// 画面に出す文字（confirmed + 最後に届いた、まだ変わる区間）
    public var shown: String { confirmed + volatile }
    /// 区間を入れる。確定した区間の並びが矛盾したら false（何も変えない）
    public mutating func apply(_ piece: VoicePiece) -> Bool {
        guard piece.isFinal else {
            volatile = piece.text
            return true
        }
        // 始まりが、前に確定した区間の終わりより前なら、順が戻った・重なった（認識器の並びを信じず、失敗にする）
        if let start = piece.start, let last = confirmedEnd, start < last { return false }
        confirmed += piece.text
        volatile = ""
        if let end = piece.end { confirmedEnd = end }
        return true
    }
}
