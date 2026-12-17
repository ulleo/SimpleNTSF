import Foundation

@main
struct NTFSInstallationTests {
    static func main() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source")
        let link = directory.appendingPathComponent("link")
        let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        try Data("abc".utf8).write(to: source)
        try manager.createSymbolicLink(at: link, withDestinationURL: source)
        let verified = try NTFSInstallation.verifiedBytes(at: link.path, expected: digest)
        precondition(verified == Data("abc".utf8))
        try Data("abd".utf8).write(to: source)
        precondition((try? NTFSInstallation.verifiedBytes(at: link.path, expected: digest)) == nil)
        precondition((try? NTFSInstallation.verifiedBytes(at: directory.path, expected: digest)) == nil)
        try manager.removeItem(at: source)
        precondition(mkfifo(source.path, 0o600) == 0)
        precondition((try? NTFSInstallation.verifiedBytes(at: link.path, expected: digest)) == nil)
        try manager.removeItem(at: source)
        try manager.removeItem(at: link)

        // Use the physical path, including /private on macOS. The helper also
        // refuses symlinked components before starting the script.
        let physical = realpath(directory.path, nil)!
        defer { free(physical) }
        try simulatedWrapper(in: URL(fileURLWithPath: String(cString: physical)))
        guard ProcessInfo.processInfo.environment["UMT_TEST_LOCAL_DRIVER"] == "1" else { return }
        guard NTFSInstallation.supported else {
            precondition((try? NTFSInstallation.prepare(in: directory)) == nil)
            print("PASS: rejected unsupported Homebrew installation, skipped local driver checks")
            return
        }
        let hashes = try NTFSInstallation.prepare(in: directory)
        precondition(Set(hashes.keys) == Set(NTFSDriver.files))
        for (name, hash) in hashes {
            let path = directory.appendingPathComponent(name).path
            let bytes = try NTFSInstallation.verifiedBytes(at: path, expected: hash)
            precondition(bytes.range(of: Data("/opt/homebrew".utf8)) == nil)
            let attributes = try manager.attributesOfItem(atPath: path)
            precondition(attributes[.posixPermissions] as? Int == 0o755)
            if name == "mount_ntfs" {
                let original = try String(contentsOfFile: "/opt/homebrew/sbin/mount_ntfs", encoding: .utf8)
                let expected = original
                    .replacingOccurrences(of: "/opt/homebrew/opt/ntfs-3g-mac/bin/ntfs-3g",
                                          with: NTFSInstallation.wrapperCheck + "\n" + MountPolicy.directory + "/ntfs-3g")
                    .replacingOccurrences(of: " >> /var/log/mount-ntfs-3g.log 2>&1", with: "")
                precondition(bytes == Data(expected.utf8), "保留 mount_ntfs 的卷名、挂载参数和退出状态")
                if manager.fileExists(atPath: "/usr/local/lib/libfuse.2.dylib") {
                    // Use only the temporary copy, passing its path as bash's $0, with no device.
                    let probe = expected.replacingOccurrences(of: MountPolicy.directory + "/ntfs-3g", with: "\"$0\"")
                    let driver = directory.appendingPathComponent("ntfs-3g").path
                    let version = CommandRunner().run(executable: "/bin/bash",
                        arguments: ["-c", probe, driver, "--version"], timeout: 10,
                        environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8"])
                    let output = String(decoding: version.stdout + version.stderr, as: UTF8.self)
                    precondition(version.success && output.contains("ntfs-3g 2026.9.28 external FUSE"), output)
                }
            } else {
                let signature = CommandRunner().run(executable: "/usr/bin/codesign",
                    arguments: ["--verify", "--strict", path], timeout: 10)
                precondition(signature.success, signature.message)
                let libraries = CommandRunner().run(executable: "/usr/bin/otool", arguments: ["-L", path], timeout: 10)
                let output = String(decoding: libraries.stdout, as: UTF8.self)
                precondition(libraries.success && output.contains("@loader_path/libintl.8.dylib"))
                if name != "libintl.8.dylib" { precondition(output.contains("@loader_path/libntfs-3g.91.dylib")) }
            }
        }
        precondition((try? NTFSInstallation.prepare(in: directory)) == nil, "不能覆盖已有文件")
        print("PASS: verified Homebrew mount_ntfs and relocated signed NTFS driver copies")
    }

    static func simulatedWrapper(in directory: URL) throws {
        // Stub Homebrew's driver invocation and console lookup. No device is opened.
        let script = """
        cd "$0" || exit 2
        VOLUME_NAME="${@:$#}"
        \(NTFSInstallation.wrapperCheck)
        driver_stub() {
          printf '%s\\0' "$@"
          return 7
        }
        driver_stub -o volname="$VOLUME_NAME" "$@"
        exit $?
        """
        func run(_ cwd: URL, _ arguments: [String]) -> CommandResult {
            CommandRunner().run(executable: "/bin/bash", arguments: ["-c", script, cwd.path] + arguments,
                                timeout: 5, environment: ["LC_ALL": "en_US.UTF-8"])
        }
        func forwarded(_ result: CommandResult, _ expected: [String]) {
            precondition(result.outcome == .exited(7) && result.stderr.isEmpty, result.message)
            precondition(result.stdout == Data((expected.joined(separator: "\0") + "\0").utf8))
        }
        func rejected(_ cwd: URL, _ args: [String]) {
            let result = run(cwd, args)
            precondition(result.outcome == .exited(1) && result.stdout.isEmpty, "unexpected driver invocation")
        }

        let manager = FileManager.default
        let target = directory.appendingPathComponent("Café: $DATA  ")
        let pinned = directory.appendingPathComponent("pinned")
        try manager.createDirectory(at: target, withIntermediateDirectories: false)
        let args = ["/dev/disk42s1", target.path]
        // macFUSE can finish mounting after the driver has detached. Keep the
        // approved absolute path even though the wrapper checks it against ".".
        forwarded(run(target, args), ["-o", "volname=" + target.path] + args)
        forwarded(run(directory, ["--version"]), ["-o", "volname=--version", "--version"])
        rejected(target, ["--version", target.path])
        rejected(target, ["-o", "no_def_opts,norecover,nodev,nosuid"] + args)
        rejected(target, ["-o", "other"] + args)
        rejected(target, ["invalid", target.path])
        rejected(target, [args[0], "."])
        rejected(target, [args[0]])

        // A parent link can resolve to the pinned inode and pass "-ef .".
        let alias = directory.appendingPathComponent("linked-parent")
        try manager.createSymbolicLink(at: alias, withDestinationURL: directory)
        rejected(target, [args[0], alias.appendingPathComponent(target.lastPathComponent).path])

        try manager.moveItem(at: target, to: pinned)
        rejected(pinned, args)
        try manager.createDirectory(at: target, withIntermediateDirectories: false)
        rejected(pinned, args)
        try manager.removeItem(at: target)
        try manager.createSymbolicLink(at: target, withDestinationURL: pinned)
        rejected(pinned, args)
        print("PASS: mount_ntfs forwards the approved absolute path, preserves volname and exit status, rejects a replaced target")
    }
}
