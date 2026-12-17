import SwiftUI

extension DiskInfo {
    var displayName: String {
        volumeName.isEmpty ? (mountPoint as NSString).lastPathComponent : volumeName
    }

    // Only a definite offline result warrants this label. Timeouts stay unconfirmed.
    var offline: Bool { queryFailureMessage == VolumeQueryFailure.offline.message }
    var stateLabel: String { offline ? "离线" : statusMessage }
    var stateColor: Color {
        if offline { return .secondary }
        if !isStateConfirmed { return .orange }
        return isMounted ? .green : .blue
    }
}

struct DiskRow: View {
    let disk: DiskInfo
    let selected: Bool
    let operating: Bool
    let failed: Bool
    let onSelect: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                Image(systemName: disk.isStateConfirmed ? "externaldrive.fill" : "externaldrive")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(selected || disk.isStateConfirmed ? .blue : .secondary)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text(disk.displayName)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) {
                        Circle().fill(disk.stateColor).frame(width: 6, height: 6)
                        Text(operating ? "处理中…" : disk.needsRemount ? "已挂载 · 位置不同" : disk.stateLabel)
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if operating {
                    ProgressView().controlSize(.small)
                } else if failed {
                    Image(systemName: "exclamationmark.circle").foregroundColor(.orange)
                        .accessibilityLabel("上次操作失败")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 60)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.blue.opacity(0.13) : Color.secondary.opacity(hovered ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(disk.displayName + "\n" + disk.mountPoint + "\n" + disk.uuid)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
