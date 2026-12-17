import SwiftUI

struct DiskListItem: View {
    let disk: DiscoveredVolume
    let isSelected: Bool
    let onSelect: (String) -> Void

    @State private var isHovered = false

    private var details: String {
        [disk.device, disk.fileSystemType, disk.size]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var body: some View {
        Button {
            onSelect(disk.currentMount ?? "")
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.fill")
                    .font(.title3)
                    .foregroundColor(isSelected ? .blue : .secondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(disk.volumeName.isEmpty ? "未命名卷" : disk.volumeName)
                            .font(.body.weight(.medium))
                            .truncationMode(.middle)
                            .help(disk.volumeName)
                        Text(details)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize()
                    }
                    Text("UUID \(disk.uuid)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .truncationMode(.middle)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

                if disk.isAdded {
                    Text("已添加")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize()
                } else {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundColor(isSelected || isHovered ? .blue : .secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 50)
            .background(Color.blue.opacity(isSelected ? 0.12 : (isHovered && !disk.isAdded ? 0.05 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disk.isAdded)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
