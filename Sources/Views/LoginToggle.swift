import SwiftUI

@MainActor
final class LoginPreferences: ObservableObject {
    @Published private(set) var setting = LoginSetting(isOn: false)
    @Published private(set) var updating = false

    func refresh() {
        update { LoginTask.system.setting() }
    }

    func setEnabled(_ enabled: Bool) {
        update { LoginTask.system.setEnabled(enabled) }
    }

    private func update(_ operation: @escaping () -> LoginSetting) {
        guard !updating else { return }
        updating = true
        DispatchQueue.global(qos: .userInitiated).async {
            let value = operation()
            DispatchQueue.main.async {
                self.setting = value
                self.updating = false
            }
        }
    }
}

struct LoginToggle: View {
    @EnvironmentObject private var preferences: LoginPreferences

    var body: some View {
        HStack(spacing: 8) {
            Toggle("登录后自动挂载", isOn: Binding(get: { preferences.setting.isOn }, set: preferences.setEnabled))
                .toggleStyle(.switch)
                .disabled(preferences.updating)
            switch preferences.setting.status {
            case .normal:
                Text("从下次登录起，在后台处理已配置的外置卷。").foregroundColor(.secondary)
            case .requiresApproval:
                Text("等待批准，请在系统设置的“登录项”中允许后台运行。").foregroundColor(.orange)
            case .disabledBySystem:
                Text("系统已禁用登录项，请在系统设置中允许后台运行或尝试关闭后重新开启。").foregroundColor(.orange)
            case .failure(let reason):
                Text(reason).foregroundColor(.red)
            }
        }
        .font(.caption)
        .onAppear { preferences.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            preferences.refresh()
        }
    }
}
