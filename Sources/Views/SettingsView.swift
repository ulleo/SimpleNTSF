import SwiftUI
import ServiceManagement

extension PermissionSetup {
    var needsAttention: Bool {
        switch status {
        case .missing, .incomplete, .unsupported, .legacy: return true
        case .configured, .unreadable: return false
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var login: LoginPreferences
    @ObservedObject var permissions: PermissionSetup
    let authorizationFailures: [String: String]
    @EnvironmentObject private var manager: DiskManager
    @State private var proposal: MountPolicy?
    @State private var includeNTFS = false
    @State private var confirmRevocation = false
    private var busy: Bool {
        permissions.isConfiguring || manager.isBatchOperating || !manager.operatingUUIDs.isEmpty
    }
    @State private var settingsError: String?

    private var notificationState: String {
        guard !login.updating else { return "正在更新…" }
        guard login.setting.isOn else { return "未启用" }
        return login.notificationWarning == nil ? "可发送" : "不可用"
    }

    private var permissionHint: String {
        switch permissions.status {
        case .unreadable: return "系统限制读取权限文件，当前授权未确认。可核对并替换旧授权，或单独撤销。"
        case .configured: return "已核实助手规则。新卷、改路径或删除配置后，请更新授权。"
        case .missing: return "首次使用前，请核对卷和目标挂载点，再由管理员批准。"
        default: return permissions.status.message
        }
    }

    private var notificationHint: String {
        if let warning = login.notificationWarning { return warning }
        if login.explainingNotifications { return "正在申请通知权限，仅用于发送自动挂载异常汇总。" }
        if login.setting.isOn { return "仅在自动挂载出现异常时发送一条汇总通知。" }
        return "首次开启自动挂载时可能请求通知权限。仅在发生异常时通知。"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                group("访问与挂载") {
                    row("lock.shield.fill", "受限挂载", permissionHint) {
                        VStack(alignment: .trailing, spacing: 7) {
                            Button("核对授权…") {
                                settingsError = nil
                                do {
                                    includeNTFS = NTFSInstallation.supported
                                    proposal = try manager.permissionPolicy()
                                }
                                catch { settingsError = error.localizedDescription }
                            }
                            .disabled(manager.isLoading)
                            Button("撤销授权…", role: .destructive) { confirmRevocation = true }
                                .buttonStyle(.link)
                        }
                        .disabled(busy)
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
                    row("externaldrive.fill", "可移除宗卷访问", "首次访问时请核对提示中的应用名。若已拒绝，到“文件和文件夹”中允许 umt 访问可移除宗卷。") {
                        Button("隐私设置 ↗") { openSettings("com.apple.preference.security?Privacy_FilesAndFolders") }
                    }
                    Divider()
                    row("shippingbox.fill", "NTFS 读写", "请先安装 macFUSE，再通过 Homebrew 安装兼容的 ntfs-3g-mac，然后核对授权。其他格式使用系统挂载程序。",
                        state: FileManager.default.isExecutableFile(atPath: NTFSDriver.executable) ? "已安装副本" : "待配置") {
                        EmptyView()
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
                    Text("umt · ulleo Mount Tool  v\(Constants.appVersion)").foregroundColor(.secondary)
                    Spacer()
                    Link("项目主页 ↗", destination: URL(string: "https://github.com/ulleo/umt")!)
                }
                .font(.callout)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
        }
        .sheet(isPresented: Binding(get: { proposal != nil }, set: { if !$0 { proposal = nil } })) {
            if let policy = proposal { approvalSheet(policy) }
        }
        .alert("撤销 umt 挂载授权？", isPresented: $confirmRevocation) {
            Button("取消", role: .cancel) {}
            Button("撤销授权", role: .destructive) { permissions.revoke() }.disabled(busy)
        } message: {
            Text("管理员确认后将移除当前用户的专用规则及受限助手。挂载配置和已挂载的卷保持原样。登录项与隐私权限需单独管理。")
        }
    }

    private func approvalSheet(_ policy: MountPolicy) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("核对挂载授权", systemImage: "lock.shield").font(.title2.bold())
            Text("管理员确认后，以下清单将替换旧授权，包含离线卷。当前账户下的其他程序也能调用助手，对这些外置卷执行挂载或普通卸载。")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(policy.targets.keys.sorted(), id: \.self) { uuid in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(policy.targets[uuid] ?? "").fontWeight(.medium)
                            Text(uuid).font(.system(.caption, design: .monospaced)).foregroundColor(.secondary)
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(14)
            }
            .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
            .frame(height: 174)
            Text(includeNTFS
                ? "本次将安装已核验的 mount_ntfs 和依赖文件。之后更新 Homebrew 不会自动替换这套文件。"
                : "未找到兼容的 Homebrew 驱动。若 umt 已安装 NTFS 驱动，将校验后保留，校验失败会停止本次授权更新。若未安装，本次只授权系统挂载程序。")
            Text("新增卷或改路径后须重新批准。删除配置后须更新或撤销授权，旧授权才会失效。")
                .foregroundColor(.secondary)
            HStack {
                Spacer()
                Button("取消") { proposal = nil }.keyboardShortcut(.cancelAction)
                Button("请求管理员批准") {
                    proposal = nil
                    guard (try? manager.permissionPolicy()) == policy else {
                        settingsError = "配置已变化，请刷新后重新核对授权。"
                        return
                    }
                    permissions.configure(policy: policy, includeNTFS: includeNTFS)
                }
                .disabled(busy)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 520)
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
