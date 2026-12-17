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

private func helper(_ action: String, _ uuid: String, _ device: String, _ target: String, format: String = "exFAT",
                    source: String? = nil) -> [String] {
    ["-n", "-k", "--", MountPolicy.executable, action, uuid, device, format, target] + (source.map { [$0] } ?? [])
}

private func sudoListing(_ command: [String], options: String = "!noexec, !setenv, !authenticate") -> Data {
    let listing = """
        Sudoers entry: /private/etc/sudoers.d/umt
            RunAsUsers: root
            Options: \(options)
            Commands:
        \t\(MountPolicy.executable)
            Matched: \(command.joined(separator: " "))

        """
    return Data(listing.utf8)
}

private final class Login: LoginItem {
    var status = LoginItemStatus.notRegistered
    func register() { status = .enabled }
    func unregister() { status = .notRegistered }

    let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".umt-login-mount-" + UUID().uuidString)
    var config: URL { root.appendingPathComponent(Constants.configFileName) }
    var task: LoginTask { LoginTask(directory: root, item: self, session: { self.session }) }
    var session = "before"
    var time: TimeInterval = 0
    var details = [String: [String: Any]]()
    var list: [String: Any]?
    var apfsContainers = [[String: Any]]()
    var timedOutDevice: String?
    var listTimedOut = false
    var infoRequests = [String]()
    var commands = [[String]]()
    var checks = [[String]]()
    var mountChecks = [[String]]()
    var mountCheckReply: CommandResult?
    var executables = ["/sbin/mount_exfat"]
    var onUnmount: ((String) -> CommandResult)?
    var onCheck: (() -> CommandResult)?
    var reports = [LoginMountReport]()
    var onMount: ((String, String) -> CommandResult)?
    var afterSleep: (() -> Void)?
    var failInfo = false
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

    func addAPFS(_ uuid: String, container: String, store: String) {
        let device = container + "s1"
        details[device] = ["DeviceIdentifier": device, "VolumeUUID": uuid, "FilesystemType": "apfs",
                           "APFSContainerReference": container]
        details[store] = ["DeviceIdentifier": store, "Internal": false, "APFSContainerReference": container]
        details[container] = ["DeviceIdentifier": container, "Whole": true, "VirtualOrPhysical": "Virtual"]
        apfsContainers.append(["ContainerReference": container, "PhysicalStores": [["DeviceIdentifier": store]],
            "Volumes": [["DeviceIdentifier": device, "APFSVolumeUUID": uuid.lowercased()]]])
    }

    func execute(_ executable: String, _ args: [String], _ timeout: TimeInterval) -> CommandResult {
        expect(time >= 5, "disk queries must wait for login")
        if executable == Constants.diskUtilPath {
            if args == ["list", "-plist"] {
                if listTimedOut { return CommandResult(outcome: .timedOut) }
                return plist(list ?? ["AllDisks": details.keys.sorted()])
            }
            if args == ["apfs", "list", "-plist"] { return plist(["Containers": apfsContainers]) }
            guard args.count == 3, args.prefix(2) == ["info", "-plist"], let raw = details[args[2]] else {
                fatalError("expected a query by device, got \(args)")
            }
            infoRequests.append(args[2])
            if failInfo || timedOutDevice == args[2] { return CommandResult(outcome: .timedOut) }
            onInfo?(args[2], timeout)
            return plist(raw)
        }
        if args.prefix(3) == ["-n", "-k", "-ll"] {
            expect(executable == "/usr/bin/sudo" && timeout == 15 && args.count == 10 &&
                args[3...5] == ["--", MountPolicy.executable, "mount"] &&
                checks.last?.suffix(4) == args.suffix(4) &&
                checks.last?.last?.utf8.elementsEqual(args[9].utf8) == true,
                "after the helper check query sudo for the exact mount command")
            mountChecks.append(args)
            return mountCheckReply ?? CommandResult(outcome: .exited(0), stdout: sudoListing(Array(args.dropFirst(4))))
        }
        expect(executable == "/usr/bin/sudo" && timeout == 45 && args.count >= 9 &&
            args.count == (args[4] == "remount-unmount" ? 10 : 9) &&
            args.prefix(4) == ["-n", "-k", "--", MountPolicy.executable], "only the restricted helper may run via sudo")
        let device = args[6], target = args[8]
        expect(details[device]?["VolumeUUID"] as? String == args[5] &&
            (details[device]?["FilesystemType"] as? String)?.lowercased() == args[7].lowercased(),
            "helper requests must identify the selected volume, device and filesystem")
        if args[4] == "check" {
            checks.append(args)
            return onCheck?() ?? CommandResult(outcome: .exited(0))
        }
        expect(FileManager.default.fileExists(atPath: target), "prepare the directory before mounting or unmounting")
        commands.append(args)
        if args[4] == "remount-unmount" {
            expect(checks.last == helper("check", args[5], device, target, format: args[7]) &&
                mountChecks.last?.suffix(4) == args[5...8] &&
                (details[device]?["MountPoint"] as? String)?.utf8.elementsEqual(args[9].utf8) == true,
                "a remount must check the same volume and target and pass its original mount point before unmounting")
            if let onUnmount = onUnmount { return onUnmount(device) }
            details[device]?["MountPoint"] = nil
            return CommandResult(outcome: .exited(0))
        }
        expect(args[4] == "mount", "no ordinary unmount or other helper operation is allowed at login")
        if let onMount = onMount { return onMount(device, target) }
        details[device]?["MountPoint"] = target + "/."
        return CommandResult(outcome: .exited(0))
    }

    // Kelvin sign and ASCII K compare equal, but file URLs retain their distinct bytes.
    var remountPath: String { root.path + "/External: Test \u{212A} " }
    var originalPath: String { root.path + "/Original" }

    func rewriteTargetSpelling() throws {
        let original = try MountPoint.normalize(remountPath)
        let rewritten = try MountPoint.normalize(remountPath.decomposedStringWithCanonicalMapping)
        expect(original == rewritten && !original.utf8.elementsEqual(rewritten.utf8),
            "the two equivalent target names must differ in their exact UTF-8 spelling")
        try "\(a):\(rewritten)".write(to: config, atomically: true, encoding: .utf8)
    }

    static func forRemount() throws -> Login {
        let login = Login()
        try "\(a):\(login.remountPath)".write(to: login.config, atomically: true, encoding: .utf8)
        login.add(a, "disk20s1", mountedAt: login.originalPath)
        return login
    }

    func launch() {
        let action = task.launch(arguments: ["--mount-at-login"], launchedByAgent: true) { run in
            reports.append(run.mountVolumes(execute: execute, now: { self.time }, sleep: {
                self.time += $0
                self.afterSleep?()
            }, isExecutable: { self.executables.contains($0) }))
        }
        expect(action == .exit, "the agent must exit without a window")
    }
}

@main
struct LoginMountTests {
    static func main() throws {
        try reportNTFSWriteFailure()
        try verifyNTFSWriteAccess()
        try rejectLateConfirmation()
        let login = Login()
        let path = login.root.path
        try "\(a):\(path)/nested/A\n\(b):\(path)/B\n\(c):\(path)/C".write(
            to: login.config, atomically: true, encoding: .utf8)
        login.add(a, "disk20s1")
        login.add(b, "disk21s1", mountedAt: path + "/B/.")
        login.add(c, "disk22s1")
        login.launch()
        login.launch()
        expect(login.checks.isEmpty && login.commands == [
            helper("mount", a, "disk20s1", path + "/nested/A"),
            helper("mount", c, "disk22s1", path + "/C")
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
                mixed.details[device]?["MountPoint"] = base + "/Elsewhere"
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
        expect(outcomes[1].operation.commandSucceeded && outcomes[1].actual.currentMount == base + "/Elsewhere" &&
            outcomes[1].actual.isStateConfirmed && mixed.time == 20, "a wrong path stays a verified failure after 15s")
        expect(!outcomes[2].actual.isStateConfirmed, "a replacement volume cannot verify the original mount")
        let problems = mixed.reports[0].issues
        expect(problems.map(\.uuid) == [a, b, c] &&
            ["挂载", "超时", "mount diagnostic", base + "/A"].allSatisfy(problems[0].message.contains) &&
            problems[1].message.contains(base + "/Elsewhere") && problems[2].message.contains("卷状态未确认"),
            "report each failure step independently with its verified state or explicit uncertainty")
        print("PASS: command timeout, wrong target and unknown state retain individual results before success")

        let running = Login()
        let destination = running.root.path + "/A"
        try "\(a):\(destination)".write(to: running.config, atomically: true, encoding: .utf8)
        running.add(a, "disk20s1")
        running.onMount = { [unowned running] device, path in
            running.infoRequests.removeAll()
            running.details[device]?["MountPoint"] = path
            return CommandResult(outcome: .timedOut, processExited: false)
        }
        running.launch()
        let unfinished = running.reports[0]
        expect(running.commands == [helper("mount", a, "disk20s1", destination)] && running.infoRequests.isEmpty &&
            unfinished.operations.count == 1 && unfinished.operations[0].mountOutcome == .timedOut &&
            !unfinished.operations[0].operation.processExited && !unfinished.operations[0].actual.isStateConfirmed &&
            unfinished.issues.count == 1 &&
            unfinished.issues[0].message.contains("卷状态未确认"),
            "do not query the volume while the timed-out mount process may still be running")
        print("PASS: an unfinished mount leaves volume state unconfirmed without a query")

        let unsafe = Login()
        let home = unsafe.root.path
        try "\(a):\(home)/Shared\n\(b):\(home)/Shared/.\n\(c):\(home)/NTFS\n\(d):\(home)/Unknown".write(
            to: unsafe.config, atomically: true, encoding: .utf8)
        unsafe.add(a, "disk20s1", mountedAt: home + "/Preserved")
        unsafe.add(b, "disk21s1")
        unsafe.add(c, "disk22s1")
        unsafe.add(d, "disk23s1")
        unsafe.details["disk22s1"]?["FilesystemType"] = "ntfs"
        unsafe.details["disk23s1"]?["FilesystemType"] = "other_fs"
        unsafe.launch()
        let blocked = unsafe.reports[0].issues
        expect(unsafe.commands.isEmpty && blocked.count == 4 &&
            blocked.filter { $0.message.contains("冲突") }.count == 2 &&
            blocked.contains { $0.uuid == a && $0.message.contains(home + "/Preserved") } &&
            blocked.contains { $0.uuid == c && $0.message.contains("NTFS") && $0.message.contains("未挂载") } &&
            blocked.contains { $0.uuid == d && $0.message.contains("不支持") } &&
            ["Shared", "NTFS", "Unknown"].allSatisfy { !FileManager.default.fileExists(atPath: home + "/" + $0) },
            "conflicts, missing drivers and unsupported filesystems must not even create directories")
        print("PASS: initial conflicts and unsupported mounts preserve all target directories")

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
        expect(queued.commands == [
            helper("mount", a, "disk20s1", queuePath + "/" + a), helper("mount", b, "disk21s1", queuePath + "/Updated")
        ], "reread config and external origin, ignore deleted, late and replaced volumes")
        let issues = queued.reports[0].issues
        expect(issues.map(\.uuid) == [d, f, g, h] && issues[0].message.contains("设备") &&
            issues[1].message.contains("冲突") && issues[3].message.contains("非空"),
            "the queued volume's latest identity, conflicts and unsafe paths must be reported")
        print("PASS: each queued device must still match and use a freshly checked configuration")

        let broken = try Login.forRemount()
        try FileManager.default.createSymbolicLink(atPath: broken.root.path + "/alias", withDestinationPath: "missing")
        try "\(a):invalid\n\(a.lowercased()):\(broken.root.path)/alias\n\(a):\(broken.remountPath)".write(
            to: broken.config, atomically: true, encoding: .utf8)
        broken.launch()
        expect(broken.commands.isEmpty && broken.checks.isEmpty && broken.reports[0].issues.map(\.uuid) == [a] &&
            broken.reports[0].issues[0].message.contains("符号链接"),
            "a dangling link selected by the existing configuration rules cannot redirect login to a later target")
        print("PASS: login preserves the first valid configuration even if its symlink fails automatic checks")

        let incomplete = try Login.forRemount()
        try "\(a):\(incomplete.remountPath)\n\(b):\(incomplete.root.path)/B".write(
            to: incomplete.config, atomically: true, encoding: .utf8)
        incomplete.list = ["AllDisksAndPartitions": [
            ["DeviceIdentifier": "disk20s1", "VolumeUUID": a], ["VolumeUUID": a.lowercased()],
            ["DeviceIdentifier": "disk21s1", "VolumeUUID": b]
        ]]
        incomplete.add(b, "disk21s1")
        incomplete.launch()
        expect(incomplete.commands == [helper("mount", b, "disk21s1", incomplete.root.path + "/B")] &&
            incomplete.reports[0].issues.map(\.uuid) == [a] &&
            incomplete.reports[0].issues[0].message.contains("卷状态未确认"),
            "a record with no device identifier must block a known copy of its UUID, leaving B available")
        print("PASS: incomplete duplicate identity protects the matching volume without blocking unrelated volumes")

        try protectAPFSClones()
        try protectContradictoryUUIDs()
        try protectClonesWithIncompleteAPFSStorage()

        let partial = Login()
        let partialPath = partial.root.path
        let entries = [a, b, c, d, e].map { "\($0):\(partialPath)/\($0)" } + ["\(e.lowercased()):\(partialPath)/Duplicate"]
        try entries.joined(separator: "\n").write(to: partial.config, atomically: true, encoding: .utf8)
        partial.add(a, "disk20s1")
        partial.details["disk20s1"]?["Internal"] = true
        partial.add(b, "disk21s1")
        partial.details["disk21s1"]?["Internal"] = nil
        partial.add(c, "disk22s1")
        partial.details["disk22s1"]?["FilesystemType"] = nil
        partial.add(d, "disk23s1")
        partial.add(d, "disk24s1")
        partial.add(e, "disk25s1")
        partial.details["disk25s1"]?["FilesystemType"] = nil
        partial.afterSleep = { [unowned partial] in
            if partial.time > 5 { partial.details["disk25s1"]?["FilesystemType"] = "exfat" }
        }
        partial.launch()
        let problemsByVolume = partial.reports[0].issues
        expect(partial.commands == [helper("mount", e, "disk25s1", partialPath + "/" + e)] &&
            problemsByVolume.count == 3 &&
            problemsByVolume.contains { $0.uuid == b && $0.message.contains("外置") } &&
            problemsByVolume.contains { $0.uuid == c && $0.message.contains("文件系统") } &&
            problemsByVolume.contains { $0.uuid == d && $0.message.contains("UUID 冲突") },
            "skip internal A silently, report unknown origin, missing filesystem and duplicate UUID, mount only ready E")
        print("PASS: ambiguous volumes stay untouched while a slow external volume uses its first valid target")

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
                later.details["disk20s1"]?["MountPoint"] = laterPath + "/Moved"
                later.details["disk21s1"]?["Internal"] = nil
            }
            if device == "disk22s1" { later.details["disk20s1"]?["FilesystemType"] = "ntfs" }
            return CommandResult(outcome: .exited(0))
        }
        later.onInfo = { [unowned later] device, _ in
            // C's first verification succeeds. Its next query, during D's preflight, times out.
            if device == "disk22s1" && later.commands.count == 3 { later.timedOutDevice = device }
        }
        later.launch()
        let after = later.reports[0]
        expect(after.operations.count == 4 && after.operations.allSatisfy { $0.operation.success } &&
            after.operations[0].actual.currentMount == laterPath + "/" + a &&
            after.issues.map(\.uuid) == [a, b, a, c] && after.issues[0].message.contains(laterPath + "/Moved") &&
            after.issues.dropFirst().allSatisfy { $0.message.contains("卷状态未确认") },
            "later changes and unknown state are separate issues and never replace original results")
        print("PASS: later query anomalies are separate and preserve verified operations")

        let manual = Login()
        let manualPath = manual.root.path
        try "\(a):\(manualPath)/A\n\(b):\(manualPath)/B".write(to: manual.config, atomically: true, encoding: .utf8)
        manual.add(a, "disk20s1")
        manual.add(b, "disk21s1", mountedAt: manualPath + "/Elsewhere")
        var unmounted = false
        let window = DiskManager(configURL: manual.config, queryDisk: { disk in
            var value = disk
            value.isMounted = disk.uuid == b && !unmounted
            value.currentMount = value.isMounted ? manualPath + "/Elsewhere" : ""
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

        try requireExactMountAuthorization()
        try preserveMountUnlessAuthorized()
        try requireSilentCheck()
        try recheckAfterAuthorization()
        try replaceWhileReadingAnotherVolume()
        try remountOnlySelectedVolume()
        try loginWithThreeConfiguredVolumes()
        try stopAfterFailedUnmount()
        try stopAfterUnconfirmedUnmount()
        try stopAfterHelperQueryTimeout()
        try reportBothSteps()
        try finishInFlightRemount()
        try avoidStaleMountAfterUnmount()
    }

    private static func requireExactMountAuthorization() throws {
        for failure in ["denied", "listing needs password", "password required", "malformed", "wrong target"] {
            let login = try Login.forRemount()
            let check = ["-n", "-k", "-ll", "--", MountPolicy.executable, "mount", a, "disk20s1", "exFAT", login.remountPath]
            switch failure {
            case "denied":
                let command = check.dropFirst(4).joined(separator: " ")
                let denial = "Sorry, user alice is not allowed to execute '\(command)' as root on test."
                login.mountCheckReply = CommandResult(outcome: .exited(1), stderr: Data(denial.utf8))
            case "listing needs password":
                login.mountCheckReply = CommandResult(outcome: .exited(1), stderr: Data("sudo: a password is required\n".utf8))
            case "password required":
                let listing = sudoListing(Array(check.dropFirst(4)), options: "!noexec, !setenv, authenticate")
                login.mountCheckReply = CommandResult(outcome: .exited(0), stdout: listing)
            case "wrong target":
                let alternate = login.remountPath.decomposedStringWithCanonicalMapping
                login.mountCheckReply = CommandResult(outcome: .exited(0), stdout: sudoListing(Array(check[4...8]) + [alternate]))
            default:
                login.mountCheckReply = CommandResult(outcome: .exited(0), stdout: Data("allowed\n".utf8))
            }
            login.launch()
            let issues = login.reports[0].issues
            let reason = ["denied", "password required"].contains(failure) ?
                "后续挂载命令未获免密授权" : "无法确认后续挂载命令的免密授权"
            expect(login.checks == [helper("check", a, "disk20s1", login.remountPath)] && login.mountChecks == [check] &&
                login.commands.isEmpty && login.reports[0].operations.isEmpty &&
                login.details["disk20s1"]?["MountPoint"] as? String == login.originalPath &&
                !FileManager.default.fileExists(atPath: login.remountPath) && issues.count == 1 && issues[0].uuid == a &&
                [reason, login.originalPath].allSatisfy(issues[0].message.contains),
                "a successful helper check cannot authorize an unmount if the exact mount command is unverifiable: \(failure)")
        }
        print("PASS: the original mount survives denied or malformed sudo policy for the exact mount command")
    }

    private static func preserveMountUnlessAuthorized() throws {
        let unavailable = try Login.forRemount()
        unavailable.executables = []
        unavailable.launch()
        expect(unavailable.commands.isEmpty && unavailable.checks.isEmpty &&
            unavailable.reports[0].issues.first?.message.contains("挂载程序不可用") == true,
            "an unavailable system driver preserves the original mount without consulting policy")

        let ntfs = try Login.forRemount()
        ntfs.details["disk20s1"]?["FilesystemType"] = "ntfs"
        ntfs.executables.append("/opt/homebrew/sbin/mount_ntfs")
        ntfs.launch()
        expect(ntfs.commands.isEmpty && ntfs.checks.isEmpty && ntfs.reports[0].issues.count == 1 &&
            ["NTFS", "授权", ntfs.originalPath].allSatisfy(ntfs.reports[0].issues[0].message.contains),
            "a Homebrew wrapper alone cannot authorize an unmount")

        let denied = Login()
        let path = denied.root.path
        try "\(a):\(path)/A\n\(b):\(path)/B".write(to: denied.config, atomically: true, encoding: .utf8)
        denied.add(a, "disk20s1", mountedAt: path + "/Preserved")
        denied.add(b, "disk20s2")
        denied.onCheck = { CommandResult(outcome: .exited(1), stderr: Data("sudo: a password is required\n".utf8)) }
        denied.launch()
        expect(denied.checks == [helper("check", a, "disk20s1", path + "/A")] && denied.mountChecks.isEmpty &&
            denied.commands == [helper("mount", b, "disk20s2", path + "/B")] &&
            !FileManager.default.fileExists(atPath: path + "/A") &&
            denied.reports[0].issues.count == 1 &&
            ["拒绝", "免密", path + "/Preserved"].allSatisfy(denied.reports[0].issues[0].message.contains),
            "a password requirement for the helper must keep A accessible and still allow B")
        print("PASS: a non-interactive helper denial preserves the original mount")

        for (reply, expected) in [
            (CommandResult(outcome: .exited(1), stderr: Data("Sorry, user test may not run sudo on mac.\n".utf8)), "拒绝"),
            (CommandResult(outcome: .exited(1), stderr: Data("sudo: unable to read /etc/sudoers\n".utf8)), "无法确认"),
            (CommandResult(outcome: .exited(1)), "无法确认"),
            (CommandResult(outcome: .timedOut), "超时"),
            (CommandResult(outcome: .launchFailed("helper missing")), "helper missing"),
            (CommandResult(outcome: .exited(1), stderr: Data("目标挂载点未经授权".utf8)), "目标挂载点未经授权")
        ] {
            let login = try Login.forRemount()
            login.onCheck = { reply }
            login.launch()
            expect(login.checks.count == 1 && login.commands.isEmpty && login.reports[0].issues.count == 1 &&
                [expected, "免密", login.originalPath].allSatisfy(login.reports[0].issues[0].message.contains),
                "distinguish an explicit denial from an unreadable policy, ambiguous failure or timeout")
        }
        print("PASS: denied and unknown policy results preserve original mounts with distinct explanations")

        let revoked = try Login.forRemount()
        revoked.onUnmount = { _ in CommandResult(outcome: .exited(1), stderr: Data("sudo: a password is required\n".utf8)) }
        revoked.launch()
        let operation = revoked.reports[0].operations.first
        expect(revoked.commands == [helper("remount-unmount", a, "disk20s1", revoked.remountPath, source: revoked.originalPath)] &&
            operation?.operation.authorizationDenied == true && operation?.mountOutcome == nil &&
            operation?.actual.currentMount == revoked.originalPath,
            "revocation after a successful check must stop before the mount without falling back")
        print("PASS: a failed restricted unmount cannot fall back to an ordinary unmount")
    }

    private static func remountOnlySelectedVolume() throws {
        let login = try Login.forRemount()
        login.add(b, "disk20s2", mountedAt: login.root.path + "/Other")
        login.launch()
        expect(login.checks == [helper("check", a, "disk20s1", login.remountPath)] && login.mountChecks.count == 1 &&
            login.commands == [
            helper("remount-unmount", a, "disk20s1", login.remountPath, source: login.originalPath),
            helper("mount", a, "disk20s1", login.remountPath)
        ], "all three restricted helper requests must match the approved volume and exact target")
        let report = login.reports[0]
        expect(report.issues.isEmpty && report.operations.count == 1 &&
            report.operations[0].operation.operation == .remount && report.operations[0].operation.success &&
            report.operations[0].actual.currentMount == login.remountPath + "/.",
            "remount success requires the selected volume at an equivalent target")
        print("PASS: an explicit effective policy enables a verified volume-only remount")
    }

    private static func loginWithThreeConfiguredVolumes() throws {
        let login = Login()
        let home = login.root.path
        try "\(a):\(home)/A\n\(b):\(login.remountPath)\n\(c):\(home)/C".write(
            to: login.config, atomically: true, encoding: .utf8)
        login.add(a, "disk19s1", mountedAt: home + "/A/.")
        login.details["disk19s1"]?["FilesystemType"] = "ntfs"
        login.details["disk19s1"]?["Writable"] = false
        try FileManager.default.createDirectory(atPath: home + "/A", withIntermediateDirectories: true)
        let file = login.root.appendingPathComponent("A/keep")
        try Data([1]).write(to: file)
        login.add(b, "disk20s1", mountedAt: login.originalPath)
        login.launch()
        let report = login.reports[0]
        let contents = try Data(contentsOf: file)
        expect(contents == Data([1]) && report.issues.isEmpty && report.operations.map(\.actual.uuid) == [b] &&
            report.operations[0].operation.success && report.operations[0].actual.currentMount == login.remountPath + "/." &&
            login.commands == [
                helper("remount-unmount", b, "disk20s1", login.remountPath, source: login.originalPath),
                helper("mount", b, "disk20s1", login.remountPath)
            ], "keep read-only A and its files intact, remount only B and ignore offline C")

        login.add(c, "disk21s1")
        login.launch()
        let window = DiskManager(configURL: login.config, executeCommand: { executable, args, timeout in
            // Manual refresh requests details by UUID and usage for each mounted volume.
            if executable == Constants.diskUtilPath, args.prefix(2) == ["info", "-plist"],
               let raw = login.details.values.first(where: { $0["VolumeUUID"] as? String == args.last }) {
                return plist(raw)
            }
            if executable == "/bin/df",
               let device = login.details.first(where: { $0.value["MountPoint"] as? String == args.last })?.key {
                let usage = "Filesystem Size Used Avail Capacity\n/dev/\(device) 2Gi 1Gi 1Gi 50%\n"
                return CommandResult(outcome: .exited(0), stdout: Data(usage.utf8))
            }
            return login.execute(executable, args, timeout)
        })
        var loaded = false
        window.loadConfig { loaded = true }
        waitUntil { loaded }
        expect(login.commands.count == 2 && window.disks.first { $0.uuid == c }?.canMount == true,
            "neither another launch nor refreshing the window may mount a late attachment")
        var manual: VolumeOperationResult?
        window.performOperation(uuid: c, operation: .mount) { manual = $0 }
        waitUntil { manual != nil }
        expect(manual?.success == true && login.commands.count == 3 &&
            login.commands.last == helper("mount", c, "disk21s1", home + "/C"),
            "the manual window must still be able to mount C")

        expect(!login.task.setEnabled(false).isOn, "disable automatic mounting")
        login.session = "disabled"
        login.add(b, "disk20s1", mountedAt: login.originalPath)
        login.launch()
        expect(login.reports.count == 1 && login.commands.count == 3, "B must stay put on the next login")
        print("PASS: only B remounts at login, late C mounts manually and disabling prevents a second run")
    }

    private static func protectAPFSClones() throws {
        for failure in ["two APFS containers", "mixed filesystems", "missing detail UUID", "repeated list entry"] {
            let login = try Login.forRemount()
            let target = login.root.path + "/B"
            try "\(a):\(login.remountPath)\n\(b):\(target)".write(to: login.config, atomically: true, encoding: .utf8)
            login.add(b, "disk99s1")
            if failure == "two APFS containers" { login.addAPFS(a, container: "disk20", store: "disk19s2") }
            login.addAPFS(a, container: "disk31", store: "disk30s2")
            if failure == "missing detail UUID" {
                login.details["disk30s2"]?["APFSContainerReference"] = nil
                login.details["disk31s1"]?["VolumeUUID"] = nil
            } else {
                login.timedOutDevice = "disk31s1"
            }
            if failure == "repeated list entry" {
                login.list = ["AllDisks": login.details.keys.sorted(), "AllDisksAndPartitions": [
                    ["DeviceIdentifier": "disk31s1", "VolumeUUID": a], ["DeviceIdentifier": "disk31s1"]]]
                login.apfsContainers[0]["Volumes"] = [["DeviceIdentifier": "disk31s1"]]
            }
            login.launch()
            let report = login.reports[0]
            expect(login.checks.isEmpty && login.commands == [helper("mount", b, "disk99s1", target)] &&
                report.operations.map(\.actual.uuid) == [b] && report.operations[0].operation.success &&
                report.issues.contains { issue in
                    issue.uuid == a && ["UUID 冲突", "disk20s1", "disk31s1"].allSatisfy(issue.message.contains)
                }, "APFS UUID evidence must protect both copies while B mounts: \(failure)")
        }
        print("PASS: incomplete APFS details cannot hide a clone or prevent unrelated mounts")
    }

    private static func protectContradictoryUUIDs() throws {
        let login = try Login.forRemount()
        let target = login.root.path + "/C"
        try "\(a):\(login.remountPath)\n\(b):\(login.root.path)/B\n\(c):\(target)".write(
            to: login.config, atomically: true, encoding: .utf8)
        login.addAPFS(a, container: "disk31", store: "disk30s2")
        login.details["disk31s1"]?["VolumeUUID"] = b
        login.add(c, "disk99s1")
        login.launch()
        let report = login.reports[0]
        expect(login.checks.isEmpty && login.commands == [helper("mount", c, "disk99s1", target)] &&
            report.issues.contains { $0.uuid == a && $0.message.contains("UUID 冲突") } &&
            report.issues.contains { $0.uuid == b && $0.message.contains("UUID") },
            "if the APFS list and detail disagree, neither UUID can authorize a mount or remount")
        print("PASS: conflicting UUIDs on one device also protect copies of either UUID on other devices")
    }

    private static func protectClonesWithIncompleteAPFSStorage() throws {
        for missing in ["storage", "device", "container", "unlisted container"] {
            let login = try Login.forRemount()
            let target = login.root.path + "/B"
            try "\(a):\(login.remountPath)\n\(b):\(target)".write(to: login.config, atomically: true, encoding: .utf8)
            login.add(b, "disk99s1")
            login.addAPFS(a, container: "disk31", store: "disk30s2")
            if missing == "container" || missing == "unlisted container" {
                login.timedOutDevice = "disk31s1"
                login.apfsContainers[0]["ContainerReference"] = missing == "container" ? nil : "disk51"
            } else {
                login.details.removeValue(forKey: "disk31s1")
                login.apfsContainers[0]["PhysicalStores"] = nil
                if missing == "device" { login.apfsContainers[0]["Volumes"] = [["APFSVolumeUUID": a]] }
            }
            login.launch()
            expect(login.checks.isEmpty && login.commands == [helper("mount", b, "disk99s1", target)] &&
                login.reports[0].issues.contains { $0.uuid == a && $0.message.contains("冲突") },
                "incomplete APFS storage must preserve UUID evidence without admitting new devices or blocking B: \(missing)")
        }
        print("PASS: APFS storage uncertainty cannot conceal duplicate UUIDs with or without a device identifier")
    }

    private static func requireSilentCheck() throws {
        for reply in [
            CommandResult(outcome: .exited(0), stdout: Data("allowed\n".utf8)),
            CommandResult(outcome: .exited(0), stdout: Data(" ".utf8)),
            CommandResult(outcome: .exited(0), stdout: Data([0xff])),
            CommandResult(outcome: .exited(0), stderr: Data("helper warning".utf8)),
            CommandResult(outcome: .exited(0), stderr: Data("\n".utf8)),
            CommandResult(outcome: .exited(0), outputComplete: false),
            CommandResult(outcome: .exited(0), processExited: false)
        ] {
            let login = try Login.forRemount()
            login.onCheck = { reply }
            login.launch()
            expect(login.checks == [helper("check", a, "disk20s1", login.remountPath)] && login.commands.isEmpty &&
                !FileManager.default.fileExists(atPath: login.remountPath) && login.reports[0].issues.count == 1 &&
                ["无法确认", "免密", login.originalPath].allSatisfy(login.reports[0].issues[0].message.contains),
                "an incomplete or noisy check must leave the original mount intact despite exit code zero")
        }
        print("PASS: only a complete, silent helper check permits a remount")
    }

    private static func recheckAfterAuthorization() throws {
        for change in ["removed", "retargeted", "rewritten", "replaced", "offline", "moved", "busy directory", "driver gone", "already there"] {
            let login = try Login.forRemount()
            login.onCheck = { [unowned login] in
                switch change {
                case "removed": try! FileManager.default.removeItem(at: login.config)
                case "retargeted":
                    try! "\(a):\(login.root.path)/New".write(to: login.config, atomically: true, encoding: .utf8)
                case "rewritten": try! login.rewriteTargetSpelling()
                case "replaced": login.details["disk20s1"]?["VolumeUUID"] = b
                case "offline": login.details.removeValue(forKey: "disk20s1")
                case "moved": login.details["disk20s1"]?["MountPoint"] = login.root.path + "/Moved"
                case "busy directory":
                    try! FileManager.default.createDirectory(atPath: login.remountPath, withIntermediateDirectories: true)
                    try! Data([1]).write(to: URL(fileURLWithPath: login.remountPath + "/keep"))
                case "driver gone": login.executables = []
                case "already there": login.details["disk20s1"]?["MountPoint"] = login.remountPath + "/."
                default: fatalError()
                }
                return CommandResult(outcome: .exited(0))
            }
            login.launch()
            expect(login.checks.count == 1 && login.commands.isEmpty, "helper check may have become stale: \(change)")
            if ["removed", "already there", "offline"].contains(change) {
                expect(login.reports[0].issues.isEmpty, "skip removed configurations and volumes now at target or disconnected")
            } else {
                expect(login.reports[0].issues.first?.uuid == a, "report changed preconditions for \(change)")
            }
        }
        print("PASS: a helper check cannot authorize stale metadata, destinations or unavailable drivers")
    }

    private static func replaceWhileReadingAnotherVolume() throws {
        for mounted in [true, false] {
            let login = try Login.forRemount()
            if !mounted { login.details["disk20s1"]?["MountPoint"] = nil }
            login.details["disk20s1"]?["FilesystemType"] = "ntfs"
            login.executables.append(NTFSDriver.executable)
            // The first snapshot still returns NTFS, but the next scan sees exFAT at the same device and UUID.
            login.onInfo = { [unowned login] device, _ in login.details[device]?["FilesystemType"] = "exfat" }
            login.launch()
            expect(login.checks.isEmpty && login.commands.isEmpty &&
                login.reports[0].issues.contains { $0.uuid == a && $0.message.contains("文件系统") },
                "changed filesystem must stop before authorization, mount or unmount")
        }
        print("PASS: login pins the original filesystem even if UUID and device are unchanged")

        for mounted in [true, false] {
            let login = try Login.forRemount()
            if !mounted { login.details["disk20s1"]?["MountPoint"] = nil }
            login.add(b, "disk21s1")
            var scans = 0
            login.onInfo = { [unowned login] device, _ in
                guard device == "disk21s1" else { return }
                scans += 1
                if mounted ? !login.checks.isEmpty : scans > 1 {
                    login.add(c, "disk20s1")
                    login.details["disk20s1"]?["Internal"] = true
                }
            }
            login.launch()
            expect(login.commands.isEmpty && login.reports[0].issues.contains { $0.uuid == a && $0.message.contains("UUID") },
                "a device replaced during preflight cannot receive a mount or unmount command")
        }
        print("PASS: the selected volume must still match after querying the other devices")
    }

    private static func stopAfterFailedUnmount() throws {
        for timeout in [false, true] {
            let login = try Login.forRemount()
            try "\(a):\(login.remountPath)\n\(b):\(login.root.path)/B".write(to: login.config, atomically: true, encoding: .utf8)
            login.add(b, "disk20s2")
            login.onUnmount = { [unowned login] device in
                if timeout {
                    login.details[device]?["MountPoint"] = nil
                    return CommandResult(outcome: .timedOut)
                }
                return CommandResult(outcome: .exited(1), stderr: Data("Resource busy".utf8))
            }
            login.launch()
            let report = login.reports[0]
            expect(login.commands == [
                helper("remount-unmount", a, "disk20s1", login.remountPath, source: login.originalPath),
                helper("mount", b, "disk20s2", login.root.path + "/B")
            ] && report.operations.map(\.operation.success) == [false, true] &&
                report.operations[0].actual.isMounted == !timeout && report.operations[0].mountOutcome == nil &&
                report.operations[0].operation.commandOutcome == (timeout ? .timedOut : .exited(1)),
                "a failed unmount stops only A, checks its actual state and proceeds to B")
            let expected = ["卸载失败", timeout ? "超时" : "Resource busy", timeout ? "未挂载" : login.originalPath]
            expect(report.issues.count == 1 && expected.allSatisfy(report.issues[0].message.contains),
                "distinguish a busy volume from an unmount that took effect despite timing out")
        }
        print("PASS: an unmount failure stops that volume and still verifies its actual mount state")
    }

    private static func stopAfterUnconfirmedUnmount() throws {
        for exited in [false, true] {
            let login = try Login.forRemount()
            login.onUnmount = { [unowned login] device in
                login.infoRequests.removeAll()
                guard exited else { return CommandResult(outcome: .timedOut, processExited: false) }
                // Another missing identity can be the first inventory issue when the list omits UUIDs.
                login.details["disk10s1"] = ["DeviceIdentifier": "disk10s1"]
                login.timedOutDevice = device
                return CommandResult(outcome: .exited(0))
            }
            login.launch()
            let report = login.reports[0]
            let queries = login.infoRequests.filter { $0 == "disk20s1" }
            expect(queries.count == (exited ? 1 : 0) && login.commands.count == 1 && report.operations.count == 1 &&
                !report.operations[0].actual.isStateConfirmed && report.operations[0].mountOutcome == nil &&
                report.operations[0].operation.processExited == exited && report.issues.count == 1 &&
                report.issues[0].message.contains(exited ? "查询超时" : "进程退出尚未确认"),
                "an unfinished unmount or a timed-out state check must stop without querying again or mounting")
        }
        let login = try Login.forRemount()
        login.onUnmount = { [unowned login] _ in
            login.infoRequests.removeAll()
            login.listTimedOut = true
            return CommandResult(outcome: .exited(0))
        }
        login.launch()
        expect(login.commands.count == 1 && login.infoRequests.isEmpty &&
            login.reports[0].operations.first?.actual.isTimeout == true,
            "an inventory timeout after unmount must stop before any further query")
        print("PASS: no extra query after an unfinished unmount or a timeout checking the list or unmounted device")
    }

    private static func stopAfterHelperQueryTimeout() throws {
        for stage in ["check", "remount-unmount", "mount"] {
            let login = try Login.forRemount()
            let timeout = CommandResult(outcome: .exited(123), stderr: Data("sudo: warning\nUMT_VOLUME_QUERY_TIMED_OUT\n".utf8))
            switch stage {
            case "check": login.onCheck = { [unowned login] in login.infoRequests.removeAll(); return timeout }
            case "remount-unmount": login.onUnmount = { [unowned login] _ in login.infoRequests.removeAll(); return timeout }
            default: login.onMount = { [unowned login] _, _ in login.infoRequests.removeAll(); return timeout }
            }
            login.launch()
            let report = login.reports[0]
            expect(login.infoRequests.isEmpty && report.issues.count == 1 &&
                   report.issues[0].message.contains("卷状态未确认") && report.issues[0].message.contains("超时"),
                   "helper timeout at \(stage) must stop without a follow-up query")
            expect(login.commands.count == (stage == "check" ? 0 : stage == "mount" ? 2 : 1) &&
                   report.operations.allSatisfy { !$0.actual.isStateConfirmed && $0.actual.isTimeout },
                   "a timed-out device query cannot authorize the next step")
        }
        print("PASS: login honors helper query timeouts during checks and both remount steps")
    }

    private static func reportBothSteps() throws {
        for state in ["未挂载", "卷状态未确认", "目标不一致", "挂载超时"] {
            let login = try Login.forRemount()
            login.onMount = { [unowned login] device, target in
                login.infoRequests.removeAll()
                switch state {
                case "未挂载": return CommandResult(outcome: .exited(5), stderr: Data("driver failed".utf8))
                case "卷状态未确认": login.failInfo = true
                case "目标不一致": login.details[device]?["MountPoint"] = login.root.path + "/Wrong"
                default:
                    login.details[device]?["MountPoint"] = target
                    return CommandResult(outcome: .timedOut)
                }
                return CommandResult(outcome: .exited(0))
            }
            login.launch()
            let report = login.reports[0]
            let status = ["挂载超时": login.remountPath, "目标不一致": login.root.path + "/Wrong"][state] ?? state
            let outcome: CommandOutcome = state == "挂载超时" ? .timedOut : (state == "未挂载" ? .exited(5) : .exited(0))
            if state != "目标不一致" {
                expect(login.infoRequests == ["disk20s1"], "check once after an exited command fails or a query times out")
            }
            expect(login.commands.count == 2 && report.operations.count == 1 && !report.operations[0].operation.success &&
                report.operations[0].unmountOutcome == .exited(0) && report.operations[0].mountOutcome == outcome &&
                report.issues.count == 1 && ["卸载成功", "挂载", status].allSatisfy(report.issues[0].message.contains),
                "keep both steps and the verified status after a partial remount: \(state)")
            let message = report.issues[0].message
            if state == "未挂载" { expect(message.contains("挂载失败") && message.contains("driver failed"), "retain driver error") }
            if state == "挂载超时" { expect(message.contains("超时"), "retain timeout even at the requested mount point") }
        }
        print("PASS: both remount steps survive second-step failure, timeout, wrong path and missing state")
    }

    private static func finishInFlightRemount() throws {
        let login = try Login.forRemount()
        try "\(a):\(login.remountPath)\n\(b):\(login.root.path)/B".write(to: login.config, atomically: true, encoding: .utf8)
        login.add(b, "disk20s2")
        let disabled = DispatchSemaphore(value: 0)
        login.onUnmount = { [unowned login] device in
            login.details[device]?["MountPoint"] = nil
            DispatchQueue.global().async {
                _ = login.task.setEnabled(false)
                disabled.signal()
            }
            waitUntil { !login.task.setting().isOn }
            return CommandResult(outcome: .exited(0))
        }
        login.onMount = { _, _ in CommandResult(outcome: .exited(0)) }
        login.afterSleep = { [unowned login] in
            if login.time >= 5.5 { login.details["disk20s1"]?["MountPoint"] = login.remountPath }
        }
        login.launch()
        expect(disabled.wait(timeout: .now() + 5) == .success && login.checks == [
            helper("check", a, "disk20s1", login.remountPath)
        ] && login.commands == [
            helper("remount-unmount", a, "disk20s1", login.remountPath, source: login.originalPath),
            helper("mount", a, "disk20s1", login.remountPath)
        ], "turning off after the unmount must not interrupt A or allow B to start")
        let first = login.reports[0].operations.first
        expect(login.reports[0].issues.isEmpty && first?.unmountOutcome == .exited(0) &&
            first?.mountOutcome == .exited(0) && first?.operation.success == true && login.time >= 5.5 &&
            first?.operation.message.contains("重新挂载成功") == true, "complete the delayed remount before disabling")
        print("PASS: disabling after unmount still verifies the delayed mount and stops before B")
    }

    private static func avoidStaleMountAfterUnmount() throws {
        for change in ["replacement", "occupied", "removed", "rewritten", "internal", "duplicate", "conflict", "driver gone", "new mount"] {
            let login = try Login.forRemount()
            login.add(b, "disk21s1")
            login.onUnmount = { [unowned login] device in
                login.details[device]?["MountPoint"] = nil
                switch change {
                case "replacement": login.details[device]?["VolumeUUID"] = b
                case "occupied": try! Data([1]).write(to: URL(fileURLWithPath: login.remountPath + "/keep"))
                case "rewritten": try! login.rewriteTargetSpelling()
                case "internal": login.details[device]?["Internal"] = true
                case "duplicate": login.add(a, "disk22s1")
                case "conflict":
                    try! "\(a):\(login.remountPath)\n\(b):\(login.remountPath)".write(
                        to: login.config, atomically: true, encoding: .utf8)
                case "driver gone": login.executables = []
                case "new mount": login.details["disk21s1"]?["MountPoint"] = login.remountPath
                default: try! FileManager.default.removeItem(at: login.config)
                }
                return CommandResult(outcome: .exited(0))
            }
            login.launch()
            let report = login.reports[0]
            let status = change == "replacement" ? "卷状态未确认" : "未挂载"
            let reason = ["internal": "内置", "duplicate": "UUID 冲突", "conflict": "目标挂载点冲突",
                          "driver gone": "挂载程序", "new mount": "占用", "rewritten": "挂载配置已变化"][change] ?? status
            expect(login.commands.count == 1 && report.operations.count == 1 &&
                report.operations[0].unmountOutcome == .exited(0) && report.operations[0].mountOutcome == nil &&
                !report.operations[0].operation.success && report.issues.count == 1 &&
                ["卸载成功", "未执行挂载", status, reason].allSatisfy(report.issues[0].message.contains),
                "do not issue a stale mount if the device, directory or configuration changes during unmount: \(change)")
        }
        print("PASS: a successful unmount cannot authorize a replacement device or stale destination")
    }

    private static func rejectLateConfirmation() throws {
        let login = Login()
        try "\(a):\(login.root.path)/A".write(to: login.config, atomically: true, encoding: .utf8)
        login.add(a, "disk20s1")
        login.details["disk20s1"]?["FilesystemType"] = "ntfs"
        login.executables.append(NTFSDriver.executable)
        login.onMount = { [unowned login] device, path in
            login.details[device]?["MountPoint"] = path
            login.details[device]?["WritableVolume"] = true
            login.infoRequests.removeAll()
            login.onInfo = { [unowned login] _, _ in login.time += VolumeOperation.verificationTimeout + 1 }
            return CommandResult(outcome: .exited(0))
        }
        login.launch()
        let report = login.reports[0]
        expect(login.commands.count == 1 && login.infoRequests.count == 1 &&
               report.operations.first?.actual.isTimeout == true && report.operations.first?.operation.success == false &&
               report.issues.first?.message.contains("超时") == true,
               "a late writable response for the exact mount point cannot confirm a login mount")
        print("PASS: the login deadline rejects late writable responses without retrying")
    }

    private static func reportNTFSWriteFailure() throws {
        for writable in [false, nil] as [Bool?] {
            let stalled = try Login.forRemount()
            stalled.executables.append(VolumeFileSystem.ntfs.mountExecutable)
            stalled.details["disk20s1"]?["FilesystemType"] = "ntfs"
            stalled.details["disk20s1"]?["WritableVolume"] = writable
            stalled.launch()
            let report = stalled.reports[0]
            let expected = ["卸载成功", writable == false ? "只读" : "无法确认", stalled.remountPath + "/."]
            expect(stalled.commands.count == 2 && report.issues.count == 1 && expected.allSatisfy(report.issues[0].message.contains),
                "a write-access failure must include the actual NTFS mount point")
        }
        print("PASS: NTFS write failures include the actual mount point")
    }

    private static func verifyNTFSWriteAccess() throws {
        let login = try Login.forRemount()
        try "\(a):\(login.remountPath)\n\(b):\(login.root.path)/B\n\(c):\(login.root.path)/C".write(
            to: login.config, atomically: true, encoding: .utf8)
        login.add(b, "disk21s1")
        login.add(c, "disk22s1")
        login.executables.append(VolumeFileSystem.ntfs.mountExecutable)
        for device in ["disk20s1", "disk21s1"] {
            login.details[device]?["FilesystemType"] = "ntfs"
            login.details[device]?["WritableMedia"] = true
        }
        login.details["disk20s1"]?["Writable"] = true
        login.onMount = { [unowned login] device, path in
            login.details[device]?["MountPoint"] = path
            if device == "disk20s1" {
                login.details[device]?["Writable"] = nil
            } else if device == "disk21s1" {
                expect(login.time >= 5.25, "wait for the new write flag before attempting B")
                login.details["disk20s1"]?["WritableVolume"] = false
            }
            return CommandResult(outcome: .exited(0))
        }
        login.afterSleep = { [unowned login] in
            if login.time == 5.25 { login.details["disk20s1"]?["WritableVolume"] = true }
        }
        login.launch()
        let report = login.reports[0]
        expect(login.commands.count == 4 && report.operations.map(\.operation.success) == [true, false, true],
            "poll NTFS remount without retrying the command and continue after unconfirmed write access")
        expect(report.issues.count == 2 &&
            report.issues.contains { $0.uuid == b && $0.message.contains("无法确认") && $0.message.contains("可写") } &&
            report.issues.contains { $0.uuid == a && $0.message.contains("后续查询") && $0.message.contains("只读") },
            "report missing volume write access and later read-only changes at an unchanged mount point")
        print("PASS: login verifies current NTFS volume write access and reports later changes")
    }
}
