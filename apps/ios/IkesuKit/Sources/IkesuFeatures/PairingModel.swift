import Foundation
import Observation
import IkesuProtocol
import IkesuLink

/// 登録の手順の命令。「PC を追加」の画面と、0台の面の手順が、この1つの値を使う（同じ文を2か所に書かない）
public enum PairingCopy {
    public static let command = "ikesu bridge android pair --name 自宅Mac"
    /// 「Mac の準備のしかた」の開き先（README の節「Mac の準備」）。押した時だけ開く（画面が自動で開くことはない）
    // 日本語の見出しは %エンコードして書く（URL(string:) が nil にならないように）。README の節「Mac の準備」へ直接行く
    public static let guideURL = URL(string: "https://github.com/kazuph/ikesu/blob/main/apps/ios/README.md#mac-%E3%81%AE%E6%BA%96%E5%82%99")!
}

/// QR での PC の登録（設計 6.7「登録」・8.4・7.4）。読み取り → 名前と指紋の確認 → 登録（接続 → 6桁 → paired）→ 保存
@MainActor @Observable public final class PairingModel: LockSweeping {
    public enum Step: Equatable, Sendable { case idle, unavailable(String), cameraDenied, scanning, confirmPC(name: String, fingerprint: String), connecting, confirmSAS(String), done, failed(String) }   // cameraDenied: 画面が「設定アプリを開く」ボタンを出す（UIApplication.openSettingsURLString）。confirmSAS: 6桁を見せるだけ（端末のボタンは「やめる」だけ。K/Pairing.kt:46）

    // 強い参照でよい: AppModel と、このモデルは、どちらもアプリの終わりまで生きる（register で互いに持ち合うので、試験の中でも解放されない）
    @ObservationIgnored let app: AppModel
    public private(set) var step: Step {   // 書き換えてから知らせる（理由は AppModel.ui）
        get { access(keyPath: \.step); return stepNow }
        set {
            stepNow = newValue
            withMutation(keyPath: \.step) {}
            // 理由（失敗・許可の案内・使えない）に入るたびに数える。同じ理由で続けて失敗しても進む（画面は、この数が変わるたびに理由へ送る）
            switch newValue {
            case .failed, .unavailable, .cameraDenied: reasonNumber += 1
            default: break
            }
        }
    }
    @ObservationIgnored private var stepNow: Step = .idle
    /// 理由が出た回数。読み取りの途中・成功・やめるでは進まない
    public private(set) var reasonNumber = 0
    /// 読み取りの準備（qr.prepare()）を待っている間の印。画面が見る（step はまだ変えない）
    private var preparing = false
    /// 読み取りの番号（設計 7.6「番号と実体の表」の「読み取りの番号」）。始める・やめる・③ で進める。待ちから戻った時に、始めた時の番号と比べる
    @ObservationIgnored private var readNumber = 0
    /// 準備（qr.prepare()）を待っている Task。やめたら取り消す（押すたびに残さない）
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    /// 名前と指紋の確認の間だけ持つ、読めた QR の中身（確認を閉じる・登録を始める・失敗で捨てる）
    @ObservationIgnored private var code: PairingCode?
    /// 今の登録の実体（接続の流れ）。取り消した・終わった実体は、ここから外す
    @ObservationIgnored private var flow: PairingFlow?
    /// 今の登録で使う、操作用の公開鍵（confirmPC() で取った物。保存の直前に、今の鍵と同じかを比べる）
    @ObservationIgnored private var operateSPKI: Data?

    public init(app: AppModel) {
        self.app = app
        // 全部の保存されるプロパティが入ってから、自分を登録する（作る側・試験は呼ばない）
        app.register(self)
    }

    /// 登録の途中か（準備を待っている間・.scanning・.confirmPC・.connecting・.confirmSAS で true）。画面は、これだけを見て、シートを払えなくし、前の段へ戻るのを止める
    public var inProgress: Bool {
        if preparing { return true }
        switch step {
        case .scanning, .confirmPC, .connecting, .confirmSAS: return true
        case .idle, .unavailable, .cameraDenied, .done, .failed: return false
        }
    }
    /// QR の登録を始められるか = 登録の途中でない（inProgress が false）、かつ app.ui.keyError が nil。画面は、これを見て QR のボタンを押せなくする（理由は、同じ画面の鍵の所に出ている）。**ui.keyError の文を、step に写さない**（作り直しに成功した後に、古い文が残る所を作らない）
    public var canBegin: Bool { !inProgress && app.ui.keyError == nil }

    /// 0台の面の「QR を読み取る」。「PC を追加」を開き、始められる時だけ読み取りを始める（QR の面はその中。始められない理由も、そこに出ている）
    public func beginFromFirstScreen() {
        app.openAddMachine()
        begin()   // canBegin でなければ、begin が何もしない
    }
    /// 読み取りを始める。canBegin が false なら、何もしない。始めに鍵（operateKey.publicSPKI）を確かめ、作れなければ始めない（.unavailable に OperateKeyFailure の文）。**ここでは、作れるかを見るだけで、値は持たない**（登録に使う公開鍵は、confirmPC() が取る）。次に番号を進めて qr.prepare() を待ち、unsupported → .unavailable(「この端末では読み取れません。貼り付けで登録してください」)、denied → .cameraDenied。
    /// ready → 先に step = .scanning にしてから qr.start(...)（start の中から同期で届いた文字・失敗も受ける）。失敗（onFailure）は、読み取りを1回止めて .unavailable（「QR の読み取りを始められませんでした。貼り付けで登録してください」）。
    /// 始められるのは、step が .idle・.unavailable・.cameraDenied・.failed・.done のときだけ（準備を待っている間・.scanning・.confirmPC・.connecting・.confirmSAS では、何もしない）
    public func begin() {
        guard canBegin else { return }
        do {
            _ = try app.deps.operateKey.publicSPKI()
        } catch let failure as OperateKeyFailure {
            step = .unavailable(operateKeyFailureText(failure))
            return
        } catch {
            step = .unavailable(keyFailedText)
            return
        }
        readNumber += 1
        let number = readNumber
        preparing = true
        prepareTask = Task { [weak self] in
            guard let self, number == self.readNumber else { return }   // 始まる前に、やめていた
            let readiness = await self.app.deps.qr.prepare()
            self.prepared(readiness, number)
        }
    }

    /// 準備の返り。番号が違えば（やめた・次を始めた後に来た）何もしない（step にも触らず、qr.stop も呼ばない）
    private func prepared(_ readiness: QRReadiness, _ number: Int) {
        guard number == readNumber else { return }
        preparing = false
        prepareTask = nil
        switch readiness {
        case .unsupported:
            step = .unavailable("この端末では読み取れません。貼り付けで登録してください")
        case .denied:
            step = .cameraDenied
        case .ready:
            step = .scanning
            app.deps.qr.start(onText: { [weak self] text in self?.received(text, number) },
                              onFailure: { [weak self] in self?.readFailed(number) })
        }
    }

    /// 読めた文字。今の番号で、読み取り中のときだけ受ける（同じ QR を何度も知らせるので、2回目からは捨てる）
    private func received(_ text: String, _ number: Int) {
        guard number == readNumber else { return }
        scanned(text)
    }

    /// 読み取りが始められなかった・使えなくなった（1つの知らせ）。今の番号で、読み取り中のときだけ、読み取りを1回止める
    private func readFailed(_ number: Int) {
        guard number == readNumber, case .scanning = step else { return }
        readNumber += 1
        app.deps.qr.stop()
        step = .unavailable("QR の読み取りを始められませんでした。貼り付けで登録してください")
    }

    /// 読めた QR の文字（読み取り中だけ受ける）。読み取りを止め、PairingCode.parse が断ったら、その理由の文を失敗にする。読めたら名前と指紋の確認へ
    public func scanned(_ text: String) {
        guard case .scanning = step else { return }
        readNumber += 1
        app.deps.qr.stop()
        do {
            let parsed = try PairingCode.parse(text, now: app.deps.now(), policy: app.deps.urlPolicy)
            guard let fingerprint = pcFingerprint(bridge: parsed.bridge) else {
                step = .failed("QR の中身の長さが合いません")
                return
            }
            code = parsed
            step = .confirmPC(name: parsed.name, fingerprint: fingerprint)
        } catch let rejection as ParseRejection {
            step = .failed(rejection.message)
        } catch {
            step = .failed("この QR は ikesu のペアリング用ではありません")
        }
    }

    /// 名前と指紋を確かめた → 登録に使う公開鍵を、ここで、同期で取る（operateKey.publicSPKI()）。その値を PairingFlow に渡し、保存の直前の比較にも使う。ui.keyError があれば、取らずに cancel() と同じ（.idle。接続は作らない）。取れなければ、接続を1つも作らずに .failed（OperateKeyFailure の文）。取れたら PairingFlow を始める。paired が届いたら（PairingState.done）、利用者の操作を待たずに保存する（finishPairing）。
    public func confirmPC() {
        guard case .confirmPC = step, let parsed = code else { return }
        if app.ui.keyError != nil {
            cancel()
            return
        }
        let spki: Data
        do {
            spki = try app.deps.operateKey.publicSPKI()
        } catch let failure as OperateKeyFailure {
            code = nil
            step = .failed(operateKeyFailureText(failure))
            return
        } catch {
            code = nil
            step = .failed(keyFailedText)
            return
        }
        let noise: Data
        do {
            noise = try app.identity.noisePrivateKey()
        } catch {
            code = nil
            step = .failed("登録できませんでした: 接続を準備できませんでした")
            return
        }
        code = nil
        let made = PairingFlow(code: parsed, deviceName: app.deps.deviceName, noisePrivateKey: noise,
                               operateSPKI: spki, links: app.deps.links, newMachineId: app.deps.newId)
        flow = made
        operateSPKI = spki
        step = .connecting
        watch(made)
        made.start()
    }

    /// 登録の流れの状態を見る。変わった知らせを受けたら（次の順で、その時の今の実体の state を読む）flowChanged へ
    private func watch(_ f: PairingFlow) {
        withObservationTracking {
            _ = f.state
        } onChange: { [weak self] in
            Task { @MainActor in self?.flowChanged() }
        }
    }

    /// 状態が変わった知らせ。今の実体（flow）でなければ何もしない（取り消した後・次の登録の後に届いた古い実体の結果は、捨てる）。今の実体の state だけを読む
    private func flowChanged() {
        guard let f = flow else { return }
        switch f.state {
        case .connecting:
            break
        case .confirm(let sas):
            if case .connecting = step { step = .confirmSAS(sas) }
        case .failed(let text):
            release()
            step = .failed(text)
            return
        case .done(let m):
            finishPairing(m)
            return
        }
        watch(f)
    }

    /// paired を受けた後の保存。登録に使った公開鍵を、今の鍵と比べる（読み取りは1回だけ。鍵は作らない）。同じなら app.addMachine。成功したら .done・「<名前> を登録しました」・PC の一覧のシートを閉じる。投げた・違った・読めなかったら、保存せずに失敗（ui.keyError には触らない）
    private func finishPairing(_ m: Machine) {
        let expected = operateSPKI
        release()
        guard let expected, let now = app.deps.operateKey.existingSPKI(), now == expected else {
            step = .failed("登録に使った鍵を確認できませんでした。PC 側でこの端末の登録を消してから、もう一度登録してください")
            return
        }
        do {
            try app.addMachine(m)
        } catch {
            step = .failed("PC の登録を保存できませんでした。PC 側でこの端末の登録を消してから、もう一度登録してください")
            return
        }
        step = .done
        app.showToast("\(m.name) を登録しました")
        app.setMachineListShown(false)
    }

    /// 今の登録の持ち物を、全部捨てる（QR の中身・確認に使った鍵・実体）。接続が残っていれば閉じる（終わった実体の cancel は、何もしない）
    private func release() {
        flow?.cancel()
        flow = nil
        operateSPKI = nil
        code = nil
    }

    /// 利用者が「やめる」「いいえ」を押した。途中のどこからでも .idle に戻す（読み取り中なら qr.stop を1回、接続があれば閉じ、QR の中身と6桁を消す）。終わった（.done・.failed）後は、文を残す。画面は、シートの onDismiss から呼ばない
    public func cancel() {
        let waiting = preparing
        readNumber += 1
        preparing = false
        prepareTask?.cancel()
        prepareTask = nil
        if case .scanning = step { app.deps.qr.stop() }
        release()
        switch step {
        case .done, .failed:
            if waiting { step = .idle }   // 準備を待っている間は、終わった文も消す。それ以外は文を残す
        case .idle, .unavailable, .cameraDenied, .scanning, .confirmPC, .connecting, .confirmSAS:
            step = .idle
        }
    }

    /// 設計 7.6 の片付けの表の、このクラスの行。③（.all）では、登録の途中に加えて、始められなかった理由（.unavailable・.cameraDenied）も .idle に戻す（cancel と同じ。.failed・.done は、そのまま）。①②では触らない
    public func sweep(_ scope: SweepScope) {
        guard case .all = scope else { return }
        cancel()
    }
}
