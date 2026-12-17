import Darwin
import Foundation

/// Run before either the window or the login worker can create a new configuration.
enum ConfigurationUpgrade {
    static func prepare(in home: URL) throws {
        let old = home.appendingPathComponent(".SimpleNTFS")
        let current = home.appendingPathComponent(Constants.configDirName)
        let config = current.appendingPathComponent(Constants.configFileName)
        let oldName = "ntfs-disks.conf"

        if try !exists(current, type: S_IFDIR), try exists(old, type: S_IFDIR),
           try exists(old.appendingPathComponent(oldName), type: S_IFREG) ||
               exists(old.appendingPathComponent("login.plist"), type: S_IFREG) {
            let conflict = old.appendingPathComponent(Constants.configFileName)
            guard try !exists(conflict, type: S_IFREG) else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: conflict.path])
            }
            // Keep the login state, pending notification and per-volume locks together.
            // A running old agent must finish using its original paths first.
            let lock = open(old.appendingPathComponent("login-run.lock").path,
                            O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if lock >= 0 {
                defer { close(lock) }
                try moveIfAbsent(old, to: current)
            } else if errno != ENOENT { throw failure() }
        }

        // A launch interrupted after the directory rename can resume here.
        if try exists(config, type: S_IFREG) { return }
        let previous = current.appendingPathComponent(oldName)
        if try exists(previous, type: S_IFREG) {
            try moveIfAbsent(previous, to: config)
        } else if try exists(old, type: S_IFDIR),
                  try exists(old.appendingPathComponent(oldName), type: S_IFREG) {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: current.path])
        }
    }

    private static func exists(_ url: URL, type: mode_t) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw failure()
        }
        guard info.st_mode & S_IFMT == type else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: url.path])
        }
        return true
    }

    private static func moveIfAbsent(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) != 0 else { return }
        // Another instance may have completed this step while we were inspecting the paths.
        let error = failure()
        if FileManager.default.fileExists(atPath: destination.path),
           !FileManager.default.fileExists(atPath: source.path) { return }
        throw error
    }

    private static func failure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
