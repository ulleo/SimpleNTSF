import Foundation

private final class TestLoginItem: LoginItem {
    private var current: LoginItemStatus = .notRegistered
    var slowStatus = false
    var status: LoginItemStatus {
        get {
            if slowStatus { Thread.sleep(forTimeInterval: 0.05) }
            return current
        }
        set { current = newValue }
    }
    var registrationError: Error?
    var onRegister: (() -> Void)?
    var registeredStatus: LoginItemStatus = .enabled
    func register() throws {
        if let error = registrationError {
            if registeredStatus == .requiresApproval { status = .requiresApproval }
            throw error
        }
        status = registeredStatus
        onRegister?()
    }
    func unregister() throws { status = .notRegistered }
}

@main
struct LoginTaskTests {
    static func main() throws {
        if CommandLine.arguments.count == 2 {
            let directory = URL(fileURLWithPath: CommandLine.arguments[1])
            let item = TestLoginItem()
            item.status = .enabled
            item.slowStatus = true
            let task = LoginTask(directory: directory, item: item, session: { "fourth" })
            let action = task.launch(arguments: ["--mount-at-login"], launchedByAgent: true) { _ in
                // Simulate process death as soon as the first operation has been sent.
                _exit(42)
            }
            precondition(action == .exit)
            return
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = TestLoginItem()
        var session = "first"
        func login() -> LoginTask {
            LoginTask(directory: directory, item: item, session: { session })
        }

        var runs = 0
        func startAgent() {
            let action = login().launch(arguments: ["--mount-at-login"], launchedByAgent: true) { _ in runs += 1 }
            precondition(action == .exit, "a login agent must return without opening a window")
        }
        precondition(!login().setting().isOn)
        startAgent()
        precondition(login().setEnabled(true).isOn)
        startAgent()
        precondition(login().setEnabled(true).isOn)
        startAgent()
        precondition(runs == 0, "registering and re-registering must not start a task")
        session = "second"
        startAgent()
        startAgent()
        precondition(runs == 1, "a new login must start exactly one task")
        print("PASS: automatic mounting defaults off and starts once on the next login")
        session = "third"
        let manual = login().launch(arguments: [], launchedByAgent: false) { _ in runs += 1 }
        precondition(manual == .openWindow && runs == 1, "opening umt must only show the window")
        let command = login().launch(arguments: ["--mount-at-login"], launchedByAgent: false) { _ in runs += 1 }
        precondition(command == .exit && runs == 1, "an argument alone must not impersonate login")
        _ = login().setting()
        startAgent()
        precondition(runs == 2, "manual launch and reading status must not consume a login")
        print("PASS: only the launch agent enters the one-shot background task")
        func restart() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = [directory.path]
            try process.run()
            return process
        }
        let processes = try (0..<4).map { _ in try restart() }
        processes.forEach { $0.waitUntilExit() }
        let retry = try restart()
        retry.waitUntilExit()
        precondition(processes.map(\.terminationStatus).sorted() == [0, 0, 0, 42] && retry.terminationStatus == 0,
                     "concurrent starts and restarting a crashed task must not replay the first operation")
        print("PASS: one run survives contention and process restart without replay")
        session = "fourth"
        precondition(!login().setEnabled(false).isOn && item.status == .notRegistered,
                     "turning off must remove the login item")
        session = "fifth"
        startAgent()
        precondition(runs == 2 && !login().setting().isOn)
        print("PASS: disabling prevents any task on the next login")
        item.registrationError = CocoaError(.fileReadCorruptFile)
        let failed = login().setEnabled(true)
        guard case .failure(let message) = failed.status else { fatalError("missing registration error") }
        precondition(!failed.isOn && message.contains("注册失败"))
        session = "sixth"
        item.status = .enabled
        startAgent()
        precondition(runs == 2 && !login().setting().isOn, "an unsuccessful registration must stay off")
        print("PASS: registration failure is visible and does not turn on automatic mounting")
        item.registrationError = nil
        item.status = .notRegistered
        item.registeredStatus = .requiresApproval
        let pending = login().setEnabled(true)
        precondition(pending.isOn && pending.status == .requiresApproval)
        session = "seventh"
        startAgent()
        precondition(runs == 2)
        item.status = .enabled
        precondition(login().setting().status == .normal)
        startAgent()
        precondition(runs == 2, "late approval cannot start a task in an already skipped session")
        session = "seventh-disabled"
        item.status = .requiresApproval
        precondition(login().setting().status == .disabledBySystem)
        item.status = .enabled
        startAgent()
        precondition(runs == 2, "a disabled login observed in the window cannot run after re-approval")
        session = "seventh-enabled"
        startAgent()
        precondition(runs == 3, "an enabled item can still start at the next login")
        item.status = .notRegistered
        precondition(login().setting().status == .disabledBySystem)
        print("PASS: pending approval is distinct from later revocation in System Settings")
        item.status = .notRegistered
        item.registrationError = CocoaError(.fileWriteNoPermission)
        let denied = login().setEnabled(true)
        precondition(denied.isOn && denied.status == .requiresApproval, "denied immediate launch must surface approval")
        item.registrationError = nil
        _ = login().setEnabled(false)
        item.registeredStatus = .notFound
        let missing = login().setEnabled(true)
        guard case .failure = missing.status else { fatalError("unable to find registered service") }
        precondition(!missing.isOn, "registration must be verified")
        print("PASS: registration follows the actual system status")
        item.registeredStatus = .enabled
        let completed = DispatchSemaphore(value: 0)
        let immediate = login()
        item.onRegister = {
            DispatchQueue.global().async {
                let action = immediate.launch(arguments: ["--mount-at-login"], launchedByAgent: true) { _ in
                    fatalError("registering must not start an operation")
                }
                precondition(action == .exit)
                completed.signal()
            }
            precondition(completed.wait(timeout: .now() + 2) == .success,
                         "an immediate registration launch must return without waiting for registration to finish")
        }
        precondition(login().setEnabled(true).isOn && runs == 3)
        item.onRegister = nil
        _ = login().setEnabled(false)
        print("PASS: starting during registration returns immediately without running the task")
        var loaded = false
        let template = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/com.local.simplentfs.login.plist")
        let plist = directory.appendingPathComponent("LaunchAgents/com.local.simplentfs.login.plist")
        let executable = directory.appendingPathComponent("My Apps/umt.app/Contents/MacOS/umt")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Bundle.main.executableURL!, to: executable)
        let legacy = LoginTask.loginItem(plist: plist, template: template, executable: executable) { path, arguments, _ in
            precondition(path == "/bin/launchctl")
            let domain = "gui/\(getuid())"
            let service = domain + "/com.local.simplentfs.login"
            switch arguments {
            case ["bootstrap", domain, plist.path]: loaded = true
            case ["bootout", service]: loaded = false
            case ["print", service]: return CommandResult(outcome: .exited(loaded ? 0 : 113))
            default: fatalError("unexpected launchctl arguments: \(arguments)")
            }
            return CommandResult(outcome: .exited(0))
        }
        // Never attempt a real registration, even if selection regresses.
        guard legacy is LegacyLoginItem else {
            print("FAIL: locally signed builds must use the user LaunchAgent")
            exit(1)
        }
        let signedTool = URL(fileURLWithPath: "/usr/bin/true")
        func signedItem() -> LoginItem {
            LoginTask.loginItem(plist: plist, template: template, executable: signedTool) { _, _, _ in
                fatalError("selection must not change the system")
            }
        }
        if #available(macOS 13.0, *) {
            precondition(!(signedItem() is LegacyLoginItem), "a signed installation uses the bundled agent")
        }
        let olderMac = LoginTask(directory: directory, item: legacy, session: { session })
        precondition(olderMac.setEnabled(true).isOn && loaded)
        precondition(signedItem() is LegacyLoginItem, "keep managing an existing user agent after upgrading")
        let properties = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as! [String: Any]
        precondition(properties["Program"] as? String == executable.path && properties["BundleProgram"] == nil)
        precondition(properties["RunAtLoad"] as? Bool == true && properties["KeepAlive"] == nil)
        let arguments = properties["ProgramArguments"] as! [String]
        let environment = properties["EnvironmentVariables"] as! [String: String]
        precondition(arguments == ["umt", "--mount-at-login"] && environment == ["UMT_LOGIN_AGENT": "1"])
        var previous = properties
        previous["Program"] = directory.appendingPathComponent("My Apps/SimpleNTFS.app/Contents/MacOS/SimpleNTFS").path
        previous["ProgramArguments"] = ["SimpleNTFS", "--mount-at-login"]
        previous["EnvironmentVariables"] = ["SIMPLENTFS_LOGIN_AGENT": "1"]
        func installPrevious(_ fields: [String: Any]) throws -> Data {
            let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
            try data.write(to: plist, options: .atomic)
            return data
        }
        var custom = previous
        custom["KeepAlive"] = true
        let original = try installPrevious(custom)
        guard case .failure = olderMac.setting().status else { fatalError("custom login item must be flagged") }
        let untouched = try Data(contentsOf: plist)
        precondition(untouched == original, "do not replace customized agents")
        _ = try installPrevious(previous)
        loaded = false
        precondition(olderMac.setting().status == .disabledBySystem && !loaded)
        let migrated = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as! NSDictionary
        precondition(migrated.isEqual(to: properties), "upgrade must point at umt and retain the one-shot arguments")
        loaded = true
        precondition(olderMac.setting().status == .normal)
        _ = olderMac.launch(arguments: Array(arguments.dropFirst()), launchedByAgent: true) { _ in runs += 1 }
        precondition(runs == 3, "upgrading must not replay this login")
        print("PASS: upgrade redirects the old agent without re-enabling it, replacing custom settings or replaying work")
        session = "eighth"
        let action = olderMac.launch(arguments: Array(arguments.dropFirst()),
                                     launchedByAgent: environment["UMT_LOGIN_AGENT"] == "1") { _ in runs += 1 }
        precondition(action == .exit && runs == 4)
        precondition(!olderMac.setEnabled(false).isOn && !loaded && !FileManager.default.fileExists(atPath: plist.path))
        print("PASS: locally signed builds use a one-shot user agent and unregister cleanly")
    }
}
