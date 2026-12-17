import SwiftUI

struct UMTIcon: View {
    var body: some View {
        Image(nsImage: NSImage(named: "AppIcon") ?? NSApplication.shared.applicationIconImage)
            .renderingMode(.original)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: 44, height: 44)
            // The icon's transparent margins leave a 36-point visible mark.
            .frame(width: 36, height: 36)
            .accessibilityHidden(true)
    }
}
