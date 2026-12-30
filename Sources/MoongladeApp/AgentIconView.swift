import AppKit
import SwiftUI

import MoongladeCore

/// SVG brand marks bundled in MoongladeCore; NSImage renders SVG natively
/// on macOS 11+ so no rasterized assets are needed.
private enum AgentIcons {
    static let byTool: [AgentTool: NSImage] = Dictionary(
        AgentTool.allCases.compactMap { tool in
            // A brand mark is decoration: AgentIconView already draws a
            // monogram for any tool without an image, so an unreadable
            // resource bundle must degrade the row rather than take the panel
            // down. `moonglade doctor` is where that failure gets reported,
            // because that is where it can be acted on.
            guard let iconURL = try? BundledResources.iconURL(for: tool),
                  let image = NSImage(contentsOf: iconURL) else { return nil }
            return (tool, image)
        },
        uniquingKeysWith: { $1 }
    )
}

struct AgentIconView: View {
    let tool: AgentTool
    var size: CGFloat = 16

    var body: some View {
        if let image = AgentIcons.byTool[tool] {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
                .accessibilityLabel(tool.displayName)
        } else {
            Text(String(tool.rawValue.prefix(1)).uppercased())
                .font(.system(size: size * 0.625, weight: .bold, design: .rounded))
                .frame(width: size, height: size)
                .overlay(Circle().stroke(.white.opacity(0.65), lineWidth: 1))
                .accessibilityLabel(tool.displayName)
        }
    }
}
