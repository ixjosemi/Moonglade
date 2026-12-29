import Foundation

/// The terminal applications the setup window looks for, and how far a jump
/// can go in each. `FocusPlanner` decides what a jump does; this only says it.
///
/// Orca, Herdr and tmux are absent: Moonglade reaches them through their own
/// commands, which need no Automation access.
public enum TerminalApp: String, CaseIterable, Identifiable, Sendable {
    case ghostty
    case iTerm
    case terminal
    case cmux
    case goatty
    case wezTerm
    case warp
    case alacritty
    case kitty
    case hyper

    public enum Support: Equatable, Sendable {
        /// A jump selects the session's own tab.
        case exactTab
        /// A jump brings the app forward and can go no further. It needs no
        /// Automation access.
        case appOnly
        /// Sessions are listed, but there is nothing to jump with.
        case detectionOnly
    }

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .ghostty: "Ghostty"
        case .iTerm: "iTerm2"
        case .terminal: "Terminal"
        case .cmux: "cmux"
        case .goatty: "Goatty"
        case .wezTerm: "WezTerm"
        case .warp: "Warp"
        case .alacritty: "Alacritty"
        case .kitty: "kitty"
        case .hyper: "Hyper"
        }
    }

    public var bundleIdentifier: String {
        switch self {
        case .ghostty: "com.mitchellh.ghostty"
        case .iTerm: "com.googlecode.iterm2"
        case .terminal: "com.apple.Terminal"
        case .cmux: "com.cmuxterm.app"
        case .goatty: TerminalContext.goattyBundleIdentifier
        case .wezTerm: "com.github.wez.wezterm"
        case .warp: "dev.warp.Warp-Stable"
        case .alacritty: "org.alacritty"
        case .kitty: "net.kovidgoyal.kitty"
        case .hyper: "co.zeit.hyper"
        }
    }

    public var support: Support {
        switch self {
        case .ghostty, .iTerm, .terminal, .cmux: .exactTab
        case .goatty: .appOnly
        case .wezTerm, .warp, .alacritty, .kitty, .hyper: .detectionOnly
        }
    }
}
