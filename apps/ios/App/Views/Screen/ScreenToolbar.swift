import SwiftUI
import IkesuCore
import IkesuFeatures

/// PC の画面の上の帯。スペースの一覧が開いている間は、≡ が × に替わり、PC 名とスペース名の代わりに「<PC の名前> のスペース」を出す（PC は下の段の「PC」から）。
/// ふだんは次の形（1行。高さは 48。特に大きい文字では、中身に合わせて伸びる）: ≡（F12）・PC 名（押すと PC 名の一覧）・スペース名（または、帯に出す状態）・ベル（判断待ちのパネル）。
/// 3つのボタンは、ガラスの丸の上に文字を置く。当たりは 44 の枠まで広げる（目印 mark.screen.hit.* で見る）。
/// 識別子が先、目印が後（TestMark の決まり）。
struct ScreenToolbar: View {
    let app: AppModel
    let screen: ScreenModel
    /// 状態を帯に出すか（ScreenView が、帯の幅と文字の大きさで決める）
    let statusInBar: Bool
    /// 帯の幅が 375 より狭いか（iPad の細い窓など）
    let narrow: Bool
    /// PC のスペースの一覧が開いているか
    let spacesShown: Bool
    /// ベルを押した時（判断待ちのパネルの入口は DecisionsPanelModel.bellTapped() の1つ）
    let onBell: () -> Void
    /// PC 名のボタンの枠（PC の画面の列の座標）。小さな一覧は、この下に出す
    let onMachineFrame: (CGRect) -> Void
    /// 読み上げの焦点（小さな一覧を閉じた後に、PC 名へ戻す）
    var barFocus: AccessibilityFocusState<Bool>.Binding
    @Environment(\.dynamicTypeSize) private var typeSize

    /// 特に大きい文字の時だけ足す、絵だけのボタンの左右の余白（絵が、丸い地の縁に触れないように）
    private var iconMargin: CGFloat { typeSize.isAccessibilitySize ? 8 : 0 }

    /// 絵だけのボタン（≡・ベル）の大きさの上限。最大まで大きくすると、狭い幅で PC 名の幅が無くなる
    static let iconLimit = DynamicTypeSize.accessibility2
    /// 特に大きい文字の PC 名は、「…」で切る前に、ここまで縮める（最大の文字でも accessibility3 ほどの大きさが残る）
    static let nameScale: CGFloat = 0.7

    var body: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 8) {
                menuButton
                if spacesShown {
                    spacesTitle
                } else {
                    machineButton
                        .layoutPriority(typeSize.isAccessibilitySize ? 1 : 0)   // 特に大きい文字では、PC 名を先に広げる（スペース名と半分ずつだと「…」だけになる）
                    middle
                }
                bellButton
            }
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .frame(minHeight: 48)   // 特に大きい文字では、中身に合わせて伸びる（固定すると、丸い地の上下が切れる）
    }

    /// 帯に状態を出している時だけ true（文は banner の時。placeholder は入力欄の案内なので、ここには出さない）
    private var statusShown: Bool {
        guard statusInBar, let result = screen.status else { return false }
        return result.place == .banner   // 入力欄の案内（placeholder）は、ここには出さない
    }

    private var menuButton: some View {
        Button {
            screen.menuTapped()
        } label: {
            Image(systemName: spacesShown ? "xmark" : "line.3.horizontal")
                .font(.title3)
                .padding(.horizontal, iconMargin)
                .frame(minWidth: 36, minHeight: 36)
                .glassEffect(.regular.interactive(), in: .capsule)
                .background(TestMark(id: "mark.screen.menu"))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .fixedSize()   // PC 名が広がっても縮まない（縮むと、絵が丸い地からはみ出す）
        .dynamicTypeSize(...Self.iconLimit)
        .accessibilityLabel(spacesShown ? "スペース一覧を閉じる" : "スペース一覧")
        // 幅の狭い画面では帯にスペース名を出さず、特に大きい文字では見えなくなる事がある。読み上げでは、ここで言う
        .accessibilityValue((typeSize.isAccessibilitySize || screen.barSpaceName.isEmpty) && !screen.spaceName.isEmpty ? "スペース \(screen.spaceName)" : "")
        .accessibilityIdentifier("screen.menu")
        .background(TestMark(id: "mark.screen.hit.menu"))
    }

    /// 一覧の間の題。帯の高さが変わらないように、PC 名のボタンと同じ文字の大きさ・同じ高さにする
    private var spacesTitle: some View {
        Text("\(screen.plainMachineName) のスペース")
            .fontWeight(.semibold)
            .lineLimit(1)
            .minimumScaleFactor(typeSize.isAccessibilitySize ? Self.nameScale : 1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("screen.spaces.title")
            .background(TestMark(id: "mark.screen.spaces.title", text: screen.plainMachineName))
    }

    /// PC 名は、ふつうのボタン。文字は headerLabel の1つの文（▾ は2台以上の時だけ）。
    /// 状態を帯に出している間は、見える文字は名前だけにする（読み上げは今のまま、PC 名）
    @ViewBuilder private var machineButton: some View {
        let label = ScreenRouting.headerLabel(base: screen.machineName, sourceCount: app.machines.count)
        // PC が無い間は出さない（中央の案内のボタンだけにする）
        if !label.isEmpty {
            let shown = statusShown ? (screen.machineChoices.first(where: \.isCurrent)?.name ?? screen.machineName) : label
            let face = ZStack {
                // 高さは、縮める前の1行で決める（名前の長さや件数の有無で帯の高さが変わると、端末の行の数まで変わるため）
                Text(verbatim: " ").accessibilityHidden(true)
                Text(shown)
                    .lineLimit(1)
                    .minimumScaleFactor(typeSize.isAccessibilitySize ? Self.nameScale : 1)
                    // 特に大きい文字で狭い時に真ん中を省くと、始めも終わりも入らず「…」だけになる。ほかの時は、末尾の「▾」を残すために真ん中を省く
                    .truncationMode(typeSize.isAccessibilitySize && narrow ? .tail : .middle)
            }
            .padding(.horizontal, 10)
            .frame(minWidth: 36, minHeight: 36)   // 名前が1文字でも、指で押せる広さにする
            // 帯に状態を出す間は、余白込みで 72pt まで（文とボタンの題の幅を残す）。ふだんは上限なし。
            // 出入りで丸ごと作り直されないように、いつも同じ Layout を通す
            CappedWidthLayout(cap: statusShown ? 72 : .infinity) { face }
                .glassEffect(.regular.interactive(), in: .capsule)
                .background(TestMark(id: "mark.screen.machine"))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
                // 押す: 短く押せば、下から出る一覧（今まで通り）。長押しすれば、その場に小さな一覧（PC の画面の上に重ねる）。
                // 1つの gesture の中で、長押しが先（成れば、離しても短押しは起きない）
                .gesture(machineGesture)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("screenColumn")) } action: { onMachineFrame($0) }
                .sensoryFeedback(trigger: app.ui.machinePopupShown) { _, now in now ? .impact(weight: .medium) : nil }   // 小さな一覧が実際に開いた時だけ鳴る
                // 状態を帯に出す間は、読み上げを「PC 名（閲覧のみ）」にする。ふだんは見える文字（▾ を含む）のまま
                .accessibilityElement()
                .accessibilityLabel(label)   // 状態が帯に出ていても、読み上げは PC 名のまま（状態が変わった知らせは、ここでは足さない）
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default) { app.setMachineListShown(true) }
                .accessibilityAction(named: "PC を切り替える") { app.openMachinePopup() }
                .accessibilityIdentifier("screen.machine")
                .accessibilityFocused(barFocus)
                .background(TestMark(id: "mark.screen.hit.machine"))
        }
    }

    /// 長押し（既定の長さ）は、小さな一覧。指を離すまでに長押しが成らなかったら、短押しの一覧（下から出る）
    private var machineGesture: some Gesture {
        let press = LongPressGesture().onEnded { _ in app.openMachinePopup() }
        let tap = TapGesture().onEnded { app.setMachineListShown(true) }
        return press.exclusively(before: tap)
    }

    /// 真ん中の区画。状態を帯に出す時は状態の文（とボタン）、ふつうはスペース名
    @ViewBuilder private var middle: some View {
        if statusShown, let result = screen.status {
            statusArea(result)
        } else {
            spaceLabel
        }
    }

    /// 帯の中の状態。文は2行まで（ボタンが無い時）、ボタンがある時は1行 + ボタン（高さ 48 に収まる大きさ）
    private func statusArea(_ result: ScreenStatus.Result) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(result.text)
                .font(.caption)
                .lineLimit(result.button == .none ? 2 : 1)
                .minimumScaleFactor(0.8)
                .accessibilityIdentifier("screen.status")
                .background(TestMark(id: "mark.screen.statusText"))
            if let title = ScreenStatusView.title(for: result.button) {
                Button(title) {
                    screen.statusTapped(result.button)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("screen.statusAction")
                .background(TestMark(id: "mark.screen.statusAction"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TestMark(id: "mark.screen.space"))
    }

    private var spaceLabel: some View {
        Text(screen.barSpaceName)
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(screen.barSpaceName.isEmpty ? "" : "スペース \(screen.barSpaceName)")
            .accessibilityIdentifier("screen.space")
            .background(TestMark(id: "mark.screen.space", text: screen.barSpaceName))
    }

    /// ベル。件数は全部の PC の判断待ちの合計（0 のときは数字を出さない）
    private var bellButton: some View {
        Button {
            onBell()
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "bell")
                    .imageScale(typeSize.isAccessibilitySize ? .medium : .large)   // 特に大きい文字では、文字の高さにそろえる
                let count = screen.decisionCount
                if count > 0 {
                    Text("\(count)")
                        .font(.caption.bold())
                        .accessibilityIdentifier("screen.bell.count")
                        .background(TestMark(id: "mark.screen.bell.count", text: "\(count)"))
                }
            }
            .frame(minWidth: 36, minHeight: 36)
            .padding(.horizontal, screen.decisionCount > 0 ? 10 : iconMargin)   // 件数が無い時は、≡ と同じ丸
            .glassEffect(.regular.interactive(), in: .capsule)
            .background(TestMark(id: "mark.screen.bell"))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .dynamicTypeSize(...Self.iconLimit)
        .accessibilityLabel("判断待ち")
        .accessibilityValue(screen.decisionCount > 0 ? "\(screen.decisionCount)件" : "")   // 件数を読み上げる（数字の文字は、ラベルの中では読まれない）
        .accessibilityIdentifier("screen.bell")
        .background(TestMark(id: "mark.screen.hit.bell"))
    }
}

/// PC 名のボタンの幅: 中身の自然な幅と上限（余白込み）のうち小さい方。短い名前は縮み、長い名前は上限で止まる
private struct CappedWidthLayout: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let face = subviews.first else { return .zero }
        // 文字の幅は切り上げて、整数の点にする（小数のままだと、カプセルの右の縁に細い線が出るため）。切り捨てると、名前の最後が「…」になる
        let natural = face.sizeThatFits(.unspecified).width.rounded(.up)
        // 親が決めた幅は、切り捨てて整数の点にする（切り上げると、親の幅を越えるため）
        let width = min(natural, cap, proposal.width.map { $0.rounded(.down) } ?? .infinity)
        let height = face.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
