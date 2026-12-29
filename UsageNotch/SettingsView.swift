import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class UpdateSettings {
    var automaticallyChecks = true
    var canCheck = false
    var lastCheck: Date?
}

struct SettingsView: View {
    enum Tab: String, Hashable {
        case general = "General", providers = "Providers", accounts = "Accounts"
    }

    static let size = CGSize(width: 600, height: 550)

    let store: UsageStore
    let updates: UpdateSettings
    let presentation: NotchPresentation
    let setAutomaticChecks: (Bool) -> Void
    let checkForUpdates: () -> Void
    var version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    var generalChanged: () -> Void = {}
    var titleChanged: (String) -> Void = { _ in }
    @State private var selectedTab = Tab.general
    @State private var screens = NSScreen.screens
    @State private var now = Date.now

    var body: some View {
        TabView(selection: $selectedTab) {
            general
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)
            providers
                .tabItem { Label("Providers", systemImage: "square.stack") }
                .tag(Tab.providers)
            AccountsView(store: store)
                .tabItem { Label("Accounts", systemImage: "person.2") }
                .tag(Tab.accounts)
        }
        .padding(12)
        .frame(width: Self.size.width, height: Self.size.height)
        .preferredColorScheme(.dark)
        .onChange(of: selectedTab) { _, tab in titleChanged(tab.rawValue) }
        .onChange(of: store.preferences.opensOnHover) { _, _ in generalChanged() }
        .onChange(of: store.preferences.preferredDisplay) { _, _ in generalChanged() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screens = NSScreen.screens
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in now = .now }
    }

    private var general: some View {
        @Bindable var preferences = store.preferences
        return Form {
            Section {
                Toggle("Open on hover", isOn: $preferences.opensOnHover)
            } header: {
                Text("Panel")
            } footer: {
                Text(preferences.opensOnHover
                     ? "The panel opens when the pointer rests on the usage indicator."
                     : "Click the usage indicator to open the panel.")
            }
            Section {
                Picker("Show on", selection: Binding(
                    get: {
                        screens.contains { $0.displayIdentifier == preferences.preferredDisplay }
                            ? preferences.preferredDisplay : ""
                    },
                    set: { preferences.preferredDisplay = $0 }
                )) {
                    Text("Primary display").tag("")
                    Divider()
                    ForEach(screens, id: \.displayIdentifier) { screen in
                        if let identifier = screen.displayIdentifier {
                            Text(screen.localizedName).tag(identifier)
                        }
                    }
                }
                .pickerStyle(.menu)
                if !presentation.hasAccessibilityAccess {
                    HStack {
                        Text("Fit usage in the menu bar")
                        Spacer()
                        Button("Allow Accessibility…") {
                            AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                        }
                    }
                }
            } header: {
                Text("Display")
            } footer: {
                Text(presentation.hasAccessibilityAccess
                     ? "Usage moves below the menu bar when space is tight."
                     : "On pace. needs Accessibility access to measure menu positions. Without it, usage stays below the menu bar.")
            }
            updateSection
        }
        .formStyle(.grouped)
    }

    private var updateSection: some View {
        let automaticDescription = updates.automaticallyChecks
            ? "Once a day while On pace. runs. Updates never install without asking."
            : "Use Check Now or the gear menu to look for updates."
        let status = presentation.updateVersion.map { "Version \($0) is available" }
            ?? UsageFormat.lastUpdateCheck(updates.lastCheck, now: now)
        return Section("Updates") {
            Toggle(isOn: Binding(get: { updates.automaticallyChecks }, set: { setAutomaticChecks($0) })) {
                updateLabel("Check for updates automatically", description: automaticDescription)
            }
            .toggleStyle(.switch)
            HStack {
                updateLabel(version.map { "On pace. \($0)" } ?? "On pace.", description: status)
                Spacer()
                Button("Check Now", action: checkForUpdates)
                    .buttonStyle(.bordered)
                    .disabled(!updates.canCheck)
                    .accessibilityValue(Text(status))
            }
        }
    }

    private func updateLabel(_ title: String, description: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(description)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var providers: some View {
        let selectedStyle = NSScreen.usageDisplay(in: screens, preferred: store.preferences.preferredDisplay)?.compactStyle
        let width = presentation.availableWidth
        let previewStyle = selectedStyle.flatMap {
            $0.fits(in: width, pillWidth: 0, readingWidth: presentation.readingWidth) ? $0 : nil
        } ?? .pill
        return VStack(spacing: 0) {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                VStack(spacing: 0) {
                    EdgeLight(store: store, style: previewStyle, now: context.date, availableWidth: width,
                              animateHighlights: false)
                        .background(NotchShape(style: previewStyle, progress: 0).fill(.black))
                    Spacer(minLength: 0)
                    Text("Preview")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 12)
                        .padding(.bottom, 9)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 76)
                .background(Color(red: 20 / 255, green: 20 / 255, blue: 22 / 255),
                            in: RoundedRectangle(cornerRadius: 10))
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)

            Form {
                Section {
                    ForEach(Provider.allCases) { provider in providerRow(provider) }
                } header: {
                    Text("Show in On pace.")
                } footer: {
                    Text(store.preferences.enabledProviders == [.codex] && store.preferences.accounts.visible.count == 2
                         ? "At least one provider has to stay on. Both accounts appear in the panel."
                         : store.preferences.enabledProviders.count == 1
                         ? "At least one provider has to stay on. With one on, the indicator also shows when its limit resets."
                         : "Turned-off providers are hidden from the notch and the panel.")
                }
            }
            .formStyle(.grouped)
        }
    }

    private func providerRow(_ provider: Provider) -> some View {
        let enabled = store.preferences.isEnabled(provider)
        let accounts = store.preferences.accounts
        let reported: String? = if provider == .codex && accounts.showsNames {
            accounts.visible.isEmpty ? "No accounts shown" : accounts.visible.map(\.name).formatted(.list(type: .and))
        } else {
            store.state(for: store.account(for: provider)).reading?.reportedLimitsDescription
        }
        let prefix = provider == .claude ? "Claude Code · " : ""
        return HStack(spacing: 10) {
            ToolSymbol(provider: provider, size: 18)
                .frame(width: 28, height: 28)
                .background(provider.tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(provider.name).font(.system(size: 13, weight: .semibold))
                Text(enabled ? "\(prefix)\(reported ?? "Waiting for usage limits")"
                     : "Off · hidden from the notch and the panel")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Toggle(provider.name, isOn: Binding(
                get: { store.preferences.isEnabled(provider) },
                set: { store.preferences.setEnabled($0, for: provider) }
            ))
            .labelsHidden()
            .disabled(enabled && store.preferences.enabledProviders.count == 1)
            .accessibilityHint(enabled && store.preferences.enabledProviders.count == 1
                               ? "At least one provider has to stay on." : "")
        }
        .toggleStyle(.switch)
        .padding(.vertical, 4)
        .opacity(enabled ? 1 : 0.5)
    }
}

private struct AccountsView: View {
    let store: UsageStore
    private var accounts: ChatGPTAccounts { store.preferences.accounts }
    @State private var editing: Edit?
    @State private var error: String?

    private struct Edit: Identifiable {
        let home: URL
        let account: ChatGPTAccount?
        var id: URL { home }
    }

    var body: some View {
        Form {
            Section {
                ForEach(accounts.profiles) { account in
                    row(account)
                }
                HStack {
                    Button(action: chooseFolder) { Label("Add Account…", systemImage: "plus") }
                    Spacer()
                    Button(action: store.refresh) {
                        Label("Scan Now", systemImage: "arrow.clockwise")
                    }
                    .disabled(store.isRefreshing)
                }
                .buttonStyle(.bordered)
                .padding(.vertical, 4)
            } header: {
                HStack(spacing: 7) {
                    ToolSymbol(provider: .codex, size: 16)
                    Text("ChatGPT")
                    Spacer()
                    Text("\(accounts.visible.count) of \(accounts.profiles.count) shown")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("On pace. checks ~/.codex and ~/.codex-* for accounts every minute. Add an account to use a folder elsewhere.")
                    if !store.preferences.isEnabled(.codex) {
                        Text("Turn on ChatGPT in Providers to see these accounts in the notch.")
                    } else if accounts.visible.count == 1 {
                        Text("To hide all accounts, turn off ChatGPT in Providers.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { edit in
            AccountEditor(store: store, home: edit.home, account: edit.account)
        }
        .alert("Can’t add this folder", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func row(_ account: ChatGPTAccount) -> some View {
        let last = !account.isHidden && accounts.visible.count == 1
        let state = store.state(for: account.quota)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(account.name).fontWeight(.semibold).lineLimit(1)
                    if account.isHidden {
                        Text("Hidden").foregroundStyle(.secondary)
                    } else if let plan = state.reading?.plan {
                        Text(plan).foregroundStyle(.secondary)
                    } else if case .unavailable(let failure, _) = state {
                        Text(failure == .signInRequired ? "Sign in required" : "Unavailable")
                            .foregroundStyle(.secondary)
                    }
                }
                Text(account.path).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(account.home.path)
            }
            Spacer(minLength: 4)
            Button {
                editing = Edit(home: account.home, account: account)
            } label: {
                Image(systemName: "pencil").frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Edit \(account.name)")
            .accessibilityLabel("Edit \(account.name)")
            Toggle("Show \(account.name)", isOn: Binding(
                get: { !account.isHidden },
                set: { shown in
                    accounts.setShown(shown, for: account)
                    store.refresh()
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .disabled(last)
            .help(last ? "To hide all accounts, turn off ChatGPT in Providers." : "Show \(account.name) in the notch")
        }
        .padding(.vertical, 6)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Add ChatGPT Account"
        panel.message = "Choose the Codex folder containing auth.json for the account you want to show."
        panel.prompt = "Choose Folder"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let folder = panel.url else { return }
            if let message = accounts.addError(for: folder) {
                error = message
            } else {
                editing = Edit(home: folder, account: nil)
            }
        }
    }
}

private struct AccountEditor: View {
    let store: UsageStore
    let home: URL
    let account: ChatGPTAccount?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var folderError: String?
    @FocusState private var focused: Bool

    init(store: UsageStore, home: URL, account: ChatGPTAccount?) {
        self.store = store
        self.home = home
        self.account = account
        _name = State(initialValue: account?.name ?? store.preferences.accounts.suggestedName(for: home))
    }

    var body: some View {
        let accounts = store.preferences.accounts
        let missing = account != nil && !accounts.profiles.contains { $0.home == home }
        let error = missing ? "This account is no longer available." : accounts.validationError(for: name, home: home)
        VStack(alignment: .leading, spacing: 16) {
            Text(account == nil ? "Add ChatGPT Account" : "Edit ChatGPT Account").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                TextField("Account name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                Text((home.path as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary)
                if let issue = folderError ?? error { Text(issue).foregroundStyle(.orange) }
            }
            if account?.isManual == true {
                Text("Removing this account only removes it from On pace. Your files stay on this Mac.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                if let account, account.isManual {
                    Button("Remove", role: .destructive) {
                        accounts.remove(account)
                        store.refresh()
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(account == nil ? "Add" : "Save") {
                    if account == nil, let issue = accounts.addError(for: home) {
                        folderError = issue
                        return
                    }
                    accounts.setName(name, for: home, adding: account == nil)
                    if account == nil { store.refresh() }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(error != nil)
            }
        }
        .padding(22)
        .frame(width: 390)
        .onAppear { focused = true }
    }
}
