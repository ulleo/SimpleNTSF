import Darwin
import Foundation

/// Recognize only umt's dedicated rule. Runtime authorization still depends on sudo.
enum PermissionConfiguration {
    enum Status: Equatable {
        case missing
        case unreadable
        case incomplete(missingCommands: [String])
        case unsupported
        case legacy
        case configured

        var message: String {
            switch self {
            case .missing: return "尚未配置免密码权限"
            case .unreadable: return "无法读取权限配置，权限状态未确认"
            case .incomplete(let missing): return "权限配置缺少或不兼容：" + missing.joined(separator: "、")
            case .unsupported: return "无法核实专用权限文件，请管理员检查是否存在其他用户或自定义规则"
            case .legacy: return "检测到旧版授权，请核对挂载配置并由管理员批准迁移，或撤销旧授权"
            case .configured: return "受限挂载助手的权限规则符合预期"
            }
        }
    }

    enum GenerationError: LocalizedError {
        case unsupportedUsername
        var errorDescription: String? { "当前用户名不适用于权限配置，未修改用户名或请求授权" }
    }

    static func generatedContent(username: String) throws -> String {
        // Uppercase identifiers can name sudoers aliases, including ALL.
        guard username.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z"#, options: .regularExpression) != nil,
              username.range(of: #"\A[A-Z][A-Z0-9_]*\z"#, options: .regularExpression) == nil
        else { throw GenerationError.unsupportedUsername }
        return "\(username) ALL=(root) NOPASSWD: NOSETENV: EXEC: \(MountPolicy.executable)\n"
    }

    /// These literal combinations were emitted by earlier releases. Never accept arbitrary
    /// command lists or the old shared %admin grant for automatic replacement.
    static func legacyRules(username: String) -> [String] {
        let prefix = "\(username) ALL=(ALL) NOPASSWD: "
        return [
            "NOEXEC: /opt/homebrew/bin/ntfs-3g, /usr/sbin/diskutil",
            "NOEXEC: /opt/homebrew/sbin/mount_ntfs, /usr/sbin/diskutil",
            "NOEXEC: /opt/homebrew/sbin/mount_ntfs, /sbin/mount, /usr/sbin/diskutil",
            "EXEC: /opt/homebrew/sbin/mount_ntfs, /sbin/mount, /usr/sbin/diskutil"
        ].map { prefix + $0 }
    }

    static func previousHelperRule(username: String) -> String {
        "\(username) ALL=(root) NOPASSWD: NOSETENV: EXEC: /Library/PrivilegedHelperTools/com.local.simplentfs/SimpleNTFSHelper"
    }

    static func status(username: String = NSUserName()) -> Status {
        status(fileURL: URL(fileURLWithPath: Constants.sudoersFilePath),
               previousURL: URL(fileURLWithPath: "/etc/sudoers.d/simplentfs"), username: username)
    }

    static func status(fileURL: URL, previousURL: URL, username: String) -> Status {
        let current = status(fileURL: fileURL, username: username)
        let previous = status(fileURL: previousURL, username: username)
        if current == .unreadable || previous == .unreadable { return .unreadable }
        if previous == .missing { return current == .legacy ? .unsupported : current }
        return current == .missing && previous == .legacy ? .legacy : .unsupported
    }

    static func status(fileURL: URL, username: String = NSUserName()) -> Status {
        let descriptor = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return errno == ENOENT ? .missing : .unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096,
              let bytes = try? file.read(upToCount: 4097), bytes.count == info.st_size,
              let content = String(data: bytes, encoding: .utf8) else { return .unreadable }
        return status(content: content, username: username)
    }

    static func status(content: String, username: String = NSUserName()) -> Status {
        guard let expected = try? generatedContent(username: username) else { return .unsupported }
        let line = normalized(content)
        if line.isEmpty { return .incomplete(missingCommands: [MountPolicy.executable]) }
        if line == normalized(expected) { return .configured }
        if line == normalized(previousHelperRule(username: username)) { return .legacy }
        if legacyRules(username: username).map(normalized).contains(line) { return .legacy }
        return .unsupported
    }

    /// Match the installer's whitespace handling. Keep nonempty lines separate so a
    /// second rule, comment, or continuation never becomes part of a managed entry.
    static func normalized(_ text: String) -> String {
        text.components(separatedBy: "\n").map {
            $0.split { $0 == " " || $0 == "\t" }.joined(separator: " ")
                .replacingOccurrences(of: " *([=(),:]) *", with: "$1", options: .regularExpression)
        }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// Recognize explicit sudo diagnostics only. Exit code 1 also describes unrelated filesystem failures.
    static func isAuthorizationDenied(_ result: CommandResult) -> Bool {
        guard case .exited(let code) = result.outcome, code != 0 else { return false }
        let diagnostic = String(decoding: result.stderr, as: UTF8.self).lowercased()
        guard diagnostic.contains("sudo:") || diagnostic.hasPrefix("sorry, user ") else { return false }
        return ["a password is required", "not in the sudoers file", "not allowed to execute",
                "not allowed to run sudo", "may not run sudo", "a terminal is required to read the password"]
            .contains { diagnostic.contains($0) }
    }
}
