import Foundation

struct LoginVolumeResult {
    let actual: DiskInfo
    let operation: VolumeOperationResult
    let unmountOutcome: CommandOutcome?
    let mountOutcome: CommandOutcome?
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
            // A timed-out volume deliberately has no resolved target in this inventory.
            guard prior.isStateConfirmed, inventory.configuredPathByUUID[prior.uuid] != nil ||
                inventory.issues.contains(where: { $0.uuid == prior.uuid && $0.queryIssue?.failure == .timedOut })
            else { continue }
            let message: String
            if inventory.devicesByUUID[prior.uuid] == [prior.device],
               let current = inventory.candidates.first(where: { $0.uuid == prior.uuid }),
               current.hasSameIdentity(as: prior) {
                guard prior.isMounted != current.isMounted || prior.isVolumeWritable != current.isVolumeWritable ||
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
        if result.mountOutcome == nil {
            message = operation.commandMessage + "；" + actual.loginStatus
        } else if let mismatch = operation.verificationFailure {
            message = "挂载核实超时：" + mismatch
        } else {
            let reason = operation.commandSucceeded ? "挂载命令返回成功" : "挂载失败：" + operation.commandMessage
            message = reason + "；" + actual.loginStatus
        }
        let prefix = result.unmountOutcome != nil && result.mountOutcome != nil ? "卸载成功；" : ""
        issues.append(LoginIssue(uuid: actual.uuid, message: prefix + message))
    }
}

private extension DiskInfo {
    var loginStatus: String {
        if let reason = queryFailureMessage { return "卷状态未确认：" + reason }
        if let failure = ntfsWriteFailure { return "\(failure)（\(currentMount)）" }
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
                    let uuid = candidate.uuid
                    guard let (disk, mountExecutable, checked) = discovery.preflight(candidate,
                        isExecutable: isExecutable, report: &report) else { return }
                    var fresh = checked
                    if disk.canUnmount {
                        let check = MountAccess.request(.check, disk: disk, execute: execute)
                        if check.outcome == .volumeQueryTimedOut {
                            report.issues.append(LoginIssue(uuid: uuid, message: "预检时卷状态未确认：" + check.message))
                            return
                        }
                        guard check.success, check.stdout.isEmpty, check.stderr.isEmpty else {
                            let denied = check.processExited && check.outputComplete &&
                                PermissionConfiguration.isAuthorizationDenied(check)
                            var issue = denied ? "挂载免密授权被拒绝" : "无法确认挂载免密授权"
                            if check.success {
                                issue += "，预检返回了意外输出"
                            } else if check.outcome != .exited(0) {
                                issue += "：" + check.operationFailureMessage
                            }
                            report.issues.append(LoginIssue(uuid: uuid, message: issue + "；" + disk.loginStatus))
                            return
                        }
                        guard !isCancelled() else { return }
                        if let issue = MountAccess.mountAuthorizationIssue(disk, execute: execute) {
                            report.issues.append(LoginIssue(uuid: uuid, message: issue.rawValue + "；" + disk.loginStatus))
                            return
                        }
                        // The helper approves exact UTF-8 paths, including the spelling of Unicode names.
                        guard let (current, _, latest) = discovery.preflight(disk,
                            isExecutable: isExecutable, report: &report) else { return }
                        guard current == disk, current.mountPoint.utf8.elementsEqual(disk.mountPoint.utf8) else {
                            report.issues.append(LoginIssue(uuid: uuid, message: "预检期间挂载配置或卷状态已变化；" + current.loginStatus))
                            return
                        }
                        fresh = latest
                    }
                    do {
                        if disk.canUnmount {
                            try MountPoint.checkConfigurationFile(discovery.configURL.path, avoidingMount: disk.currentMount)
                        }
                        try fresh.prepareTarget(for: disk)
                    } catch {
                        report.issues.append(LoginIssue(uuid: uuid, message: error.localizedDescription + "；" + disk.loginStatus))
                        return
                    }
                    guard !isCancelled() else { return }
                    let result = discovery.mount(disk, mountExecutable: mountExecutable, execute: execute,
                        isExecutable: isExecutable, report: &report)
                    report.record(result)
                }
            } catch {
                report.issues.append(LoginIssue(uuid: candidate.uuid, message: "无法协调卷操作：" + error.localizedDescription))
            }
        }
        return report
    }
}

private extension LoginVolumeDiscovery {
    func preflight(_ candidate: DiskInfo, isExecutable: (String) -> Bool,
                   report: inout LoginMountReport) -> (DiskInfo, String, LoginInventory)? {
        let inventory = inspect(rechecking: candidate.device)
        guard !isCancelled() else { return nil }
        report.observe(inventory)
        let fresh = inventory.checkedForLogin()
        let uuid = candidate.uuid
        guard let disk = fresh.candidates.first(where: { $0.uuid == uuid }) else {
            report.collect(fresh.issues.filter { $0.uuid == uuid || $0.uuid == nil }, from: inventory)
            if candidate.canUnmount, fresh.skipped[uuid] == .offline,
               fresh.devicesByUUID.values.contains(where: { $0.contains(candidate.device) }) {
                report.issues.append(LoginIssue(uuid: uuid, message: "预检期间设备的卷 UUID 已改变，原卷状态未确认"))
            }
            return nil
        }
        guard disk.hasSameIdentity(as: candidate) else {
            report.issues.append(LoginIssue(uuid: uuid, message: "设备标识或文件系统已改变，原卷状态未确认"))
            return nil
        }
        guard let mountExecutable = disk.fileSystemType.flatMap(VolumeFileSystem.init(name:))?.mountExecutable else {
            let format = disk.fileSystemType ?? "未知文件系统"
            report.issues.append(LoginIssue(uuid: uuid, message: "受限挂载助手不支持挂载 \(format)；" + disk.loginStatus))
            return nil
        }
        guard isExecutable(mountExecutable) else {
            let reason = mountExecutable == NTFSDriver.executable ? NTFSDriver.missing : "挂载程序不可用"
            report.issues.append(LoginIssue(uuid: uuid, message: reason + "；" + disk.loginStatus))
            return nil
        }
        return (disk, mountExecutable, fresh)
    }

    // Once the first command starts, finish this volume even if the setting changes.
    func mount(_ disk: DiskInfo, mountExecutable: String, execute: CommandExecuting,
               isExecutable: (String) -> Bool, report: inout LoginMountReport) -> LoginVolumeResult {
        var unmountOutcome: CommandOutcome?
        if disk.canUnmount {
            let unmount = MountAccess.request(.remountUnmount, disk: disk, execute: execute)
            unmountOutcome = unmount.outcome
            func stopped(_ reason: String, recheckTimedOut: Bool = false) -> LoginVolumeResult {
                var actual = disk
                if recheckTimedOut {
                    actual.isTimeout = true
                    actual.queryState = .unconfirmed(reason: VolumeQueryFailure.timedOut.message)
                } else {
                    actual = readState(of: disk, after: unmount)
                }
                let prefix = unmount.success ? "卸载成功；未执行挂载：" : "卸载失败："
                let result = VolumeOperationResult(operation: .remount, commandSucceeded: false,
                    commandMessage: prefix + reason, queryState: actual.queryState, commandOutcome: unmount.outcome,
                    authorizationDenied: PermissionConfiguration.isAuthorizationDenied(unmount), processExited: unmount.processExited)
                return LoginVolumeResult(actual: actual, operation: result, unmountOutcome: unmount.outcome, mountOutcome: nil)
            }
            guard unmount.success else { return stopped(unmount.operationFailureMessage) }
            // Finish this volume on disable, but never reuse pre-unmount identity or conflict checks.
            var finishing = self
            finishing.isCancelled = { false }
            let inventory = finishing.inspect(rechecking: disk.device)
            report.observe(inventory)
            if inventory.recheckTimedOut {
                return stopped("无法核实原设备的卸载状态", recheckTimedOut: true)
            }
            let fresh = inventory.checkedForLogin()
            if let issue = fresh.issues.first(where: { $0.uuid == disk.uuid || $0.uuid == nil }) {
                return stopped(issue.message)
            }
            if fresh.skipped[disk.uuid] == .internalVolume { return stopped("已识别为内置卷") }
            guard fresh.targets.contains(where: { $0.uuid == disk.uuid && $0.path.utf8.elementsEqual(disk.mountPoint.utf8) })
                else { return stopped("挂载配置已变化或无法读取") }
            guard let current = fresh.candidates.first(where: { $0.uuid == disk.uuid }),
                  current.hasSameIdentity(as: disk), current.canMount
                else { return stopped("无法确认原设备、文件系统及卸载状态") }
            guard isExecutable(mountExecutable) else { return stopped("挂载程序不可用") }
            do { try fresh.prepareTarget(for: current) }
            catch { return stopped(error.localizedDescription) }
        }
        let command = MountAccess.request(.mount, disk: disk, execute: execute)
        return verifyMount(of: disk, command: command, unmountOutcome: unmountOutcome)
    }

    func readState(of disk: DiskInfo, after command: CommandResult, timeout: TimeInterval = 3) -> DiskInfo {
        var actual = disk
        guard command.processExited else {
            actual.markCommandStillRunning()
            return actual
        }
        do {
            guard command.outcome != .volumeQueryTimedOut, timeout > 0 else { throw VolumeQueryFailure.timedOut }
            let detail = try query.details(identifier: disk.device, timeout: min(3, timeout))
            guard detail.device == disk.device, detail.uuid == disk.uuid, detail.fileSystemType == disk.fileSystemType else {
                throw VolumeQueryFailure.malformed("设备标识、卷 UUID 或文件系统已改变")
            }
            actual.isMounted = detail.currentMount != nil
            actual.currentMount = detail.currentMount ?? ""
            actual.isVolumeWritable = detail.isVolumeWritable
        } catch {
            actual.isTimeout = (error as? VolumeQueryFailure) == .timedOut
            let reason = (error as? VolumeQueryFailure)?.message ?? error.localizedDescription
            actual.queryState = .unconfirmed(reason: reason)
        }
        return actual
    }

    // This agent has no UI run loop. Finish verification synchronously, even on cancellation.
    func verifyMount(of disk: DiskInfo, command: CommandResult, unmountOutcome: CommandOutcome?) -> LoginVolumeResult {
        let deadline = now() + VolumeOperation.verificationTimeout
        var actual = disk
        var mismatch: String?
        while true {
            let budget = deadline - now()
            if budget <= 0 && mismatch != nil { break }
            let previous = actual
            actual = readState(of: disk, after: command, timeout: budget)
            guard command.success, actual.isStateConfirmed else {
                mismatch = nil
                break
            }
            do {
                let remaining = deadline - now()
                guard remaining > 0 else { throw VolumeQueryFailure.timedOut }
                try actual.observeMountLocation(previous: previous, timeout: remaining)
                guard now() < deadline else { throw VolumeQueryFailure.timedOut }
            } catch {
                actual.isTimeout = true
                actual.queryState = .unconfirmed(reason: VolumeQueryFailure.timedOut.message)
                mismatch = nil
                break
            }
            switch VolumeOperation.mount.verificationFailure(actual: actual, targetMountPoint: disk.mountPoint) {
            case .writeAccess: mismatch = actual.loginStatus
            case .mountState(let reason): mismatch = reason
            case nil: mismatch = nil
            }
            let remaining = deadline - now()
            guard mismatch != nil, remaining > 0 else { break }
            sleep(min(VolumeOperation.verificationInterval, remaining))
        }
        let successMessage = disk.canUnmount ? "重新挂载成功" : "挂载成功！"
        let result = VolumeOperationResult(operation: disk.canUnmount ? .remount : .mount, commandSucceeded: command.success,
            commandMessage: command.success ? successMessage : command.operationFailureMessage, queryState: actual.queryState,
            commandOutcome: command.outcome, authorizationDenied: PermissionConfiguration.isAuthorizationDenied(command),
            verificationFailure: mismatch, processExited: command.processExited)
        return LoginVolumeResult(actual: actual, operation: result, unmountOutcome: unmountOutcome,
            mountOutcome: command.outcome)
    }
}
