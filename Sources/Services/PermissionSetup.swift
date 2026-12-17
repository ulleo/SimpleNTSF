import Combine
import CryptoKit
import Darwin
import Foundation

/// Owns the administrator interaction and publishes a verified result on the main queue.
final class PermissionSetup: ObservableObject {
    enum Result: Equatable {
        case configured
        case revoked
        case cleanupIncomplete(revoked: Bool)
        case cancelled
        case unconfirmed(String)
        case failed(String)

        var success: Bool { self == .configured || self == .revoked }
        var message: String {
            switch self {
            case .configured: return "已核实受限挂载助手和授权配置，实际授权以命令执行结果为准。"
            case .revoked: return "已撤销 umt 专用授权。"
            case .cleanupIncomplete(let revoked):
                return (revoked ? "已撤销" : "已更新") + " umt 专用授权，但部分旧文件或临时目录未清理，请管理员检查。"
            case .unconfirmed(let message): return "权限更改结果未确认：" + message + "。请重新检查配置。"
            case .cancelled: return "已取消权限更改"
            case .failed(let message): return "权限更改失败：" + message
            }
        }
    }

    @Published private(set) var isConfiguring = false
    @Published private(set) var status: PermissionConfiguration.Status = .missing
    @Published private(set) var result: Result?
    private let helperSHA256: String
    private let username: String
    private let helper: URL
    private let execute: CommandExecuting
    private let readStatus: () -> PermissionConfiguration.Status
    static let administratorTimeout: TimeInterval = 300

    init(helperSHA256: String, username: String = NSUserName(),
         helper: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/umtHelper"),
         execute: @escaping CommandExecuting = { CommandRunner().run(executable: $0, arguments: $1, timeout: $2) },
         readStatus: (() -> PermissionConfiguration.Status)? = nil) {
        self.helperSHA256 = helperSHA256
        self.username = username
        self.helper = helper
        self.execute = execute
        self.readStatus = readStatus ?? { PermissionConfiguration.status(username: username) }
    }

    func refreshStatus() {
        precondition(Thread.isMainThread)
        guard !isConfiguring else { return }
        status = readStatus()
    }

    func configure(policy: MountPolicy, includeNTFS: Bool = false, completion: ((Result) -> Void)? = nil) {
        change(policy: policy, includeNTFS: includeNTFS, completion: completion)
    }

    func revoke(completion: ((Result) -> Void)? = nil) {
        change(policy: nil, includeNTFS: false, completion: completion)
    }

    private func change(policy: MountPolicy?, includeNTFS: Bool, completion: ((Result) -> Void)?) {
        precondition(Thread.isMainThread)
        guard !isConfiguring else { return }
        isConfiguring = true
        result = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: (PermissionConfiguration.Status, Result)
            do {
                // Foundation can shorten /private/var back to /var, a symlink
                // rejected by the same O_NOFOLLOW_ANY check used for the helper.
                let temporary = try MountPoint.resolvedPath(FileManager.default.temporaryDirectory.path)
                let folder = URL(fileURLWithPath: temporary).appendingPathComponent(UUID().uuidString)
                if includeNTFS {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                }
                defer { if includeNTFS { try? FileManager.default.removeItem(at: folder) } }
                let driver = try includeNTFS ? NTFSInstallation.prepare(in: folder) : [:]
                let shell = try PermissionScript.make(username: self.username, helper: self.helper,
                                                      expectedSHA256: self.helperSHA256, policy: policy,
                                                      driverFolder: folder, driver: driver)
                let command = self.execute("/usr/bin/osascript", ["-e", Self.authorizationScript, shell], Self.administratorTimeout)
                outcome = self.verify(command, revoking: policy == nil)
            } catch {
                outcome = (self.readStatus(), .failed(error.localizedDescription))
            }
            DispatchQueue.main.async {
                self.status = outcome.0
                self.result = outcome.1
                self.isConfiguring = false
                completion?(outcome.1)
            }
        }
    }

    private func verify(_ command: CommandResult, revoking: Bool) -> (PermissionConfiguration.Status, Result) {
        guard command.success else {
            switch command.outcome {
            case .exited(0): return (readStatus(), .unconfirmed("管理员命令结果不完整"))
            case .launchFailed, .exited: return (readStatus(), .failed(command.message))
            default: return (readStatus(), .unconfirmed(command.message))
            }
        }
        var marker = String(decoding: command.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        if marker == Self.cancellationMarker { return (readStatus(), .cancelled) }
        let warning = "\n" + PermissionScript.cleanupIncomplete
        let cleanupIncomplete = marker.hasSuffix(warning)
        if cleanupIncomplete { marker.removeLast(warning.count) }
        if revoking {
            guard marker == PermissionScript.revoked else { return (readStatus(), .unconfirmed("撤销结果不完整")) }
            return (.missing, cleanupIncomplete ? .cleanupIncomplete(revoked: true) : .revoked)
        }
        let status = PermissionConfiguration.status(content: marker, username: username)
        guard status == .configured else { return (status, .failed(status.message)) }
        return (status, cleanupIncomplete ? .cleanupIncomplete(revoked: false) : .configured)
    }

    private static let cancellationMarker = "UMT_AUTH_CANCELLED"
    private static let authorizationScript = """
    on run argv
        try
            return do shell script (item 1 of argv) with prompt "更改 umt 受限挂载授权" with administrator privileges without altering line endings
        on error errorMessage number errorNumber
            if errorNumber is -128 then return "\(cancellationMarker)"
            error errorMessage number errorNumber
        end try
    end run
    """
}

/// The privileged shell receives the exact expected policy and all digests before prompting.
/// It never runs the bundled helper. Only a fully staged, verified copy can become authorized.
enum PermissionScript {
    static let revoked = "UMT_REVOKED"
    static let cleanupIncomplete = "UMT_CLEANUP_INCOMPLETE"

    static func make(username: String, helper: URL, expectedSHA256: String, policy: MountPolicy?,
                     driverFolder: URL, driver: [String: String]) throws -> String {
        let entry = try PermissionConfiguration.generatedContent(username: username)
        let current = quote(PermissionConfiguration.normalized(entry))
        let previous = quote(PermissionConfiguration.normalized(PermissionConfiguration.previousHelperRule(username: username)))
        let legacy = PermissionConfiguration.legacyRules(username: username)
            .map { quote(PermissionConfiguration.normalized($0)) }.joined(separator: "|")
        let prepareParent = policy == nil ? """
        # A legacy grant can exist on a Mac that has never had any privileged helper.
        if [ "$parent" = "$tools" ] && [ ! -L "$parent" ] && [ ! -e "$parent" ]; then continue; fi
        """ : """
        if [ ! -L "$parent" ] && [ ! -e "$parent" ]; then /bin/mkdir -m 755 "$parent"; fi
        """
        let prepare = try policy.map {
            try stage(helper: helper, expectedSHA256: expectedSHA256, policy: $0, entry: entry,
                      driverFolder: driverFolder, driver: driver)
        } ?? ""
        let publish = policy == nil ? """
        ! exists "$rule" && ! exists "$dir" && ! exists "$previousRule" && ! exists "$previousDir" || fail '无法核实撤销结果'
        /usr/bin/printf '%s\\n' \(quote(revoked))
        """ : """
        publishing=1
        /bin/mv "$work/new" "$dir"
        /bin/mv "$lock/new" "$rule"
        verify_install "$dir" "$rule"
        /bin/cat "$rule"
        """

        return """
        set -eu -o pipefail
        export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
        umask 077
        cd /
        rule=\(quote("/private" + Constants.sudoersFilePath))
        dir=\(quote(MountPolicy.directory))
        rules=${rule%/*}
        tools=${dir%/*}
        lock="$rules/.umt.lock"
        previousLock="$rules/.simplentfs.lock"
        previousRule="$rules/simplentfs"
        previousDir="$tools/com.local.simplentfs"
        sourceRule="$rule"
        sourceDir="$dir"
        helperName=umtHelper
        previousLocked=0
        exists() { [ -L "$1" ] || [ -e "$1" ]; }
        fail() { echo "$1" >&2; exit 1; }
        trusted() {
            [ ! -L "$1" ] || fail '拒绝权限路径中的符号链接'
            case "$(/usr/bin/stat -f '%u:%Lp' "$1")" in
                0:[0-7][0145][0145]) ;;
                *) fail '权限路径须由 root 拥有且仅 root 可写' ;;
            esac
            acl=$(/bin/ls -lde "$1")
            case "$acl" in *' allow '*) fail '权限路径包含额外访问授权' ;; esac
        }
        directory() {
            trusted "$1"
            [ -d "$1" ] || fail '权限目录无效'
        }
        helper_directory() {
            directory "$1"
            [ "$(/usr/bin/stat -f '%g:%Mp:%Lp' "$1")" = '0:0:755' ] || fail '助手目录组或权限不符'
        }
        file() {
            trusted "$1"
            [ -f "$1" ] || fail '权限文件缺失或无效'
            [ "$(/usr/bin/stat -f '%g:%Mp:%Lp:%l' "$1")" = "0:0:$2:1" ] || fail '权限文件组、模式或链接数不符'
        }
        [ "$(/usr/bin/id -u \(quote(username)))" = '\(getuid())' ] || fail '用户身份已改变'
        directory /private
        directory /private/etc
        directory /Library
        for parent in "$rules" "$tools"; do
            \(prepareParent)
            directory "$parent"
        done
        /bin/mkdir "$lock" || fail '正在处理另一项权限更改，请稍后重试'
        work=''
        publishing=0
        rollback() {
            if [ "$publishing" = 1 ]; then
                /bin/rm -f "$rule" || return 1
                if [ -d "$dir" ]; then /bin/mv "$dir" "$work/new" || return 1; fi
            fi
            if [ -n "$work" ] && [ -d "$work/old" ]; then
                /bin/mv "$work/old" "$sourceDir" || return 1
            fi
            if [ -f "$lock/old" ]; then /bin/mv "$lock/old" "$sourceRule" || return 1; fi
        }
        cleanup() { "$@" || cleanupFailed=1; }
        finish() {
            result=$?
            trap - EXIT HUP INT TERM
            if [ "$result" -ne 0 ] && ! rollback; then
                # Keep both locks and any remaining backups for manual recovery.
                echo "原授权恢复未完成，已保留备份，请管理员检查 $work 和 $lock" >&2
                exit "$result"
            fi
            cleanupFailed=0
            if [ -n "$work" ]; then
                for item in "$work/new" "$work/old"; do
                    if [ "$result" -ne 0 ] && [ "$item" = "$work/old" ]; then continue; fi
                    if [ -d "$item" ]; then
                        cleanup /bin/rm -f "$item/umtHelper" "$item/$helperName" "$item/mounts.json"
                        for name in \(NTFSDriver.files.joined(separator: " ")); do cleanup /bin/rm -f "$item/$name"; done
                        cleanup /bin/rmdir "$item"
                    fi
                done
                cleanup /bin/rmdir "$work"
            fi
            cleanup /bin/rm -f "$lock/new"
            if [ "$result" -eq 0 ]; then cleanup /bin/rm -f "$lock/old"; fi
            if [ "$previousLocked" = 1 ]; then cleanup /bin/rmdir "$previousLock"; fi
            cleanup /bin/rmdir "$lock"
            if [ "$result" -eq 0 ] && [ "$cleanupFailed" = 1 ]; then
                /usr/bin/printf '%s\\n' \(quote(cleanupIncomplete))
            fi
            exit "$result"
        }
        trap finish EXIT
        trap 'exit 1' HUP INT TERM
        # 迁移期间与旧安装器互斥。两个位置同时有文件时不推断应保留哪份授权。
        /bin/mkdir "$previousLock" || fail '旧版正在更改权限，请稍后重试'
        previousLocked=1
        if exists "$previousRule" || exists "$previousDir"; then
            if exists "$rule" || exists "$dir"; then fail '新旧授权同时存在，请管理员检查'; fi
            sourceRule="$previousRule"
            sourceDir="$previousDir"
            helperName=SimpleNTFSHelper
        fi
        kind=missing
        if exists "$sourceRule"; then
            file "$sourceRule" 440
            [ "$(/usr/bin/stat -f '%z' "$sourceRule")" -le 4096 ] || fail '专用权限文件过大'
            /usr/bin/tr -d '\\000' < "$sourceRule" | /usr/bin/cmp -s - "$sourceRule" || fail '权限文件含无效字符'
            line=$(/usr/bin/awk 'NF { $1=$1; print }' "$sourceRule" | /usr/bin/sed -E 's/ *([=(),:]) */\\1/g')
            case "$line" in
                \(current)) [ "$sourceRule" = "$rule" ] || fail '授权文件位置不符'; kind=current ;;
                \(previous)) [ "$sourceRule" = "$previousRule" ] || fail '旧版授权文件位置不符'; kind=current ;;
                \(legacy)) [ "$sourceRule" = "$previousRule" ] || fail '旧版授权文件位置不符'; kind=legacy ;;
                *) fail '专用权限文件含其他用户或自定义规则，已保留原配置' ;;
            esac
        fi
        hasDriver=0
        if [ "$kind" = current ]; then
            helper_directory "$sourceDir"
            file "$sourceDir/$helperName" 755
            file "$sourceDir/mounts.json" 600
            [ "$(/usr/bin/plutil -extract uid raw -expect integer -o - "$sourceDir/mounts.json")" = '\(getuid())' ] || fail '已有策略不属于当前用户'
            for item in "$sourceDir"/* "$sourceDir"/.[!.]* "$sourceDir"/..?*; do
                if [ "$sourceDir" = "$dir" ]; then
                    case "${item##*/}" in
                        \(NTFSDriver.files.joined(separator: "|")))
                            # Replacing or revoking only unlinks these names. Verify
                            # ownership, modes and contents before reuse below.
                            [ -L "$item" ] || [ -f "$item" ] || fail 'NTFS 驱动文件类型无效'
                            hasDriver=1
                            continue ;;
                    esac
                fi
                case "$item" in "$sourceDir/$helperName"|"$sourceDir/mounts.json") continue ;; esac
                [ ! -e "$item" ] && [ ! -L "$item" ] || fail '助手目录包含未知文件'
            done
        elif exists "$sourceDir"; then
            fail '存在无法核实归属的助手目录'
        fi
        if [ -d "$tools" ]; then work=$(/usr/bin/mktemp -d "$tools/.umt.XXXXXX"); fi
        \(prepare)
        if [ -f "$sourceRule" ]; then /bin/mv "$sourceRule" "$lock/old"; fi
        if [ -d "$sourceDir" ]; then /bin/mv "$sourceDir" "$work/old"; fi
        \(publish)
        """
    }

    private static func checkedSize(of executable: URL, expectedSHA256: String) throws -> Int {
        let descriptor = open(executable.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? source.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0,
              info.st_size > 0, info.st_size < 16 * 1024 * 1024,
              let bytes = try source.read(upToCount: Int(info.st_size) + 1), bytes.count == info.st_size,
              digest(bytes) == expectedSHA256 else {
            throw MountPoint.Invalid(message: "挂载助手或 NTFS 驱动与当前构建不匹配，请从可信来源重新安装完整应用。")
        }
        return bytes.count
    }

    private static func stage(helper: URL, expectedSHA256: String, policy: MountPolicy, entry: String,
                              driverFolder: URL, driver: [String: String]) throws -> String {
        guard policy.uid == getuid(), policy.uid != 0 else { throw PermissionConfiguration.GenerationError.unsupportedUsername }
        var programs = [("umtHelper", helper, expectedSHA256)]
        let driverHashes = driver.isEmpty ? NTFSInstallation.preparedDigests : driver
        let driverChecks = try NTFSDriver.files.map { name in
            guard let hash = driverHashes[name] else { throw MountPoint.Invalid(message: "NTFS 驱动文件不完整") }
            if !driver.isEmpty {
                programs.append((name, driverFolder.appendingPathComponent(name), hash))
            }
            return """
            exists "$1/\(name)" || fail 'NTFS 驱动文件不完整，已停止更新授权'
            file "$1/\(name)" 755
            digest "$1/\(name)" '\(hash)' 'NTFS 驱动校验失败，已停止更新授权'
            """
        }.joined(separator: "\n")
        // With no supported Homebrew source, keep only a complete, known copy from
        // the current user's root-owned helper directory. Never mix two versions.
        let prepareDriver = driver.isEmpty ? """
        if [ "$kind" = current ] && /usr/bin/plutil -type ntfsInstalled "$sourceDir/mounts.json" >/dev/null 2>&1; then
            installed=$(/usr/bin/plutil -extract ntfsInstalled raw -expect bool -o - "$sourceDir/mounts.json") ||
                fail '已有 NTFS 驱动安装标记无效，已停止更新授权'
            if [ "$installed" = true ]; then hasDriver=1; fi
        fi
        if [ "$hasDriver" = 1 ]; then
            verify_driver "$sourceDir"
            for name in \(NTFSDriver.files.joined(separator: " ")); do
                /bin/cat "$sourceDir/$name" > "$new/$name"
                /usr/sbin/chown root:wheel "$new/$name"
                /bin/chmod 755 "$new/$name"
            done
        fi
        """ : "hasDriver=1"
        let copies = try programs.map { name, source, hash in
            let size = try checkedSize(of: source, expectedSHA256: hash)
            return """
            /usr/bin/sudo -n -u '#\(policy.uid)' -- /bin/sh -c '
                [ ! -L "$1" ] && [ -f "$1" ] && exec /usr/bin/head -c "$2" "$1"
            ' sh \(quote(source.path)) \(size + 1) > "$new/\(name)"
            /usr/sbin/chown root:wheel "$new/\(name)"
            /bin/chmod 755 "$new/\(name)"
            """
        }.joined(separator: "\n")
        let json = try JSONEncoder().encode(policy)
        // Only the privileged script knows whether a previous installation will
        // be retained. Pin both endings without sending the entire policy twice.
        let body = Data(json.dropLast())
        let driverEnd = #","ntfsInstalled":true}"#
        return """
        digest() {
            [ "$(/usr/bin/shasum -a 256 < "$1")" = "$2  -" ] || fail "${3:-助手或挂载配置在授权过程中已变化}"
        }
        verify_driver() {
            \(driverChecks)
        }
        verify_install() {
            helper_directory "$1"
            file "$1/umtHelper" 755
            digest "$1/umtHelper" '\(expectedSHA256)'
            if [ "$hasDriver" = 1 ]; then verify_driver "$1"; fi
            file "$1/mounts.json" 600
            file "$2" 440
            digest "$1/mounts.json" "$policyDigest"
            digest "$2" '\(digest(Data(entry.utf8)))'
            /usr/sbin/visudo -cf "$2" >/dev/null
        }
        new="$work/new"
        /bin/mkdir "$new"
        # Read the user-controlled source only as the invoking user, with bounded output.
        \(copies)
        \(prepareDriver)
        if [ "$hasDriver" = 1 ]; then
            policyEnd='\(driverEnd)'
            policyDigest='\(digest(body + Data(driverEnd.utf8)))'
        else
            policyEnd='}'
            policyDigest='\(digest(json))'
        fi
        /usr/bin/printf '%s' '\(body.base64EncodedString())' | /usr/bin/base64 -D > "$new/mounts.json"
        /usr/bin/printf '%s' "$policyEnd" >> "$new/mounts.json"
        /usr/bin/printf '%s\\n' \(quote(String(entry.dropLast()))) > "$lock/new"
        /usr/sbin/chown root:wheel "$new" "$new/mounts.json" "$lock/new"
        /bin/chmod 755 "$new"
        /bin/chmod 600 "$new/mounts.json"
        /bin/chmod 440 "$lock/new"
        verify_install "$new" "$lock/new"
        """
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
