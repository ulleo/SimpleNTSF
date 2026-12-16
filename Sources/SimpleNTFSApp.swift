import SwiftUI

@main
enum SimpleNTFSMain {
    @MainActor
    static func main() {
        let action = LoginTask.system.launch(
            arguments: Array(CommandLine.arguments.dropFirst()),
            launchedByAgent: getppid() == 1 && ProcessInfo.processInfo.environment["SIMPLENTFS_LOGIN_AGENT"] == "1"
        ) { _ in
            // The login task runs to completion here, before creating any SwiftUI scenes.
        }
        if action == .openWindow { SimpleNTFSApp.main() }
    }
}

struct SimpleNTFSApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var login = LoginPreferences()
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(login)
                .frame(minWidth: 900, minHeight: 500)
        }
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("退出 SimpleNTFS") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
            }
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}
