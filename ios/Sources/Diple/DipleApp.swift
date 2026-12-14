import SwiftUI

@main
struct DipleApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.player)
                .environmentObject(model.downloads)
                .themed(Theme.named(model.settings.theme))
        }
    }
}
