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
                    guard let (disk, fileSystem, checked) = discovery.preflight(candidate,
                        isExecutable: isExecutable, report: &report) else { return }
                    var fresh = checked
                    if disk.canUnmount {
                        if let issue = fileSystem.authorizationIssue(for: disk, execute: execute) {
                            report.issues.append(LoginIssue(uuid: uuid, message: issue + "；" + disk.loginStatus))
                            return
                        }
                        // A slow policy lookup may outlive the configuration, device or its original mount.
                        guard let (current, _, latest) = discovery.preflight(disk,
                            isExecutable: isExecutable, report: &report) else { return }
                        guard current == disk else {
                            report.issues.append(LoginIssue(uuid: uuid, message: "预检期间挂载配置或卷状态已变化；" + current.loginStatus))
                            return
                        }
                        fresh = latest
                    }
                    do { try fresh.prepareTarget(for: disk) }
                    catch {
                        report.issues.append(LoginIssue(uuid: uuid, message: error.localizedDescription + "；" + disk.loginStatus))
                        return
                    }
                    guard !isCancelled() else { return }
                    let result = discovery.mount(disk, as: fileSystem, execute: execute,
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
                   report: inout LoginMountReport) -> (DiskInfo, VolumeFileSystem, LoginInventory)? {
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
        guard disk.device == candidate.device else {
            report.issues.append(LoginIssue(uuid: uuid, message: "设备标识已改变，原卷状态未确认"))
            return nil
        }
        guard let fileSystem = disk.fileSystemType.flatMap(VolumeFileSystem.init(name:)),
              isExecutable(fileSystem.mountExecutable) else {
            report.issues.append(LoginIssue(uuid: uuid, message: "挂载程序不可用；" + disk.loginStatus))
            return nil
        }
        return (disk, fileSystem, fresh)
    }

    // Once the first command starts, finish this volume even if the setting changes.
    func mount(_ disk: DiskInfo, as fileSystem: VolumeFileSystem, execute: CommandExecuting,
               isExecutable: (String) -> Bool, report: inout LoginMountReport) -> LoginVolumeResult {
        var unmountOutcome: CommandOutcome?
        if disk.canUnmount {
            let unmount = VolumeFileSystem.unmount(device: disk.device, execute: execute)
            unmountOutcome = unmount.outcome
            func stopped(_ reason: String) -> LoginVolumeResult {
                let actual = readState(of: disk)
                let prefix = unmount.success ? "卸载成功；未执行挂载：" : "卸载失败："
                let result = VolumeOperationResult(operation: .remount, commandSucceeded: false,
                    commandMessage: prefix + reason, queryState: actual.queryState, commandOutcome: unmount.outcome,
                    authorizationDenied: PermissionConfiguration.isAuthorizationDenied(unmount))
                return LoginVolumeResult(actual: actual, operation: result, unmountOutcome: unmount.outcome, mountOutcome: nil)
            }
            guard unmount.success else { return stopped(unmount.operationFailureMessage) }
            // Finish this volume on disable, but never reuse pre-unmount identity or conflict checks.
            var finishing = self
            finishing.isCancelled = { false }
            let inventory = finishing.inspect(rechecking: disk.device)
            report.observe(inventory)
            let fresh = inventory.checkedForLogin()
            if let issue = fresh.issues.first(where: { $0.uuid == disk.uuid || $0.uuid == nil }) {
                return stopped(issue.message)
            }
            if fresh.skipped[disk.uuid] == .internalVolume { return stopped("已识别为内置卷") }
            guard fresh.targets.contains(where: { $0.uuid == disk.uuid && $0.path == disk.mountPoint })
                else { return stopped("挂载配置已变化或无法读取") }
            guard let current = fresh.candidates.first(where: { $0.uuid == disk.uuid }),
                  current.device == disk.device, current.fileSystemType == disk.fileSystemType, current.canMount
                else { return stopped("无法确认原设备、文件系统及卸载状态") }
            guard isExecutable(fileSystem.mountExecutable) else { return stopped("挂载程序不可用") }
            do { try fresh.prepareTarget(for: current) }
            catch { return stopped(error.localizedDescription) }
        }
        let command = fileSystem.mount(device: disk.device, target: disk.mountPoint, execute: execute)
        return verifyMount(of: disk, command: command, unmountOutcome: unmountOutcome)
    }

    func readState(of disk: DiskInfo, timeout: TimeInterval = 3) -> DiskInfo {
        var actual = disk
        do {
            guard timeout > 0 else { throw VolumeQueryFailure.timedOut }
            let detail = try query.details(identifier: disk.device, timeout: min(3, timeout))
            guard detail.device == disk.device, detail.uuid == disk.uuid, detail.fileSystemType == disk.fileSystemType else {
                throw VolumeQueryFailure.malformed("设备标识、卷 UUID 或文件系统已改变")
            }
            actual.isMounted = detail.currentMount != nil
            actual.currentMount = detail.currentMount ?? ""
        } catch {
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
            actual = readState(of: disk, timeout: budget)
            guard command.success, actual.isStateConfirmed else {
                mismatch = nil
                break
            }
            mismatch = VolumeOperation.mount.verificationFailure(actual: actual,
                targetMountPoint: disk.mountPoint, equivalent: LoginMountPoint.equivalent)
            let remaining = deadline - now()
            guard mismatch != nil, remaining > 0 else { break }
            sleep(min(VolumeOperation.verificationInterval, remaining))
        }
        let successMessage = disk.canUnmount ? "重新挂载成功" : "挂载成功！"
        let result = VolumeOperationResult(operation: disk.canUnmount ? .remount : .mount, commandSucceeded: command.success,
            commandMessage: command.success ? successMessage : command.operationFailureMessage, queryState: actual.queryState,
            commandOutcome: command.outcome, authorizationDenied: PermissionConfiguration.isAuthorizationDenied(command),
            verificationFailure: mismatch)
        return LoginVolumeResult(actual: actual, operation: result, unmountOutcome: unmountOutcome,
            mountOutcome: command.outcome)
    }
}

private extension VolumeFileSystem {
    func authorizationIssue(for disk: DiskInfo, execute: CommandExecuting) -> String? {
        let argv = [mountExecutable] + mountArguments(device: disk.device, target: disk.mountPoint)
        // With a specific command, -ll queries policy without running it and -k ignores cached credentials.
        // This cannot guarantee later policy, PAM or driver success. Never run -k by itself.
        let check = execute("/usr/bin/sudo", ["-n", "-k", "-ll", "--"] + argv, 15)
        let unknown = "无法确认挂载免密授权"
        let command = argv.joined(separator: " ")
        // listpw applies to the policy query itself. A password prompt here says nothing about mounting.
        guard check.processExited, check.outputComplete else { return unknown }
        if check.outcome == .exited(1), check.stdout.isEmpty,
           let error = String(data: check.stderr, encoding: .utf8),
           error.contains(" is not in the sudoers file.") || error.contains(" is not allowed to run sudo on ") ||
           error.contains(" may not run sudo on ") || error.contains(" is not allowed to execute '\(command)' as ") {
            return "挂载免密授权被拒绝"
        }
        // Require the exact command plus explicit EXEC and NOPASSWD. Older or localized replies
        // without this long-form sudoers entry leave the current mount in place.
        guard check.success, check.stderr.isEmpty, let output = String(data: check.stdout, encoding: .utf8) else {
            return unknown
        }
        let fields = output.components(separatedBy: "\n")
        guard fields.count == 7, fields[6].isEmpty,
              fields[0].hasPrefix("Sudoers entry: /"),
              ["    RunAsUsers: ALL", "    RunAsUsers: root"].contains(fields[1]),
              fields[3] == "    Commands:", fields[4] == "\t" + mountExecutable,
              fields[5].utf8.elementsEqual(("    Matched: " + command).utf8) else { return unknown }
        switch fields[2] {
        case "    Options: !noexec, !authenticate": return nil
        case "    Options: !noexec, authenticate", "    Options: authenticate": return "挂载命令要求认证，未获免密授权"
        case "    Options: noexec, !authenticate": return "挂载权限禁止执行辅助程序"
        default: return unknown
        }
    }
}
