import Foundation

@main
struct ConfigurationUpgradeTests {
    static func main() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        let old = home.appendingPathComponent(".SimpleNTFS")
        let current = home.appendingPathComponent(".umt")
        let config = current.appendingPathComponent("volumes.conf")
        let previous = old.appendingPathComponent("ntfs-disks.conf")
        let contents = Data("# 原始注释\r\nABCDEF12-1234-1234-1234-123456789ABC:~/Mounted/A: B  \r\n".utf8)

        func prepare() throws { try ConfigurationUpgrade.prepare(in: home) }
        func expectFailure() {
            do { try prepare(); fatalError("不应覆盖冲突的配置或在任务中途迁移") }
            catch {}
        }
        try prepare()
        precondition(!fm.fileExists(atPath: old.path) && !fm.fileExists(atPath: current.path))
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        try contents.write(to: previous)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: previous.path)
        let state = ["login.plist", "login-notice.plist", "ABCDEF12-1234-1234-1234-123456789ABC.lock"]
        for name in state { try Data(name.utf8).write(to: old.appendingPathComponent(name)) }
        let lock = open(old.appendingPathComponent("login-run.lock").path, O_RDWR | O_CREAT | O_EXLOCK, 0o600)
        precondition(lock >= 0)
        expectFailure()
        close(lock)
        precondition(fm.fileExists(atPath: previous.path) && !fm.fileExists(atPath: current.path))
        try prepare()
        try prepare()
        let migrated = try Data(contentsOf: config)
        let attributes = try fm.attributesOfItem(atPath: config.path)
        precondition(migrated == contents && attributes[.posixPermissions] as? Int == 0o600)
        precondition(!fm.fileExists(atPath: old.path))
        for name in state {
            let data = try Data(contentsOf: current.appendingPathComponent(name))
            precondition(data == Data(name.utf8))
        }
        print("PASS: 迁移保留配置原文、权限、登录状态、通知和卷锁，正在运行的任务不会被打断")

        try fm.moveItem(at: config, to: current.appendingPathComponent("ntfs-disks.conf"))
        try prepare()
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        try Data("old".utf8).write(to: previous)
        try prepare()
        let preferred = try Data(contentsOf: config)
        let retained = try Data(contentsOf: previous)
        precondition(preferred == contents && retained == Data("old".utf8))
        try fm.removeItem(at: config)
        expectFailure()
        try fm.removeItem(at: current)
        let conflict = old.appendingPathComponent("volumes.conf")
        try Data("keep".utf8).write(to: conflict)
        expectFailure()
        try fm.removeItem(at: conflict)
        try fm.createSymbolicLink(at: current, withDestinationURL: old)
        expectFailure()
        let unchanged = try Data(contentsOf: previous)
        precondition(unchanged == retained && !fm.fileExists(atPath: conflict.path))
        print("PASS: 可续接中断的迁移，保留已有配置并拒绝目录冲突和符号链接")
    }
}
