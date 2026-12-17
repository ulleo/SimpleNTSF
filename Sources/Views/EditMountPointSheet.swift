import SwiftUI

struct EditMountPointSheet: View {
    let diskInfo: DiskInfo?
    let onSave: (String) -> (success: Bool, message: String)
    let onCancel: () -> Void

    @State private var mountPoint = ""

    var body: some View {
        MountConfigurationSheet(
            title: "编辑目标挂载点", symbol: "folder.fill",
            mountPoint: $mountPoint,
            actualMountPoint: diskInfo.flatMap { $0.isStateConfirmed && $0.isMounted ? $0.currentMount : nil },
            canSave: diskInfo != nil,
            onSave: { onSave(mountPoint) }, onCancel: onCancel
        ) {
            if let disk = diskInfo {
                volumeDetails(disk)
            }
        }
        .onAppear { mountPoint = diskInfo?.mountPoint ?? "" }
    }

    private func volumeDetails(_ disk: DiskInfo) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(disk.displayName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(disk.displayName)
                if !disk.device.isEmpty {
                    Text(disk.device)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Label(disk.stateLabel, systemImage: !disk.isStateConfirmed ? "questionmark.circle" :
                        (disk.isMounted ? "checkmark.circle.fill" : "circle"))
                    .font(.callout)
                    .foregroundColor(disk.stateColor)
                    .fixedSize()
            }
            Text("卷 UUID  \(disk.uuid)")
                .font(.system(.callout, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)

            if !disk.isStateConfirmed {
                Text(disk.hasConfirmedInformation ? "上次信息仅供参考，请刷新确认。" : "暂无已确认的卷信息。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(14)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.1)))
    }
}

// Both sheets change the configuration only. Keep the actual location separate from the editable target.
struct MountConfigurationSheet<VolumeDetails: View>: View {
    let title: String
    let symbol: String
    @Binding var mountPoint: String
    let actualMountPoint: String?
    let canSave: Bool
    let onSave: () -> (success: Bool, message: String)
    let onCancel: () -> Void
    @ViewBuilder var volumeDetails: VolumeDetails

    @State private var showError = false
    @State private var errorMessage = ""

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: symbol)
                        .font(.system(size: 21, weight: .medium))
                        .foregroundColor(.blue)
                        .frame(width: 40, height: 40)
                        .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.title2.weight(.semibold))
                        Text("保存配置不会改变卷的实际挂载点。")
                            .font(.callout)
                            .foregroundColor(.secondary)
                    }
                }

                volumeDetails

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("目标挂载点").font(.headline).fixedSize()
                        if let actual = actualMountPoint, !actual.isEmpty, actual != "-" {
                            Spacer()
                            Text("实际挂载点")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize()
                            Text(actual)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .help(actual)
                        }
                    }
                    TextField("例如 ~/Mounted/Archive", text: $mountPoint)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityLabel("目标挂载点")
                        .help(mountPoint)
                    Text("请使用个人主目录下有写入权限的空文件夹，例如 ~/Mounted/Archive。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(24)

            Divider()
            HStack(spacing: 10) {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    let result = onSave()
                    if !result.success {
                        errorMessage = result.message
                        showError = true
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSave || mountPoint.isEmpty)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .frame(width: 520)
        .alert("无法保存挂载配置", isPresented: $showError) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }
}
