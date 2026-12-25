import AppKit
import GhosttyKit
import SwiftUI

// The design system. Every size, space, radius, color and motion in the interface comes from
// here; `scripts/lint-design.sh` fails the build check on raw values anywhere else.
//
// Principles:
// - Six text styles. Hierarchy comes from weight and color before size.
// - A 4-point grid. Three corner radii: controls, rows, panes.
// - Sumi ink and bone, like the icon's woodblock print. Color only ever means something, and
//   comes from traditional pigments: vermilion for the primary action, indigo for work in
//   progress, gold for "needs you", matcha for running, crimson for failure.
// - One motion curve, and none at all with Reduce Motion.

// MARK: - Type

enum Typeface {
    /// Empty states and sheet titles.
    static let title = Font.system(size: 17, weight: .semibold)
    /// Names: a session's label, a section's subject.
    static let headline = Font.system(size: 13, weight: .semibold)
    /// Running text and controls.
    static let body = Font.system(size: 13)
    /// Secondary lines under a headline.
    static let callout = Font.system(size: 12)
    /// Metadata, section headers, help text.
    static let caption = Font.system(size: 11)
    /// Badges, key caps, counts.
    static let micro = Font.system(size: 10, weight: .medium)

    /// Code, commands, paths, diffs.
    static let code = Font.system(size: 12, design: .monospaced)
    static let codeSmall = Font.system(size: 11, design: .monospaced)
    /// A short code two people read aloud and compare, like Tako Link's pairing code.
    static let codeDisplay = Font.system(size: 28, weight: .semibold, design: .monospaced)

    static let codeNS = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let codeSmallNS = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    /// AppKit controls in window chrome (a detached tile's titlebar), as `callout` medium.
    static let controlNS = NSFont.systemFont(ofSize: 12, weight: .medium)
}

// MARK: - Space and shape

enum Space {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

enum Radius {
    /// Key caps, chips, small controls.
    static let control: CGFloat = 5
    /// Rows, fields, buttons, bubbles.
    static let row: CGFloat = 8
    /// Tiles, panels, popovers.
    static let pane: CGFloat = 12
    /// The rounded ends of a thin rule (a divider's hover line).
    static let line: CGFloat = 1
}

enum Size {
    /// Tile headers and the canvas strip.
    static let barHeight: CGFloat = 30
    /// Icon-only buttons.
    static let iconButton: CGFloat = 22
    static let statusDot: CGFloat = 7
    static let avatar: CGFloat = 22
    /// An agent's logo, sized to sit on a name's line.
    static let mark: CGFloat = 16
    /// The fixed square a state glyph sits in, so rows align whatever the state.
    static let stateGlyph: CGFloat = 12
    static let hairline: CGFloat = 1
    /// The window's titlebar band (there is no toolbar): the traffic lights sit in it.
    static let titlebar: CGFloat = 28
    /// How far the traffic lights reach into that band from the window's leading edge.
    static let trafficLights: CGFloat = 72
    /// Pop-up menus in a form (New Session's Folder and Permissions): one width, so they line up.
    static let picker: CGFloat = 260
}

// MARK: - Color

/// Opaque sumi-ink layers, darkest at the back, faintly warm. AppKit colors for layers and windows.
enum Ink {
    /// Window and canvas: the deepest layer.
    static let floor = NSColor(srgbRed: 0.043, green: 0.041, blue: 0.039, alpha: 1)
    /// Sidebar and inspector.
    static let deep = NSColor(srgbRed: 0.066, green: 0.063, blue: 0.060, alpha: 1)
    /// Fields, cards, bars.
    static let surface = NSColor(srgbRed: 0.098, green: 0.094, blue: 0.090, alpha: 1)
    /// Hover and selection.
    static let raised = NSColor(srgbRed: 0.137, green: 0.131, blue: 0.125, alpha: 1)
    static let hairline = NSColor(srgbRed: 0.165, green: 0.158, blue: 0.150, alpha: 1)
    /// Night's chrome: near-black, see-through. Sidebar, inspector and canvas all take it, so
    /// they read as one sheet; tile headers sit on the canvas and show it.
    static let night = NSColor(srgbRed: 0.031, green: 0.031, blue: 0.031, alpha: 0.72)
    /// Bone, the interface's primary text color.
    static let text = NSColor(srgbRed: 0.929, green: 0.910, blue: 0.867, alpha: 1)
    static let muted = NSColor(srgbRed: 0.620, green: 0.600, blue: 0.565, alpha: 1)
    static let faint = NSColor(srgbRed: 0.420, green: 0.404, blue: 0.384, alpha: 1)
    /// Shu (vermilion), Tako's red: the one primary action in view, and the brand. Never
    /// focus or selection: red around a terminal reads as an error.
    static let accent = NSColor(srgbRed: 0.851, green: 0.290, blue: 0.200, alpha: 1)
    /// Where focus is: the focused tile, drop targets, a split being dragged. Bone, half strength.
    static let focus = NSColor(srgbRed: 0.929, green: 0.910, blue: 0.867, alpha: 0.5)
    /// Ai (indigo), work in progress: `Palette.working` for AppKit layers (the spinner).
    static let working = NSColor(srgbRed: 0.494, green: 0.612, blue: 0.788, alpha: 1)
    /// Drop shadows under lifted surfaces (a tile being dragged, a floating card).
    static let shadow = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
}

/// The same layers for SwiftUI.
enum Tone {
    static let floor = Color(nsColor: Ink.floor)
    static let deep = Color(nsColor: Ink.deep)
    static let surface = Color(nsColor: Ink.surface)
    static let raised = Color(nsColor: Ink.raised)
    static let hairline = Color(nsColor: Ink.hairline)
    static let text = Color(nsColor: Ink.text)
    static let muted = Color(nsColor: Ink.muted)
    static let faint = Color(nsColor: Ink.faint)
    static let focus = Color(nsColor: Ink.focus)
    static let shadow = Color(nsColor: Ink.shadow)
}

/// Meaning. These are the only saturated colors in the app.
enum Palette {
    static let accent = Color(nsColor: Ink.accent)
    /// An agent at work: ai (indigo), calm enough to sit on many rows at once.
    static let working = Color(nsColor: Ink.working)
    /// Something needs you: yamabuki (gold).
    static let attention = Color(nsColor: NSColor(srgbRed: 0.894, green: 0.647, blue: 0.247, alpha: 1))
    /// Beni (crimson), rosier than the vermilion accent so failure never reads as focus.
    static let failed = Color(nsColor: NSColor(srgbRed: 0.882, green: 0.345, blue: 0.443, alpha: 1))
    /// Live servers, passing tests, added lines: matcha.
    static let running = Color(nsColor: NSColor(srgbRed: 0.557, green: 0.749, blue: 0.494, alpha: 1))
    static let idle = Tone.faint
    /// Which agent it is: used only on the agent's own mark. Claude's coral, and OpenAI's mark in
    /// the text color, as each company draws it.
    static let claude = Color(nsColor: NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1))
    static var codex: Color { Tone.text }
    /// Antigravity's mark in Google's blue.
    static let agy = Color(nsColor: NSColor(srgbRed: 0.259, green: 0.522, blue: 0.957, alpha: 1))
    /// Kumo's warm Liquid-Sumi peach-gold pigment.
    static let kumo = Color(nsColor: NSColor(srgbRed: 0.957, green: 0.635, blue: 0.549, alpha: 1))
    /// Soft lilac for cross-vendor handoff capsules and swarm metadata.
    static let lilac = Color(nsColor: NSColor(srgbRed: 0.769, green: 0.655, blue: 0.906, alpha: 1))

    static func status(_ state: AgentState) -> Color {
        switch state {
        case .working, .starting: return working
        case .needsInput: return attention
        case .failed: return failed
        case .running: return running
        case .idle: return idle
        case .exited: return Tone.faint.opacity(0.5)
        }
    }
}

/// The window's two looks. The layout is the same in both; only colours, opacity and how the
/// window goes full screen differ.
enum WindowTheme: String, CaseIterable {
    /// Near-black chrome the desktop shows faintly through (with Ghostty's own `background-blur`
    /// if the user set one); full screen in place.
    case night
    /// Opaque sumi panels and native full screen.
    case original

    static let defaultsKey = "windowTheme"

    var title: String { self == .night ? "Night" : "Original" }

    /// See-through window, full screen in place (native full screen would put it on a black Space).
    var isTranslucent: Bool { self == .night }

    /// Sidebar and inspector.
    var paneFill: NSColor { self == .night ? Ink.night : Ink.deep }
    /// The canvas the tiles float on.
    var canvasFill: NSColor { self == .night ? Ink.night : Ink.floor }
    /// Tile headers and the backing under a terminal. Clear at night: the canvas shows through,
    /// so headers match the sidebar, and each terminal paints its own see-through background.
    func tileFill(terminal: NSColor) -> NSColor { self == .night ? .clear : terminal }
    /// Nearly clear rather than clear at night, so the window server still applies a blur.
    var windowFill: NSColor { self == .night ? .white.withAlphaComponent(0.001) : Ink.floor }

    static func load(from defaults: UserDefaults) -> WindowTheme {
        defaults.string(forKey: defaultsKey).flatMap(WindowTheme.init(rawValue:)) ?? .night
    }

    func save(to defaults: UserDefaults) { defaults.set(rawValue, forKey: Self.defaultsKey) }
}

/// The terminal's own colors, from the user's Ghostty theme, for surfaces that show terminal
/// content (diffs, previews) so they read as part of the terminal; and the window's theme.
@MainActor
enum Theme {
    static private(set) var terminalBackground = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1)
    static private(set) var terminalForeground = NSColor(white: 0.9, alpha: 1)
    /// View › Theme. Changing it posts `.windowThemeChanged`; windows restyle in place.
    static private(set) var window = AppSettings.windowTheme

    static var isTranslucent: Bool { window.isTranslucent }

    static func setWindow(_ theme: WindowTheme) {
        guard theme != window else { return }
        window = theme
        AppSettings.windowTheme = theme
        NotificationCenter.default.post(name: .windowThemeChanged, object: nil)
    }

    static func load(from config: ghostty_config_t?) {
        guard let config else { return }
        if let bg = color(config, "background") { terminalBackground = bg }
        if let fg = color(config, "foreground") { terminalForeground = fg }
    }

    private static func color(_ config: ghostty_config_t, _ key: String) -> NSColor? {
        var value = ghostty_config_color_s()
        guard ghostty_config_get(config, &value, key, UInt(key.utf8.count)) else { return nil }
        return NSColor(srgbRed: CGFloat(value.r) / 255, green: CGFloat(value.g) / 255, blue: CGFloat(value.b) / 255, alpha: 1)
    }
}

// MARK: - Motion

enum Motion {
    static let standard: TimeInterval = 0.2
    static let quick: TimeInterval = 0.12

    @MainActor static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    @MainActor static func duration(_ base: TimeInterval) -> TimeInterval { reduced ? 0 : base }

    static let curve = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)

    /// SwiftUI: pass the view's `accessibilityReduceMotion`.
    static func animation(_ reduceMotion: Bool, _ base: TimeInterval = standard) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.2, 0, 0, 1, duration: base)
    }
}

// MARK: - Materials

extension EnvironmentValues {
    /// Draw floating surfaces solid instead of as Liquid Glass. Set by snapshot captures: glass is
    /// composited by the window server, so `cacheDisplay` renders it as a blank white sheet.
    var solidSurfaces: Bool {
        get { self[SolidSurfacesKey.self] }
        set { self[SolidSurfacesKey.self] = newValue }
    }
}

private struct SolidSurfacesKey: EnvironmentKey {
    static let defaultValue = false
}

extension View {
    /// Floating surfaces (the command palette, find bar, recap) are Liquid Glass on macOS 26
    /// when built with its SDK, and solid graphite otherwise, with Reduce Transparency, and in
    /// snapshot captures.
    func floatingSurface(cornerRadius: CGFloat = Radius.pane, fallback: Color = Tone.surface) -> some View {
        modifier(FloatingSurface(cornerRadius: cornerRadius, fallback: fallback))
    }
}

private struct FloatingSurface: ViewModifier {
    let cornerRadius: CGFloat
    let fallback: Color
    @Environment(\.solidSurfaces) private var solid
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !solid, !reduceTransparency {
            // Tinted toward graphite so light text stays legible over any window behind it.
            content.glassEffect(.regular.tint(fallback.opacity(0.72)), in: shape)
                .environment(\.colorScheme, .dark)
        } else {
            content.background(fallback, in: shape)
        }
        #else
        content.background(fallback, in: shape)
        #endif
    }
}

// MARK: - Components

/// A choice between a few views or values, drawn in the app's own ink instead of AppKit's
/// gray segmented control. `.underline` for tabs that switch a panel's content (the inspector);
/// `.pill` for a compact value picker (Settings panes, Quick Ask's agent).
struct SegmentedTabs<Value: Hashable>: View {
    enum Style { case underline, pill }

    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var style: Style = .pill
    @Namespace private var marker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: style == .pill ? 0 : Space.l) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                segment(option.value, option.title)
            }
        }
        .padding(style == .pill ? Space.xxs : 0)
        .background {
            if style == .pill {
                RoundedRectangle(cornerRadius: Radius.row, style: .continuous).fill(Tone.surface)
                    .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(Tone.hairline))
            }
        }
        .animation(Motion.animation(reduceMotion), value: selection)
        .accessibilityElement(children: .contain)
    }

    private func segment(_ value: Value, _ title: String) -> some View {
        let selected = value == selection
        return Button { selection = value } label: {
            Text(title)
                .font(Typeface.callout.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? Tone.text : Tone.muted)
                .lineLimit(1)
                .padding(.horizontal, style == .pill ? Space.m : 0)
                .frame(minHeight: style == .pill ? 24 : 30)
                .frame(maxWidth: style == .pill ? .infinity : nil)
                .background {
                    if selected, style == .pill {
                        RoundedRectangle(cornerRadius: Radius.row - Space.xxs, style: .continuous)
                            .fill(Tone.raised)
                            .matchedGeometryEffect(id: "marker", in: marker)
                    }
                }
                .overlay(alignment: .bottom) {
                    if selected, style == .underline {
                        // Bone, like every other selection: the accent is only the primary action.
                        Capsule().fill(Tone.text).frame(height: 2)
                            .matchedGeometryEffect(id: "marker", in: marker)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// A thin meter: tasks done, context used. Turns gold past `warning`.
struct Meter: View {
    let fraction: Double
    var warning: Double = 2

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(Tone.raised)
                .overlay(alignment: .leading) {
                    Capsule().fill(fraction >= warning ? Palette.attention : Tone.muted)
                        .frame(width: geometry.size.width * min(max(fraction, 0), 1))
                }
        }
        .frame(height: 4)
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }
}

/// A full-width action in a panel: icon, label, and a hover fill. Quieter than a button row
/// for lists of secondary actions.
struct ActionRow: View {
    let symbol: String
    let title: String
    var detail: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                Image(systemName: symbol)
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.muted)
                    .frame(width: 18)
                Text(title).font(Typeface.callout).foregroundStyle(Tone.text)
                Spacer(minLength: Space.xs)
                if let detail { Text(detail).font(Typeface.caption).foregroundStyle(Tone.faint) }
            }
            .padding(.horizontal, Space.s)
            .frame(minHeight: 28)
            .background(hovering ? Tone.raised : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A key cap: "⌘N".
struct KeyboardHint: View {
    let keys: String

    var body: some View {
        Text(keys)
            .font(Typeface.micro.monospaced())
            .foregroundStyle(Tone.muted)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.xxs)
            .background(Tone.raised, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .fixedSize()
            .accessibilityLabel(keys)
    }
}

/// A plain section heading, in sentence case, the way Apple's sidebars and inspectors title
/// their groups.
struct SectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Text(title).font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted).lineLimit(1)
            Spacer(minLength: Space.xs)
            trailing().font(Typeface.caption).foregroundStyle(Tone.faint)
        }
        .accessibilityAddTraits(.isHeader)
    }
}

/// Buttons. Three roles, one shape (26 pt, `Radius.row`, callout medium), used everywhere a
/// SwiftUI view has a text button:
/// - `.primaryAction`: vermilion fill. The one action the view exists for (Create, Send,
///   Confirm, Allow, Approve Plan, Done). At most one per view, and it takes `.defaultAction`.
///   Gold is never a button fill: gold means "needs you", and the card around the button
///   already says it.
/// - `.secondaryAction`: surface fill with a hairline, so it reads as a button on any panel or
///   card (Cancel, Edit, Deny, Restart, Archive). Everything that isn't the primary.
/// - `.destructiveAction`: the secondary shape with a crimson label, for what can't be taken
///   back in one click (Stop, Archive anyway). Never filled, so it never outshouts the primary.
/// Icon-only actions use `IconButton`; lists of actions use `ActionRow`.
struct PanelButtonStyle: ButtonStyle {
    enum Role { case primary, secondary, destructive }
    var role: Role = .secondary

    func makeBody(configuration: Configuration) -> some View {
        PanelButtonBody(label: configuration.label, pressed: configuration.isPressed, role: role)
    }
}

extension ButtonStyle where Self == PanelButtonStyle {
    static var primaryAction: PanelButtonStyle { PanelButtonStyle(role: .primary) }
    static var secondaryAction: PanelButtonStyle { PanelButtonStyle(role: .secondary) }
    static var destructiveAction: PanelButtonStyle { PanelButtonStyle(role: .destructive) }
}

private struct PanelButtonBody<Label: View>: View {
    let label: Label
    let pressed: Bool
    let role: PanelButtonStyle.Role
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Radius.row, style: .continuous) }

    var body: some View {
        label
            .font(Typeface.callout.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, Space.m)
            .frame(minHeight: 26)
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(role == .primary ? .clear : Tone.hairline, lineWidth: Size.hairline))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { hovering = $0 }
    }

    private var foreground: Color {
        switch role {
        case .primary: return Tone.floor
        case .secondary: return Tone.text
        case .destructive: return Palette.failed
        }
    }

    private var fill: Color {
        if role == .primary { return Palette.accent.opacity(pressed ? 0.75 : hovering ? 0.9 : 1) }
        return pressed ? Tone.hairline : hovering ? Tone.raised : Tone.surface
    }
}

/// An on/off switch drawn in the app's ink, so its state reads the same in a key window, a
/// background one and a capture (AppKit's switch goes gray when its window isn't key). On is
/// matcha, the color of things that are live. Give the Toggle its real title and hide it with
/// `.labelsHidden()` where the row already shows it: VoiceOver still reads the title.
struct InkSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        InkSwitch(configuration: configuration)
    }
}

private struct InkSwitch: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let width: CGFloat = 32
    private static let height: CGFloat = 18

    var body: some View {
        let on = configuration.isOn
        Capsule()
            .fill(on ? Palette.running : Tone.raised)
            .overlay(Capsule().strokeBorder(on ? .clear : Tone.hairline, lineWidth: Size.hairline))
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(Tone.text)
                    .padding(Space.xxs)
                    .shadow(color: Tone.shadow.opacity(0.3), radius: 1, y: 0.5)
            }
            .frame(width: Self.width, height: Self.height)
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Capsule())
            .onTapGesture {
                withAnimation(Motion.animation(reduceMotion, Motion.quick)) { configuration.isOn.toggle() }
            }
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }
            }
    }
}

extension ToggleStyle where Self == InkSwitchStyle {
    static var inkSwitch: InkSwitchStyle { InkSwitchStyle() }
}

// MARK: - Presentation

/// Which presentation for which job:
/// - Sheet (`window.beginSheet`, SwiftUI `.sheet`): a task with several fields or a list that
///   belongs to one window (New Session, Commit, Clean Up Worktrees).
/// - Popover (`.popover`): a glance or a quick choice anchored to the control that opened it
///   (Machine, Phone Mode, Standup, Link, the plan board). Dismisses on a click outside.
/// - Alert as a sheet (`presentAlert(_:in:)`): a yes/no question or a one-line notice about
///   something in a window. App-modal `runModal` only when there is no window to attach to.
/// - Inline bar (`CloseBar`, the approval strip): a question about one tile or row, shown on it.
@MainActor
func presentAlert(_ alert: NSAlert, in window: NSWindow?, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void = { _ in }) {
    if let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible {
        alert.beginSheetModal(for: window, completionHandler: completion)
    } else {
        completion(alert.runModal())
    }
}

/// An icon-only button that shows its fill only on hover, like a toolbar button.
struct IconButton: View {
    let symbol: String
    let help: String
    var tint: Color = Tone.muted
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Typeface.caption.weight(.semibold))
                .foregroundStyle(hovering ? Tone.text : tint)
                .frame(width: Size.iconButton, height: Size.iconButton)
                .background(hovering ? Tone.raised : .clear, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A session's state as a dot: filled while something is happening, ringed while it needs you.
struct StatusDot: View {
    let state: AgentState
    var size: CGFloat = Size.statusDot

    var body: some View {
        Circle()
            .fill(Palette.status(state))
            .frame(width: size, height: size)
            .overlay {
                if state.needsAttention {
                    Circle().strokeBorder(Palette.attention.opacity(0.35), lineWidth: 2)
                        .frame(width: size + Space.xs + 1, height: size + Space.xs + 1)
                }
            }
            .frame(width: size + Space.xs + 1, height: size + Space.xs + 1)
            .accessibilityLabel(state.phrase)
    }
}

/// A session's state as a symbol whose shape carries the meaning as well as its color, so the
/// states stay apart for color-blind users and in grayscale: a dotted ring starting, a half-filled
/// ring working, a filled "!" needing you, a check done, an open ring idle, an octagon failed, a
/// stop ring exited, a moon asleep. One weight and one size per slot, centered in a fixed square
/// so rows line up whatever the glyph.
struct StateGlyph: View {
    let state: AgentState
    var done = false
    var asleep = false
    /// The slot's side; the glyph is drawn a little smaller inside it.
    var slot: CGFloat = Size.stateGlyph

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: slot - 3, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: slot, height: slot)
            .accessibilityLabel(asleep ? "Asleep" : done ? "Done" : state.phrase)
    }

    var symbol: String {
        if asleep { return "moon.zzz.fill" }
        if done { return "checkmark.circle.fill" }
        return state.glyph
    }

    private var color: Color {
        if asleep { return Tone.faint }
        if done { return Palette.running }
        return state == .idle ? Tone.faint : Palette.status(state)
    }
}

extension AgentState {
    /// The SF Symbol for a state. No two states share a shape.
    var glyph: String {
        switch self {
        case .starting: return "circle.dotted"
        case .working: return "circle.lefthalf.filled"
        case .needsInput: return "exclamationmark.circle.fill"
        case .idle: return "circle"
        case .failed: return "xmark.octagon.fill"
        case .exited: return "stop.circle"
        case .running: return "circle.fill"
        }
    }
}

/// A sleeping agent: quiet, not a status that asks for anything.
struct AsleepMark: View {
    var body: some View {
        Image(systemName: "moon.zzz")
            .font(Typeface.caption)
            .foregroundStyle(Tone.faint)
            .accessibilityLabel("Asleep")
    }
}

/// A small rounded tag: "+128 −41", ":5173", "3 queued".
struct Tag: View {
    let text: String
    var tint: Color = Tone.muted
    var mono = false

    var body: some View {
        Text(text)
            .font(mono ? Typeface.micro.monospaced() : Typeface.micro)
            .foregroundStyle(tint)
            .padding(.horizontal, Space.xs + 1)
            .padding(.vertical, 1)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .lineLimit(1)
            .fixedSize()
    }
}

/// "+128 −41" in the diff colors.
struct DiffCount: View {
    let added: Int
    let removed: Int

    var body: some View {
        HStack(spacing: Space.xs) {
            Text("+\(added)").foregroundStyle(Palette.running)
            Text("−\(removed)").foregroundStyle(Palette.failed)
        }
        .font(Typeface.micro.monospacedDigit())
        .accessibilityLabel("\(added) added, \(removed) removed")
    }
}

/// A centered message for an empty panel.
struct EmptyMessage: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: Space.s) {
            Image(systemName: symbol)
                .font(Typeface.title.weight(.light))
                .foregroundStyle(Tone.faint)
                .padding(.bottom, Space.xs)
            Text(title).font(Typeface.headline).foregroundStyle(Tone.text)
            Text(detail)
                .font(Typeface.callout)
                .foregroundStyle(Tone.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.xxl + Space.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// A thin rule between regions.
struct Hairline: View {
    var body: some View { Rectangle().fill(Tone.hairline).frame(height: Size.hairline) }
}

/// Tako's mark: the app icon itself, so the two always match.
struct WaveMark: View {
    var body: some View {
        // Read from the bundle: NSApp.applicationIconImage can be a stale copy cached by macOS.
        Image(nsImage: Bundle.main.image(forResource: "AppIcon") ?? NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .accessibilityHidden(true)
    }
}

/// One glyph language everywhere: agents are their own logos (Claude, OpenAI), everything else a
/// plain symbol.
struct KindMark: View {
    let kind: SessionKind
    var font: Font = Typeface.caption
    /// The logo's side; the same everywhere so marks line up across cards, tiles and lists.
    var size: CGFloat = Size.mark

    var body: some View {
        if let image = AgentMarkImage.image(for: kind) {
            Image(nsImage: image).renderingMode(.template).resizable().interpolation(.high).scaledToFit().frame(width: size, height: size)
        } else if let letter = kind.monogram {
            Text(letter).font(font.weight(.bold)).fontDesign(.rounded)
        } else {
            // One weight for every kind symbol, so a shell, a server and a browser read as a set.
            Image(systemName: kind.symbol).font(font.weight(.medium)).imageScale(.medium)
        }
    }
}

/// The agent's own logo, as a single-color template image bundled under Resources/Mark. Without
/// the file the monogram letter is drawn instead.
enum AgentMarkImage {
    private static var cache: [SessionKind: NSImage?] = [:]

    static func image(for kind: SessionKind) -> NSImage? {
        if let cached = cache[kind] { return cached }
        let name: String? = { switch kind { case .claude: return "claude"; case .codex: return "openai"; default: return nil } }()
        let image = name.flatMap { Bundle.main.url(forResource: $0, withExtension: "png", subdirectory: "Mark") }
            .flatMap { NSImage(contentsOf: $0) }
        image?.isTemplate = true
        cache[kind] = image
        return image
    }
}

/// The agent's logo, bare, in its own color; other kinds keep the quiet square. State is shown by
/// the words and pill beside it, so the mark never changes color and nothing else competes.
struct AgentAvatar: View {
    let kind: SessionKind
    var dimmed = false

    var body: some View {
        let isAgent = AgentMarkImage.image(for: kind) != nil
        KindMark(kind: kind, font: Typeface.body)
            .foregroundStyle(kind.tint.opacity(dimmed ? 0.45 : 1))
            // The avatar's column stays the same width, so rows below line up with the name.
            .frame(width: Size.avatar, height: Size.avatar)
            .background(isAgent ? Color.clear : Tone.surface, in: RoundedRectangle(cornerRadius: Radius.control + 1, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Icon tight against its title, as in Finder's status bars.
struct CompactLabelStyle: LabelStyle {
    /// Only the icon, where space is short (a narrow tile's header); the caller gives it a tooltip.
    var iconOnly = false

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Space.xs - 1) {
            configuration.icon.imageScale(.small)
            if !iconOnly { configuration.title }
        }
    }
}

// MARK: - Vocabulary

extension SessionKind {
    var symbol: String {
        switch self {
        case .kumo: return "sparkles"
        case .claude: return "c.square"
        case .codex: return "x.square"
        case .agy: return "a.square"
        case .shell: return "terminal"
        // A rack reads as "a server"; the old bolt read as "power" or "fast".
        case .server: return "server.rack"
        case .browser: return "globe"
        }
    }

    /// Agents are drawn as a letter rather than a symbol.
    var monogram: String? {
        switch self {
        case .kumo: return "K"
        case .claude: return "C"
        case .codex: return "X"
        case .agy: return "A"
        default: return nil
        }
    }

    var tint: Color {
        switch self {
        case .kumo: return Palette.kumo
        case .claude: return Palette.claude
        case .codex: return Palette.codex
        case .agy: return Palette.agy
        case .shell, .server, .browser: return Tone.muted
        }
    }
}

extension AgentState {
    /// The one status vocabulary used everywhere: Working, Needs you, Done, Idle (+ Failed,
    /// Exited, Running for processes).
    var phrase: String {
        switch self {
        case .starting: return "Starting"
        case .working: return "Working"
        case .needsInput: return "Needs you"
        case .idle: return "Idle"
        case .failed: return "Failed"
        case .exited(let code): return code == 0 ? "Exited" : "Exit \(code)"
        case .running: return "Running"
        }
    }
}

extension TerminalSession {
    /// Idle after finishing a turn reads as "Done"; idle before any work reads as "Idle".
    var statusWord: String {
        if isAsleep { return "Asleep" }
        if isWaking { return "Waking…" }
        if state == .idle, summary != nil || !timeline.isEmpty { return "Done" }
        return state.phrase
    }
}

extension NSColor {
    var luminance: CGFloat {
        guard let rgb = usingColorSpace(.sRGB) else { return 0 }
        return 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
    }
}

func elapsed(since date: Date, now: Date = Date()) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3600 { return "\(seconds / 60)m" }
    if seconds < 86_400 { return "\(seconds / 3600)h" }
    return "\(seconds / 86_400)d"
}

extension Notification.Name {
    static let windowThemeChanged = Notification.Name("KuronamiWindowThemeChanged")
}

/// The canvas terminals float on: flat graphite.
final class InkCanvas: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    @MainActor func applyTheme() { layer?.backgroundColor = Theme.window.canvasFill.cgColor }
}

/// Empty chrome the window is dragged by: the sidebar's top inset, the canvas's top edge.
/// Double-click zooms or minimizes, as the system setting says.
final class WindowDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window, window.isMovable else { return }
        guard event.clickCount == 2 else { window.performDrag(with: event); return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }
}

/// `WindowDragView` behind SwiftUI content.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragView { WindowDragView() }
    func updateNSView(_ view: WindowDragView, context: Context) {}
}

// MARK: - Sumi

extension Size {
    /// Sumi CLI's badge in the corner of the Tako mark.
    static let markBadge: CGFloat = 14
}
