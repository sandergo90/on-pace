import AppKit
import SwiftUI

@main
enum VerifyDesign {
    @MainActor static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let suite = "be.kodeus.OnPace.DesignVerification.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func profile(_ name: String) throws -> URL {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: folder.appendingPathComponent("auth.json"))
            return folder.resolvingSymlinksInPath()
        }
        let personal = try profile(".codex")
        func makePreferences() -> UsagePreferences {
            let accounts = ChatGPTAccounts(defaults: defaults, directory: root, primary: personal)
            return UsagePreferences(defaults: defaults, accounts: accounts)
        }
        let preferences = makePreferences()
        let store = UsageStore(preferences: preferences)
        verifyUpdateCheckDates()
        let now = Date.now
        func quota(_ id: String, _ title: String, _ used: Double, _ minutes: Int, elapsed: Double) -> QuotaWindow {
            QuotaWindow(id, title: title, used: used,
                        resetsAt: now.addingTimeInterval((Double(minutes) * (1 - elapsed) * 60).rounded()),
                        durationMinutes: minutes)!
        }
        let session = quota("session", "5-hour session", 62, 300, elapsed: 0.72)
        let weekly = quota("week", "Weekly · all models", 28, 10_080, elapsed: 0.45)
        let opus = quota("opus", "Weekly · Opus", 8, 10_080, elapsed: 0.10)
        let codexWeek = quota("secondary", "Weekly limit", 17, 10_080, elapsed: 0.45)
        let claude = UsageReading(windows: [session, weekly, opus], plan: "Max 20×")!
        let codex = UsageReading(windows: [codexWeek], plan: "Pro Lite")!
        store.record(claude, for: .claude)
        store.record(codex, for: .codex(personal))
        let days = (-59...0).map { Calendar.current.date(byAdding: .day, value: $0, to: now)! }
        let snapshot = LocalUsageSnapshot(values: [
            .claude: LocalUsage(verificationTokens: 1_000_000, value: 12, days: 60),
            .codex: LocalUsage(verificationTokens: 200_000, value: 3, days: 60)
        ], days: days, at: now)
        store.loadVerificationHistory(snapshot)

        precondition(claude.compactQuota?.id == session.id)
        precondition(codex.compactQuota?.id == codexWeek.id && codex.detailLimits.isEmpty)
        precondition(claude.detailLimits.map(\.id) == [weekly.id, opus.id])
        precondition(claude.reportedLimitsDescription == "5-hour session and weekly limits")
        precondition(codex.reportedLimitsDescription == "weekly limit")
        for used in [0.0, 0.01, 1, 99, 100] {
            let window = quota("test", "Test", used, 300, elapsed: 0.72)
            let compactFill = window.fillWidth(in: 30, minimum: 3)
            let panelFill = window.fillWidth(in: 280, minimum: 4)
            precondition(used == 0 ? compactFill == 0 && panelFill == 0 : compactFill >= 3 && panelFill >= 4)
            precondition(compactFill <= 30 && panelFill <= 280)
        }
        let flatScreen = CompactStyle(topInset: 0, leftArea: nil, rightArea: nil, menuBarHeight: 24)
        guard case .pill = flatScreen else { preconditionFailure("A flat screen should show a pill") }
        let left = CGRect(x: 0, y: 0, width: 600, height: 32)
        let right = CGRect(x: 785, y: 0, width: 600, height: 32)
        let cameraScreen = CompactStyle(topInset: 32, leftArea: left, rightArea: right, menuBarHeight: 33)
        guard case .notch(cameraWidth: 185, height: 33) = cameraScreen else {
            preconditionFailure("The notch should clear the camera and align with the menu bar")
        }
        let hiddenMenuBar = CompactStyle(topInset: 32, leftArea: left, rightArea: right, menuBarHeight: 0)
        precondition(hiddenMenuBar.height == 32, "The notch should cover the camera when the menu bar is hidden")
        for style in [
            CompactStyle(topInset: 34, leftArea: nil, rightArea: nil),
            CompactStyle(topInset: 0, leftArea: left, rightArea: nil),
            CompactStyle(topInset: 0, leftArea: nil, rightArea: right)
        ] {
            guard case .notch = style else { preconditionFailure("A camera indicator should select the notch") }
        }
        let presentation = NotchPresentation()
        presentation.expanded = true
        presentation.availableWidth = .infinity
        func panel(_ style: CompactStyle = .previewNotch, source: UsageStore? = nil, height: CGFloat = NotchShape.expandedHeight) -> some View {
            NotchView(store: source ?? store, compactStyle: style, detailSize: CGSize(width: NotchShape.expandedWidth, height: height),
                      presentation: presentation, togglePin: {}, openSettings: {}, compactWidthChanged: { _ in })
                .frame(width: NotchShape.expandedWidth, height: style.height + height)
                .background(.black)
        }
        func strip(_ style: CompactStyle, at date: Date = now) -> EdgeLight {
            EdgeLight(store: store, style: style, now: date, animateHighlights: false, action: {})
        }
        func collapsed(_ style: CompactStyle, at date: Date = now) -> some View {
            strip(style, at: date)
                .background(NotchShape(style: style, progress: 0).fill(.black))
                .frame(width: 500, height: 82, alignment: .top)
                .background(Color(red: 0.25, green: 0.30, blue: 0.38))
        }
        try await capture(collapsed(cameraScreen), name: "notch-both", output: output)
        try await capture(collapsed(flatScreen), name: "pill-both", output: output)
        try await capture(panel(), name: "panel-both", output: output)
        try await capture(panel(flatScreen), name: "panel-pill-both", output: output)
        let sonnet = quota("sonnet", "Weekly · Sonnet", 8, 10_080, elapsed: 0.45)
        store.record(UsageReading(windows: [session, weekly, opus, sonnet], plan: "Max 20×")!, for: .claude)
        try await capture(panel(), name: "panel-all-claude-limits", output: output)
        try await capture(SettingsView.verification(store: store, tab: .general), name: "settings-general", output: output)
        try await capture(SettingsView.verification(store: store, tab: .general, automaticallyChecks: false),
                          name: "settings-automatic-updates-off", output: output)
        try await capture(SettingsView.verification(store: store, tab: .general, availableVersion: "0.1.6"),
                          name: "settings-update-available", output: output)
        try await capture(SettingsView.verification(store: store, tab: .providers), name: "settings-providers", output: output)
        preferences.setEnabled(false, for: .claude)
        precondition(makePreferences().enabledProviders == [.codex])
        preferences.setEnabled(false, for: .codex)
        precondition(preferences.enabledProviders == [.codex])
        let monday = Calendar.current.nextDate(
            after: now, matching: DateComponents(hour: 6, minute: 0, weekday: 2), matchingPolicy: .nextTime
        )!
        precondition(CompactQuotaReset.weekly(monday).text == "Mon 06:00")
        precondition(CompactQuotaReset.weekly(monday).spoken == "resets Monday 06:00")
        let codexReset = codexWeek.compactReset(at: now)!.spoken
        precondition(strip(cameraScreen).accessibilitySummary
            == "AI usage: ChatGPT 17% of weekly limit, \(codexReset), on pace for about 38% by reset. Show details")
        for period in HistoryPeriod.allCases {
            let history = UsageHistory(snapshot: snapshot, period: period, providers: preferences.enabledProviders)
            precondition(Array(history.values.keys) == [.codex])
            precondition(history.rows.count == 2 && history.rows[0].provider == .codex)
            precondition(history.rows.last?.current?.tokens == 200_000 * Int64(period.rawValue))
            precondition(history.rows.last?.current?.apiValue == 3 * Double(period.rawValue))
            precondition(history.rows.last?.incompleteCoverage == false)
        }
        try await capture(collapsed(cameraScreen), name: "notch-codex", output: output)
        try await capture(collapsed(flatScreen), name: "pill-codex", output: output)
        try await capture(panel(), name: "panel-codex", output: output)
        try await capture(SettingsView.verification(store: store, tab: .providers), name: "settings-providers-codex", output: output)
        preferences.setEnabled(true, for: .claude)
        preferences.setEnabled(false, for: .codex)
        precondition(session.compactReset(at: now)?.text == "1h 24m")
        precondition(session.compactReset(at: now.addingTimeInterval(3_600))?.text == "24m")
        precondition(strip(cameraScreen).accessibilitySummary
            == "AI usage: Claude 62% of 5-hour session, resets in 1 hour 24 minutes, on pace for about 86% by reset. Show details")
        try await capture(collapsed(cameraScreen), name: "notch-claude", output: output)
        try await capture(collapsed(flatScreen), name: "pill-claude", output: output)
        try await capture(panel(), name: "panel-claude", output: output)
        try await capture(SettingsView.verification(store: store, tab: .providers), name: "settings-providers-claude", output: output)
        preferences.opensOnHover = false
        precondition(!makePreferences().opensOnHover)
        preferences.preferredDisplay = "verification-display"
        precondition(makePreferences().preferredDisplay == "verification-display")
        preferences.preferredDisplay = ""
        try await capture(SettingsView.verification(store: store, tab: .general), name: "settings-click-to-open", output: output)

        preferences.setEnabled(true, for: .codex)
        let early = quota("session", "5-hour session", 24, 300, elapsed: 0.10)
        let onPaceToHit = quota("secondary", "Weekly limit", 65, 10_080, elapsed: 0.45)
        store.record(UsageReading(windows: [early], plan: "Max 20×")!, for: .claude)
        store.record(UsageReading(windows: [onPaceToHit], plan: "Pro Lite")!, for: .codex(personal))
        try await capture(panel(), name: "panel-forecast-states", output: output)
        try await capture(collapsed(cameraScreen), name: "notch-forecast-states", output: output)
        let work = try profile(".codex-work")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".codex-empty"),
                                                withIntermediateDirectories: true)
        preferences.accounts.scan()
        precondition(preferences.accounts.visible.map(\.name) == ["Personal", "Work"], "Automatic discovery missing")
        defaults.set(["name": "Office", "home": work.path], forKey: "additionalCodexAccount")
        let dual = UsageStore(preferences: makePreferences())
        let accounts = dual.preferences.accounts
        precondition(accounts.visible.map(\.name) == ["Personal", "Office"])
        let extra = accounts.visible[1].quota
        dual.record(codex, for: .codex(personal))
        let dualStrip = EdgeLight(store: dual, style: cameraScreen, now: now, animateHighlights: false)
        let loadingSummary = dualStrip.accessibilitySummary
        precondition(loadingSummary.contains("ChatGPT Personal 17% of weekly limit") &&
                     loadingSummary.contains("ChatGPT Office usage unavailable"), "Both ChatGPT accounts should be identifiable")
        accounts.setName("Work", for: work, adding: false)
        dual.loadVerificationHistory(snapshot)
        dual.record(claude, for: .claude)
        dual.record(UsageReading(windows: [quota("week", "Weekly limit", 0, 10_080, elapsed: 0.1)],
                                 plan: "Business")!, for: extra)
        try await capture(panel(source: dual), name: "panel-two-weekly", output: output)
        let workSession = quota("session", "5-hour session", 68, 300, elapsed: 0.78)
        let workWeek = quota("week", "Weekly limit", 41, 10_080, elapsed: 0.6)
        dual.record(UsageReading(windows: [workSession, workWeek], plan: "Business")!, for: extra)
        let mixed = dualStrip.accessibilitySummary
        precondition(mixed.contains("Personal 17% of weekly limit") && mixed.contains("Work 68% of 5-hour session"))
        dual.record(UsageReading(windows: [early, codexWeek], plan: "Pro Lite")!, for: .codex(personal))
        try await capture(panel(source: dual), name: "panel-two-codex", output: output)
        func dualCompact(_ style: CompactStyle) -> some View {
            EdgeLight(store: dual, style: style, now: now, animateHighlights: false)
                .background(NotchShape(style: style, progress: 0).fill(.black))
                .frame(width: 600, height: 64, alignment: .top)
                .background(Color.gray)
        }
        try await capture(dualCompact(cameraScreen), name: "notch-two-codex", output: output)
        // 1512-point display, camera at 663...848, first status item starting at x = 997.
        let menu = MenuBarSpace(frame: CGRect(x: 0, y: 0, width: 1512, height: 33), centerX: 755.5)
        let icon = CGRect(x: 997, y: 0, width: 48, height: 33)
        let shortMenu = CGRect(x: 327, y: 0, width: 48, height: 33)
        let longMenu = CGRect(x: 590, y: 0, width: 60, height: 33)
        let space = menu.availableWidth(applicationMenus: [shortMenu], statusItems: [icon])
        let readingWidth = ceil(NSHostingView(rootView: dualStrip.minimumReadings).fittingSize.width)
        precondition(cameraScreen.fits(in: space, pillWidth: 0, readingWidth: readingWidth))
        // Dia still exposes its hidden titles through Accessibility on macOS 27.
        let diaMenus = [CGRect(x: 10, y: 0, width: 34, height: 33),
                        CGRect(x: 44, y: 0, width: 41, height: 33), longMenu]
        let hover = menu.widths(applicationMenus: diaMenus, statusItems: [icon], showOnHover: true)
        precondition(hover.resting == space && !hover.yieldsLeft(width: space, hovering: false),
                     "Hidden titles should leave both readings beside the camera")
        precondition(hover.yieldsLeft(width: space, hovering: true),
                     "Reveal the full application menu without moving the indicator")
        let open = menu.widths(applicationMenus: diaMenus, statusItems: [icon], showOnHover: true, menuOpen: true)
        precondition(open.yieldsLeft(width: space, hovering: false),
                     "Keep the title clear while the pointer is in the dropdown")
        let overflow = CGRect(x: 850, y: 0, width: 60, height: 33)
        let wrapped = menu.widths(applicationMenus: diaMenus + [overflow], statusItems: [icon], showOnHover: true)
        precondition(menu.centerX + wrapped.resting / 2 < overflow.minX,
                     "Revealed menus beyond the camera must keep their space on the right")
        let alwaysVisible = menu.widths(applicationMenus: diaMenus, statusItems: [icon], showOnHover: false)
        precondition(!cameraScreen.fits(in: alwaysVisible.resting, pillWidth: 0, readingWidth: readingWidth))
        let short = menu.widths(applicationMenus: Array(diaMenus.prefix(2)) + [shortMenu],
                                statusItems: [icon], showOnHover: true)
        precondition(!short.yieldsLeft(width: space, hovering: true), "Keep readings visible when the menus fit")
        precondition(!cameraScreen.fits(in: 285, pillWidth: 0, readingWidth: readingWidth),
                     "Move below the menu bar instead of hiding account percentages")
        precondition(!cameraScreen.fits(in: menu.availableWidth(applicationMenus: [longMenu], statusItems: [icon]),
                                        pillWidth: 0, readingWidth: readingWidth), "Move below the bar when app menus reach the camera")
        precondition(menu.availableWidth(applicationMenus: [], statusItems: [icon]) == 0,
                     "Unknown menu positions must keep usage out of the menu bar")
        var strip = dualStrip
        strip.availableWidth = space
        let size = NSHostingView(rootView: strip).fittingSize
        precondition(menu.centerX + size.width / 2 < icon.minX && size.width > 185,
                     "Keep readings beside the camera and clear of status items")
        try await capture(strip.background(.black), name: "notch-crowded", output: output)
        try await capture(dualCompact(flatScreen), name: "pill-two-codex", output: output)
        let pill = EdgeLight(store: dual, style: flatScreen, now: now, animateHighlights: false)
        let measured = NSHostingView(rootView: pill).fittingSize.width
        precondition(flatScreen.fits(in: measured, pillWidth: measured, readingWidth: readingWidth))
        precondition(!flatScreen.fits(in: measured - 1, pillWidth: measured, readingWidth: readingWidth))
        try await capture(panel(flatScreen, source: dual, height: 660), name: "panel-short-screen", output: output)
        try await capture(SettingsView.verification(store: dual, tab: .providers), name: "settings-two-codex", output: output)
        try await capture(SettingsView.verification(store: dual, tab: .accounts), name: "settings-accounts", output: output)
        let manual = try profile("studio")
        precondition(accounts.addError(for: work) != nil && accounts.addError(for: root) != nil)
        accounts.setName("Studio", for: manual, adding: true)
        dual.record(codex, for: accounts.visible[2].quota)
        try await capture(panel(source: dual), name: "panel-three", output: output)
        try await capture(dualCompact(cameraScreen), name: "notch-three", output: output)
        accounts.setShown(false, for: accounts.visible[0])
        let restored = makePreferences().accounts
        precondition(restored.visible.map(\.name) == ["Work", "Studio"])
        precondition(!dualStrip.accessibilitySummary.contains("Personal") && dualStrip.accessibilitySummary.contains("Studio 17%"))
        try await capture(SettingsView.verification(store: dual, tab: .accounts), name: "settings-hidden", output: output)
        accounts.remove(accounts.profiles.first { $0.isManual }!)
        precondition(FileManager.default.fileExists(atPath: manual.appendingPathComponent("auth.json").path))
        precondition(dualStrip.accessibilitySummary.contains("Work 68%") && !dualStrip.accessibilitySummary.contains("Studio"))
        try await capture(panel(source: dual), name: "panel-hidden-primary", output: output)
        accounts.setShown(true, for: accounts.profiles[0])
        dual.preferences.setEnabled(false, for: .claude)
        try await capture(dualCompact(cameraScreen), name: "notch-two-codex-only", output: output)
        dual.preferences.setEnabled(true, for: .claude)
        dual.preferences.setEnabled(false, for: .codex)
        precondition(dualStrip.accessibilitySummary.contains("Claude 62%") && !dualStrip.accessibilitySummary.contains("ChatGPT"))
        _ = try profile(".codex-personal")
        accounts.scan()
        precondition(Set(accounts.visible.map(\.name)).count == 3 && accounts.visible[0].name == "Personal")
        try FileManager.default.removeItem(at: personal.appendingPathComponent("auth.json"))
        accounts.scan()
        precondition(accounts.visible.map(\.home).contains(work) && !accounts.visible.map(\.home).contains(personal))
        print("PASS: discovery, legacy preferences, rename, visibility, manual folders, single-provider visibility, layout and quota window selection, reset text and narration, minimum fills, provider persistence, last-provider guard, history filtering and totals, update check dates")
    }

    static func verifyUpdateCheckDates() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Brussels")!
        let locale = Locale(identifier: "en_GB")
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: 0, minute: 2))!
        let today = calendar.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: 0, minute: 1))!
        let yesterday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 21, minute: 12))!
        let earlier = calendar.date(from: DateComponents(year: 2026, month: 11, day: 14))!
        precondition(UsageFormat.lastUpdateCheck(today, now: now, calendar: calendar, locale: locale)
                     == "Last checked today at 00:01")
        precondition(UsageFormat.lastUpdateCheck(yesterday, now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
                     == "Last checked yesterday at 21:12")
        precondition(UsageFormat.lastUpdateCheck(earlier, now: now, calendar: calendar, locale: locale)
                     == "Last checked 14 Nov")
        precondition(UsageFormat.lastUpdateCheck(nil, now: now, calendar: calendar, locale: locale) == "Not checked yet")
    }

    @MainActor static func capture<Content: View>(_ content: Content, name: String, output: URL) async throws {
        let host = NSHostingView(rootView: content.preferredColorScheme(.dark))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua)
        window.setFrameOrigin(CGPoint(x: -30_000, y: -30_000))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw CocoaError(.fileWriteUnknown)
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: output.appendingPathComponent(name + ".png"))
        window.orderOut(nil)
        print("Rendered \(name): \(bitmap.pixelsWide) × \(bitmap.pixelsHigh)")
    }
}
