import Foundation

@main
struct PermissionsTests {
    static func main() throws {
        let generated = try PermissionConfiguration.generatedContent(username: "alice")
        precondition(generated == "alice ALL=(root) NOPASSWD: NOSETENV: EXEC: /Library/PrivilegedHelperTools/com.local.simplentfs/SimpleNTFSHelper\n")
        let evaluate = { PermissionConfiguration.status(content: $0, username: "alice") }
        precondition(evaluate(generated) == .configured)
        precondition(evaluate("\t" + generated.replacingOccurrences(of: " ", with: "  \t")) == .configured)

        let legacy = "alice ALL=(ALL) NOPASSWD: EXEC: /opt/homebrew/sbin/mount_ntfs, /sbin/mount, /usr/sbin/diskutil"
        for old in [
            legacy, legacy.replacingOccurrences(of: "EXEC:", with: "NOEXEC:"),
            "alice ALL=(ALL) NOPASSWD: NOEXEC: /opt/homebrew/sbin/mount_ntfs, /usr/sbin/diskutil\n",
            "  alice  ALL = (ALL)  NOPASSWD: NOEXEC:\t/opt/homebrew/bin/ntfs-3g,/usr/sbin/diskutil   "
        ] {
            precondition(evaluate(old) == .legacy, "旧授权需要管理员确认后迁移")
            precondition(evaluate(old.replacingOccurrences(of: "alice", with: "mallory")) == .unsupported)
        }

        for unsupported in [
            generated.replacingOccurrences(of: "(root)", with: "(ALL)"),
            generated.replacingOccurrences(of: "alice", with: "%admin"),
            generated.replacingOccurrences(of: "alice", with: "mallory"),
            generated.replacingOccurrences(of: "NOSETENV:", with: "SETENV:"),
            generated.replacingOccurrences(of: "NOSETENV:", with: ""),
            generated.replacingOccurrences(of: "NOPASSWD:", with: "PASSWD:"),
            generated.replacingOccurrences(of: "EXEC:", with: "NOEXEC:"),
            generated.replacingOccurrences(of: MountPolicy.executable, with: "/sbin/mount"),
            generated.replacingOccurrences(of: MountPolicy.executable, with: MountPolicy.executable + ", /usr/sbin/diskutil"),
            generated.replacingOccurrences(of: "Helper", with: "Helper*"),
            generated + generated, generated + legacy, legacy + "\n" + generated,
            legacy + " # custom", legacy + "\0", generated + "\n#include /etc/other",
            "Defaults noexec\n" + generated, "alice ALL=(ALL) NOPASSWD: ALL"
        ] {
            precondition(evaluate(unsupported) == .unsupported, "不能将自定义规则识别为专用规则")
        }
        for invalid in ["", "ALL", "ADMINS", "%admin", "alice\n", "alice=ALL", "alice ALL=(ALL)"] {
            precondition((try? PermissionConfiguration.generatedContent(username: invalid)) == nil)
        }
        let hyphenated = try PermissionConfiguration.generatedContent(username: "john-doe")
        precondition(hyphenated.hasPrefix("john-doe ALL="), "保留实际用户名，不能删掉连字符")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("sudoers-sample")
        func status() -> PermissionConfiguration.Status { PermissionConfiguration.status(fileURL: config, username: "alice") }
        precondition(status() == .missing)
        try generated.write(to: config, atomically: true, encoding: .utf8)
        precondition(status() == .configured)
        try legacy.write(to: config, atomically: true, encoding: .utf8)
        precondition(status() == .legacy)
        try Data([0xff]).write(to: config)
        precondition(status() == .unreadable)
        precondition(PermissionConfiguration.status(fileURL: directory, username: "alice") == .unreadable)
        let link = directory.appendingPathComponent("broken-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")
        precondition(PermissionConfiguration.status(fileURL: link, username: "alice") == .unreadable,
                     "不可读取的文件必须与从未配置区分")
        print("PermissionsTests passed")
    }
}
