import Foundation

extension LoginInventory {
    func checkedForLogin() -> LoginInventory {
        var result = self
        let connected = targets.filter { devicesByUUID[$0.uuid] != nil }
        let groups = Dictionary(grouping: connected) { LoginMountPoint.key($0.path) }
        var conflicts = Set<String>()
        for (uuid, path) in connected {
            if let devices = devicesByUUID[uuid], devices.count > 1 {
                result.issues.append(LoginIssue(uuid: uuid, message: "卷 UUID 冲突：" + devices.joined(separator: "、")))
                conflicts.insert(uuid)
            }
            if let peers = groups[LoginMountPoint.key(path)], peers.count > 1 {
                result.issues.append(LoginIssue(uuid: uuid, message: "目标挂载点冲突：" + path))
                conflicts.insert(uuid)
            }
        }
        result.candidates = candidates.filter { disk in
            guard !conflicts.contains(disk.uuid) else { return false }
            if disk.isMounted, LoginMountPoint.equivalent(disk.currentMount, disk.mountPoint) {
                result.skipped[disk.uuid] = .atTarget
                return false
            }
            do {
                try LoginMountPoint.checkDirectory(disk.mountPoint, mounts: mounts)
                return true
            } catch {
                result.issues.append(LoginIssue(uuid: disk.uuid, message: error.localizedDescription))
                return false
            }
        }
        return result
    }

    // Call on the freshly checked inventory only after the other per-volume prerequisites pass.
    func prepareTarget(for disk: DiskInfo) throws {
        guard candidates.contains(disk), let configured = configuredPathByUUID[disk.uuid],
              try MountPoint.normalize(configured, requireExistingLinks: true,
                  avoidingMount: disk.canUnmount ? disk.currentMount : nil).utf8.elementsEqual(disk.mountPoint.utf8) else {
            throw MountPoint.Invalid(message: "目标挂载点已变化或卷未通过本轮登录检查")
        }
        try LoginMountPoint.checkDirectory(disk.mountPoint, mounts: mounts, create: true)
    }
}

enum LoginMountPoint {
    // A missing target inherits the case rules of the user's home filesystem.
    private static let caseSensitive = pathconf(FileManager.default.homeDirectoryForCurrentUser.path, _PC_CASE_SENSITIVE) == 1

    static func key(_ resolvedPath: String) -> String {
        caseSensitive ? resolvedPath : resolvedPath.folding(options: .caseInsensitive, locale: nil)
    }

    static func equivalent(_ lhs: String, _ rhs: String) -> Bool {
        guard lhs.hasPrefix("/"), rhs.hasPrefix("/") else { return false }
        if lhs.utf8.elementsEqual(rhs.utf8) { return true }
        guard let first = try? MountPoint.resolvedPath(lhs),
              let second = try? MountPoint.resolvedPath(rhs) else { return false }
        return key(first) == key(second)
    }

    static func checkDirectory(_ path: String, mounts: [String: String], create: Bool = false) throws {
        let home = try MountPoint.resolvedPath(FileManager.default.homeDirectoryForCurrentUser.path)
        guard path.hasPrefix(home + "/") else {
            throw MountPoint.Invalid(message: "目标挂载点必须是用户主目录下的子目录")
        }
        let unavailable = MountPoint.Invalid(message: "无法确认目标挂载点是否安全：" + path)
        let target = key(path)
        for (device, raw) in mounts {
            guard raw.hasPrefix("/") else { throw unavailable }
            let mount = key(try MountPoint.resolvedPath(raw))
            if mount == target || mount.hasPrefix(target + "/") ||
                (mount.hasPrefix(key(home) + "/") && target.hasPrefix(mount + "/")) {
                throw MountPoint.Invalid(message: "目标挂载点已被 \(device) 占用：" + path)
            }
        }
        // Open each component relative to the directory we checked. A new symlink must never
        // redirect creation outside the home directory or into another filesystem.
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        var fd = open(home, flags)
        guard fd >= 0 else { throw unavailable }
        defer { if fd >= 0 { close(fd) } }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw unavailable }
        let homeDevice = metadata.st_dev
        for component in path.dropFirst(home.count).unicodeScalars.split(separator: "/") {
            let name = String(component)
            guard name != ".", name != ".." else { throw unavailable }
            guard !create || RestrictedOperation.safeACL(fd) else { throw unavailable }
            var next = openat(fd, name, flags)
            if next < 0 && errno == ENOENT {
                guard create else {
                    guard faccessat(fd, ".", W_OK | X_OK, 0) == 0 else { throw unavailable }
                    return
                }
                guard mkdirat(fd, name, 0o755) == 0 else {
                    throw MountPoint.Invalid(message: "无法创建目标挂载点：" + path)
                }
                next = openat(fd, name, flags)
            }
            guard next >= 0 else { throw unavailable }
            close(fd)
            fd = next
            guard fstat(fd, &metadata) == 0, metadata.st_dev == homeDevice else { throw unavailable }
        }
        guard let dir = fdopendir(fd) else { throw unavailable }
        fd = -1 // closedir now owns the descriptor.
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                guard errno == 0 else { throw unavailable }
                return
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if name != "." && name != ".." { throw MountPoint.Invalid(message: "目标挂载点非空：" + path) }
        }
    }
}
