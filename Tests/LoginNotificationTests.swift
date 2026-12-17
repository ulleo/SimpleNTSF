import Foundation
import UserNotifications

private let a = "AAAAAAAA-1234-1234-1234-123456789ABC"
private let b = "BBBBBBBB-1234-1234-1234-123456789ABC"
private let c = "CCCCCCCC-1234-1234-1234-123456789ABC"

private final class Notifications: LoginNotifications {
    var status = UNAuthorizationStatus.authorized
    var requests = 0
    func requestAuthorization() async throws -> Bool {
        requests += 1
        status = .denied
        return false
    }
    var messages = [String]()
    var onSubmit: (@MainActor () async throws -> Void)?
    func submit(_ message: String) async throws {
        messages.append(message)
        try await onSubmit?()
    }
}

private final class Login: LoginItem {
    let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".umt-notify-" + UUID().uuidString)
    var session = "initial"
    var status = LoginItemStatus.notRegistered
    var rejectRegistration = false
    func register() throws {
        if rejectRegistration { throw CocoaError(.fileWriteNoPermission) }
        status = .enabled
    }
    var onUnregister: (() -> Void)?
    func unregister() {
        onUnregister?()
        status = .notRegistered
    }
    var task: LoginTask { LoginTask(directory: root, item: self, session: { self.session }) }
    let notifications = Notifications()
    var commands = [String]()
    var mounted = [String: String]()
    var failures = Set<String>()
    var onScan: (() -> Void)?

    deinit { try? FileManager.default.removeItem(at: root) }

    func configure(_ entries: [String]) throws {
        let config = root.appendingPathComponent(Constants.configFileName)
        try entries.joined(separator: "\n").write(to: config, atomically: true, encoding: .utf8)
    }

    func execute(_ path: String, _ args: [String], _ timeout: TimeInterval) -> CommandResult {
        if path == Constants.diskUtilPath {
            let output: [String: Any]
            if args == ["list", "-plist"] {
                onScan?()
                output = ["AllDisks": ["disk20s1", "disk21s1"]]
            } else {
                precondition(args.prefix(2) == ["info", "-plist"])
                let device = args[2]
                var fields: [String: Any] = ["DeviceIdentifier": device, "VolumeUUID": device == "disk20s1" ? a : b,
                                             "FilesystemType": "exfat", "Internal": false]
                fields["MountPoint"] = mounted[device]
                output = fields
            }
            let data = try! PropertyListSerialization.data(fromPropertyList: output, format: .xml, options: 0)
            return CommandResult(outcome: .exited(0), stdout: data)
        }
        precondition(path == "/usr/bin/sudo" && timeout == 45 && args.count == 9)
        let device = args[6]
        precondition(args.prefix(5) == ["-n", "-k", "--", MountPolicy.executable, "mount"] &&
                     args[5] == (device == "disk20s1" ? a : b) && args[7] == "exFAT")
        commands.append(device)
        if failures.contains(device) { return CommandResult(outcome: .timedOut) }
        mounted[device] = args.last
        return CommandResult(outcome: .exited(0))
    }

    func start(_ session: String) async {
        self.session = session
        var time: TimeInterval = 0
        let action = await task.launch(arguments: ["--mount-at-login"], launchedByAgent: true,
                                       notifications: notifications) { run in
            run.mountVolumes(execute: self.execute, now: { time }, sleep: { time += $0 }, isExecutable: { _ in true })
        }
        precondition(action == .exit)
    }
}

@main
struct LoginNotificationTests {
    @MainActor
    static func main() async throws {
        let login = Login()
        precondition(login.task.setEnabled(true).isOn)
        let home = login.root.path
        try login.configure(["\(a):\(home)/A", "\(b):\(home)/B", "\(c):invalid"])
        login.failures.insert("disk20s1")
        await login.start("next")
        await login.start("next")
        let messages = login.notifications.messages
        precondition(login.commands == ["disk20s1", "disk21s1"] && messages.count == 1)
        precondition([a, "挂载", "超时", "未挂载", c, "目标挂载点无效", "手动"].allSatisfy(messages[0].contains)
                     && !messages[0].contains(b), "one actionable failure summary must exclude successful volumes")
        print("PASS: a mixed login sends just one notification with the affected volumes, steps, states and advice")

        let quiet = Login()
        precondition(quiet.task.setEnabled(true).isOn)
        await quiet.start("unconfigured")
        try quiet.configure(["\(a):\(quiet.root.path)/A", "\(c):\(quiet.root.path)/Offline"])
        await quiet.start("success")
        await quiet.start("already mounted")
        precondition(quiet.commands == ["disk20s1"] && quiet.notifications.messages.isEmpty)
        print("PASS: no configuration, successful mounts and normal skips remain silent")

        let denied = Login()
        precondition(denied.task.setEnabled(true).isOn)
        denied.notifications.status = .denied
        try denied.configure(["\(a):invalid"])
        await denied.start("denied")
        precondition(denied.notifications.messages.isEmpty, "denial must skip notification submission")
        print("PASS: a denied notification is never submitted")

        let first = LoginPreferences(task: { denied.task }, notifications: denied.notifications)
        guard let notice = first.openWindow() else { fatalError("a denied summary must survive until manual launch") }
        precondition(notice.message.contains(a) && notice.message.contains("目标挂载点无效"))
        precondition(first.openWindow() == nil, "a second window must not present the same notice")
        first.didPresent(notice)
        let reopened = LoginPreferences(task: { denied.task }, notifications: denied.notifications)
        precondition(reopened.openWindow() == nil, "another manual launch must not repeat a displayed failure")
        let accepted = LoginPreferences(task: { login.task }, notifications: login.notifications)
        precondition(accepted.openWindow() == nil, "an accepted notification must not be repeated at manual launch")
        print("PASS: only the first manual window presents an undelivered summary, exactly once")

        let optIn = Login()
        optIn.notifications.status = .notDetermined
        let settings = LoginPreferences(task: { optIn.task }, notifications: optIn.notifications)
        func updated() async throws {
            for _ in 0..<500 where settings.updating { try await Task.sleep(nanoseconds: 10_000_000) }
            precondition(!settings.updating)
        }
        settings.refresh()
        try await updated()
        precondition(optIn.notifications.requests == 0, "opening a window must not ask for permission")
        optIn.rejectRegistration = true
        settings.setEnabled(true)
        try await updated()
        precondition(!settings.setting.isOn && optIn.notifications.requests == 0)
        optIn.rejectRegistration = false
        settings.setEnabled(true)
        precondition(settings.explainingNotifications, "show the purpose before requesting permission")
        try await updated()
        precondition(!settings.explainingNotifications)
        precondition(settings.setting.isOn && optIn.notifications.requests == 1)
        precondition(settings.notificationWarning?.contains("无法收到") == true, "show denial next to the switch")
        settings.setEnabled(false)
        try await updated()
        precondition(settings.notificationWarning == nil)
        settings.setEnabled(true)
        try await updated()
        precondition(optIn.notifications.requests == 1 && settings.notificationWarning != nil)
        optIn.notifications.status = .authorized
        settings.refresh()
        try await updated()
        precondition(settings.notificationWarning == nil)
        optIn.notifications.status = .notDetermined
        settings.refresh()
        try await updated()
        try optIn.configure(["\(a):invalid"])
        await optIn.start("undecided")
        precondition(optIn.notifications.requests == 1 && optIn.notifications.messages.isEmpty,
                     "reactivation and a login issue cannot trigger the system prompt")
        print("PASS: only enabling explicitly can prompt for notification access and denial remains visible")

        let later = Login()
        precondition(later.task.setEnabled(true).isOn)
        let original = later.root.path + "/A"
        let moved = later.root.path + "/Moved"
        try later.configure(["\(a):\(original)", "\(b):\(later.root.path)/B"])
        later.onScan = { [unowned later] in
            if later.commands == ["disk20s1"] { later.mounted["disk20s1"] = moved }
        }
        await later.start("state changed")
        precondition(later.notifications.messages.count == 1)
        let summary = later.notifications.messages[0]
        precondition([a, original, "后续查询", moved].allSatisfy(summary.contains)
                     && !summary.contains(b), "a later observation cannot erase the verified operation")
        print("PASS: later changes include the prior successful verification and the new observation")

        let latest = Login()
        precondition(latest.task.setEnabled(true).isOn)
        latest.notifications.status = .denied
        try latest.configure(["\(c):invalid"])
        await latest.start("failure 1")
        let oldWindow = LoginPreferences(task: { latest.task }, notifications: latest.notifications)
        guard let old = oldWindow.openWindow() else { fatalError("undelivered notice missing") }
        latest.notifications.status = .authorized
        latest.notifications.onSubmit = { throw CocoaError(.featureUnsupported) }
        try latest.configure(["\(b):invalid"])
        await latest.start("failure 2")
        oldWindow.didPresent(old)
        try latest.configure([])
        await latest.start("quiet")
        latest.notifications.onSubmit = nil
        try latest.configure(["\(a):invalid"])
        await latest.start("accepted")
        let newWindow = LoginPreferences(task: { latest.task }, notifications: latest.notifications)
        guard let new = newWindow.openWindow() else { fatalError("a background launch consumed the failure") }
        precondition(new.message.contains(b) && !new.message.contains(a) && !new.message.contains(c))
        newWindow.didPresent(new)
        print("PASS: a failed submission replaces the old summary and survives later background launches")

        let delayed = Login()
        precondition(delayed.task.setEnabled(true).isOn)
        delayed.failures.insert("disk20s1")
        try delayed.configure(["\(a):\(delayed.root.path)/A"])
        let window = LoginPreferences(task: { delayed.task }, notifications: delayed.notifications)
        var responded = false
        var terminationReplies = 0
        delayed.onUnregister = { [unowned window] in
            DispatchQueue.main.sync {
                let message = window.openWindow()?.message
                precondition(message?.contains(a) == true && message?.contains("超时") == true,
                             "the failed notification must be saved before unregister can kill the agent")
            }
        }
        delayed.notifications.onSubmit = { [unowned delayed, unowned window] in
            window.setEnabled(false)
            let deferred = window.deferTerminationIfNeeded {
                precondition(delayed.status == .notRegistered, "quit must wait for login item removal")
                terminationReplies += 1
            }
            precondition(deferred && terminationReplies == 0, "immediate quit must be deferred during disable")
            for _ in 0..<500 where delayed.task.setting().isOn { try await Task.sleep(nanoseconds: 10_000_000) }
            precondition(!delayed.task.setting().isOn && delayed.status == .enabled && window.updating,
                         "disabling must publish cancellation but await the notification response")
            responded = true
            throw CocoaError(.featureUnsupported)
        }
        await delayed.start("delayed response")
        precondition(responded, "login must wait for a submission callback on the main queue")
        for _ in 0..<500 where window.updating { try await Task.sleep(nanoseconds: 10_000_000) }
        precondition(!window.updating && delayed.status == .notRegistered && terminationReplies == 1)
        precondition(!window.deferTerminationIfNeeded { fatalError("no pending disable") })
        await delayed.start("disabled")
        precondition(delayed.commands == ["disk20s1"] && delayed.notifications.messages.count == 1)
        print("PASS: disabling waits for notification failure and persistence before unregister or exit")
    }
}
