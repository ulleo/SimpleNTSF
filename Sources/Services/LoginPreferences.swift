import Foundation
import Combine

@MainActor
final class LoginPreferences: ObservableObject {
    @Published private(set) var setting = LoginSetting(isOn: false)
    @Published private(set) var updating = false
    @Published private(set) var notificationWarning: String?
    @Published private(set) var explainingNotifications = false

    private let task: () -> LoginTask
    private let notifications: LoginNotifications
    private var openedWindow = false
    private var disabling = false
    private var terminationReply: (() -> Void)?

    init(task: @escaping () -> LoginTask = { .system }, notifications: LoginNotifications = SystemLoginNotifications()) {
        self.task = task
        self.notifications = notifications
    }

    func openWindow() -> LoginNotice? {
        guard !openedWindow else { return nil }
        openedWindow = true
        return task().pendingNotice()
    }

    func didPresent(_ notice: LoginNotice) {
        task().didPresent(notice)
    }

    func deferTerminationIfNeeded(_ reply: @escaping () -> Void) -> Bool {
        guard disabling else { return false }
        terminationReply = reply
        return true
    }

    func refresh() { update(enabled: nil) }

    func setEnabled(_ enabled: Bool) { update(enabled: enabled) }

    private func update(enabled: Bool?) {
        guard !updating else { return }
        disabling = enabled == false
        updating = true
        explainingNotifications = enabled == true
        DispatchQueue.global(qos: .userInitiated).async { [task] in
            let login = task()
            let value = enabled.map(login.setEnabled) ?? login.setting()
            Task { @MainActor in
                self.setting = value
                if value.isOn, !(await self.notifications.canSubmit(requestIfNeeded: enabled == true)) {
                    self.notificationWarning = "无法收到自动挂载失败通知，下次打开应用时将显示异常汇总。"
                } else {
                    self.notificationWarning = nil
                }
                self.explainingNotifications = false
                self.disabling = false
                self.updating = false
                self.terminationReply?()
                self.terminationReply = nil
            }
        }
    }
}
