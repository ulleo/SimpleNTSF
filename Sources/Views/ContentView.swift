import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var manager: DiskManager
    @EnvironmentObject private var permissionSetup: PermissionSetup
    @EnvironmentObject private var login: LoginPreferences
    @State private var selection: String?
    @State private var showingSettings = false
    @State private var showingAddDialog = false
    @State private var newUUID = ""
    @State private var newMountPoint = ""
    @State private var notice: OperationNotice?
    @State private var pendingNoticeID: UUID?
    @State private var loginNotice: LoginNotice?
    @State private var editingDisk: DiskInfo?
    @State private var deletingDisk: DiskInfo?

    private var selectedDisk: DiskInfo? {
        manager.disks.first { $0.uuid == selection }
            ?? manager.disks.first(where: \.isStateConfirmed)
            ?? manager.disks.first
    }

    private var busy: Bool { permissionSetup.isConfiguring || manager.isBatchOperating || !manager.operatingUUIDs.isEmpty }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Color(nsColor: .separatorColor).frame(width: 1)
            VStack(spacing: 0) {
                toolbar
                Divider()
                notices
                if showingSettings {
                    SettingsView(permissions: permissionSetup, authorizationFailures: manager.authorizationFailures)
                } else if let disk = selectedDisk {
                    let operating = manager.operatingUUIDs.contains(disk.uuid)
                    VolumeDetail(disk: disk, operating: operating, batch: manager.isBatchOperating || permissionSetup.isConfiguring,
                                 result: manager.operationResults[disk.uuid],
                                 onOperation: { operate(disk, operation: $0) },
                                 onEdit: { editingDisk = disk }, onDelete: { deletingDisk = disk },
                                 showSettings: { showingSettings = true })
                        .id(disk.uuid)
                } else {
                    emptyState
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 820, idealWidth: 920, minHeight: 500, idealHeight: 568)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: manager.disks) { _ in
            // Pin the initial choice so a refresh never moves focus to a different volume.
            selection = selectedDisk?.uuid
        }
        .task(id: notice?.id) {
            guard let current = notice else { return }
            do {
                try await Task.sleep(nanoseconds: current.isError ? 10_000_000_000 : 4_000_000_000)
                if notice?.id == current.id { notice = nil }
            } catch { /* Closing the window or a newer result cancels dismissal. */ }
        }
        .sheet(isPresented: $showingAddDialog, onDismiss: {
            newUUID = ""
            newMountPoint = ""
        }) {
            AddDiskSheet(uuid: $newUUID, mountPoint: $newMountPoint, onSave: {
                let result = manager.addDisk(uuid: newUUID, mountPoint: newMountPoint)
                if result.success {
                    selection = manager.disks.last?.uuid
                    showingSettings = false
                    showingAddDialog = false
                }
                return result
            }, onCancel: { showingAddDialog = false }, addedUUIDs: manager.addedUUIDs)
        }
        .sheet(item: $editingDisk) { disk in
            EditMountPointSheet(diskInfo: disk, onSave: { newMountPoint in
                let result = manager.updateMountPoint(uuid: disk.uuid, newMountPoint: newMountPoint)
                if result.success { editingDisk = nil }
                return result
            }, onCancel: { editingDisk = nil })
        }
        .alert("移除挂载配置？", isPresented: Binding(get: { deletingDisk != nil },
            set: { if !$0 { deletingDisk = nil } }), presenting: deletingDisk) { disk in
            Button("取消", role: .cancel) {}
            Button("移除配置", role: .destructive) {
                if !manager.deleteDisk(uuid: disk.uuid) {
                    showNotice("移除挂载配置失败，请刷新后重试", isError: true)
                }
            }
        } message: { disk in
            Text("将停止管理“\(disk.displayName)”的目标挂载点 \(disk.mountPoint)。当前挂载状态和卷内文件会保留。")
        }
        .onAppear {
            if let pending = login.openWindow() { loginNotice = pending }
            refreshSettings()
            manager.loadConfig()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSettings()
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "square.3.stack.3d")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(LinearGradient(colors: [.cyan, .blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(color: .blue.opacity(0.18), radius: 4, y: 2)
                Text("umt").font(.system(size: 19, weight: .bold))
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 25)

            HStack {
                Text("我的卷").fontWeight(.medium)
                Spacer()
                Text("\(manager.disks.count)").monospacedDigit()
            }
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .padding(.horizontal, 24)
            .padding(.bottom, 9)

            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(manager.disks) { disk in
                        DiskRow(disk: disk, selected: !showingSettings && disk.uuid == selectedDisk?.uuid,
                                operating: manager.operatingUUIDs.contains(disk.uuid),
                                failed: manager.operationResults[disk.uuid]?.success == false) {
                            selection = disk.uuid
                            showingSettings = false
                        }
                    }
                    Button { showingAddDialog = true } label: {
                        Label("添加卷", systemImage: "plus")
                            .font(.system(size: 13, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 33)
                            .background(Color(nsColor: .textBackgroundColor).opacity(0.64))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(busy)
                    .padding(.top, 9)
                }
                .padding(.horizontal, 13)
                .padding(.bottom, 12)
            }

            VStack(spacing: 13) {
                LoginToggle(showSettings: { showingSettings = true })
                    .padding(.horizontal, 9)
                Divider()
                Button { showingSettings = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "gearshape").font(.system(size: 16)).frame(width: 19)
                        Text("设置与权限").fontWeight(.medium)
                        Spacer()
                        if permissionSetup.isConfiguring {
                            ProgressView().controlSize(.small)
                        } else if !manager.authorizationFailures.isEmpty || permissionSetup.needsAttention {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundColor(.orange).help("检查挂载授权")
                                .accessibilityLabel("检查挂载授权")
                        } else {
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundColor(.secondary)
                        }
                    }
                    .foregroundColor(showingSettings ? .blue : .primary)
                    .padding(.horizontal, 9)
                    .frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(showingSettings ? 0.11 : 0)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(",", modifiers: .command)
                .accessibilityAddTraits(showingSettings ? .isSelected : [])
            }
            .padding(.horizontal, 13)
            .padding(.bottom, 14)
        }
        .frame(width: 232)
        .background(Color(nsColor: .windowBackgroundColor).overlay(Color.blue.opacity(0.023)))
    }

    private var toolbar: some View {
        HStack(spacing: 16) {
            if showingSettings {
                Button { showingSettings = false } label: {
                    Image(systemName: "chevron.left").font(.headline).frame(width: 22, height: 26)
                }
                .buttonStyle(.plain)
                .help("返回卷详情")
                .accessibilityLabel("返回卷详情")
            }
            Text(showingSettings ? "设置与权限" : "卷详情").font(.system(size: 16, weight: .semibold))
            Spacer()
            Button {
                if showingSettings { refreshSettings() } else { manager.loadConfig() }
            } label: {
                HStack(spacing: 5) {
                    if showingSettings ? login.updating : manager.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text("刷新")
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(showingSettings ? (login.updating || permissionSetup.isConfiguring) : (busy || manager.isLoading))

            if !showingSettings {
                Divider().frame(height: 15)
                Menu {
                    Button("全部挂载") { runBatch(operation: .mount) }
                    Button("全部卸载") { runBatch(operation: .unmount) }
                } label: {
                    Label(manager.isBatchOperating ? "批量处理中…" : "批量操作", systemImage: "square.stack")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(busy || manager.disks.isEmpty)
            }
        }
        .padding(.horizontal, 27)
        .frame(height: 60)
    }

    @ViewBuilder private var notices: some View {
        if let pending = loginNotice {
            OperationNoticeView(notice: OperationNotice(message: "登录后自动挂载异常\n" + pending.message, isError: true),
                                onDismiss: { loginNotice = nil })
                .padding(.horizontal, 20).padding(.top, 10)
                .onAppear { login.didPresent(pending) }
        }
        if let notice = notice {
            OperationNoticeView(notice: notice, onDismiss: { self.notice = nil })
                .padding(.horizontal, 20).padding(.top, 10)
        }
        if let error = manager.refreshError {
            Text("刷新失败：" + error).font(.callout).foregroundColor(.red)
                .lineLimit(3).help(error).padding(.horizontal, 20).padding(.top, 10)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            if manager.isLoading {
                ProgressView("正在读取挂载配置…")
            } else if manager.refreshError == nil {
                DriveArtwork(active: false)
                Text("添加第一个卷").font(.title2.bold())
                Text("连接外置硬盘，选择要管理的卷并设置目标挂载点。")
                    .foregroundColor(.secondary)
                Button("添加卷") { showingAddDialog = true }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(busy)
            } else {
                Button("重新读取挂载配置") { manager.loadConfig() }.disabled(busy)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func refreshSettings() {
        permissionSetup.refreshStatus()
        login.refresh()
    }

    private func showNotice(_ message: String, isError: Bool) {
        pendingNoticeID = nil
        notice = OperationNotice(message: message, isError: isError)
    }

    private func operate(_ disk: DiskInfo, operation: VolumeOperation) {
        guard !manager.isBatchOperating else { return }
        manager.performOperation(uuid: disk.uuid, operation: operation) { result in
            func present(_ outcome: VolumeOperationResult) {
                showNotice(disk.displayName + "：" + outcome.message, isError: !outcome.success)
            }
            guard result.success && manager.isLoading else { return present(result) }
            // Join the existing refresh. Only announce success once the details agree.
            let request = UUID()
            pendingNoticeID = request
            manager.loadConfig {
                guard pendingNoticeID == request, let latest = manager.operationResults[disk.uuid],
                      latest.operation == operation else { return }
                present(latest)
            }
        }
    }

    private func runBatch(operation: VolumeOperation) {
        manager.performBatch(operation: operation, onBusy: { message in
            showNotice(message, isError: true)
        }) { result in
            showNotice(result.message, isError: result.hasFailures)
        }
    }
}
