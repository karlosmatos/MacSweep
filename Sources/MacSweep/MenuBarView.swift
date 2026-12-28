import AppKit
import SwiftUI

struct MenuBarView: View {
    @Environment(SystemMonitor.self) private var monitor
    @Environment(Sweeper.self) private var sweeper
    @Environment(AppState.self) private var state
    @Environment(Advisor.self) private var advisor
    @Environment(FolderGrowth.self) private var growth
    @Environment(\.openWindow) private var openWindow
    @State private var hovered: String?
    @State private var openVital: Vital?
    @State private var expanded: String?
    @State private var confirmTrash = false
    @State private var contentHeight: CGFloat = 0
    @State private var security = SecurityModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            warnings
            FreeBar(free: monitor.diskFree, sweeper: sweeper, hovered: hovered)
            cleanup
            if monitor.trash > 0 { trashRow }
            Divider()
            VitalsGrid(open: $openVital)
            if let openVital { VitalDetail(vital: openVital) }
            Divider()
            footer
        }
        .padding(16)
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { geo in Color.clear.preference(key: HeightKey.self, value: geo.size.height) })
        .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
        .background(TopPinnedWindow(height: contentHeight))
        .frame(maxHeight: .infinity, alignment: .top)
        .onAppear { sweeper.refresh(); security.refresh() }
        .alert("Vysypat Koš?", isPresented: $confirmTrash) {
            Button("Vysypat", role: .destructive) { emptyTrash() }
            Button("Zrušit", role: .cancel) {}
        } message: {
            Text("\(Format.bytes(monitor.trash)) se smaže natrvalo. Tohle nejde vrátit.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(Format.gigabytes(monitor.diskFree))
                        .font(Theme.number(34))
                        .foregroundStyle(monitor.lowDisk ? Theme.warn : .primary)
                        .contentTransition(.numericText(value: Double(monitor.diskFree)))
                    Text("GB volno").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                }
                Text("z \(Format.gigabytes(monitor.diskTotal)) GB na Macintosh HD").font(.caption).foregroundStyle(.secondary)
                if let days = daysLeft, let perDay = monitor.history.perDay {
                    Text("Ubývá \(Format.bytes(Int64(-perDay))) denně, dojde za ~\(days) dní")
                        .font(.caption).foregroundStyle(days < 30 ? Theme.warn : .secondary)
                }
            }
            Spacer()
            moreMenu
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("Otevřít MacSweep") { open(Section.available.first ?? .files) }.keyboardShortcut("o")
            Button("Znovu naskenovat") { sweeper.scan() }.keyboardShortcut("r")
            Divider()
            Toggle("Spouštět po přihlášení", isOn: Binding(get: { LoginItem.enabled }, set: { LoginItem.enabled = $0 }))
            Toggle("Úklid každou neděli v 10:00", isOn: Binding(get: { sweeper.autoEnabled }, set: { sweeper.setAuto($0) }))
            projectFoldersMenu
            Picker("V menu baru ukazovat", selection: Binding(get: { monitor.readout }, set: { monitor.readout = $0 })) {
                Text("Jen ikonu").tag(SystemMonitor.Readout.none)
                Text("Teplotu").tag(SystemMonitor.Readout.temp)
                Text("Teplotu a procesor").tag(SystemMonitor.Readout.tempCPU)
            }
            if sweeper.totalReclaimed > 0, let since = sweeper.since {
                Text("Uvolněno \(Format.bytes(sweeper.totalReclaimed)) od \(since.formatted(.dateTime.day().month(.defaultDigits)))")
            }
            Divider()
            Button("Zkontrolovat aktualizace…") { Updates.check() }
            Button("Ukončit MacSweep") { NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            Image(systemName: "ellipsis").frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Další volby")
    }

    /// Where stale node_modules are looked for. Unticking a folder removes it from the list.
    private var projectFoldersMenu: some View {
        Menu("Složky s projekty") {
            ForEach(sweeper.projectFolders, id: \.self) { path in
                Toggle((path as NSString).abbreviatingWithTildeInPath, isOn: Binding(get: { true }, set: { _ in sweeper.removeProjectFolder(path) }))
            }
            if sweeper.projectFolders.isEmpty { Text("Žádné, nepoužívané node_modules se nehledají") }
            Divider()
            Button("Přidat složku…", action: chooseProjectFolders)
        }
    }

    // MARK: Warnings (only when something is actually wrong)

    @ViewBuilder
    private var warnings: some View {
        if monitor.overheating {
            WarningRow(icon: "thermometer.high", tint: Theme.danger, title: String(localized: "Mac se přehřívá a zpomaluje"),
                       detail: heatDetail, action: monitor.topCPU.first.map { top in (String(localized: "Ukončit \(top.name)"), { monitor.quit(top) }) })
        }
        if let top = growth.grown.first {
            WarningRow(icon: "arrow.up.right", tint: Theme.warn,
                       title: String(localized: "\((top.path as NSString).abbreviatingWithTildeInPath) narostla o \(Format.bytes(top.bytes))"),
                       detail: String(localized: "Za poslední den."),
                       action: (String(localized: "Ukázat"), {
                           NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: top.path)])
                           growth.dismiss()
                       }))
        }
        if !monitor.lowDisk, let days = daysLeft, days < 14 {
            WarningRow(icon: "chart.line.downtrend.xyaxis", tint: Theme.warn, title: String(localized: "Místo dojde asi za \(days) dní"),
                       detail: String(localized: "Při tempu posledních dvou týdnů."), action: diskAction)
        }
        if monitor.lowDisk {
            WarningRow(icon: "externaldrive.badge.exclamationmark", tint: Theme.warn, title: String(localized: "Dochází místo"),
                       detail: String(localized: "Pod 25 GB macOS zpomaluje a nestihne aktualizace."),
                       action: diskAction)
        } else if monitor.cpuAlert, !monitor.overheating, let top = monitor.topCPU.first {
            WarningRow(icon: "cpu", tint: Theme.warn, title: String(localized: "Procesor \(monitor.cpuPercent) % déle než minutu"),
                       detail: String(localized: "Nejvíc bere \(top.name)."), action: (String(localized: "Ukončit"), { monitor.quit(top) }))
        }
        if let problem = security.problems.first {
            WarningRow(icon: "exclamationmark.shield", tint: Theme.warn,
                       title: security.problems.count == 1 ? problem : String(localized: "Zabezpečení: \(security.problems.count) věcí k řešení"),
                       detail: security.problems.count == 1 ? String(localized: "Co s tím, je v sekci Bezpečnost.") : problem,
                       action: (String(localized: "Ukázat"), { open(.security) }))
        }
        if let boot = monitor.bootDate, Date().timeIntervalSince(boot) > 14 * 86_400 {
            WarningRow(icon: "power", tint: Theme.warn, title: String(localized: "Zapnuto \(Int(Date().timeIntervalSince(boot) / 86_400)) dní"),
                       detail: (monitor.memory?.swap ?? 0) > 1_000_000_000
                           ? String(localized: "Swap \(Format.bytes(monitor.memory?.swap ?? 0)). Restart uvolní paměť.")
                           : String(localized: "Restart uvolní paměť a dokončí čekající aktualizace."),
                       action: nil)
        }
    }

    /// The Advisor when Claude Code is installed, otherwise the big files list.
    private var diskAction: (String, () -> Void) {
        Section.advisor.isAvailable
            ? (String(localized: "Rozebrat s Poradcem"), { askAdvisorAboutDisk() })
            : (String(localized: "Velké soubory"), { open(.files) })
    }

    private var daysLeft: Int? { DiskHistory.daysLeft(free: monitor.diskFree, perDay: monitor.history.perDay) }

    private var heatDetail: String {
        var parts: [String] = []
        if let t = monitor.temperature { parts.append("CPU \(Int(t)) °C") }
        if let rpm = monitor.fanRPM, rpm > 0 { parts.append(String(localized: "ventilátor \(rpm.formatted()) ot./min")) }
        if let top = monitor.topCPU.first { parts.append(String(localized: "nejvíc topí \(top.name)")) }
        return parts.joined(separator: ", ").capitalizedFirst + "."
    }

    // MARK: Cleanup

    @ViewBuilder
    private var cleanup: some View {
        switch sweeper.phase {
        case .done(let freed, let trashed):
            ResultRow(icon: "checkmark", tint: Theme.accent,
                      title: freed > 0 ? String(localized: "Uvolněno \(Format.bytes(freed))") : String(localized: "Hotovo"),
                      detail: trashed ? String(localized: "Soubory jsou v Koši. Místo se vrátí po vysypání.") : String(localized: "Další automatický úklid v neděli v 10:00."),
                      actionTitle: String(localized: "OK"), action: sweeper.dismissResult)
        case .failed(let message):
            ResultRow(icon: "exclamationmark.circle", tint: Theme.danger, title: message,
                      detail: String(localized: "Co se nepovedlo, je v logu."), actionTitle: String(localized: "Ukázat log"), action: Sweeper.openLog)
        default:
            if sweeper.items.isEmpty && sweeper.scanning {
                SkeletonList()
            } else if sweeper.visibleItems.isEmpty {
                if Section.analyze.isAvailable {
                    ResultRow(icon: "checkmark", tint: Theme.accent, title: String(localized: "Není co uvolnit"),
                              detail: String(localized: "Víc místa najdeš v Analýze disku nebo mezi nepoužívanými aplikacemi."),
                              actionTitle: String(localized: "Analýza"), action: { open(.analyze) })
                } else {
                    ResultRow(icon: "checkmark", tint: Theme.accent, title: String(localized: "Není co uvolnit"),
                              detail: String(localized: "Víc místa najdeš mezi velkými soubory a duplicitami."),
                              actionTitle: String(localized: "Soubory"), action: { open(.files) })
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(sweeper.visibleItems) { item in
                        ReclaimRow(item: item, selected: sweeper.isSelected(item), disabled: sweeper.phase == .running,
                                   expanded: item.expandable ? expanded == item.key : nil) {
                            sweeper.toggle(item)
                        } expand: {
                            withAnimation(.snappy(duration: 0.25)) { expanded = expanded == item.key ? nil : item.key }
                        }
                        .onHover { hovered = $0 ? item.key : (hovered == item.key ? nil : hovered) }
                        if expanded == item.key {
                            DetailList(key: item.key, disabled: sweeper.phase == .running || !sweeper.isSelected(item))
                        }
                    }
                }
                .padding(.horizontal, -6)
                sweepButton
            }
        }
    }

    private var sweepButton: some View {
        Button(action: sweeper.sweep) {
            HStack(spacing: 8) {
                if sweeper.phase == .running {
                    ProgressView().controlSize(.small)
                    Text("Uklízím…")
                } else if sweeper.reclaimable > 0 {
                    Text("Uvolnit \(Format.bytes(sweeper.reclaimable))").contentTransition(.numericText())
                } else {
                    Text("Vyber, co uvolnit")
                }
            }
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(sweeper.phase == .running || sweeper.reclaimable == 0)
        .keyboardShortcut(.defaultAction)
    }

    private var trashRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "trash").foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text("Koš \(Format.bytes(monitor.trash))").font(.system(size: 13, weight: .medium))
                Text("Místo se vrátí až po vysypání").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Vysypat…") { confirmTrash = true }.buttonStyle(SecondaryButtonStyle())
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .panel(radius: 10)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 2) {
            // Security has its own warning row when something is off; six links would not fit.
            ForEach(Section.available.filter { $0 != .security }) { section in
                FooterLink(title: section.title) { open(section) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, -8)
    }

    // MARK: Actions

    private func open(_ section: Section) {
        state.section = section
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func chooseProjectFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.message = String(localized: "Vyber složky, ve kterých máš projekty. MacSweep v nich hledá nepoužívané node_modules.")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        sweeper.addProjectFolders(panel.urls)
    }

    private func askAdvisorAboutDisk() {
        open(.advisor)
        advisor.send("Na disku zbývá jen \(Format.gigabytes(monitor.diskFree)) GB. Najdi, co zabírá nejvíc místa, a navrhni bezpečný úklid.",
                     display: String(localized: "Proč mi dochází místo na disku?"))
    }

    private func emptyTrash() {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        let items = (try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? []
        var failed = false
        for item in items where (try? FileManager.default.removeItem(at: item)) == nil { failed = true }
        if failed || items.isEmpty {
            // No direct access to ~/.Trash: let Finder do it.
            _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/osascript"), arguments: ["-e", "tell application \"Finder\" to empty trash"])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { monitor.refreshTrash() }
    }
}

// MARK: - Free-space bar

/// Free space now (neutral) plus one segment per cleanup category. Unticked categories are outlined;
/// cleaned ones turn neutral, so the bar grows as the sweep runs.
struct FreeBar: View {
    let free: Int64
    let sweeper: Sweeper
    let hovered: String?

    private static let shades: [Double] = [1, 0.72, 0.5, 0.36, 0.28, 0.22, 0.18, 0.15]

    private var cleanedKeys: Set<String> {
        guard sweeper.phase == .running, let current = sweeper.current,
              let index = sweeper.selectedItems.firstIndex(where: { $0.key == current }) else { return [] }
        return Set(sweeper.selectedItems.prefix(index).map(\.key))
    }

    var body: some View {
        let items = sweeper.visibleItems
        let cleaned = cleanedKeys
        let cleanedBytes = items.filter { cleaned.contains($0.key) }.reduce(0) { $0 + $1.bytes }
        let scale = Double(max(free + sweeper.maxReclaimable, 1))

        VStack(alignment: .leading, spacing: 7) {
            GeometryReader { geo in
                let width = geo.size.width - CGFloat(items.count) * 2
                HStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 3).fill(Theme.neutral)
                        .frame(width: max(width * CGFloat(Double(free + cleanedBytes) / scale), 4))
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if !cleaned.contains(item.key) {
                            segment(item, shade: Self.shades[min(index, Self.shades.count - 1)])
                                .frame(width: max(width * CGFloat(Double(item.bytes) / scale), 4))
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 10)
            .animation(.spring(duration: 0.45, bounce: 0), value: sweeper.skipped)
            .animation(.spring(duration: 0.45, bounce: 0), value: cleaned)
            caption
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func segment(_ item: Sweeper.Item, shade: Double) -> some View {
        let shape = RoundedRectangle(cornerRadius: 3)
        Group {
            if sweeper.isSelected(item) {
                shape.fill(Theme.accent.opacity(hovered == item.key ? 1 : shade))
            } else {
                shape.strokeBorder(Color.secondary, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
        }
        .overlay { if hovered == item.key { shape.strokeBorder(Color.primary, lineWidth: 1.5) } }
    }

    @ViewBuilder
    private var caption: some View {
        HStack {
            if sweeper.phase == .running, let key = sweeper.current, let item = sweeper.items.first(where: { $0.key == key }) {
                let index = (sweeper.selectedItems.firstIndex(of: item) ?? 0) + 1
                Text("Čistím \(item.progressName) (\(index) z \(sweeper.selectedItems.count))")
                    .foregroundStyle(.secondary)
            } else if sweeper.reclaimable > 0 {
                Text("Po úklidu \(Format.gigabytes(free + sweeper.reclaimable)) GB volno").foregroundStyle(.secondary)
                Spacer()
                Text("+\(Format.bytes(sweeper.reclaimable))").fontWeight(.semibold).foregroundStyle(Theme.accent)
            } else if sweeper.scanning {
                Text("Zjišťuji, co jde uvolnit…").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .monospacedDigit()
    }
}

// MARK: - Rows

struct ReclaimRow: View {
    let item: Sweeper.Item
    let selected: Bool
    let disabled: Bool
    /// nil when the category has nothing to list.
    let expanded: Bool?
    let toggle: () -> Void
    let expand: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: toggle) {
                HStack(spacing: 10) {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 14))
                        .foregroundStyle(selected ? Theme.accent : .secondary)
                    Image(systemName: item.icon).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title).font(.system(size: 13, weight: .medium))
                        Text(item.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(Format.bytes(item.bytes)).font(Theme.number(13, weight: .medium))
                }
                .opacity(selected ? 1 : 0.55)
            }
            .buttonStyle(PressableStyle())
            .disabled(disabled)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if let expanded {
                Button(action: expand) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 20, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .accessibilityLabel(expanded ? String(localized: "Skrýt položky") : String(localized: "Ukázat položky"))
            } else {
                Color.clear.frame(width: 20, height: 28)
            }
        }
        .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 7)
        .background(hovered ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovered = $0 }
    }
}

/// The biggest items of an expanded category, each of which can be unticked.
struct DetailList: View {
    let key: String
    let disabled: Bool
    @Environment(Sweeper.self) private var sweeper
    private static let limit = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let all = sweeper.details[key] {
                let details = all.filter { $0.bytes > 0 }
                ForEach(details.prefix(Self.limit)) { detail in
                    DetailRow(detail: detail, selected: !sweeper.isExcluded(detail), disabled: disabled) {
                        sweeper.toggleExcluded(detail)
                    }
                }
                if details.count > Self.limit {
                    let rest = details.dropFirst(Self.limit)
                    Text("a dalších \(rest.count) (\(Format.bytes(rest.reduce(0) { $0 + $1.bytes })))")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, 34).padding(.vertical, 4)
                }
            } else {
                ProgressView().controlSize(.small).padding(.leading, 34).padding(.vertical, 6)
            }
        }
        .padding(.bottom, 4)
        .task(id: sweeper.details[key] == nil) {
            if sweeper.details[key] == nil { await sweeper.loadDetails(key) }
        }
    }
}

struct DetailRow: View {
    let detail: Sweeper.Detail
    let selected: Bool
    let disabled: Bool
    let toggle: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12))
                    .foregroundStyle(selected ? Theme.accent : .secondary)
                Text(shortPath)
                    .font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Text(Format.bytes(detail.bytes)).font(Theme.number(11, weight: .regular)).foregroundStyle(.secondary)
            }
            .padding(.leading, 34).padding(.trailing, 34).padding(.vertical, 4)
            .background(hovered ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(selected ? 1 : 0.55)
        }
        .buttonStyle(PressableStyle())
        .disabled(disabled)
        .onHover { hovered = $0 }
        .help((detail.path as NSString).abbreviatingWithTildeInPath)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Last two parts, which tell items apart ("Slack/Cache", "my-app/node_modules"); the full path is the tooltip.
    private var shortPath: String {
        URL(fileURLWithPath: detail.path).pathComponents.suffix(2).joined(separator: "/")
    }
}

struct WarningRow: View {
    let icon: String
    let tint: Color
    let title: String
    let detail: String
    let action: (String, () -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 18).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if let action { Button(action.0, action: action.1).buttonStyle(SecondaryButtonStyle()) }
        }
        .padding(10)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.6)))
    }
}

struct ResultRow: View {
    let icon: String
    let tint: Color
    let title: String
    let detail: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 18).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button(actionTitle, action: action).buttonStyle(PressableStyle()).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Placeholder shown only on the very first scan; later scans keep the previous result on screen.
struct SkeletonList: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach([0.46, 0.62, 0.38], id: \.self) { width in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 3).fill(Theme.fill).frame(width: 14, height: 14)
                    GeometryReader { geo in
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: 3).fill(Theme.fill).frame(width: geo.size.width * width, height: 9)
                            RoundedRectangle(cornerRadius: 3).fill(Theme.fill).frame(width: geo.size.width * (width + 0.2), height: 7)
                        }
                    }
                    .frame(height: 22)
                    RoundedRectangle(cornerRadius: 3).fill(Theme.fill).frame(width: 40, height: 9)
                }
            }
        }
        .padding(.horizontal, 4)
        .accessibilityLabel("Hledám, co jde uvolnit")
    }
}

struct FooterLink: View {
    let title: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12)).lineLimit(1).fixedSize()
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(hovered ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .foregroundStyle(hovered ? .primary : .secondary)
        .onHover { hovered = $0 }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
