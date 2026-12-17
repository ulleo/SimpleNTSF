import Foundation

private final class SimulatedItem: LoginItem {
    var status = LoginItemStatus.notRegistered
    func register() { status = .enabled }
    func unregister() { status = .notRegistered }
}

@main
struct LoginSourcePathTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".simplentfs-links-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let target = root.appendingPathComponent("Target")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        let link = source.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)

        let uuid = "AAAAAAAA-1234-1234-1234-123456789ABC"
        let config = root.appendingPathComponent(Constants.configFileName)
        var session = "initial"
        let task = LoginTask(directory: root, item: SimulatedItem(), session: { session })
        precondition(task.setEnabled(true).isOn)

        func login(_ path: String, expectedTarget: String,
                   afterCheck: @escaping () -> Void = {}) throws -> (commands: [String], report: LoginMountReport) {
            session = UUID().uuidString
            try "\(uuid):\(path)\n".write(to: config, atomically: true, encoding: .utf8)
            var current: String? = source.path
            var commands = [String]()
            let execute: CommandExecuting = { executable, args, timeout in
                if executable == Constants.diskUtilPath {
                    var fields: [String: Any] = ["DeviceIdentifier": "disk20s1", "VolumeUUID": uuid,
                                                 "Internal": false, "FilesystemType": "exfat"]
                    fields["MountPoint"] = current
                    if args.first == "list" { fields = ["AllDisks": ["disk20s1"]] }
                    let data = try! PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
                    return CommandResult(outcome: .exited(0), stdout: data)
                }
                precondition(executable == "/usr/bin/sudo")
                let volume = [uuid, "disk20s1", "exFAT", expectedTarget]
                let mount = [MountPolicy.executable, "mount"] + volume
                if args == ["-n", "-k", "-ll", "--"] + mount {
                    precondition(timeout == 15 && commands == ["check"])
                    commands.append("sudo-list")
                    afterCheck()
                    let listing = """
                        Sudoers entry: /private/etc/sudoers.d/simplentfs
                            RunAsUsers: root
                            Options: !noexec, !setenv, !authenticate
                            Commands:
                        \t\(MountPolicy.executable)
                            Matched: \(mount.joined(separator: " "))

                        """
                    return CommandResult(outcome: .exited(0), stdout: Data(listing.utf8))
                }
                precondition(timeout == 45 && args.count >= 9 && args.prefix(4) == ["-n", "-k", "--", MountPolicy.executable])
                let sourceArg = args[4] == "remount-unmount" ? [source.path] : []
                precondition(Array(args.dropFirst(5)) == volume + sourceArg)
                commands.append(args[4])
                switch args[4] {
                case "check": break
                case "remount-unmount":
                    try! fm.moveItem(at: source, to: root.appendingPathComponent("hidden"))
                    current = nil
                case "mount":
                    current = args.last
                default: fatalError("unexpected helper operation")
                }
                return CommandResult(outcome: .exited(0))
            }
            var time: TimeInterval = 0
            var report: LoginMountReport?
            _ = task.launch(arguments: ["--mount-at-login"], launchedByAgent: true) { run in
                report = run.mountVolumes(execute: execute, now: { time }, sleep: { time += $0 }, isExecutable: { _ in true })
            }
            guard let report = report else { fatalError("the simulated login did not run") }
            return (commands, report)
        }

        let indirect = root.appendingPathComponent("indirect")
        try fm.createSymbolicLink(atPath: indirect.path, withDestinationPath: "Source/link")
        let combining = source.appendingPathComponent("\u{0301}link")
        try fm.createSymbolicLink(at: combining, withDestinationURL: target)
        var dependent = [link.path, indirect.path, source.path + "/../Target", combining.path]
        let alternateCase = root.path + "/source/link"
        if fm.fileExists(atPath: alternateCase) { dependent.append(alternateCase) }
        for path in dependent {
            let result = try login(path, expectedTarget: target.path)
            guard result.commands.isEmpty || result.commands == ["check", "sudo-list"],
                  result.report.operations.isEmpty, fm.fileExists(atPath: source.path),
                  result.report.issues.count == 1, result.report.issues[0].uuid == uuid,
                  result.report.issues[0].message.contains("依赖") else {
                print("FAIL: preserve the original mount when resolving a target depends on it", path, result.commands,
                      result.report.issues.map(\.message))
                exit(1)
            }
        }
        print("PASS: paths crossing the source volume prevent remounting")

        for destination in ["Source/saved.conf", "Source/../saved.conf"] {
            let result = try login("~/\(root.lastPathComponent)/Target", expectedTarget: target.path) {
                try! fm.moveItem(atPath: config.path, toPath: root.path + "/" + destination)
                try! fm.createSymbolicLink(atPath: config.path, withDestinationPath: destination)
            }
            guard result.commands == ["check", "sudo-list"], result.report.operations.isEmpty,
                  result.report.issues.count == 1, result.report.issues[0].uuid == uuid,
                  result.report.issues[0].message.contains("挂载配置文件"),
                  result.report.issues[0].message.contains("依赖"), fm.fileExists(atPath: config.path) else {
                print("FAIL: preserve the source when the configuration link crosses it", destination,
                      result.commands, result.report.issues.map(\.message))
                exit(1)
            }
            try fm.removeItem(at: config)
        }
        print("PASS: recheck the configuration file path after login authorization")

        let stable = root.appendingPathComponent("Source-stable")
        try fm.createSymbolicLink(atPath: stable.path, withDestinationPath: "Target")
        let suffix = "/nested/\u{0301}child"
        let result = try login(stable.path + suffix, expectedTarget: target.path + suffix) {
            let backing = root.appendingPathComponent("Source-stable.conf")
            try! fm.moveItem(at: config, to: backing)
            try! fm.createSymbolicLink(at: config, withDestinationURL: backing)
        }
        precondition(result.commands == ["check", "sudo-list", "remount-unmount", "mount"] && result.report.issues.isEmpty &&
                     result.report.operations.count == 1 && result.report.operations[0].operation.success &&
                     result.report.operations[0].actual.currentMount == target.path + suffix &&
                     fm.fileExists(atPath: target.path + suffix),
                     "an independent link with a similar name must still allow a verified remount")
        print("PASS: an independent link survives the simulated unmount")
    }
}
