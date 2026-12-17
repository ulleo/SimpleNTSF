import SwiftUI
import ServiceManagement

extension PermissionSetup {
    var needsAttention: Bool {
        switch status {
        case .missing, .incomplete, .unsupported: return true
        case .configured, .unreadable: return false
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var login: LoginPreferences
    @ObservedObject var permissions: PermissionSetup
    let authorizationFailures: [String: String]
    @State private var confirmConfiguration = false
    @State private var settingsError: String?

    private var notificationState: String {
        guard !login.updating else { return "正在更新…" }
        guard login.setting.isOn else { return "未启用" }
        return login.notificationWarning == nil ? "可发送" : "不可用"
    }

    private var permissionHint: String {
        switch permissions.status {
        case .unreadable where !authorizationFailures.isEmpty:
            return "当前用户无法读取配置文件。请核对命令权限后手动重试。"
        case .unreadable: return "当前用户无法读取配置文件。若挂载正常，无需重新授权。"
        case .configured: return "配置内容已核实。实际授权以命令执行结果为准。"
        case .missing: return "未找到免密配置。挂载和卸载需要对应命令的免密权限。"
        default: return permissions.status.message
        }
    }

    private var notificationHint: String {
        if let warning = login.notificationWarning { return warning }
        if login.explainingNotifications { return "正在申请通知权限，仅用于发送自动挂载异常汇总。" }
        if login.setting.isOn { return "仅在自动挂载出现异常时发送一条汇总通知。" }
        return "首次开启自动挂载时可能请求通知权限。仅在发生异常时通知。"
    }

    private var ntfsHint: String {
        var isDirectory: ObjCBool = false
        let path = Constants.mountNTFSPath
        let found = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: path)
        return found ? "已找到 mount_ntfs。使用前请确认驱动与 macFUSE 可用。" :
            "未找到可执行的 mount_ntfs。仅挂载 NTFS 卷时需要额外驱动。"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                group("访问与挂载") {
                    row("lock.shield.fill", "免密挂载", permissionHint) {
                        if permissions.isConfiguring {
                            ProgressView().controlSize(.small)
                        } else {
                            Button(permissions.status == .missing ? "配置权限…" : "重新配置…") {
                                confirmConfiguration = true
                            }
                        }
                    }
                    if permissions.isConfiguring {
                        feedback("正在等待管理员授权…", color: .secondary)
                    } else if let result = permissions.result {
                        feedback("上次配置结果：" + result.message, color: result.success ? .green : .secondary)
                    }
                    if !authorizationFailures.isEmpty {
                        feedback("上次操作授权失败：" + authorizationFailures.sorted(by: { $0.key < $1.key }).map(\.value).joined(separator: "、"), color: .orange)
                    }
                    Divider()
                    row("externaldrive.fill", "可移除宗卷访问", "首次访问时请核对提示中的应用名。若已拒绝，到“文件和文件夹”中允许 SimpleNTFS 访问可移除宗卷。") {
                        Button("隐私设置 ↗") { openSettings("com.apple.preference.security?Privacy_FilesAndFolders") }
                    }
                    Divider()
                    row("shippingbox.fill", "NTFS 驱动", ntfsHint) {
                        Link("安装说明 ↗", destination: URL(string: "https://github.com/ulleo/SimpleNTSF#readme")!)
                            .help(Constants.mountNTFSPath)
                    }
                }

                group("登录与通知") {
                    row("power", "登录后自动挂载", login.setting.guidance ??
                        "登录 5 秒后处理已连接的外置卷。之后接入的卷请手动挂载。",
                        state: login.updating ? "正在更新…" : login.setting.statusLabel) {
                        Button("登录项 ↗") {
                            if #available(macOS 13.0, *) {
                                SMAppService.openSystemSettingsLoginItems()
                            } else {
                                openSettings("com.apple.preferences.users?LoginItems")
                            }
                        }
                    }
                    Divider()
                    row("bell.fill", "异常通知", notificationHint, state: notificationState) {
                        Button("通知设置 ↗") { openSettings("com.apple.preference.notifications") }
                    }
                }

                if let error = settingsError { Text(error).foregroundColor(.orange) }
                HStack {
                    Text("SimpleNTFS  v\(Constants.appVersion)").foregroundColor(.secondary)
                    Spacer()
                    Link("项目主页 ↗", destination: URL(string: "https://github.com/ulleo/SimpleNTSF")!)
                }
                .font(.callout)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
        }
        .alert("配置免密挂载权限？", isPresented: $confirmConfiguration) {
            Button("取消", role: .cancel) {}
            Button("继续授权") { permissions.configure() }
        } message: {
            Text("将请求管理员确认，写入或替换 \(Constants.sudoersFilePath)。当前用户将能免密码以管理员身份运行以下命令，授权也适用于其他应用和终端。\n\n" + VolumeFileSystem.requiredPermissionCommands.joined(separator: "\n"))
        }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 15, weight: .semibold))
            VStack(spacing: 0, content: content)
                .padding(.horizontal, 14)
                .background(Color.secondary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.17)))
        }
    }

    private func row<Action: View>(_ icon: String, _ title: String, _ detail: String, state: String? = nil,
                                   @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.blue)
                .frame(width: 30, height: 30)
                .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title).fontWeight(.semibold)
                    if let state = state {
                        Text(state).font(.callout).foregroundColor(.secondary)
                    }
                }
                Text(detail).font(.callout).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            action().fixedSize()
        }
        .padding(.vertical, 12)
    }

    private func feedback(_ message: String, color: Color) -> some View {
        Text(message).font(.callout).foregroundColor(color).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 42).padding(.bottom, 12)
    }

    private func openSettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:" + pane), NSWorkspace.shared.open(url) else {
            settingsError = "无法打开系统设置，请从苹果菜单进入系统设置并选择相应项目。"
            return
        }
        settingsError = nil
    }
}
