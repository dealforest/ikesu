import Foundation
import Observation
import IkesuProtocol
import IkesuCore
import IkesuLink
/// 添付の1枚（id は Draft.imageIds のもの。画面の行を見分ける）
public struct AttachmentItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let data: Data
}

/// 添付の並びの1か所。外す・戻すでは、場所は動かさず、中身だけがその場で替わる（押した所に、別の写真のボタンを来させない）
public enum AttachmentSlot: Equatable, Sendable {
    case image(UUID)
    case restore(UUID)   // 直前に外した1枚（「元に戻す」がある）
    case gone(UUID)      // その前に外した物（写真の中身は持たない。場所だけ）
}

/// 判断待ちの1件の詳細（設計 6.1・6.7・7.6）。作るのは DecisionsPanelModel だけ。`panel.detail === self` が「今の詳細か」の1つの判定
@MainActor @Observable public final class DecisionDetailModel {
    @ObservationIgnored let app: AppModel
    // weak: パネルが詳細を持つ（循環を作らない）。パネルが無くなった後は「今の詳細ではない」と見る（isCurrent）
    @ObservationIgnored weak var panel: DecisionsPanelModel?
    /// 読み込み中の添付の数（受け付けた addAttachment のうち、Attachment.prepare から戻っていないもの）
    private var loadingCount = 0
    /// 最後に扱った鍵の状態（まだ扱っていなければ nil）。読み上げの焦点を入れるかは、これとの違いで決める
    @ObservationIgnored private var lastLocked: Bool?
    /// 読み上げの焦点を見出しへ入れた回数（試験から見る。入れるのは画面の enterSpokenHeading だけ）
    @ObservationIgnored public private(set) var headingFocusEntries = 0
    /// 固定しない時に本文の末尾へ足す余白（知らせの高さの最大）。詳細を閉じるまで減らさない。画面が作り直されても残る（幅の切り替え）
    public private(set) var reservedMargin = 0.0

    /// 読み上げの焦点を見出しへ移すか。初めて呼ばれた時は true。2回目からは、前に扱った鍵の状態と違い、かつ狭い幅（手前の1枚のシート）の時だけ true。
    /// 広い幅（PC の画面と横に並ぶ）で変わった分は、扱ったものとして覚える（後で幅を替えても、読み直さない）
    public func headingFocusRequest(locked: Bool, compactWidth: Bool) -> Bool {
        defer { lastLocked = locked }
        guard let before = lastLocked else { return true }
        return before != locked && compactWidth
    }
    public func noteHeadingFocusEntered() { headingFocusEntries += 1 }
    /// 目次のボタンで飛んだ回数（試験から見える。飛んだ時に1回だけ増える）
    @ObservationIgnored public private(set) var outlineJumps = 0
    public func noteOutlineJump() { outlineJumps += 1 }
    public func reserveMargin(_ height: Double) { if height > reservedMargin { reservedMargin = height } }

    init(app: AppModel, panel: DecisionsPanelModel, decisionId: String) {   // 作るのは DecisionsPanelModel だけ
        self.app = app
        self.panel = panel
        self.decisionId = decisionId
        // 開く前に一覧で確かめてあるので、一覧に無ければ id の先頭（"~" の前）が PC の登録の UUID
        self.source = app.store.items.first(where: { $0.id == decisionId })?.source
            ?? String(decisionId.prefix(while: { $0 != "~" }))
    }
    public let decisionId: String   // 表示用の id
    /// この詳細の実体が開いている間に、この質問の自分の成功を受けた（巡回で閉じるのを止める判定に使う。詳細の実体と一緒に消える）
    public internal(set) var ownAnswered = false
    public let source: String   // PC の登録の UUID

    /// 今の判断待ちの中身。一覧にあればそれ、無くて送った時の中身があればそれ（送信中に一覧から消えた分）
    private var currentDecision: Decision? {
        app.store.items.first(where: { $0.id == decisionId }) ?? app.answers.submittedDecision(for: decisionId)
    }
    /// 今の詳細か（panel.detail === self の1つの判定。パネルが無くなった後は、今の詳細ではない）
    /// 今の詳細か（閉じた・替えた後の古い詳細では false）。画面が、遅れて届いた結果を入れる前に見る
    public var isCurrent: Bool { panel?.detail === self }
    private var operable: Bool { app.connections.sources[source]?.auth == .operable }
    private var connected: Bool {
        guard let auth = app.connections.sources[source]?.auth else { return false }
        return auth != .disconnected && auth != .connecting
    }

    public var parts: [DecisionPart] {   // DecisionPresentation.parts。送った時の中身も、一覧に無い時はそれから作る
        guard let d = currentDecision else { return [] }
        return DecisionPresentation.parts(item: d.raw, locked: locked, readOnly: readOnly, connected: connected)
    }
    public var draft: Draft {
        get { app.answers.draft(for: decisionId) }
        set {   // 公開 setter は canEdit が false の間は何も変えない
            guard canEdit else { return }
            app.answers.setDraft(newValue, for: decisionId)
        }
    }
    public var status: AnswerStatus { app.answers.status(for: decisionId) }
    /// 利用者の操作を受けてよいか（下の5つの共通の条件）。自分が今の詳細で（閉じた・替えた後の古い詳細からは、何もできない）、その PC が操作できて、項目が見出しだけ・閲覧のみでない
    private var acceptsInput: Bool { isCurrent && operable && !locked && !readOnly }
    /// 下の5つは、設計 6.7「回答の状態ごとの操作」の表のとおり（status と、鍵・閲覧のみ・操作できるか、から決まる）。**その項目が headingOnly または readOnly なら、5つとも false**（PC が操作できても。operate_ok の後で snapshot がまだ届いていない間を含む）
    public var canEdit: Bool {   // 選択肢・コメント・添付を変えられる（.idle・.failed だけ）
        guard acceptsInput else { return false }
        switch status {
        case .idle, .failed: return true
        default: return false
        }
    }
    public var canAnswer: Bool {   // **選択の条件は付けない**（操作できれば押せる。K/MainActivity.kt:529。全部が空なら、AnswerTracker.submit が送らずに .failed("回答が空です") にする）
        guard acceptsInput else { return false }
        switch status {
        case .idle, .failed, .unknown: return true
        default: return false
        }
    }
    public var canLater: Bool {   // 操作できて、.answered でないとき（送信中・再接続待ちでも押せる。表の「あとで」の列）
        guard acceptsInput else { return false }
        if case .answered = status { return false }
        return true
    }
    public var canStartVoice: Bool { canEdit && allowText }   // コメントの録音を始められる（canEdit と同じ条件で、allowText のとき）。**止めるときには見ない**（VoiceModel.buttonEnabled が、自分の録音中は true を返す）
    public var canAddImage: Bool { canEdit && allowText && draft.images.count < Attachment.maxCount }   // 「写真を選ぶ」「カメラで撮る」を押せるか（canEdit で、allowText で、添付が4枚より少ない）
    /// **「写真を選ぶ」のボタンが呼ぶ閉包**（画面の側が入れる。中身は、canAddImage を確かめて、自分の PickerSheetState に present(.attachmentPhotos(limit:)、context: この詳細)）。ボタンは、これを呼ぶだけ（試験も、同じ道で開ける）
    @ObservationIgnored public var onPickPhoto: (() -> Void)?
    /// **app.connections.isLocked(その項目)**（判定は ConnectionManager の1つ。一覧の行と同じ。PC の本文を読めても、本文がまだ届いていない新しい判断待ちは見出しだけ）。送信待ちで「送った時の中身」を出している間は、今までどおり
    public var locked: Bool { currentDecision.map { app.connections.isLocked($0) } ?? true }
    private var readOnly: Bool { currentDecision?.readOnly ?? true }
    public var mediaRows: [MediaRow] {
        guard !locked, let d = currentDecision else { return [] }   // 鍵がかかっている間は、中身（メディアの名前など）を出さない
        return MediaRows.rows(item: d.raw, remoteId: d.remoteId,
                              cached: { [app] locator in app.media.cachedExpiry(source: d.source, locator: locator) },
                              now: app.deps.now())
    }
    public var optionRows: [OptionRow] {   // DecisionPresentation.optionRows に、下書きの選択を渡したもの（鍵がかかっている間は空）
        guard !locked, let d = currentDecision else { return [] }
        let current = draft
        return DecisionPresentation.optionRows(item: d.raw, selected: current.options, groupChoice: current.groupChoice)
    }
    public var multiSelectGuide: String? {   // 複数選択のときだけ
        guard !locked, let d = currentDecision, d.raw.bool("multi_select") else { return nil }
        return DecisionPresentation.multiSelectGuide(selected: draft.options.count)
    }
    public var allowText: Bool { currentDecision?.raw.bool("allow_text") ?? false }   // allow_text。**false なら、コメント・🎤・添付の全部を出さない**（K/MainActivity.kt:496-523。付けて送ると PC が断る）
    public var answerLabel: String {   // .unknown は「保存状態を確認」、.sending は「送信中」、.awaitingReconnect は「送信待ち」、.answered は「回答しました」、ほかは DecisionPresentation.answerLabel（K/MainActivity.kt:529）
        switch status {
        case .sending: return "送信中"
        case .awaitingReconnect: return "送信待ち"
        case .unknown: return "保存状態を確認"
        case .answered: return "回答しました"
        case .idle, .failed:
            let multi = currentDecision?.raw.bool("multi_select") ?? false
            return DecisionPresentation.answerLabel(multiSelect: multi, selected: draft.options.count)
        }
    }
    /// ボタンの上に出す、回答の状態の1行（固定のバーと末尾で、同じ文）。idle は出さない。
    /// 送信待ちは、PC が操作できるかで文が替わる（操作できる時は、先の回答の後ろで待っているだけ）。失敗は、下書きが残っている時だけ
    public var answerStateNote: String? {
        switch status {
        case .idle: return nil
        case .sending: return "PC の返事を待っています"
        case .awaitingReconnect:   // 送るのは、認証（操作できる）の後。つながっていても、認証をやめていれば送らない
            if operable { return "送信を待っています" }
            return connected ? "顔・指紋で操作を再開すると、同じ回答を自動で送ります" : "つながって認証すると、同じ回答を自動で送ります"
        case .unknown: return "PC に保存されたか確認できません"
        case .answered: return "PC が受け取りました"
        case .failed: return draft.isBlank ? nil : "書いた内容は残っています"
        }
    }
    /// 閲覧のみの詳細（①の後）で、送らずに残した下書きがある時の1行（閲覧のみの文の下）。回答の状態の文（answerStateNote）が出ている時は出さない（同時に1つ）
    public var draftKeptNote: String? {
        // 認証済み（操作できている）なら、何も出さない。snapshot の前の一瞬に、別の文がちらつくのを避ける
        guard readOnly, !operable, answerStateNote == nil, app.answers.hasUnsentDraft(for: decisionId) else { return nil }
        // 上の「再接続しました」（つながっている）と「回線が切れています」（つながっていない）と、同じ分け方
        if connected { return "書きかけの回答は残っています。顔・指紋で操作を再開すると、続きから答えられます" }
        return "書きかけの回答は残っています。つながって認証すると、続きから答えられます"
    }
    /// 閲覧のみの文の下の「顔・指紋で操作再開」を出すか。つながっていて、まだ認証が通っていない時だけ（認証が通った後は、押しても認証は始まらないので出さない）
    public var showsResumeButton: Bool { connected && !operable }
    /// 回答のバーに出す、選んだ内容の1行。鍵がかかっている間と、下書きから送る時でない間（送信中・再接続待ち・確認待ち・回答済み）は nil
    public var answerSummary: String? {
        guard !locked, let d = currentDecision else { return nil }
        switch status {
        case .idle, .failed: break
        case .sending, .awaitingReconnect, .unknown, .answered: return nil
        }
        let payload = AnswerTracker.payload(draft: draft, decision: d)
        let listed = d.raw.array("options")
        var labelOf: [[UInt16]: String] = [:]                       // id の UTF-16 の並び → ラベル（表は1回だけ作る）
        for option in listed { labelOf[Self.key(option.string("id"))] = option.string("label") }
        var labels: [String] = []
        var unlisted = 0
        for id in payload.options {
            if let label = labelOf[Self.key(id)] { labels.append(label) } else { unlisted += 1 }
        }
        return AnswerBar.summary(labels: labels, unlisted: unlisted, hasOptions: !listed.isEmpty,
                                 hasComment: !payload.text.isEmpty, images: payload.images.count)
    }
    /// 単一選択は、選んでいるものをもう一度押しても外れない。複数選択は足し引き。group の行を押したときは、今出ている選択肢の id を渡す（既定のままでも選べる。K/MainActivity.kt:614）
    public func toggle(option: String) {
        guard canEdit, let d = currentDecision else { return }
        let multi = d.raw.bool("multi_select")
        let options = d.raw.array("options")
        let wanted = Self.key(option)
        guard let obj = options.first(where: { Self.key($0.string("id")) == wanted }) else { return }   // 判断待ちに無い選択肢は、何もしない
        var next = draft
        let group = obj.string("group")
        if !group.isEmpty { next.groupChoice[ExactText(group)] = option }
        if multi {
            // 外す相手: group の行なら同じ group の全部、そうでなければその選択肢だけ
            let members = group.isEmpty ? [wanted] : Self.memberKeys(of: group, in: options)
            let before = next.options.count
            next.options.removeAll { members.contains(Self.key($0)) }
            if next.options.count == before { next.options.append(option) }   // 選んでいる物（同じ group の物）を押したときは、外すだけで入れない（Kotlin の clear = toggle && checked）
        } else {
            next.options = [option]
        }
        app.answers.setDraft(next, for: decisionId)
    }
    /// 選択肢と group は、UTF-16 の並びで見分ける（Swift の == は、合成済みの文字と結合文字の並びを同じと見る）
    private static func key(_ text: String) -> [UInt16] { Array(text.utf16) }
    /// その group の選択肢の id。1回だけ作る（選んだ物の1つごとに一覧を探すと、選択肢の数の2乗になる）
    private static func memberKeys(of group: String, in options: [JSONValue]) -> Set<[UInt16]> {
        let wanted = key(group)
        return Set(options.lazy.filter { key($0.string("group")) == wanted }.map { key($0.string("id")) })
    }
    public private(set) var openGroup: String?   // 選択肢を、行の下に開いている group（1つだけ。初めは nil）。**標準のプルダウン（Picker・Menu）は使わない**（設計 6.1）
    /// 行の中のボタン。開いていれば閉じ、閉じていれば開く（別の group が開いていれば、そちらを閉じて開く）。canEdit が false なら何もしない
    public func toggleGroup(_ group: String) {
        guard canEdit else { return }
        openGroup = openGroup.map(Self.key) == Self.key(group) ? nil : group
    }
    /// 行の下に開いた選択肢を押した。選んで、openGroup を nil にする。その組の選択肢でなければ、何もしない（1つの組から2つを選んだ形にしない）
    public func choose(group: String, option: String) {
        guard canEdit, let d = currentDecision else { return }
        let multi = d.raw.bool("multi_select")
        let options = d.raw.array("options")
        let wanted = Self.key(option)
        let wantedGroup = Self.key(group)
        guard !group.isEmpty,
              options.contains(where: { Self.key($0.string("id")) == wanted && Self.key($0.string("group")) == wantedGroup }) else { return }
        var next = draft
        next.groupChoice[ExactText(group)] = option
        if multi {
            let members = Self.memberKeys(of: group, in: options)
            next.options.removeAll { members.contains(Self.key($0)) }
            next.options.append(option)
        } else {
            next.options = [option]
        }
        app.answers.setDraft(next, for: decisionId)
        openGroup = nil
    }
    /// 写真・カメラ（どちらも同じ道。画面は、PickedItem.load をそのまま渡す）。load の nil = 選んだ・撮ったのに、中身を読めなかった（選ばずに閉じた・撮らずに閉じた時は、画面がこれを呼ばない）。順は、ここ1か所:
    /// (1) **受け付けるか**: 自分が今の詳細（panel.detail === self）でなければ、何もしない（load も呼ばない。選ぶ画面を出した後に詳細を離れ、結果が遅れて届いた）。**canEdit・canAddImage は見ない**（見るのは、選び始める時の画面の側だけ。選んでいる間に通信が切れて閲覧のみになっても、受け付ける）。
    /// (2) **受け付けた時**: attachmentError を nil にし（前の文を消すのは、ここ・removeAttachment・詳細を閉じる・替える。足した時には消さない）、読み込み中の数を 1 増やす（番号は覚えない）。
    /// (3) **await Attachment.prepare(limit: attachmentLimit, load: load)**。**このモデルが待つのは、この1回だけ**（読む・大きさ・形式・変換・変えた後の大きさは、全部この中で、MainActor の外で進む）。
    /// (4) **戻った後に、もう1回、自分が今の詳細か（panel.detail === self）を見る**。違えば、結果を捨てて終わり。同じなら、読み込み中の数を 1 減らす（数を減らすのは、ここだけ）。
    /// (5) 結果: .failure(.tooLarge) → attachmentError に Attachment.message(.tooLarge)。.failure(.unreadable) → 「画像を開けません」（K/MainActivity.kt:919-922）。
    ///     **戻った時に allowText が false なら、結果を捨てて終わり**（文も出さない。添付の行が、もう出ていない）。
    ///     .success(中身) → **枚数**（Attachment.check。5枚目になる分は足さず、Attachment.message(.tooMany)）→ 下書きに足す。**(4) から後は、待たずに続けて行う**。
    /// **足すときに draft の公開 setter を通さない**（公開 setter は canEdit が false の間は何も変えない。① で閲覧のみの間に読み終えた写真も足すため、内部の手順で足す）
    public func addAttachment(load: @escaping @MainActor () async -> Data?) async {
        guard isCurrent else { return }   // (1)
        attachmentError = nil   // (2)
        loadingCount += 1
        let result = await Attachment.prepare(limit: attachmentLimit, load: load)   // (3)
        guard isCurrent else { return }   // (4) 違えば捨てる（数は減らさない）
        loadingCount -= 1
        guard allowText else { return }   // 読んでいる間に、コメントを書けない物になった: 見えない添付を作らない
        switch result {   // (5)
        case .failure(.tooLarge):
            attachmentError = Attachment.message(.tooLarge)
        case .failure(.unreadable):
            attachmentError = "画像を開けません"
        case .success(let data):
            var next = app.answers.draft(for: decisionId)
            if let rejection = Attachment.check(count: next.images.count, bytes: data.count) {
                attachmentError = Attachment.message(rejection)
            } else {
                var slots = attachmentSlots
                next.appendImage(data)
                if let r = removed {   // 別の画像を足した: 取り消しの1枚は、もう戻せない（場所だけ残す）
                    for i in slots.indices where slots[i] == .restore(r.id) { slots[i] = .gone(r.id) }
                }
                if let added = next.imageIds.last { slots.append(.image(added)) }
                slotState = slots
                removed = nil
                app.answers.setDraft(next, for: decisionId)
            }
        }
    }
    var attachmentLimit: Int = Attachment.maxBytes   // prepare に渡す上限。変えるのは試験だけ（小さくして、変えた後に超える場合を作る）
    /// 今の下書きの添付（並びは下書きの並びどおり。読む時に何も書き換えない）。行の識別子は id で、画像と一緒に動く
    public var attachments: [AttachmentItem] {
        zip(draft.imageIds, draft.images).map { AttachmentItem(id: $0.0, data: $0.1) }
    }
    /// 添付を1枚外す（id で選ぶ。canEdit のときだけ。文は消す。無い id は何もしない）。その場所は「元に戻す」の行になり、前の「元に戻す」は場所だけ残して中身を捨てる
    public func removeAttachment(id: UUID) {
        guard canEdit else { return }
        attachmentError = nil
        var next = app.answers.draft(for: decisionId)
        guard let taken = next.removeImage(id: id) else { return }
        var slots = attachmentSlots
        guard let at = slots.firstIndex(of: .image(id)) else { return }
        for i in slots.indices {
            if case .restore(let previous) = slots[i] { slots[i] = .gone(previous) }
        }
        slots[at] = .restore(id)
        slotState = slots
        removed = RemovedAttachment(id: id, data: taken.data)   // 直前の1枚だけ持つ（前のは捨てる）
        app.answers.setDraft(next, for: decisionId)
    }
    /// 「元に戻す」: 直前に外した1枚を、元の id と、その場所（前にある写真の数の位置）へ戻す。今の詳細で、足せる時（canAddImage）だけ。それ以外は何もせず、removed は残す
    public func restoreAttachment() {
        guard isCurrent, canAddImage, let r = removed else { return }
        var slots = attachmentSlots
        guard let at = slots.firstIndex(of: .restore(r.id)) else { return }
        let place = slots[..<at].filter { if case .image = $0 { return true } else { return false } }.count
        var next = app.answers.draft(for: decisionId)
        next.insertImage(r.data, id: r.id, at: place)
        slots[at] = .image(r.id)
        slotState = slots
        removed = nil
        app.answers.setDraft(next, for: decisionId)
    }
    /// 添付の並び（画面が読む物）。下書きと必ず合わせる（読む時に、下書きの写真の並びと、外した1枚の有無から作る）
    public var attachmentSlots: [AttachmentSlot] {
        Self.reconciled(slotState, imageIds: draft.imageIds, restoring: removed?.id)
    }
    /// 並びを下書きに合わせる（純粋）。下書きに無い写真は出さず、並びに無い写真は最後に足す。戻せる1枚（restoring）以外の「戻す」は出さない。「外した」の場所は残す
    static func reconciled(_ slots: [AttachmentSlot], imageIds: [UUID], restoring: UUID?) -> [AttachmentSlot] {
        var out: [AttachmentSlot] = []
        var placed = Set<UUID>()
        for slot in slots {
            switch slot {
            case .image(let id):
                guard imageIds.contains(id), placed.insert(id).inserted else { continue }
                out.append(slot)
            case .restore(let id):
                guard id == restoring, placed.insert(id).inserted else { continue }
                out.append(slot)
            case .gone:
                out.append(slot)
            }
        }
        for id in imageIds where !placed.contains(id) { out.append(.image(id)) }
        return out
    }
    /// 「写真を選ぶ」「カメラで撮る」を押した時だけ、外した物の場所（.gone）を片付ける（選ぶ画面が前に出るので、動いても押し間違えない。.restore は残す）
    public func clearGone() {
        slotState = attachmentSlots.filter { if case .gone = $0 { return false } else { return true } }
    }
    /// 取り消し用の1枚と、外した場所を消す（詳細を離れる・① の切れた・鍵・送る時に呼ぶ。下書きは消さない）
    func discardTransient() {
        removed = nil
        slotState = []
    }
    public private(set) var attachmentError: String?
    /// 直前に外した1枚（「元に戻す」の材料）。足した時・送った時・詳細を離れた時・① で消える（直前の1枚だけ）
    public private(set) var removed: RemovedAttachment?
    /// 外した1枚の、元の id と中身（場所は、並び（attachmentSlots）が持つ）
    public struct RemovedAttachment: Equatable, Sendable {
        public let id: UUID
        public let data: Data
    }
    /// 添付の並びの元（画面に出す前の物。読む時は attachmentSlots が下書きに合わせる）
    private var slotState: [AttachmentSlot] = []
    /// 「カメラで撮る」を押したが、カメラが許可されていない（画面が CameraAccess.isDenied を見て、撮る画面を出さずに呼ぶ）。自分が今の詳細なら、attachmentError を「カメラが許可されていません。設定アプリで、ikesu のカメラを許可してください。」（設計 6.7。登録の画面と同じ文）にする。消える時は、ほかの attachmentError と同じ
    public func cameraDenied() {
        guard isCurrent else { return }
        attachmentError = "カメラが許可されていません。設定アプリで、ikesu のカメラを許可してください。"
    }
    public var attachmentLoading: Bool { loadingCount > 0 }   // この詳細で受け付けた addAttachment(load:) が、まだ終わっていない（1つ以上）。**Attachment.prepare から戻るまで**（読み終えても、変換が終わるまでは true）
    /// この端末の中で止めた・持てなかった回答の回数（空の回答・上限超えで、失敗の文が出た時に1つ増える）。画面が、失敗の文まで動かすのに使う（文が同じでも、押し直したことが分かる）
    public private(set) var failureNotice = 0
    /// voiceBusy は、**この判断待ちの**コメントの準備中・録音中・文字にしている最中か（画面が voice.owner == .comment(decisionId:) を渡す。PC の画面への録音や、ほかの判断待ちの文字起こしでは false）。true なら送らずに app.showToast（「話した内容を文字にし終わってから送ってください」。K/MainActivity.kt:875）
    /// **この詳細で写真・カメラの読み込み中（attachmentLoading）も、送らずに app.showToast（「写真を読み込み終わってから送ってください」）**。読み込みが終わった・失敗した・片付けで解ける（選ばずに閉じた・撮らずに閉じた時は、addAttachment が呼ばれないので、読み込み中にならない）
    public func answer(voiceBusy: Bool) {
        guard isCurrent else { return }   // 閉じた・替えた後の古い詳細からは、知らせも出さない
        if voiceBusy {
            app.showToast("話した内容を文字にし終わってから送ってください")
            return
        }
        if attachmentLoading {
            app.showToast("写真を読み込み終わってから送ってください")
            return
        }
        guard canAnswer, let d = currentDecision else { return }
        if case .unknown(let sequence) = status {
            retryUnknownAnswer(sequence)
            return
        }
        if app.answers.submit(decision: d) == nil {
            // 送れなかった（空・上限超え）: 取り消しの1枚は残す（直して送り直せるように）。失敗の文が出た時だけ数える
            if case .failed = status { failureNotice += 1 }   // 画面は、同じ文のままでも、失敗の文まで動かす
        } else {
            discardTransient()   // 本当に送った: 取り消しの1枚は消す（送った中身に、戻す物は残さない）
        }
    }
    /// 「あとで」。answers.later が true を返したときだけ、一覧へ戻る（判断待ちは一覧に残る）。false なら詳細のまま
    public func later() {
        guard canLater, let d = currentDecision else { return }
        if app.answers.later(decision: d) { panel?.laterAccepted(self) }
    }
    /// 「10分後」を押せるか。押した時と画面の `.disabled` が、この1つを見る。今の詳細で、鍵がかかっていず、回答済みでない。
    /// 新しく予約するのは、今も一覧にある質問だけ（送信の後で一覧から消えた質問は、通信が切れていても予約しない）。予約済みの取り消しは、いつでもできる
    /// 「あとで」の読み上げの補足。順に見ている間（この詳細が巡回の今の質問）は「次へ進みます」、それ以外は「一覧に戻ります」
    public var laterHint: String {
        if let t = panel?.tour, t.running, t.index < t.ids.count, t.ids[t.index] == decisionId { return "PC に伝えて次へ進みます" }
        return "PC に伝えて一覧に戻ります"
    }
    public var canRemind: Bool {
        isCurrent && !locked && status != .answered
            && (app.store.ids.contains(decisionId) || app.reminders.isSet(for: decisionId))
    }
    /// 「10分後」。canRemind の時だけ。PC には何も送らない。詳細も閉じない
    public func remindTapped() {
        guard canRemind else { return }
        app.reminders.toggle(.init(id: decisionId, source: source))
    }
    /// メディアを開く（app.media.open に、この詳細の source・decisionId と、行の locator・kind・name を渡す）。false なら、知らせを出すだけ（開けるかの条件は MediaFetcher.open の1か所）。結果は app.media.state に出る
    public func fetch(row: MediaRow) {
        guard isCurrent else { return }   // 閉じた詳細から始めると、止める人がいない
        let opened = app.media.open(source: source, locator: row.locator, kind: row.kind, name: row.name, decisionId: decisionId)
        if !opened { app.showToast("顔・指紋で開いて接続中にすると取得できます") }
    }
    /// 「保存状態を確認」を押した。押せる条件は「回答する」と同じ（canAnswer。切れている・鍵・閲覧のみの間は、何もしない）。answers.retryUnknown が false（送る列に積めない）なら、送れなかった知らせ（ScreenSendBlock.none の文）
    public func retryUnknown() {
        guard canAnswer, case .unknown(let sequence) = status else { return }
        retryUnknownAnswer(sequence)
    }

    private func retryUnknownAnswer(_ sequence: String) {
        if !app.answers.retryUnknown(sequence: sequence) {
            app.showToast(ScreenSendBlock.none.failureText)
        }
    }
}
