import Foundation

enum LoginItemStatus {
    case notRegistered, enabled, requiresApproval, disabled, notFound
}

protocol LoginItem {
    var status: LoginItemStatus { get }
    var hasPreviousAgent: () -> Bool { get }
    func register() throws
    func unregister() throws
}

extension LoginItem {
    var hasPreviousAgent: () -> Bool { { false } }
}

struct LoginSetting {
    enum Status: Equatable { case normal, requiresApproval, disabledBySystem, failure(String) }
    let isOn: Bool
    var status: Status = .normal
}

struct LoginTask {
    enum Action { case openWindow, exit }

    let directory: URL
    let item: LoginItem
    let session: () -> String?

    private var stateURL: URL { directory.appendingPathComponent("login.plist") }

    private var previousAgentConflict: LoginSetting? {
        guard item.hasPreviousAgent() else { return nil }
        // A saved preference from the old version cannot confirm registration of the new agent.
        let isOn = (try? read().isOn) == true && item.status != .notRegistered
        return LoginSetting(isOn: isOn, status: .failure("检测到旧版登录项。请先停用旧版登录项，再使用登录后自动挂载。"))
    }

    private func lock(_ name: String, wait: Bool = true) throws -> FileHandle {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let flags = O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW
        let fd = open(directory.appendingPathComponent(name).path, wait ? flags : flags | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func locked<T>(_ name: String = "login.lock", _ body: () throws -> T) throws -> T {
        let file = try lock(name)
        defer { try? file.close() }
        return try body()
    }

    private struct State: Codable {
        var isOn = false
        var session: String?
        var approved = false
        var run: UUID?
    }

    private func read() throws -> State {
        try Self.read(in: directory)
    }

    private static func read(in directory: URL) throws -> State {
        let stateURL = directory.appendingPathComponent("login.plist")
        do { return try PropertyListDecoder().decode(State.self, from: Data(contentsOf: stateURL)) }
        catch CocoaError.fileReadNoSuchFile { return State() }
    }

    static func currentRun(in directory: URL) -> UUID? {
        // Unreadable login settings stop automatic work but leave manual commands available.
        try? read(in: directory).run
    }

    private func save(_ state: State) throws {
        try PropertyListEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    func setting() -> LoginSetting {
        do {
            if let conflict = previousAgentConflict { return conflict }
            guard try read().isOn else { return LoginSetting(isOn: false) }
            return try locked {
                var state = try read()
                guard state.isOn else { return LoginSetting(isOn: false) }
                let status = item.status
                // A disabled agent may never launch at login. A window can observe that session first.
                if status != .enabled, let current = session(), state.session != current {
                    state.session = current
                    try save(state)
                }
                switch status {
                case .enabled:
                    if !state.approved {
                        state.approved = true
                        try save(state)
                    }
                    return LoginSetting(isOn: true)
                case .requiresApproval:
                    return LoginSetting(isOn: true, status: state.approved ? .disabledBySystem : .requiresApproval)
                case .notRegistered, .disabled:
                    return LoginSetting(isOn: true, status: .disabledBySystem)
                case .notFound:
                    return LoginSetting(isOn: true, status: .failure("找不到登录项，请检查应用是否完整。"))
                }
            }
        } catch {
            return LoginSetting(isOn: false, status: .failure("无法读取登录设置：" + error.localizedDescription))
        }
    }

    func setEnabled(_ enabled: Bool) -> LoginSetting {
        do {
            if enabled, let conflict = previousAgentConflict { return conflict }
            try locked {
                // Registering an agent can start it immediately. Exclude this session first.
                try save(State())
                if enabled {
                    guard let current = session() else { throw CocoaError(.featureUnsupported) }
                    if item.status != .enabled {
                        do { try item.register() }
                        catch where item.status == .requiresApproval { /* Await explicit approval. */ }
                    }
                    let status = item.status
                    guard status == .enabled || status == .requiresApproval else {
                        throw CocoaError(.fileNoSuchFile)
                    }
                    try save(State(isOn: true, session: current, approved: status == .enabled))
                }
            }
            if !enabled {
                // Unregistration can kill a running agent. Publish cancellation first,
                // then wait off the UI thread for its commands, verification and report.
                try locked("login-run.lock") {
                    try locked {
                        guard try !read().isOn, item.status != .notRegistered else { return }
                        try item.unregister()
                    }
                }
            }
        } catch {
            let reason = enabled ? "登录项注册失败" : "登录项注销失败"
            return LoginSetting(isOn: setting().isOn, status: .failure(reason + "：" + error.localizedDescription))
        }
        return setting()
    }

    static func opensWindow(arguments: [String]) -> Bool {
        arguments.first != "--mount-at-login"
    }

    private func begin(arguments: [String], launchedByAgent: Bool) -> (Action, LoginRun?) {
        if Self.opensWindow(arguments: arguments) { return (.openWindow, nil) }
        guard launchedByAgent, (try? read().isOn) == true,
              let lease = try? lock("login-run.lock", wait: false) else { return (.exit, nil) }
        let claimed = try? locked { () -> LoginRun? in
            var state = try read()
            guard state.isOn, let current = session(), state.session != current else { return nil }
            // Re-approval can launch the agent again without another login.
            state.session = current
            guard item.status == .enabled, !item.hasPreviousAgent() else {
                state.run = nil
                try save(state)
                return nil
            }
            // Commit the claim before the first operation, even if this process never returns.
            state.approved = true
            let id = UUID()
            state.run = id
            try save(state)
            return LoginRun(directory: directory, id: id, lease: lease)
        }
        return (.exit, claimed)
    }

    private func finish(_ run: LoginRun) {
        defer { try? run.lease.close() }
        try? locked {
            var state = try read()
            if state.run == run.id {
                state.run = nil
                try save(state)
            }
        }
    }

    func launch(arguments: [String], launchedByAgent: Bool, run: (LoginRun) -> Void) -> Action {
        let (action, claim) = begin(arguments: arguments, launchedByAgent: launchedByAgent)
        guard let claim = claim else { return action }
        defer { finish(claim) }
        run(claim)
        return action
    }

    func launch(arguments: [String], launchedByAgent: Bool, notifications: LoginNotifications,
                mount: (LoginRun) -> LoginMountReport) async -> Action {
        let (action, claim) = begin(arguments: arguments, launchedByAgent: launchedByAgent)
        guard let claim = claim else { return action }
        // Keep the run lock during submission without holding the settings lock or blocking the main queue.
        defer { finish(claim) }
        guard let notice = LoginNotice(report: mount(claim)) else { return action }
        if await notifications.canSubmit(), (try? await notifications.submit(notice.message)) != nil {
            return action
        }
        do {
            try locked("login-notice.lock") {
                try PropertyListEncoder().encode(notice).write(to: noticeURL, options: .atomic)
            }
        } catch {
            NSLog("无法保存登录挂载异常汇总：%@", error.localizedDescription)
        }
        return action
    }

    private var noticeURL: URL { directory.appendingPathComponent("login-notice.plist") }

    func pendingNotice() -> LoginNotice? {
        try? PropertyListDecoder().decode(LoginNotice.self, from: Data(contentsOf: noticeURL))
    }

    func didPresent(_ notice: LoginNotice) {
        try? locked("login-notice.lock") {
            // A new login may have replaced the pending result while this window was opening.
            if pendingNotice()?.id == notice.id { try FileManager.default.removeItem(at: noticeURL) }
        }
    }
}

struct LoginRun {
    let directory: URL
    fileprivate let id: UUID
    fileprivate let lease: FileHandle

    func isCancelled() -> Bool {
        LoginTask.currentRun(in: directory) != id
    }

    @discardableResult
    func perform<T>(uuid: String, _ operation: () throws -> T) throws -> T? {
        guard let claim = try VolumeClaim(uuid: uuid, directory: directory) else { return nil }
        defer { claim.release() }
        guard try !claim.handledManually(in: id), !isCancelled() else { return nil }
        return try operation()
    }
}

// All windows and the login agent use the same nonblocking, per-volume lock.
// The file outlives its lock: its contents exclude manual work for one run.
final class VolumeClaim {
    private let file: FileHandle
    private let directory: URL
    private var recorded: UUID?

    init?(uuid: String, directory: URL) throws {
        guard let id = UUID(uuidString: uuid) else { throw CocoaError(.fileReadInvalidFileName) }
        self.directory = directory
        let path = directory.appendingPathComponent(id.uuidString + ".lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd < 0 && errno == EWOULDBLOCK { return nil }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func recordManual() throws {
        guard let id = LoginTask.currentRun(in: directory), recorded != id else { return }
        try file.seek(toOffset: 0)
        try file.write(contentsOf: Data(id.uuidString.utf8))
        recorded = id
    }

    func handledManually(in id: UUID) throws -> Bool {
        let token = Data(id.uuidString.utf8)
        return try file.read(upToCount: token.count) == token
    }

    func finishManual() {
        // A login task may have started after the manual command, while its verification was pending.
        try? recordManual()
        release()
    }

    func release() { try? file.close() }
}
