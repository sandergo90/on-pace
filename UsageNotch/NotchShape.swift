import AppKit
import SwiftUI

extension NSScreen {
    static func usageDisplay(in screens: [NSScreen], preferred: String) -> NSScreen? {
        screens.first { $0.displayIdentifier == preferred } ?? screens.first
    }

    var displayIdentifier: String? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    var compactStyle: CompactStyle {
        CompactStyle(
            topInset: safeAreaInsets.top, leftArea: auxiliaryTopLeftArea, rightArea: auxiliaryTopRightArea,
            menuBarHeight: frame.maxY - visibleFrame.maxY
        )
    }
}

/// Global screen coordinates with the origin at the top left of the primary display.
struct MenuBarSpace: Equatable {
    let frame: CGRect
    let centerX: CGFloat

    @available(macOS 27, *)
    static var statusAgent: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first?.processIdentifier
    }

    func availableWidth(applicationMenus: [CGRect], statusItems: [CGRect]) -> CGFloat {
        let visibleMenus = applicationMenus.filter(frame.intersects)
        guard !visibleMenus.isEmpty else { return 0 }
        let items = visibleMenus + statusItems.filter(frame.intersects)
        let clearance = items.reduce(frame.width / 2) { space, item in
            min(space, max(item.minX - centerX, centerX - item.maxX))
        }
        // Leave two points between the outer shoulder and the nearest clickable menu.
        return max(0, floor(2 * (clearance - 2)))
    }

    static var showsMenusOnHover: Bool {
        if #available(macOS 27, *) {
            return UserDefaults.standard.bool(forKey: "MenuBarShowMenuItemsOnHover")
        }
        return false
    }

    struct Measurement: Equatable {
        let resting: CGFloat
        let revealed: CGFloat

        let menuOpen: Bool

        static let unavailable = Self(resting: 0, revealed: 0, menuOpen: false)

        func yieldsLeft(width: CGFloat, hovering: Bool) -> Bool {
            (hovering || menuOpen) && resting > revealed && width > revealed
        }
    }

    func widths(applicationMenus: [CGRect], statusItems: [CGRect], showOnHover: Bool, menuOpen: Bool = false) -> Measurement {
        let full = availableWidth(applicationMenus: applicationMenus, statusItems: statusItems)
        // AXVisibleChildren still lists every title when macOS only draws Apple and the app name.
        // A long menu can continue on the right of the camera. Reserve those titles
        // in both states because only the left reading yields on hover.
        let fixed = applicationMenus.enumerated().compactMap { index, item in
            index < 2 || item.maxX > centerX ? item : nil
        }
        let resting = showOnHover ? availableWidth(applicationMenus: fixed, statusItems: statusItems) : full
        return Measurement(resting: resting, revealed: full, menuOpen: menuOpen)
    }

    /// Accessibility calls can wait on another app. Keep them off the main thread.
    func measure(owner: pid_t) async -> Measurement {
        guard let menuBar = Self.menuBar(of: owner, attribute: kAXMenuBarAttribute),
              let menus = Self.applicationMenus(in: menuBar), !Task.isCancelled else { return .unavailable }
        if #available(macOS 27, *) {
            // MenuBarAgent draws the status items together. The extras bar spans
            // the entire group, including icons missing from its AXChildren.
            guard let agent = Self.statusAgent,
                  let bar = Self.menuBar(of: agent, attribute: kAXExtrasMenuBarAttribute),
                  let extras = Self.bounds(of: bar), !extras.isEmpty, frame.intersects(extras) else { return .unavailable }
            guard Self.showsMenusOnHover,
                  let selected = Self.attribute(menuBar, kAXSelectedChildrenAttribute) as? [AXUIElement] else {
                return widths(applicationMenus: menus, statusItems: [extras], showOnHover: false)
            }
            return widths(applicationMenus: menus, statusItems: [extras], showOnHover: true, menuOpen: !selected.isEmpty)
        }

        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        else { return .unavailable }
        let statusItems = windows.compactMap { window -> CGRect? in
            guard window[kCGWindowLayer as String] as? CGWindowLevel == CGWindowLevelForKey(.statusWindow),
                  window[kCGWindowOwnerPID as String] as? pid_t != ProcessInfo.processInfo.processIdentifier,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
        return widths(applicationMenus: menus, statusItems: statusItems, showOnHover: false)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func menuBar(of pid: pid_t, attribute name: String) -> AXUIElement? {
        guard let bar = attribute(AXUIElementCreateApplication(pid), name),
              CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        return (bar as! AXUIElement)
    }

    private static func bounds(of element: AXUIElement) -> CGRect? {
        var frame = CGRect.zero
        guard let value = attribute(element, "AXFrame"), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cgRect, &frame) else { return nil }
        return frame
    }

    private static func applicationMenus(in bar: AXUIElement) -> [CGRect]? {
        guard let items = attribute(bar, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        var frames: [CGRect] = []
        for item in items {
            guard !Task.isCancelled, let frame = bounds(of: item) else { return nil }
            frames.append(frame)
        }
        return frames
    }
}

enum CompactStyle: Equatable {
    case notch(cameraWidth: CGFloat, height: CGFloat)
    case pill

    private static let previewCameraWidth: CGFloat = 185
    static let previewNotch = Self.notch(cameraWidth: previewCameraWidth, height: 34)
    private static let minimumNotchBodyWidth: CGFloat = 392
    static let notchReadingInset: CGFloat = 16

    init(topInset: CGFloat, leftArea: CGRect?, rightArea: CGRect?, menuBarHeight: CGFloat = 0) {
        guard topInset > 0 || leftArea != nil || rightArea != nil else {
            self = .pill
            return
        }
        let cameraWidth: CGFloat
        if let leftArea, let rightArea, rightArea.minX > leftArea.maxX {
            cameraWidth = rightArea.minX - leftArea.maxX
        } else {
            cameraWidth = Self.previewCameraWidth
        }
        // Keep covering the camera housing when the menu bar is hidden.
        let height = max(menuBarHeight, topInset, leftArea?.height ?? 0, rightArea?.height ?? 0)
        self = .notch(cameraWidth: cameraWidth, height: height > 0 ? height : Self.previewNotch.height)
    }

    var height: CGFloat {
        switch self {
        case .notch(_, let height): height
        case .pill: 30
        }
    }

    static let narrowInset: CGFloat = 10
    static let cameraInset: CGFloat = 4

    func fits(in availableWidth: CGFloat, pillWidth: CGFloat, readingWidth: CGFloat) -> Bool {
        switch self {
        case .notch(let camera, _):
            let wing = shoulderWidth + Self.narrowInset + readingWidth + Self.cameraInset
            return availableWidth >= camera + 2 * wing
        case .pill:
            return pillWidth > 0 && pillWidth <= availableWidth
        }
    }

    func notchSideWidth(for cameraWidth: CGFloat, paired: Bool, availableWidth: CGFloat) -> CGFloat {
        let readingWidth: CGFloat = paired ? 154 : 112
        let preferred = max((Self.minimumNotchBodyWidth - cameraWidth) / 2,
                            Self.notchReadingInset + readingWidth + Self.cameraInset)
        return min(preferred, max(0, (availableWidth - cameraWidth) / 2 - shoulderWidth))
    }

    var shoulderWidth: CGFloat {
        switch self {
        case .notch: 12
        case .pill: 10
        }
    }

    var bottomRadius: CGFloat {
        switch self {
        case .notch: 12
        case .pill: 10
        }
    }
}

/// The visible outline is also the AppKit mouse hit region.
struct NotchShape: Shape {
    static let expandedWidth: CGFloat = 712 + 2 * expandedShoulderWidth
    static let expandedHeight: CGFloat = 712
    static let expandedShoulderWidth: CGFloat = 12
    static let shadowSide: CGFloat = 48
    static let shadowBottom: CGFloat = 84
    let style: CompactStyle
    let progress: CGFloat

    func path(in rect: CGRect) -> Path {
        guard rect.width > 0 else { return Path() }
        let bottom = rect.maxY
        let right = rect.maxX
        let s = min(style.shoulderWidth + (Self.expandedShoulderWidth - style.shoulderWidth) * progress, bottom / 2)
        let r = min(style.bottomRadius + (30 - style.bottomRadius) * progress, bottom - s)
        var path = Path()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: right, y: 0))
        path.addQuadCurve(to: CGPoint(x: right - s, y: s), control: CGPoint(x: right - s, y: 0))
        path.addLine(to: CGPoint(x: right - s, y: bottom - r))
        path.addQuadCurve(to: CGPoint(x: right - s - r, y: bottom), control: CGPoint(x: right - s, y: bottom))
        path.addLine(to: CGPoint(x: s + r, y: bottom))
        path.addQuadCurve(to: CGPoint(x: s, y: bottom - r), control: CGPoint(x: s, y: bottom))
        path.addLine(to: CGPoint(x: s, y: s))
        path.addQuadCurve(to: .zero, control: CGPoint(x: s, y: 0))
        path.closeSubpath()
        return path
    }
}

struct EdgeLight: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: UsageStore
    let style: CompactStyle
    let now: Date
    var availableWidth: CGFloat = .infinity
    var animateHighlights = true
    var action: (() -> Void)? = nil

    private var onlyProvider: Provider? {
        let providers = store.preferences.enabledProviders
        return providers.count == 1 ? providers.first : nil
    }

    private static let logoSize: CGFloat = 14
    private static let barWidth: CGFloat = 30

    var body: some View {
        if let action {
            Button(action: action) {
                contents.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilitySummary)
        } else {
            contents
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilitySummary)
        }
    }

    private var contents: some View {
        Group {
            switch style {
            case .notch(let cameraWidth, _): notchContents(cameraWidth: cameraWidth)
            case .pill: pillContents
            }
        }
        .frame(height: style.height)
    }

    // Measure both sides even when showing the pill, so the strip can return as soon as it fits.
    var minimumReadings: some View {
        ZStack {
            leftReading(condensed: true)
            rightReading(condensed: true)
        }
        .fixedSize()
    }

    private func notchContents(cameraWidth: CGFloat) -> some View {
        let paired = onlyProvider == nil && store.preferences.accounts.visible.count > 1
        let preferred = style.notchSideWidth(for: cameraWidth, paired: paired, availableWidth: .infinity)
        let sideWidth = style.notchSideWidth(for: cameraWidth, paired: paired, availableWidth: availableWidth)
        let inset = sideWidth < preferred ? CompactStyle.narrowInset : CompactStyle.notchReadingInset
        return HStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                leftReading(condensed: false).fixedSize()
                leftReading(condensed: true).fixedSize()
            }
            .padding(.leading, inset)
            .padding(.trailing, CompactStyle.cameraInset)
            .frame(width: sideWidth, alignment: .leading)
            Color.clear.frame(width: cameraWidth)
            ViewThatFits(in: .horizontal) {
                rightReading(condensed: false).fixedSize()
                rightReading(condensed: true).fixedSize()
            }
            .padding(.leading, CompactStyle.cameraInset)
            .padding(.trailing, inset)
            .frame(width: sideWidth, alignment: .trailing)
        }
        .padding(.horizontal, style.shoulderWidth)
    }

    @ViewBuilder private func leftReading(condensed: Bool) -> some View {
        let profiles = store.preferences.accounts.visible
        if onlyProvider == .codex, profiles.count > 1 {
            accountReading(profiles[0], showSymbol: !condensed)
        } else {
            reading(onlyProvider ?? .claude, showBar: !condensed)
        }
    }

    @ViewBuilder private func rightReading(condensed: Bool) -> some View {
        let profiles = store.preferences.accounts.visible
        if profiles.count > 1, onlyProvider != .claude {
            HStack(spacing: condensed ? 4 : 7) {
                accountReadings(profiles)
                if !condensed { ToolSymbol(provider: .codex, size: Self.logoSize) }
            }
        } else if let onlyProvider {
            if let reset = reset(for: onlyProvider) { resetReading(reset, provider: onlyProvider) }
        } else {
            reading(.codex, mirrored: true, showBar: !condensed)
        }
    }

    @ViewBuilder private func accountReadings(_ profiles: [ChatGPTAccount]) -> some View {
        if onlyProvider == nil { accountReading(profiles[0]) }
        if profiles.count == 2 || onlyProvider == .codex { accountReading(profiles[1]) }
        if profiles.count > 2 { overflow(profiles.count - (onlyProvider == nil ? 1 : 2)) }
    }

    private var pillContents: some View {
        let profiles = store.preferences.accounts.visible
        return HStack(spacing: 12) {
            if profiles.count > 1, onlyProvider != .claude {
                if onlyProvider == nil && !store.state(for: .claude).isDisconnected {
                    reading(.claude)
                    divider
                }
                ForEach(profiles.prefix(2)) { accountReading($0) }
                if profiles.count > 2 { overflow(profiles.count - 2) }
                ToolSymbol(provider: .codex, size: Self.logoSize)
            } else if let onlyProvider {
                reading(onlyProvider)
                if let reset = reset(for: onlyProvider) {
                    divider
                    resetReading(reset, provider: onlyProvider)
                }
            } else {
                let claudeConnected = !store.state(for: .claude).isDisconnected
                let codexConnected = !store.state(for: store.account(for: .codex)).isDisconnected
                if claudeConnected { reading(.claude) }
                if claudeConnected && codexConnected { divider }
                if codexConnected { reading(.codex, mirrored: true) }
            }
        }
        .padding(.horizontal, style.shoulderWidth + 12)
        .fixedSize()
    }

    private func overflow(_ count: Int) -> some View {
        Text("+\(count)").font(.system(size: 11, weight: .semibold)).foregroundStyle(Provider.codex.tint)
    }

    private func accountReading(_ account: ChatGPTAccount, showSymbol: Bool = false) -> some View {
        let reading = store.state(for: account.quota).reading
        let profiles = store.preferences.accounts.visible
        let initial = account.name.prefix(1).uppercased()
        let duplicate = profiles.prefix { $0.id != account.id }.contains { $0.name.prefix(1).uppercased() == initial }
        return HStack(spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(duplicate ? "2" : initial)
                    .foregroundStyle(Provider.codex.tint)
                    .font(.system(size: 11, weight: .bold))
                if let quota = reading?.compactQuota {
                    percentage(quota)
                } else {
                    Text("—").foregroundStyle(.white.opacity(0.6))
                }
            }
            if showSymbol { ToolSymbol(provider: .codex, size: Self.logoSize) }
        }
        .fixedSize()
        .opacity(reading?.isStale(at: now) == true ? 0.4 : 1)
    }

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.16)).frame(width: 1, height: 12)
    }

    private func reading(_ provider: Provider, mirrored: Bool = false, showBar: Bool = true) -> some View {
        let state = store.state(for: store.account(for: provider))
        return HStack(spacing: 7) {
            if !state.isDisconnected {
                if !mirrored { ToolSymbol(provider: provider, size: Self.logoSize) }
                if let quota = state.reading?.compactQuota {
                    if mirrored { percentage(quota) }
                    if showBar { bar(quota, provider: provider, mirrored: mirrored) }
                    if !mirrored { percentage(quota) }
                }
                if mirrored { ToolSymbol(provider: provider, size: Self.logoSize) }
            }
        }
        .opacity(stale(provider) ? 0.4 : 1)
    }

    private func reset(for provider: Provider) -> CompactQuotaReset? {
        let state = store.state(for: store.account(for: provider))
        return state.isDisconnected ? nil : state.reading?.compactQuota?.compactReset(at: now)
    }

    private func resetReading(_ reset: CompactQuotaReset, provider: Provider) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.50))
            Text(reset.text)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.85))
        }
        .lineLimit(1)
        .minimumScaleFactor(0.90)
        .opacity(stale(provider) ? 0.4 : 1)
        .accessibilityHidden(true)
    }

    private func percentage(_ quota: QuotaWindow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(quota.percentage)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
            if let period = quota.compactPeriod {
                Text(period)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.50))
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityHidden(true)
    }

    private func bar(_ quota: QuotaWindow, provider: Provider, mirrored: Bool) -> some View {
        let isStale = stale(provider)
        let reached = quota.level == .reached && (quota.resetsAt.map { $0 > now } ?? true)
        let fillWidth = quota.fillWidth(in: Self.barWidth, minimum: 3)
        return ZStack(alignment: mirrored ? .trailing : .leading) {
            Capsule().fill(.white.opacity(0.16))
            if quota.fractionUsed > 0 {
                Throb(enabled: reached && !isStale && animateHighlights) {
                    Capsule()
                        .fill(provider.tint)
                        .frame(width: fillWidth, height: 4)
                        .shadow(
                            color: provider.tint.opacity(quota.level == .normal || isStale ? 0 : 0.8),
                            radius: reached ? 8 : 5
                        )
                }
            }
        }
        .frame(width: Self.barWidth, height: 4)
        .overlay {
            if !isStale, let projected = quota.pace(at: now)?.projectedFraction {
                QuotaForecastBar(projected: projected, fillWidth: fillWidth, tint: provider.tint.opacity(0.4),
                                 tickSize: CGSize(width: 1.5, height: 8), mirrored: mirrored)
            }
        }
        .overlay {
            if animateHighlights && !reduceMotion {
                ResetRipple(provider: provider, mirrored: mirrored, reset: store.compactQuotaResets[store.account(for: provider)])
            }
        }
        .accessibilityHidden(true)
    }

    private func stale(_ provider: Provider) -> Bool {
        store.state(for: store.account(for: provider)).reading?.isStale(at: now) == true
    }

    private func description(for account: QuotaAccount, name: String, showReset: Bool = false) -> String {
        guard let reading = store.state(for: account).reading, let quota = reading.compactQuota else {
            return "\(name) usage unavailable"
        }
        let stale = reading.isStale(at: now)
        let age = stale ? ", last known reading" : ""
        let period = quota.durationMinutes == 300 ? "5-hour session" : "weekly limit"
        let reset = showReset ? quota.compactReset(at: now).map { ", \($0.spoken)" } ?? "" : ""
        let forecast = stale ? "" : quota.pace(at: now)?.accessibilitySuffix ?? ""
        return "\(name) \(quota.percentage) of \(period)\(age)\(reset)\(forecast)"
    }

    var accessibilitySummary: String {
        let descriptions = store.preferences.enabledProviders.flatMap { provider -> [String] in
            if provider == .codex, store.preferences.accounts.showsNames {
                return store.preferences.accounts.visible.map {
                    description(for: $0.quota, name: "\(provider.name) \($0.name)", showReset: onlyProvider != nil)
                }
            }
            guard !store.state(for: store.account(for: provider)).isDisconnected else { return [] }
            return [description(for: store.account(for: provider), name: provider.name, showReset: onlyProvider != nil)]
        }
        let readings = descriptions.isEmpty ? "no readings" : descriptions.joined(separator: ", ")
        return "AI usage: \(readings)." + (action == nil ? "" : " Show details")
    }
}

struct QuotaForecastBar: View {
    let projected: Double
    let fillWidth: CGFloat
    let tint: Color
    let tickSize: CGSize
    var mirrored = false

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let stop = width * projected
            let stretch = max(0, stop - fillWidth)
            let edge = mirrored ? width - stop : stop

            Rectangle()
                .fill(tint)
                .frame(width: stretch, height: height)
                .position(x: edge + (mirrored ? stretch / 2 : -stretch / 2), y: height / 2)
                .clipShape(Capsule())
            if projected < 1 && stop > fillWidth {
                Rectangle()
                    .fill(.white.opacity(0.92))
                    .frame(width: tickSize.width, height: tickSize.height)
                    .position(x: edge, y: height / 2)
            }
        }
    }
}

private struct ResetRipple: View {
    let provider: Provider
    let mirrored: Bool
    let reset: Date?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let crest = width * 0.55
            KeyframeAnimator(initialValue: 1.0, trigger: reset) { progress in
                let distance = (width + crest) * (progress - 0.5)
                LinearGradient(colors: [.clear, provider.tint, .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: crest)
                    .offset(x: (width - crest) / 2 + (mirrored ? -distance : distance))
                    .opacity(0.85 * sin(.pi * progress))
            } keyframes: { _ in
                KeyframeTrack(\.self) {
                    MoveKeyframe(0.0)
                    LinearKeyframe(1.0, duration: 0.8)
                }
            }
        }
        .clipShape(Capsule())
        .allowsHitTesting(false)
    }
}

struct Throb<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let enabled: Bool
    var minimum = 0.55
    @ViewBuilder let content: () -> Content

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !enabled || reduceMotion)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.2) / 3.2
            let fraction = (cos(2 * .pi * phase) + 1) / 2
            content().opacity(enabled && !reduceMotion ? minimum + (1 - minimum) * fraction : 1)
        }
    }
}

struct ToolSymbol: View {
    let provider: Provider
    var size: CGFloat = 14

    var body: some View {
        Image(decorative: provider == .claude ? "ClaudeLogo" : "ChatGPTLogo")
            .renderingMode(provider == .codex ? .template : .original)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension Provider {
    var tint: Color {
        switch self {
        case .claude: Color(red: 224 / 255, green: 135 / 255, blue: 106 / 255)
        case .codex: Color(red: 127 / 255, green: 168 / 255, blue: 1)
        }
    }
}
