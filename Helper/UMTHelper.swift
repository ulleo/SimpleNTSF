import Darwin
import Foundation

/// One request per invocation. The sudo rule grants access to this executable only.
@main
enum UMTHelper {
    private static let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/root", "LC_ALL": "C"]

    static func main() {
        guard getuid() == 0, geteuid() == 0, chdir("/") == 0,
              let uid = ProcessInfo.processInfo.environment["SUDO_UID"].flatMap(UInt32.init), uid != 0,
              let account = getpwuid(uid), let directory = account.pointee.pw_dir,
              let policy = loadPolicy(), policy.uid == uid,
              policy.home.utf8.elementsEqual(String(cString: directory).utf8) else {
            fail("无法核实受限挂载授权，请在设置中重新配置")
        }
        let result = RestrictedOperation.perform(arguments: Array(CommandLine.arguments.dropFirst()),
                                                 policy: policy, execute: execute)
        guard result.success else {
            fail(MountAccess.helperFailureMessage(result), status: MountAccess.helperFailureStatus(result))
        }
    }

    private static func loadPolicy() -> MountPolicy? {
        let fd = open(MountPolicy.directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == 0, info.st_gid == 0, info.st_mode & 0o7777 == 0o755 else { return nil }
        let file = openat(fd, "mounts.json", O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(file, &info) == 0, info.st_uid == 0, info.st_gid == 0, info.st_nlink == 1,
              info.st_mode == S_IFREG | 0o600, info.st_size > 0, info.st_size <= 1024 * 1024,
              let bytes = try? handle.read(upToCount: Int(info.st_size) + 1), bytes.count == info.st_size else { return nil }
        return try? JSONDecoder().decode(MountPolicy.self, from: bytes)
    }

    private static func execute(_ program: String, _ arguments: [String], _ timeout: TimeInterval) -> CommandResult {
        if program == Constants.diskUtilPath {
            return CommandRunner().run(executable: program, arguments: arguments, timeout: timeout, environment: environment)
        }
        guard VolumeFileSystem.allCases.contains(where: { $0.mountExecutable == program }) else {
            fail("挂载程序不受支持")
        }
        // macFUSE needs to launch its setuid mount tool. A sandbox-exec profile
        // prevents that even with allow-default. Only launch the checked copy.
        launch(program, arguments, program == NTFSDriver.executable ? NTFSDriver.environment : environment)
    }

    private static func launch(_ program: String, _ arguments: [String], _ environment: [String: String]) -> Never {
        let argv = ([program] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { fail("无法准备挂载参数") }
        execve(program, argv, envp)
        fail("无法启动挂载程序")
    }

    private static func fail(_ reason: String, status: Int32 = 1) -> Never {
        FileHandle.standardError.write(Data((reason + "\n").utf8))
        exit(status)
    }
}
