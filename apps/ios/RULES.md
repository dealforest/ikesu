# ソースの宣言ごとの細かい決まり

`DESIGN.md` から名指しされる決まりのうち、長くてソースのコメントに全文を置いていないもの。ソースには要点だけを書いてある。短いものは、ソースのその宣言のコメントが正。

## App/ の決まり（試験が見る）

`IkesuKit/Tests/IkesuFeaturesTests/AppSourceRulesTests.swift` が、`App/` の全ファイルを行ごとに見る。違反すると、試験が落ちる。

- `.toolbar { }`・`.toolbar(content:)` は、`Views/Settings/`・`Views/Viewers/ViewerHost.swift` と、短いシートの題の帯（PC の一覧・ikesu のメニュー・長押しのメニュー・ペインの文字・添付の選択・狭い幅の判断待ち）だけ。端末と並ぶ所には置かない。隠す指定（`.toolbar(.hidden, …)`）は項目ではないので対象外。
- `isPresented:` に渡す値は `.presented(` で始める。閉じたことを、モデルが必ず知るため（`App/Adapters/Presented.swift`。設計 6.1）。
- 開いているかを読めない部品は使わない: `Menu`・`.contextMenu`・`Picker`・`.pickerStyle(.menu)`（設計 6.1）。PC 名の長押しの一覧（小さな一覧）も、`.popover`・新しいシートを使わず、ScreenView の中に重ねる（設計 6.1）。`UIAlertController` も使わない（設計 6.1。試験の対象ではない）。
- `safeAreaBar`・`scrollEdgeEffect*` は使わない（`DecisionDetailView` の注釈。キーボードの動きと重なると、終わりの合図を1つ落とす）。
- スクロールでキーボードを閉じる決まりは、`dismissesKeyboardOnScroll()`（`App/Adapters/KeyboardWatch.swift`）の1か所で決める。直書きの `.scrollDismissesKeyboard(` は、その修飾と、コメントの欄（`DecisionDetailView` の `TextEditor`。送っても閉じない）の2か所だけ（ファイルごとの数で見る）。
- 知らせの地に材質（`.regularMaterial`・`.thinMaterial` など）を使わない。
- 登録の案内は、どの Mac でも動くコマンド（`ikesu bridge android pair --name …`）で書く。`Android pairing QR` のメニューは、Mac の標準メニュー（`NativeMenus`）を使う設定では出ないので、メニュー名を案内に書かない。
- （試験の対象ではない。README の「構成」の決まり）`App/` は画面と、OS の機能を包んだ部品だけ。判断は `IkesuKit/` に置く。

`ScreenActivity.kt` などの Kotlin のファイルは `apps/android/app/src/main/java/kazuph/ikesu/decisions/` にある。①②③ は、`DESIGN.md` 7.6節の片付け（① 通信断、② 1台の鍵、③ 全体の鍵）、`E` で始まる番号は、同じ節の出来事の番号。

## ScreenSession.progressing — PC のメニュー・ダイアログを進めている間の印

`IkesuKit/Sources/IkesuLink/ScreenSession.swift`

**「進めている最中」（ここに1つだけ持つ）=「PC のメニュー・ダイアログへ、こちらからキーを送り、PC の合図を待っている」**。その間に届いた途中の合図は、画面に出さない（ScreenActivity.kt:881-884, 910）。

**決まりは1つ:「PC がメニュー・ダイアログを開いている」という手元の覚え（menu・dialog・progressing）が消えるのは、(ア) PC の合図、(イ) その画面を閉じた時、の2つだけ。キーを送っただけでは消さない**

（Enter・Esc・答えが届かない・PC が古い入力として断る、がある。送った時に消すと、PC だけにメニュー・ダイアログが残り、次の入力がそこへ入る）。

**立てるのは4つ: chooseMenu・confirmDialog（入力欄の有る無しによらない）・cancelDialog・dismissMenu**。どれも、最後のキーを送った後も立てたまま、合図を待つ。画面に出さない（menu・dialog が nil を返し、シートが閉じる）のは、送った時。

**「閉じる操作」= dismissMenu と、NativeDialog.closes(_:) が true の confirmDialog・cancelDialog**（取り消し（cancel の文字が back でない物）・決定の文字が close か cancel の物）。**送るのは Esc を1回だけ**（決定でも、Enter・Ctrl+U・文字を送らない。continue_only で決定の文字が close の物も、Esc を送る）。**終わりは none か3秒の時計だけ**: 途中に届いたほかの合図（調査の結果・一覧・違うダイアログ）では下りず、画面にも出さない

（PC が自分で次の問いへ進むダイアログ = 調査中 → 結果、で、close の Enter が次の問いに当たり、遅れた合図で出直した問いをもう一度押すと、確認を見ないまま削除が始まる。Esc は、どの問いでも閉じるだけ。親が Go のダイアログを全部見た: Esc の後に別のダイアログが出るのは、cancel の文字が back の2つだけ（**遅れて届いた失敗の知らせが、開いているメニュー・ダイアログに重なった時を除く**: その時は、Esc の後に、下にあった一覧・ダイアログの合図が来て、none が来ない → 3秒で開き直す。設計 11.1 の制約）。Android は Enter を送る）。

**(ア) 下ろす合図**: none（空）。**下は、閉じる操作でない物の後だけ**。ダイアログ: chooseMenu の後は、どのダイアログでも下ろして出す（下の表の1行目）。**confirmDialog・cancelDialog の後は、送った時のダイアログと「同じ問い」（NativeDialog.sameQuestion = 題・ボタンの文字と印が全部同じ。入力欄のあるダイアログだけ、detail も比べる）の合図は、下ろさず、待ち続ける**（打ち込みの途中・全文が入った後の合図。PC は、文字を受けるたびに input を替えた合図を出し、最後は答えた全文と同じになる。本物の ikesu で測った）。**どれか1つでも違えば、新しい物として、下ろして出す**（空の名前を断った時は detail が変わる）。**「答えた文字」は覚えない・input の文字で見分けない**。

**一覧（chooseMenu の途中に届いた合図）は、下の表の1つ**（見るのは、届いた合図と、「まだ送れるか」の2つ。「行が無い」「積めなかった」「送り先が古い」を、別々の決まりにしない）:

| 届いた合図 | 送れる（送り先が同じで、続きを断られていない） | **もう送れない** = 送り先が古い（始めた後に E24 などで番号が進んだ）、または、続きを列に積めなかった（**断られたその合図は、左の列** = 時計を始め直してから送って、断られた。**右の列は、断られたと分かった後に届く合図から**） |
|---|---|---|
| **PC が別の物に替わった** = none・ダイアログ・行が1つも無い一覧 | 下ろす（ダイアログ・一覧は出す） | **同じ**（Enter の前でも後でも、いつでも下ろす） |
| 行がある一覧で、**対応する行が無い**（NativeMenu.row(for:from:) が nil = 無い・無効・同じ中身が2つ以上。見るのは、押した行と、Enter の前なら、送った時に選んでいた行） | 何も送らず、下ろして、その一覧を出す | **同じ** |
| 行がある一覧で、対応する行がある | **続ける**。Enter の前: 選んでいる行が、送った時と違う行になっていれば、次（矢印か Enter）を送り、時計を始め直す。同じ行のままなら、何もしない。Enter の後: 待つ（「まだ同じメニュー」。非同期の作り直しが間に入る） | 何も送らず、時計も始め直さない → 3秒で、下の「諦めた時」 |

**selected が -1 は、「行はあるが、何も選ばれていない」だけで、「対応する行が無い」ではない**: 送った時に -1 だった・届いた一覧で -1 になった、のどちらも、selected が変わったかで「違う行になった」を見る。

（閉じる操作でない）confirmDialog・cancelDialog の後の一覧 → 下ろして出す。**panes では下ろさない**（none の前に必ず来る。本物の ikesu で測った）。

**自分で送るキーを、列に積めなかった時（4つとも同じ。見るのは、その操作で積めた数だけ）: 1通も積めていない → progressing を立てず、menu・dialog を出したままにする（何も変えない）。1通以上積めた後（途中の矢印・最後の Enter・答えの文字の途中）→ 上の表の「もう送れない」の列**（その後に、どの合図が来ても、続きを送らず、時計も始め直さない。none・別の問い・行の消失では、表のとおり下りる。ほかは、3秒で「諦めた時」。**ダイアログも同じ列**: 文字の途中で断られた後は、input の替わった合図でも、時計を始め直さない）。

**(イ) 画面を閉じる所 = 画面の番号が消える所**: ①②③（PC の側でも画面が閉じる）・PC の選び替え・端末の付け替え・今の画面の screen_closed・下の「諦めた時」。**画面の番号を消す1つの関数の中で下りる**。**(ア)(イ) のどちらでもない所では、下ろさない・menu・dialog も消さない**: **E24（setDisplayable）**・reopen()・E14・E15・今見ていない PC の片付け。

**立てる所・下ろす所は、それぞれ1つの関数**。**3秒の時計は、この印に1つだけ付く**: 立てる関数が始め、**始め直すのは、自分が送った物で進んだ時だけ**（(a) メニュー: 選んでいる行が替わった = 下の「矢印」。(b) 入力欄のあるダイアログに答えた後: input の文字が、前に来た合図と替わった = 打ち込みの途中。ScreenActivity.kt:868。**取り消しの後と、lines・detail だけの更新では、始め直さない** = 数字が動き続けるダイアログで、時計が鳴らなくなるのを防ぐ）、下ろす関数が止める。**4つの関数に、自分の時計を書かない**。

**矢印（chooseMenu）: 矢印を1つ送ったら、選んでいる行が、送った時と違う行になった合図でだけ、次（矢印か Enter）へ進み、時計を始め直す**。同じ行のままの一覧（行が足されただけ）では、何も送らず、時計も始め直さない。

**行の対応づけは、NativeMenu.row(for:from:) の1つ**（「進んだか」= 送った時に選んでいた行の、新しい一覧での番号が、新しい selected と違う。「目当ての行」= 押した行の、新しい一覧での番号。両方が同じ関数を使う。nil の時は、上の表の2行目）。

（PC は、一覧を非同期に作り直して、同じ行を選んだままの合図を出す。それで次の矢印を送ると、2つ進んで、別の行で Enter になる）

**諦めた時（3秒進まなかった・最後のキーの後に合図が来なかった）: 下ろして、画面を開き直し（下の、閉じる1つの関数 → reopen()）、onProgressTimedOut を1回呼ぶ。それだけ**。4つで分けない。

**合図を出し直さない・最後の合図を持たない・Esc を送らない**（出し直すと、手元の一覧と PC の選んでいる行がずれたまま操作でき、別の行が実行される。答えたダイアログを出し直すと、2回目の答えが端末で実行される。本物の Go で測った）。

PC のメニュー・ダイアログの状態は、画面ごとに起動する ikesu の側にあるので、開き直すと消える（**見ている SSH のマシンも消え、手元のマシンに戻る**。隔離した本物の ikesu で測った）。遅れて届く前の画面の合図は、画面の番号が違うので捨てる。**立ったまま残る道は無い**。

**自分で送る矢印・Enter・文字・Esc も、始めた時の送り先が今も同じ（isCurrent）時だけ送る**（送り先の番号が進んだ後に届いた、前の選択の合図では、何も送らない）。**送るのは、input と同じ、中の1つの送る関数**（64 KB で分けるのは、そこ。input のコメント）

## ScreenSession.InputResult — `ScreenSession.input` の戻り値

`IkesuKit/Sources/IkesuLink/ScreenSession.swift`

**利用者から始まる、端末への入力の、ただ1つの入口**（入口の一覧は、設計 6.7 の「送れなかった時の知らせと認証」の表。画面やモデルごとに条件を足さない）。**64 KB（65,536 バイト）を超えたら分けるのは、ここではなく、中の1つの送る関数**（input と、選ぶ処理・答える処理の両方が通る。ダイアログの長い答えも、貼り付けも、同じ上限で分かれる。**分ける所は、ここ1か所**）。**切るのは、65,536 バイトを超えない、UTF-8 の文字の切れ目**: 切る所が続きのバイト（10xxxxxx）なら、手前へ戻る（3バイトまで）。戻っても文字の先頭に当たらない = 文字として正しくない列なら、そのまま 65,536 バイトで切る。

**「利用者から始まる物を、今 PC へ送ってよいか」の判定は1つ**（中の1つの関数。今の中身は「**menu・dialog が nil で、progressing でない**」= PC のメニューもダイアログも開いていない。止めたままにする別の印は持たない）。**見るのは input と sendFile の2つ**。

**戻り値は3つ: .sent（**1通でも**送る列に積めた）・.held（この判定で止めた。何も送らない）・.failed（送り先が無い・無効・**1通も**列に積めない）**。**64 KB で分けた途中から積めなくなっても .sent**（続きは送らない。途中から積めなくなるのは、接続が閉じた時だけ = 列があふれた時も、接続を閉じる。「全部を積んだ後に切れた」と同じで、切断の帯が出る。**.failed にすると、呼ぶ側が全文を入力欄へ戻して送り直しを勧め、PC に届いた先頭が重なる**）。**見る順は「判定が先、送り先が後」: menu・dialog・progressing のどれかがあれば .held。それ以外で、送り先が無ければ .failed**（表示できない大きさの間でも、メニュー・ダイアログが出ている・進めている最中なら .held）。**判定が通らない間は .held**（項目を進めている途中の Enter や、読み終えたファイルの後の貼り付け・声の文字が、目当てでない行や、出ているダイアログの欄へ行くのを防ぐ）。**chooseMenu・confirmDialog・cancelDialog・dismissMenu が自分で送る矢印・Enter・文字・Esc は、この入口を通らない**（止まらない）。

**呼ぶ側は、戻り値だけを見る**（progressing・menu・dialog を自分で見ない）。**戻り値ごとに、どの入口が知らせ・認証を出すかは、設計 6.7 の「送れなかった時の知らせと認証」の表が正**（ここに書き写さない）

## ScreenSession.viewSize — 端末の部品の大きさ

`IkesuKit/Sources/IkesuLink/ScreenSession.swift`

**大きさを送るかは、ScreenSizing.shouldSend の1つが、今の状態だけで決める**（出来事ごとに決まりを書かない。開く応答と viewSize のどちらが先でも、PC へ出る物は同じ）。**呼ぶ所は4つ: viewSize・setVisible・setDisplayable(true)・screen_opened の採用**（どれも、自分の状態を替えた後に呼ぶ）。**setDisplayable(false) と terminalReplaced は、この関数を呼ばない**: 大きさを「まだ分からない」に戻し、始まっている大きさの待ちを取り消す（`forgetSize`。次に大きさが届くまで、送る物が無い）。

true → **screen_opened の採用の直後だけ、その場で送る**（預かったファイルより先）。ほかの入口は 200ms 待ち、**待ちの後で、もう一度この関数で決めて**、その時の大きさを送る。false → 待ちがあれば取り消す。**待ちを始め直すのは、今の大きさが替わった時だけ**（状態が変わらない呼び出しは、何も変えない）。ほかの所に書いてある「大きさを送る予定」は、この待ちのこと。

**「最後に送った大きさ」を替えるのは、screen_open・screen_resize を列に積めた時**（screen_open は、渡した列・行）。**忘れるのは、今の大きさと同じ2つの時だけで、両方を一緒に忘れる（E24・端末の付け替え）**。画面の番号が消えても忘れない（次の screen_open で替わる）。

端末の大きさ（丸めた後）。**表示できる間は、呼ばれた時に、その場で「今の大きさ」を替える**（見えていない間も、200ms の待ちの間も）。**見えていない間は、覚える。表示できない間（setDisplayable(false) の間）の呼び出しは、無視する（覚えない）** = 戻った後に端末が知らせる viewSize から始まる。**大きさが「まだ分からない」（忘れる時は 設計 7.6「番号と実体の表」 の「端末の大きさ」の2つだけ）から分かった時は、「画面を開くとき」の条件を確かめる**

**話している途中の文字と、ファイルの進みは、端末の下の端に重ねる。行を足さない**（行を足すと、端末の大きさが替わって `screen_resize` が飛び、縦が短い時は送り先が無効になる）。

## ScreenSession.sendFile — ファイルを送る

`IkesuKit/Sources/IkesuLink/ScreenSession.swift`

20 MB まで。開く応答待ちの間なら開くまで持つ。**manualReopenRequired が立っている間は、応答待ちでも預からずに false**（上限を超えた後は、応答待ちと印が同時にある。預かると、手放す時が無い）。**預かるのは1件まで: 既に預かっている時は、先の物を残し、持たずに false**（Android は、後の物で置き換える = 設計 3 の C15）。**input と同じ判定を初めに見る: 通らない間（メニュー・ダイアログが出ている・進めている最中）は、送らず、持たずに false**（PC は、保存した場所を端末へ貼り付ける）。**預かったファイルを、screen_opened の後で送る直前にも、同じ判定を見る**（先に届いて取っておいた screen_data の合図を流した後。通らなければ、送らずに手放す = onHeldFileDropped）= 利用者から始まる物を送る所は、全部が同じ判定を通る

## ScreenSession.onHeldFileDropped — 預かったファイルを送れずに手放した知らせ

`IkesuKit/Sources/IkesuLink/ScreenSession.swift`

**開く応答待ちの間に預かったファイルを、送れずに手放した時に、1回呼ぶ**（手放す、中の1か所。**理由によらない。理由の全部は、ここ1か所に並べる**: 開く前に捨てた = 今見ている PC の ①②・③・E14 の .failed・**印なしで、先に閉じた番号と同じ screen_opened を受けた**（先の screen_closed を受けた時点では、手放さない。「捨てる」の印つきなら、手放さない）・**先に届いたデータが上限を超えた**（下の Notice の openDataOverflow）・端末に出し切れない量が溜まった（同 outputOverflow。先に届いた分を流している間に限る）・setDisplayable(false)・PC を替えた・**端末の付け替え（terminalReplaced()）**、と、開いた後で送れなかった = connections.send が false・送る直前の判定が通らなかった）。同じ所で fileProgress の .waitingOpen を nil にする。受けるのは AppModel（ファイルの帯を出す = 設計 6.7「エラーの帯」の表の「ファイル」の行）

## ScreenSession.unconfirmedFiles — 保存の知らせを待っているファイル

`IkesuKit/Sources/IkesuLink/ScreenSession.swift`

screen_file を送る列に積めて、まだ保存の返事が来ていない数。**増やす・減らす・0 にする時は、ここ1か所に並べる**（設計・タスク分解は、ここを指す）:

増やす（1）= screen_file を送る列に積めた。

減らす（1）= 今の画面の screen_file_saved、fileSaveFailed（E14b）。**どちらも、数が 1 以上で、fileRepliesUnclear が立っていない時だけ**（0 より下げない）。

0 にする = fileReplyUnclear が true を返した時（知らせは Coordinator）、画面の番号が消えた時（0 でなければ onFilesUnconfirmed を1回）。

## TerminalInteractionModel.gestureScrollBegan — なぞり・ピンチでキーボードを閉じる

`IkesuKit/Sources/IkesuFeatures/TerminalInteractionModel.swift`

入口は、パンの `.began` とピンチの `.began` だけ（`TerminalTouchView`）。キーボードが画面に出ている時だけ、`onCloseKeyboard`（`hideKeyboard()` と同じ道）で閉じる。端末の大きさは、指の操作が終わるのを待たずに変わり、PC へも送る。引きずりと慣性のホイールは `roll` の1か所を通る。`dragBegan` で見えていた画面（ペインの範囲・大きさを送った回数・並べ直しを待っているか）を覚え（`Seen`）、最初の `dragged` で、送り先と、マスがどのペインの物かを固める（`Grip`）。送る時に `wheelCell` が、同じ番号のペインの今の場所に直す。大きさを送って並べ直しを待つ間（`ScreenSession.redraw` が `.pending`）の分は `waiting` に溜め、次の動きか、慣性の1こまで送る（指を離していても、送り終えるまで1こまずつ続く）。ペインが消えた・分からないまま大きさが変わった時は、操作を終える。短い押し・2回押し・長押しは閉じない。入力欄とコメントの欄の両方を閉じる（`KeyboardWatch` の1つの値で決める）。

## ExtraKeysModel.touchDown — 追加のキーの押し続け

`IkesuKit/Sources/IkesuFeatures/ExtraKeysModel.swift`

KeyRepeat.repeats のキーはすぐ1回打ち、押し続けをくり返す。**くり返しの時計を始めるのは、最初の1打が .sent（文字を入力欄へ入れた時は、入れられた）で、くり返すキーの時だけ**（.held・.failed なら、時計を始めない = 後で送れるようになっても、始まらない。外付けキーも同じ。正は、ここ。**Android と違う**: Android は、最初の1打の結果を見ずに、次の打鍵を予約する = ScreenActivity.kt:729）。**くり返しの1回ごとに、今そのキーを押したのと同じ普通の処理をする**（固定するのは、キーと送り先だけ。送る列は固定しない = 待っている修飾キーは、最初の1打が .sent になった時に外れるので、2打目からは付かない。ScreenActivity.kt:725-730）。**「普通の処理」と同じなのは、送り先の確認・送る列・修飾キーの扱いまで。時計が起こした打鍵（2打目から）は、screen.input が .sent でなければ、くり返しを止める**（知らせと認証は、設計 6.7 の「送れなかった時の知らせと認証」の表の、くり返しの行）。ほかは KeySwipe を始め、350ms 後に吹き出し（ScreenActivity.kt:704-757）。**離した時だけ打つキー（ESC の exit）だけは別**: 上がったら 350ms を待たずに吹き出しを出し、打つのは離した時だけ。離した所の高さで決め直し、吹き出しを出さないまま上で離した時は、何も打たない。上げている間に別の指で次のキーを押したら、打たずに取り消す（Android は、はじいたその場で打つ）。**送り先は、上の決まり**（開き直した別の画面へは送らない = 設計 7.6）

## ConnectionManager.setMachines — 登録の一覧の入れ替え

`IkesuKit/Sources/IkesuLink/ConnectionManager.swift`

一覧から消えた PC だけ、**世代を無効にする（管理の表から接続を外す = 後から届く知らせは、どれも捨てられる）→ 門を閉じる → close()**（外した接続の実体は、閉じ終わるまで手元に持つ。全部同期。戻った時点で、閉じ終わっている。終わりのメッセージは送らない。**消えた PC は、sources の登録ごとの状態も消す**。残っている PC の接続・状態には触らない）。新しい PC は、canConnect ならつなぎ始める

## ConnectionManager.unlock — まとめて開く

`IkesuKit/Sources/IkesuLink/ConnectionManager.swift`

**相手を集めるのは、呼ばれて最初に、同期で（最初の await より前に）1回だけ**。集めた接続の世代と握手の値を、そのまま署名と送信に使う（署名を待つ間に握手が終わった PC は、入らない）。集めた時に 0 なら .nothingToUnlock。つながっていて鍵のかかった PC を1つの署名で（machines の並びの順に、先頭から8台まで。Pairing.kt:102 の take(8)。9台目からは、次の認証で入る）。自動のときは includeSuppressed = false、利用者が押したときは true

## PairingModel.confirmPC — 登録を始める・保存する

`IkesuKit/Sources/IkesuFeatures/PairingModel.swift`

名前と指紋を確かめた → **登録に使う公開鍵を、ここで、同期で取る（operateKey.publicSPKI()）。その値を PairingFlow に渡し、下の、保存の直前の比較にも使う**。**app.ui.keyError があれば、取らずに、cancel() と同じ**（.idle。接続は作らない）。取れなければ（投げたら）、接続を1つも作らずに .failed（OperateKeyFailure の文）。取れたら PairingFlow を始める。**paired が届いたら（PairingState.done）、利用者の操作を待たずに、下の条件を満たした時だけ app.addMachine（1回だけ。満たさなければ 0回。Pairing.kt:48-62）**。保存できたら .done にして app.showToast（「<名前> を登録しました」）、**設定を閉じる（app.closeSettings()）**。

**保存する直前に、登録に使った公開鍵（confirmPC() で PairingFlow に渡した物）が、今の鍵と同じかを見る**（鍵を見るのは、この1か所。出来事 = E23 では、登録の途中に触らない）: operateKey.existingSPKI() が、登録に使った値と同じなら保存する（**読み取りは、この1回だけ。鍵を作らない** = exists と publicSPKI() を続けて呼ばない）。nil（無い・読めない）・違うなら、**どれでも同じ文で**、保存せずに .failed（「登録に使った鍵を確認できませんでした。PC 側でこの端末の登録を消してから、もう一度登録してください」）。**登録の中で鍵が投げた時（begin()・confirmPC()）と、ここで nil・違うだった時は、step の文だけで、ui.keyError には触らない**。

保証するのは「古い鍵で始めた登録を、iOS の一覧に保存しない」だけ（bridge は、保存してから paired を送るので、PC 側には登録が残りうる。上の文が、その時の手順）

保存できなければ .failed（「PC の登録を保存できませんでした。PC 側でこの端末の登録を消してから、もう一度登録してください」）。PairingState.failed はその文で .failed

**cancel()・sweep(.all)・終わり（.done・.failed）で、持っている PairingFlow（flow）に cancel() を呼んでから、放す（nil にする）**。**状態が変わった知らせを受けたら、その時の自分の flow の state だけを読む**（知らせを受ける閉包・Task に、古い実体を捕まえて、その state を読まない。flow が nil なら何もしない = 取り消す前に .done になっていた実体の結果を、取り消した後に保存しない）。接続から届く古い知らせは、PairingFlow.cancel が捨てる

## PickerSheetState — 写真・書類・カメラを選ぶ画面の出し入れ

`App/Adapters/PickerSheets.swift`

**選ぶ画面・撮る画面を「出す・閉じる」の、ただ1つの部品**（添付の写真・添付のカメラ = T21v と、PC の画面へ送る = T24v が、同じものを使う。画面ごとに書かない）。

**これを持つのは、選ぶ画面を出す画面の @State だけ**（モデル・親の画面・環境に置かない。 iOS 27.0 のシミュレータで測った: .sheet(item:) を付けた画面が消えると、選ぶ画面も閉じる。ただし、状態が外に残っていると、その画面が戻った時にまた開く）。

決まり: (1) present は、current を新しい PickRequest に替える。(2) **finished は、items が空でなければ deliver を呼び（渡すのは、その回の context と items。今の current と違っていても呼ぶ）、current の id がその回の id と同じときだけ current を nil にする**

（遅れて届いた前の回の完了・取り消しが、後から出した選ぶ画面を閉じない）。(3) closeAll は current を nil にする（場面が .background になった時に、PickerSheetHost が呼ぶ）

## PickerSheetState.binding — 選ぶ画面に渡す Binding

`App/Adapters/PickerSheets.swift`

（Binding.presented に寄せない理由: .sheet(item:)・.fullScreenCover(item:) に渡すので、Bool ではなく、その回の PickRequest を返す Binding が要る。こちらは、作った時の回だけを閉じる: 選ぶ画面は、前の回が閉じ終わる直前に次の回を出せるので、回を比べる）

**出し方に渡す Binding を作る、ただ1つの関数**（state.current は private(set) なので、$state.current は使えない。PickerSheetHost の2つの出し方が使い、試験も直接呼ぶ）。作り方:

let shown = current   // 作った時の回を捕まえる

get: 今の current の種類が、自分の出し方のもの（fullScreen が true なら .attachmentCamera、false ならほかの3つ）なら current。違えば nil

set: 渡された値が nil で、shown があれば、finished(shown, items: [], deliver: deliver)。ほかは何もしない（**closeAll を呼ばない。current に直接書かない**）

= **画面の側から閉じた（下へ払った）知らせは、その回の「取り消し」**。 iOS 27.0 の iPhone・iPad で測った: 前の回の nil は、**その画面が閉じ終わる時に届く**。閉じ終わる直前に次の回を出すと、

set で closeAll() を呼ぶ作りは、次の回を閉じる。この形は、id が違うので無視し、次の回は残る。set が何もしない作りは、画面の側から閉じた後に current が残る

## PickerSheetHost — 選ぶ画面を出す部品

`App/Adapters/PickerSheets.swift`

state.current を出す。**写真・書類は .sheet(item:)、撮る画面（.attachmentCamera）だけは .fullScreenCover(item:)**（カメラは全画面で出す = Apple の UIImagePickerController の説明。シートだと、下へ払うと撮った写真が消える）。状態は1つのまま。

**2つの出し方に渡す Binding は、state.binding(fullScreen:deliver:) で作る**（.sheet には fullScreen が false、.fullScreenCover には true。deliver は onPicked。ここで Binding を組み立てない）。

**onFinish の閉包は、その回の PickRequest を捕まえて state.finished(_:items:deliver:) を呼ぶだけ**（渡すのは、その回の PickRequest・選んだもの・onPicked）。**closeAll() を呼ぶのは、scenePhase が .background になった時だけ**

**「選ぶ画面が出ている」をモデルに知らせるのは、ここ1か所**: state.current が nil でなくなった時に app.setPickerShown(true)。**自分が true を入れた後で**、current が nil に戻った時・この部品が消える時（.onDisappear）に app.setPickerShown(false)。

**自分が true を入れていなければ、何も呼ばない**（初めの1回も、消える時も。この部品は、PC の画面と詳細の2か所にある: PC の画面の選ぶ画面が出ている間に、並んだ詳細が閉じても、値は true のまま）
