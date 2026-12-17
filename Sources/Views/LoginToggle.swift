import SwiftUI

extension LoginSetting {
    var statusLabel: String {
        switch status {
        case .normal: return isOn ? "已开启" : "已关闭"
        case .disabledBySystem: return "系统已停用登录项"
        case .requiresApproval: return "登录项待批准"
        case .failure: return "登录项设置失败"
        }
    }

    var guidance: String? {
        switch status {
        case .normal: return nil
        case .requiresApproval: return "等待批准，请在登录项中允许后台运行。"
        case .disabledBySystem: return "系统已停用登录项，请允许后台运行，或关闭开关后重新开启。"
        case .failure(let reason): return reason
        }
    }
}

struct LoginToggle: View {
    @EnvironmentObject private var preferences: LoginPreferences
    let showSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Image(systemName: "power").font(.system(size: 15, weight: .medium)).frame(width: 19)
                Text("登录后自动挂载").fontWeight(.medium)
                Spacer(minLength: 0)
                Toggle("登录后自动挂载", isOn: Binding(get: { preferences.setting.isOn }, set: preferences.setEnabled))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(.blue)
                    .disabled(preferences.updating)
                    .help("从下次登录起，在后台处理已配置的外置卷。")
            }
            if let reason = preferences.setting.guidance {
                settingsHint(preferences.setting.statusLabel, icon: "exclamationmark.circle", detail: reason, color: .orange)
            }
            if preferences.explainingNotifications {
                Text("仅在自动挂载异常时发送一条汇总通知。")
                    .font(.caption).foregroundColor(.secondary)
            } else if let warning = preferences.notificationWarning {
                settingsHint("通知不可用，异常将在应用内显示", icon: "bell.slash", detail: warning, color: .secondary)
            }
        }
    }

    private func settingsHint(_ text: String, icon: String, detail: String, color: Color) -> some View {
        Button(action: showSettings) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: icon)
                Text(text).multilineTextAlignment(.leading)
            }
            .font(.system(size: 11))
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain).help(detail).accessibilityLabel(detail)
    }
}
