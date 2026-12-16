import Foundation

struct LoginIssue {
    var uuid: String?
    let message: String
    var queryIssue: VolumeScanIssue?

    init(uuid: String? = nil, message: String) {
        self.uuid = uuid
        self.message = message
    }

    init(uuid: String, unconfirmed: VolumeScanIssue) {
        self.uuid = uuid
        message = "卷状态未确认：" + unconfirmed.message
        queryIssue = unconfirmed
    }
}

struct LoginInventory {
    enum Skip { case internalVolume, offline, atTarget }
    var skipped: [String: Skip] = [:]
    var candidates: [DiskInfo] = []
    var issues: [LoginIssue] = []
    var devicesByUUID: [String: [String]] = [:]
    var mounts: [String: String] = [:]
    var configuredPathByUUID: [String: String] = [:]
    var targets: [(uuid: String, path: String)] = []
}

/// Runs on the one-shot login worker, with no configuration writes or disk operations.
struct LoginVolumeDiscovery {
    var configURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(Constants.configDirName).appendingPathComponent(Constants.configFileName)
    var query = VolumeQuery()
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var sleep: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)
    var isCancelled: () -> Bool = { false }

    func run() -> LoginInventory {
        let deadline = now() + 5
        while !isCancelled() {
            let remaining = deadline - now()
            if remaining <= 0 { return inspect() }
            sleep(min(0.25, remaining))
        }
        return LoginInventory()
    }

    func inspect(rechecking device: String? = nil) -> LoginInventory {
        let configured = readConfiguration()
        guard !configured.targets.isEmpty else { return configured }
        guard !isCancelled() else { return LoginInventory() }
        let timing = VolumeQuery.LoginTiming(now: now, sleep: sleep, isCancelled: isCancelled, recheckDevice: device)
        return query.identifyLoginVolumes(timing: timing, configuration: readConfiguration)
    }

    func readConfiguration() -> LoginInventory {
        var result = LoginInventory()
        let content: String
        do { content = try String(contentsOf: configURL, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { return result }
        catch {
            result.issues.append(LoginIssue(message: "无法读取挂载配置：" + error.localizedDescription))
            return result
        }
        let entries = content.components(separatedBy: "\n").compactMap(DiskManager.configurationEntry)
        var seen = Set<String>()
        for entry in entries where !seen.contains(entry.uuid) {
            do {
                // Match the window's first valid record before applying stricter login safety rules.
                _ = try MountPoint.normalize(entry.mountPoint)
                seen.insert(entry.uuid)
                result.issues.removeAll { $0.uuid == entry.uuid }
                let path = try MountPoint.normalize(entry.mountPoint, requireExistingLinks: true)
                result.configuredPathByUUID[entry.uuid] = entry.mountPoint
                result.targets.append((entry.uuid, path))
            } catch {
                if !result.issues.contains(where: { $0.uuid == entry.uuid }) {
                    result.issues.append(LoginIssue(uuid: entry.uuid, message: "目标挂载点无效：" + error.localizedDescription))
                }
            }
        }
        return result
    }
}
