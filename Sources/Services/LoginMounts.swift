import Foundation

struct LoginVolumeResult {
    let actual: DiskInfo
    let operation: VolumeOperationResult
}

struct LoginMountReport {
    var operations: [LoginVolumeResult] = []
    var issues: [LoginIssue] = []

    mutating func collect(_ problems: [LoginIssue], from inventory: LoginInventory) {
        for issue in problems {
            if let uuid = issue.uuid, inventory.devicesByUUID[uuid]?.count == 1,
               let disk = inventory.candidates.first(where: { $0.uuid == uuid }) {
                issues.append(LoginIssue(uuid: uuid, message: issue.message + "；" + disk.loginStatus))
            } else if !issues.contains(where: { $0.uuid == issue.uuid && $0.message == issue.message }) {
                issues.append(issue)
            }
        }
    }

    // A later inventory may contradict the operation-time observation. Keep both.
    mutating func observe(_ inventory: LoginInventory) {
        for result in operations {
            let prior = result.actual
            guard prior.isStateConfirmed, inventory.configuredPathByUUID[prior.uuid] != nil else { continue }
            let message: String
            if inventory.devicesByUUID[prior.uuid] == [prior.device],
               let current = inventory.candidates.first(where: { $0.uuid == prior.uuid }) {
                guard prior.isMounted != current.isMounted ||
                    (prior.isMounted && !LoginMountPoint.equivalent(prior.currentMount, current.currentMount)) else { continue }
                message = "后续查询发现状态变化：" + current.loginStatus
            } else {
                message = "后续查询时卷状态未确认"
            }
            if !issues.contains(where: { $0.uuid == prior.uuid && $0.message == message }) {
                issues.append(LoginIssue(uuid: prior.uuid, message: message))
            }
        }
    }

    mutating func record(_ result: LoginVolumeResult) {
        operations.append(result)
        let operation = result.operation
        guard !operation.success else { return }
        let actual = result.actual
        let message: String
        if let mismatch = operation.verificationFailure {
            message = "挂载核实超时：" + mismatch
        } else {
            let reason = operation.commandSucceeded ? "挂载命令返回成功" : "挂载失败：" + operation.commandMessage
            message = reason + "；" + actual.loginStatus
        }
        issues.append(LoginIssue(uuid: actual.uuid, message: message))
    }
}

private extension DiskInfo {
    var loginStatus: String {
        if let reason = queryFailureMessage { return "卷状态未确认：" + reason }
        return isMounted ? "已挂载至 " + currentMount : "未挂载"
    }
}

extension LoginRun {
    func mountVolumes(execute: @escaping CommandExecuting = { CommandRunner().run(executable: $0, arguments: $1, timeout: $2) },
                      now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                      sleep: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
                      isExecutable: (String) -> Bool = { path in
                          var info = stat()
                          return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
                              FileManager.default.isExecutableFile(atPath: path)
                      }) -> LoginMountReport {
        let discovery = LoginVolumeDiscovery(configURL: directory.appendingPathComponent(Constants.configFileName),
            query: VolumeQuery(execute: execute), now: now, sleep: sleep, isCancelled: isCancelled)
        let snapshot = discovery.run()
        let initial = snapshot.checkedForLogin()
        var report = LoginMountReport()
        report.collect(initial.issues, from: snapshot)
        for candidate in initial.candidates {
            guard !isCancelled() else { break }
            do {
                try perform(uuid: candidate.uuid) {
                    let inventory = discovery.inspect()
                    guard !isCancelled() else { return }
                    report.observe(inventory)
                    let fresh = inventory.checkedForLogin()
                    let uuid = candidate.uuid
                    guard let disk = fresh.candidates.first(where: { $0.uuid == uuid }) else {
                        report.collect(fresh.issues.filter { $0.uuid == uuid || $0.uuid == nil }, from: inventory)
                        return
                    }
                    guard disk.device == candidate.device else {
                        report.issues.append(LoginIssue(uuid: uuid, message: "设备标识已改变，原卷状态未确认"))
                        return
                    }
                    guard disk.canMount else { return }
                    guard let fileSystem = disk.fileSystemType.flatMap(VolumeFileSystem.init(name:)),
                          isExecutable(fileSystem.mountExecutable) else {
                        report.issues.append(LoginIssue(uuid: uuid, message: "挂载程序不可用；" + disk.loginStatus))
                        return
                    }
                    do { try fresh.prepareTarget(for: disk) }
                    catch {
                        report.issues.append(LoginIssue(uuid: uuid, message: error.localizedDescription + "；" + disk.loginStatus))
                        return
                    }
                    guard !isCancelled() else { return }
                    let command = fileSystem.mount(device: disk.device, target: disk.mountPoint, execute: execute)
                    report.record(discovery.verifyMount(of: disk, command: command))
                }
            } catch {
                report.issues.append(LoginIssue(uuid: candidate.uuid, message: "无法协调卷操作：" + error.localizedDescription))
            }
        }
        return report
    }
}

private extension LoginVolumeDiscovery {
    // This agent has no UI run loop. Finish verification synchronously, even on cancellation.
    func verifyMount(of disk: DiskInfo, command: CommandResult) -> LoginVolumeResult {
        let deadline = now() + VolumeOperation.verificationTimeout
        var actual = disk
        var mismatch: String?
        while true {
            do {
                let budget = deadline - now()
                if budget <= 0 {
                    if mismatch != nil { break }
                    throw VolumeQueryFailure.timedOut
                }
                let detail = try query.details(identifier: disk.device, timeout: min(3, budget))
                guard detail.device == disk.device, detail.uuid == disk.uuid else {
                    throw VolumeQueryFailure.malformed("设备标识或卷 UUID 已改变")
                }
                actual.isMounted = detail.currentMount != nil
                actual.currentMount = detail.currentMount ?? ""
            } catch {
                let reason = (error as? VolumeQueryFailure)?.message ?? error.localizedDescription
                actual.queryState = .unconfirmed(reason: reason)
                mismatch = nil
                break
            }
            guard command.success else { break }
            mismatch = VolumeOperation.mount.verificationFailure(actual: actual,
                targetMountPoint: disk.mountPoint, equivalent: LoginMountPoint.equivalent)
            let remaining = deadline - now()
            guard mismatch != nil, remaining > 0 else { break }
            sleep(min(VolumeOperation.verificationInterval, remaining))
        }
        let result = VolumeOperationResult(operation: .mount, commandSucceeded: command.success,
            commandMessage: command.success ? "挂载成功！" : command.operationFailureMessage, queryState: actual.queryState,
            commandOutcome: command.outcome, authorizationDenied: PermissionConfiguration.isAuthorizationDenied(command),
            verificationFailure: mismatch)
        return LoginVolumeResult(actual: actual, operation: result)
    }
}
