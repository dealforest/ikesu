import UIKit

/// 試験だけの、外付けキーの1打。UIKey を継いで、文字・修飾・番号を決めて入れる（実物のキーボードを使わない）
@MainActor final class FakeKey: UIKey {
    var fakeCharacters = ""
    var fakeIgnoringModifiers = ""
    var fakeModifiers: UIKeyModifierFlags = []
    var fakeCode: UIKeyboardHIDUsage = .keyboardA

    override var characters: String { fakeCharacters }
    override var charactersIgnoringModifiers: String { fakeIgnoringModifiers }
    override var modifierFlags: UIKeyModifierFlags { fakeModifiers }
    override var keyCode: UIKeyboardHIDUsage { fakeCode }
}

/// 試験だけの UIPress。key に FakeKey を入れて、pressesBegan・pressesEnded に直接渡せる
@MainActor final class FakeKeyPress: UIPress {
    let fake: FakeKey?

    init(key: FakeKey?) {
        fake = key
        super.init()
    }

    override var key: UIKey? { fake }
}

/// 文字と番号を指定して、偽のキーを作る（修飾キーは付けない）。ctrl・shift を付ける時は modifiers に渡す
@MainActor func fakeKey(_ characters: String, usage: UIKeyboardHIDUsage, modifiers: UIKeyModifierFlags = []) -> FakeKey {
    let key = FakeKey()
    key.fakeCharacters = characters
    key.fakeIgnoringModifiers = characters
    key.fakeModifiers = modifiers
    key.fakeCode = usage
    return key
}
