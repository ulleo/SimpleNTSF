import Foundation

/// Shared supported filesystem names, mount commands and required authorization paths.
enum VolumeFileSystem: String, CaseIterable {
    case ntfs, exfat, fat32, apfs, hfsPlus

    init?(name: String) {
        switch name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "ntfs", "windows_ntfs", "windows nt file system (ntfs)": self = .ntfs
        case "exfat": self = .exfat
        case "msdos", "fat32", "ms-dos fat32", "ms-dos (fat32)", "ms-dos fat16": self = .fat32
        case "apfs": self = .apfs
        case "hfs", "hfs+", "jhfs+", "hfsx", "journaled hfs+", "case-sensitive journaled hfs+", "case-sensitive hfs+": self = .hfsPlus
        default: return nil
        }
    }
    // Never resolve a privileged mount command via PATH or a Homebrew symlink.
    var mountExecutable: String {
        switch self {
        case .ntfs: return NTFSDriver.executable
        case .exfat: return "/sbin/mount_exfat"
        case .fat32: return "/sbin/mount_msdos"
        case .apfs: return "/sbin/mount_apfs"
        case .hfsPlus: return "/sbin/mount_hfs"
        }
    }

    var displayName: String {
        switch self {
        case .ntfs: return "NTFS"
        case .exfat: return "exFAT"
        case .fat32: return "FAT32"
        case .apfs: return "APFS"
        case .hfsPlus: return "HFS+"
        }
    }
}

struct VolumeDetails {
    let device: String
    let uuid: String
    let volumeName: String
    let fileSystemType: String
    let currentMount: String?
    let isVolumeWritable: Bool?
    let size: Int64?
}

struct VolumeScanIssue {
    let device: String?
    let failure: VolumeQueryFailure
    var message: String { (device.map { $0 + "：" } ?? "") + failure.message }
}

struct VolumeScanResult {
    var volumes: [DiscoveredVolume] = []
    var issues: [VolumeScanIssue] = []
}

/// Owns system output formats. All entry points run on a caller's background queue.
struct VolumeQuery {
    private static let commandSlots = DispatchSemaphore(value: 4)
    private let execute: CommandExecuting
    private let deadline: TimeInterval?
    init(deadline: TimeInterval? = nil,
         execute: @escaping CommandExecuting = { CommandRunner().run(executable: $0, arguments: $1, timeout: $2) }) {
        self.deadline = deadline
        self.execute = execute
    }

    func details(identifier: String, timeout: TimeInterval = 3) throws -> VolumeDetails {
        let detail = try volume(from: info(identifier, timeout: timeout))
        if let requested = UUID(uuidString: identifier), detail.uuid != requested.uuidString {
            throw VolumeQueryFailure.malformed("卷 UUID 与请求不一致")
        }
        return detail
    }

    enum RefreshPurpose {
        case verification
        case display(recent: DiskInfo? = nil, allowInventory: Bool = true)
    }

    struct InventoryFallback: Error {
        let configured: DiskInfo
        let failure: VolumeQueryFailure
        fileprivate let recent: DiskInfo?
    }

    func refresh(_ configured: DiskInfo, for purpose: RefreshPurpose = .display()) throws -> DiskInfo {
        let detail: VolumeDetails
        do { detail = try details(identifier: configured.uuid) }
        catch let failure as VolumeQueryFailure {
            // Defer only UUID lookup failures. A failed capacity query cannot indicate unplugging.
            guard case .display(let recent, let allowInventory) = purpose, case .failed = failure else { throw failure }
            let fallback = InventoryFallback(configured: configured, failure: failure, recent: recent)
            guard allowInventory else { throw fallback }
            return try (refreshFromInventory([fallback])[configured.uuid] ?? .failure(failure)).get()
        }
        return try refresh(configured, with: detail, for: purpose)
    }

    // The caller waits for every UUID lookup before deciding whether a scan could revisit a timed-out device.
    func refreshFromInventory(_ pending: [InventoryFallback], confirmed: [DiskInfo] = []) -> [String: Result<DiskInfo, VolumeQueryFailure>] {
        guard !pending.isEmpty else { return [:] }
        var volumes: [String: [String: Any]] = [:]
        var duplicates = Set<String>()
        var results: [String: Result<DiskInfo, VolumeQueryFailure>] = [:]
        do {
            let inventory = try enumerate(confirmingAbsence: true)
            for raw in inventory.details.values {
                guard let uuid = (raw["VolumeUUID"] as? String)?.uppercased() else { continue }
                if volumes.updateValue(raw, forKey: uuid) != nil {
                    duplicates.insert(uuid)
                }
            }
            // The scan also observed devices whose UUID lookup succeeded earlier.
            // Keep their capacity and resolved path only while the same mount survives.
            for disk in confirmed {
                do {
                    if let issue = inventory.issues.first(where: { $0.device == disk.device }) { throw issue.failure }
                    // The list itself can show a move or a clone even when an info query failed.
                    guard !inventory.unidentifiedUUIDs.contains(disk.uuid),
                          !inventory.uuids.contains(where: { $0.key != disk.device && $0.value.contains(disk.uuid) }) else {
                        throw VolumeQueryFailure.failed("刷新期间设备已变化或卷 UUID 冲突，请重新刷新")
                    }
                    guard let raw = inventory.details[disk.device] else {
                        if inventory.issues.isEmpty { throw VolumeQueryFailure.offline }
                        continue
                    }
                    let detail = try volume(from: raw)
                    guard detail.uuid == disk.uuid, detail.fileSystemType == disk.fileSystemType,
                          (detail.currentMount ?? "").utf8.elementsEqual(disk.currentMount.utf8) else {
                        throw VolumeQueryFailure.failed("刷新期间设备、文件系统或实际挂载点已变化，请重新刷新")
                    }
                    var latest = disk
                    latest.isVolumeWritable = detail.isVolumeWritable
                    latest.volumeName = detail.volumeName
                    results[disk.uuid] = .success(latest)
                } catch let failure as VolumeQueryFailure {
                    results[disk.uuid] = .failure(failure)
                }
            }
            if inventory.issues.contains(where: { $0.failure == .timedOut }) { throw VolumeQueryFailure.timedOut }
            if let issue = inventory.issues.first { throw issue.failure }
        } catch {
            // The missing identity may belong to any pending UUID. No absence can be confirmed.
            let timedOut = error as? VolumeQueryFailure == .timedOut
            return pending.reduce(into: results) { results, item in
                results[item.configured.uuid] = .failure(timedOut ? .timedOut : item.failure)
            }
        }

        for item in pending where results[item.configured.uuid] == nil {
            let uuid = item.configured.uuid
            do {
                guard !duplicates.contains(uuid.uppercased()) else { throw VolumeQueryFailure.malformed("卷 UUID 冲突") }
                guard let raw = volumes[uuid.uppercased()] else { throw VolumeQueryFailure.offline }
                let detail = try volume(from: raw)
                results[uuid] = .success(try refresh(item.configured, with: detail, for: .display(recent: item.recent)))
            } catch {
                let failure = error as? VolumeQueryFailure ?? .failed(error.localizedDescription)
                results[uuid] = .failure(failure)
                // The caller already holds each unprocessed UUID's original lookup error.
                // Publish the timeout before any other capacity query can block.
                if failure == .timedOut { break }
            }
        }
        return results
    }

    private func refresh(_ configured: DiskInfo, with detail: VolumeDetails, for purpose: RefreshPurpose) throws -> DiskInfo {
        guard detail.uuid == configured.uuid.uppercased() else { throw VolumeQueryFailure.malformed("卷 UUID 与请求不一致") }
        var result = configured
        result.device = detail.device
        result.volumeName = detail.volumeName
        result.fileSystemType = detail.fileSystemType
        result.currentMount = detail.currentMount ?? ""
        result.isMounted = detail.currentMount != nil
        result.isVolumeWritable = detail.isVolumeWritable
        result.usage = nil
        if case .display(let recent, _) = purpose, let path = detail.currentMount {
            // Only share the in-flight capacity sample. Always obtain fresh state and write flags.
            if let recent = recent, result.hasSameIdentity(as: recent), recent.currentMount.utf8.elementsEqual(path.utf8),
               let usage = recent.usage {
                result.usage = usage
            } else {
                result.usage = try usage(at: path)
            }
        }
        return result
    }

    func scan(addedUUIDs: Set<String> = []) -> VolumeScanResult {
        var result = VolumeScanResult()
        do {
            let inventory = try enumerate()
            result.issues = inventory.issues
            let added = Set(addedUUIDs.map { $0.uppercased() })
            var seenUUIDs: Set<String> = []
            for device in inventory.order {
                guard let raw = inventory.details[device], fileSystemName(raw) != nil else { continue }
                do {
                    guard let external = isExternal(device, inventory: inventory) else {
                        throw VolumeQueryFailure.unknownLocation
                    }
                    guard external else { continue }
                    let detail = try volume(from: raw)
                    guard seenUUIDs.insert(detail.uuid).inserted else { continue }
                    result.volumes.append(DiscoveredVolume(device: detail.device, uuid: detail.uuid,
                        volumeName: detail.volumeName,
                        size: detail.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "未知容量",
                        isAdded: added.contains(detail.uuid), currentMount: detail.currentMount,
                        fileSystemType: detail.fileSystemType))
                } catch let failure as VolumeQueryFailure {
                    result.issues.append(VolumeScanIssue(device: device, failure: failure))
                } catch { result.issues.append(VolumeScanIssue(device: device, failure: .failed(error.localizedDescription))) }
            }
        } catch let failure as VolumeQueryFailure {
            result.issues.append(VolumeScanIssue(device: nil, failure: failure))
        } catch { result.issues.append(VolumeScanIssue(device: nil, failure: .failed(error.localizedDescription))) }
        return result
    }

    private struct Inventory {
        var order: [String] = []
        var uuids: [String: Set<String>] = [:]
        var unidentifiedUUIDs = Set<String>()
        var details: [String: [String: Any]] = [:]
        var issues: [VolumeScanIssue] = []
        var physicalStores: [String: [String]] = [:]
        var volumeContainers: [String: String] = [:]
    }

    struct LoginTiming {
        let now: () -> TimeInterval
        let sleep: (TimeInterval) -> Void
        let isCancelled: () -> Bool
        let recheckDevice: String?
    }

    func identifyLoginVolumes(timing: LoginTiming, requirePhysical: Bool = false,
                              resolveTargets: ((inout LoginInventory, [VolumeScanIssue]) -> Void)? = nil,
                              configuration: () -> LoginInventory) -> LoginInventory {
        var inventory = Inventory()
        do {
            inventory = try enumerate(login: timing)
        } catch {
            let failure = error as? VolumeQueryFailure ?? .failed(error.localizedDescription)
            inventory.issues.append(VolumeScanIssue(device: nil, failure: failure))
        }
        guard !timing.isCancelled() else { return LoginInventory() }
        // Listing devices can take seconds. Match the completed snapshot against the latest saved targets.
        var result = configuration()
        // A timeout may prevent matching the selected device to a configured UUID.
        if let device = timing.recheckDevice {
            result.recheckTimedOut = inventory.issues.contains {
                $0.failure == .timedOut && ($0.device == nil || $0.device == device)
            }
        }
        // An entry without a device still participates in target conflicts.
        for uuid in inventory.unidentifiedUUIDs { result.devicesByUUID[uuid] = [] }
        for device in inventory.order {
            for uuid in inventory.uuids[device] ?? [] {
                result.devicesByUUID[uuid, default: []].append(device)
            }
            if let path = inventory.details[device]?["MountPoint"] as? String, !path.isEmpty { result.mounts[device] = path }
        }
        // The helper supplies an approved target. Login resolves editable paths only after matching devices.
        resolveTargets?(&result, inventory.issues)
        for entry in result.targets {
            guard let devices = result.devicesByUUID[entry.uuid] else {
                if let issue = inventory.issues.first {
                    result.issues.append(LoginIssue(uuid: entry.uuid, unconfirmed: issue))
                } else {
                    result.skipped[entry.uuid] = .offline
                }
                continue
            }
            if inventory.unidentifiedUUIDs.contains(entry.uuid) {
                let reason = devices.isEmpty ? "卷缺少设备标识" : "相同卷 UUID 的记录缺少设备标识，无法排除冲突"
                let issue = VolumeScanIssue(device: nil, failure: .malformed(reason))
                result.issues.append(LoginIssue(uuid: entry.uuid, unconfirmed: issue))
                continue
            }
            for device in devices {
                if let issue = inventory.issues.first(where: { $0.device == device }) {
                    result.issues.append(LoginIssue(uuid: entry.uuid, unconfirmed: issue))
                    continue
                }
                let external = externalAtLogin(device, inventory: inventory, requirePhysical: requirePhysical)
                if external == false, devices.count == 1 { result.skipped[entry.uuid] = .internalVolume }
                guard external != false, let raw = inventory.details[device] else { continue }
                do {
                    guard fileSystemName(raw) != nil else { throw VolumeQueryFailure.malformed("缺少文件系统信息") }
                    guard external == true else { throw VolumeQueryFailure.unknownLocation }
                    let volume = try volume(from: raw)
                    result.candidates.append(DiskInfo(uuid: entry.uuid, volumeName: volume.volumeName, mountPoint: entry.path,
                        device: volume.device, currentMount: volume.currentMount ?? "", isMounted: volume.currentMount != nil,
                        fileSystemType: volume.fileSystemType, isVolumeWritable: volume.isVolumeWritable))
                } catch {
                    let failure = error as? VolumeQueryFailure ?? .failed(error.localizedDescription)
                    let issue = VolumeScanIssue(device: device, failure: failure)
                    result.issues.append(LoginIssue(uuid: entry.uuid, unconfirmed: issue))
                }
            }
        }
        return result
    }

    private func enumerate(login: LoginTiming? = nil, confirmingAbsence: Bool = false) throws -> Inventory {
        let forLogin = login != nil
        let requireIdentity = forLogin || confirmingAbsence
        let list = try propertyList(arguments: ["list", "-plist"])
        if let all = list["AllDisks"], !(all is [String]) { throw VolumeQueryFailure.malformed("卷列表") }
        if let nodes = list["AllDisksAndPartitions"], !(nodes is [[String: Any]]) { throw VolumeQueryFailure.malformed("卷列表") }
        guard list["AllDisks"] is [String] || list["AllDisksAndPartitions"] is [[String: Any]] else {
            throw VolumeQueryFailure.malformed("卷列表")
        }
        var identifiers = list["AllDisks"] as? [String] ?? []
        var inventory = Inventory()
        var needsAPFS = false
        func collect(_ dictionary: [String: Any]) {
            let uuid = (dictionary["VolumeUUID"] as? String)?.uppercased()
            if let device = dictionary["DeviceIdentifier"] as? String, !device.isEmpty {
                identifiers.append(device)
                if requireIdentity, let uuid = uuid { inventory.uuids[device, default: []].insert(uuid) }
            } else if requireIdentity, let uuid = uuid {
                inventory.unidentifiedUUIDs.insert(uuid)
            }
            if (dictionary["Content"] as? String)?.hasPrefix("Apple_APFS") == true || dictionary["APFSVolumes"] != nil { needsAPFS = true }
            for key in ["AllDisksAndPartitions", "Partitions", "APFSVolumes"] {
                guard let value = dictionary[key] else { continue }
                let children = value as? [[String: Any]]
                if requireIdentity, children?.allSatisfy({ ($0["DeviceIdentifier"] as? String)?.isEmpty == false }) != true {
                    inventory.issues.append(VolumeScanIssue(device: nil, failure: .malformed("卷列表不完整：" + key)))
                }
                children?.forEach(collect)
            }
        }
        collect(list)
        var seen: Set<String> = []
        var pending: [String] = []
        var stopFallback = false
        func read(_ device: String, timeout: TimeInterval = 3) {
            guard login?.isCancelled() != true else { return }
            do {
                let raw = try info(device, timeout: timeout)
                let apfs = raw["APFSContainerReference"] != nil || fileSystemName(raw).flatMap(VolumeFileSystem.init(name:)) == .apfs
                if apfs || (requireIdentity && (raw["Content"] as? String)?.hasPrefix("Apple_APFS") == true) { needsAPFS = true }
                if requireIdentity {
                    guard raw["DeviceIdentifier"] as? String == device else {
                        throw VolumeQueryFailure.malformed("设备标识与清单不一致")
                    }
                    let uuid = (raw["VolumeUUID"] as? String).flatMap(UUID.init(uuidString:))?.uuidString
                    // A partition type such as Microsoft Basic Data does not rule out a volume.
                    let content = raw["Content"] as? String
                    let storage = content?.hasPrefix("Apple_APFS") == true || content == "Microsoft Reserved" ||
                        (raw["APFSContainerReference"] as? String)?.isEmpty == false
                    let partition = device.dropFirst(4).contains("s") && raw["Whole"] as? Bool != true
                    let volumeEvidence = (raw["VolumeName"] as? String)?.isEmpty == false ||
                        (raw["MountPoint"] as? String)?.isEmpty == false || fileSystemName(raw) != nil
                    if uuid == nil, inventory.uuids[device] != nil || volumeEvidence ||
                        raw["VolumeUUID"] != nil || (partition && !storage) {
                        inventory.details[device] = raw // retain mount occupancy even without an identity
                        throw VolumeQueryFailure.missingUUID
                    }
                    if let uuid = uuid { inventory.uuids[device, default: []].insert(uuid) }
                }
                inventory.details[device] = raw
                inventory.issues.removeAll { $0.device == device }
                if forLogin, raw["VolumeUUID"] != nil, raw["Internal"] as? Bool != true,
                   fileSystemName(raw) == nil || (!apfs && externalAtLogin(device, inventory: inventory) == nil) {
                    pending.append(device)
                }
            } catch {
                let failure = error as? VolumeQueryFailure ?? .failed(error.localizedDescription)
                // An incomplete fallback cannot prove absence. Return the timeout to
                // the operation queue now instead of blocking on unrelated devices.
                if confirmingAbsence && failure == .timedOut { stopFallback = true }
                // Keep a timeout as the final observation for this device, including the preflight recheck.
                if failure != .timedOut { pending.append(device) }
                let issue = VolumeScanIssue(device: device, failure: failure)
                if let index = inventory.issues.firstIndex(where: { $0.device == device }) {
                    inventory.issues[index] = issue
                } else {
                    inventory.issues.append(issue)
                }
            }
        }
        func load(_ device: String) {
            guard !stopFallback, seen.insert(device).inserted else { return }
            inventory.order.append(device)
            read(device)
        }
        // Serial queries bound discovery process concurrency to one and cache every device once.
        identifiers.forEach(load)
        if needsAPFS && !stopFallback && login?.isCancelled() != true {
            let initialDevices = seen
            do {
                let apfs = try propertyList(arguments: ["apfs", "list", "-plist"])
                guard let containers = apfs["Containers"] as? [[String: Any]] else { throw VolumeQueryFailure.malformed("APFS 容器关系") }
                for container in containers {
                    let reference = container["ContainerReference"] as? String
                    var volumes = container["Volumes"] as? [[String: Any]]
                    if confirmingAbsence && volumes == nil { throw VolumeQueryFailure.malformed("APFS 卷列表不完整") }
                    if forLogin, let reference = reference, !initialDevices.contains(reference) {
                        // A newly listed container cannot add devices, but may identify an original one.
                        volumes = volumes?.filter { ($0["DeviceIdentifier"] as? String).map(initialDevices.contains) == true }
                        if volumes?.isEmpty != false { continue }
                    }
                    let physical = container["PhysicalStores"] as? [[String: Any]] ?? []
                    let stores = physical.compactMap { $0["DeviceIdentifier"] as? String }
                    let complete = !forLogin || (reference.map(initialDevices.contains) == true &&
                        !stores.isEmpty && stores.count == physical.count && stores.allSatisfy(initialDevices.contains) && volumes != nil)
                    if complete {
                        guard let reference = reference else { throw VolumeQueryFailure.malformed("APFS 容器缺少标识") }
                        inventory.physicalStores[reference] = stores
                        if !forLogin { stores.forEach(load) }
                    } else {
                        inventory.issues.append(VolumeScanIssue(device: reference, failure: .malformed("APFS 物理存储关系不完整")))
                    }
                    for volume in volumes ?? [] {
                        guard let identifier = volume["DeviceIdentifier"] as? String, !identifier.isEmpty else {
                            if requireIdentity {
                                if let uuid = volume["APFSVolumeUUID"] as? String {
                                    inventory.unidentifiedUUIDs.insert(uuid.uppercased())
                                }
                                inventory.issues.append(VolumeScanIssue(device: reference, failure: .malformed("APFS 卷缺少设备标识")))
                            }
                            continue
                        }
                        if requireIdentity, let uuid = volume["APFSVolumeUUID"] as? String {
                            inventory.uuids[identifier, default: []].insert(uuid.uppercased())
                        }
                        inventory.volumeContainers[identifier] = reference
                        if complete {
                            load(identifier)
                        } else if seen.insert(identifier).inserted {
                            // Count the identity for conflicts without querying devices on unverified stores.
                            inventory.order.append(identifier)
                            inventory.issues.append(VolumeScanIssue(device: identifier, failure: .unknownLocation))
                        }
                    }
                }
            } catch let failure as VolumeQueryFailure {
                inventory.issues.append(VolumeScanIssue(device: "APFS", failure: failure))
            } catch { inventory.issues.append(VolumeScanIssue(device: "APFS", failure: .failed(error.localizedDescription))) }
        }
        // A single readiness budget shared by the original unsettled devices.
        if let login = login, !pending.isEmpty {
            let deadline = login.now() + 3
            retries: for _ in 0..<4 {
                guard !pending.isEmpty, !login.isCancelled(), deadline - login.now() > 0.5 else { break }
                login.sleep(0.5)
                let retry = pending
                pending.removeAll()
                for device in retry {
                    let remaining = deadline - login.now()
                    guard remaining > 0, !login.isCancelled() else { break retries }
                    read(device, timeout: remaining)
                }
            }
        }
        // Other device queries can outlive this device's identity. Read the selected volume last,
        // keeping its previous UUID as the constraint and the inventory for provenance checks.
        if let device = login?.recheckDevice, seen.contains(device),
           !inventory.issues.contains(where: { $0.device == device }) {
            read(device)
        }
        // A later successful query cannot erase conflicting evidence from this scan.
        for device in inventory.order where (inventory.uuids[device]?.count ?? 0) > 1 {
            inventory.issues.append(VolumeScanIssue(device: device, failure: .malformed("同一设备报告的卷 UUID 不一致")))
        }
        return inventory
    }

    // A synthesized volume's own Internal flag cannot prove its physical origin.
    private func externalAtLogin(_ device: String, inventory: Inventory, requirePhysical: Bool = false) -> Bool? {
        func physical(_ id: String) -> Bool? {
            guard let raw = inventory.details[id], raw["VirtualOrPhysical"] as? String != "Virtual" else { return nil }
            if requirePhysical {
                // Partitions often omit VirtualOrPhysical. The whole disk must positively
                // identify a physical device, including for each APFS physical store.
                let parent = raw["ParentWholeDisk"] as? String ?? id
                guard parent.range(of: #"\Adisk[0-9]+\z"#, options: .regularExpression) != nil,
                      id == parent || id.hasPrefix(parent + "s"),
                      let disk = inventory.details[parent], disk["WholeDisk"] as? Bool == true,
                      disk["VirtualOrPhysical"] as? String == "Physical",
                      disk["ParentWholeDisk"] == nil || disk["ParentWholeDisk"] as? String == parent,
                      raw["VirtualOrPhysical"] == nil || raw["VirtualOrPhysical"] as? String == "Physical",
                      !inventory.issues.contains(where: { $0.device == parent || $0.device == id }),
                      let internalDisk = disk["Internal"] as? Bool,
                      raw["Internal"] == nil || raw["Internal"] as? Bool == internalDisk else { return nil }
                return !internalDisk
            }
            if let value = raw["Internal"] as? Bool { return !value }
            guard let parent = raw["ParentWholeDisk"] as? String, let disk = inventory.details[parent],
                  disk["VirtualOrPhysical"] as? String != "Virtual" else { return nil }
            return (disk["Internal"] as? Bool).map { !$0 }
        }
        guard let raw = inventory.details[device] else { return nil }
        if requirePhysical, raw["Internal"] as? Bool == true { return false }
        let reference = raw["APFSContainerReference"] as? String
        if reference != nil || inventory.volumeContainers[device] != nil ||
            fileSystemName(raw).flatMap(VolumeFileSystem.init(name:)) == .apfs {
            guard let container = inventory.volumeContainers[device], reference == nil || reference == container,
                  let stores = inventory.physicalStores[container], !stores.isEmpty else { return nil }
            let locations = stores.map(physical)
            if locations.allSatisfy({ $0 == false }) { return false }
            return locations.allSatisfy { $0 == true } ? true : nil
        }
        return physical(device)
    }

    private func isExternal(_ device: String, inventory: Inventory, visited: Set<String> = []) -> Bool? {
        guard !visited.contains(device) else { return nil }
        var visited = visited
        visited.insert(device)
        let raw = inventory.details[device] ?? [:]
        if let internalVolume = raw["Internal"] as? Bool { return !internalVolume }
        if let stores = inventory.physicalStores[device], !stores.isEmpty {
            let external = stores.map { isExternal($0, inventory: inventory, visited: visited) }
            if external.contains(where: { $0 == false }) { return false }
            return external.allSatisfy { $0 == true } ? true : nil
        }
        for reference in [raw["APFSContainerReference"] as? String,
                          inventory.volumeContainers[device], raw["ParentWholeDisk"] as? String].compactMap({ $0 }) {
            if let external = isExternal(reference, inventory: inventory, visited: visited) { return external }
        }
        return nil
    }

    private func info(_ identifier: String, timeout: TimeInterval = 3) throws -> [String: Any] {
        let result = try propertyList(arguments: ["info", "-plist", identifier], timeout: timeout)
        guard let device = result["DeviceIdentifier"] as? String,
              device.range(of: "^disk[0-9]+(s[0-9]+)*$", options: .regularExpression) != nil else {
            throw VolumeQueryFailure.malformed("卷详情缺少有效的设备标识")
        }
        return result
    }

    private func fileSystemName(_ raw: [String: Any]) -> String? {
        (raw["FilesystemType"] as? String) ?? (raw["FilesystemName"] as? String) ?? (raw["FilesystemUserVisibleName"] as? String)
    }

    private func volume(from raw: [String: Any]) throws -> VolumeDetails {
        guard raw["APFSSnapshot"] as? Bool != true else {
            throw VolumeQueryFailure.failed("APFS 快照不能作为普通可写卷操作")
        }
        if (raw["FilesystemName"] as? String)?.lowercased() == "hfs standard" {
            throw VolumeQueryFailure.unsupportedFileSystem("HFS Standard")
        }
        guard let device = raw["DeviceIdentifier"] as? String else { throw VolumeQueryFailure.malformed("缺少设备标识") }
        guard let uuid = raw["VolumeUUID"] as? String, let canonical = UUID(uuidString: uuid)?.uuidString else {
            throw VolumeQueryFailure.missingUUID
        }
        guard let name = fileSystemName(raw), let fileSystem = VolumeFileSystem(name: name) else {
            throw VolumeQueryFailure.unsupportedFileSystem(fileSystemName(raw) ?? "未知")
        }
        if let mount = raw["MountPoint"], !(mount is String) { throw VolumeQueryFailure.malformed("实际挂载点") }
        let mount = raw["MountPoint"] as? String
        return VolumeDetails(device: device, uuid: canonical,
            volumeName: (raw["VolumeName"] as? String) ?? "未命名卷", fileSystemType: fileSystem.displayName,
            currentMount: mount?.isEmpty == false ? mount : nil,
            isVolumeWritable: fileSystem == .ntfs && mount?.isEmpty == false ? volumeWritable(raw) : nil,
            size: (raw["TotalSize"] as? NSNumber)?.int64Value ?? (raw["VolumeSize"] as? NSNumber)?.int64Value)
    }

    // WritableMedia describes the device. Require a boolean for the mounted volume itself.
    private func volumeWritable(_ raw: [String: Any]) -> Bool? {
        guard let value = (raw["WritableVolume"] ?? raw["Writable"]) as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    private func propertyList(arguments: [String], timeout: TimeInterval = 3) throws -> [String: Any] {
        let data = try output(executable: Constants.diskUtilPath, arguments: arguments, timeout: timeout)
        guard let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = value as? [String: Any] else { throw VolumeQueryFailure.malformed("plist") }
        return dictionary
    }

    private func output(executable: String, arguments: [String], timeout: TimeInterval = 3) throws -> Data {
        // Waiting for a process slot and running the process share the verification budget.
        let limit = deadline.map { DispatchTime.now() + max(0, $0 - ProcessInfo.processInfo.systemUptime) }
        guard Self.commandSlots.wait(timeout: limit ?? .distantFuture) == .success else {
            throw VolumeQueryFailure.timedOut
        }
        defer { Self.commandSlots.signal() }
        let remaining = deadline.map { min(timeout, $0 - ProcessInfo.processInfo.systemUptime) } ?? timeout
        guard remaining > 0 else { throw VolumeQueryFailure.timedOut }
        let result = execute(executable, arguments, remaining)
        if let deadline = deadline, ProcessInfo.processInfo.systemUptime >= deadline {
            throw VolumeQueryFailure.timedOut
        }
        guard result.success else {
            if result.outcome == .timedOut { throw VolumeQueryFailure.timedOut }
            throw VolumeQueryFailure.failed(result.message)
        }
        return result.stdout
    }

    func usage(at mount: String) throws -> String {
        let data = try output(executable: "/bin/df", arguments: ["-h", mount])
        guard let output = String(data: data, encoding: .utf8) else { throw VolumeQueryFailure.malformed("卷用量") }
        let lines = output.components(separatedBy: "\n").filter { !$0.isEmpty }
        if lines.count >= 2 {
            let parts = lines[1].split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 5 { return "\(parts[2]) / \(parts[1]) (\(parts[4]))" }
        }
        throw VolumeQueryFailure.malformed("卷用量")
    }
}
