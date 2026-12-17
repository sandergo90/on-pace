import Foundation
import Observation

struct ChatGPTAccount: Identifiable, Equatable {
    let home: URL
    let name: String
    let isHidden: Bool
    let isManual: Bool

    var id: URL { home }
    var quota: QuotaAccount { .codex(home) }
    var path: String { (home.path as NSString).abbreviatingWithTildeInPath }
}

@MainActor @Observable
final class ChatGPTAccounts {
    private struct Options: Codable {
        var name: String?
        var hidden = false
        var manual = false
    }

    private let defaults: UserDefaults
    private let directory: URL
    let primary: URL
    private var options: [String: Options]
    private(set) var profiles: [ChatGPTAccount] = []
    var showsNames: Bool { profiles.count > 1 || profiles.first?.name != "Personal" }
    var visible: [ChatGPTAccount] { profiles.filter { !$0.isHidden } }

    init(defaults: UserDefaults, directory: URL = FileManager.default.homeDirectoryForCurrentUser,
         primary: URL = LocalUsageReader.codexHome) {
        self.defaults = defaults
        self.directory = directory
        self.primary = Self.canonical(primary)
        options = defaults.data(forKey: "chatGPTAccounts").flatMap {
            try? PropertyListDecoder().decode([String: Options].self, from: $0)
        } ?? [:]

        if let legacy = defaults.dictionary(forKey: "additionalCodexAccount") as? [String: String],
           let path = legacy["home"], path.hasPrefix("/"), let name = legacy["name"] {
            let home = Self.canonical(URL(fileURLWithPath: path))
            if home != self.primary, options[home.path] == nil {
                options[home.path] = Options(name: name, manual: !isAutomatic(home))
            }
            save()
            defaults.removeObject(forKey: "additionalCodexAccount")
        } else {
            scan()
        }
    }

    // Only inspect file metadata. The CLI owns sign-in and checks subscription access.
    private static func hasSignIn(_ home: URL) -> Bool {
        let auth = home.appendingPathComponent("auth.json")
        guard let info = try? auth.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return info.isRegularFile == true && (info.fileSize ?? 0) > 0
    }

    private static func canonical(_ url: URL) -> URL {
        URL(fileURLWithPath: url.standardizedFileURL.resolvingSymlinksInPath().path, isDirectory: true)
    }

    private func isAutomatic(_ home: URL) -> Bool {
        home == primary || (Self.canonical(home.deletingLastPathComponent()) == Self.canonical(directory)
            && (home.lastPathComponent == ".codex" || home.lastPathComponent.hasPrefix(".codex-")))
    }

    func scan() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let candidates = names.filter { $0 == ".codex" || $0.hasPrefix(".codex-") }.sorted()
        var homes = [primary]
        for name in candidates {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
                  Self.hasSignIn(url) else { continue }
            let home = Self.canonical(url)
            if !homes.contains(home) { homes.append(home) }
        }
        for path in options.keys.sorted() where path.hasPrefix("/") && options[path]?.manual == true {
            let home = Self.canonical(URL(fileURLWithPath: path))
            if !homes.contains(home) { homes.append(home) }
        }
        // Keep the single-account CLI sign-in prompt when nothing else was found.
        if homes.count > 1, !Self.hasSignIn(primary) { homes.removeFirst() }

        // Explicit names take priority over new folder names, regardless of scan order.
        var taken = Set(homes.compactMap { options[$0.path]?.name?.lowercased() })
        let updated = homes.map { home in
            let settings = options[home.path] ?? Options()
            let base = suggestedName(for: home)
            var name = settings.name ?? base
            if settings.name == nil {
                var suffix = 2
                while !taken.insert(name.lowercased()).inserted {
                    name = "\(base) \(suffix)"
                    suffix += 1
                }
            }
            return ChatGPTAccount(home: home, name: name, isHidden: settings.hidden, isManual: settings.manual)
        }
        if profiles != updated { profiles = updated }
    }

    func suggestedName(for home: URL) -> String {
        if home == primary { return "Personal" }
        let folder = home.lastPathComponent
        let stem = folder.hasPrefix(".codex-") ? String(folder.dropFirst(7)) : folder
        let words = stem.split(whereSeparator: { "-_.".contains($0) }).joined(separator: " ")
        return words.isEmpty ? "ChatGPT" : words.prefix(1).uppercased() + words.dropFirst()
    }

    func validationError(for name: String, home: URL) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter an account name." }
        if trimmed.count > 32 { return "Use 32 characters or fewer." }
        if profiles.contains(where: { $0.home != home && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) {
            return "Choose a different name for this account."
        }
        return nil
    }

    func addError(for folder: URL) -> String? {
        let home = Self.canonical(folder)
        if let existing = profiles.first(where: { $0.home == home }) {
            return "This folder is already listed as \(existing.name)."
        }
        guard Self.hasSignIn(home) else { return "Choose a signed-in Codex folder containing auth.json." }
        return nil
    }

    func setName(_ name: String, for folder: URL, adding: Bool) {
        let home = Self.canonical(folder)
        guard validationError(for: name, home: home) == nil else { return }
        if adding {
            guard addError(for: home) == nil else { return }
            options[home.path] = Options(manual: !isAutomatic(home))
        } else if !profiles.contains(where: { $0.home == home }) {
            return
        }
        options[home.path, default: Options()].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        save()
    }

    func setShown(_ shown: Bool, for account: ChatGPTAccount) {
        guard shown || visible.count > 1 else { return }
        options[account.home.path, default: Options()].hidden = !shown
        save()
    }

    func remove(_ account: ChatGPTAccount) {
        guard account.isManual else { return }
        options.removeValue(forKey: account.home.path)
        save()
    }

    private func save() {
        defaults.set(try? PropertyListEncoder().encode(options), forKey: "chatGPTAccounts")
        scan()
    }
}
