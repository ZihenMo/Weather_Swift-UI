import Combine
import Foundation

enum WeatherTarget: Codable, Equatable {
    case device
    case place(name: String, region: String, point: Coordinates)
}

/// 天气页使用的设备定位、授权和地名查询能力。
@MainActor
protocol WeatherDeviceLocation {
    func locationAuthorization() -> LocationAuthorization
    func currentPoint(refresh: Bool) async throws -> Coordinates
    func cachedName(at point: Coordinates, language: String) -> String?
    func name(at point: Coordinates, language: String) async -> String?
}

/// 管理单个页面的请求、权限和刷新期限，旧请求不能覆盖当前地区或重新填入已撤权的数据。
@MainActor
final class WeatherViewModel: ObservableObject {
    enum Failure: Equatable { case denied, unavailable, forecast }
    enum Phase: Equatable {
        case idle, awaitingPermission, locating, loading, ready
        case failed(Failure)
    }
    enum Source: Equatable { case live, cache, previousLocation }

    @Published private(set) var target: WeatherTarget
    @Published private(set) var snapshot: ForecastSnapshot?
    @Published private(set) var source: Source = .live
    @Published private(set) var name: String?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastDevicePoint: Coordinates?
    var forecast: Forecast? { snapshot?.forecast }
    private let weather: any WeatherForecastProviding
    private let deviceLocation: any WeatherDeviceLocation
    private let policy: WeatherPolicy
    private let now: () -> Date
    private let sleep: (UInt64) async throws -> Void
    private var language: String?
    private var revision = 0
    private var request: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var automaticUpdates: Task<Void, Never>?
    private var lastAuthorization: LocationAuthorization?
    private var needsFreshLocation = true
    private var requestingAuthorization = false
    private var lastAttemptAt: Date?

    /// 设置初始天气目标，注入天气、定位、时钟和等待函数。
    init(
        target: WeatherTarget,
        weather: any WeatherForecastProviding,
        deviceLocation: any WeatherDeviceLocation,
        policy: WeatherPolicy,
        now: @escaping () -> Date = { Date() },
        sleep: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.target = target
        self.weather = weather
        self.deviceLocation = deviceLocation
        self.policy = policy
        self.now = now
        self.sleep = sleep
    }

    /// 接收会话保存的设备坐标；实际取位和权限校验由加载流程负责。
    func restoreDevicePoint(_ point: Coordinates?) { lastDevicePoint = point }

    /// 前台检查不触发定位或天气请求，隐藏页面也可及时丢弃撤权前的结果。
    func checkAuthorization(language: String) {
        let permission = deviceLocation.locationAuthorization()
        if lastAuthorization != .authorized, permission == .authorized { needsFreshLocation = true }
        lastAuthorization = permission
        guard target == .device else { return }
        switch permission {
        case .authorized: break
        case .notDetermined:
            // 系统授权面板切换前后台时保留用户刚发起的请求，避免截断授权回调。
            if requestingAuthorization, phase == .locating { return }
            self.language = language
            blockLocation(.awaitingPermission)
        case .denied:
            self.language = language
            blockLocation(.failed(.denied))
        }
    }

    /// 页面出现时先同步权限，再根据语言、定位和快照新鲜度决定是否加载。
    func activate(language: String) {
        checkAuthorization(language: language)
        guard target != .device || deviceLocation.locationAuthorization() == .authorized else { return }
        discardExpiredSnapshot()
        if self.language == language, request != nil { return }
        let relocate = target == .device && needsFreshLocation
        if self.language == nil {
            load(target, language: language, forceNetwork: true)
        } else if self.language != language || relocate || snapshot?.isFresh(at: now(), policy: policy) != true {
            load(target, language: language, forceNetwork: relocate)
        }
    }

    /// 激活页面后启动唯一的刷新循环，每轮按当前快照和请求状态重新计算等待时间。
    func startAutomaticUpdates(language: String) {
        activate(language: language)
        guard automaticUpdates == nil else { return }
        automaticUpdates = Task { [weak self, sleep] in
            while !Task.isCancelled {
                guard let delay = self?.automaticDelay() else { return }
                do { try await sleep(delay) } catch { return }
                guard !Task.isCancelled else { return }
                await self?.performAutomaticUpdate()
            }
        }
    }

    /// 停止定时刷新，保留已经发起的天气加载。
    func stopAutomaticUpdates() {
        automaticUpdates?.cancel()
        automaticUpdates = nil
    }

    /// 按当前语言重新加载；手动刷新允许触发首次定位授权，并强制请求天气。
    func refresh() {
        if let language { load(target, language: language, refresh: true) }
    }

    /// 切换目标或刷新时取消旧任务并生成新请求编号；只有当前编号对应的结果可以回填。
    @discardableResult
    func load(_ selection: WeatherTarget, language: String, refresh: Bool = false, forceNetwork: Bool = false) -> Task<
        Void, Never
    > {
        request?.cancel()
        revision += 1
        let ticket = revision
        if selection != target {
            clearSnapshot()
            name = nil
            lastAttemptAt = nil
            needsFreshLocation = true
        }
        if self.language != language { name = nil }
        self.language = language
        target = selection
        requestingAuthorization =
            selection == .device && refresh && deviceLocation.locationAuthorization() == .notDetermined
        if requestingAuthorization { phase = .locating }
        checkAuthorization(language: language)
        if selection == .device, deviceLocation.locationAuthorization() != .authorized, !requestingAuthorization {
            return Task {}
        }
        discardExpiredSnapshot()
        let refreshLocation = refresh || needsFreshLocation
        if selection == .device, refreshLocation { clearSnapshot() }
        phase = selection == .device ? .locating : .loading
        let task = Task<Void, Never> { [weak self] in
            await self?
                .performLoad(
                    selection,
                    language: language,
                    ticket: ticket,
                    refreshLocation: refreshLocation,
                    forceNetwork: refresh || forceNetwork
                )
        }
        request = task
        return task
    }

    /// 先确定坐标，再展示可用缓存；缓存不够新或要求强制刷新时继续请求天气。
    /// 定位失败清除天气和地名，天气请求失败时可以继续展示仍有效的快照。
    private func performLoad(
        _ selection: WeatherTarget,
        language: String,
        ticket: Int,
        refreshLocation: Bool,
        forceNetwork: Bool
    ) async {
        guard !Task.isCancelled, revision == ticket else { return }
        defer {
            if revision == ticket {
                request = nil
                requestingAuthorization = false
            }
        }
        do {
            let point: Coordinates
            switch selection {
            case .device:
                point = try await deviceLocation.currentPoint(refresh: refreshLocation)
                if revision == ticket { requestingAuthorization = false }
                guard canAccept(ticket, language: language) else { return }
                lastAuthorization = .authorized
                lastDevicePoint = point
                needsFreshLocation = false
                useDevicePoint(point, language: language, ticket: ticket)
            case .place(let placeName, _, let coordinate):
                point = coordinate
                name = placeName
            }
            guard canAccept(ticket, language: language) else { return }
            let cached = await weather.cached(at: point)
            guard canAccept(ticket, language: language) else { return }
            if let cached {
                accept(cached, source: .cache)
                if !forceNetwork, cached.isFresh(at: now(), policy: policy) {
                    phase = .ready
                    return
                }
            }
            lastAttemptAt = now()
            let value = try await weather.load(at: point)
            guard canAccept(ticket, language: language) else { return }
            accept(value, source: .live)
            phase = .ready
        } catch {
            if revision == ticket { requestingAuthorization = false }
            guard canAccept(ticket, language: language) else { return }
            lastAttemptAt = now()
            discardExpiredSnapshot()
            if phase == .locating {
                clearSnapshot()
                name = nil
                needsFreshLocation = true
                phase = .failed((error as? LocationProblem) == .denied ? .denied : .unavailable)
            } else {
                phase = .failed(.forecast)
                if snapshot != nil { source = .cache }
            }
        }
    }

    /// 异步结果回填前校验任务取消、请求编号和设备定位权限；发现撤权时立即同步页面状态。
    private func canAccept(_ ticket: Int, language: String) -> Bool {
        guard !Task.isCancelled, revision == ticket else { return false }
        if target == .device, deviceLocation.locationAuthorization() != .authorized {
            checkAuthorization(language: language)
            return false
        }
        return true
    }

    /// 将当前请求作废，清除设备天气和地名，让下一次获权后的加载重新取位。
    private func blockLocation(_ blocked: Phase) {
        request?.cancel()
        request = nil
        revision += 1
        requestingAuthorization = false
        needsFreshLocation = true
        clearSnapshot()
        source = .live
        name = nil
        phase = blocked
    }

    /// 取快照和最近尝试各自的刷新期限中较晚者，计算下一轮等待时间。
    private func automaticDelay() -> UInt64 {
        let date = now()
        let next: Date
        if target == .device, deviceLocation.locationAuthorization() != .authorized {
            next = date.addingTimeInterval(policy.freshInterval)
        } else {
            let fetched = snapshot?.fetchedAt.addingTimeInterval(policy.freshInterval)
            let attempted = lastAttemptAt?.addingTimeInterval(policy.freshInterval)
            next = [fetched, attempted].compactMap { $0 }.max() ?? date.addingTimeInterval(policy.freshInterval)
        }
        return UInt64(max(0, next.timeIntervalSince(date)) * WeatherTiming.nanosecondsPerSecond)
    }

    /// 到达刷新时间时先复查权限；有加载在途则等待，快照仍新鲜则跳过本轮。
    private func performAutomaticUpdate() async {
        guard let language, !Task.isCancelled else { return }
        checkAuthorization(language: language)
        guard target != .device || deviceLocation.locationAuthorization() == .authorized else { return }
        if let request {
            await request.value
            return
        }
        guard snapshot?.isFresh(at: now(), policy: policy) != true else { return }
        if target == .device { needsFreshLocation = true }
        await load(target, language: language, forceNetwork: true).value
    }

    /// 发布仍可展示的快照及来源，并按抓取时间重新安排过期清理。
    private func accept(_ snapshot: ForecastSnapshot, source: Source) {
        guard snapshot.isUsable(at: now(), policy: policy) else { return }
        self.snapshot = snapshot
        self.source = source
        expiry?.cancel()
        let remaining = max(0, policy.displayInterval - now().timeIntervalSince(snapshot.fetchedAt))
        expiry = Task { [weak self, sleep] in
            do { try await sleep(UInt64(remaining * WeatherTiming.nanosecondsPerSecond)) } catch { return }
            self?.discardExpiredSnapshot()
        }
    }

    /// 超过展示期限时收起快照；原本处于就绪状态的页面转为天气错误态。
    private func discardExpiredSnapshot() {
        if let snapshot, !snapshot.isUsable(at: now(), policy: policy) {
            clearSnapshot()
            if phase == .ready { phase = .failed(.forecast) }
        }
    }

    /// 清除展示快照，同时取消与它对应的过期任务。
    private func clearSnapshot() {
        snapshot = nil
        expiry?.cancel()
        expiry = nil
    }

    /// 坐标变化时清除旧快照；优先展示缓存地名，缺失时异步解析并校验回填归属。
    private func useDevicePoint(_ point: Coordinates, language: String, ticket: Int) {
        if snapshot?.point != point { clearSnapshot() }
        name = deviceLocation.cachedName(at: point, language: language)
        phase = .loading
        guard name == nil else { return }
        // 地名解析归地区仓库所有，页面只校验回填归属，不取消共享解析。
        Task { [weak self, deviceLocation] in
            let value = await deviceLocation.name(at: point, language: language)
            guard let self, self.canAccept(ticket, language: language) else { return }
            self.name = value
        }
    }

    /// 模型释放时停止加载、过期清理和定时刷新任务。
    deinit {
        request?.cancel()
        expiry?.cancel()
        automaticUpdates?.cancel()
    }
}
