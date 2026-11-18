import CoreLocation
import Foundation
import OSLog

/// 生产系统依赖的唯一创建入口，模块内部不自行选择全局实例。
@MainActor
extension AppDependencies {
    /// 先准备共享的系统能力，再装配地点、天气和会话仓库。
    static func live(configuration: AppConfiguration) throws -> AppDependencies {
        let diagnostics = makeDiagnostics()
        let client = makeClient(configuration: configuration, diagnostics: diagnostics)
        let fileManager = FileManager.default
        let support = try applicationSupportDirectory(fileManager: fileManager)
        let files = makeFileAccess(fileManager: fileManager)
        let now = { Date() }
        let sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
        let placesPolicy = PlacesPolicy.standard
        let weatherPolicy = WeatherPolicy.standard
        let location = makeLocationService(
            policy: placesPolicy,
            now: now,
            sleep: sleep,
            diagnostics: diagnostics
        )
        let places = makePlacesRepository(
            client: client,
            endpoint: configuration.searchURL,
            location: location,
            support: support,
            files: files,
            policy: placesPolicy,
            now: now,
            diagnostics: diagnostics
        )
        let weather = makeWeatherRepository(
            client: client,
            endpoint: configuration.forecastURL,
            support: support,
            files: files,
            policy: weatherPolicy,
            now: now,
            diagnostics: diagnostics
        )
        return AppDependencies(
            places: places,
            weather: weather,
            session: makeSessionRepository(support: support, files: files, diagnostics: diagnostics),
            attributionURL: configuration.attributionURL,
            weatherPolicy: weatherPolicy,
            placesPolicy: placesPolicy,
            sleep: sleep
        )
    }

    // MARK: - 网络与诊断

    /// 使用临时 URLSession 和统一超时，天气与搜索共用同一个接口客户端。
    private static func makeClient(
        configuration: AppConfiguration,
        diagnostics: DiagnosticSink
    ) -> OpenMeteoClient {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = configuration.requestTimeout
        sessionConfiguration.timeoutIntervalForResource = configuration.requestTimeout
        let session = URLSession(configuration: sessionConfiguration)
        let transport = HTTPTransport { request in try await session.data(for: request) }
        return OpenMeteoClient(transport: transport, diagnostics: diagnostics)
    }

    /// 将业务诊断接到系统日志，仅保留事件、状态码和错误分类。
    private static func makeDiagnostics() -> DiagnosticSink {
        let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? AppConstants.logSubsystem,
            category: AppConstants.diagnosticsCategory
        )
        return DiagnosticSink(
            information: { event in
                logger.info("\(event.rawValue, privacy: .public)")
            },
            record: { event, error in
                // 仅记录事件与错误分类，不输出描述、URL、响应正文或坐标。
                var cause = error
                if let network = error as? NetworkFailure {
                    switch network {
                    case .http(let status, _):
                        logger.error("\(event.rawValue, privacy: .public) http=\(status, privacy: .public)")
                        return
                    case .transport(let underlying), .decoding(let underlying): cause = underlying
                    default: break
                    }
                }
                let nsError = cause as NSError
                logger.error(
                    "\(event.rawValue, privacy: .public) domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public)"
                )
            }
        )
    }

    // MARK: - 文件与定位

    /// 获取应用私有数据目录；无法取得目录时由启动错误边界处理。
    private static func applicationSupportDirectory(fileManager: FileManager) throws -> URL {
        guard let directory = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw StorageError.missingDirectory
        }
        return directory
    }

    /// 封装真实文件操作，写入前创建目录，并以原子方式替换文件。
    private static func makeFileAccess(fileManager: FileManager) -> FileAccess {
        return FileAccess(
            read: { try Data(contentsOf: $0) },
            write: { data, url in
                try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            },
            copy: { try fileManager.copyItem(at: $0, to: $1) }
        )
    }

    /// 注入系统定位与逆地理编码能力，共享时钟、等待策略和诊断出口。
    private static func makeLocationService(
        policy: PlacesPolicy,
        now: @escaping () -> Date,
        sleep: @escaping (UInt64) async throws -> Void,
        diagnostics: DiagnosticSink
    ) -> LocationService {
        return LocationService(
            makeManager: { CLLocationManager() },
            geocode: { try await CLGeocoder().reverseGeocodeLocation($0, preferredLocale: $1) },
            policy: policy,
            now: now,
            sleep: sleep,
            diagnostics: diagnostics
        )
    }

    // MARK: - 业务仓库

    /// 组合收藏存储、定位、地名解析与地点搜索，交给地点仓库管理。
    private static func makePlacesRepository(
        client: OpenMeteoClient,
        endpoint: URL,
        location: LocationService,
        support: URL,
        files: FileAccess,
        policy: PlacesPolicy,
        now: @escaping () -> Date,
        diagnostics: DiagnosticSink
    ) -> PlacesRepository {
        return PlacesRepository(
            store: SavedPlacesStore(
                file: support.appendingPathComponent(PlacesContract.fileName),
                files: files,
                backupID: { UUID().uuidString }
            ),
            acquire: location.locate,
            resolve: location.district,
            find: PlaceSearchAPI(client: client, endpoint: endpoint).find,
            policy: policy,
            now: now,
            diagnostics: diagnostics,
            authorization: { location.authorization }
        )
    }

    /// 将天气接口与本地快照缓存交给天气仓库，统一执行缓存策略。
    private static func makeWeatherRepository(
        client: OpenMeteoClient,
        endpoint: URL,
        support: URL,
        files: FileAccess,
        policy: WeatherPolicy,
        now: @escaping () -> Date,
        diagnostics: DiagnosticSink
    ) -> WeatherRepository {
        return WeatherRepository(
            fetch: ForecastAPI(client: client, endpoint: endpoint).fetch,
            cache: FileForecastStore(file: support.appendingPathComponent(WeatherContract.cacheFileName), files: files),
            policy: policy,
            now: now,
            diagnostics: diagnostics
        )
    }

    /// 保存与恢复上次选择的天气目标，使用独立的会话文件。
    private static func makeSessionRepository(
        support: URL,
        files: FileAccess,
        diagnostics: DiagnosticSink
    ) -> SessionRepository {
        SessionRepository(
            store: FileSelectionStore(
                file: support.appendingPathComponent(AppConstants.sessionFileName),
                files: files
            ),
            diagnostics: diagnostics
        )
    }
}
