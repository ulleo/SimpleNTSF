import Foundation

private func waitUntil(_ ready: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(ready(), "refresh or operation did not finish")
}

private func plist(_ raw: [String: Any]) -> CommandResult {
    let data = try! PropertyListSerialization.data(fromPropertyList: raw, format: .xml, options: 0)
    return CommandResult(outcome: .exited(0), stdout: data)
}

// Exercise DiskManager and VolumeQuery together. All commands, including the helper, are simulated.
@main
struct OverlappingRefreshTests {
    static let a = UUID().uuidString, b = UUID().uuidString
    static let target = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(a).path
    static let other = target + "-B"

    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("volumes.conf")
        try "\(a):\(target)\n\(b):\(other)\n".write(to: config, atomically: true, encoding: .utf8)
        for scenario in Lookup.allCases { inventory(config, scenario) }
        print("PASS: display refresh skips enumeration after any timeout and shares one inventory for absent volumes")
        fallbackCapacityTimeout(config)
        for scenario in Overlap.allCases { interruptRefresh(config, scenario) }
        print("PASS: an operation on another volume invalidates old queries without repeating usage or retrying a timeout")
        queuedTimeout(config)
        print("PASS: a refresh timeout stops an already queued batch step until an independent refresh")
        for timeout in [false, true] { repeatedRestart(config, timeout: timeout) }
        print("PASS: repeated refresh restarts keep only observations made after the volume's own operation")
    }

    private static func repeatedRestart(_ config: URL, timeout: Bool) {
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var stage = 0, reads = 0, samples = 0
        let manager = DiskManager(configURL: config, executeOperation: { operation, disk in
            precondition(operation == .mount && disk.uuid == a)
            return (true, "ok")
        }, executeCommand: { executable, args, _ in
            if executable == "/bin/df" {
                precondition(args == ["-h", target])
                samples += 1
                if samples == 1 {
                    DispatchQueue.main.async { stage = 2 }
                    precondition(gate.wait(timeout: .now() + 8) == .success)
                    if timeout { return CommandResult(outcome: .timedOut) }
                }
                return capacity(samples)
            }
            precondition(executable == Constants.diskUtilPath && args.first == "info")
            if args[2] == b {
                return plist(["DeviceIdentifier": "disk99s2", "VolumeUUID": b, "FilesystemType": "ntfs"])
            }
            lock.lock()
            reads += 1
            let read = reads
            lock.unlock()
            if read == 2 {
                DispatchQueue.main.async { stage = 1 }
                precondition(gate.wait(timeout: .now() + 8) == .success)
                return CommandResult(outcome: .timedOut)
            }
            return plist(["DeviceIdentifier": "disk99s1", "VolumeUUID": a, "FilesystemType": "ntfs",
                          "MountPoint": read == 1 ? "" : target, "Writable": true])
        })
        manager.loadConfig()
        waitUntil { !manager.isLoading }
        manager.loadConfig()
        waitUntil { stage == 1 }
        manager.performOperation(uuid: a, operation: .mount)
        waitUntil { manager.operationResults[a]?.success == true }
        // The old lookup times out after A's operation, so only the restarted lookup is relevant.
        gate.signal()
        waitUntil { stage == 2 }
        precondition(manager.disks[0].canUnmount)
        precondition(manager.updateMountPoint(uuid: b, newMountPoint: other + (timeout ? "-2" : "-1")).success)
        gate.signal()
        waitUntil { !manager.isLoading }
        precondition(samples == 1 && reads == (timeout ? 4 : 5), "do not repeat a post-mount sample or timeout")
        precondition(manager.disks[0].isTimeout == timeout && manager.operationResults[a]?.success == !timeout)
        if !timeout { precondition(manager.disks[0].usage == "1Gi / 8Gi (50%)") }
    }

    private static func queuedTimeout(_ config: URL) {
        let finishUsage = DispatchSemaphore(value: 0), finishUnmount = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var waiting = false, mountedA = true
        var infoB = 0, usageB = 0
        let manager = DiskManager(configURL: config, executeCommand: { executable, args, _ in
            if executable == "/usr/bin/sudo" {
                precondition(args.contains("unmount") && args.contains(a), "never unmount B after its timeout")
                precondition(finishUnmount.wait(timeout: .now() + 8) == .success)
                lock.lock()
                mountedA = false
                lock.unlock()
                return CommandResult(outcome: .exited(0))
            }
            if executable == "/bin/df" {
                if args == ["-h", other] {
                    usageB += 1
                    if usageB == 2 {
                        DispatchQueue.main.async { waiting = true }
                        precondition(finishUsage.wait(timeout: .now() + 8) == .success)
                        return CommandResult(outcome: .timedOut)
                    }
                }
                return capacity(1)
            }
            precondition(executable == Constants.diskUtilPath && args.first == "info")
            lock.lock()
            defer { lock.unlock() }
            let first = args[2] == a
            if !first { infoB += 1 }
            return plist(["DeviceIdentifier": first ? "disk99s1" : "disk99s2", "VolumeUUID": args[2],
                          "FilesystemType": "ntfs", "MountPoint": first ? (mountedA ? target : "") : other])
        }, operationVerificationTimeout: 0)

        manager.loadConfig()
        waitUntil { !manager.isLoading }
        precondition(manager.disks.allSatisfy(\.canUnmount))
        manager.loadConfig()
        waitUntil { waiting }
        var summary: BatchOperationResult?
        manager.performBatch(operation: .unmount) { summary = $0 }
        precondition(manager.operatingUUIDs == [a])
        finishUsage.signal()
        waitUntil { manager.disks[1].isTimeout }
        finishUnmount.signal()
        waitUntil { summary != nil }
        precondition(summary?.items.map(\.status) == [.succeeded, .skipped] && summary?.message.contains("状态未确认") == true)
        precondition(!manager.disks[1].canUnmount && manager.disks[1].isTimeout && infoB == 2 && usageB == 2)
        manager.loadConfig()
        waitUntil { !manager.isLoading }
        precondition(manager.disks[1].canUnmount && infoB == 3 && usageB == 3)
    }

    private static func fallbackCapacityTimeout(_ config: URL) {
        let lock = NSLock()
        var fallback = false
        var capacityQueries = [String]()
        let manager = DiskManager(configURL: config, executeCommand: { executable, args, _ in
            lock.lock()
            defer { lock.unlock() }
            if executable == "/bin/df" {
                guard fallback else { return capacity(1) }
                capacityQueries.append(args[1])
                return CommandResult(outcome: .timedOut)
            }
            precondition(executable == Constants.diskUtilPath)
            if args == ["list", "-plist"] { return plist(["AllDisks": ["disk99s1", "disk99s2"]]) }
            if fallback && [a, b].contains(args[2]) {
                return CommandResult(outcome: .exited(1), stderr: Data("lookup failed".utf8))
            }
            let first = args[2] == a || args[2] == "disk99s1"
            return plist(["DeviceIdentifier": first ? "disk99s1" : "disk99s2", "VolumeUUID": first ? a : b,
                          "FilesystemType": "ntfs", "MountPoint": first ? target : other])
        })
        manager.loadConfig()
        waitUntil { !manager.isLoading }
        precondition(manager.disks.allSatisfy(\.canUnmount))
        fallback = true
        manager.loadConfig()
        waitUntil { !manager.isLoading }
        precondition(capacityQueries.count == 1, "never wait for a second capacity query after a fallback timeout")
        for disk in manager.disks {
            precondition(!disk.canUnmount && !disk.isStateConfirmed)
            if disk.currentMount == capacityQueries[0] { precondition(disk.isTimeout) }
            else { precondition(!disk.isTimeout && disk.queryFailureMessage == "lookup failed") }
        }
        print("PASS: a fallback capacity timeout stops the remaining samples and preserves the other lookup failure")
    }

    private enum Lookup: CaseIterable { case infoTimeout, usageTimeout, absent }

    private static func inventory(_ config: URL, _ scenario: Lookup) {
        let lock = NSLock()
        var calls = [String]()
        let manager = DiskManager(configURL: config, executeCommand: { executable, args, _ in
            lock.lock()
            defer { lock.unlock() }
            if executable == "/bin/df" {
                precondition(args == ["-h", target])
                calls.append("df")
                return CommandResult(outcome: .timedOut)
            }
            precondition(executable == Constants.diskUtilPath)
            if args == ["list", "-plist"] {
                calls.append("list")
                return plist(["AllDisks": []])
            }
            precondition(args == ["info", "-plist", a] || args == ["info", "-plist", b])
            calls.append(args[2])
            if args[2] == a {
                if scenario == .infoTimeout { return CommandResult(outcome: .timedOut) }
                if scenario == .usageTimeout {
                    return plist(["DeviceIdentifier": "disk99s1", "VolumeUUID": a,
                                  "FilesystemType": "ntfs", "MountPoint": target])
                }
            }
            return CommandResult(outcome: .exited(1), stderr: Data("lookup failed".utf8))
        })
        manager.loadConfig()
        waitUntil { !manager.isLoading }
        let expected = [a, b] + (scenario == .usageTimeout ? ["df"] : [])
        precondition(manager.disks.count == 2 && calls.prefix(expected.count).sorted() == expected.sorted())
        if scenario == .absent {
            precondition(calls.dropFirst(2) == ["list"] && manager.disks.allSatisfy {
                $0.queryFailureMessage == VolumeQueryFailure.offline.message
            })
        } else {
            precondition(calls.count == expected.count && manager.disks[0].isTimeout &&
                         manager.disks[1].queryFailureMessage == "lookup failed")
        }
    }

    private enum Overlap: CaseIterable { case same, usageTimeout, changedDevice, changedMount, pendingInfo }

    private static func interruptRefresh(_ config: URL, _ scenario: Overlap) {
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var mountedB = true
        var paused = false
        var calls = [String]()
        let initial = ["info", target]
        let pauseAfter = initial + (scenario == .pendingInfo ? ["info"] : ["info", target])
        let newMount = scenario == .changedMount ? target + "-moved" : target
        let newDevice = scenario == .changedDevice ? "disk98s1" : "disk99s1"
        let manager = DiskManager(configURL: config, executeCommand: { executable, args, _ in
            if executable == "/usr/bin/sudo" || args == ["info", "-plist", b] {
                lock.lock()
                defer { lock.unlock() }
                if executable == "/usr/bin/sudo" {
                    precondition(args.contains("unmount") && args.contains(b) && mountedB)
                    mountedB = false
                    return CommandResult(outcome: .exited(0))
                }
                precondition(executable == Constants.diskUtilPath)
                return plist(["DeviceIdentifier": "disk99s2", "VolumeUUID": b, "FilesystemType": "ntfs",
                              "MountPoint": mountedB ? other : ""])
            }
            if executable == "/bin/df" && args == ["-h", other] { return capacity(1) }

            // A's queries run serially. Hold its second refresh until B's unmount invalidates it.
            let info = executable == Constants.diskUtilPath && args == ["info", "-plist", a]
            precondition(info || (executable == "/bin/df" && args.first == "-h"))
            calls.append(info ? "info" : args[1])
            if calls == pauseAfter {
                DispatchQueue.main.async { paused = true }
                precondition(gate.wait(timeout: .now() + 8) == .success)
                if scenario == .usageTimeout { return CommandResult(outcome: .timedOut) }
            }
            if info {
                let restarted = calls.filter { $0 == "info" }.count >= 3
                return plist(["DeviceIdentifier": restarted ? newDevice : "disk99s1", "VolumeUUID": a,
                              "FilesystemType": "ntfs", "MountPoint": restarted ? newMount : target,
                              "Writable": !restarted])
            }
            return capacity(calls.filter { $0 != "info" }.count)
        }, operationVerificationTimeout: 0)

        manager.loadConfig()
        waitUntil { !manager.isLoading }
        precondition(calls == initial && manager.disks[1].canUnmount)
        manager.loadConfig()
        waitUntil { paused }
        var operation: VolumeOperationResult?
        manager.performOperation(uuid: b, operation: .unmount) { operation = $0 }
        waitUntil { operation != nil }
        gate.signal()
        waitUntil { !manager.isLoading }
        precondition(operation?.success == true && manager.disks[1].canMount)

        let expected: [String]
        switch scenario {
        case .pendingInfo, .changedDevice, .changedMount: expected = pauseAfter + ["info", newMount]
        case .usageTimeout: expected = pauseAfter
        case .same: expected = pauseAfter + ["info"]
        }
        precondition(calls == expected, "\(scenario) unexpectedly queried \(calls)")
        let disk = manager.disks[0]
        if scenario == .usageTimeout {
            precondition(disk.isTimeout && !disk.isStateConfirmed)
        } else {
            let sample = scenario == .changedDevice || scenario == .changedMount ? 3 : 2
            precondition(disk.isStateConfirmed && disk.isVolumeWritable == false &&
                         disk.device == newDevice && disk.currentMount == newMount &&
                         disk.usage == "\(sample)Gi / 8Gi (50%)")
        }
        manager.loadConfig()
        waitUntil { !manager.isLoading }
        precondition(calls == expected + ["info", newMount] && manager.disks[0].isStateConfirmed)
    }

    private static func capacity(_ sample: Int) -> CommandResult {
        let text = "Filesystem Size Used Avail Capacity\nmock 8Gi \(sample)Gi 4Gi 50%\n"
        return CommandResult(outcome: .exited(0), stdout: Data(text.utf8))
    }
}
