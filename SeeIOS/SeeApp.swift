import SwiftUI

@main
struct SeeApp: App {
    @StateObject private var api = WeiboAPI.shared
    @StateObject private var settings = AppSettings()
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(api)
                .environmentObject(settings)
        }
    }
}
