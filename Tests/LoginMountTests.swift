import Foundation

private func waitUntil(_ ready: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    expect(ready(), "the simulated window should finish")
}

private let a = "AAAAAAAA-1234-1234-1234-123456789ABC"
private let b = "BBBBBBBB-1234-1234-1234-123456789ABC"
private let c = "CCCCCCCC-1234-1234-1234-123456789ABC"

private func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    if !value() {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

private func plist(_ fields: [String: Any]) -> CommandResult {
    let data = try! PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
    return CommandResult(outcome: .exited(0), stdout: data)
}

private final class Login: LoginItem {
    var status = LoginItemStatus.notRegistered
    func register() { status = .enabled }
    func unregister() { status = .notRegistered }

    let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".simplentfs-login-mount-" + UUID().uuidString)
    var config: URL { root.appendingPathComponent(Constants.configFileName) }
    var task: LoginTask { LoginTask(directory: root, item: self, session: { self.session }) }
    var session = "before"
    var time: TimeInterval = 0
    var details = [String: [String: Any]]()
    var commands = [[String]]()
    var reports = [LoginMountReport]()
    var onMount: ((String, String) -> CommandResult)?
    var afterSleep: (() -> Void)?
    var onInfo: ((String, TimeInterval) -> Void)?

    init() {
        expect(task.setEnabled(true).isOn, "enable simulated login")
        session = "next"
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func add(_ uuid: String, _ device: String, mountedAt path: String? = nil) {
        details[device] = ["DeviceIdentifier": device, "VolumeUUID": uuid,
                           "FilesystemType": "exfat", "Internal": false]
        details[device]?["MountPoint"] = path
    }

    func execute(_ executable: String, _ args: [String], _ timeout: TimeInterval) -> CommandResult {
        expect(time >= 5, "disk queries must wait for login")
        if executable == Constants.diskUtilPath {
            if args == ["list", "-plist"] { return plist(["AllDisks": details.keys.sorted()]) }
            guard args.count == 3, args.prefix(2) == ["info", "-plist"], let raw = details[args[2]] else {
                fatalError("expected a query by device, got \(args)")
            }
            onInfo?(args[2], timeout)
            return plist(raw)
        }
        expect(executable == "/usr/bin/sudo" && timeout == 15, "use the bounded mount command")
        let target = args.last!
        expect(FileManager.default.fileExists(atPath: target), "prepare the directory before mounting")
        commands.append(args)
        let device = String(args[args.count - 2].dropFirst(5))
        if let onMount = onMount { return onMount(device, target) }
        details[device]?["MountPoint"] = target + "/."
        return CommandResult(outcome: .exited(0))
    }

    func launch() {
        let action = task.launch(arguments: ["--mount-at-login"], launchedByAgent: true) { run in
            reports.append(run.mountVolumes(execute: execute, now: { self.time }, sleep: {
                self.time += $0
                self.afterSleep?()
            }, isExecutable: { $0 == "/sbin/mount" }))
        }
        expect(action == .exit, "the agent must exit without a window")
    }
}

@main
struct LoginMountTests {
    static func main() throws {
        let login = Login()
        let path = login.root.path
        try "\(a):\(path)/nested/A\n\(b):\(path)/B\n\(c):\(path)/C".write(
            to: login.config, atomically: true, encoding: .utf8)
        login.add(a, "disk20s1")
        login.add(b, "disk21s1", mountedAt: path + "/B/.")
        login.add(c, "disk22s1")
        login.launch()
        login.launch()
        expect(login.commands == [
            ["-n", "/sbin/mount", "-t", "exfat", "/dev/disk20s1", path + "/nested/A"],
            ["-n", "/sbin/mount", "-t", "exfat", "/dev/disk22s1", path + "/C"]
        ], "mount unmounted external volumes once, skipping equivalent actual paths")
        expect(login.reports.count == 1 && login.reports[0].issues.isEmpty, "same-session restart must not replay login")
        print("PASS: one login mounts only the configured external volumes needing it")

        let delayed = Login()
        let target = delayed.root.path
        try "\(a):\(target)/A\n\(b):\(target)/B".write(to: delayed.config, atomically: true, encoding: .utf8)
        delayed.add(a, "disk20s1")
        delayed.add(b, "disk21s1")
        delayed.onMount = { [unowned delayed] device, path in
            if device == "disk21s1" {
                expect(delayed.time >= 5.5, "B must wait for A to be verified")
                delayed.details[device]?["MountPoint"] = path
            }
            return CommandResult(outcome: .exited(0))
        }
        delayed.afterSleep = { [unowned delayed] in
            if delayed.time >= 5.5 { delayed.details["disk20s1"]?["MountPoint"] = target + "/A/." }
        }
        delayed.launch()
        let result = delayed.reports[0]
        expect(delayed.commands.count == 2 && result.issues.isEmpty &&
            result.operations.map(\.actual.uuid) == [a, b] && result.operations.allSatisfy { $0.operation.success },
            "only verified mounts count as successes, without command retries")
        print("PASS: driver latency delays the next volume and only state is polled")

        let mixed = Login()
        let d = "DDDDDDDD-1234-1234-1234-123456789ABC"
        let base = mixed.root.path
        try "\(a):\(base)/A\n\(b):\(base)/B\n\(c):\(base)/C\n\(d):\(base)/D".write(
            to: mixed.config, atomically: true, encoding: .utf8)
        mixed.add(a, "disk20s1")
        mixed.add(b, "disk21s1")
        mixed.add(c, "disk22s1")
        mixed.add(d, "disk23s1")
        mixed.onMount = { [unowned mixed] device, path in
            mixed.details[device]?["MountPoint"] = path
            switch device {
            case "disk20s1":
                return CommandResult(outcome: .timedOut, stderr: Data("mount diagnostic".utf8))
            case "disk21s1":
                mixed.details[device]?["MountPoint"] = "/Volumes/Elsewhere"
            case "disk22s1":
                mixed.details[device]?["VolumeUUID"] = UUID().uuidString
            default: break
            }
            return CommandResult(outcome: .exited(0))
        }
        mixed.onInfo = { [unowned mixed] device, timeout in
            if device == "disk21s1" && mixed.commands.count == 2 && mixed.time < 20 {
                expect(mixed.time + timeout <= 20, "the last query must stay inside the verification deadline")
            }
        }
        mixed.launch()
        let outcomes = mixed.reports[0].operations
        expect(mixed.commands.count == 4 && outcomes.map(\.actual.uuid) == [a, b, c, d] &&
            outcomes.map(\.operation.success) == [false, false, false, true],
            "keep operating after each failure and do not retry the command")
        expect(outcomes[0].operation.commandOutcome == .timedOut && outcomes[0].actual.currentMount == base + "/A",
            "a timeout may still result in a mounted volume")
        expect(outcomes[1].operation.commandSucceeded && outcomes[1].actual.currentMount == "/Volumes/Elsewhere" &&
            outcomes[1].actual.isStateConfirmed && mixed.time == 20, "a wrong path stays a verified failure after 15s")
        expect(!outcomes[2].actual.isStateConfirmed, "a replacement volume cannot verify the original mount")
        let problems = mixed.reports[0].issues
        expect(problems.map(\.uuid) == [a, b, c] &&
            ["挂载", "超时", "mount diagnostic", base + "/A"].allSatisfy(problems[0].message.contains) &&
            problems[1].message.contains("/Volumes/Elsewhere") && problems[2].message.contains("卷状态未确认"),
            "report each failure step independently with its verified state or explicit uncertainty")
        print("PASS: command timeout, wrong target and unknown state retain individual results before success")

        let unsafe = Login()
        let home = unsafe.root.path
        try "\(a):\(home)/Shared\n\(b):\(home)/Shared/.\n\(c):\(home)/NTFS\n\(d):\(home)/Unknown".write(
            to: unsafe.config, atomically: true, encoding: .utf8)
        unsafe.add(a, "disk20s1", mountedAt: "/Volumes/Preserved")
        unsafe.add(b, "disk21s1")
        unsafe.add(c, "disk22s1")
        unsafe.add(d, "disk23s1")
        unsafe.details["disk22s1"]?["FilesystemType"] = "ntfs"
        unsafe.details["disk23s1"]?["FilesystemType"] = "other_fs"
        unsafe.launch()
        let blocked = unsafe.reports[0].issues
        expect(unsafe.commands.isEmpty && blocked.count == 4 &&
            blocked.filter { $0.message.contains("冲突") }.count == 2 &&
            blocked.contains { $0.uuid == a && $0.message.contains("/Volumes/Preserved") } &&
            blocked.contains { $0.uuid == c && $0.message.contains("挂载程序") && $0.message.contains("未挂载") } &&
            blocked.contains { $0.uuid == d && $0.message.contains("不支持") } &&
            ["Shared", "NTFS", "Unknown"].allSatisfy { !FileManager.default.fileExists(atPath: home + "/" + $0) },
            "conflicts, missing executables and unsupported filesystems must not even create directories")
        print("PASS: initial conflicts and missing mount prerequisites preserve all target directories")

        let queued = Login()
        let queuePath = queued.root.path
        let e = "EEEEEEEE-1234-1234-1234-123456789ABC"
        let f = "FFFFFFFF-1234-1234-1234-123456789ABC"
        let g = "77777777-1234-1234-1234-123456789ABC"
        let h = "88888888-1234-1234-1234-123456789ABC"
        let i = "99999999-1234-1234-1234-123456789ABC"
        let first = [a, b, c, d, e, f, g, h, i]
        for (index, uuid) in first.enumerated() where uuid != e {
            queued.add(uuid, "disk\(20 + index)s1")
        }
        try first.map { "\($0):\(queuePath)/\($0)" }.joined(separator: "\n")
            .write(to: queued.config, atomically: true, encoding: .utf8)
        queued.onMount = { [unowned queued] device, path in
            queued.details[device]?["MountPoint"] = path
            if device == "disk20s1" {
                let new = [(a, a), (b, "Updated"), (d, d), (e, e), (f, "Shared"), (g, "Shared"), (h, "Full"), (i, i)]
                try! new.map { "\($0.0):\(queuePath)/\($0.1)" }.joined(separator: "\n")
                    .write(to: queued.config, atomically: true, encoding: .utf8)
                queued.details.removeValue(forKey: "disk23s1")
                queued.add(d, "disk32s1")
                queued.add(e, "disk24s1")
                queued.details["disk28s1"]?["Internal"] = true
                try! FileManager.default.createDirectory(atPath: queuePath + "/Full", withIntermediateDirectories: true)
                try! Data([1]).write(to: queued.root.appendingPathComponent("Full/keep"))
            }
            return CommandResult(outcome: .exited(0))
        }
        queued.launch()
        expect(queued.commands.map { Array($0.suffix(2)) } == [
            ["/dev/disk20s1", queuePath + "/" + a], ["/dev/disk21s1", queuePath + "/Updated"]
        ], "reread config and external origin, ignore deleted, late and replaced volumes")
        let issues = queued.reports[0].issues
        expect(issues.map(\.uuid) == [d, f, g, h] && issues[0].message.contains("设备") &&
            issues[1].message.contains("冲突") && issues[3].message.contains("非空"),
            "the queued volume's latest identity, conflicts and unsafe paths must be reported")
        print("PASS: each queued device must still match and use a freshly checked configuration")

        let later = Login()
        let laterPath = later.root.path
        try [a, b, c, d].map { "\($0):\(laterPath)/\($0)" }.joined(separator: "\n")
            .write(to: later.config, atomically: true, encoding: .utf8)
        later.add(a, "disk20s1")
        later.add(b, "disk21s1")
        later.add(c, "disk22s1")
        later.add(d, "disk23s1")
        later.onMount = { [unowned later] device, path in
            later.details[device]?["MountPoint"] = path
            if device == "disk21s1" {
                later.details["disk20s1"]?["MountPoint"] = "/Volumes/Moved"
                later.details["disk21s1"]?["Internal"] = nil
            }
            return CommandResult(outcome: .exited(0))
        }
        later.launch()
        let after = later.reports[0]
        expect(after.operations.count == 4 && after.operations.allSatisfy { $0.operation.success } &&
            after.operations[0].actual.currentMount == laterPath + "/" + a &&
            after.issues.map(\.uuid) == [a, b] && after.issues[0].message.contains("/Volumes/Moved") &&
            after.issues[1].message.contains("卷状态未确认"),
            "later changes and unknown state are separate issues and never replace original results")
        print("PASS: later query anomalies are separate and preserve verified operations")

        let manual = Login()
        let manualPath = manual.root.path
        try "\(a):\(manualPath)/A\n\(b):\(manualPath)/B".write(to: manual.config, atomically: true, encoding: .utf8)
        manual.add(a, "disk20s1")
        manual.add(b, "disk21s1", mountedAt: "/Volumes/Elsewhere")
        var unmounted = false
        let window = DiskManager(configURL: manual.config, queryDisk: { disk in
            var value = disk
            value.isMounted = disk.uuid == b && !unmounted
            value.currentMount = value.isMounted ? "/Volumes/Elsewhere" : ""
            return value
        }, executeOperation: { operation, disk in
            expect(operation == .unmount && disk.uuid == b, "only manual unmount of B may proceed")
            unmounted = true
            return (true, "ok")
        })
        var loaded = false
        window.loadConfig { loaded = true }
        waitUntil { loaded }
        manual.onMount = { [unowned manual] device, path in
            var busy: VolumeOperationResult?
            window.performOperation(uuid: a, operation: .mount) { busy = $0 }
            expect(busy?.commandMessage.contains("正在操作") == true, "manual request for A cannot queue")
            var done: VolumeOperationResult?
            window.performOperation(uuid: b, operation: .unmount) { done = $0 }
            waitUntil { done != nil }
            expect(done?.success == true, "the other volume must remain available to a manual request")
            manual.details["disk21s1"]?["MountPoint"] = nil
            manual.details[device]?["MountPoint"] = path
            return CommandResult(outcome: .exited(0))
        }
        manual.launch()
        expect(manual.commands.count == 1 && manual.reports[0].issues.isEmpty && unmounted,
            "the login queue must not undo a manual unmount")
        print("PASS: a manual window keeps control of B while login is mounting A")

        let stopped = Login()
        let stopPath = stopped.root.path
        try "\(a):\(stopPath)/A\n\(b):\(stopPath)/B".write(to: stopped.config, atomically: true, encoding: .utf8)
        stopped.add(a, "disk20s1")
        stopped.add(b, "disk21s1")
        let disabled = DispatchSemaphore(value: 0)
        stopped.onMount = { [unowned stopped] device, path in
            DispatchQueue.global().async {
                _ = stopped.task.setEnabled(false)
                disabled.signal()
            }
            waitUntil { !stopped.task.setting().isOn }
            stopped.details[device]?["MountPoint"] = path
            return CommandResult(outcome: .timedOut)
        }
        stopped.launch()
        expect(disabled.wait(timeout: .now() + 5) == .success && stopped.commands.count == 1 &&
            stopped.reports[0].issues.first?.message.contains(stopPath + "/A") == true,
            "after cancellation verify the current volume, retain the issue, and stop")
        print("PASS: disabling preserves an in-flight command failure and prevents the next command")

        let changed = Login()
        try "\(a):\(changed.root.path)/A".write(to: changed.config, atomically: true, encoding: .utf8)
        changed.add(a, "disk20s1")
        var reads = 0
        changed.onInfo = { [unowned changed] _, _ in
            reads += 1
            if reads == 2 { try! FileManager.default.removeItem(at: changed.config) }
        }
        changed.launch()
        expect(changed.commands.isEmpty && !FileManager.default.fileExists(atPath: changed.root.path + "/A"),
            "removing configuration while querying the queued device must prevent target creation and mounting")
        print("PASS: removing a configuration during preflight cannot leave a stale mount request")
    }
}
