import Foundation

enum VolumeQueryFailure: Error, Equatable {
    case timedOut
    case offline
    case missingUUID
    case malformed(String)
    case unsupportedFileSystem(String)
    case unknownLocation
    case failed(String)

    var message: String {
        switch self {
        case .timedOut: return "查询超时，请刷新重试"
        case .offline: return "卷已离线，请连接后刷新"
        case .missingUUID: return "卷缺少有效 UUID，无法保存挂载配置"
        case .malformed(let message): return "无法解析磁盘信息：" + message
        case .unsupportedFileSystem(let name): return "不支持的文件系统：" + name
        case .unknownLocation: return "无法确认卷是否来自外置硬盘"
        case .failed(let message): return message
        }
    }
}

enum VolumeQueryState: Codable, Equatable {
    case confirmed
    case unconfirmed(reason: String)
}

// MARK: - Disk Info Model

struct DiskInfo: Identifiable, Codable, Equatable {
    var uuid: String
    var volumeName: String
    var mountPoint: String
    var device: String
    var currentMount: String {
        didSet { observedLocation = nil }
    }
    private enum MountLocation: Codable, Equatable {
        case unresolved
        case resolved(String)
    }
    private var observedLocation: MountLocation?
    var isMounted: Bool
    var usage: String?
    var isTimeout: Bool = false
    var fileSystemType: String?
    var isVolumeWritable: Bool?
    var queryState: VolumeQueryState
    var hasConfirmedInformation: Bool

    var isStateConfirmed: Bool { queryState == .confirmed }
    func hasSameIdentity(as other: DiskInfo) -> Bool {
        uuid.uppercased() == other.uuid.uppercased() && device == other.device && fileSystemType == other.fileSystemType
    }
    var canMount: Bool { isStateConfirmed && !isMounted }
    var canUnmount: Bool { isStateConfirmed && isMounted }
    mutating func markCommandStillRunning() {
        queryState = .unconfirmed(reason: "命令进程退出尚未确认，请稍后刷新核实再操作")
    }
    var statusMessage: String { isStateConfirmed ? (isMounted ? "已挂载" : "未挂载") : "状态未确认" }
    var queryFailureMessage: String? {
        if case .unconfirmed(let reason) = queryState { return reason }
        return nil
    }

    var ntfsWriteFailure: String? {
        guard isStateConfirmed, isMounted, fileSystemType.flatMap(VolumeFileSystem.init(name:)) == .ntfs else { return nil }
        guard let writable = isVolumeWritable else { return "NTFS 卷已挂载，无法确认卷是否可写" }
        return writable ? nil : "NTFS 卷已挂载为只读，无法写入"
    }
    
    var id: String { uuid }

    // The window already normalizes the configured target. Resolve the reported path
    // once on the query queue, so rendering or editing a target never walks the mount.
    mutating func observeMountLocation(previous: DiskInfo? = nil, timeout: TimeInterval = 3,
                                       resolve: @escaping (String) throws -> String = MountPoint.resolvedPath) throws {
        observedLocation = nil
        guard isMounted, currentMount.hasPrefix("/") else { return }
        if currentMount.utf8.elementsEqual(mountPoint.utf8) {
            observedLocation = .resolved(LoginMountPoint.key(mountPoint))
            return
        }
        // Reuse only within a single verification. Resolve again before accepting a newly writable alias.
        if let previous = previous, hasSameIdentity(as: previous),
           previous.currentMount.utf8.elementsEqual(currentMount.utf8),
           previous.mountPoint.utf8.elementsEqual(mountPoint.utf8),
           isVolumeWritable != true || previous.isVolumeWritable == true,
           let location = previous.observedLocation {
            observedLocation = location
            return
        }
        let path = currentMount
        var location = MountLocation.unresolved
        let work = DispatchWorkItem {
            if let resolved = try? resolve(path) { location = .resolved(LoginMountPoint.key(resolved)) }
        }
        DispatchQueue.global().async(execute: work)
        guard work.wait(timeout: .now() + max(0, min(3, timeout))) == .success else {
            work.cancel()
            throw VolumeQueryFailure.timedOut
        }
        observedLocation = location
    }

    func matchesTarget(_ normalizedTarget: String) -> Bool {
        switch observedLocation {
        case .resolved(let key): return key == LoginMountPoint.key(normalizedTarget)
        case .unresolved: return false
        case nil: return LoginMountPoint.equivalent(currentMount, normalizedTarget)
        }
    }

    var needsRemount: Bool {
        guard isStateConfirmed, isMounted, !currentMount.isEmpty, currentMount != "-" else { return false }
        return !matchesTarget(mountPoint)
    }
    
    init(uuid: String, volumeName: String, mountPoint: String, device: String, currentMount: String, isMounted: Bool, usage: String? = nil, isTimeout: Bool = false, fileSystemType: String? = nil, isVolumeWritable: Bool? = nil, queryState: VolumeQueryState = .confirmed, hasConfirmedInformation: Bool = true) {
        self.uuid = uuid
        self.volumeName = volumeName
        self.mountPoint = mountPoint
        self.device = device
        self.currentMount = currentMount
        self.isMounted = isMounted
        self.usage = usage
        self.isTimeout = isTimeout
        self.fileSystemType = fileSystemType
        self.isVolumeWritable = isVolumeWritable
        self.queryState = queryState
        self.hasConfirmedInformation = hasConfirmedInformation
    }
}
