import SwiftUI

@main
struct AppAtticApp: App {
    var body: some Scene {
        WindowGroup("AppAttic") {
            ContentView()
                .frame(minWidth: 900, minHeight: 520)
        }
        .defaultSize(width: 1180, height: 720)
        .commands {
            SidebarCommands()
        }
    }
}
