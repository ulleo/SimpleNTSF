import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

private let a = "ABCDEF12-1234-1234-1234-123456789ABC"
private let b = "BBCDEF12-1234-1234-1234-123456789ABC"

private func plist(_ fields: [String: Any]) -> CommandResult {
    let data = try! PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
    return CommandResult(outcome: .exited(0), stdout: data)
}

private final class Login {
    let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var time: TimeInterval = 0
    var cancelled = false
    var cancelAt: String?
    var timeoutOnRetry = false
    var afterSleep: () -> Void = {}
    var requested: [(time: TimeInterval, device: String)] = []
    var resolved: [String] = []
    var list = plist(["AllDisks": ["disk99s1"]])
    var apfsList = plist(["Containers": []])
    var details: [String: CommandResult] = [
        "disk99s1": plist(["DeviceIdentifier": "disk99s1", "VolumeName": "Data", "VolumeUUID": a,
                           "Internal": false, "FilesystemType": "ntfs"])
    ]

    init(_ content: String = "\(a):~/Mounted/A") throws {
        try content.write(to: config, atomically: true, encoding: .utf8)
    }

    deinit { try? FileManager.default.removeItem(at: config) }

    func run() -> LoginInventory {
        let query = VolumeQuery { executable, arguments, timeout in
            expect(executable == Constants.diskUtilPath && (0...3).contains(timeout), "only bounded diskutil queries")
            if arguments == ["list", "-plist"] {
                self.requested.append((self.time, "list"))
                return self.list
            }
            if arguments == ["apfs", "list", "-plist"] { return self.apfsList }
            if arguments.count == 3 && arguments.prefix(2) == ["info", "-plist"] {
                self.requested.append((self.time, arguments[2]))
                if arguments[2] == self.cancelAt { self.cancelled = true }
                if self.time > 5 && self.timeoutOnRetry {
                    self.time += timeout
                    return CommandResult(outcome: .timedOut)
                }
                return self.details[arguments[2]] ?? CommandResult(outcome: .exited(1))
            }
            fatalError("unexpected command during login discovery: \(arguments)")
        }
        return LoginVolumeDiscovery(configURL: config, query: query, now: { self.time }, sleep: {
            self.time += $0
            self.afterSleep()
        }, isCancelled: { self.cancelled }, normalize: { path, strict, check in
            expect(!self.requested.isEmpty, "configuration text must not resolve targets before discovery")
            self.resolved.append(path)
            return try MountPoint.normalize(path, requireExistingLinks: strict, beforeAccess: check)
        }).run()
    }
}

private let root = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".umt-login-test-" + UUID().uuidString)

@main
struct LoginVolumeDiscoveryTests {
    static func main() throws {
        let login = try Login()
        let result = login.run()
        expect(login.requested.first?.time == 5 && result.candidates.map(\.device) == ["disk99s1"] &&
               login.resolved == ["~/Mounted/A"],
               "the first scan must start five seconds after login and identify the configured external volume")
        print("PASS: login waits five seconds and only queries diskutil")

        let legacy = "\(a):invalid\r\n \(a.lowercased()) : ~/Mounted/First: Data  \r\n\(a):~/Other\r\n\(b):"
        let configured = try Login(legacy)
        let loaded = configured.run()
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Mounted/First: Data  ").path
        let unchanged = try String(contentsOf: configured.config, encoding: .utf8)
        expect(loaded.candidates.map(\.mountPoint) == [path] && loaded.issues.map(\.uuid) == [b] &&
               loaded.issues[0].message.contains("目标") && unchanged == legacy,
               "choose the first valid target per UUID, report only unresolved targets and preserve the legacy file")
        print("PASS: first valid target, CRLF, UUID case, colon and trailing spaces")

        let empty = try Login("# no configuration\n")
        expect(empty.run().issues.isEmpty && empty.requested.isEmpty, "no configured targets must end quietly")
        try FileManager.default.removeItem(at: empty.config)
        expect(empty.run().issues.isEmpty && !FileManager.default.fileExists(atPath: empty.config.path),
               "a missing configuration is not an error and login must not create it")
        try Data([0xff]).write(to: empty.config)
        let unreadable = empty.run()
        expect(unreadable.issues.first?.message.contains("读取挂载配置") == true && empty.requested.isEmpty,
               "an unreadable configuration must be distinguished from no configuration")
        print("PASS: no configuration and configuration read errors remain distinct")

        let mixed = try Login("\(a):~/A\n\(b):~/B")
        mixed.list = plist(["AllDisks": ["disk99s1", "disk2s1", "disk3s1", "disk4s1", "disk5s1"]])
        mixed.details["disk2s1"] = plist(["DeviceIdentifier": "disk2s1", "VolumeUUID": b, "VolumeName": "Data",
                                         "Internal": false, "FilesystemType": "exfat"])
        mixed.details["disk3s1"] = plist(["DeviceIdentifier": "disk3s1", "VolumeUUID": a, "FilesystemType": "exfat",
                                         "Internal": false, "MountPoint": "/Volumes/Another"])
        mixed.details["disk4s1"] = plist(["DeviceIdentifier": "disk4s1", "VolumeUUID": a, "Internal": true])
        mixed.details["disk5s1"] = plist(["DeviceIdentifier": "disk5s1", "MountPoint": "/Volumes/Other"])
        let found = mixed.run()
        expect(found.candidates.map(\.device) == ["disk99s1", "disk3s1", "disk2s1"] &&
               found.devicesByUUID[a] == ["disk99s1", "disk3s1", "disk4s1"] &&
               found.mounts["disk5s1"] == "/Volumes/Other",
               "UUID selects same-name volumes and all device identities and mount occupancy must survive filtering")
        print("PASS: device identity and mount evidence survive filtering before conflict checks")

        let quiet = try Login("\(a):~/A\n\(b):~/B")
        quiet.details["disk99s1"] = plist(["DeviceIdentifier": "disk99s1", "VolumeUUID": a,
                                           "FilesystemType": "ntfs", "Internal": true])
        let skipped = quiet.run()
        expect(skipped.skipped == [a: .internalVolume, b: .offline] && skipped.issues.isEmpty && skipped.candidates.isEmpty,
               "only confirmed internal and absent volumes are quietly skipped")
        print("PASS: confirmed internal and offline volumes are distinct quiet skips")

        let slow = try Login("\(a):~/A\n\(b):~/B")
        slow.list = plist(["AllDisks": ["disk99s1", "disk2s1"]])
        slow.details["disk2s1"] = plist(["DeviceIdentifier": "disk2s1", "VolumeUUID": b, "Internal": false])
        slow.afterSleep = { [unowned slow] in
            guard slow.time > 5 else { return }
            slow.list = plist(["AllDisks": ["disk99s1", "disk2s1", "disk3s1"]])
            slow.details["disk2s1"] = plist(["DeviceIdentifier": "disk2s1", "VolumeUUID": b, "Internal": false,
                                             "FilesystemType": "hfs"])
            slow.details["disk3s1"] = plist(["DeviceIdentifier": "disk3s1", "VolumeUUID": b, "Internal": false,
                                             "FilesystemType": "ntfs"])
        }
        let ready = slow.run()
        expect(ready.candidates.map(\.device) == ["disk99s1", "disk2s1"] && ready.issues.isEmpty &&
               slow.requested.filter { $0.time > 5 }.map(\.device) == ["disk2s1"],
               "readiness checks must stay with the original slow device without admitting later attachments")
        print("PASS: only original slow devices are rechecked")

        let interrupted = try Login("\(a):~/A\n\(b):~/B")
        interrupted.list = plist(["AllDisksAndPartitions": [
            ["DeviceIdentifier": "disk99s1", "VolumeUUID": a], ["DeviceIdentifier": "disk2s1", "VolumeUUID": b]
        ]])
        let recovered = interrupted.details["disk99s1"]
        interrupted.details["disk99s1"] = CommandResult(outcome: .timedOut)
        interrupted.details["disk2s1"] = plist(["DeviceIdentifier": "disk2s1", "VolumeUUID": b, "Internal": false])
        interrupted.afterSleep = { [unowned interrupted] in
            guard interrupted.time > 5 else { return }
            interrupted.details["disk99s1"] = recovered
            interrupted.details["disk2s1"] = plist(["DeviceIdentifier": "disk2s1", "VolumeUUID": b,
                                                   "Internal": false, "FilesystemType": "exfat"])
        }
        let partial = interrupted.run()
        expect(interrupted.requested.map(\.device) == ["list", "disk99s1", "disk2s1", "disk2s1"] &&
               interrupted.resolved == ["~/B"] &&
               partial.candidates.map(\.uuid) == [b] && partial.skipped.isEmpty && partial.issues.map(\.uuid) == [a] &&
               partial.issues[0].queryIssue?.failure == .timedOut && partial.issues[0].message.contains("卷状态未确认"),
               "a timeout must stop queries to that device while an unrelated volume becomes ready")
        print("PASS: only the device with a timed-out query stops readiness checks")

        let unmatched = try Login("\(a):~/A\n\(b):~/B")
        unmatched.list = plist(["AllDisks": ["disk99s1", "disk2s1"]])
        unmatched.details["disk99s1"] = CommandResult(outcome: .timedOut)
        unmatched.details["disk2s1"] = interrupted.details["disk2s1"]
        let unknownTimeout = unmatched.run()
        expect(unmatched.resolved == ["~/B"] && unknownTimeout.candidates.map(\.uuid) == [b] &&
               unknownTimeout.issues.map(\.uuid) == [a] && unknownTimeout.issues.first?.queryIssue?.failure == .timedOut,
               "without a listed UUID a timed-out device may own any unmatched target")
        print("PASS: only positively identified targets are resolved after an unidentified timeout")

        for (output, diagnosis) in [
            (plist(["DeviceIdentifier": "disk99s1", "VolumeUUID": a, "Internal": false]), "文件系统"),
            (CommandResult(outcome: .timedOut), "超时"),
            (CommandResult(outcome: .exited(0), stdout: Data("bad plist".utf8)), "解析"),
            (CommandResult(outcome: .exited(1), stderr: Data("disconnected".utf8)), "disconnected")
        ] {
            let stalled = try Login()
            stalled.details["disk99s1"] = output
            let failure = stalled.run()
            expect(failure.skipped.isEmpty && failure.candidates.isEmpty && failure.issues.map(\.uuid) == [a] &&
                   failure.issues[0].message.contains("卷状态未确认") && failure.issues[0].message.contains(diagnosis) &&
                   (output.outcome == .timedOut ? stalled.time == 5 : stalled.time > 5 && stalled.time <= 8),
                   "an unresolved discovered device is not offline: \(diagnosis)")
        }
        print("PASS: bounded readiness checks preserve specific diagnostics for incomplete and failed details")

        for details in [
            ["DeviceIdentifier": "disk99s1", "Internal": false],
            ["DeviceIdentifier": "disk99s1", "Internal": false, "VolumeUUID": b, "FilesystemType": "ntfs"],
            ["DeviceIdentifier": "disk8s1", "Internal": false, "VolumeUUID": a, "FilesystemType": "ntfs"]
        ] as [[String: Any]] {
            let inconsistent = try Login("\(a):~/A\n\(b):~/B")
            inconsistent.list = plist(["AllDisksAndPartitions": [["DeviceIdentifier": "disk99s1", "VolumeUUID": a]]])
            inconsistent.details["disk99s1"] = plist(details)
            let uncertain = inconsistent.run()
            expect(uncertain.devicesByUUID[a] == ["disk99s1"] && uncertain.skipped.isEmpty &&
                   uncertain.candidates.isEmpty && uncertain.issues.map(\.uuid) == [a, b],
                   "an incomplete or replaced device must not hide the original listed UUID or confirm absence")
        }
        for list in [plist(["AllDisksAndPartitions": [["VolumeUUID": a]]]),
                     plist(["AllDisksAndPartitions": [["DeviceIdentifier": "disk8", "Partitions": "bad"]]]),
                     plist(["AllDisks": ["disk99s1"]]), CommandResult(outcome: .timedOut)] {
            let partial = try Login()
            partial.list = list
            partial.details["disk99s1"] = plist(["DeviceIdentifier": "disk99s1", "FilesystemType": "ntfs"])
            let uncertain = partial.run()
            expect(uncertain.skipped.isEmpty && uncertain.issues.first?.queryIssue != nil,
                   "partial inventories and missing volume UUIDs cannot establish absence")
        }
        print("PASS: malformed list and changed identity do not imply offline or authorize a replacement")

        for origin in [false, true, nil] as [Bool?] {
            let apfs = try Login("\(a):~/A\n\(b):~/B")
            apfs.list = plist(["AllDisks": ["disk20", "disk20s2", "disk21", "disk21s1"]])
            var physical: [String: Any] = ["DeviceIdentifier": "disk20", "Whole": true]
            physical["Internal"] = origin
            apfs.details["disk20"] = plist(physical)
            apfs.details["disk20s2"] = plist(["DeviceIdentifier": "disk20s2", "ParentWholeDisk": "disk20",
                                             "APFSContainerReference": "disk21"])
            apfs.details["disk21"] = plist(["DeviceIdentifier": "disk21", "VirtualOrPhysical": "Virtual",
                                           "Whole": true, "Internal": false])
            apfs.details["disk21s1"] = plist(["DeviceIdentifier": "disk21s1", "VolumeUUID": a, "Internal": false,
                                             "FilesystemType": "apfs", "APFSContainerReference": "disk21"])
            apfs.details["disk31s1"] = plist(["DeviceIdentifier": "disk31s1", "VolumeUUID": b,
                                             "FilesystemType": "apfs", "Internal": false])
            apfs.apfsList = plist(["Containers": [
                ["ContainerReference": "disk21", "PhysicalStores": [["DeviceIdentifier": "disk20s2"]],
                 "Volumes": [["DeviceIdentifier": "disk21s1"]]],
                ["ContainerReference": "disk31", "PhysicalStores": [["DeviceIdentifier": "disk30s2"]],
                 "Volumes": [["DeviceIdentifier": "disk31s1"]]]
            ]])
            let synthesized = apfs.run()
            expect(synthesized.candidates.map(\.uuid) == (origin == false ? [a] : []) &&
                   (synthesized.skipped[a] == .internalVolume) == (origin == true) &&
                   (synthesized.issues.first?.queryIssue?.failure == .unknownLocation) == (origin == nil) &&
                   synthesized.skipped[b] == .offline && !apfs.requested.contains { $0.device.hasPrefix("disk3") },
                   "synthesized APFS must follow its original physical stores even when its own Internal flag is false")
        }
        print("PASS: APFS verifies physical storage and ignores new attachments in supplemental listings")

        let waiting = try Login()
        waiting.afterSleep = { [unowned waiting] in waiting.cancelled = waiting.time >= 2 }
        let cancelled = waiting.run()
        expect(waiting.time == 2 && waiting.requested.isEmpty && cancelled.issues.isEmpty && cancelled.candidates.isEmpty,
               "disabling during the initial delay ends the round without a scan")
        let scanning = try Login()
        scanning.list = plist(["AllDisks": ["disk99s1", "disk2s1"]])
        scanning.cancelAt = "disk99s1"
        let stopped = scanning.run()
        expect(stopped.candidates.isEmpty && stopped.issues.isEmpty && !scanning.requested.contains { $0.device == "disk2s1" },
               "cancellation drops previously discovered volumes and prevents further device queries")
        print("PASS: cancellation stops login waiting and discovery")

        let timeout = try Login()
        timeout.list = plist(["AllDisks": ["disk2s1", "disk3s1"]])
        timeout.timeoutOnRetry = true
        let timedOut = timeout.run()
        expect(timeout.time <= 8 && timedOut.issues.first?.queryIssue?.failure == .timedOut &&
               timedOut.candidates.isEmpty, "all retry queries must share the readiness deadline")
        print("PASS: slow queries share a bounded retry window")

        let supplemental = try Login()
        supplemental.list = plist(["AllDisks": ["disk20s2", "disk21"]])
        supplemental.details["disk20s2"] = plist(["DeviceIdentifier": "disk20s2", "Internal": false,
                                                  "APFSContainerReference": "disk21"])
        supplemental.details["disk21"] = plist(["DeviceIdentifier": "disk21", "VirtualOrPhysical": "Virtual"])
        supplemental.details["disk21s1"] = plist(["DeviceIdentifier": "disk21s1", "VolumeUUID": a,
                                                  "FilesystemType": "apfs", "APFSContainerReference": "disk21"])
        supplemental.apfsList = plist(["Containers": [
            ["ContainerReference": "disk21", "PhysicalStores": [["DeviceIdentifier": "disk20s2"]],
             "Volumes": [["DeviceIdentifier": "disk21s1"]]]
        ]])
        expect(supplemental.run().candidates.map(\.device) == ["disk21s1"],
               "the initial supplemental APFS listing may identify a volume on a known container and known stores")
        print("PASS: first scan includes APFS volumes reported only in the physical storage mapping")

        let unknown = try Login()
        unknown.details["disk99s1"] = plist(["DeviceIdentifier": "disk99s1", "VolumeUUID": a, "FilesystemType": "ntfs"])
        unknown.afterSleep = { [unowned unknown] in
            if unknown.time > 5 {
                unknown.details["disk99s1"] = plist(["DeviceIdentifier": "disk99s1", "VolumeUUID": a,
                                                     "FilesystemType": "ntfs", "Internal": false])
            }
        }
        expect(unknown.run().candidates.map(\.uuid) == [a], "late provenance may establish external origin")
        for fields in [
            ["DeviceIdentifier": "disk99s1"],
            ["DeviceIdentifier": "disk99s1", "VirtualOrPhysical": "Physical", "Internal": false],
            ["DeviceIdentifier": "disk99s1", "VirtualOrPhysical": "Physical", "Internal": false,
             "Content": "Microsoft Basic Data", "VolumeName": "Backup", "MountPoint": "/Volumes/Backup"],
            ["DeviceIdentifier": "disk99s1", "Content": ""],
            ["DeviceIdentifier": "disk99s1", "Content": "Microsoft Basic Data"],
            ["DeviceIdentifier": "disk99s1", "APFSContainerReference": "disk99", "VolumeName": "Backup"],
            ["DeviceIdentifier": "disk99s1", "APFSContainerReference": "disk99", "MountPoint": "/Volumes/Backup"]
        ] as [[String: Any]] {
            let incomplete = try Login()
            incomplete.details["disk99s1"] = plist(fields)
            let unidentified = incomplete.run()
            expect(unidentified.skipped.isEmpty && unidentified.devicesByUUID.isEmpty &&
                   unidentified.issues.first?.queryIssue?.failure == .missingUUID &&
                   incomplete.time > 5 && incomplete.time <= 8,
                   "an unidentified partition must be rechecked and cannot establish absence or a UUID")
        }
        let storage = try Login()
        storage.list = plist(["AllDisks": ["disk2s1", "disk2s2", "disk3"]])
        storage.details["disk2s2"] = plist(["DeviceIdentifier": "disk2s2", "Content": "Microsoft Reserved"])
        storage.details["disk2s1"] = plist(["DeviceIdentifier": "disk2s1", "Content": "Apple_APFS",
                                             "VirtualOrPhysical": "Physical", "Internal": false])
        storage.details["disk3"] = plist(["DeviceIdentifier": "disk3", "Whole": true, "VirtualOrPhysical": "Virtual"])
        let absent = storage.run()
        expect(absent.skipped[a] == .offline && absent.issues.isEmpty && storage.time == 5,
               "reserved partitions, APFS storage and containers do not make a disconnected volume uncertain")
        print("PASS: late external provenance and incomplete partition metadata")

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        atexit { try? FileManager.default.removeItem(at: root) }
        let cloned = try Login("\(a):\(root.path)/A\n\(b):\(root.path)/B")
        cloned.list = plist(["AllDisks": ["disk99s1", "disk2s1", "disk3s1"]])
        cloned.details["disk2s1"] = plist(["DeviceIdentifier": "disk2s1", "VolumeUUID": a.lowercased(),
                                          "Internal": true, "FilesystemType": "ntfs"])
        cloned.details["disk3s1"] = plist(["DeviceIdentifier": "disk3s1", "VolumeUUID": b,
                                          "Internal": false, "FilesystemType": "exfat"])
        let safe = cloned.run().checkedForLogin()
        expect(safe.candidates.map(\.uuid) == [b] && safe.issues.map(\.uuid) == [a] &&
               ["UUID", "disk99s1", "disk2s1"].allSatisfy(safe.issues[0].message.contains),
               "exclude all copies of a UUID before any command, including a clone hidden by external filtering")
        print("PASS: UUID conflict identifies both devices and preserves unrelated volumes")

        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: ".")
        let delayed = try Login("\(b):\(alias.path)/shared/child\n\(a):\(root.path)/other/../shared")
        delayed.list = interrupted.list
        delayed.details = unmatched.details
        let overlap = delayed.run().checkedForLogin()
        expect(delayed.resolved == [alias.path + "/shared/child"] && overlap.candidates.isEmpty &&
               overlap.issues.contains { $0.uuid == b && $0.message.contains("目标挂载点冲突") },
               "a symlink into a timed-out target must be blocked even when the other target appears first")
        let stale = try Login("\(a):\(root.path)/new\n\(b):\(alias.path)/shared")
        stale.list = interrupted.list
        stale.details["disk99s1"] = plist(["DeviceIdentifier": "disk99s1", "VolumeUUID": a, "Internal": false,
                                          "MountPoint": root.path + "/shared"])
        stale.details["disk2s1"] = interrupted.details["disk2s1"]
        stale.timeoutOnRetry = true
        let retained = stale.run().checkedForLogin()
        expect(stale.resolved == [alias.path + "/shared"] && retained.candidates.isEmpty &&
               retained.mounts["disk99s1"] == nil &&
               retained.issues.contains { $0.uuid == b && $0.message.contains("目标挂载点冲突") },
               "a stale mount must block a shared target without being resolved again after a retry timeout")
        print("PASS: shared targets and earlier mount evidence remain protected without resolving a stalled path")
        let c = "CBCDEF12-1234-1234-1234-123456789ABC"
        let shared = try Login("""
            \(a):\(root.path)/shared/child
            \(a):\(root.path)/other
            \(b):\(alias.path)/./shared/child
            \(c):\(root.path)/other
            """)
        shared.list = cloned.list
        shared.details["disk2s1"] = plist(["DeviceIdentifier": "disk2s1", "VolumeUUID": b,
                                          "Internal": false, "FilesystemType": "ntfs", "MountPoint": root.path + "/Old"])
        shared.details["disk3s1"] = plist(["DeviceIdentifier": "disk3s1", "VolumeUUID": c,
                                          "Internal": false, "FilesystemType": "ntfs"])
        let conflicts = shared.run().checkedForLogin()
        expect(conflicts.candidates.map(\.uuid) == [c] && conflicts.issues.map(\.uuid) == [a, b] &&
               conflicts.issues.allSatisfy { $0.message.contains("目标挂载点冲突") } &&
               !fm.fileExists(atPath: root.path + "/shared"),
               "report both connected volumes targeting equivalent paths without creating either shared target")
        print("PASS: equivalent missing targets conflict before any operation and duplicate configurations do not")

        let mounted = root.appendingPathComponent("mounted")
        try fm.createDirectory(at: mounted, withIntermediateDirectories: false)
        let marker = mounted.appendingPathComponent(".keep")
        try "preserve".write(to: marker, atomically: true, encoding: .utf8)
        let correct = try Login("\(a):\(mounted.path)\n\(b):\(mounted.path)")
        correct.details["disk99s1"] = plist(["DeviceIdentifier": "disk99s1", "VolumeUUID": a,
                                            "FilesystemType": "ntfs", "Internal": false, "Writable": false,
                                            "MountPoint": alias.path + "/mounted/."])
        let quietMount = correct.run().checkedForLogin()
        let preserved = try String(contentsOf: marker, encoding: .utf8)
        expect(quietMount.candidates.isEmpty && quietMount.issues.isEmpty && preserved == "preserve" &&
               quietMount.skipped[a] == .atTarget && quietMount.skipped[b] == .offline,
               "read-only NTFS at an equivalent target must be left alone even with files and an offline peer")
        print("PASS: already at target precedes directory checks")

        let emptyTarget = root.appendingPathComponent("empty")
        try fm.createDirectory(at: emptyTarget, withIntermediateDirectories: false)
        let protected = try Login("\(a):\(mounted.path)\n\(b):\(home.path)\n\(c):\(emptyTarget.path)")
        protected.list = shared.list
        protected.details = shared.details
        let permitted = protected.run().checkedForLogin()
        let untouched = try String(contentsOf: marker, encoding: .utf8)
        expect(permitted.candidates.map(\.uuid) == [c] && permitted.issues.map(\.uuid) == [a, b] &&
               permitted.issues[0].message.contains("非空") && permitted.issues[1].message.contains("主目录") &&
               untouched == "preserve",
               "protect hidden files and home itself while accepting an empty subdirectory")
        print("PASS: nonempty directories and the user's home are protected")

        let occupied = try Login("\(a):\(emptyTarget.path)\n\(b):\(root.path)/nested\n\(c):\(root.path)/own/child")
        occupied.list = plist(["AllDisks": ["disk99s1", "disk2s1", "disk3s1", "disk4s1", "disk5s1"]])
        occupied.details = shared.details
        occupied.details["disk3s1"] = plist(["DeviceIdentifier": "disk3s1", "VolumeUUID": c,
                                            "FilesystemType": "ntfs", "Internal": false,
                                            "MountPoint": root.path + "/own"])
        occupied.details["disk4s1"] = plist(["DeviceIdentifier": "disk4s1", "MountPoint": alias.path + "/empty"])
        occupied.details["disk5s1"] = plist(["DeviceIdentifier": "disk5s1", "MountPoint": root.path + "/nested/child"])
        let blocked = occupied.run().checkedForLogin()
        expect(blocked.candidates.isEmpty && blocked.issues.map(\.uuid) == [a, b, c] &&
               blocked.issues.allSatisfy { $0.message.contains("占用") } &&
               !fm.fileExists(atPath: root.path + "/own/child"),
               "reject another mount, a target covering one, and a subdirectory inside the volume to unmount")
        print("PASS: existing mounts, including unconfigured volumes, protect overlapping targets")

        let missing = try Login("\(a):\(alias.path)/new/sub: dir  ")
        let checked = missing.run().checkedForLogin()
        let target = root.path + "/new/sub: dir  "
        expect(checked.candidates.map(\.mountPoint) == [target] && !fm.fileExists(atPath: root.path + "/new"),
               "planning must not create a missing directory, even for a safe target")
        try checked.prepareTarget(for: checked.candidates[0])
        let contents = try fm.contentsOfDirectory(atPath: target)
        expect(contents.isEmpty, "only execution may create the safe, empty subdirectory")
        try permitted.prepareTarget(for: permitted.candidates[0])
        print("PASS: safe creation is deferred to execution and a valid empty target is reused")

        try fm.createSymbolicLink(atPath: root.path + "/broken", withDestinationPath: "missing")
        try fm.createSymbolicLink(atPath: root.path + "/outside", withDestinationPath: "/")
        let unsafe = try Login("\(a):\(root.path)/broken/child\n\(b):\(root.path)/outside/foo")
        let invalid = unsafe.run().checkedForLogin()
        expect(invalid.candidates.isEmpty && invalid.issues.map(\.uuid) == [a, b] &&
               !fm.fileExists(atPath: root.path + "/missing"),
               "do not repair a dangling symlink or follow one escaping home")
        print("PASS: broken symlinks and targets outside home are rejected")

        let names = try Login("\(a):\(root.path)/Data\n\(b):\(root.path)/data")
        names.list = plist(["AllDisks": ["disk99s1", "disk2s1"]])
        names.details = shared.details
        let comparison = names.run().checkedForLogin()
        let aliases = fm.fileExists(atPath: root.path + "/EMPTY")
        expect(comparison.candidates.map(\.uuid) == (aliases ? [] : [a, b]) &&
               comparison.issues.map(\.uuid) == (aliases ? [a, b] : []),
               "two missing targets differing only in case conflict only on case-insensitive filesystems")
        print("PASS: target comparison respects the home filesystem's case sensitivity")

        let link = root.appendingPathComponent("queued")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: ".")
        let queued = try Login("\(a):\(link.path)/late\n\(b):\(emptyTarget.path)\n\(c):\(root.path)/changed/child")
        queued.list = shared.list
        queued.details = shared.details
        let pending = queued.run().checkedForLogin()
        expect(pending.candidates.count == 3, "all three targets initially pass")
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/")
        try "new".write(to: emptyTarget.appendingPathComponent("new"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: root.path + "/changed", withDestinationPath: "mounted")
        for disk in pending.candidates {
            do {
                try pending.prepareTarget(for: disk)
                expect(false, "a replaced symlink, new file or redirected parent must block execution for \(disk.uuid)")
            } catch {}
        }
        expect(!fm.fileExists(atPath: root.path + "/late") && !fm.fileExists(atPath: mounted.path + "/child"),
               "no missing target should be created when its path changed")
        print("PASS: last-minute target changes block execution and preserve local files")
    }
}
