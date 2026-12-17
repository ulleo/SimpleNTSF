import Foundation

// MARK: - Constants

enum Constants {
    static let bundleIdentifier = "com.ulleo.umt"
    static let appVersion = "0.2.0"
    static let configDirName = ".umt"
    static let configFileName = "volumes.conf"
    static let diskUtilPath = "/usr/sbin/diskutil"
    static let sudoersFilePath = "/etc/sudoers.d/umt"
    
    static let forbiddenMountPrefixes = [
        "/System", "/usr", "/bin", "/sbin", "/etc", "/var",
        "/Library", "/private", "/Applications", "/Network"
    ]
}
