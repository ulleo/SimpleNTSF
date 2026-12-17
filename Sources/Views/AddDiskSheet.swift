import SwiftUI

struct AddDiskSheet: View {
    @Binding var uuid: String
    @Binding var mountPoint: String
    let onSave: () -> (success: Bool, message: String)
    let onCancel: () -> Void
    let addedUUIDs: Set<String>

    @State private var discoveredVolumes: [DiscoveredVolume] = []
    @State private var selectedDiskID: String?
    @State private var suggestedTarget = ""
    @State private var isLoading = true
    @State private var isSelecting = false
    @State private var scanIssues: [String] = []
    @FocusState private var enteringUUID: Bool

    var body: some View {
        MountConfigurationSheet(
            title: "添加卷", symbol: "externaldrive.badge.plus",
            mountPoint: $mountPoint,
            actualMountPoint: discoveredVolumes.first { $0.id == selectedDiskID }?.currentMount,
            canSave: !uuid.isEmpty,
            onSave: onSave, onCancel: onCancel
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("外置卷").font(.headline)
                    Spacer()
                    Button(action: loadVolumes) {
                        Label("重新扫描", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.link)
                    .disabled(isLoading)
                }

                volumeList
                    .frame(maxWidth: .infinity)
                    .frame(height: 152)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.1)))

                if !scanIssues.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        ScrollView {
                            Text(scanIssues.joined(separator: "\n"))
                                .font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 52)
                    }
                }
                if !isLoading && (discoveredVolumes.isEmpty || !scanIssues.isEmpty) {
                    Text("如果 macOS 询问是否允许访问可移除宗卷，请先核对应用名称。已拒绝访问时，可在「设置与权限」查看指引。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("卷 UUID").font(.headline)
                    Spacer()
                    Button {
                        enteringUUID = true
                    } label: {
                        Label("手动输入 UUID", systemImage: "keyboard")
                    }
                    .buttonStyle(.link)
                }
                TextField("例如 E0719CA3-71B2-12E0-A9E0-12B4EA12B4C2", text: $uuid)
                    .font(.system(.body, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .accessibilityLabel("卷 UUID")
                    .help("终端示例：diskutil info /dev/disk4s2 | grep \"Volume UUID\"。请将 disk4s2 替换为卷的设备名。")
                    .focused($enteringUUID)
                    .onChange(of: uuid) { value in
                        if value.uppercased() != selectedDiskID { selectedDiskID = nil }
                    }
            }
        }
        .onAppear(perform: loadVolumes)
    }

    @ViewBuilder private var volumeList: some View {
        if isLoading {
            ProgressView("正在扫描外置卷…")
                .controlSize(.small)
        } else if discoveredVolumes.isEmpty {
            VStack(spacing: 7) {
                Image(systemName: "externaldrive")
                    .font(.system(size: 28))
                    .foregroundColor(.secondary)
                Text(scanIssues.isEmpty ? "未检测到外置卷" : "未能完成卷扫描")
                    .font(.headline)
                Text("请检查设备连接后重新扫描，或手动输入卷 UUID。")
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(discoveredVolumes) { disk in
                        if disk.id != discoveredVolumes.first?.id { Divider() }
                        DiskListItem(disk: disk, isSelected: selectedDiskID == disk.id) { currentMount in
                            guard !isSelecting && !disk.isAdded else { return }
                            isSelecting = true
                            selectedDiskID = disk.id
                            uuid = disk.uuid
                            // A scan can finish after the user has already typed a destination.
                            // Keep that input and never suggest a system mount under /Volumes.
                            if mountPoint.isEmpty || mountPoint == suggestedTarget {
                                suggestedTarget = currentMount.hasPrefix(NSHomeDirectory() + "/") ? currentMount : ""
                                mountPoint = suggestedTarget
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { isSelecting = false }
                        }
                    }
                }
            }
        }
    }

    func loadVolumes() {
        isLoading = true
        scanIssues = []
        selectedDiskID = nil
        DispatchQueue.global().async {
            let scan = VolumeQuery().scan(addedUUIDs: addedUUIDs)
            DispatchQueue.main.async {
                self.discoveredVolumes = scan.volumes
                self.scanIssues = scan.issues.map { $0.message }
                self.isLoading = false
            }
        }
    }
}
