import Foundation

private func waitUntil(_ complete: () -> Bool) {
    let deadline = Date().addingTimeInterval(6)
    while !complete() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    }
    precondition(complete(), "manual operation did not finish")
}

/// Both windows use the same temporary configuration and simulated diskutil, df and sudo.
private final class Fixture {
    let uuid = "EEEEEEEE-1234-1234-1234-123456789ABC"
    let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(UUID().uuidString)
    var config: URL { root.appendingPathComponent("volumes.conf") }
    var target: URL { root.appendingPathComponent("target") }
    var originalPath: String { root.path + "/Original" }
    var current: String?
    var device = "disk90s1"
    var format = "exfat"
    var requests = [[String]]()
    var authorizationChecks = 0
    var duringAuthorization: ((String) -> CommandResult)?
    var afterCommand: (() -> Void)?
    var duringQuery: (() -> Void)?
    var queryTimeout = false
    var helperReply: CommandResult?

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        current = originalPath
        try save(target)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func save(_ path: URL) throws {
        try "\(uuid):\(path.path)\n".write(to: config, atomically: true, encoding: .utf8)
    }

    func window() -> DiskManager {
        let manager = DiskManager(configURL: config, executeCommand: { [self] executable, args, timeout in
            if executable == Constants.diskUtilPath {
                duringQuery?()
                if queryTimeout { return CommandResult(outcome: .timedOut) }
                var info: [String: Any] = ["DeviceIdentifier": device, "VolumeUUID": uuid,
                                          "Internal": false, "FilesystemType": format]
                info["MountPoint"] = current
                let data = try! PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                return CommandResult(outcome: .exited(0), stdout: data)
            }
            if executable == "/bin/df" {
                return CommandResult(outcome: .exited(0), stdout: Data("header\nfake 2 1 1 50%\n".utf8))
            }
            precondition(executable == "/usr/bin/sudo")
            if args.contains("-ll") {
                authorizationChecks += 1
                precondition(timeout == 15 && requests.isEmpty)
                let listing = """
                Sudoers entry: /private/etc/sudoers.d/umt
                    RunAsUsers: root
                    Options: !noexec, !setenv, !authenticate
                    Commands:
                \t\(MountPolicy.executable)
                    Matched: \(args.dropFirst(4).joined(separator: " "))
                """ + "\n"
                return duringAuthorization?(listing) ?? CommandResult(outcome: .exited(0), stdout: Data(listing.utf8))
            }
            requests.append(args)
            if let reply = helperReply { return reply }
            current = ["unmount", "remount-unmount"].contains(args[4]) ? nil : args.last
            afterCommand?()
            return CommandResult(outcome: .exited(0))
        }, operationVerificationTimeout: 0.01)
        var loaded = false
        manager.loadConfig { loaded = true }
        waitUntil { loaded }
        precondition(manager.disks.count == 1 && manager.disks[0].isStateConfirmed)
        return manager
    }

    func perform(_ operation: VolumeOperation, in manager: DiskManager) -> VolumeOperationResult {
        var result: VolumeOperationResult?
        manager.performOperation(uuid: uuid, operation: operation) { result = $0 }
        waitUntil { result != nil }
        precondition(manager.operatingUUIDs.isEmpty)
        return result!
    }
}

@main
struct ManualSafetyTests {
    static func main() throws {
        for problem in ["denied", "unexpected output", "different target", "configuration changed"] {
            let f = try Fixture()
            let manager = f.window()
            f.duringAuthorization = { [unowned f] listing in
                switch problem {
                case "denied": return CommandResult(outcome: .exited(1))
                case "unexpected output": return CommandResult(outcome: .exited(0), stdout: Data("OK\n".utf8))
                case "different target":
                    let wrong = listing.replacingOccurrences(of: f.target.path, with: f.target.path + "2")
                    return CommandResult(outcome: .exited(0), stdout: Data(wrong.utf8))
                default:
                    try! f.save(f.root.appendingPathComponent("new"))
                    return CommandResult(outcome: .exited(0), stdout: Data(listing.utf8))
                }
            }
            let result = f.perform(.remount, in: manager)
            let diagnostic = problem == "configuration changed" ? "刷新" : "授权"
            precondition(!result.success && result.message.contains(diagnostic) && f.authorizationChecks == 1 &&
                         f.requests.isEmpty && f.current == f.originalPath,
                         "remount must leave the source mounted after a failed preflight: " + problem)
        }
        print("PASS: manual remount checks mount authorization and rechecks configuration before unmounting")

        let stalled = try Fixture()
        let stalledWindow = stalled.window()
        var attempts = 0
        stalled.duringQuery = { attempts += 1 }
        stalled.queryTimeout = true
        let timeout = stalled.perform(.remount, in: stalledWindow)
        precondition(attempts == 1 && stalled.requests.isEmpty && stalled.authorizationChecks == 0)
        precondition(!timeout.success && stalledWindow.disks[0].isTimeout && !stalledWindow.disks[0].canUnmount)
        print("PASS: a manual preflight timeout stops before authorization, unmount or any extra query")

        for batch in [false, true] {
            let f = try Fixture()
            let manager = f.window()
            var queries = 0
            f.duringQuery = { queries += 1 }
            f.helperReply = CommandResult(outcome: .exited(123), stderr: Data("sudo: warning\nUMT_VOLUME_QUERY_TIMED_OUT\n".utf8))
            if batch {
                var summary: BatchOperationResult?
                manager.performBatch(operation: .remount) { summary = $0 }
                waitUntil { summary != nil }
                precondition(summary?.items.first?.status == .failed)
            } else {
                precondition(!f.perform(.remount, in: manager).success)
            }
            precondition(f.requests.count == 1 && queries == 1 && manager.disks[0].isTimeout &&
                !manager.disks[0].canUnmount, "helper query timeout must survive sudo without an immediate requery")
            manager.loadConfig()
            waitUntil { !manager.isLoading }
            precondition(manager.disks[0].canUnmount && queries == 2)
        }
        print("PASS: a helper query timeout stops manual and batch verification until a new refresh")

        for change in ["delete", "edit", "unreadable"] {
            let f = try Fixture()
            let original = f.window()
            let second = f.window()
            switch change {
            case "delete": precondition(second.deleteDisk(uuid: f.uuid))
            case "edit": precondition(second.updateMountPoint(uuid: f.uuid, newMountPoint: f.target.path + "2").success)
            default: try Data([0xff]).write(to: f.config)
            }
            let result = f.perform(.remount, in: original)
            precondition(!result.success && result.message.contains("刷新") && f.requests.isEmpty,
                         "a stale window must not unmount a volume after the configuration changed")
        }
        print("PASS: removed, edited and unreadable configurations block stale manual commands")

        let fm = FileManager.default
        for destination in ["Source/saved.conf", "Source/../saved.conf", "Source-stable.conf"] {
            let f = try Fixture()
            let source = f.root.appendingPathComponent("Source")
            try fm.createDirectory(at: source, withIntermediateDirectories: false)
            f.current = source.path
            try fm.moveItem(atPath: f.config.path, toPath: f.root.path + "/" + destination)
            try fm.createSymbolicLink(atPath: f.config.path, withDestinationPath: destination)
            let result = f.perform(.remount, in: f.window())
            if destination == "Source-stable.conf" {
                precondition(result.success, "independent configuration links must allow a remount")
            } else {
                guard !result.success, f.requests.isEmpty, result.message.contains("挂载配置文件"),
                      result.message.contains("依赖") else {
                    print("FAIL: manual remount depends on the source for its configuration", destination, f.requests)
                    exit(1)
                }
            }
        }
        let hardLinked = try Fixture()
        try fm.linkItem(at: hardLinked.config, to: hardLinked.root.appendingPathComponent("saved.conf"))
        precondition(hardLinked.perform(.remount, in: hardLinked.window()).success,
                     "a second independent name for the configuration must allow a remount")
        print("PASS: manual remount checks the configuration file path before unmounting")

        for change in ["device", "format", "config", "mounted again"] {
            let f = try Fixture()
            let manager = f.window()
            f.afterCommand = { [unowned f] in
                switch change {
                case "device": f.device = "disk91s2"
                case "format": f.format = "apfs"
                case "config": try! f.save(f.root.appendingPathComponent("new"))
                default: f.current = f.root.path + "/Reattached"
                }
            }
            let result = f.perform(.remount, in: manager)
            precondition(!result.success && result.message.contains("卸载成功") &&
                         f.requests == [["-n", "-k", "--", MountPolicy.executable, "remount-unmount", f.uuid, "disk90s1", "exFAT", f.target.path, f.originalPath]],
                         "do not mount a replacement device or use a changed configuration after unmount")
        }
        let switched = try Fixture()
        switched.current = nil
        let window = switched.window()
        switched.afterCommand = { [unowned switched] in switched.device = "disk95s1" }
        let outcome = switched.perform(.mount, in: window)
        precondition(outcome.commandSucceeded && !outcome.success && !window.disks[0].isStateConfirmed,
                     "a different device cannot verify the original command")
        print("PASS: remount and verification pin device, volume UUID and format")

        for problem in ["nonempty", "home", "redirect", "target", "changed format"] {
            let f = try Fixture()
            if problem == "home" { try f.save(FileManager.default.homeDirectoryForCurrentUser) }
            if problem == "target" { f.current = f.target.path }
            let manager = f.window()
            if problem == "changed format" { f.format = "ntfs" }
            if problem == "nonempty" {
                try FileManager.default.createDirectory(at: f.target, withIntermediateDirectories: false)
                try Data([1]).write(to: f.target.appendingPathComponent("keep"))
            }
            if problem == "redirect" {
                f.duringQuery = { [unowned f] in
                    f.duringQuery = nil
                    try! FileManager.default.createSymbolicLink(at: f.target, withDestinationURL: f.root)
                }
            }
            let result = f.perform(.remount, in: manager)
            precondition(!result.success && f.requests.isEmpty, "unsafe remount must leave source intact: " + problem)
        }
        print("PASS: manual remount protects home, nonempty, changed, occupied and incompatible targets")

        let stale = try Fixture()
        stale.current = nil
        let batch = stale.window()
        stale.current = stale.root.path + "/Already"
        var summary: BatchOperationResult?
        batch.performBatch(operation: .mount) { summary = $0 }
        waitUntil { summary != nil }
        precondition(summary?.items.first?.status == .skipped && stale.requests.isEmpty,
                     "a newly mounted volume is skipped at its turn in a batch")
        print("PASS: batch rechecks eligibility before issuing a command")
    }
}
