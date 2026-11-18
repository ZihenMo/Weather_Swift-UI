import Foundation
import SwiftUI

@main
@MainActor
struct WeatherJournalApp: App {
    private let dependencies: Result<AppDependencies, Error>?

    init() {
        #if DEBUG
            // 单元测试开关，防止测试启动 App 时顺带触发网络、定位或文件读写流程。
            if ProcessInfo.processInfo.environment[AppConstants.disableLiveServices] == AppConstants.enabledFlag {
                dependencies = nil
                return
            }
        #endif
        dependencies = Result {
            try AppDependencies.live(configuration: AppConfiguration.load(values: Bundle.main.infoDictionary ?? [:]))
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                switch dependencies {
                case .none: Color.clear
                case .some(.success(let dependencies)): JournalRoot(dependencies: dependencies)
                case .some(.failure): Text(CommonText.startupFailure.value).padding(AppSpacing.xLarge)
                }
            }
            .appFont(.medium)
            .foregroundColor(AppColor.textPrimary)
            .tint(AppColor.accent)
            .preferredColorScheme(.light)
        }
    }
}
