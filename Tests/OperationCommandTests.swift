import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}
private func waitUntil(_ message: String, _ predicate: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !predicate() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    expect(predicate(), message)
}

// Synthetic schema example for compatibility with both the old field query and shared plist query.
private func metadata(arguments: [String], uuid: String, fileSystem: String, current: String? = nil) -> Data {
    if arguments.contains("-plist") {
        var info: [String: Any] = [
            "DeviceIdentifier": "disk99s1", "VolumeUUID": uuid, "VolumeName": "Operation Test",
            "FilesystemType": fileSystem, "FilesystemName": fileSystem,
            "Internal": false, "Whole": false, "TotalSize": 1024
        ]
        info["MountPoint"] = current
        return try! PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    }
    return Data("Device Identifier: disk99s1\nFile System Personality: \(fileSystem)\n".utf8)
}

private func exercise(config: URL, uuid: String, target: URL, operation: VolumeOperation,
                      fileSystem: String = "exFAT", commandResults: [CommandResult],
                      mountedAfter: Bool, verificationFails: Bool = false, verifiedMountPoint: String? = nil,
                      ntfsInstalled: Bool = true)
    -> (result: VolumeOperationResult, calls: [[String]], deadlines: [TimeInterval], disk: DiskInfo) {
    let originalPath = config.deletingLastPathComponent().path + "/Original"
    var actualMounted = operation != .mount
    var checkedMount = false
    var calls: [[String]] = []
    var deadlines: [TimeInterval] = []
    let manager = DiskManager(configURL: config, queryDisk: { disk in
        if verificationFails && !calls.isEmpty { throw VolumeQueryFailure.timedOut }
        var result = disk
        result.device = "disk99s1"
        result.fileSystemType = fileSystem
        result.isMounted = actualMounted
        result.isVolumeWritable = fileSystem == "NTFS" && actualMounted ? !calls.isEmpty : nil
        result.currentMount = actualMounted ? (calls.isEmpty ? originalPath : verifiedMountPoint ?? target.path) : ""
        return result
    }, executeCommand: { executable, arguments, deadline in
        if executable == Constants.diskUtilPath {
            return CommandResult(outcome: .exited(0), stdout: metadata(arguments: arguments, uuid: uuid, fileSystem: fileSystem, current: actualMounted ? originalPath : nil))
        }
        expect(executable == "/usr/bin/sudo", "disk operation must retain sudo execution")
        if arguments.contains("-ll") {
            let mount = [MountPolicy.executable, "mount", uuid, "disk99s1", fileSystem, target.path]
            expect(operation == .remount && !checkedMount && calls.isEmpty, "only remount needs one check before unmount")
            expect(arguments == ["-n", "-k", "-ll", "--"] + mount && deadline == 15, "check the exact future mount command")
            checkedMount = true
            let listing = """
            Sudoers entry: /private/etc/sudoers.d/umt
                RunAsUsers: root
                Options: !noexec, !setenv, !authenticate
                Commands:
            \t\(MountPolicy.executable)
                Matched: \(mount.joined(separator: " "))
            """ + "\n"
            return CommandResult(outcome: .exited(0), stdout: Data(listing.utf8))
        }
        expect(operation != .remount || checkedMount, "mount authorization must precede remount")
        expect(calls.count < commandResults.count, "operation must not retry unexpectedly")
        let reply = commandResults[calls.count]
        calls.append(arguments)
        deadlines.append(deadline)
        actualMounted = calls.count == commandResults.count ? mountedAfter : false
        return reply
    }, operationVerificationTimeout: 0.05, isExecutable: { path in
        if fileSystem == "NTFS" {
            expect(path == MountPolicy.directory + "/mount_ntfs", "manual NTFS must use the approved wrapper")
            return ntfsInstalled
        }
        return access(path, X_OK) == 0
    })
    var loaded = false
    manager.loadConfig { loaded = true }
    waitUntil("operation fixture must load") { loaded }
    var result: VolumeOperationResult?
    manager.performOperation(uuid: uuid, operation: operation) { result = $0 }
    waitUntil("operation fixture must verify and finish") { result != nil }
    expect(manager.operatingUUIDs.isEmpty, "completed operation must release busy")
    return (result!, calls, deadlines, manager.disks[0])
}

@main
struct OperationCommandTests {
    static func main() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = fm.homeDirectoryForCurrentUser.appendingPathComponent(".umt-operation-test-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory); try? fm.removeItem(at: target) }
        let config = directory.appendingPathComponent("volumes.conf")
        let uuid = "12345678-1234-1234-1234-123456789ABC"
        try "\(uuid):\(target.path)\n".write(to: config, atomically: true, encoding: .utf8)
        var mounted = false
        var sudoCalls: [[String]] = []
        var deadlines: [TimeInterval] = []
        let manager = DiskManager(configURL: config, queryDisk: { disk in
            var result = disk
            result.device = "disk99s1"
            result.fileSystemType = "exFAT"
            result.isMounted = mounted
            result.currentMount = mounted ? target.path : ""
            return result
        }, executeCommand: { executable, arguments, timeout in
            if executable == Constants.diskUtilPath {
                return CommandResult(outcome: .exited(0), stdout: metadata(arguments: arguments, uuid: uuid, fileSystem: "exFAT"))
            }
            expect(executable == "/usr/bin/sudo", "operation must use its existing sudo mechanism")
            sudoCalls.append(arguments)
            deadlines.append(timeout)
            mounted = true
            return CommandResult(outcome: .timedOut)
        })
        var loaded = false
        manager.loadConfig { loaded = true }
        waitUntil("controlled initial refresh must finish") { loaded }
        var outcome: VolumeOperationResult?
        manager.performOperation(uuid: uuid, operation: .mount) { outcome = $0 }
        waitUntil("timed-out operation must verify actual state") { outcome != nil }
        expect(outcome?.commandOutcome == .timedOut, "operation must retain typed command timeout separately from state verification")
        expect(outcome?.commandSucceeded == false && manager.disks[0].isMounted && manager.disks[0].isStateConfirmed, "timeout must not be mistaken for an operation that did not happen")
        func request(_ action: String, _ format: String = "exFAT") -> [[String]] {
            let source = action == "mount" ? [] : [directory.path + "/Original"]
            return [["-n", "-k", "--", MountPolicy.executable, action, uuid, "disk99s1", format, target.path] + source]
        }
        expect(sudoCalls == request("mount") && deadlines == [45], "bounded helper command with exact identifiers")
        print("PASS: bounded mount timeout retains exact arguments and verifies actual state")
        let failures: [(CommandResult, String)] = [
            (CommandResult(outcome: .launchFailed("missing executable")), "启动失败"),
            (CommandResult(outcome: .exited(7)), "7"),
            (CommandResult(outcome: .exited(1), stderr: Data("sudo: a password is required".utf8)), "a password is required"),
            (CommandResult(outcome: .exited(1), stderr: Data("filesystem damaged".utf8)), "filesystem damaged"),
            (CommandResult(outcome: .timedOut, stderr: Data("partial diagnostic".utf8)), "partial diagnostic")
        ]
        for (reply, diagnostic) in failures {
            let tested = exercise(config: config, uuid: uuid, target: target, operation: .mount,
                commandResults: [reply], mountedAfter: false)
            expect(tested.result.commandOutcome == reply.outcome && !tested.result.commandSucceeded, "typed launch, exit and timeout failures must survive the operation flow")
            expect(tested.result.commandMessage.contains(diagnostic), "command diagnostics must not be discarded")
            expect(tested.disk.isStateConfirmed && !tested.disk.isMounted, "even failed commands must query the actual volume state")
        }
        let uncertain = exercise(config: config, uuid: uuid, target: target, operation: .mount,
            commandResults: [CommandResult(outcome: .timedOut)], mountedAfter: true, verificationFails: true)
        expect(uncertain.result.commandOutcome == .timedOut && !uncertain.disk.isStateConfirmed, "failed timeout verification must remain unknown instead of asserting the mount never happened")
        let stillRunning = exercise(config: config, uuid: uuid, target: target, operation: .mount,
            commandResults: [CommandResult(outcome: .timedOut, processExited: false)], mountedAfter: false)
        expect(stillRunning.result.commandOutcome == .timedOut && !stillRunning.result.processExited &&
               stillRunning.result.queryState != .confirmed &&
               !stillRunning.disk.isStateConfirmed && !stillRunning.disk.canMount && !stillRunning.disk.canUnmount,
               "a snapshot cannot authorize a retry while the timed-out mount may still be running")
        print("PASS: launch, nonzero, sudo diagnostics and timeout failures preserve causes and verified state")
        let pending = DiskManager(configURL: config, queryDisk: { disk in
            var result = disk
            result.device = "disk99s1"
            result.fileSystemType = "exFAT"
            return result
        }, executeCommand: { executable, arguments, _ in
            if executable == Constants.diskUtilPath {
                return CommandResult(outcome: .exited(0), stdout: metadata(arguments: arguments, uuid: uuid, fileSystem: "exFAT"))
            }
            return CommandResult(outcome: .timedOut, processExited: false)
        })
        pending.loadConfig()
        waitUntil("pending operation fixture must load") { pending.disks.first?.canMount == true }
        pending.performOperation(uuid: uuid, operation: .mount)
        var refreshed = false
        pending.loadConfig { refreshed = true }
        waitUntil("refresh queued during the mount must complete") { refreshed }
        expect(pending.operationResults[uuid]?.processExited == false && !pending.disks[0].isStateConfirmed &&
               !pending.disks[0].canMount && !pending.disks[0].canUnmount,
               "a refresh queued before timeout must not authorize a retry")
        refreshed = false
        pending.loadConfig { refreshed = true }
        waitUntil("a new refresh after timeout must complete") { refreshed }
        expect(pending.disks[0].canMount, "a later refresh can confirm the volume is still unmounted")
        print("PASS: only a new refresh after timeout can confirm the volume state")
        let unmounted = exercise(config: config, uuid: uuid, target: target, operation: .unmount,
            commandResults: [CommandResult(outcome: .exited(0))], mountedAfter: false)
        expect(unmounted.calls == request("unmount") && unmounted.deadlines == [45], "selected volume must use volume-scoped unmount without force")
        for operation: VolumeOperation in [.unmount, .remount] {
            let action = operation == .unmount ? "unmount" : "remount-unmount"
            for exited in [false, true] {
                // Replay the helper's stderr and exit status as seen through a completed sudo process.
                let inner = CommandResult(outcome: .timedOut, stderr: Data("diskutil busy".utf8), processExited: exited)
                let status = MountAccess.helperFailureStatus(inner)
                expect(status == (exited ? 124 : 125), "the helper timeout protocol must remain stable")
                let reply = CommandResult(outcome: .exited(status), stderr: Data((inner.operationFailureMessage + "\n").utf8))
                let tested = exercise(config: config, uuid: uuid, target: target, operation: operation,
                    fileSystem: "NTFS", commandResults: [reply], mountedAfter: false)
                expect(tested.calls == request(action, "NTFS") && !tested.result.commandSucceeded &&
                       tested.result.commandOutcome == .timedOut && tested.result.processExited == exited &&
                       tested.result.commandMessage.contains("diskutil busy"), "keep diskutil's timeout without retrying")
                if !exited {
                    expect(tested.result.queryState != .confirmed && !tested.disk.canMount && !tested.disk.canUnmount,
                           "sudo exiting cannot authorize another operation while diskutil may still be running")
                }
            }
        }
        print("PASS: unmount and remount retain the helper's timeout and unconfirmed process exit")
        for operation: VolumeOperation in [.mount, .unmount, .remount] {
            let replies = Array(repeating: CommandResult(outcome: .exited(0)), count: operation == .remount ? 2 : 1)
            let unchanged = exercise(config: config, uuid: uuid, target: target, operation: operation,
                commandResults: replies, mountedAfter: operation == .unmount)
            expect(unchanged.result.commandSucceeded, "zero exit must remain a successful command result")
            expect(!unchanged.result.success, "zero exit without the requested mounted state must not report operation success")
            expect(unchanged.result.message.contains("核实"), "operation mismatch must explain the verified state")
            expect(!unchanged.disk.isStateConfirmed && !unchanged.disk.canMount && !unchanged.disk.canUnmount,
                   "verification deadline must require a fresh state check before another operation")
        }
        print("PASS: command success cannot override a contradictory verified mount state")
        let wrongTarget = exercise(config: config, uuid: uuid, target: target, operation: .mount,
            commandResults: [CommandResult(outcome: .exited(0))], mountedAfter: true,
            verifiedMountPoint: directory.path + "/Unexpected")
        expect(!wrongTarget.result.success && wrongTarget.result.message.contains("目标不一致"), "a mount at a different path must not satisfy the requested operation")
        let equivalentTarget = exercise(config: config, uuid: uuid, target: target, operation: .mount,
            commandResults: [CommandResult(outcome: .exited(0))], mountedAfter: true,
            verifiedMountPoint: target.path + "/.")
        expect(equivalentTarget.result.success, "equivalent normalized mount paths must satisfy verification")
        let remounted = exercise(config: config, uuid: uuid, target: target, operation: .remount,
            commandResults: [CommandResult(outcome: .exited(0)), CommandResult(outcome: .exited(5), stderr: Data("mount refused".utf8))], mountedAfter: false)
        expect(remounted.calls == request("remount-unmount") + request("mount") && remounted.deadlines == [45, 45],
               "remount must pin the source only for the unmount step")
        expect(remounted.result.commandOutcome == .exited(5) && !remounted.disk.isMounted, "partial remount failure must preserve failing step outcome and verify unmounted state without retry")
        print("PASS: volume-scoped unmount and partial remount use shared execution")
        let missing = exercise(config: config, uuid: uuid, target: target, operation: .remount, fileSystem: "NTFS",
            commandResults: [], mountedAfter: true, ntfsInstalled: false)
        expect(missing.calls.isEmpty && missing.disk.isMounted && !missing.result.success &&
            missing.result.message.contains("授权"), "missing NTFS driver must preserve the source mount")
        let ntfs = exercise(config: config, uuid: uuid, target: target, operation: .remount, fileSystem: "NTFS",
            commandResults: Array(repeating: CommandResult(outcome: .exited(0)), count: 2), mountedAfter: true)
        expect(ntfs.calls == request("remount-unmount", "NTFS") + request("mount", "NTFS") &&
            ntfs.result.success && ntfs.disk.isVolumeWritable == true, "manual NTFS remount from read-only to writable")
        print("PASS: manual NTFS mount checks mount_ntfs and maintains restricted helper authorization")
        let mappings = [("ExFAT", "exFAT"), ("MS-DOS FAT32", "FAT32"), ("Journaled HFS+", "HFS+"), ("APFS", "APFS")]
        for (fileSystem, format) in mappings {
            let tested = exercise(config: config, uuid: uuid, target: target, operation: .mount, fileSystem: fileSystem,
                commandResults: [CommandResult(outcome: .exited(0))], mountedAfter: true)
            expect(tested.calls == request("mount", format), "system mount mapping must match supported filesystem capabilities")
        }
        print("PASS: supported filesystems use canonical helper arguments")
    }
}
