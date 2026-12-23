import AppKit
import SwiftUI

// MARK: - Macloving Layout Metrics

enum Metrics {
    static let sidebarWidth: CGFloat = 228
    static let containerMargin: CGFloat = 12
    static let containerRadius: CGFloat = 12
    static let trafficLightsInset: CGFloat = 46

    // Top bar (Macloving window guide)
    static let barControlHeight: CGFloat = 36
    static let topBarHorizontalPadding: CGFloat = 14
    static let topBarTopPadding: CGFloat = 14
    static let topBarBottomPadding: CGFloat = 10
    static let topBarSpacing: CGFloat = 10

    // Required compact Macloving sidebar scale
    static let sidebarRowHeight: CGFloat = 28
    static let sidebarRowRadius: CGFloat = 8
    static let sidebarIconSize: CGFloat = 14
    static let sidebarIconColumnWidth: CGFloat = 18
    static let sidebarIconLabelGap: CGFloat = 8
    static let sidebarHorizontalInset: CGFloat = 12
    static let sidebarHierarchyStep: CGFloat = 16

    // Required Macloving rounded inspector profile
    static let inspectorWidth: CGFloat = 300
    static let inspectorRadius: CGFloat = 18
    static let inspectorGutter: CGFloat = 12
    static let inspectorOuterInset: CGFloat = 12
    static let inspectorTabTrackHeight: CGFloat = 32
    static let inspectorTabInset: CGFloat = 3

    // Table & horizontal overflow edge fade
    static let tableEdgeFadeWidth: CGFloat = 20
    static let tableStatusBarHeight: CGFloat = 28
    static let minimumWindowWidth: CGFloat = 960
    static let minimumWindowHeight: CGFloat = 620
}

// MARK: - Semantic System Color Roles (Untinted, Accent-Respecting)

enum MaclovingColors {
    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    static let containerFill = Color(nsColor: .controlBackgroundColor)
    static let hairline = Color(nsColor: .separatorColor)
    static let primaryText = Color(nsColor: .labelColor)
    static let secondaryText = Color(nsColor: .secondaryLabelColor)
    static let tertiaryText = Color(nsColor: .tertiaryLabelColor)
    static let hoverFill = Color(nsColor: .quaternaryLabelColor)
    static let inspectorSurface = Color(nsColor: .quaternaryLabelColor).opacity(0.45)
    static let accent = Color(nsColor: .controlAccentColor)
    static let statusGreen = Color(nsColor: .systemGreen)
    static let statusOrange = Color(nsColor: .systemOrange)
    static let statusRed = Color(nsColor: .systemRed)
}

// MARK: - Four-Size System Typography Scale

enum MaclovingType {
    static let subheadline = Font.system(size: 11, weight: .regular)
    static let subheadlineSemibold = Font.system(size: 11, weight: .semibold)
    static let body = Font.system(size: 13, weight: .regular)
    static let bodyMedium = Font.system(size: 13, weight: .medium)
    static let headline = Font.system(size: 13, weight: .semibold)
    static let title3 = Font.system(size: 15, weight: .semibold)
    static let title = Font.system(size: 22, weight: .semibold)
    static let monoBody = Font.system(size: 12, weight: .regular, design: .monospaced)
}

// MARK: - Translucent Window Material

struct WindowMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

// MARK: - In-Content Liquid Glass Top Bar

struct TopBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        GlassEffectContainer(spacing: Metrics.topBarSpacing) {
            HStack(spacing: Metrics.topBarSpacing) {
                content
            }
        }
        .padding(.horizontal, Metrics.topBarHorizontalPadding)
        .padding(.top, Metrics.topBarTopPadding)
        .padding(.bottom, Metrics.topBarBottomPadding)
        .frame(maxWidth: .infinity)
    }
}

struct BarGroup<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 3)
        .frame(height: Metrics.barControlHeight)
        .background(
            Color(nsColor: .quaternaryLabelColor).opacity(colorScheme == .dark ? 0.35 : 0.22),
            in: Capsule()
        )
        .overlay(
            Capsule().stroke(MaclovingColors.hairline.opacity(colorScheme == .dark ? 0.35 : 0.50), lineWidth: 0.75)
        )
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

struct BarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var isActive: Bool = false
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let bg: Color = {
            if !isEnabled { return .clear }
            if configuration.isPressed { return MaclovingColors.hoverFill }
            if isActive { return MaclovingColors.accent.opacity(0.18) }
            if isHovered { return MaclovingColors.hoverFill.opacity(0.75) }
            return .clear
        }()

        configuration.label
            .font(MaclovingType.bodyMedium)
            .foregroundStyle(isActive && isEnabled ? MaclovingColors.accent : MaclovingColors.primaryText)
            .padding(.horizontal, 8)
            .frame(minWidth: 30, minHeight: Metrics.barControlHeight - 6)
            .opacity(isEnabled ? 1 : 0.35)
            .background(bg, in: Capsule())
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
    }
}

struct BarSearchField: View {
    @Binding var text: String
    var prompt: String
    var focus: FocusState<Bool>.Binding
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(MaclovingColors.secondaryText)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .font(MaclovingType.body)
                .textFieldStyle(.plain)
                .focused(focus)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(MaclovingColors.secondaryText)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Metrics.barControlHeight)
        .frame(minWidth: 170, idealWidth: 230, maxWidth: 280)
        .background(
            Color(nsColor: .quaternaryLabelColor).opacity(colorScheme == .dark ? 0.35 : 0.22),
            in: Capsule()
        )
        .overlay(
            Capsule().stroke(MaclovingColors.hairline.opacity(colorScheme == .dark ? 0.35 : 0.50), lineWidth: 0.75)
        )
        .glassEffect(.regular, in: .capsule)
    }
}

// MARK: - Capsule-in-Capsule Segmented Control

struct CapsuleSegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    var trackHeight: CGFloat = Metrics.inspectorTabTrackHeight
    var inset: CGFloat = Metrics.inspectorTabInset
    var useGlassTrack: Bool = false
    let label: (Option) -> (symbol: String?, title: String?, help: String)

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let selectedHeight = max(20, trackHeight - inset * 2)
        HStack(spacing: 2) {
            ForEach(options) { option in
                let info = label(option)
                let isSelected = option == selection
                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        selection = option
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let symbol = info.symbol {
                            Image(systemName: symbol)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                .frame(width: 15, height: 15)
                        }
                        if let title = info.title {
                            Text(title)
                                .font(isSelected ? MaclovingType.headline : MaclovingType.body)
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(isSelected ? MaclovingColors.primaryText : MaclovingColors.secondaryText)
                    .padding(.horizontal, info.title == nil ? 0 : 10)
                    .frame(maxWidth: .infinity)
                    .frame(height: selectedHeight)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(colorScheme == .dark
                                    ? Color.white.opacity(0.14)
                                    : Color(nsColor: .controlBackgroundColor))
                                .shadow(color: .black.opacity(colorScheme == .dark ? 0.18 : 0.06), radius: 1.5, y: 0.5)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(info.help)
                .accessibilityLabel(info.help)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(inset)
        .frame(height: trackHeight)
        .background {
            Capsule().fill(Color(nsColor: .quaternaryLabelColor).opacity(colorScheme == .dark ? 0.45 : 0.28))
        }
        .overlay {
            if useGlassTrack {
                Capsule().stroke(MaclovingColors.hairline.opacity(colorScheme == .dark ? 0.35 : 0.45), lineWidth: 0.75)
            }
        }
        .modifier(OptionalGlassCapsule(enabled: useGlassTrack))
    }
}

private struct OptionalGlassCapsule: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content
        }
    }
}

// MARK: - Compact Macloving Sidebar Components

struct SidebarSectionHeader: View {
    let title: String
    var count: Int? = nil

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(MaclovingType.subheadlineSemibold)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let count {
                Text(count.formatted())
                    .font(MaclovingType.subheadlineSemibold)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }
}

struct CompactSidebarRow<Trailing: View>: View {
    let symbol: String
    let title: String
    var indentLevel: Int = 0
    var isSelected: Bool = false
    var symbolColor: Color? = nil
    @ViewBuilder var trailing: Trailing
    let action: () -> Void

    @State private var isHovered = false

    init(
        symbol: String,
        title: String,
        indentLevel: Int = 0,
        isSelected: Bool = false,
        symbolColor: Color? = nil,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() },
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.title = title
        self.indentLevel = indentLevel
        self.isSelected = isSelected
        self.symbolColor = symbolColor
        self.trailing = trailing()
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Metrics.sidebarIconLabelGap) {
                Image(systemName: symbol)
                    .font(.system(size: Metrics.sidebarIconSize, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? MaclovingColors.accent : (symbolColor ?? .secondary))
                    .frame(width: Metrics.sidebarIconColumnWidth, alignment: .center)
                    .accessibilityHidden(true)

                Text(title)
                    .font(isSelected ? MaclovingType.headline : MaclovingType.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)
                trailing
            }
            .padding(.leading, 8 + CGFloat(indentLevel) * Metrics.sidebarHierarchyStep)
            .padding(.trailing, 8)
            .frame(height: Metrics.sidebarRowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                let shape = RoundedRectangle(cornerRadius: Metrics.sidebarRowRadius, style: .continuous)
                if isSelected {
                    shape.fill(Color(nsColor: .controlAccentColor).opacity(0.16))
                } else if isHovered {
                    shape.fill(MaclovingColors.hoverFill.opacity(0.6))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Metrics.sidebarRowRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
