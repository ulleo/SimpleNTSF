import Foundation

private final class SimulatedItem: LoginItem {
    var status = LoginItemStatus.notRegistered
    func register() { status = .enabled }
    var onUnregister: (() -> Void)?
    func unregister() {
        status = .notRegistered
        onUnregister?()
    }
}

private func waitUntil(_ ready: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(ready(), "timed out waiting for a manual operation")
}

private let a = "AAAAAAAA-1234-1234-1234-123456789ABC"
private let b = "BBBBBBBB-1234-1234-1234-123456789ABC"
private let arguments = ["--mount-at-login"]

private func window(in directory: URL, onVerification: @escaping () -> Void = {}) -> DiskManager {
    var unmounted = Set<String>()
    let manager = DiskManager(configURL: directory.appendingPathComponent(Constants.configFileName), queryDisk: { disk in
        var actual = disk
        actual.device = disk.uuid == a ? "disk20s1" : "disk21s1"
        actual.isMounted = !unmounted.contains(disk.uuid)
        actual.currentMount = actual.isMounted ? actual.mountPoint : ""
        if !actual.isMounted { onVerification() }
        return actual
    }, executeOperation: { operation, disk in
        precondition(operation == .unmount)
        unmounted.insert(disk.uuid)
        return (true, "unmounted")
    })
    var loaded = false
    manager.loadConfig { loaded = true }
    waitUntil { loaded }
    return manager
}

@main
struct LoginCoordinationTests {
    private static func expectBusy(_ manager: DiskManager) {
        var result: VolumeOperationResult?
        manager.performOperation(uuid: a, operation: .unmount) { result = $0 }
        precondition(result?.commandMessage.contains("正在操作") == true,
                     "another request must be rejected immediately, without queueing")
    }

    static func main() throws {
        if CommandLine.arguments.count == 2 {
            expectBusy(window(in: URL(fileURLWithPath: CommandLine.arguments[1])))
            return
        }
        if CommandLine.arguments.count == 3 {
            let directory = URL(fileURLWithPath: CommandLine.arguments[1])
            let item = SimulatedItem()
            item.status = .enabled
            let task = LoginTask(directory: directory, item: item, session: { CommandLine.arguments[2] })
            let action = task.launch(arguments: arguments, launchedByAgent: true) { run in
                func signal(_ event: String) { FileHandle.standardOutput.write(Data(event.utf8)) }
                try! run.perform(uuid: a) {
                    signal("unmount")
                    precondition(readLine() == "continue")
                    signal("mount failed")
                    signal("verify")
                    precondition(readLine() == "verified")
                }
                try! run.perform(uuid: b) { fatalError("a cancelled run must not start B") }
                signal("notify")
                precondition(readLine() == "denied")
                signal("saved")
            }
            precondition(action == .exit)
            return
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = SimulatedItem()
        var session = "first"
        let task = LoginTask(directory: directory, item: item, session: { session })
        precondition(task.setEnabled(true).isOn)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        try "\(a):\(home)/A\n\(b):\(home)/B\n".write(to: directory.appendingPathComponent(Constants.configFileName),
                                                       atomically: true, encoding: .utf8)
        session = "second"
        var automatic = [String]()
        let action = task.launch(arguments: arguments, launchedByAgent: true) { run in
            var seconds = 0
            while seconds < 5 {
                seconds += 1
                if seconds == 2 {
                    let manual = window(in: directory)
                    var result: VolumeOperationResult?
                    manual.performOperation(uuid: b.lowercased(), operation: .unmount) { result = $0 }
                    waitUntil { result != nil }
                    precondition(result?.success == true)
                }
            }
            for uuid in [a, b] {
                try! run.perform(uuid: uuid) { automatic.append(uuid) }
            }
        }
        precondition(action == .exit && automatic == [a], "the login task must leave manually unmounted B alone")
        session = "third"
        _ = task.launch(arguments: arguments, launchedByAgent: true) { run in
            try! run.perform(uuid: b) { automatic.append(b) }
        }
        precondition(automatic == [a, b], "manual work only excludes a volume from its current login")
        print("PASS: manual unmount during login wait excludes a volume for just that run")

        session = "fourth"
        let otherWindow = window(in: directory)
        _ = task.launch(arguments: arguments, launchedByAgent: true) { run in
            try! run.perform(uuid: a.lowercased()) {
                automatic.append(a)
                expectBusy(otherWindow)
                let otherProcess = Process()
                otherProcess.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                otherProcess.arguments = [directory.path]
                try otherProcess.run()
                otherProcess.waitUntilExit()
                precondition(otherProcess.terminationStatus == 0, "the login task must exclude a separate process")
                var result: VolumeOperationResult?
                otherWindow.performOperation(uuid: b, operation: .unmount) { result = $0 }
                waitUntil { result != nil }
                precondition(result?.success == true, "another volume must still be available")
            }
            try! run.perform(uuid: b) { automatic.append(b) }
        }
        precondition(automatic == [a, b, a], "a manual operation while A is busy must remove B from this login")
        precondition(otherWindow.operationResults[a] == nil, "an overlapping request must not be replayed")
        var after: VolumeOperationResult?
        otherWindow.performOperation(uuid: a, operation: .unmount) { after = $0 }
        waitUntil { after != nil }
        precondition(after?.success == true, "the manual window must still work after the login task exits")
        print("PASS: concurrent windows and processes reject the same volume while B stays available")

        let verifying = DispatchSemaphore(value: 0), releaseVerification = DispatchSemaphore(value: 0)
        let earlier = window(in: directory) {
            verifying.signal()
            precondition(releaseVerification.wait(timeout: .now() + 5) == .success)
        }
        var verified: VolumeOperationResult?
        earlier.performOperation(uuid: a, operation: .unmount) { verified = $0 }
        precondition(verifying.wait(timeout: .now() + 5) == .success)
        session = "verification"
        _ = task.launch(arguments: arguments, launchedByAgent: true) { run in
            expectBusy(window(in: directory))
            releaseVerification.signal()
            waitUntil { verified != nil }
            precondition(verified?.success == true)
            try! run.perform(uuid: a) { fatalError("manual work completed during login wait must not be undone") }
        }
        print("PASS: a manual operation finishing during login wait stays excluded after verification")

        session = "fifth"
        // A is last in the manual batch. It must not be queued behind B.
        try "\(b):\(home)/B\n\(a):\(home)/A\n".write(to: directory.appendingPathComponent(Constants.configFileName),
                                                       atomically: true, encoding: .utf8)
        let batchWindow = window(in: directory)
        var batch: BatchOperationResult?
        _ = task.launch(arguments: arguments, launchedByAgent: true) { run in
            try! run.perform(uuid: a) {
                var busy = ""
                batchWindow.performBatch(operation: .unmount, onBusy: { busy = $0 }) { batch = $0 }
                precondition(busy.contains("正在操作"), "a busy batch target must be reported immediately")
            }
            waitUntil { batch != nil }
            try! run.perform(uuid: b) { fatalError("manual batch work must remove B from this login") }
        }
        precondition(batch?.items.map(\.status) == [.succeeded, .failed])
        precondition(batchWindow.disks.first(where: { $0.uuid == a })?.isMounted == true,
                     "the rejected target must not be replayed even if it becomes available")
        print("PASS: manual batch rejects a busy target immediately and still processes other volumes")

        session = "sixth"
        let stopped = DispatchSemaphore(value: 0)
        _ = task.launch(arguments: arguments, launchedByAgent: true) { run in
            precondition(!run.isCancelled())
            DispatchQueue.global().async {
                _ = task.setEnabled(false)
                stopped.signal()
            }
            waitUntil { !task.setting().isOn }
            precondition(task.setEnabled(true).isOn)
            precondition(run.isCancelled(), "turning back on must not revive a cancelled scan")
            try! run.perform(uuid: a) { fatalError("late scan results must not start a command") }
        }
        precondition(stopped.wait(timeout: .now() + 5) == .success && task.setting().isOn)
        _ = task.launch(arguments: arguments, launchedByAgent: true) { _ in
            fatalError("a same-session restart must not replay the cancelled run")
        }
        print("PASS: disabling then re-enabling cancels the scan permanently for this login")

        session = "seventh"
        let agent = Process()
        let input = Pipe(), events = Pipe()
        agent.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        agent.arguments = [directory.path, session]
        agent.standardInput = input
        agent.standardOutput = events
        try agent.run()
        func expectEvent(_ event: String) {
            precondition(events.fileHandleForReading.readData(ofLength: event.utf8.count) == Data(event.utf8))
        }
        let unregistered = DispatchSemaphore(value: 0)
        item.onUnregister = { unregistered.signal() }
        expectEvent("unmount")
        DispatchQueue.global().async {
            precondition(!task.setEnabled(false).isOn)
            stopped.signal()
        }
        waitUntil { !task.setting().isOn }
        precondition(unregistered.wait(timeout: .now() + 0.1) == .timedOut, "must not terminate an agent between commands")
        input.fileHandleForWriting.write(Data("continue\n".utf8))
        expectEvent("mount failed")
        expectEvent("verify")
        expectBusy(window(in: directory))
        input.fileHandleForWriting.write(Data("verified\n".utf8))
        expectEvent("notify")
        precondition(unregistered.wait(timeout: .now() + 0.1) == .timedOut, "must await notification acceptance or fallback")
        input.fileHandleForWriting.write(Data("denied\n".utf8))
        expectEvent("saved")
        precondition(unregistered.wait(timeout: .now() + 5) == .success)
        precondition(stopped.wait(timeout: .now() + 5) == .success)
        agent.waitUntilExit()
        precondition(agent.terminationStatus == 0 && item.status == .notRegistered)
        session = "eighth"
        _ = task.launch(arguments: arguments, launchedByAgent: true) { _ in fatalError("login must remain disabled") }
        print("PASS: disabling waits for the active volume, verification and notification fallback before unregistering")

        try Data([0xff]).write(to: directory.appendingPathComponent("login.plist"))
        let independent = window(in: directory)
        var manualResult: VolumeOperationResult?
        independent.performOperation(uuid: a, operation: .unmount) { manualResult = $0 }
        waitUntil { manualResult != nil }
        precondition(manualResult?.success == true, "a broken login setting must not disable manual operation")
        print("PASS: manual volume management stays available when login settings cannot be read")
    }
}
