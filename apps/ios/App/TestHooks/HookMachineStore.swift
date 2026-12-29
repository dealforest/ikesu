#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import Foundation
import IkesuFeatures
import IkesuProtocol

/// 試験用の一覧の保存（設計 9.4）。受け渡しのフォルダに machines.save.fail があると、保存を失敗させる（並べ替えの保存失敗の試験に使う）。
/// 読むこと・ほかの処理は本物のまま。フォルダの外へは何も出さない。
struct HookMachineStore: MachinePersisting {
    let inner: any MachinePersisting
    let flag: URL

    func load() throws -> [Machine] { try inner.load() }
    func save(_ machines: [Machine]) throws {
        if FileManager.default.fileExists(atPath: flag.path) { throw CocoaError(.fileWriteNoPermission) }
        try inner.save(machines)
    }
    func preserveUnreadable() throws { try inner.preserveUnreadable() }
}
#endif
