import SwiftUI

@main
enum UMTMain {
    @MainActor
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let opensWindow = LoginTask.opensWindow(arguments: arguments)
        let environment = ProcessInfo.processInfo.environment
        let loginAgent = environment["UMT_LOGIN_AGENT"] ?? environment["SIMPLENTFS_LOGIN_AGENT"]
        let launchedByAgent = getppid() == 1 && loginAgent == "1"
        guard opensWindow || launchedByAgent else { return }
        do {
            try ConfigurationUpgrade.prepare(in: FileManager.default.homeDirectoryForCurrentUser)
        } catch {
            NSLog("无法准备 umt 配置：%@", error.localizedDescription)
            if opensWindow {
                let alert = NSAlert()
                alert.messageText = "无法准备 umt 配置"
                alert.informativeText = "请先退出旧版，等待登录任务完成，并检查 ~/.SimpleNTFS 和 ~/.umt。\n" + error.localizedDescription
                alert.runModal()
            }
            return
        }
        // Enter AppKit on the original main thread before the first suspension.
        if opensWindow {
            UMTApp.main()
            return
        }
        _ = await LoginTask.system.launch(
            arguments: arguments,
            launchedByAgent: launchedByAgent,
            notifications: SystemLoginNotifications()
        ) { run in
            run.mountVolumes()
        }
    }
}

struct UMTApp: App {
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
                Button("退出 umt") {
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
