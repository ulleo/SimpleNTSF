import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

private let uuid = "ABCDEF12-1234-1234-1234-123456789ABC"
private let other = "BBCDEF12-1234-1234-1234-123456789ABC"
private let device = "disk4s2"
private let files = FileManager.default

private func plist(_ value: [String: Any]) -> CommandResult {
    let data = try! PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    return CommandResult(outcome: .exited(0), stdout: data)
}

private final class Request {
    let home = files.homeDirectoryForCurrentUser.appendingPathComponent(".umt-restricted-" + UUID().uuidString).path
    var target: String { home + "/Mounted/\u{301}Café: Data  " }
    var policy: MountPolicy { MountPolicy(uid: getuid(), home: home, targets: [uuid: target]) }
    var devices: [String: [String: Any]] = [
        "disk4": ["DeviceIdentifier": "disk4", "WholeDisk": true, "VirtualOrPhysical": "Physical", "Internal": false],
        device: ["DeviceIdentifier": device, "ParentWholeDisk": "disk4", "Internal": false,
                 "VolumeUUID": uuid, "FilesystemType": "exfat"]
    ]
    var apfs = plist(["Containers": []])
    var reads = 0
    var timeoutAtRead: Int?
    var listTimedOut = false
    var operations: [[String]] = []
    var onRead: () -> Void = {}
    var onPreflight: () -> Void = {}
    var onMount: () -> Void = {}
    var ntfsIssue: String? = NTFSDriver.missing
    var result = CommandResult(outcome: .exited(0))

    init() throws {
        try files.createDirectory(atPath: target, withIntermediateDirectories: true)
    }

    deinit { try? files.removeItem(atPath: home) }

    func run(_ action: String, _ format: String = "exFAT", policy: MountPolicy? = nil,
             arguments: [String]? = nil) -> CommandResult {
        operations = []
        reads = 0
        let source = devices[device]?["MountPoint"] as? String ?? ""
        let expected = ["unmount", "remount-unmount"].contains(action) ? [source] : []
        return RestrictedOperation.perform(arguments: arguments ?? [action, uuid, device, format, target] + expected,
                                           policy: policy ?? self.policy, execute: execute) { uid in
            expect(uid == getuid(), "check the approved account")
            self.onPreflight()
            return self.ntfsIssue
        }
    }

    func reject(_ action: String, _ format: String = "exFAT", policy: MountPolicy? = nil, arguments: [String]? = nil) {
        let result = run(action, format, policy: policy, arguments: arguments)
        expect(!result.success && !result.stderr.isEmpty && operations.isEmpty,
               "\(action) \(format) should fail without a mount or unmount command")
    }

    func execute(_ program: String, _ args: [String], _ timeout: TimeInterval) -> CommandResult {
        if program == "/usr/sbin/diskutil" && args.first != "unmount" {
            if args == ["list", "-plist"] {
                if listTimedOut { return CommandResult(outcome: .timedOut) }
                return plist(["AllDisks": devices.keys.sorted()])
            }
            if args == ["apfs", "list", "-plist"] { return apfs }
            expect(args.count == 3 && args.prefix(2) == ["info", "-plist"], "only structured queries are allowed")
            if args[2] == device {
                reads += 1
                if reads == timeoutAtRead { return CommandResult(outcome: .timedOut) }
                onRead()
            }
            return plist(devices[args[2]]!)
        }
        operations.append([program] + args)
        if program.hasPrefix("/sbin/mount_") || program == NTFSDriver.executable { onMount() }
        return result
    }
}

@main
struct RestrictedOperationTests {
    static func main() throws {
        try approval()
        try identity()
        try timedOutQuery()
        try changedSource()
        try ntfsLaunchProbe()
        try changedDuringNTFSPreflight()
        try ntfsTargetAtLaunch()
        try directory()
        try directoryACLs()
        try commands()
    }

    static func approval() throws {
        let request = try Request()
        var old = stat()
        old.st_uid = 0
        old.st_gid = 20
        old.st_mode = S_IFDIR | 0o755
        precondition(RestrictedOperation.safeDirectory(old, uid: getuid(), leaf: true))
        precondition(!RestrictedOperation.safeDirectory(old, uid: getuid()))
        old.st_mode = S_IFDIR | 0o775
        precondition(!RestrictedOperation.safeDirectory(old, uid: getuid(), leaf: true))
        let valid = ["mount", uuid, device, "exFAT", request.target]
        for args in [valid + ["-o"], Array(valid.dropLast()), ["format", uuid, device, "exFAT", request.target],
                     ["mount", uuid.lowercased(), device, "exFAT", request.target],
                     ["mount", other, device, "exFAT", request.target],
                     ["mount", uuid, device, "exfat", request.target],
                     ["mount", uuid, device, "exFAT", request.target.decomposedStringWithCanonicalMapping]] {
            request.reject("mount", arguments: args)
            expect(request.reads == 0, "reject malformed or unapproved arguments before discovery")
        }
        for name in ["/dev/" + device, "disk4s2\n", "-plist", "disk4s2/../disk0", "disk4s２"] {
            request.reject("mount", arguments: ["mount", uuid, name, "exFAT", request.target])
            expect(request.reads == 0, "reject malformed device name")
        }
        for path in [request.home, request.home + "2/data", "relative", request.home + "/dir/../x",
                     request.home + "/\u{301}/../x", request.home + "/./x", request.home + "//x",
                     request.home + "/x\0y", request.home + "/x\ny"] {
            let policy = MountPolicy(uid: getuid(), home: request.home, targets: [uuid: path])
            request.reject("check", policy: policy, arguments: ["check", uuid, device, "exFAT", path])
            expect(request.reads == 0, "a malformed policy cannot broaden the target")
        }
        print("PASS: exact administrator-approved UUID and UTF-8 target, canonical format and device")
    }

    static func identity() throws {
        let request = try Request()
        request.reject("mount", "HFS+")
        request.reject("mount", arguments: ["mount", uuid, "disk5s1", "exFAT", request.target])
        for origin in [nil, "Virtual", "unknown"] as [String?] {
            request.devices["disk4"]!["VirtualOrPhysical"] = origin
            request.reject("mount")
        }
        request.devices["disk4"]!["VirtualOrPhysical"] = "Physical"
        for whole in [nil, false] as [Bool?] {
            request.devices["disk4"]!["WholeDisk"] = whole
            request.reject("mount")
        }
        request.devices["disk4"]!["WholeDisk"] = true
        request.devices["disk5"] = ["DeviceIdentifier": "disk5", "WholeDisk": true,
                                     "VirtualOrPhysical": "Physical", "Internal": false]
        request.devices[device]!["ParentWholeDisk"] = "disk5"
        request.reject("mount")
        request.devices[device]!["ParentWholeDisk"] = "disk4"
        request.devices["disk4"]!["Internal"] = true
        request.reject("mount")
        request.devices[device]!["ParentWholeDisk"] = nil
        request.devices[device]!["VirtualOrPhysical"] = "Physical"
        request.devices[device]!["WholeDisk"] = false
        request.reject("mount")
        request.devices[device]!["ParentWholeDisk"] = "disk4"
        request.devices[device]!["VirtualOrPhysical"] = nil
        request.devices[device]!["Internal"] = true
        request.reject("mount")
        request.devices["disk4"]!["Internal"] = false
        request.devices[device]!["Internal"] = false
        request.devices["disk5"] = ["DeviceIdentifier": "disk5", "VolumeUUID": uuid, "Internal": true]
        request.reject("mount")
        request.devices["disk5"] = ["DeviceIdentifier": "disk5", "VolumeUUID": other, "Internal": true]
        let policy = MountPolicy(uid: getuid(), home: request.home, targets: [uuid: request.target, other: request.target])
        request.reject("mount", policy: policy)
        request.devices["disk5"] = nil
        let check = request.run("check", policy: policy)
        expect(check.success && request.operations.isEmpty,
               "offline configurations cannot occupy a target: \(check.message)")
        request.onRead = { [unowned request] in
            if request.reads == 2 { request.devices[device]!["VolumeUUID"] = other }
        }
        request.reject("mount")
        expect(request.reads == 2, "recheck the selected device before acting")
        print("PASS: physical origin, identity conflicts, connected targets and last-moment replacement")
    }

    static func directory() throws {
        let request = try Request()
        request.devices[device]!["MountPoint"] = "/Volumes/Old"
        request.reject("mount")
        request.reject("check", policy: MountPolicy(uid: getuid() + 1, home: request.home, targets: [uuid: request.target]))
        let file = request.target + "/.hidden"
        try Data().write(to: URL(fileURLWithPath: file))
        request.reject("check")
        request.reject("remount-unmount")
        try files.removeItem(atPath: file)
        for mount in [request.target, request.target + "/Other", "/System/Volumes/Data" + request.home + "/Mounted",
                      request.target.decomposedStringWithCanonicalMapping, "/Volumes/Old/Nested"] {
            request.devices["disk7"] = ["DeviceIdentifier": "disk7", "VolumeUUID": other, "Internal": true,
                                        "MountPoint": mount]
            request.reject("remount-unmount")
        }
        request.devices["disk7"] = nil
        try files.removeItem(atPath: request.home + "/Mounted")
        let check = request.run("check")
        expect(check.success && check.stdout.isEmpty && check.stderr.isEmpty && request.operations.isEmpty &&
               !files.fileExists(atPath: request.home + "/Mounted"), "check must not create a missing directory")
        request.reject("remount-unmount")
        request.devices[device]!["MountPoint"] = nil
        request.reject("mount")
        try files.createSymbolicLink(atPath: request.home + "/Mounted", withDestinationPath: request.home)
        request.reject("check")
        request.reject("mount")
        print("PASS: only empty user-owned directories, no symlinks, occupied paths or privileged creation")
    }

    static func changedSource() throws {
        for action in ["unmount", "remount-unmount"] {
            let request = try Request()
            request.devices[device]!["MountPoint"] = "/Volumes/Old"
            request.onRead = { [unowned request] in
                if request.reads == 2 { request.devices[device]!["MountPoint"] = "/Volumes/Restored" }
            }
            request.reject(action)
            request.reject(action, arguments: [action, uuid, device, "exFAT", request.target])
        }
        print("PASS: unmount requires the expected source and stops on a last-minute change")
    }

    static func timedOutQuery() throws {
        for action in ["check", "mount", "unmount", "remount-unmount"] {
            let request = try Request()
            if action != "mount" { request.devices[device]!["MountPoint"] = "/Volumes/Old" }
            for read in [1, 2] {
                request.timeoutAtRead = read
                let result = request.run(action)
                expect(result.outcome == .volumeQueryTimedOut && request.operations.isEmpty,
                       "a timed-out volume query must be distinguishable from a failed \(action)")
                expect(request.reads == read, "a timed-out device query must not be retried")
            }
            request.listTimedOut = true
            expect(request.run(action).outcome == .volumeQueryTimedOut && request.reads == 0 && request.operations.isEmpty,
                   "a timed-out inventory must stop the caller from requerying the selected device")
        }
        print("PASS: a timeout during discovery or the final identity check prevents all operations")
    }

    static func ntfsLaunchProbe() throws {
        let request = try Request()
        request.devices[device]!["FilesystemType"] = "ntfs"
        request.devices[device]!["MountPoint"] = "/Volumes/Old"
        let version = Data("macFUSE mount version 5.5.0\n".utf8)
        let driver = CommandResult(outcome: .exited(0), stdout: Data("ntfs-3g external FUSE 29".utf8))
        let usage = CommandResult(outcome: .exited(64), stderr: version)
        func probe(_ fuse: CommandResult, wrapper: CommandResult? = nil) -> String? {
            var calls: [[String]] = []
            let issue = NTFSDriver.probeLaunch { path, args, timeout in
                expect(timeout > 0 && timeout <= 5, "bound the device-free probes")
                calls.append([path] + args)
                return calls.count == 1 ? (wrapper ?? driver) : fuse
            }
            var expected = [[MountPolicy.directory + "/mount_ntfs", "--version"]]
            if wrapper == nil {
                expected.append(["/Library/Filesystems/macfuse.fs/Contents/Resources/mount_macfuse", "-v"])
            }
            expect(calls == expected, "probe the wrapper and macFUSE helper directly, without a device")
            return issue
        }
        expect(probe(usage) == nil, "macFUSE 5.5 prints the version with EX_USAGE")
        expect(probe(CommandResult(outcome: .exited(0), stdout: version)) == nil, "accept a successful version probe")
        expect(probe(usage, wrapper: CommandResult(outcome: .timedOut)) != nil, "stop after a failed wrapper")
        for failure in [CommandResult(outcome: .launchFailed("Operation not permitted")),
                        CommandResult(outcome: .exited(64)), CommandResult(outcome: .exited(1), stderr: version),
                        CommandResult(outcome: .timedOut, stdout: version),
                        CommandResult(outcome: .exited(64), stderr: version, processExited: false),
                        CommandResult(outcome: .exited(0), stdout: version, outputComplete: false)] {
            request.ntfsIssue = probe(failure)
            expect(request.ntfsIssue?.contains("macFUSE") == true, "diagnose a blocked macFUSE helper")
            request.reject("remount-unmount", "NTFS")
            expect(request.reads == 0, "failed probe stops before device discovery and unmount")
        }
        print("PASS: verify macFUSE launch before detaching an NTFS volume")
    }

    static func changedDuringNTFSPreflight() throws {
        for action in ["check", "mount", "remount-unmount"] {
            let request = try Request()
            request.devices[device]!["FilesystemType"] = "ntfs"
            if action == "remount-unmount" { request.devices[device]!["MountPoint"] = "/Volumes/Old" }
            request.ntfsIssue = nil
            request.onPreflight = { [unowned request] in request.devices[device]!["VolumeUUID"] = other }
            request.reject(action, "NTFS")
            request.devices[device]!["VolumeUUID"] = uuid
            request.onPreflight = { [unowned request] in request.devices["disk4"]!["VirtualOrPhysical"] = "Virtual" }
            request.reject(action, "NTFS")
            request.devices["disk4"]!["VirtualOrPhysical"] = "Physical"
            if action != "check" {
                request.onPreflight = { [unowned request] in request.devices[device]!["MountPoint"] = "/Volumes/New" }
                request.reject(action, "NTFS")
            }
        }
        let request = try Request()
        request.devices[device]!["FilesystemType"] = "ntfs"
        request.devices[device]!["MountPoint"] = "/Volumes/Old"
        request.ntfsIssue = nil
        let target = request.target
        request.onPreflight = {
            try! files.moveItem(atPath: target, toPath: target + "-old")
            try! files.createDirectory(atPath: target, withIntermediateDirectories: false)
        }
        request.reject("remount-unmount", "NTFS")
        request.onPreflight = { try! Data("late".utf8).write(to: URL(fileURLWithPath: target + "/late")) }
        request.reject("remount-unmount", "NTFS")
        print("PASS: verify identity, physical origin and both mount points after the NTFS probe")
    }

    static func ntfsTargetAtLaunch() throws {
        let cwd = files.currentDirectoryPath
        for replaceParent in [false, true] {
            let request = try Request()
            request.devices[device]!["FilesystemType"] = "ntfs"
            request.ntfsIssue = nil
            let target = request.target
            let replaced = replaceParent ? request.home + "/Mounted" : target
            var original = stat()
            expect(stat(target, &original) == 0, "record the approved target's identity")
            func stillApproved() -> Bool {
                RestrictedOperation.currentNTFSTarget(target, pinned: original, uid: getuid())
            }
            var launched = false
            request.onMount = {
                launched = true
                expect(stillApproved(), "matching empty directory")
                let file = target + "/late"
                try! Data("data".utf8).write(to: URL(fileURLWithPath: file))
                expect(!stillApproved(), "recheck directory contents")
                try! files.removeItem(atPath: file)
                try! files.moveItem(atPath: replaced, toPath: replaced + "-old")
                try! files.createSymbolicLink(atPath: replaced, withDestinationPath: replaced + "-old")
                expect(!stillApproved(), "reject a link even to the original directory")
                try! files.removeItem(atPath: replaced)
                try! files.createDirectory(atPath: target, withIntermediateDirectories: true)
                expect(!stillApproved(), "reject a new directory under the old name")
                var current = stat(), replacement = stat()
                expect(stat(".", &current) == 0 && stat(target, &replacement) == 0 &&
                       current.st_dev == original.st_dev && current.st_ino == original.st_ino &&
                       current.st_ino != replacement.st_ino, "NTFS wrapper inherits the checked directory")
            }
            request.result = CommandResult(outcome: .exited(1))
            expect(request.run("mount", "NTFS").outcome == .exited(1) && launched &&
                   request.operations.count == 1 && files.currentDirectoryPath == cwd,
                   "return wrapper failure once and restore the working directory")
        }
        print("PASS: pin the NTFS target during launch despite a same-name directory or parent replacement")
    }

    static func directoryACLs() throws {
        let request = try Request()
        // Use a synthetic principal so the fixture never grants another local user write access.
        let principal = "user:\(UUID().uuidString):::allow:"
        let deny = "\ngroup::everyone::deny:delete"
        let missing = request.target + "/New"
        for path in [request.home, request.home + "/Mounted", request.target] {
            func setACL(_ entries: String) {
                let acl = acl_from_text("!#acl 1" + entries)!
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                expect(acl_set_file(path, ACL_TYPE_EXTENDED, acl) == 0, "install test directory ACL")
            }
            setACL(deny)
            expect(request.run("check").success, "default deny-delete ACL must be allowed at \(path)")
            setACL(deny + "\n" + principal + "read")
            expect(request.run("check").success, "read-only grant must be allowed at \(path)")
            for permission in ["write", "delete_child", "writesecurity"] {
                setACL(deny + "\n" + principal + permission)
                let mounted = request.run("mount")
                let rejected = (try? LoginMountPoint.checkDirectory(missing + "/Target", mounts: [:], create: true)) == nil
                setACL("")
                expect(!mounted.success && request.operations.isEmpty, "reject \(permission) ACL at \(path) before mounting")
                expect(rejected && !files.fileExists(atPath: missing),
                       "reject \(permission) ACL at \(path) before creating any missing directory")
            }
        }
        print("PASS: directory ACLs checked from the user's home through the target mount point")
    }

    static func commands() throws {
        let request = try Request()
        request.reject("unmount")
        request.reject("remount-unmount")
        request.devices[device]!["MountPoint"] = "/Volumes/Old"
        let unmount = [["/usr/sbin/diskutil", "unmount", "/dev/" + device]]
        expect(request.run("remount-unmount").success && request.operations == unmount, "only ordinary unmount")
        request.devices[device]!["FilesystemType"] = "ntfs"
        for action in ["check", "remount-unmount", "mount"] { request.reject(action, "NTFS") }
        request.ntfsIssue = nil
        expect(request.run("check", "NTFS").success && request.operations.isEmpty, "NTFS readiness is non-mutating")
        expect(request.run("remount-unmount", "NTFS").success && request.operations == unmount,
               "NTFS remount requires ordinary unmount after the driver check")
        request.devices[device]!["MountPoint"] = nil
        expect(request.run("mount", "NTFS").success && request.operations.count == 1, "one NTFS mount")
        let invocation = request.operations[0]
        expect(invocation == [MountPolicy.directory + "/mount_ntfs", "/dev/" + device, request.target],
               "mount_ntfs receives just the device and approved target, as in v1.3.0")
        for suffix in [",modules=example", "\\", ",\u{301}", "\\\u{301}"] {
            let target = request.target + suffix
            let policy = MountPolicy(uid: getuid(), home: request.home, targets: [uuid: target])
            request.reject("check", "NTFS", policy: policy, arguments: ["check", uuid, device, "NTFS", target])
        }
        request.ntfsIssue = NTFSDriver.missing
        request.reject("mount", "NTFS")
        request.devices[device]!["MountPoint"] = "/Volumes/Old"
        try files.removeItem(atPath: request.target)
        expect(request.run("unmount", "NTFS").success && request.operations == unmount,
               "ordinary NTFS unmount does not require an empty destination or third-party driver")
        print("PASS: NTFS preflight preserves the old mount, explicit ordinary unmount remains available")

        let mount = try Request()
        let cwd = files.currentDirectoryPath
        mount.onMount = { [unowned mount] in
            var info = stat(), actual = stat()
            expect(stat(".", &info) == 0 && stat(mount.target, &actual) == 0 && info.st_ino == actual.st_ino,
                   "system driver must inherit the checked directory")
        }
        for (format, type) in [("exFAT", "exfat"), ("FAT32", "msdos"), ("HFS+", "hfs"), ("APFS", "apfs")] {
            mount.devices[device]!["FilesystemType"] = type
            if type == "apfs" {
                mount.reject("mount", format)
                mount.devices["disk4s1"] = ["DeviceIdentifier": "disk4s1", "ParentWholeDisk": "disk4", "Content": "Apple_APFS"]
                mount.devices["disk8"] = ["DeviceIdentifier": "disk8", "Whole": true, "VirtualOrPhysical": "Virtual"]
                mount.devices[device]!["APFSContainerReference"] = "disk8"
                mount.apfs = plist(["Containers": [["ContainerReference": "disk8",
                    "PhysicalStores": [["DeviceIdentifier": "disk4s1"]], "Volumes": [["DeviceIdentifier": device]]]]])
            }
            expect(mount.run("mount", format).success && mount.operations == [
                ["/sbin/mount_" + type, "-o", "nofollow,nodev,nosuid", "/dev/" + device, "."]
            ] && files.currentDirectoryPath == cwd, "fixed protected executable and options for \(format)")
        }
        mount.devices["disk4"]!["VirtualOrPhysical"] = "Virtual"
        mount.reject("mount", "APFS")
        print("PASS: fixed system drivers for exFAT, FAT32, HFS+ and physically verified APFS")

        let changed = try Request()
        changed.onRead = { [unowned changed] in
            guard changed.reads == 2 else { return }
            try! files.moveItem(atPath: changed.target, toPath: changed.home + "/old")
            try! files.createDirectory(atPath: changed.target, withIntermediateDirectories: false)
        }
        changed.reject("mount")
        changed.onRead = {}
        changed.onMount = { [unowned changed] in
            try! files.moveItem(atPath: changed.target, toPath: changed.home + "/pinned")
            try! files.createSymbolicLink(atPath: changed.target, withDestinationPath: changed.home)
            var current = stat(), pinned = stat()
            expect(stat(".", &current) == 0 && stat(changed.home + "/pinned", &pinned) == 0 &&
                   current.st_ino == pinned.st_ino, "a late symlink cannot redirect the driver's working directory")
        }
        changed.result = CommandResult(outcome: .exited(7), stderr: Data("driver failed".utf8))
        expect(changed.run("mount").outcome == .exited(7) && changed.operations.count == 1 &&
               files.currentDirectoryPath == cwd, "return the driver's failure without retrying")
        print("PASS: reject a replacement during discovery and pin the checked directory during driver launch")
    }
}
