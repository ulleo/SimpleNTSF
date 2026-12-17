import Foundation

@main
struct PermissionSetupTests {
    static let expectedSHA256 = "96e4f5cdac1b7b0b66112557eca729395bcd20fac0dd2271f96e81d30e602deb"
    static let policy = MountPolicy(uid: getuid(), home: "/Users/alice", targets: ["ID": "/Users/alice/O'Brien 磁盘"])
    static let legacy = "alice ALL=(ALL) NOPASSWD: EXEC: /opt/homebrew/sbin/mount_ntfs, /sbin/mount, /usr/sbin/diskutil"

    static func main() throws {
        let temporary = realpath(FileManager.default.temporaryDirectory.path, nil)!
        defer { free(temporary) }
        let root = URL(fileURLWithPath: String(cString: temporary)).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("Test 'helper'")
        try Data("mock helper, never executed".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let generated = try PermissionConfiguration.generatedContent(username: "alice")
        var authorizationScript = "", install = "", revoke = ""
        let gate = DispatchSemaphore(value: 0)
        let setup = PermissionSetup(helperSHA256: expectedSHA256, username: "alice", helper: helper, execute: { executable, arguments, timeout in
            precondition(executable == "/usr/bin/osascript" && arguments.count == 3 && arguments[0] == "-e")
            authorizationScript = arguments[1]
            install = arguments[2]
            precondition(timeout >= 120, "管理员交互不能使用短查询时限")
            gate.wait()
            return CommandResult(outcome: .exited(0), stdout: Data(generated.utf8))
        }, readStatus: { .missing })
        var result: PermissionSetup.Result?
        setup.configure(policy: policy) { result = $0 }
        setup.revoke { _ in fatalError("授权处理中不能并发撤销") }
        precondition(setup.isConfiguring && result == nil, "等待授权时必须保持忙碌")
        gate.signal()
        wait { result != nil }
        precondition(result == .configured && !setup.isConfiguring && setup.status == .configured)
        precondition(authorizationScript.contains("更改 umt 受限挂载授权"))

        let revoking = PermissionSetup(helperSHA256: expectedSHA256, username: "alice", execute: { _, arguments, _ in
            revoke = arguments[2]
            return CommandResult(outcome: .exited(0), stdout: Data("UMT_REVOKED\n".utf8))
        }, readStatus: { .legacy })
        revoking.revoke { result = $0 }
        wait { !revoking.isConfiguring }
        precondition(result == .revoked && revoking.status == .missing)
        precondition(result?.message == "已撤销 umt 专用授权。")

        let cases: [(CommandResult, String)] = [
            (CommandResult(outcome: .exited(0), stdout: Data("UMT_AUTH_CANCELLED\n".utf8)), "取消"),
            (CommandResult(outcome: .timedOut, processExited: false, outputComplete: false), "未确认"),
            (CommandResult(outcome: .exited(0), stdout: Data(generated.utf8), outputComplete: false), "未确认"),
            (CommandResult(outcome: .launchFailed("missing executable")), "启动失败"),
            (CommandResult(outcome: .exited(1), stderr: Data("installation denied".utf8)), "installation denied"),
            (CommandResult(outcome: .exited(0), stdout: Data(legacy.utf8)), "旧版"),
            (CommandResult(outcome: .exited(0), stdout: Data((generated + legacy).utf8)), "自定义"),
            (CommandResult(outcome: .exited(0)), "缺少"),
            (CommandResult(outcome: .exited(0), stdout: Data(generated.dropLast(4).utf8)), "自定义"),
            (CommandResult(outcome: .exited(0), stdout: Data(generated.replacingOccurrences(of: "alice", with: "mallory").utf8)), "自定义")
        ]
        for (command, diagnostic) in cases {
            let failed = PermissionSetup(helperSHA256: expectedSHA256, username: "alice", helper: helper, execute: { _, _, _ in command }, readStatus: { .configured })
            failed.configure(policy: policy)
            wait { !failed.isConfiguring }
            precondition(failed.result?.success == false && failed.result!.message.contains(diagnostic),
                         "执行异常或不完整回读不能因旧配置存在而成功")
            if command.outcome == .timedOut {
                guard case .unconfirmed = failed.result else { fatalError("超时不能宣称安装没有发生") }
            }
            if diagnostic == "取消" { precondition(failed.result == .cancelled) }
        }
        let invalid = PermissionSetup(helperSHA256: expectedSHA256, username: "alice ALL=(ALL)", helper: helper, execute: { _, _, _ in
            fatalError("不支持的用户名必须在请求授权前拒绝")
        }, readStatus: { .missing })
        invalid.configure(policy: policy)
        wait { !invalid.isConfiguring }
        guard case .failed = invalid.result else { fatalError("用户名不能被静默修改") }

        let original = try Data(contentsOf: helper)
        try Data("different executable before requesting authorization".utf8).write(to: helper)
        let replaced = PermissionSetup(helperSHA256: expectedSHA256, username: "alice", helper: helper, execute: { _, _, _ in
            fatalError("a replaced helper must be rejected before requesting administrator privileges")
        }, readStatus: { .legacy })
        replaced.configure(policy: policy)
        wait { !replaced.isConfiguring }
        guard case .failed = replaced.result else { fatalError("unexpected helper was accepted") }
        try original.write(to: helper)

        // Compile only. Never run AppleScript or authorize a command.
        let compiled = root.appendingPathComponent("compiled.scpt")
        let syntax = CommandRunner().run(executable: "/usr/bin/osacompile",
                                         arguments: ["-o", compiled.path, "-e", authorizationScript], timeout: 10)
        precondition(syntax.success, "授权脚本必须可编译：" + syntax.message)
        for script in [install, revoke] {
            let parse = CommandRunner().run(executable: "/bin/sh", arguments: ["-n", "-c", script], timeout: 5)
            precondition(parse.success, "shell 语法错误：" + parse.message)
        }
        try simulate(root: root, helper: helper, install: install, revoke: revoke, generated: generated)
        print("PermissionSetupTests passed")
    }

    /// Remap only the fixed destination variables. Keep the actual rule, digests and
    /// staged file modes intact. No elevated command or system policy participates.
    static func simulate(root: URL, helper: URL, install: String, revoke: String, generated: String) throws {
        let manager = FileManager.default
        for path in ["private/etc/sudoers.d", "Library/PrivilegedHelperTools"] {
            try manager.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let rules = root.appendingPathComponent("private/etc/sudoers.d")
        let rule = rules.appendingPathComponent("umt")
        let oldRule = rules.appendingPathComponent("simplentfs")
        let dir = root.appendingPathComponent(MountPolicy.directory)
        let installed = root.appendingPathComponent(MountPolicy.executable)
        let approved = root.appendingPathComponent(MountPolicy.file)
        let tools = dir.deletingLastPathComponent()
        let oldDir = tools.appendingPathComponent("com.local.simplentfs")
        let oldHelper = oldDir.appendingPathComponent("SimpleNTFSHelper")
        let oldPolicy = oldDir.appendingPathComponent("mounts.json")
        let oldEntry = "alice ALL=(root) NOPASSWD: NOSETENV: EXEC: /Library/PrivilegedHelperTools/com.local.simplentfs/SimpleNTFSHelper\n"
        let previous = MountPolicy(uid: getuid(), home: policy.home, targets: ["OLD": "/Users/alice/Old"])
        let oldPolicyData = try JSONEncoder().encode(previous)
        let mock = """
        mock_read_as_user() { shift 4; "$@"; }
        mock_user() { echo '\(getuid())'; }
        """
        func run(_ script: String, succeeds: Bool = true) {
            let sandbox = script
                .replacingOccurrences(of: "rule='/private/etc/sudoers.d/umt'", with: "rule='\(rule.path)'")
                .replacingOccurrences(of: "dir='\(MountPolicy.directory)'", with: "dir='\(dir.path)'")
                .replacingOccurrences(of: "directory /private", with: "directory \(root.path)/private")
                .replacingOccurrences(of: "directory /Library", with: "directory \(root.path)/Library")
                .replacingOccurrences(of: "/usr/bin/id -u", with: "mock_user")
                .replacingOccurrences(of: "/usr/bin/sudo ", with: "mock_read_as_user ")
                .replacingOccurrences(of: "/usr/sbin/chown", with: "/usr/bin/true")
                .replacingOccurrences(of: "/usr/sbin/visudo -cf", with: "/bin/test -s")
                .replacingOccurrences(of: "0:[0-7][0145][0145]", with: "\(getuid()):[0-7][0145][0145]")
                .replacingOccurrences(of: "'0:0:755'", with: "'\(getgid()):0:755'")
                .replacingOccurrences(of: "0:0:$2:1", with: "\(getgid()):0:$2:1")
            precondition(sandbox.contains("rule='\(rule.path)'") && sandbox.contains("dir='\(dir.path)'"))
            for forbidden in ["/usr/bin/sudo ", "/usr/sbin/visudo ", "/usr/sbin/chown ", "directory /private\n", "directory /private/etc", "directory /Library"] {
                precondition(!sandbox.contains(forbidden))
            }
            let result = CommandRunner().run(executable: "/bin/sh", arguments: ["-c", mock + "\n" + sandbox], timeout: 10)
            precondition(result.success == succeeds, "隔离脚本返回错误状态：" + result.message)
            if succeeds {
                let output = String(decoding: result.stdout, as: UTF8.self)
                precondition(output == (script == revoke ? "UMT_REVOKED\n" : generated))
            }
        }

        func writeRule(_ contents: String, to file: URL) throws {
            try Data(contents.utf8).write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o440], ofItemAtPath: file.path)
        }
        func createOldGrant() throws {
            try writeRule(oldEntry, to: oldRule)
            try manager.createDirectory(at: oldDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            try Data("previous helper".utf8).write(to: oldHelper)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: oldHelper.path)
            try oldPolicyData.write(to: oldPolicy)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: oldPolicy.path)
        }

        let currentFiles = [rule, installed, approved]
        let oldFiles = [oldRule, oldHelper, oldPolicy]
        let failedPublish = install.replacingOccurrences(of: "\nverify_install \"$dir\" \"$rule\"", with: "\nexit 1")
        run(install)
        let files = try currentFiles.map { try Data(contentsOf: $0) }
        let expectedHelper = try Data(contentsOf: helper)
        let expectedPolicy = try JSONDecoder().decode(MountPolicy.self, from: files[2])
        precondition(files[0] == Data(generated.utf8) && files[1] == expectedHelper && expectedPolicy == policy)
        for name in [".umt.lock", ".simplentfs.lock"] {
            let lock = rules.appendingPathComponent(name)
            try manager.createDirectory(at: lock, withIntermediateDirectories: false)
            run(install, succeeds: false)
            run(revoke, succeeds: false)
            try manager.removeItem(at: lock)
        }
        run(install)
        run(failedPublish, succeeds: false)
        let restored = try currentFiles.map { try Data(contentsOf: $0) }
        precondition(files == restored, "发布失败后必须恢复全部文件")
        try Data("{\"uid\":0}".utf8).write(to: approved)
        run(install, succeeds: false)
        run(revoke, succeeds: false)
        try files[2].write(to: approved)
        try manager.setAttributes([.posixPermissions: 0o666], ofItemAtPath: approved.path)
        run(revoke, succeeds: false)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: approved.path)
        run(revoke)
        precondition(!manager.fileExists(atPath: rule.path) && !manager.fileExists(atPath: dir.path))

        try createOldGrant()
        let originalFiles = try oldFiles.map { try Data(contentsOf: $0) }
        run(failedPublish, succeeds: false)
        let restoredOld = try oldFiles.map { try Data(contentsOf: $0) }
        precondition(restoredOld == originalFiles && !manager.fileExists(atPath: rule.path) && !manager.fileExists(atPath: dir.path),
                     "迁移发布失败后必须按原路径恢复旧授权、助手和策略")
        run(install)
        let migrated = try currentFiles.map { try Data(contentsOf: $0) }
        precondition(migrated == files && !manager.fileExists(atPath: oldRule.path) && !manager.fileExists(atPath: oldDir.path),
                     "迁移后只保留新授权、助手和策略")

        try createOldGrant()
        run(install, succeeds: false)
        run(revoke, succeeds: false)
        let unchanged = try (currentFiles + oldFiles).map { try Data(contentsOf: $0) }
        precondition(unchanged == files + originalFiles, "新旧授权并存时必须保留两套文件")
        try manager.removeItem(at: rule)
        try manager.removeItem(at: dir)
        let customGrant = oldEntry + "# custom"
        try writeRule(customGrant, to: oldRule)
        run(install, succeeds: false)
        run(revoke, succeeds: false)
        let retainedGrant = try oldFiles.map { try Data(contentsOf: $0) }
        precondition(retainedGrant == [Data(customGrant.utf8), originalFiles[1], originalFiles[2]])
        try writeRule(oldEntry, to: oldRule)
        for source in ["sourceRule", "sourceDir"] {
            // Simulate a successful move that left one of the old paths in place.
            let incomplete = revoke.replacingOccurrences(of: "/bin/mv \"$\(source)\"", with: "/usr/bin/true \"$\(source)\"")
            run(incomplete, succeeds: false)
            let restored = try oldFiles.map { try Data(contentsOf: $0) }
            precondition(restored == originalFiles, "旧版授权未完全撤销时须报告失败并恢复原文件")
        }
        run(revoke)
        precondition(!manager.fileExists(atPath: oldRule.path) && !manager.fileExists(atPath: oldDir.path))

        try writeRule(legacy, to: rule)
        run(install, succeeds: false)
        run(revoke, succeeds: false)
        try manager.removeItem(at: rule)

        let original = " \t" + legacy.replacingOccurrences(of: ", ", with: ",\t") + "  "
        try writeRule(original, to: oldRule)
        run(install.replacingOccurrences(of: "/usr/sbin/visudo -cf", with: "/usr/bin/false"), succeeds: false)
        run(install.replacingOccurrences(of: "/usr/bin/base64 -D", with: "/bin/cat"), succeeds: false)
        try Data("changed".utf8).write(to: helper)
        run(install, succeeds: false)
        try expectedHelper.write(to: helper)
        let renamed = root.appendingPathComponent("original-helper")
        try manager.moveItem(at: helper, to: renamed)
        try manager.createSymbolicLink(at: helper, withDestinationURL: renamed)
        run(install, succeeds: false)
        try manager.removeItem(at: helper)
        try manager.moveItem(at: renamed, to: helper)
        let beforeMigration = try String(contentsOf: oldRule, encoding: .utf8)
        precondition(beforeMigration == original, "授权期间助手或策略变化时必须保留旧规则")
        run(install)
        precondition(!manager.fileExists(atPath: oldRule.path))
        run(revoke)
        try manager.removeItem(at: tools)
        try writeRule(legacy, to: oldRule)
        run(revoke)
        precondition(!manager.fileExists(atPath: oldRule.path) && !manager.fileExists(atPath: tools.path),
                     "removing an old rule must not require or create a helper parent")
        try manager.createDirectory(at: tools, withIntermediateDirectories: false)
        try writeRule(legacy.replacingOccurrences(of: "EXEC:", with: "NOEXEC:"), to: oldRule)
        run(revoke)
        for custom in [generated, legacy + "\n# custom", legacy + "\0", legacy.replacingOccurrences(of: "alice", with: "bob"),
                       generated + legacy, "%admin ALL=(ALL) NOPASSWD: /usr/sbin/diskutil"] {
            try writeRule(custom, to: oldRule)
            run(install, succeeds: false)
            run(revoke, succeeds: false)
            let retained = try String(contentsOf: oldRule, encoding: .utf8)
            precondition(retained == custom, "不得覆盖或删除其他用户和未知规则")
        }
        try manager.removeItem(at: oldRule)
        try manager.createSymbolicLink(at: oldRule, withDestinationURL: helper)
        run(install, succeeds: false)
        run(revoke, succeeds: false)
    }

    static func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
        precondition(condition(), "权限操作必须有界结束")
    }
}
