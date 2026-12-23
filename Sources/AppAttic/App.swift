import AppKit
import SwiftUI

@main
struct AppAtticApp: App {
    @StateObject private var vm = ScannerViewModel()

    var body: some Scene {
        WindowGroup("AppAttic") {
            ContentView(vm: vm)
                .frame(minWidth: 900, minHeight: 520)
        }
        .defaultSize(width: 1180, height: 720)
        .commands {
            SidebarCommands()
        }
        Settings {
            SettingsView(vm: vm)
        }
    }
}

/// Open the Settings window through its app-menu item, the one path that
/// works from macOS 13 (no `openSettings`) through current releases (where
/// the `showSettingsWindow:` action is refused).
func openSettingsWindow() {
    // The menu is built after the first window appears.
    DispatchQueue.main.async {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu,
              let index = appMenu.items.firstIndex(where: { $0.keyEquivalent == "," })
        else {
            FileHandle.standardError.write(Data("appattic: no Settings… menu item to open\n".utf8))
            return
        }
        appMenu.performActionForItem(at: index)
    }
}
