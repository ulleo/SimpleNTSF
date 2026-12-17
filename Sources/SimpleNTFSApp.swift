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
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appDelegate.login)
                .environmentObject(appDelegate.volumes)
                .environmentObject(appDelegate.permissions)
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

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    let login = LoginPreferences()
    let volumes = DiskManager()
    let permissions = PermissionSetup(helperSHA256: BundledHelper.sha256)

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let deferred = login.deferTerminationIfNeeded { sender.reply(toApplicationShouldTerminate: true) }
        return deferred ? .terminateLater : .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}
