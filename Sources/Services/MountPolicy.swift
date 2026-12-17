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

    static let directory = "/Library/PrivilegedHelperTools/com.local.simplentfs"
    static let executable = directory + "/SimpleNTFSHelper"
    static let file = directory + "/mounts.json"
}

/// The command is fixed. The root-owned helper independently resolves the device and checks
/// the requested operation against the administrator's snapshot, even for direct CLI callers.
enum MountAccess {
    enum Action: String { case check, mount, unmount, remountUnmount = "remount-unmount" }

    static func request(_ action: Action, disk: DiskInfo, execute: CommandExecuting) -> CommandResult {
        guard let format = disk.fileSystemType.flatMap(VolumeFileSystem.init(name:)) else {
            return CommandResult(outcome: .launchFailed("无法确认文件系统"))
        }
        let args = ["-n", "-k", "--", MountPolicy.executable, action.rawValue, disk.uuid,
                    disk.device, format.displayName, disk.mountPoint]
        return execute("/usr/bin/sudo", args, 45)
    }
}
