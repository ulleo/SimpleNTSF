import Foundation

private func waitUntil(_ ready: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(ready(), "operation did not finish")
}

@main
struct NTFSVerificationTests {
    static func main() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let config = directory.appendingPathComponent("volumes.conf")
        let uuid = UUID().uuidString
        let target = fm.homeDirectoryForCurrentUser.appendingPathComponent(uuid).path
        try "\(uuid):\(target)\n".write(to: config, atomically: true, encoding: .utf8)

        var steps = [VolumeOperation]()
        var calls = [String]()
        func loadedManager(_ observations: [[String: Any]], remount: Bool = false, timeout: TimeInterval = 0,
                           usageTimeout: Bool = false, infoTimeout: Bool = false,
                           lateInfo: Bool = false,
                           onFirstUsage: (() -> Void)? = nil) -> DiskManager {
            steps = []
            calls = []
            var index = 0
            let manager = DiskManager(configURL: config, executeOperation: { operation, _ in
                steps.append(operation)
                return (true, "ok")
            }, executeCommand: { executable, args, budget in
                if !steps.isEmpty && timeout > 0 {
                    precondition(budget > 0 && budget <= timeout, "queries share the remaining verification time")
                }
                if executable == "/bin/df" {
                    if !steps.isEmpty {
                        precondition(args == ["-h", target], "query usage only at the observed target")
                        calls.append("df")
                        if calls.filter({ $0 == "df" }).count == 1 { onFirstUsage?() }
                        if usageTimeout { return CommandResult(outcome: .timedOut) }
                    }
                    return CommandResult(outcome: .exited(0), stdout: Data("Filesystem Size Used Avail Capacity\n/dev/disk99s1 2Gi 1Gi 1Gi 50%\n".utf8))
                }
                precondition(executable == Constants.diskUtilPath && args == ["info", "-plist", uuid])
                var raw: [String: Any] = ["DeviceIdentifier": "disk99s1", "VolumeUUID": uuid,
                                          "FilesystemType": "ntfs", "WritableMedia": true]
                if steps.isEmpty {
                    if remount {
                        raw["MountPoint"] = target + "-original"
                        raw["Writable"] = true
                    }
                } else {
                    calls.append("info")
                    if infoTimeout { return CommandResult(outcome: .timedOut) }
                    if lateInfo { Thread.sleep(forTimeInterval: timeout + 0.05) }
                    raw["MountPoint"] = target
                    raw.merge(observations[min(index, observations.count - 1)]) { _, new in new }
                    index += 1
                }
                let data = try! PropertyListSerialization.data(fromPropertyList: raw, format: .xml, options: 0)
                return CommandResult(outcome: .exited(0), stdout: data)
            }, operationVerificationTimeout: timeout)
            var ready = false
            manager.loadConfig { ready = true }
            waitUntil { ready }
            return manager
        }

        let failures: [([String: Any], String)] = [
            (["WritableVolume": false, "Writable": true], "只读"),
            (["Writable": false], "只读"),
            ([:], "无法确认"),
            (["WritableVolume": "true", "Writable": true], "无法确认"),
            (["Writable": 1], "无法确认")
        ]
        for (fields, reason) in failures {
            let manager = loadedManager([fields], remount: true)
            var result: VolumeOperationResult?
            manager.performOperation(uuid: uuid, operation: .remount) { result = $0 }
            waitUntil { result != nil }
            precondition(steps == [.unmount, .mount] && result?.commandSucceeded == true && result?.success == false)
            precondition(result?.message.contains(reason) == true && manager.disks[0].canUnmount)
            precondition(calls == ["info"] && manager.disks[0].usage == nil,
                         "do not read capacity on failure or retain usage from the previous mount")
        }
        print("PASS: NTFS remount requires a fresh volume write flag, while retaining the confirmed mount")

        let delayed = loadedManager([[:], ["Writable": false], ["WritableVolume": true]], timeout: 2)
        var result: VolumeOperationResult?
        delayed.performOperation(uuid: uuid, operation: .mount) { result = $0 }
        waitUntil { result != nil }
        precondition(steps == [.mount] && result?.success == true && delayed.disks[0].isVolumeWritable == true)
        guard calls == ["info", "info", "info", "df"] else {
            FileHandle.standardError.write(Data("FAIL: delayed NTFS verification called \(calls)\n".utf8))
            exit(1)
        }
        precondition(delayed.disks[0].usage == "1Gi / 2Gi (50%)")
        print("PASS: three NTFS state checks and one final capacity query after a single mount")

        let pending = loadedManager([["Writable": true]])
        var refreshed = false
        result = nil
        pending.performOperation(uuid: uuid, operation: .mount) { result = $0 }
        pending.loadConfig { refreshed = true }
        waitUntil { result != nil && refreshed }
        precondition(result?.success == true && calls == ["info", "info", "df"] && pending.disks[0].usage != nil)
        print("PASS: a queued refresh collects capacity once after the mount")

        for scenario in ["same", "replacement", "timeout"] {
            let gate = DispatchSemaphore(value: 0)
            var started = false
            let secondDevice = scenario == "replacement" ? "disk98s1" : "disk99s1"
            let manager = loadedManager([["Writable": true], ["DeviceIdentifier": secondDevice, "Writable": false]],
                                        usageTimeout: scenario == "timeout") {
                DispatchQueue.main.async { started = true }
                precondition(gate.wait(timeout: .now() + 3) == .success)
            }
            result = nil
            refreshed = false
            manager.performOperation(uuid: uuid, operation: .mount) { result = $0 }
            waitUntil { started }
            manager.loadConfig { refreshed = true }
            gate.signal()
            waitUntil { result != nil && refreshed }
            let expected = scenario == "timeout" ? ["info", "df"] :
                ["info", "df", "info"] + (scenario == "replacement" ? ["df"] : [])
            guard calls == expected else {
                FileHandle.standardError.write(Data("FAIL: overlapping refresh (\(scenario)) called \(calls)\n".utf8))
                exit(1)
            }
            if scenario == "timeout" {
                precondition(manager.disks[0].isTimeout && !manager.disks[0].canUnmount)
            } else {
                precondition(manager.disks[0].isVolumeWritable == false && manager.disks[0].device == secondDevice)
                precondition(manager.disks[0].usage == "1Gi / 2Gi (50%)")
                let reason = scenario == "replacement" ? "设备或文件系统" : "只读"
                precondition(result?.success == true && manager.operationResults[uuid]?.success == false &&
                             manager.operationResults[uuid]?.message.contains(reason) == true,
                             "keep the initial observation but surface the contradictory overlapping refresh")
            }
            refreshed = false
            manager.loadConfig { refreshed = true }
            waitUntil { refreshed }
            precondition(calls == expected + ["info", "df"])
        }
        print("PASS: an overlapping refresh shares only the same mount's usage and never retries a timeout")

        let stalled = loadedManager([["Writable": true]], timeout: 2, usageTimeout: true)
        result = nil
        stalled.performOperation(uuid: uuid, operation: .mount) { result = $0 }
        waitUntil { result != nil }
        precondition(result?.success == false && stalled.disks[0].isTimeout && !stalled.disks[0].isStateConfirmed)
        precondition(steps == [.mount] && calls == ["info", "df"] && stalled.operatingUUIDs.isEmpty)
        print("PASS: a capacity timeout ends verification without repeating either command")

        let expired = loadedManager([["Writable": false], ["Writable": true]], timeout: 0.05)
        result = nil
        expired.performOperation(uuid: uuid, operation: .mount) { result = $0 }
        waitUntil { result != nil }
        guard calls == ["info"], result?.success == false, expired.disks[0].isVolumeWritable == false else {
            FileHandle.standardError.write(Data("FAIL: a new observation started at the verification deadline \(calls)\n".utf8))
            exit(1)
        }
        print("PASS: reaching the verification deadline never starts one more state or capacity query")

        let late = loadedManager([["Writable": true]], timeout: 0.15, lateInfo: true)
        result = nil
        late.performOperation(uuid: uuid, operation: .mount) { result = $0 }
        waitUntil { result != nil }
        precondition(result?.success == false && late.disks[0].isTimeout && calls == ["info"],
                     "a writable reply arriving past the deadline cannot start df or confirm success")
        print("PASS: a late state response never starts a capacity query")

        let replacements: [[String: Any]] = [
            ["DeviceIdentifier": "disk98s1", "Writable": true], ["MountPoint": target + "-wrong", "Writable": true]
        ]
        for fields in replacements {
            let changed = loadedManager([fields])
            result = nil
            changed.performOperation(uuid: uuid, operation: .mount) { result = $0 }
            waitUntil { result != nil }
            precondition(result?.success == false && calls == ["info"] && changed.disks[0].usage == nil)
        }
        print("PASS: do not query capacity for a substituted device or an unexpected mount point")

        let batch = loadedManager([["Writable": true], ["Writable": false]])
        var summary: BatchOperationResult?
        batch.performBatch(operation: .mount) { summary = $0 }
        waitUntil { summary != nil }
        precondition(summary?.items.first?.operationResult?.success == true && summary?.items.first?.status == .failed)
        precondition(summary?.message.contains("只读") == true && steps == [.mount])
        precondition(batch.operationResults[uuid]?.success == false)
        precondition(calls == ["info", "info", "df"], "only the final batch refresh should query capacity")
        precondition(batch.disks[0].usage == "1Gi / 2Gi (50%)")
        print("PASS: the final batch refresh catches a newly read-only NTFS mount")

        for change: [String: Any] in [["DeviceIdentifier": "disk98s1", "Writable": true], ["FilesystemType": "exfat"]] {
            let replaced = loadedManager([["Writable": true], change])
            summary = nil
            replaced.performBatch(operation: .mount) { summary = $0 }
            waitUntil { summary != nil }
            precondition(summary?.items.first?.status == .failed && replaced.operationResults[uuid]?.success == false)
            precondition(summary?.message.contains("设备或文件系统") == true && steps == [.mount])
        }
        print("PASS: a replacement device or filesystem cannot verify the original batch operation")

        let timedOut = loadedManager([[:]], infoTimeout: true)
        summary = nil
        timedOut.performBatch(operation: .mount) { summary = $0 }
        waitUntil { summary != nil }
        precondition(calls == ["info"] && steps == [.mount] && timedOut.disks[0].isTimeout)
        precondition(summary?.items.first?.status == .failed && !timedOut.disks[0].isStateConfirmed)
        print("PASS: a batch does not requery a volume that timed out during verification")

        try mixedBatch(config: config, target: target, externalEdit: false)
        try mixedBatch(config: config, target: target, externalEdit: true)
        try laterInventory(config: config, target: target)
        try observeLocation(uuid: uuid, target: target)
    }

    static func observeLocation(uuid: String, target: String) throws {
        var disk = DiskInfo(uuid: uuid, volumeName: "", mountPoint: target, device: "disk99s1",
                            currentMount: target + "/.", isMounted: true, fileSystemType: "NTFS")
        var calls = 0
        func resolve(_ path: String) -> String {
            calls += 1
            return target
        }
        try disk.observeMountLocation(resolve: resolve)
        for writable in [false, false, true] {
            let previous = disk
            disk.currentMount = previous.currentMount
            disk.isVolumeWritable = writable
            try disk.observeMountLocation(previous: previous, resolve: resolve)
            precondition(!disk.needsRemount && calls == (writable ? 2 : 1))
        }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        do {
            try disk.observeMountLocation(timeout: 0.05) { _ in
                _ = gate.wait(timeout: .now() + 2)
                return target
            }
            fatalError("a stalled mount path cannot hold verification indefinitely")
        } catch VolumeQueryFailure.timedOut {}
        print("PASS: alias checks are bounded, shared while waiting and renewed when writable")
    }

    static func laterInventory(config: URL, target: String) throws {
        let first = UUID().uuidString, second = UUID().uuidString
        try "\(first):\(target)\n\(second):\(target)-B\n".write(to: config, atomically: true, encoding: .utf8)
        for change in ["same", "readOnly", "timeout", "replaced", "movedDuringPartialScan", "listedClone"] {
            let lock = NSLock()
            var mounted = false, usage = 0, scans = 0
            let manager = DiskManager(configURL: config, executeOperation: { operation, disk in
                precondition(operation == .mount && disk.uuid == first && !mounted)
                mounted = true
                return (true, "ok")
            }, executeCommand: { executable, args, _ in
                lock.lock()
                defer { lock.unlock() }
                func plist(_ raw: [String: Any]) -> CommandResult {
                    let data = try! PropertyListSerialization.data(fromPropertyList: raw, format: .xml, options: 0)
                    return CommandResult(outcome: .exited(0), stdout: data)
                }
                if executable == "/bin/df" {
                    usage += 1
                    return CommandResult(outcome: .exited(0), stdout: Data("Header\n/dev/disk99s1 2Gi 1Gi 1Gi 50%\n".utf8))
                }
                precondition(executable == Constants.diskUtilPath)
                if args == ["list", "-plist"] {
                    scans += 1
                    if mounted && change == "movedDuringPartialScan" {
                        return plist(["AllDisks": ["disk98s1", "disk97s1"]])
                    }
                    if mounted && change == "listedClone" {
                        return plist(["AllDisks": ["disk99s1", "disk97s1"],
                                      "AllDisksAndPartitions": [["DeviceIdentifier": "disk97s1", "VolumeUUID": first]]])
                    }
                    if mounted && change == "timeout" {
                        return plist(["AllDisks": ["disk99s1", "disk97s1"]])
                    }
                    return plist(["AllDisks": ["disk99s1"]])
                }
                if args.last == second { return CommandResult(outcome: .exited(1)) }
                if args.last == "disk97s1" {
                    precondition(change != "timeout", "a timed-out fallback must not wait for another device")
                    return CommandResult(outcome: .exited(1))
                }
                if args.last == "disk98s1" {
                    return plist(["DeviceIdentifier": "disk98s1", "FilesystemType": "ntfs",
                                  "VolumeUUID": first, "MountPoint": target, "WritableVolume": false])
                }
                let later = mounted && args.last == "disk99s1"
                if later && change == "timeout" { return CommandResult(outcome: .timedOut) }
                return plist(["DeviceIdentifier": "disk99s1", "FilesystemType": "ntfs",
                              "VolumeUUID": later && change == "replaced" ? UUID().uuidString : first,
                              "MountPoint": mounted ? target : "", "WritableVolume": !later || change != "readOnly"])
            })
            manager.loadConfig()
            waitUntil { !manager.isLoading }
            var summary: BatchOperationResult?
            manager.performBatch(operation: .mount) { summary = $0 }
            waitUntil { summary != nil }
            precondition(usage == 1 && scans == 2 && summary?.items[0].operationResult?.success == true)
            precondition(summary?.items[0].status == (change == "same" ? .succeeded : .failed),
                         "the final scan must reconcile a later \(change) observation with the direct query")
            if change == "timeout" { precondition(manager.disks[0].isTimeout) }
            if change == "readOnly" { precondition(manager.disks[0].isVolumeWritable == false) }
        }
        print("PASS: a fallback scan reconciles earlier observations without another capacity query")
    }

    static func mixedBatch(config: URL, target: String, externalEdit: Bool) throws {
        let first = UUID().uuidString, second = UUID().uuidString
        try "\(first):\(target)\n\(second):\(target)-B\n".write(to: config, atomically: true, encoding: .utf8)
        let lock = NSLock()
        var counts = [String: Int]()
        var editTarget: (() -> Void)?
        let manager = DiskManager(configURL: config, executeOperation: { operation, disk in
            precondition(operation == .mount)
            if disk.uuid == second { DispatchQueue.main.sync { editTarget?() } }
            return (true, "ok")
        }, executeCommand: { executable, args, _ in
            lock.lock()
            defer { lock.unlock() }
            precondition(executable == Constants.diskUtilPath)
            let key = args[0] == "info" ? args[2] : args[0]
            counts[key, default: 0] += 1
            if key == first && counts[key] == 2 { return CommandResult(outcome: .timedOut) }
            if (key == second && counts[key] == 3) || key == "list" { return CommandResult(outcome: .exited(1)) }
            var raw: [String: Any] = ["DeviceIdentifier": key == first ? "disk99s1" : "disk99s2",
                                      "VolumeUUID": key, "FilesystemType": "ntfs", "Writable": true]
            if counts[key] == 2 { raw["MountPoint"] = target + "-B" }
            let data = try! PropertyListSerialization.data(fromPropertyList: raw, format: .xml, options: 0)
            return CommandResult(outcome: .exited(0), stdout: data)
        })
        editTarget = { [weak manager] in
            if externalEdit {
                try! "\(first):\(target)-edited\n\(second):\(target)-B\n".write(to: config, atomically: true, encoding: .utf8)
            } else {
                precondition(manager?.updateMountPoint(uuid: first, newMountPoint: target + "-edited").success == true)
            }
        }
        manager.loadConfig()
        waitUntil { !manager.isLoading }
        var summary: BatchOperationResult?
        manager.performBatch(operation: .mount) { summary = $0 }
        waitUntil { summary != nil }
        guard counts == [first: 2, second: 3], manager.disks[0].mountPoint == target + "-edited" else {
            FileHandle.standardError.write(Data("FAIL: mixed batch calls \(counts), target \(manager.disks[0].mountPoint)\n".utf8))
            exit(1)
        }
        precondition(manager.disks[0].isTimeout && !manager.disks[1].isStateConfirmed)
        precondition(summary?.items.map(\.status) == [.failed, .failed])
        print("PASS: a stalled volume keeps its edited target and prevents fallback enumeration of the whole batch")
    }
}
