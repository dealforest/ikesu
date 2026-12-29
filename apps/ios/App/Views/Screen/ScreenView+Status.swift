import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures

extension ScreenView {
    /// 端末。帯（エラーの帯・帯の状態の文）は端末の上に重ね、端末の広さを変えない。中央の状態の文も重ねる
    var terminalArea: some View {
        TerminalContainer(app: app) { host in
            host.touch.model = touch
            host.touch.host = host
            host.touch.installRecognizers()
            touch.terminalAttached()
        }
        .accessibilityIdentifier("screen.terminal")
        .background(TestMark(id: "mark.screen.terminal"))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { terminalHeight = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { terminalWidth = $0 }
        // 中央の状態のとき、端末の上に不透明な地と案内を1つの重ねで出す（端末への当たりを取る）
        .overlay {
            centerLayer
        }
        .overlay(alignment: .top) {
            topBanners
        }
        .overlay(alignment: .bottom) {
            // 下の端の重ね（端末の枠の中。上の帯・下の段へは出ない）。上から: 途中の文字 → 送っている間の文 → 取得中・知らせ
            // 知らせと取得中は、候補を選ぶ ViewThatFits の外に置く（候補が替わって「キャンセル」を作り直さない）。途中の文字と進みは、残りの高さで候補を選ぶ
            NoticeStackLayout {
                lowerLines
                    .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .bottom)   // 残りが 0 でも、子の最小高さを残さない
                    .clipped()   // 残りの高さが 0 の時は、途中の文字と進みを描かない（端末の上へはみ出さない）
                    .background(TestMark(id: "mark.screen.lower"))
                    .dynamicTypeSize(lowArea ? ...DynamicTypeSize.accessibility1 : ...DynamicTypeSize.accessibility5)
                NoticeLayer(app: app, host: .root, lowArea: lowArea, wide: terminalWidth >= 600,
                            height: max(0, terminalHeight - bannersHeight))   // 上の帯の分を引いた高さで、形を決める
            }
        }
    }

    /// 途中の文字と送っている間の文（候補は残りの高さで選ぶ。入らない候補は下へ行くほど先に落とす。最後は何も出さない候補）
    @ViewBuilder private var lowerLines: some View {
        if files.progress == nil {
            // 送っている間の文が無い時: 低い場所は2行まで、ほかは3行まで。残りの高さが足りなければ1行へ下がる（途中の文字は、1行の候補で落とさない）
            ViewThatFits(in: .vertical) {
                VStack(spacing: 0) { upperLine(lines: lowArea ? 2 : 3) }
                VStack(spacing: 0) { upperLine(lines: 1) }
            }
        } else {
            ViewThatFits(in: .vertical) {
                VStack(spacing: 0) { upperLine(lines: 1); progressLine(lines: 2) }
                VStack(spacing: 0) { upperLine(lines: 1); progressLine(lines: 1) }   // ファイル名を短くする方が、話している途中の文字を消すより害が小さい
                VStack(spacing: 0) { progressLine(lines: 1) }                // 途中の文字は、録音を止めれば入力欄に入る
                Color.clear.frame(height: 0)                                 // 進みの1行も入らなければ、何も出さない（知らせが消えるまで）
            }
        }
    }

    /// 上の段: 途中の文字（録音中の文）。無ければ、声で足した全文が欄に入り切らない時だけ、その全文（3行まで・末尾が見える）
    @ViewBuilder private func upperLine(lines: Int) -> some View {
        if VoiceButton.shownPartial(voice, owner: voiceOwner) != nil {
            partialLine
        } else if voice.owner != voiceOwner || voice.state == .idle {   // 録音中（この PC の持ち主）は、前に足した文を出さない（途中の文字が来るまで・空に戻った時も）
            spokenLine(lines: lines)
        }
    }

    /// 声で足した全文。欄に全部見えている時は出さない（欄の幅が、まだ分からない時も出さない）
    @ViewBuilder private func spokenLine(lines: Int) -> some View {
        if let spoken = input.lastSpoken, inputWidth > 0, !spokenFits() {
            Text(verbatim: spoken)
                .font(.footnote)
                .lineLimit(lines)
                .truncationMode(.head)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .noteSurface()
                .allowsHitTesting(false)   // 触れは端末へ通す
                .accessibilityHidden(true)   // 欄が同じ文を読む（足した時の知らせもある）。ここでは、もう一度読まない
                .accessibilityIdentifier("screen.voice.spoken")
                .background(TestMark(id: "mark.screen.voice.spoken", text: spoken))
        }
    }

    /// 欄と同じ大きさの段階で、欄の文字全部（書きかけ＋声の文）が1行で入るか（欄の clamp は bottomArea と同じ）。足した文だけでは測らない（書きかけが長いと、足した文が欄の外に隠れるため）
    private func spokenFits() -> Bool {
        let limit = lowArea ? DynamicTypeSize.accessibility1 : .accessibility5
        return SpokenLineFit.fits(input.text, fieldWidth: inputWidth, category: SpokenLineFit.category(min(fieldTypeSize, limit)))
    }

    /// 途中の文字（録音中の文）。下の端の重ねの一番上
    @ViewBuilder private var partialLine: some View {
        if let partial = VoiceButton.shownPartial(voice, owner: voiceOwner) {
            Text(verbatim: partial)
                .font(.footnote)
                .lineLimit(1)
                .truncationMode(.head)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .noteSurface()
                .allowsHitTesting(false)
                .accessibilityIdentifier("screen.voice.partial")
                .background(TestMark(id: "mark.screen.voice.partial", text: partial))
        }
    }

    /// 送っている間・読み込んでいる間の文（下の端の重ねの一番下）。行数は、入る候補ごとに決める
    @ViewBuilder private func progressLine(lines: Int) -> some View {
        if let progress = files.progress {
            FileProgressLine(progress: progress, lines: lines)
        }
    }

    /// 上の帯に出す物が1つでもあるか（bannerStack と同じ3条件。帯の枠を、出す物が無い時は置かない）
    var hasBanners: Bool {
        if app.ui.banner != nil && !app.ui.showSettings { return true }
        if files.savedBanner != nil { return true }
        if let result = screen.status, !statusInBar, result.place == .banner { return true }
        return false
    }

    /// 上の帯の中の物（エラー・保存先・状態）。状態を帯に出している時は、状態は帯の中（ScreenToolbar）に出す
    @ViewBuilder private var topBanners: some View {
        // 中身が端末の半分に入る時は、動かせない普通の積み重ね（ScrollView は中が空でも端末の上端の当たりを取るので、入る時は使わない）。
        // 入らない時だけ、端末の半分の高さの ScrollView に入れる（中身の高さは、直前に測った値で決める）
        if !hasBanners {
            EmptyView()
        } else if terminalHeight > 0 && bannersHeight > terminalHeight / 2 {
            ScrollView {
                bannerBox
            }
            .scrollIndicatorsFlash(onAppear: true)   // 動かせる事が分かるように、出た時に印を一度見せる
            .frame(maxWidth: 436, maxHeight: terminalHeight / 2)   // 中身の幅まで。端末の半分まで
            .background(TestMark(id: "mark.screen.banners"))
        } else {
            bannerBox
                .background(TestMark(id: "mark.screen.banners"))
        }
    }

    /// 上の帯の中身の箱（幅は 420 まで。高さを測って、中身の高さを知る）
    private var bannerBox: some View {
        bannerStack
            .frame(maxWidth: 420)   // 広い幅で、帯が横いっぱいに伸びないように（狭い幅では、端末の幅のまま）
            .padding(8)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bannersHeight = $0 }
    }

    private var bannerStack: some View {
        VStack(spacing: 6) {
            // 設定を開いている間は、帯を設定の中（settings.banner）だけに出す
            if let banner = app.ui.banner, !app.ui.showSettings {
                ErrorBanner(text: banner.text, identifier: "screen.banner") { app.dismissBanner() }
            }
            if let saved = files.savedBanner {
                SavedBannerLine(text: saved)
            }
            if let result = screen.status, !statusInBar, result.place == .banner {
                ScreenStatusView(result: result, onAction: screen.statusTapped)
                    .noteSurface()
                    .background(TestMark(id: "mark.screen.bannerStatus", text: result.text))
            }
        }
    }

    /// 中央の状態の地と案内を、1つの重ねにする。小さすぎて表示できない時は、つまんで文字を縮められる（戻せないと、開き直しても直らないため）。
    /// タップ・長押し・なぞりは、ここでは届けない（地が取る）
    @ViewBuilder private var centerLayer: some View {
        if let result = screen.status, result.place == .center {
            ZStack {
                Color(uiColor: .systemBackground)
                    .background(TestMark(id: "mark.screen.centerBackdrop"))
                // 案内は上の帯の下に置き、低い窓では上下に動かせる。中身が短い時は真ん中
                ScrollView { centerBody(result).frame(maxWidth: .infinity) }
                    .scrollBounceBehavior(.basedOnSize)
                    .defaultScrollAnchor(.center, for: .alignment)
                    .scrollIndicatorsFlash(onAppear: true)   // 動かせる事が分かるように、出た時に印を一度見せる
                    .padding(.top, hasBanners ? min(bannersHeight, terminalHeight / 2) : 0)
            }
            .simultaneousGesture(
                MagnifyGesture()
                    .onEnded { value in
                        // 途中（onChanged）は送らない。回転などで面が途中で消えても、倍率が残らないように、終わりだけ渡す
                        touch.pinchChanged(scale: Double(value.magnification))
                        touch.pinchEnded()
                    },
                isEnabled: !app.screen.displayable
            )
        }
    }

    private func centerBody(_ result: ScreenStatus.Result) -> some View {
        VStack(spacing: 12) {
            Text(result.text)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("screen.status")
                .background(TestMark(id: "mark.screen.centerText"))
            if let title = ScreenStatusView.title(for: result.button) {
                Button(title) {
                    screen.statusTapped(result.button)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(Color.onAccent)
                .accessibilityIdentifier("screen.statusAction")
                .background(TestMark(id: "mark.screen.centerButton"))
            }
        }
        .frame(maxWidth: 420)   // 広い幅で、案内が横いっぱいに伸びないように
        .padding(16)
    }
}
