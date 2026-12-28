import Foundation

/// What MacSweep already knows about the Mac, as plain text for an AI that can't look itself:
/// OpenCode, a custom command, or a chat in the browser. Paths are shortened to ~ and nothing is read
/// from inside files: sizes, names and settings only.
@MainActor
enum AdvisorSummary {
    static func build(monitor: SystemMonitor) async -> String {
        let sweeper = Sweeper.shared
        let security = SecurityModel.shared
        if sweeper.lastScan == nil { await sweeper.scanAndWait() }
        if security.checks.isEmpty { await security.load() }
        let btm = (try? await ProcessRunner.output("/usr/bin/sfltool", ["dumpbtm"])) ?? ""
        let background = StartupModel.btmItems(from: btm, disabled: [])
        let folders = await FolderGrowth.latestSizes()

        var lines: [String] = []
        let os = ProcessInfo.processInfo.operatingSystemVersion
        lines.append("macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
        lines.append("Disk: \(gb(monitor.diskFree)) free of \(gb(monitor.diskTotal))"
            + (monitor.history.perDay.map { $0 < 0 ? ", shrinking \(gb(Int64(-$0))) a day" : "" } ?? "")
            + (monitor.trash > 0 ? ", Trash \(gb(monitor.trash))" : ""))
        if let memory = monitor.memory {
            lines.append("Memory: \(gb(memory.used)) used of \(gb(memory.total)), swap \(gb(memory.swap))")
        }
        if let boot = monitor.bootDate {
            lines.append("Running for \(Int(Date().timeIntervalSince(boot) / 86_400)) days since the last restart")
        }
        lines += section("MacSweep cleanup categories (what its sweep would free)",
                         sweeper.visibleItems.map { "\($0.key): \(gb($0.bytes))" + (sweeper.isSelected($0) ? "" : " (unticked)") })
        lines += section("Biggest folders in the home folder", topFolders(folders))
        lines += section("Apps using the most memory", monitor.topMemory.prefix(8).map { "\($0.name): \(gb(Int64($0.value)))" })
        lines += section("Starts on its own (background items)", background.map { item in
            item.name + (item.enabled ? "" : " (off)") + (item.unknownDeveloper ? " (unknown developer)" : "")
        })
        lines += section("macOS protection", security.checks.map { "\($0.kind.rawValue): \($0.ok ? "on" : "OFF")" })
        return lines.joined(separator: "\n")
    }

    /// Folders one and two levels under home, 1 GB and up, biggest first; a parent is left out when its
    /// biggest child already accounts for most of it.
    static func topFolders(_ sizes: [String: Int64], limit: Int = 20) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return sizes.filter { $0.key != home && $0.value >= 1_000_000_000 }
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map { "\(($0.key as NSString).abbreviatingWithTildeInPath): \(gb($0.value))" }
    }

    private static func section(_ title: String, _ items: [String]) -> [String] {
        items.isEmpty ? [] : ["", title + ":"] + items.map { "- " + $0 }
    }

    private static func gb(_ bytes: Int64) -> String {
        let value = Double(bytes) / 1e9
        return value >= 10 ? "\(Int(value.rounded())) GB" : String(format: "%.1f GB", value)
    }

    /// Asked in the browser: no tags, since there are no MacSweep buttons there.
    static func webPrompt(question: String, summary: String) -> String {
        """
        \(String(localized: "Jsi poradce pro úklid a výkon Macu. Níže jsou data z mého Macu, která posbírala aplikace MacSweep. Doporuč, co bezpečně uvolnit nebo vypnout, seřazené podle přínosu, a u každého bodu napiš riziko. Nic si nevymýšlej: když data nestačí, napiš, co zkontrolovat. Odpovídej česky a stručně."))

        \(String(localized: "Otázka:")) \(question)

        \(summary)
        """
    }
}

extension FolderGrowth {
    /// Folder sizes from the daily measurement, or measured now when there is none yet (takes a while).
    static func latestSizes() async -> [String: Int64] {
        if let saved = load(), Date().timeIntervalSince(saved.date) < 2 * 86_400 { return saved.sizes }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let output = (try? await ProcessRunner.output("/usr/bin/nice", ["-n", "10", "/usr/bin/du", "-k", "-d", "2", home])) ?? ""
        return parse(output)
    }
}
