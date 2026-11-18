import Foundation

struct SavedSelection: Codable {
    let version: Int
    let target: WeatherTarget
    let devicePoint: Coordinates?
}

protocol SelectionStore {
    func read() async throws -> SavedSelection?
    func write(_ selection: SavedSelection) async throws
}

actor FileSelectionStore: SelectionStore {
    private let file: URL
    private let files: FileAccess
    init(file: URL, files: FileAccess) {
        self.file = file
        self.files = files
    }
    func read() throws -> SavedSelection? {
        do {
            let value = try JSONDecoder().decode(SavedSelection.self, from: files.read(file))
            guard value.version == AppConstants.sessionVersion else {
                throw StorageError.unsupportedVersion(value.version)
            }
            if let point = value.devicePoint, !point.isValid { throw StorageError.invalidRecord }
            if case .place(_, _, let point) = value.target, !point.isValid { throw StorageError.invalidRecord }
            return value
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
    func write(_ selection: SavedSelection) throws { try files.write(JSONEncoder().encode(selection), file) }
}

/// 最后选择独立于收藏存储，写入链保证快速切换时最终状态不被旧快照覆盖。
@MainActor
final class SessionRepository {
    private(set) var target: WeatherTarget = .device
    private(set) var devicePoint: Coordinates?
    private let store: SelectionStore
    private let diagnostics: DiagnosticSink
    private var lastWrite: Task<Void, Never>?
    /// 注入上次选择的存储和诊断出口。
    init(store: SelectionStore, diagnostics: DiagnosticSink) {
        self.store = store
        self.diagnostics = diagnostics
    }

    /// 冷启动时恢复上次选择和设备坐标；读取失败时沿用当前会话状态。
    func restore() async {
        do {
            if let saved = try await store.read() {
                target = saved.target
                devicePoint = saved.devicePoint
            }
        } catch { diagnostics.record(.sessionRead, error) }
    }
    /// 更新首页选中的天气目标，并将完整会话快照排入保存队列。
    func select(_ target: WeatherTarget) {
        self.target = target
        persist()
    }
    /// 更新供下次启动恢复的设备坐标，传入 nil 时清除记录。
    func remember(_ point: Coordinates?) {
        devicePoint = point
        persist()
    }
    /// 捕获当前目标与坐标，等待上一笔写入结束后保存，避免旧快照覆盖新选择。
    private func persist() {
        let value = SavedSelection(version: AppConstants.sessionVersion, target: target, devicePoint: devicePoint)
        let previous = lastWrite
        lastWrite = Task { [store, diagnostics] in
            await previous?.value
            do { try await store.write(value) } catch { diagnostics.record(.sessionWrite, error) }
        }
    }
}
