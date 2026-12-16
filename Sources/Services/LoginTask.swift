import Foundation

enum LoginItemStatus {
    case notRegistered, enabled, requiresApproval, disabled, notFound
}

protocol LoginItem {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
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

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("login.lock").path,
                      O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        return try body()
    }

    private struct State: Codable {
        var isOn = false
        var session: String?
        var approved = false
    }

    private func read() throws -> State {
        do { return try PropertyListDecoder().decode(State.self, from: Data(contentsOf: stateURL)) }
        catch CocoaError.fileReadNoSuchFile { return State() }
    }

    private func save(_ state: State) throws {
        try PropertyListEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    func setting() -> LoginSetting {
        do {
            guard try read().isOn else { return LoginSetting(isOn: false) }
            return try locked {
                var state = try read()
                guard state.isOn else { return LoginSetting(isOn: false) }
                switch item.status {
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
                } else if item.status != .notRegistered {
                    try item.unregister()
                }
            }
        } catch {
            let reason = enabled ? "登录项注册失败" : "登录项注销失败"
            return LoginSetting(isOn: setting().isOn, status: .failure(reason + "：" + error.localizedDescription))
        }
        return setting()
    }

    func launch(arguments: [String], launchedByAgent: Bool, run: () -> Void) -> Action {
        guard arguments.first == "--mount-at-login" else { return .openWindow }
        guard launchedByAgent, (try? read().isOn) == true else { return .exit }
        let claimed = try? locked {
            var state = try read()
            guard state.isOn, let current = session(), state.session != current, item.status == .enabled else { return false }
            // Commit the claim before the first operation, even if this process never returns.
            state.session = current
            state.approved = true
            try save(state)
            return true
        }
        if claimed == true { run() }
        return .exit
    }
}
