import Foundation

/// Only the administrator-approved copy in the helper directory can authorize volume operations.
struct MountPolicy: Codable, Equatable {
    let uid: UInt32
    let home: String
    let targets: [String: String]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.uid == rhs.uid && lhs.home.utf8.elementsEqual(rhs.home.utf8) &&
        lhs.targets.count == rhs.targets.count &&
        lhs.targets.allSatisfy { uuid, target in rhs.targets[uuid]?.utf8.elementsEqual(target.utf8) == true }
    }

    static let directory = "/Library/PrivilegedHelperTools/" + Constants.bundleIdentifier
    static let executable = directory + "/umtHelper"
    static let file = directory + "/mounts.json"
}

/// The command is fixed. The root-owned helper independently resolves the device and checks
/// the requested operation against the administrator's snapshot, even for direct CLI callers.
enum MountAccess {
    enum Action: String {
        case check, mount, unmount, remountUnmount = "remount-unmount"
        var requiresSource: Bool { self == .unmount || self == .remountUnmount }
    }

    // sudo reports the helper's exit, not the diskutil process it was waiting for.
    // Mount drivers replace the helper via execve and own their exit codes.
    private enum UnmountTimeout: Int32 {
        case exited = 124, exitUnconfirmed = 125
    }

    // All actions can fail while identifying the volume. An exit code alone could also
    // come from a mount driver, so require the helper's exact diagnostic as well.
    private static let queryTimeout = (status: Int32(123), marker: "UMT_VOLUME_QUERY_TIMED_OUT")

    static func helperFailureStatus(_ result: CommandResult) -> Int32 {
        if result.outcome == .volumeQueryTimedOut { return queryTimeout.status }
        guard result.outcome == .timedOut else { return 1 }
        return (result.processExited ? UnmountTimeout.exited : .exitUnconfirmed).rawValue
    }

    static func helperFailureMessage(_ result: CommandResult) -> String {
        result.outcome == .volumeQueryTimedOut ? queryTimeout.marker : result.operationFailureMessage
    }

    private static func arguments(_ action: Action, disk: DiskInfo) -> [String]? {
        guard let format = disk.fileSystemType.flatMap(VolumeFileSystem.init(name:)) else { return nil }
        let args = [MountPolicy.executable, action.rawValue, disk.uuid,
                    disk.device, format.displayName, disk.mountPoint]
        return action.requiresSource ? args + [disk.currentMount] : args
    }

    static func request(_ action: Action, disk: DiskInfo, execute: CommandExecuting) -> CommandResult {
        guard let args = arguments(action, disk: disk) else {
            return CommandResult(outcome: .launchFailed("无法确认文件系统"))
        }
        let result = execute("/usr/bin/sudo", ["-n", "-k", "--"] + args, 45)
        guard case .exited(let status) = result.outcome else { return result }
        if status == queryTimeout.status {
            // sudo can add diagnostics. Only consume a complete, LF-terminated marker line.
            var start = result.stderr.startIndex
            for end in result.stderr.indices where result.stderr[end] == 0x0a {
                if result.stderr[start..<end].elementsEqual(queryTimeout.marker.utf8) {
                    var diagnostics = result.stderr
                    diagnostics.removeSubrange(start...end)
                    return CommandResult(outcome: .volumeQueryTimedOut, stdout: result.stdout, stderr: diagnostics,
                                         processExited: result.processExited, outputComplete: result.outputComplete)
                }
                start = end + 1
            }
        }
        guard action.requiresSource, let timeout = UnmountTimeout(rawValue: status) else { return result }
        return CommandResult(outcome: .timedOut, stdout: result.stdout, stderr: result.stderr,
                             processExited: result.processExited && timeout == .exited,
                             outputComplete: result.outputComplete)
    }

    enum AuthorizationIssue: String {
        case denied = "后续挂载命令未获免密授权"
        case unknown = "无法确认后续挂载命令的免密授权"
    }

    // Additional sudoers rules may distinguish 'check' from the eventual 'mount'.
    // Query the exact mount command without running it or consulting cached credentials.
    static func mountAuthorizationIssue(_ disk: DiskInfo, execute: CommandExecuting) -> AuthorizationIssue? {
        guard let args = arguments(.mount, disk: disk) else { return .unknown }
        let check = execute("/usr/bin/sudo", ["-n", "-k", "-ll", "--"] + args, 15)
        let command = args.joined(separator: " ")
        guard check.processExited, check.outputComplete else { return .unknown }
        // A password prompt for listing alone doesn't tell us whether mounting is permitted.
        if check.outcome == .exited(1), check.stdout.isEmpty,
           let error = String(data: check.stderr, encoding: .utf8),
           error.contains(" is not allowed to execute '\(command)' as root ") {
            return .denied
        }
        guard check.success, check.stderr.isEmpty,
              let output = String(data: check.stdout, encoding: .utf8) else { return .unknown }
        let lines = output.components(separatedBy: "\n")
        guard lines.count == 7, lines[6].isEmpty, lines[0].hasPrefix("Sudoers entry: /"),
              lines[1] == "    RunAsUsers: root", lines[2].hasPrefix("    Options: "),
              lines[3] == "    Commands:", lines[4] == "\t" + MountPolicy.executable,
              lines[5].utf8.elementsEqual(("    Matched: " + command).utf8) else { return .unknown }
        let options = lines[2].dropFirst("    Options: ".count).components(separatedBy: ", ")
        if options.contains("authenticate") || options.contains("noexec") { return .denied }
        guard options.count == 3, Set(options) == ["!noexec", "!setenv", "!authenticate"] else { return .unknown }
        return nil
    }
}
