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
        }, isCancelled: { self.cancelled }).run()
    }
}

@main
struct LoginVolumeDiscoveryTests {
    static func main() throws {
        let login = try Login()
        let result = login.run()
        expect(login.requested.first?.time == 5 && result.candidates.map(\.device) == ["disk99s1"],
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
                   stalled.time > 5 && stalled.time <= 8,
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
        let incomplete = try Login()
        incomplete.details["disk99s1"] = plist(["DeviceIdentifier": "disk99s1"])
        let unidentified = incomplete.run()
        expect(unidentified.skipped.isEmpty && unidentified.issues.first?.queryIssue?.failure == .missingUUID,
               "an unidentifiable partition does not establish absence")
        print("PASS: late external provenance and incomplete partition metadata")
    }
}
