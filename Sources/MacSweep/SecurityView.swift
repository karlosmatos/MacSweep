import AppKit
import SwiftUI

/// One built-in macOS protection and whether it is on.
struct SecurityCheck: Identifiable, Equatable {
    enum Kind: String, CaseIterable { case gatekeeper, sip, xprotect, updates, filevault, firewall }

    let kind: Kind
    let ok: Bool
    var id: Kind { kind }

    var title: String {
        switch kind {
        case .gatekeeper: String(localized: "Ověřování aplikací (Gatekeeper)")
        case .sip: String(localized: "Ochrana systému (SIP)")
        case .xprotect: String(localized: "Antivirus macOS (XProtect)")
        case .updates: String(localized: "Automatické bezpečnostní aktualizace")
        case .filevault: String(localized: "Šifrování disku (FileVault)")
        case .firewall: String(localized: "Firewall")
        }
    }

    var detail: String {
        switch (kind, ok) {
        case (.gatekeeper, true): String(localized: "Spustí se jen aplikace ověřené Applem.")
        case (.gatekeeper, false): String(localized: "Mac spustí i neověřené aplikace. Zapni v Soukromí a zabezpečení.")
        case (.sip, true): String(localized: "Nikdo nemůže měnit systémové soubory.")
        case (.sip, false): String(localized: "Systémové soubory nejsou chráněné. Zapíná se v režimu obnovy (csrutil enable).")
        case (.xprotect, true): String(localized: "Na pozadí hledá známý malware. Apple ho aktualizuje sám.")
        case (.xprotect, false): String(localized: "Databáze malwaru je přes 60 dní stará. Zkontroluj aktualizace.")
        case (.updates, true): String(localized: "Opravy zabezpečení a databáze malwaru se instalují samy.")
        case (.updates, false): String(localized: "Opravy zabezpečení se neinstalují samy. Zapni je v Aktualizaci softwaru.")
        case (.filevault, true): String(localized: "Při ztrátě Macu se k datům nikdo nedostane.")
        case (.filevault, false): String(localized: "Při ztrátě nebo krádeži Macu jde data přečíst.")
        case (.firewall, true): String(localized: "Blokuje nevyžádaná připojení zvenku.")
        case (.firewall, false): String(localized: "Doporučeno hlavně na veřejné Wi-Fi.")
        }
    }

    /// Off on a stock Mac and not a hole on its own, so it doesn't raise a warning in the menu bar.
    var important: Bool { kind != .firewall }

    var settingsURL: URL? {
        let pane = switch kind {
        case .gatekeeper, .filevault: "com.apple.settings.PrivacySecurity.extension"
        case .updates, .xprotect: "com.apple.Software-Update-Settings.extension"
        case .firewall: "com.apple.Network-Settings.extension"
        case .sip: ""
        }
        return pane.isEmpty ? nil : URL(string: "x-apple.systempreferences:" + pane)
    }
}

/// Reads macOS's own protections and the background items from unidentified developers.
/// Everything here works without admin rights and without the System Events prompt.
@MainActor
@Observable
final class SecurityModel {
    static let shared = SecurityModel()

    private(set) var checks: [SecurityCheck] = []
    private(set) var unknownItems: [StartupItem] = []
    /// False when the background items could not be read, so "all clear" is not claimed for them.
    private(set) var startupChecked = false
    private(set) var xprotectVersion: String?
    private(set) var lastCheck: Date?
    /// Labels of background items the user recognised.
    private(set) var trusted = Set(UserDefaults.standard.stringArray(forKey: "trustedStartupItems") ?? [])

    private static let xprotectPlist = "/Library/Apple/System/Library/CoreServices/XProtect.bundle/Contents/Info.plist"

    /// Switched-off items don't run, so they aren't warned about.
    var untrustedItems: [StartupItem] { unknownItems.filter { $0.enabled && !trusted.contains($0.label) } }
    /// What the menu bar warns about.
    var problems: [String] {
        checks.filter { !$0.ok && $0.important }.map(\.title)
            + untrustedItems.map { String(localized: "Neznámý program na pozadí: \($0.name)") }
    }

    /// At most once an hour; called whenever the popover opens.
    func refresh() {
        if let lastCheck, Date().timeIntervalSince(lastCheck) < 3_600 { return }
        lastCheck = Date()
        Task { await load() }
    }

    func load() async {
        lastCheck = Date()
        async let gatekeeper = ProcessRunner.output("/usr/sbin/spctl", ["--status"])
        async let sip = ProcessRunner.output("/usr/bin/csrutil", ["status"])
        async let filevault = ProcessRunner.output("/usr/bin/fdesetup", ["status"])
        async let firewall = ProcessRunner.output("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"])
        async let configData = ProcessRunner.output("/usr/bin/defaults", ["read", "/Library/Preferences/com.apple.SoftwareUpdate", "ConfigDataInstall"])
        async let critical = ProcessRunner.output("/usr/bin/defaults", ["read", "/Library/Preferences/com.apple.SoftwareUpdate", "CriticalUpdateInstall"])
        async let btm = ProcessRunner.output("/usr/bin/sfltool", ["dumpbtm"])
        async let disabled = ProcessRunner.output("/bin/launchctl", ["print-disabled", "gui/\(getuid())"])

        let xprotect = Self.xprotectInfo()
        xprotectVersion = xprotect?.version
        var result: [SecurityCheck] = []
        // A command that fails to run says nothing either way, so its check is left out.
        if let out = try? await gatekeeper { result.append(.init(kind: .gatekeeper, ok: Self.gatekeeperOn(out))) }
        if let out = try? await sip { result.append(.init(kind: .sip, ok: Self.sipOn(out))) }
        if let xprotect { result.append(.init(kind: .xprotect, ok: Self.xprotectFresh(updated: xprotect.updated))) }
        if let on = Self.securityUpdatesOn([(try? await configData) ?? "", (try? await critical) ?? ""]) {
            result.append(.init(kind: .updates, ok: on))
        }
        if let out = try? await filevault { result.append(.init(kind: .filevault, ok: Self.fileVaultOn(out))) }
        if let out = try? await firewall { result.append(.init(kind: .firewall, ok: Self.firewallOn(out))) }
        checks = result

        let btmText = (try? await btm) ?? ""
        startupChecked = btmText.contains("Records for UID")
        let disabledLabels = StartupModel.disabledLabels(from: (try? await disabled) ?? "")
        unknownItems = StartupModel.btmItems(from: btmText, disabled: disabledLabels).filter { $0.unknownDeveloper && $0.stillInstalled }
    }

    func trust(_ item: StartupItem) {
        trusted.insert(item.label)
        UserDefaults.standard.set(trusted.sorted(), forKey: "trustedStartupItems")
    }

    /// Stops the agent and keeps it from starting again; it can be switched back on under Startup.
    func switchOff(_ item: StartupItem) {
        guard let index = unknownItems.firstIndex(of: item) else { return }
        unknownItems[index].enabled = false
        Task {
            await StartupModel.shared.setAgent(item, enabled: false)
            await StartupModel.shared.load()
        }
    }

    // MARK: Parsing, kept static for tests

    static func gatekeeperOn(_ output: String) -> Bool { output.contains("assessments enabled") }
    static func sipOn(_ output: String) -> Bool { output.contains("status: enabled") }
    static func fileVaultOn(_ output: String) -> Bool { output.contains("FileVault is On") }
    /// "Firewall is enabled. (State = 1)"; state 2 blocks everything, which is on too.
    static func firewallOn(_ output: String) -> Bool { output.contains("is enabled") || output.contains("State = 2") }
    /// `defaults read` of ConfigDataInstall and CriticalUpdateInstall: "1", or a missing key (the default) is on;
    /// "0" is off; anything else means the check didn't work (nil).
    static func securityUpdatesOn(_ outputs: [String]) -> Bool? {
        var on = true
        for output in outputs {
            let value = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if value == "0" { on = false } else if value != "1" && !value.contains("does not exist") { return nil }
        }
        return on
    }
    static func xprotectFresh(updated: Date, now: Date = Date()) -> Bool { now.timeIntervalSince(updated) < 60 * 86_400 }

    private static func xprotectInfo() -> (version: String, updated: Date)? {
        guard let plist = NSDictionary(contentsOfFile: xprotectPlist),
              let version = plist["CFBundleShortVersionString"] as? String,
              let updated = (try? FileManager.default.attributesOfItem(atPath: xprotectPlist))?[.modificationDate] as? Date
        else { return nil }
        return (version, updated)
    }
}

struct SecurityView: View {
    @State private var model = SecurityModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: String(localized: "Bezpečnost"), subtitle: summary) {
                    IconButton(icon: "arrow.clockwise", help: String(localized: "Zkontrolovat znovu")) { Task { await model.load() } }
                }
                VStack(spacing: 0) {
                    ForEach(Array(model.checks.enumerated()), id: \.element.id) { index, check in
                        if index > 0 { Divider() }
                        CheckRow(check: check)
                    }
                }
                .panel(radius: 10)
                if !model.unknownItems.isEmpty { unknownSection }
                Text("Na malware stačí ochrana, která je v macOS. Mac se nejčastěji nakazí aplikací staženou odjinud než z App Storu nebo webu výrobce, rozšířením do prohlížeče nebo návodem typu „vlož tohle do Terminálu“.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(24)
        }
        .task { await model.load() }
    }

    private var summary: String {
        let off = model.checks.filter { !$0.ok && $0.important }.count
        if model.checks.isEmpty { return String(localized: "Kontroluju ochranu Macu…") }
        if off == 0 && model.untrustedItems.isEmpty {
            return model.startupChecked && model.checks.count == SecurityCheck.Kind.allCases.count
                ? String(localized: "Ochrana Macu je zapnutá.")
                : String(localized: "Zapnutá je všechna ochrana, kterou šlo zkontrolovat.")
        }
        return String(localized: "\(model.problems.count) věcí k řešení.")
    }

    private var unknownSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Programy na pozadí od neznámého vývojáře").font(.system(size: 13, weight: .semibold))
            Text("Nejsou podepsané ověřeným vývojářem. Často je to vlastní skript nebo pomocník jiné aplikace, stejně se ale do Macu usazuje i adware. Co nepoznáváš, vypni. Zapnout to jde znovu ve Spouštění.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
            VStack(spacing: 0) {
                ForEach(Array(model.unknownItems.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Divider() }
                    HStack(spacing: 12) {
                        AppIcon(path: item.appPath, name: item.name, size: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name).font(.system(size: 13, weight: .medium))
                            Text(item.plistPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? item.label)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        if !item.enabled {
                            Text("Vypnuto").font(.caption).foregroundStyle(.secondary)
                        } else {
                            if model.trusted.contains(item.label) {
                                Text("V pořádku").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Button("Je to v pořádku") { model.trust(item) }.buttonStyle(SecondaryButtonStyle())
                                    .help(String(localized: "Program znáš a chceš, aby běžel. MacSweep na něj přestane upozorňovat."))
                            }
                            if item.kind == .agent {
                                Button("Vypnout") { model.switchOff(item) }.buttonStyle(SecondaryButtonStyle())
                                    .help(String(localized: "Program se zastaví a už se nebude spouštět. Zapnout ho jde znovu ve Spouštění."))
                            }
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                }
            }
            .panel(radius: 10)
        }
    }
}

private struct CheckRow: View {
    let check: SecurityCheck

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: check.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(check.ok ? Theme.accent : (check.important ? Theme.danger : Theme.warn))
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(check.title).font(.system(size: 13, weight: .medium))
                Text(check.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if !check.ok, let url = check.settingsURL {
                Button("Otevřít nastavení") { NSWorkspace.shared.open(url) }.buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}
