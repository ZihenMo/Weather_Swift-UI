#if DEBUG
    import Foundation

    /// 根页面预览统一装配两个模块的内存实现，导航操作不会落盘。
    @MainActor
    enum AppPreviewData {
        static func dependencies() -> AppDependencies {
            let places = PlacesPreviewData.repository()
            let weather = WeatherPreviewData.repository()
            return AppDependencies(
                places: places,
                weather: weather,
                session: SessionRepository(store: PreviewSelectionStore(), diagnostics: .silent),
                attributionURL: WeatherPreviewData.attributionURL,
                weatherPolicy: .standard,
                placesPolicy: .standard,
                sleep: { try await Task.sleep(nanoseconds: $0) },
                previewWeatherModel: { target in
                    WeatherViewModel(
                        target: target,
                        weather: weather,
                        deviceLocation: places,
                        policy: .standard,
                        now: { WeatherPreviewData.now }
                    )
                }
            )
        }
    }

    private actor PreviewSelectionStore: SelectionStore {
        private var value: SavedSelection?
        func read() -> SavedSelection? { value }
        func write(_ selection: SavedSelection) { value = selection }
    }
#endif
