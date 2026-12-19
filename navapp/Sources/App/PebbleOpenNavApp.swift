import SwiftUI

@main
struct PebbleOpenNavApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .onOpenURL { url in
                    AppCoordinator.shared.handleIncomingURL(url)
                }
        }
    }
}
