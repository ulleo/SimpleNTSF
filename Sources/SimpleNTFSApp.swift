import SwiftUI

@main
enum SimpleNTFSMain {
    @MainActor
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        // Enter AppKit on the original main thread before the first suspension.
        if LoginTask.opensWindow(arguments: arguments) {
            SimpleNTFSApp.main()
            return
        }
        _ = await LoginTask.system.launch(
            arguments: arguments,
            launchedByAgent: getppid() == 1 && ProcessInfo.processInfo.environment["SIMPLENTFS_LOGIN_AGENT"] == "1",
            notifications: SystemLoginNotifications()
        ) { run in
            run.mountVolumes()
        }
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
