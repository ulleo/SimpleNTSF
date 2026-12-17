import Darwin
import Foundation

/// Runs in the single-request privileged helper. Only the administrator's snapshot is authoritative.
enum RestrictedOperation {
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    static func perform(arguments: [String], policy: MountPolicy, execute: @escaping CommandExecuting,
                        ntfsPreflight: (uid_t) -> String? = NTFSDriver.preflight) -> CommandResult {
        guard let verb = arguments.first, let action = MountAccess.Action(rawValue: verb),
              arguments.count == (action.requiresSource ? 6 : 5),
              UUID(uuidString: arguments[1])?.uuidString == arguments[1], validDevice(arguments[2]),
              let format = VolumeFileSystem.allCases.first(where: { $0.displayName == arguments[3] }) else {
            return denied("受限操作参数无效")
        }
        let uuid = arguments[1], device = arguments[2], target = arguments[4]
        guard policy.uid != 0, policy.targets[uuid]?.utf8.elementsEqual(target.utf8) == true,
              validPath(policy.home), validPath(target), target.utf8.starts(with: (policy.home + "/").utf8) else {
            return denied("卷 UUID 或目标挂载点未经管理员批准，请重新配置权限")
        }
        // mount_ntfs copies this value into a comma-separated volname option.
        if action != .unmount && format == .ntfs && target.utf8.contains(where: { $0 == 44 || $0 == 92 }) {
            return denied("NTFS 目标挂载点不能包含逗号或反斜杠")
        }

        // Hold the existing directory across discovery. A fresh walk below must reach this same inode.
        let original = action == .unmount ? -1 : open(target, directoryFlags)
        guard action == .unmount || original >= 0 || (action == .check && errno == ENOENT) else {
            return denied("目标挂载点不存在或包含符号链接")
        }
        defer { if original >= 0 { close(original) } }
        // The driver probe can take seconds. Discover the physical origin and recheck the
        // selected volume only afterwards, while keeping the original target pinned.
        if action != .unmount, format == .ntfs, let reason = ntfsPreflight(policy.uid) {
            return denied(reason)
        }
        let query = VolumeQuery { executable, args, timeout in
            guard executable == Constants.diskUtilPath,
                  args == ["list", "-plist"] || args == ["apfs", "list", "-plist"] ||
                  (args.count == 3 && args.prefix(2) == ["info", "-plist"] && validDevice(args[2])) else {
                return denied("磁盘查询参数无效")
            }
            return execute(executable, args, timeout)
        }
        let timing = VolumeQuery.LoginTiming(now: { ProcessInfo.processInfo.systemUptime },
            sleep: Thread.sleep(forTimeInterval:), isCancelled: { false }, recheckDevice: device)
        let inventory = query.identifyLoginVolumes(timing: timing, requirePhysical: true) {
            LoginInventory(targets: [(uuid, target)])
        }
        if inventory.recheckTimedOut { return CommandResult(outcome: .volumeQueryTimedOut) }
        guard inventory.devicesByUUID[uuid] == [device], inventory.issues.isEmpty,
              let disk = inventory.candidates.first, disk.device == device, disk.fileSystemType == format.displayName else {
            return denied("无法确认唯一的外置卷、设备标识和文件系统")
        }
        guard action == .check || (action == .mount ? disk.canMount : disk.canUnmount) else {
            return denied("卷的实际挂载状态已变化")
        }
        // Both spellings come from diskutil. Do not follow an arbitrary caller's path as root.
        if action.requiresSource && !arguments[5].utf8.elementsEqual(disk.currentMount.utf8) {
            return denied("实际挂载点已变化，请刷新后重试")
        }
        var fd = action == .unmount ? -1 : open(policy.home, directoryFlags)
        defer { if fd >= 0 { close(fd) } }
        guard !conflicts(disk, inventory: inventory, policy: policy, homeFD: fd) else {
            return denied("实际挂载点或目标挂载点冲突")
        }
        if action == .unmount { return unmount(device, execute: execute) }
        if format != .ntfs && access(format.mountExecutable, X_OK) != 0 {
            return denied("系统挂载程序不可用")
        }
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, safeDirectory(info, uid: policy.uid), safeACL(fd) else {
            return denied("无法确认用户主目录的归属及权限")
        }
        let homeDevice = info.st_dev
        let suffix = target.unicodeScalars.dropFirst(policy.home.unicodeScalars.count + 1)
        let names = suffix.split(separator: "/")
        for (index, name) in names.enumerated() {
            let next = openat(fd, String(name), directoryFlags)
            if next < 0 && errno == ENOENT && action == .check && original < 0 {
                // Only the unprivileged app can create missing components before the next request.
                return info.st_mode & S_IWUSR != 0 ? CommandResult(outcome: .exited(0)) : denied("目标目录不可写")
            }
            guard next >= 0 else { return denied("无法安全打开目标挂载点") }
            close(fd)
            fd = next
            guard fstat(fd, &info) == 0, info.st_dev == homeDevice,
                  safeDirectory(info, uid: policy.uid, leaf: index == names.count - 1), safeACL(fd) else {
                return denied("目标挂载点路径的归属、权限或文件系统不安全")
            }
        }
        var before = stat()
        guard fstat(original, &before) == 0, before.st_dev == info.st_dev, before.st_ino == info.st_ino,
              emptyDirectory(fd) else { return denied("目标挂载点已变化、非空或无法读取") }
        if format == .ntfs && !currentNTFSTarget(target, pinned: before, uid: policy.uid) {
            return denied("NTFS 目标挂载点已变化、非空或无法读取")
        }
        switch action {
        case .check: return CommandResult(outcome: .exited(0))
        case .remountUnmount, .unmount: return unmount(device, execute: execute)
        case .mount:
            // All drivers inherit the checked directory. The NTFS wrapper uses
            // the approved absolute path for volname and checks it against ".".
            let cwd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard cwd >= 0 else { return denied("无法保存工作目录") }
            defer { _ = fchdir(cwd); close(cwd) }
            guard fchdir(fd) == 0 else { return denied("无法进入目标挂载点") }
            if format == .ntfs {
                return execute(format.mountExecutable, NTFSDriver.mountArguments(target: target, device: device), 15)
            }
            return execute(format.mountExecutable, ["-o", "nofollow,nodev,nosuid", "/dev/" + device, "."], 15)
        }
    }

    // Reopen the full path without following any symlink. The independent file
    // description also starts the second emptiness check at offset zero.
    static func currentNTFSTarget(_ target: String, pinned: stat, uid: uid_t) -> Bool {
        let fd = open(target, directoryFlags)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var current = stat()
        return fstat(fd, &current) == 0 &&
            pinned.st_dev == current.st_dev && pinned.st_ino == current.st_ino &&
            safeDirectory(current, uid: uid, leaf: true) && safeACL(fd) && emptyDirectory(fd)
    }

    private static func unmount(_ device: String, execute: CommandExecuting) -> CommandResult {
        execute(Constants.diskUtilPath, ["unmount", "/dev/" + device], 10)
    }

    private static func denied(_ reason: String) -> CommandResult {
        CommandResult(outcome: .exited(1), stderr: Data(reason.utf8))
    }

    private static func validDevice(_ device: String) -> Bool {
        device.range(of: #"\Adisk[0-9]+(?:s[0-9]+)*\z"#, options: .regularExpression) != nil
    }

    private static func validPath(_ path: String) -> Bool {
        path.utf8.first == 47 && path.utf8.count < MAXPATHLEN &&
        !path.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) &&
        path.unicodeScalars.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func safeDirectory(_ info: stat, uid: uid_t, leaf: Bool = false) -> Bool {
        // Legacy installs may have left the final empty mount directory owned by root.
        guard info.st_mode & S_IFMT == S_IFDIR else { return false }
        if leaf && info.st_uid == 0 { return info.st_mode & 0o7777 == 0o755 }
        return info.st_uid == uid && info.st_mode & S_IXUSR != 0 && info.st_mode & (S_IWGRP | S_IWOTH) == 0
    }

    static func safeACL(_ fd: Int32) -> Bool {
        // Darwin reports ENOENT for an open directory with no extended ACL.
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard acl_valid(acl) == 0 else { return false }
        let readOnly = acl_permset_mask_t(ACL_LIST_DIRECTORY.rawValue | ACL_SEARCH.rawValue |
            ACL_READ_ATTRIBUTES.rawValue | ACL_READ_EXTATTRIBUTES.rawValue | ACL_READ_SECURITY.rawValue |
            ACL_SYNCHRONIZE.rawValue)
        var entry: acl_entry_t?
        var index = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, index, &entry) == 0 {
            index = ACL_NEXT_ENTRY.rawValue
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(entry, &tag) == 0 else { return false }
            if tag == ACL_EXTENDED_DENY { continue }
            var permissions: acl_permset_mask_t = 0
            guard tag == ACL_EXTENDED_ALLOW, acl_get_permset_mask_np(entry, &permissions) == 0,
                  permissions & ~readOnly == 0 else { return false }
        }
        // Darwin uses EINVAL to signal the end of a validated ACL.
        return errno == EINVAL
    }

    private static func emptyDirectory(_ fd: Int32) -> Bool {
        let copy = dup(fd)
        guard copy >= 0 else { return false }
        guard let dir = fdopendir(copy) else { close(copy); return false }
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let entry = readdir(dir) else { return errno == 0 }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
            }
            if name != "." && name != ".." { return false }
        }
    }

    private static func conflicts(_ disk: DiskInfo, inventory: LoginInventory, policy: MountPolicy,
                                  homeFD: Int32) -> Bool {
        // Compare components, including Unicode aliases and the Data volume's firmlink spelling.
        // These keys can only reject an operation. Approval always requires exact UTF-8 above.
        let sensitive = homeFD >= 0 && fpathconf(homeFD, _PC_CASE_SENSITIVE) == 1
        func key(_ path: String) -> [String] {
            let value = sensitive ? path : path.folding(options: .caseInsensitive, locale: nil)
            let parts = value.unicodeScalars.split(separator: "/").map(String.init)
            let data = sensitive ? ["System", "Volumes", "Data"] : ["system", "volumes", "data"]
            return parts.starts(with: data) ? Array(parts.dropFirst(3)) : parts
        }
        let target = key(disk.mountPoint), source = key(disk.currentMount), home = key(policy.home)
        if disk.isMounted {
            guard validPath(disk.currentMount), !home.starts(with: source) else { return true }
            if inventory.mounts.contains(where: { $0.key != disk.device && key($0.value).starts(with: source) }) {
                return true
            }
        }
        guard homeFD >= 0 else { return false }
        for path in inventory.mounts.values {
            guard path.utf8.first == 47 else { return true }
            let mount = key(path)
            if mount.starts(with: target) || (mount.count > home.count && target.starts(with: mount)) { return true }
        }
        return policy.targets.contains { uuid, path in
            uuid != disk.uuid && inventory.devicesByUUID[uuid] != nil && key(path) == target
        }
    }
}
