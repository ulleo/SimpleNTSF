import Darwin
import Foundation

enum NTFSDriver {
    static let executable = MountPolicy.directory + "/mount_ntfs"
    static let files = ["mount_ntfs", "ntfs-3g", "libntfs-3g.91.dylib", "libintl.8.dylib"]
    static let missing = "NTFS 挂载程序不可用，请在“设置与权限”中核对授权"
    static let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/root", "LC_ALL": "en_US.UTF-8"]
    private static let fuse = "/Library/Filesystems/macfuse.fs/Contents/"
    private static let mountTool = fuse + "Resources/mount_macfuse"

    static func mountArguments(target: String, device: String) -> [String] {
        // Let mount_ntfs supply the mount options, as in v1.3.0.
        ["/dev/" + device, target]
    }

    static func preflight(uid: uid_t) -> String? {
        // The Homebrew script identifies the owner through /dev/console.
        var console = stat()
        guard stat("/dev/console", &console) == 0, console.st_uid == uid else {
            return "无法确认当前登录用户与 NTFS 授权用户一致"
        }
        guard files.allSatisfy({ trusted(MountPolicy.directory + "/" + $0) }),
              access(executable, X_OK) == 0 else { return missing }
        let tools = [mountTool, fuse + "Resources/load_macfuse"]
        guard tools.allSatisfy({ trusted($0) && access($0, X_OK) == 0 }),
              trusted("/usr/local/lib/libfuse.2.dylib"),
              trusted(fuse + "Frameworks/MFMount.framework/Versions/A/MFMount") else {
            return "macFUSE 未安装或文件权限不安全，请检查 macFUSE"
        }
        return probeLaunch()
    }

    // The wrapper's version query never launches macFUSE. Probe both without a
    // device before allowing a remount to detach the original volume.
    static func probeLaunch(execute: CommandExecuting = {
        CommandRunner().run(executable: $0, arguments: $1, timeout: $2, environment: environment)
    }) -> String? {
        let probe = execute(executable, ["--version"], 5)
        guard probe.success, String(decoding: probe.stdout + probe.stderr, as: UTF8.self).contains("external FUSE") else {
            return "mount_ntfs 预检失败，请检查 macFUSE 和挂载授权"
        }
        // macFUSE 5.5 prints its version followed by usage and exits with EX_USAGE.
        let tool = execute(mountTool, ["-v"], 5)
        guard tool.processExited, tool.outputComplete,
              tool.outcome == .exited(0) || tool.outcome == .exited(EX_USAGE),
              String(decoding: tool.stdout + tool.stderr, as: UTF8.self).contains("macFUSE mount version ") else {
            return "无法确认 macFUSE 挂载工具能正常启动，已停止操作"
        }
        return nil
    }

    // Check each component before descending, including /usr/local, which
    // may be writable by the Homebrew user on some Macs.
    private static func trusted(_ path: String) -> Bool {
        var current = ""
        for name in path.split(separator: "/") {
            current += "/" + name
            let fd = open(current, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
                  info.st_mode & S_IFMT == (current == path ? S_IFREG : S_IFDIR),
                  RestrictedOperation.safeACL(fd) else { return false }
        }
        return true
    }
}
