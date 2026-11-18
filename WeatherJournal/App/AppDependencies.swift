import Foundation

/// 可替换的应用装配结果，跨模块能力通过构造参数传递。
@MainActor
struct AppDependencies {
    let places: PlacesRepository
    let weather: any WeatherForecastProviding
    let session: SessionRepository
    let attributionURL: URL
    let weatherPolicy: WeatherPolicy
    let placesPolicy: PlacesPolicy
    let sleep: (UInt64) async throws -> Void

    #if DEBUG
        // 根页面预览与内存天气仓库使用同一个固定时间。
        var previewWeatherModel: (@MainActor (WeatherTarget) -> WeatherViewModel)?
    #endif

    func weatherModel(for target: WeatherTarget) -> WeatherViewModel {
        #if DEBUG
            if let previewWeatherModel { return previewWeatherModel(target) }
        #endif
        return WeatherViewModel(target: target, weather: weather, deviceLocation: places, policy: weatherPolicy)
    }
}

extension PlacesRepository: WeatherDeviceLocation {
    /// 将地区仓库的系统授权查询提供给天气模型，供发起定位和回填结果前校验。
    func locationAuthorization() -> LocationAuthorization { authorization() }
}

extension Place {
    var weatherTarget: WeatherTarget {
        .place(name: name, region: region, point: point)
    }
}
