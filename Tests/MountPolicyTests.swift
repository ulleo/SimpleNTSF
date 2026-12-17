import Foundation

@main
enum MountPolicyTests {
    static func main() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let uuid = UUID().uuidString
        let offline = UUID().uuidString
        let path = home + "/Volume " + UUID().uuidString
        let text = "# 已保存的卷\n\(uuid.lowercased()):\(path)\n\(offline):\(path)2\n"
        let policy = try MountPolicy(configuration: text)
        precondition(policy.uid == getuid() && policy.home == home &&
            policy.targets == [uuid: path, offline: path + "2"], "snapshot includes offline mappings")
        let changed = try MountPolicy(configuration: text.replacingOccurrences(of: path, with: path + "A"))
        precondition(policy != changed, "confirmation must be tied to the saved targets")
        for invalid in ["", "# only", "garbage", text + "extra", text + "\(uuid):\(path)3",
                        "\(uuid):\(home)", "\(uuid):/tmp/outside", "\(uuid):\(path)\n\(offline):\(path)"] {
            precondition((try? MountPolicy(configuration: invalid)) == nil, "never approve partial or ambiguous input")
        }
        print("PASS: authorization snapshots include only explicit, unambiguous mappings below the user's home")

        let disk = DiskInfo(uuid: uuid, volumeName: "Test", mountPoint: path, device: "disk99s1",
                            currentMount: "/Volumes/Original", isMounted: true, fileSystemType: "NTFS")
        verifyVolumeQueryTimeout(disk)
        for status: Int32 in [124, 125] {
            let reply = CommandResult(outcome: .exited(status))
            precondition(MountAccess.helperFailureStatus(reply) == 1, "diskutil failure codes stay ordinary failures")
            for action: MountAccess.Action in [.check, .mount] {
                let result = MountAccess.request(action, disk: disk) { _, _, _ in reply }
                precondition(result.outcome == reply.outcome && result.processExited, "only unmount reserves timeout codes")
            }
        }
        let legacy = CommandResult(outcome: .exited(1), stderr: Data("命令执行超时，进程退出尚未确认\n".utf8))
        let failure = MountAccess.request(.unmount, disk: disk) { _, _, _ in legacy }
        precondition(failure.outcome == legacy.outcome && failure.stderr == legacy.stderr && failure.processExited,
                     "never infer a process state from an older helper's free-form diagnostic")
        print("PASS: ordinary failures, driver exit codes and older helper diagnostics are preserved")
    }

    static func verifyVolumeQueryTimeout(_ disk: DiskInfo) {
        let query = CommandResult(outcome: .volumeQueryTimedOut)
        let status = MountAccess.helperFailureStatus(query)
        let marker = Data((MountAccess.helperFailureMessage(query) + "\n").utf8)
        precondition(status == 123 && marker == Data("UMT_VOLUME_QUERY_TIMED_OUT\n".utf8))
        for action: MountAccess.Action in [.check, .mount, .unmount, .remountUnmount] {
            let result = MountAccess.request(action, disk: disk) { _, _, _ in
                CommandResult(outcome: .exited(status), stderr: marker)
            }
            precondition(result.outcome == .volumeQueryTimedOut && result.stderr.isEmpty &&
                         result.operationFailureMessage.contains("查询超时"), "restore the helper's typed query timeout")
        }
        let before = Data("sudo: warning\n".utf8), after = Data("sudo: another warning\n".utf8)
        for (exited, complete) in [(true, true), (true, false), (false, true)] {
            let reply = CommandResult(outcome: .exited(status), stdout: Data("extra output".utf8),
                                      stderr: before + marker + after, processExited: exited, outputComplete: complete)
            let result = MountAccess.request(.mount, disk: disk) { _, _, _ in reply }
            precondition(result.outcome == .volumeQueryTimedOut && result.stdout == reply.stdout &&
                         result.stderr == before + after && result.processExited == exited && result.outputComplete == complete,
                         "keep the timeout, sudo diagnostics and process evidence independently")
        }
        for reply in [
            CommandResult(outcome: .exited(123)),
            CommandResult(outcome: .exited(123), stderr: Data(query.message.utf8)),
            CommandResult(outcome: .exited(1), stderr: marker),
            CommandResult(outcome: .exited(123), stdout: marker),
            CommandResult(outcome: .exited(123), stderr: Data("sudo: ".utf8) + marker),
            CommandResult(outcome: .exited(123), stderr: marker.dropLast() + after),
            CommandResult(outcome: .exited(123), stderr: marker.dropLast()),
            CommandResult(outcome: .exited(123), stderr: before + marker.dropLast(4), outputComplete: false)
        ] {
            let result = MountAccess.request(.mount, disk: disk) { _, _, _ in reply }
            precondition(result.outcome == reply.outcome && result.stderr == reply.stderr &&
                         result.processExited == reply.processExited && result.outputComplete == reply.outputComplete,
                         "a driver, sudo error or partial response must not imply a volume query timeout")
        }
        print("PASS: volume query timeouts require one complete helper marker line even among sudo diagnostics")
    }
}
