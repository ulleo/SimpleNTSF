import Foundation

/// Runs on the one-shot login worker, with no configuration writes or disk operations.
struct LoginVolumeDiscovery {
    var configURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(Constants.configDirName).appendingPathComponent(Constants.configFileName)
    var query = VolumeQuery()
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var sleep: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)
    var isCancelled: () -> Bool = { false }
    var normalize: (String, Bool, ((String) throws -> Void)?) throws -> String = {
        try MountPoint.normalize($0, requireExistingLinks: $1, beforeAccess: $2)
    }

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
        return query.identifyLoginVolumes(timing: timing, resolveTargets: resolveTargets, configuration: readConfiguration)
    }

    private func readConfiguration() -> LoginInventory {
        var result = LoginInventory()
        let content: String
        do { content = try String(contentsOf: configURL, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { return result }
        catch {
            result.issues.append(LoginIssue(message: "无法读取挂载配置：" + error.localizedDescription))
            return result
        }
        result.targets = content.components(separatedBy: "\n").compactMap {
            guard let entry = DiskManager.configurationEntry($0) else { return nil }
            return (entry.uuid, entry.mountPoint)
        }
        return result
    }

    private struct TargetConflict: LocalizedError {
        let path: String
        var errorDescription: String? { "目标挂载点冲突，无法排除查询超时的卷：" + path }
    }

    private func resolveTargets(_ result: inout LoginInventory, issues: [VolumeScanIssue]) {
        let entries = result.targets
        result.targets.removeAll()
        let timeouts = issues.filter { $0.failure == .timedOut }
        var suspended = Set<String>()
        var unavailable = Set<String>()
        func reserve(_ path: String) {
            // Only compare text here. Even resolving a symlink can touch the stalled filesystem.
            let expanded = (path as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { return }
            var components: [String] = []
            for part in expanded.unicodeScalars.split(separator: "/") {
                switch String(part) {
                case ".": continue
                case "..": _ = components.popLast()
                case let name: components.append(name)
                }
            }
            unavailable.insert(LoginMountPoint.key("/" + components.joined(separator: "/")))
        }
        if !timeouts.isEmpty {
            for issue in timeouts {
                // A successful first observation can survive a later timeout in the same scan.
                if let device = issue.device, let path = result.mounts.removeValue(forKey: device) { reserve(path) }
            }
            for entry in entries {
                let devices = result.devicesByUUID[entry.uuid] ?? []
                guard let timeout = timeouts.first(where: { issue in
                    devices.isEmpty || issue.device.map(devices.contains) == true
                }) else { continue }
                reserve(entry.path)
                guard suspended.insert(entry.uuid).inserted else { continue }
                result.issues.append(LoginIssue(uuid: entry.uuid, unconfirmed: timeout))
                if devices.count > 1 {
                    result.issues.append(LoginIssue(uuid: entry.uuid, message: "卷 UUID 冲突：" + devices.joined(separator: "、")))
                }
            }
        }
        let check: ((String) throws -> Void)? = unavailable.isEmpty ? nil : { component in
            if unavailable.contains(LoginMountPoint.key(component)) { throw TargetConflict(path: component) }
        }
        var seen = Set<String>()
        for (index, entry) in entries.enumerated() where !suspended.contains(entry.uuid) && !seen.contains(entry.uuid) {
            do {
                let path = try normalize(entry.path, true, check)
                seen.insert(entry.uuid)
                result.issues.removeAll { $0.uuid == entry.uuid }
                if unavailable.contains(where: { $0.hasPrefix(LoginMountPoint.key(path) + "/") }) {
                    throw TargetConflict(path: path)
                }
                result.configuredPathByUUID[entry.uuid] = entry.path
                result.targets.append((entry.uuid, path))
            } catch {
                // A dangling link can be the window's first valid record. Never fall through to a
                // different target if only the stricter login check failed or a timeout blocked it.
                if error is TargetConflict || (entries[(index + 1)...].contains { $0.uuid == entry.uuid } &&
                    (try? normalize(entry.path, false, check)) != nil) {
                    seen.insert(entry.uuid)
                    result.issues.removeAll { $0.uuid == entry.uuid }
                }
                if !result.issues.contains(where: { $0.uuid == entry.uuid }) {
                    result.issues.append(LoginIssue(uuid: entry.uuid, message: "目标挂载点无效：" + error.localizedDescription))
                }
            }
        }
    }
}
