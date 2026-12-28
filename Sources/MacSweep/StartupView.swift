import AppKit
import Security
import SwiftUI

/// Everything that starts on its own: login items, background agents (user-switchable via launchctl)
/// and system daemons (read-only). Data comes from System Events and the launchd plist folders.
struct StartupItem: Identifiable, Equatable {
    enum Kind { case loginItem, helper, agent, daemon }

    let id: String
    let kind: Kind
    let name: String
    let detail: String
    let appPath: String?
    let plistPath: String?
    var enabled: Bool
    /// Apple Team ID of the signing developer ("Apple" for Apple's own); login items from System Events have none.
    var teamID: String? = nil
    /// False for a plist MacSweep couldn't read: its real label is unknown, so it can't be switched.
    var readable = true

    var switchable: Bool { readable && (kind == .loginItem || kind == .agent) }
    /// Runs in the background but isn't signed by an identified developer: a script, or adware's usual hiding place.
    var unknownDeveloper: Bool { kind != .loginItem && teamID == nil }
    /// launchctl label for launchd jobs; the plist's path for one that couldn't be read.
    var label: String { String(id.dropFirst(4)) }
}

@MainActor
@Observable
final class StartupModel {
    static let shared = StartupModel()

    var items: [StartupItem] = []
    var loading = false
    var error: String?

    private static let uid = getuid()
    private static let home = FileManager.default.homeDirectoryForCurrentUser.path
    private static let removedKey = "removedLoginItems" // name -> path, so a switched-off login item can come back

    func load() async {
        loading = true
        defer { loading = false }
        // One "name<TAB>path" line per item, so names with commas or quotes parse correctly.
        async let logins = ProcessRunner.output("/usr/bin/osascript", [
            "-e", "set out to \"\"",
            "-e", "tell application \"System Events\" to repeat with i in every login item",
            "-e", "set out to out & (name of i) & tab & (path of i) & linefeed",
            "-e", "end repeat",
            "-e", "return out"])
        let loginText = try? await logins

        var result: [StartupItem] = []
        result += Self.loginItems(from: loginText ?? "")
        result += await Self.launchdItems()
        items = result
        if loginText == nil || loginText?.contains("execution error") == true {
            error = String(localized: "Položky po přihlášení nejde načíst. Povol MacSweep ovládání System Events v Nastavení, Soukromí, Automatizace.")
        }
    }

    func toggle(_ item: StartupItem) {
        guard let index = items.firstIndex(of: item) else { return }
        let enable = !item.enabled
        items[index].enabled = enable
        Task {
            switch item.kind {
            case .loginItem: await setLoginItem(item, enabled: enable)
            case .agent: await setAgent(item, enabled: enable)
            default: break
            }
        }
    }

    // MARK: Login items (System Events)

    private static func loginItems(from text: String) -> [StartupItem] {
        var items: [StartupItem] = text.components(separatedBy: "\n").compactMap { line in
            let parts = line.components(separatedBy: "\t")
            guard parts.count == 2, !parts[0].isEmpty else { return nil }
            return StartupItem(id: "login:" + parts[0], kind: .loginItem, name: parts[0], detail: description(forApp: parts[1]),
                               appPath: parts[1], plistPath: nil, enabled: true)
        }
        let removed = UserDefaults.standard.dictionary(forKey: removedKey) as? [String: String] ?? [:]
        for (name, path) in removed.sorted(by: { $0.key < $1.key }) where !items.contains(where: { $0.name == name }) {
            items.append(StartupItem(id: "login:" + name, kind: .loginItem, name: name, detail: String(localized: "Vypnuto v MacSweep"),
                                     appPath: path, plistPath: nil, enabled: false))
        }
        return items
    }

    private static func description(forApp path: String) -> String {
        (path as NSString).deletingLastPathComponent.replacingOccurrences(of: home, with: "~")
    }

    private func setLoginItem(_ item: StartupItem, enabled: Bool) async {
        var removed = UserDefaults.standard.dictionary(forKey: Self.removedKey) as? [String: String] ?? [:]
        // Values go in as arguments, never into the script source.
        let args: [String]
        if enabled, let path = item.appPath {
            args = ["-e", "on run argv",
                    "-e", "tell application \"System Events\" to make login item at end with properties {path:(item 1 of argv), hidden:false}",
                    "-e", "end run", path]
            removed[item.name] = nil
        } else {
            args = ["-e", "on run argv",
                    "-e", "tell application \"System Events\" to delete login item (item 1 of argv)",
                    "-e", "end run", item.name]
            removed[item.name] = item.appPath
        }
        UserDefaults.standard.set(removed, forKey: Self.removedKey)
        _ = try? await ProcessRunner.output("/usr/bin/osascript", args)
    }

    // MARK: Agents and daemons (launchd plists + launchctl)

    static func disabledLabels(from text: String) -> Set<String> {
        // "com.valvesoftware.steamclean" => disabled
        Set(text.components(separatedBy: "\n").compactMap { line in
            guard line.contains("=> disabled"), let first = line.firstIndex(of: "\""), let last = line.lastIndex(of: "\""), first < last else { return nil }
            return String(line[line.index(after: first)..<last])
        })
    }

    /// launchd jobs from the plist folders. `sfltool dumpbtm` would also list helpers that apps register
    /// themselves, but it asks for an admin password (Touch ID) every time, so it isn't used.
    static func launchdItems() async -> [StartupItem] {
        let disabled = disabledLabels(from: (try? await ProcessRunner.output("/bin/launchctl", ["print-disabled", "gui/\(uid)"])) ?? "")
        let folders: [(String, StartupItem.Kind)] = [
            (home + "/Library/LaunchAgents", .agent), ("/Library/LaunchAgents", .agent), ("/Library/LaunchDaemons", .daemon),
        ]
        var items: [StartupItem] = []
        var seen = Set<String>()
        for (folder, kind) in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for name in names.sorted() where name.hasSuffix(".plist") {
                let path = folder + "/" + name
                let plist = FileManager.default.contents(atPath: path)
                    .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
                // One that can't be read may still start something, so it always shows, as unknown.
                guard let plist else {
                    items.append(unreadableItem(path: path, kind: kind))
                    continue
                }
                // A readable one without a label or program (Google empties old ones this way) starts nothing.
                guard let item = launchdItem(plist: plist, path: path, kind: kind, disabled: disabled, teamID: signingTeam),
                      seen.insert(item.label).inserted else { continue }
                items.append(item)
            }
        }
        return items
    }

    static func unreadableItem(path: String, kind: StartupItem.Kind) -> StartupItem {
        // Keyed by path: a file name could copy the label of something already trusted.
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return StartupItem(id: "job:" + path, kind: kind, name: name, detail: String(localized: "Soubor nejde přečíst"),
                           appPath: nil, plistPath: path, enabled: true, readable: false)
    }

    /// Runtimes outside macOS that run a script, whose own signature says nothing about the script.
    /// Versioned names (python3.12, perl5.34) match by prefix.
    private static let interpreters = ["python", "node", "bun", "deno", "ruby", "perl", "php", "java"]
    /// Environment that can't make a signed program load other code. Anything else (DYLD_INSERT_LIBRARIES,
    /// NODE_OPTIONS, ELECTRON_RUN_AS_NODE…) could, and there are too many such variables to list.
    /// PATH, HOME and SHELL aren't here: they decide which programs and config files get loaded.
    private static let harmlessVariables: Set<String> = ["USER", "LANG", "TZ"]
    private static func harmless(_ name: String) -> Bool {
        harmlessVariables.contains(name) || name.hasPrefix("LC_") || name.hasPrefix("Malloc")
    }

    static func launchdItem(plist: [String: Any], path: String, kind: StartupItem.Kind, disabled: Set<String>,
                            teamID: (String) -> String?) -> StartupItem? {
        guard let label = plist["Label"] as? String else { return nil }
        let arguments = plist["ProgramArguments"] as? [String] ?? []
        guard let executable = plist["Program"] as? String ?? arguments.first else { return nil }
        let program = ((executable as NSString).resolvingSymlinksInPath as NSString).lastPathComponent.lowercased()
        let environment = (plist["EnvironmentVariables"] as? [String: Any])?.keys ?? [:].keys
        let runsScript = arguments.count > 1 && interpreters.contains { program.hasPrefix($0) }
            || !environment.allSatisfy(harmless)
        let team = runsScript ? nil : teamID(executable)
        // Apple's own jobs live in /System/Library, not in these folders: here an Apple program (sh, curl,
        // osascript…) runs whatever someone else told it to.
        let systemTool = team == "Apple"
        let appPath = executable.range(of: ".app/").map { String(executable[..<$0.lowerBound]) + ".app" }
        let name = appPath.map { FileManager.default.displayName(atPath: $0).replacingOccurrences(of: ".app", with: "") } ?? label
        let off = disabled.contains(label) || plist["Disabled"] as? Bool == true
        return StartupItem(id: "job:" + label, kind: kind, name: name, detail: label, appPath: appPath, plistPath: path,
                           enabled: !off, teamID: systemTool ? nil : team)
    }

    /// Team ID of a program signed with Developer ID or from the Mac App Store, "Apple" for Apple's own;
    /// nil when unsigned, signed ad hoc or with a free development certificate, or altered. Every
    /// architecture and the executable itself are checked. Revocation isn't: it needs the network.
    nonisolated static func signingTeam(_ path: String) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        func satisfies(_ requirement: String) -> Bool {
            var compiled: SecRequirement?
            return SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess
                && SecStaticCodeCheckValidity(code, flags, compiled) == errSecSuccess
        }
        if satisfies("anchor apple") { return "Apple" }
        // Developer ID (leaf 6.1.13 under intermediate 6.2.6) or Mac App Store (leaf 6.1.9).
        guard satisfies("anchor apple generic and (certificate leaf[field.1.2.840.113635.100.6.1.9] or "
            + "(certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]))")
        else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any] else { return nil }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    func setAgent(_ item: StartupItem, enabled: Bool) async {
        let target = "gui/\(Self.uid)/\(item.label)"
        if enabled {
            _ = try? await ProcessRunner.output("/bin/launchctl", ["enable", target])
            if let plist = item.plistPath, item.appPath == nil {
                _ = try? await ProcessRunner.output("/bin/launchctl", ["bootstrap", "gui/\(Self.uid)", plist])
            }
        } else {
            _ = try? await ProcessRunner.output("/bin/launchctl", ["disable", target])
            _ = try? await ProcessRunner.output("/bin/launchctl", ["bootout", target])
        }
    }
}

struct StartupView: View {
    @State private var model = StartupModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: String(localized: "Spouštění"), subtitle: summary) {
                    HStack(spacing: 6) {
                        if model.loading { ProgressView().controlSize(.small) }
                        IconButton(icon: "arrow.clockwise", help: String(localized: "Načíst znovu")) { Task { await model.load() } }
                    }
                }
                if let error = model.error {
                    Text(error).font(.caption).foregroundStyle(Theme.warn)
                }
                group("Otevře se po přihlášení", "Aplikace s oknem nebo ikonou v menu baru. Vypnutím se jen přestanou spouštět samy.", kinds: [.loginItem])
                group("Běží na pozadí", "Pomocné procesy, které si aplikace zaregistrovaly. Vypnutí jde kdykoli vrátit.", kinds: [.agent])
                group("Pomocníci aplikací", "Zapínají se v nastavení dané aplikace nebo v Nastavení systému.", kinds: [.helper, .daemon])
                Button("Otevřít Nastavení systému, Položky při přihlášení") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
                }
                .buttonStyle(PressableStyle())
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.accent)
            }
            .padding(24)
        }
        .task { if model.items.isEmpty { await model.load() } }
    }

    private var summary: String {
        let switchable = model.items.filter(\.switchable)
        guard !switchable.isEmpty else { return String(localized: "Co se samo zapne při startu Macu.") }
        return String(localized: "Po startu se spustí \(switchable.filter(\.enabled).count) z \(switchable.count) položek a \(model.items.count - switchable.count) pomocníků.")
    }

    @ViewBuilder
    private func group(_ title: LocalizedStringKey, _ subtitle: LocalizedStringKey, kinds: [StartupItem.Kind]) -> some View {
        let items = model.items.filter { kinds.contains($0.kind) }
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary).padding(.bottom, 6)
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider() }
                        StartupRow(item: item) { model.toggle(item) }
                    }
                }
                .panel(radius: 10)
            }
        }
    }
}

struct StartupRow: View {
    let item: StartupItem
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            AppIcon(path: item.appPath, name: item.name, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(item.name).font(.system(size: 13, weight: .medium))
                    if item.unknownDeveloper {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Theme.warn)
                            .help(String(localized: "Neznámý vývojář: není podepsané ověřeným vývojářem. Pokud to nepoznáváš, vypni to."))
                            .accessibilityLabel("Neznámý vývojář")
                    }
                }
                Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if item.switchable {
                Toggle("", isOn: Binding(get: { item.enabled }, set: { _ in toggle() }))
                    .toggleStyle(.switch).controlSize(.small).labelsHidden().tint(Theme.accent)
                    .accessibilityLabel("Spouštět \(item.name)")
            } else {
                Text(item.enabled ? String(localized: "Zapnuto") : String(localized: "Vypnuto")).font(.caption).foregroundStyle(.secondary)
                Image(systemName: "lock").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}
