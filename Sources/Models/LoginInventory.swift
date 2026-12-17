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
    var recheckTimedOut = false
    var devicesByUUID: [String: [String]] = [:]
    var mounts: [String: String] = [:]
    var configuredPathByUUID: [String: String] = [:]
    var targets: [(uuid: String, path: String)] = []
}
