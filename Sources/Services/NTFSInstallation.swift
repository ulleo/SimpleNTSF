import CryptoKit
import Darwin
import Foundation

/// Only this exact Homebrew build and its verified, relocated copies are eligible
/// for installation. All preparation, including signing, runs as the login user.
struct NTFSInstallation {
    private struct Component {
        let path: String
        let sourceSHA256: String
        let preparedSHA256: String
        let replacements: [(String, String)]
    }

    private static let driver = "/opt/homebrew/opt/ntfs-3g-mac/bin/ntfs-3g"
    private static let library = "/opt/homebrew/opt/ntfs-3g-mac/lib/libntfs-3g.91.dylib"
    private static let cellar = "/opt/homebrew/Cellar/ntfs-3g-mac/2026.9.28/lib"
    private static let intl = "/opt/homebrew/opt/gettext/lib/libintl.8.dylib"

    // Check the approved path against the directory inherited from the helper.
    // Forward the absolute path unchanged. The background driver cannot rely on
    // its working directory when macFUSE finishes mounting.
    static let wrapperCheck = """
    if [[ $# -ne 1 || $1 != --version ]]; then
      [[ $# -eq 2 && $1 =~ ^/dev/disk[0-9]+(s[0-9]+)*$ && $2 == /* ]] || exit 1
      check_path=$2
      while [[ -n "$check_path" && ! -L "$check_path" ]]; do
        check_path=${check_path%/*}
      done
      if [[ -n "$check_path" || ! "$2" -ef . ]]; then
        echo "目标挂载点已变化" >&2
        exit 1
      fi
    fi
    """

    private static let components = [
        Component(path: "/opt/homebrew/sbin/mount_ntfs",
                  sourceSHA256: "2e245ce9a1d2650f90290ecb72ef5bdfb45fa2940543ef8f8cb73b42affb3f35",
                  preparedSHA256: "5b390a331c563d305787548c9a07e8d7430d36f251f21134f48d59a164d1fdfb",
                  replacements: [
                    (driver, wrapperCheck + "\n" + MountPolicy.directory + "/ntfs-3g"),
                    (" >> /var/log/mount-ntfs-3g.log 2>&1", "")
                  ]),
        Component(path: driver,
                  sourceSHA256: "cbfe97c7dbc30cc3b9a7f04dab6cf37dcfbf6af83b5bd59c4af1a21821580d95",
                  preparedSHA256: "0e0d4bd597b341b56e91a1bf1de38aa03d40bfbc5320621d10cf16ab3125ffe6",
                  replacements: [
                    (cellar + "/libntfs-3g.91.dylib", "@loader_path/libntfs-3g.91.dylib"),
                    (intl, "@loader_path/libintl.8.dylib"),
                    (cellar + "/ntfs-3g\n\n%s", "/dev/null\n\n%s"),
                    (cellar + "/ntfs-3g/ntfs-plugin-%08lx.so", "/dev/null/ntfs-plugin-%08lx.so")
                  ]),
        Component(path: library,
                  sourceSHA256: "d282a07899bd95b7970f3b47629d5cb04856a8c1417aa6faa252dc3f92a4ed05",
                  preparedSHA256: "2a7a0d89bf2dcd55a4d63dfa13b1b46161ef5c3cd691d91a75954910cdb43d4e",
                  replacements: [
                    (library, "@loader_path/libntfs-3g.91.dylib"),
                    (intl, "@loader_path/libintl.8.dylib")
                  ]),
        Component(path: intl,
                  sourceSHA256: "0c6d618e75fea85cc3d631e164a71766fba9341d19ce1f723300c52e63037c51",
                  preparedSHA256: "af61ee40cd41459d7e6b4dceb845acb8cbc5411b59ea3a9456a867d29085baec",
                  replacements: [
                    (intl, "@loader_path/libintl.8.dylib"),
                    ("/opt/homebrew/Cellar/gettext/1.0/share/locale", "/dev/null/locale")
                  ])
    ]

    static var supported: Bool {
        components.allSatisfy { (try? verifiedBytes(at: $0.path, expected: $0.sourceSHA256)) != nil }
    }

    // Pin the relocated files independently of the current Homebrew installation.
    static let preparedDigests = Dictionary(uniqueKeysWithValues: components.map {
        (URL(fileURLWithPath: $0.path).lastPathComponent, $0.preparedSHA256)
    })

    static func prepare(in directory: URL) throws -> [String: String] {
        for component in components {
            let name = URL(fileURLWithPath: component.path).lastPathComponent
            let destination = directory.appendingPathComponent(name)
            let script = name == "mount_ntfs"
            var bytes = try verifiedBytes(at: component.path, expected: component.sourceSHA256)
            for (old, new) in component.replacements {
                // Preserve Mach-O offsets by padding each shorter C string in place.
                let original = Data((script ? old : old + "\0").utf8)
                var replacement = Data(new.utf8)
                guard let range = bytes.range(of: original), script || replacement.count < original.count else {
                    throw MountPoint.Invalid(message: "无法重定位 NTFS 驱动文件 " + name)
                }
                if !script { replacement.append(Data(repeating: 0, count: original.count - replacement.count)) }
                bytes.replaceSubrange(range, with: replacement)
            }
            try bytes.write(to: destination, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
            if !script {
                let signed = CommandRunner().run(executable: "/usr/bin/codesign",
                    arguments: ["--force", "--sign", "-", "--timestamp=none", destination.path], timeout: 15)
                guard signed.success else { throw MountPoint.Invalid(message: "NTFS 驱动签名失败：" + signed.message) }
            }
            // Never let a user-writable staging file supply the administrator's expected hash.
            _ = try verifiedBytes(at: destination.path, expected: component.preparedSHA256)
        }
        return preparedDigests
    }

    // Homebrew uses symlinks. Verify the bytes we actually read, from a single bounded descriptor.
    static func verifiedBytes(at path: String, expected: String) throws -> Data {
        let invalid = MountPoint.Invalid(message: "NTFS 驱动文件缺失或校验失败：" + path)
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        guard descriptor >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size < 1024 * 1024,
              let data = try handle.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected else {
            throw invalid
        }
        return data
    }
}
