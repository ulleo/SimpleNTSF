import Foundation
import Security
import ServiceManagement

// Keep the original launchd identity so an upgrade manages the same login item.
private let agentLabel = "com.local.simplentfs.login"

extension LoginTask {
    static var system: LoginTask {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let name = agentLabel + ".plist"
        let plist = home.appendingPathComponent("Library/LaunchAgents/" + name)
        let item = loginItem(plist: plist,
            template: Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/" + name),
            executable: Bundle.main.executableURL,
            command: { CommandRunner().run(executable: $0, arguments: $1, timeout: $2) })
        return LoginTask(directory: home.appendingPathComponent(Constants.configDirName),
                         item: item, session: currentSession)
    }

    static func loginItem(plist: URL, template: URL, executable: URL?, command: @escaping CommandExecuting) -> LoginItem {
        // Keep managing an existing user agent after an upgrade. SMAppService can reject
        // local ad hoc builds because it cannot match the process to a signed app bundle.
        if #available(macOS 13.0, *), !FileManager.default.fileExists(atPath: plist.path),
           !isAdHocSigned(executable) {
            return AppLoginItem(service: .agent(plistName: template.lastPathComponent))
        }
        return LegacyLoginItem(plist: plist, template: template, executable: executable, command: command)
    }

    private static func isAdHocSigned(_ executable: URL?) -> Bool {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard let executable,
              SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? NSNumber else { return false }
        return SecCodeSignatureFlags(rawValue: flags.uint32Value).contains(.adhoc)
    }

    private static func currentSession() -> String? {
        // Security session IDs distinguish graphical logins but may repeat after reboot.
        var id: SecuritySessionId = 0
        var attributes: SessionAttributeBits = []
        var boot = [CChar](repeating: 0, count: 64)
        var size = boot.count
        guard SessionGetInfo(callerSecuritySession, &id, &attributes) == errSecSuccess,
              attributes.contains(.sessionHasGraphicAccess),
              sysctlbyname("kern.bootsessionuuid", &boot, &size, nil, 0) == 0,
              let uuid = UUID(uuidString: String(cString: boot)) else { return nil }
        return "\(uuid.uuidString)-\(id)"
    }
}

@available(macOS 13.0, *)
private struct AppLoginItem: LoginItem {
    let service: SMAppService

    var status: LoginItemStatus {
        switch service.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    func register() throws { try service.register() }
    func unregister() throws { try service.unregister() }
}

struct LegacyLoginItem: LoginItem {
    let plist: URL
    let template: URL
    let executable: URL?
    let command: CommandExecuting
    private var domain: String { "gui/\(getuid())" }
    private var service: String { domain + "/" + agentLabel }

    private func launchctl(_ arguments: [String]) -> CommandResult {
        command("/bin/launchctl", arguments, 5)
    }

    var status: LoginItemStatus {
        guard FileManager.default.fileExists(atPath: plist.path) else { return .notRegistered }
        return launchctl(["print", service]).success ? .enabled : .disabled
    }

    private func userAgent() throws -> [String: Any] {
        guard let executable = executable,
              var properties = try PropertyListSerialization.propertyList(from: Data(contentsOf: template),
                                                                          format: nil) as? [String: Any]
        else { throw CocoaError(.fileReadCorruptFile) }
        properties.removeValue(forKey: "BundleProgram")
        properties["Program"] = executable.path
        return properties
    }

    // Only replace our exact old template in the same installation directory. Updating
    // the file takes effect at the next login without starting or killing a worker now.
    func updateRenamedApplication() throws {
        guard FileManager.default.fileExists(atPath: plist.path) else { return }
        let saved = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil)
        guard let values = saved as? [String: Any], let executable,
              let path = values["Program"] as? String else { throw CocoaError(.fileReadCorruptFile) }
        guard path != executable.path else { return }
        let suffix = "/umt.app/Contents/MacOS/umt"
        guard executable.path.hasSuffix(suffix),
              path == String(executable.path.dropLast(suffix.count)) + "/SimpleNTFS.app/Contents/MacOS/SimpleNTFS"
        else { throw CocoaError(.fileReadInvalidFileName) }
        let current = try userAgent()
        var old = current
        old["Program"] = path
        old["ProgramArguments"] = ["SimpleNTFS", "--mount-at-login"]
        old["EnvironmentVariables"] = ["SIMPLENTFS_LOGIN_AGENT": "1"]
        guard NSDictionary(dictionary: values).isEqual(to: old),
              try plist.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw CocoaError(.fileReadCorruptFile) }
        let data = try PropertyListSerialization.data(fromPropertyList: current, format: .xml, options: 0)
        try data.write(to: plist, options: .atomic)
    }

    func register() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: userAgent(), format: .xml, options: 0)
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: plist, options: [.withoutOverwriting])
        let result = launchctl(["bootstrap", domain, plist.path])
        if !result.success {
            try? FileManager.default.removeItem(at: plist)
            throw failure(result)
        }
    }

    func unregister() throws {
        if status == .enabled {
            let result = launchctl(["bootout", service])
            if !result.success { throw failure(result) }
        }
        try FileManager.default.removeItem(at: plist)
    }

    private func failure(_ result: CommandResult) -> Error {
        NSError(domain: agentLabel, code: 1, userInfo: [NSLocalizedDescriptionKey: result.message])
    }
}
