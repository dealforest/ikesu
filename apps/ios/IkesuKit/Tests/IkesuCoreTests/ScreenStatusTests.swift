import XCTest
@testable import IkesuCore

/// 設計 6.7「見せられないときの文言」の表の行ごとの試験（1行につき1つ。行の番号を名前に入れる）と、入力欄の案内の試験。
/// 入力は、見たい条件だけを外した物を使う（ほかの行で断られない形）。
final class ScreenStatusTests: XCTestCase {
    private func input(machine: String? = "PC A", keyError: Bool = false, auth: ScreenStatus.Auth = .operable,
                       lost: ScreenStatus.Lost = .none, opening: Bool = false, canInput: Bool = false,
                       lastScreen: Bool = false, displayable: Bool = true, manual: Bool = false) -> ScreenStatus.Input {
        ScreenStatus.Input(machineName: machine, keyError: keyError, auth: auth, lost: lost, isOpening: opening,
                           canInput: canInput, hasLastScreen: lastScreen, displayable: displayable, manualReopenRequired: manual)
    }

    // MARK: 入力欄の案内（登録を外された・切れている・登録し直した後）

    func testRevokedShowsReRegisterHint() {
        let i = input(auth: .disconnected, lost: .revoked)
        XCTAssertEqual(ScreenStatus.resolve(i)?.inputEnabled, false, "前提: 行 3 は入力欄を無効にする")
        XCTAssertEqual(ScreenStatus.inputPlaceholder(i), "登録し直すと使えます")
    }

    func testDisconnectOnlyKeepsReconnectingHint() {
        let i = input(auth: .disconnected, lastScreen: true)
        XCTAssertEqual(ScreenStatus.resolve(i)?.inputEnabled, true, "切れているだけは入力欄を無効にしない")
        XCTAssertEqual(ScreenStatus.inputPlaceholder(i), "再接続中（送信できません）")
    }

    func testAfterReRegisterGoesBackToTheNormalHint() {
        let i = input(auth: .operable, canInput: true)
        XCTAssertEqual(ScreenStatus.inputPlaceholder(i), "ここに打って Enter で送る（空で Enter は改行を送る）")
    }

    /// 全部の組み合わせで、欄が無効なら案内は「PC を登録すると使えます」か「登録し直すと使えます」のどちらか。
    /// 「登録し直すと使えます」は、無効の時だけ出る（有効の時に出ない）
    func testDisabledFieldOnlyHasARegistrationHint() {
        let auths: [ScreenStatus.Auth] = [.disconnected, .connecting, .headingsOnly, .awaitingOperateOK, .operable]
        let losts: [ScreenStatus.Lost] = [.none, .unauthorized, .revoked, .setupFailed, .other]
        var checked = 0
        for machine in [nil, "PC A"] as [String?] {
            for keyError in [false, true] {
                for auth in auths {
                    for lost in losts {
                        for canInput in [false, true] {
                            for lastScreen in [false, true] {
                                for opening in [false, true] {
                                    let i = ScreenStatus.Input(machineName: machine, keyError: keyError, auth: auth, lost: lost, isOpening: opening,
                                                               canInput: canInput, hasLastScreen: lastScreen, displayable: true, manualReopenRequired: false)
                                    let hint = ScreenStatus.inputPlaceholder(i)
                                    let disabled = ScreenStatus.resolve(i)?.inputEnabled == false
                                    if disabled {
                                        XCTAssertTrue(hint == "PC を登録すると使えます" || hint == "登録し直すと使えます",
                                                      "無効の欄に、つながる前提の案内が出ている: \(hint) / \(i)")
                                    } else {
                                        XCTAssertNotEqual(hint, "登録し直すと使えます", "有効の欄に、登録し直す案内が出ている: \(i)")
                                    }
                                    checked += 1
                                }
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checked, 2 * 2 * 5 * 5 * 2 * 2 * 2, "全部の組み合わせを見た")
    }

    // MARK: 表の行（1行につき1つ）

    func testRow01_noMachineShowsCenterWithSettingsButton() {
        let r = ScreenStatus.resolve(input(machine: nil, auth: .disconnected))
        // 入力欄は無効（手順が隠れないように。行 3 と同じ扱い）
        XCTAssertEqual(r, ScreenStatus.Result(place: .center, text: "PC が登録されていません。設定で、PC を登録してください。", button: .openSettings, inputEnabled: false, extra: .pairingSteps))
    }

    /// U5: 0台の行だけが手順を足す。文とボタンは今のまま
    func testRow01_noMachineAddsPairingStepsOnly() {
        let r = ScreenStatus.resolve(input(machine: nil, auth: .disconnected))
        XCTAssertEqual(r?.extra, .pairingSteps)
        XCTAssertEqual(r?.text, "PC が登録されていません。設定で、PC を登録してください。")
        XCTAssertEqual(r?.button, .openSettings)
    }

    /// U5: 0台でない11の分かれ道の全部で、手順は入らない（鍵の失敗の行も入らない）
    func testExtraIsNilInEveryRowButNoMachine() {
        let cases: [ScreenStatus.Input] = [
            input(keyError: true),                                       // 2
            input(auth: .disconnected, lost: .revoked),                  // 3
            input(lost: .unauthorized),                                  // 4
            input(lost: .setupFailed),                                   // 4a
            input(displayable: false),                                   // 5
            input(auth: .disconnected, lastScreen: true),                // 6
            input(auth: .disconnected),                                  // 7
            input(auth: .headingsOnly, lastScreen: true),                // 8
            input(auth: .headingsOnly),                                  // 9
            input(manual: true),                                         // 10
            input(opening: true),                                        // 11
        ]
        for c in cases {
            let r = ScreenStatus.resolve(c)
            XCTAssertNotNil(r, "（前提）どれかの行に当たる")
            XCTAssertNil(r?.extra, "0台でない行には手順を入れない: \(r?.text ?? "")")
        }
    }

    /// U5: 0台の行でも、鍵の失敗の文は手順を足さない（鍵の行は 0台 の行の後ろ。0台 が先に当たる）
    func testNoMachineWinsOverKeyErrorAndStillAddsSteps() {
        let r = ScreenStatus.resolve(input(machine: nil, keyError: true))
        XCTAssertEqual(r?.extra, .pairingSteps)
        XCTAssertEqual(r?.text, "PC が登録されていません。設定で、PC を登録してください。")
    }

    func testRow02_keyErrorShowsCenterWithSettingsButton() {
        let r = ScreenStatus.resolve(input(keyError: true))
        XCTAssertEqual(r, ScreenStatus.Result(place: .center, text: "鍵を作れませんでした。設定で、もう一度作ってください。", button: .openSettings, inputEnabled: true))
    }

    func testRow03_revokedShowsCenterAndDisablesInput() {
        let r = ScreenStatus.resolve(input(auth: .disconnected, lost: .revoked))
        XCTAssertEqual(r, ScreenStatus.Result(place: .center, text: "この端末は PC の登録から外されています。もう一度登録してください", button: .openSettings, inputEnabled: false))
    }

    func testRow04_unauthorizedShowsCenterWithoutButton() {
        let r = ScreenStatus.resolve(input(auth: .disconnected, lost: .unauthorized))
        XCTAssertEqual(r, ScreenStatus.Result(place: .center, text: "中継に入れませんでした", button: .none, inputEnabled: true))
    }

    func testRow04a_setupFailedShowsCenterNotBanner() {
        let r = ScreenStatus.resolve(input(auth: .disconnected, lost: .setupFailed, lastScreen: true))
        XCTAssertEqual(r, ScreenStatus.Result(place: .center, text: "接続を準備できませんでした。設定で、PC を登録し直してください。", button: .openSettings, inputEnabled: true))
    }

    func testRow05_tooSmallShowsCenterWithoutButton() {
        let r = ScreenStatus.resolve(input(auth: .operable, displayable: false))
        XCTAssertEqual(r, ScreenStatus.Result(place: .center, text: "表示するには画面が小さすぎます", button: .none, inputEnabled: true))
    }

    func testRow06_disconnectedWithLastScreenShowsBanner() {
        let r = ScreenStatus.resolve(input(auth: .disconnected, lastScreen: true))
        XCTAssertEqual(r, ScreenStatus.Result(place: .banner, text: "回線が切れました · 再接続中（閲覧のみ）", button: .none, inputEnabled: true))
    }

    func testRow07_disconnectedWithoutScreenShowsCenterWithMachineName() {
        let r = ScreenStatus.resolve(input(auth: .disconnected))
        XCTAssertEqual(r, ScreenStatus.Result(place: .center, text: "PC A に接続しています…", button: .none, inputEnabled: true))
    }

    func testRow08_lockedWithLastScreenShowsBannerWithUnlock() {
        let r = ScreenStatus.resolve(input(auth: .headingsOnly, lastScreen: true))
        XCTAssertEqual(r, ScreenStatus.Result(place: .banner, text: "再接続しました（閲覧のみ）", button: .resume, inputEnabled: true))
    }

    func testRow09_lockedWithoutScreenShowsCenterWithUnlock() {
        let r = ScreenStatus.resolve(input(auth: .awaitingOperateOK))
        XCTAssertEqual(r, ScreenStatus.Result(place: .center, text: "PC A の画面は、顔・指紋で開くと出ます。", button: .unlock, inputEnabled: true))
    }

    func testRow10_operableManualReopenShowsBannerWithReopen() {
        let r = ScreenStatus.resolve(input(manual: true))
        XCTAssertEqual(r, ScreenStatus.Result(place: .banner, text: "PC の画面が開いていません", button: .reopen, inputEnabled: true))
    }

    func testRow11_operableOpeningShowsPlaceholder() {
        let r = ScreenStatus.resolve(input(opening: true))
        XCTAssertEqual(r, ScreenStatus.Result(place: .placeholder, text: "画面を開いています…", button: .none, inputEnabled: true))
    }

    // MARK: 表の当てはめ（上から順・最後の画面と今の画面の区別）

    /// (1) 最後の画面が残り、開く応答待ち（つなぎ直して認証が通った後）: 11 の行
    func testOpeningWithLastScreenStillUsesRow11() {
        let r = ScreenStatus.resolve(input(opening: true, lastScreen: true))
        XCTAssertEqual(r?.text, "画面を開いています…")
        XCTAssertEqual(r?.place, .placeholder)
    }

    /// (2) 最後の画面があり、今の画面に入力できる: 何も出さない（nil）
    func testInputableWithLastScreenShowsNothing() {
        XCTAssertNil(ScreenStatus.resolve(input(canInput: true, lastScreen: true)))
    }

    /// (3) 最後の画面があり、切れている: 帯（6 の行）
    func testDisconnectedWithLastScreenIsBannerRow06() {
        XCTAssertEqual(ScreenStatus.resolve(input(auth: .connecting, lastScreen: true))?.place, .banner)
    }

    /// (4) 最後の画面が無く、切れている: 中央（7 の行）
    func testDisconnectedWithoutLastScreenIsCenterRow07() {
        XCTAssertEqual(ScreenStatus.resolve(input(auth: .connecting))?.place, .center)
    }

    /// (5) 設定の鍵の失敗（2）が、切れているより先: 2 の行
    func testKeyErrorBeatsDisconnected() {
        XCTAssertEqual(ScreenStatus.resolve(input(keyError: true, auth: .disconnected))?.button, .openSettings)
    }

    /// (5a) 取り消しの印が先: 切れた理由（中継・準備・どれでも）が違っても 3 の行、入力欄は無効
    func testRevokedWinsOverEveryCloseReason() {
        for lost in [ScreenStatus.Lost.revoked] {
            for auth in [ScreenStatus.Auth.disconnected, .connecting, .headingsOnly, .awaitingOperateOK, .operable] {
                let r = ScreenStatus.resolve(input(auth: auth, lost: lost, displayable: false))
                XCTAssertEqual(r?.inputEnabled, false, "auth=\(auth)")
                XCTAssertEqual(r?.button, .openSettings)
                XCTAssertEqual(r?.place, .center)
            }
        }
    }

    /// (6) 手動で開く印が立ち、操作でき、画面が無い: 10 の行。ボタンは開き直す
    func testManualReopenDoesNotDependOnBanner() {
        let r = ScreenStatus.resolve(input(manual: true))
        XCTAssertEqual(r?.button, .reopen)
    }

    /// (7) 印と、表示できない大きさ: 5 の行（ボタン無し）。大きさが戻ると 10 の行に戻る（印は残っている）
    func testManualReopenHiddenWhileTooSmallThenBackAgain() {
        XCTAssertEqual(ScreenStatus.resolve(input(displayable: false, manual: true))?.button, ScreenStatus.Button.none)
        XCTAssertEqual(ScreenStatus.resolve(input(displayable: true, manual: true))?.button, .reopen)
    }

    /// 手動で開く印と、開く応答待ちが重なった: 10 の行（開き直す）
    func testManualReopenWinsOverOpeningWait() {
        let r = ScreenStatus.resolve(input(opening: true, manual: true))
        XCTAssertEqual(r?.button, .reopen)
        XCTAssertEqual(r?.text, "PC の画面が開いていません")
    }

    /// 入力欄の無効は、3 の行だけ（ほかの全部の行と、何も出していない時は true）
    func testInputEnabledIsFalseOnlyForRow03() {
        let cases: [ScreenStatus.Input] = [
            input(keyError: true), input(lost: .unauthorized), input(lost: .setupFailed),
            input(displayable: false), input(auth: .disconnected, lastScreen: true), input(auth: .disconnected),
            input(auth: .headingsOnly, lastScreen: true), input(auth: .headingsOnly), input(manual: true), input(opening: true),
        ]
        for c in cases {
            XCTAssertEqual(ScreenStatus.resolve(c)?.inputEnabled, true, "\(c)")
        }
        // 1 の行（PC が1台も無い）は、入力欄を無効にする（手順が隠れないように）
        XCTAssertEqual(ScreenStatus.resolve(input(machine: nil, auth: .disconnected))?.inputEnabled, false)
        XCTAssertNil(ScreenStatus.resolve(input(canInput: true)))
    }

    /// 上の行の文は、PC の名前を入れない（6・8 は名前を使わない）。7・9 は名前を入れる
    func testBannerRowsDoNotNamePC() {
        XCTAssertEqual(ScreenStatus.resolve(input(auth: .disconnected, lastScreen: true))?.text, "回線が切れました · 再接続中（閲覧のみ）")
        XCTAssertEqual(ScreenStatus.resolve(input(auth: .headingsOnly, lastScreen: true))?.text, "再接続しました（閲覧のみ）")
    }

    // MARK: 入力欄の案内

    func testPlaceholderWhenInputableIsTheSendHint() {
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(canInput: true)), "ここに打って Enter で送る（空で Enter は改行を送る）")
    }

    func testPlaceholderWhenDisconnected() {
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(auth: .disconnected)), "再接続中（送信できません）")
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(auth: .connecting, lastScreen: true)), "再接続中（送信できません）")
    }

    func testPlaceholderWithNoPCSaysToRegisterNotReconnecting() {
        // 0台は、つなぐ相手が無い。切れた・つなぎ中の印が立っていても「再接続中」と言わない
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(machine: nil, auth: .disconnected)), "PC を登録すると使えます")
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(machine: nil, auth: .connecting, lastScreen: true)), "PC を登録すると使えます")
        // PC が1台でもあれば、同じ切れた状態は「再接続中」のまま（0台の行だけが変わる）
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(machine: "PC A", auth: .disconnected)), "再接続中（送信できません）")
    }

    func testPlaceholderWhenLockedIsReadOnlyHint() {
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(auth: .headingsOnly)), "閲覧のみ（顔・指紋で操作再開すると送れます）")
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(auth: .awaitingOperateOK, lastScreen: true)), "閲覧のみ（顔・指紋で操作再開すると送れます）")
    }

    /// 操作できて画面が無く、10 の行が選ばれている: 「開き直す」の案内
    func testPlaceholderWhenManualReopenIsShown() {
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(manual: true)), "「開き直す」を押すと、画面を開きます")
    }

    /// 印が立っていても、5 の行（小さすぎる）が先なら、「画面を開いています…」
    func testPlaceholderWhenManualButTooSmallIsOpeningText() {
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(displayable: false, manual: true)), "画面を開いています…")
    }

    /// 開く応答待ち・大きさを待っている・ほか: いつも「画面を開いています…」
    func testPlaceholderOtherwiseIsOpeningText() {
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(opening: true)), "画面を開いています…")
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input()), "画面を開いています…")
    }

    /// 印が立っていても、開く応答待ちと重なっていれば 10 の行（「開き直す」の案内）
    func testPlaceholderWhenManualOverlapsOpening() {
        XCTAssertEqual(ScreenStatus.inputPlaceholder(input(opening: true, manual: true)), "「開き直す」を押すと、画面を開きます")
    }

    /// 送れる状態で、手動で開く印や開く応答待ちが残っていても、表は出さない（送る状態の決まりが先）
    func testInputableOverridesManualAndOpening() {
        XCTAssertNil(ScreenStatus.resolve(input(canInput: true, manual: true)))
        XCTAssertNil(ScreenStatus.resolve(input(opening: true, canInput: true)))
    }
}
