import Foundation

/// The same path rules apply to saved configuration, editing and mounting.
enum MountPoint {
    struct Invalid: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func resolvedPath(_ path: String) throws -> String {
        try resolve((path as NSString).expandingTildeInPath, depth: 0)
    }

    private struct SourceMount {
        let path: String
        let root: stat?
        let dependent: String

        init(_ mount: String, dependent: String) throws {
            guard mount.hasPrefix("/") else { throw Invalid(message: "无法确认待卸载卷的实际挂载点") }
            self.dependent = dependent
            path = try resolvedPath(mount)
            var info = stat()
            root = stat(path, &info) == 0 ? info : nil
        }

        func matches(_ component: String) -> Bool {
            if path == "/" || path == component { return true }
            // Compare directory identity too. Another spelling may reach the same mount root.
            guard let root = root else { return path.caseInsensitiveCompare(component) == .orderedSame }
            var info = stat()
            return lstat(component, &info) == 0 && root.st_dev == info.st_dev && root.st_ino == info.st_ino
        }
    }

    // Resolve each existing ancestor before appending nonexistent children. Foundation's
    // resolvingSymlinksInPath alone leaves symlinks unresolved when the final path is absent.
    private static func resolve(_ path: String, depth: Int, requireExistingLinks: Bool = false,
                                avoidingMount: SourceMount? = nil,
                                beforeAccess: ((String) throws -> Void)? = nil) throws -> String {
        guard depth < 40 else { throw Invalid(message: "挂载点包含循环符号链接") }
        var result = URL(fileURLWithPath: "/")
        // A combining mark at the start of a filename can join "/" into one Swift Character.
        for component in path.unicodeScalars.split(separator: "/") {
            let part = String(component)
            if part == "." { continue }
            if part == ".." { result.deleteLastPathComponent(); continue }
            let parent = result
            result.appendPathComponent(part, isDirectory: false)
            try beforeAccess?(result.path)
            // A later symlink or ".." may leave the volume, but this step still needs it to be mounted.
            if let mount = avoidingMount, mount.matches(result.path) {
                throw Invalid(message: mount.dependent + "的路径依赖待卸载的卷，请改用独立路径：" + mount.path)
            }
            if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: result.path) {
                let target = destination.hasPrefix("/") ? destination : parent.path + "/" + destination
                // Check each destination component before fileExists can follow the link onto a stalled volume.
                let resolved = try resolve(target, depth: depth + 1, requireExistingLinks: requireExistingLinks,
                    avoidingMount: avoidingMount, beforeAccess: beforeAccess)
                if requireExistingLinks && !FileManager.default.fileExists(atPath: result.path) {
                    throw Invalid(message: "无法确认挂载点的符号链接有效：" + result.path)
                }
                result = URL(fileURLWithPath: resolved, isDirectory: false)
            }
        }
        return result.path
    }

    // A remount must be able to reread the configuration after the original mount disappears.
    static func checkConfigurationFile(_ path: String, avoidingMount mount: String) throws {
        _ = try resolve(path, depth: 0, avoidingMount: SourceMount(mount, dependent: "挂载配置文件"))
    }

    private static func validateConfigurationPath(_ path: String) throws {
        guard !path.isEmpty, !path.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else {
            throw Invalid(message: "请填写有效的目标挂载点，不能包含换行或空字符")
        }
    }

    static func normalize(_ path: String, requireExistingLinks: Bool = false,
                          avoidingMount: String? = nil, beforeAccess: ((String) throws -> Void)? = nil) throws -> String {
        try validateConfigurationPath(path)
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { throw Invalid(message: "挂载点必须为绝对路径或 ~/ 开头的路径") }
        let resolved = try resolve(expanded, depth: 0, requireExistingLinks: requireExistingLinks,
                                   avoidingMount: avoidingMount.map { try SourceMount($0, dependent: "目标挂载点") },
                                   beforeAccess: beforeAccess)
        try validateConfigurationPath(resolved)
        for prefix in Constants.forbiddenMountPrefixes {
            if contains(resolved, in: try resolvedPath(prefix)) {
                throw Invalid(message: "不允许挂载到系统目录：\(prefix)")
            }
        }
        let home = try resolvedPath(FileManager.default.homeDirectoryForCurrentUser.path)
        guard contains(resolved, in: home) else {
            throw Invalid(message: "挂载点必须位于用户目录下：\(home)")
        }
        var ancestor = URL(fileURLWithPath: resolved)
        while ancestor.path != "/" {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: ancestor.path, isDirectory: &directory) {
                guard directory.boolValue else { throw Invalid(message: "挂载点或其父路径已存在但不是目录") }
                break
            }
            ancestor.deleteLastPathComponent()
        }
        return resolved
    }

    private static func contains(_ path: String, in directory: String) -> Bool {
        path == directory || path.hasPrefix(directory + "/")
    }
}
