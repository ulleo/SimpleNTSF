import CryptoKit
import Darwin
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

        if ProcessInfo.processInfo.environment["UMT_TEST_LOCAL_DRIVER"] == "1", NTFSInstallation.supported {
            var prepared = false
            let local = PermissionSetup(helperSHA256: expectedSHA256, username: "alice", helper: helper,
                execute: { executable, arguments, _ in
                    precondition(executable == "/usr/bin/osascript")
                    prepared = NTFSDriver.files.allSatisfy { arguments[2].contains("digest \"$1/" + $0 + "\"") }
                    return CommandResult(outcome: .exited(0), stdout: Data(generated.utf8))
                }, readStatus: { .missing })
            local.configure(policy: policy, includeNTFS: true)
            wait { !local.isConfiguring }
            precondition(prepared && local.result == .configured, local.result?.message ?? "NTFS 授权准备未完成")
        }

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
        mock_remove_driver() {
            case "$1" in */old/mount_ntfs) return 1 ;; *) /bin/rm -f "$1" ;; esac
        }
        """
        @discardableResult
        func run(_ script: String, succeeds: Bool = true, cleanupIncomplete: Bool = false) -> CommandResult {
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
                let expected = script.contains(PermissionScript.revoked) ? "UMT_REVOKED\n" : generated
                precondition(output == expected + (cleanupIncomplete ? "UMT_CLEANUP_INCOMPLETE\n" : ""))
            }
            return result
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
        func failingPublish(_ script: String) -> String {
            script.replacingOccurrences(of: "\nverify_install \"$dir\" \"$rule\"", with: "\nexit 1")
        }
        let failedPublish = failingPublish(install)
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

        let driverFolder = root.appendingPathComponent("Driver 'source'")
        try manager.createDirectory(at: driverFolder, withIntermediateDirectories: false)
        let driverFiles = NTFSDriver.files.map { dir.appendingPathComponent($0) }
        var digests = [String: String]()
        var update = install
        for name in NTFSDriver.files {
            let source = driverFolder.appendingPathComponent(name)
            let bytes = Data("mock \(name)".utf8)
            try bytes.write(to: source)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            digests[name] = digest
            // Only the isolated update script accepts these mock files in place of the pinned build.
            let pinned = NTFSInstallation.preparedDigests[name]!
            precondition(update.contains(pinned))
            update = update.replacingOccurrences(of: pinned, with: digest)
        }
        let withDriver = try PermissionScript.make(username: "alice", helper: helper, expectedSHA256: expectedSHA256,
                                                   policy: previous, driverFolder: driverFolder, driver: digests)
        run(install)
        precondition(!driverFiles.contains { manager.fileExists(atPath: $0.path) })
        let wrapper = driverFolder.appendingPathComponent("mount_ntfs")
        let installedWrapper = dir.appendingPathComponent("mount_ntfs")
        let originalWrapper = try Data(contentsOf: wrapper)
        try Data("replaced".utf8).write(to: wrapper)
        run(withDriver, succeeds: false)
        precondition(!manager.fileExists(atPath: installedWrapper.path))
        try originalWrapper.write(to: wrapper)
        run(withDriver)
        let sourceCopies = try NTFSDriver.files.map { try Data(contentsOf: driverFolder.appendingPathComponent($0)) }
        let installedCopies = try driverFiles.map { try Data(contentsOf: $0) }
        precondition(installedCopies == sourceCopies)

        func rejectWithoutChanges(_ script: String) {
            let paths = currentFiles + driverFiles
            let before = paths.map { try? Data(contentsOf: $0) }
            run(script, succeeds: false)
            let after = paths.map { try? Data(contentsOf: $0) }
            precondition(after == before, "更新失败须保留原授权、助手、挂载配置及现有 NTFS 文件")
        }
        for file in driverFiles { try manager.removeItem(at: file) }
        rejectWithoutChanges(update)
        let damagedMarker = try JSONSerialization.data(withJSONObject: ["uid": getuid(), "ntfsInstalled": "true"])
        try damagedMarker.write(to: approved)
        rejectWithoutChanges(update)
        run(withDriver)
        for file in driverFiles {
            try Data("damaged".utf8).write(to: file)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            rejectWithoutChanges(update)
            try manager.removeItem(at: file)
            rejectWithoutChanges(update)
            try manager.copyItem(at: driverFolder.appendingPathComponent(file.lastPathComponent), to: file)
        }
        try manager.removeItem(at: installedWrapper)
        try manager.createSymbolicLink(at: installedWrapper, withDestinationURL: wrapper)
        rejectWithoutChanges(update)
        let link = try manager.destinationOfSymbolicLink(atPath: installedWrapper.path)
        precondition(link == wrapper.path)
        run(withDriver)
        let sourceAfterReplacement = try Data(contentsOf: wrapper)
        let replacement = try manager.attributesOfItem(atPath: installedWrapper.path)
        precondition(sourceAfterReplacement == originalWrapper && replacement[.type] as? FileAttributeType == .typeRegular)

        try manager.removeItem(at: installedWrapper)
        try manager.createDirectory(at: installedWrapper, withIntermediateDirectories: false)
        run(withDriver, succeeds: false)
        run(revoke, succeeds: false)
        try manager.removeItem(at: installedWrapper)
        precondition(mkfifo(installedWrapper.path, 0o600) == 0)
        run(withDriver, succeeds: false)
        run(revoke, succeeds: false)
        try manager.removeItem(at: installedWrapper)
        run(withDriver)

        try manager.setAttributes([.posixPermissions: 0o777], ofItemAtPath: installedWrapper.path)
        rejectWithoutChanges(update)
        try manager.removeItem(at: driverFiles[1])
        try manager.createSymbolicLink(at: driverFiles[1], withDestinationURL: wrapper)
        run(revoke)
        let sourceAfterRevocation = try Data(contentsOf: wrapper)
        precondition(sourceAfterRevocation == originalWrapper && !manager.fileExists(atPath: dir.path))
        run(withDriver)
        // An older policy lacks the marker. Discover the files, then record it on renewal.
        try oldPolicyData.write(to: approved)
        rejectWithoutChanges(failingPublish(update))
        run(update)
        let updated = try (currentFiles + driverFiles).map { try Data(contentsOf: $0) }
        let updatedPolicy = try JSONDecoder().decode(MountPolicy.self, from: updated[2])
        let record = try JSONSerialization.jsonObject(with: updated[2]) as? [String: Any]
        precondition(updated.prefix(2) == files.prefix(2) && updatedPolicy == policy && record?["ntfsInstalled"] as? Bool == true &&
                     Array(updated.dropFirst(3)) == installedCopies, "仅更新挂载配置时须保留完整的 NTFS 文件")

        try Data("previous version".utf8).write(to: installedWrapper)
        rejectWithoutChanges(update)
        run(withDriver)
        let replacedCopies = try driverFiles.map { try Data(contentsOf: $0) }
        precondition(replacedCopies == sourceCopies, "显式安装应使用重新校验的 NTFS 文件替换旧版")
        func remainingWork() throws -> URL {
            let work = try manager.contentsOfDirectory(at: tools, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".umt.") }
            precondition(work.count == 1)
            return work[0]
        }
        for script in [update, revoke] {
            let failingCleanup = script.replacingOccurrences(of: #"/bin/rm -f "$item/$name""#, with: #"mock_remove_driver "$item/$name""#)
            let command = run(failingCleanup, cleanupIncomplete: true)
            let work = try remainingWork()
            let leftovers = try manager.contentsOfDirectory(atPath: work.appendingPathComponent("old").path)
            precondition(leftovers == ["mount_ntfs"], "应继续清理其他驱动文件")
            for name in [".umt.lock", ".simplentfs.lock"] {
                precondition(!manager.fileExists(atPath: rules.appendingPathComponent(name).path))
            }
            try manager.removeItem(at: work)
            let setup = PermissionSetup(helperSHA256: expectedSHA256, username: "alice", helper: helper,
                execute: { _, _, _ in command }, readStatus: { .unreadable })
            if script == revoke { setup.revoke() } else { setup.configure(policy: policy) }
            wait { !setup.isConfiguring }
            precondition(setup.status == (script == revoke ? .missing : .configured))
            precondition(setup.result == .cleanupIncomplete(revoked: script == revoke))
        }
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
        try manager.removeItem(at: oldRule)

        run(withDriver)
        let beforeRollback = try (currentFiles + driverFiles).map { try Data(contentsOf: $0) }
        let brokenRollback = failingPublish(update).replacingOccurrences(
            of: #"/bin/mv "$work/old" "$sourceDir""#, with: "/usr/bin/false")
        let failed = run(brokenRollback, succeeds: false)
        let backup = try remainingWork().appendingPathComponent("old")
        let backupFiles = [rules.appendingPathComponent(".umt.lock/old")] +
            ([installed, approved] + driverFiles).map { backup.appendingPathComponent($0.lastPathComponent) }
        let preserved = try backupFiles.map { try Data(contentsOf: $0) }
        precondition(preserved == beforeRollback && failed.message.contains("恢复未完成"), "恢复失败须保留原授权备份并提示管理员")
    }

    static func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
        precondition(condition(), "权限操作必须有界结束")
    }
}
