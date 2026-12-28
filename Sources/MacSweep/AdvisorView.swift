import AppKit
import SwiftUI

/// Read-only AI session that inspects the Mac and recommends cleanup, through whichever CLI is installed
/// (see AdvisorEngine). Each recommendation ends with a tag that becomes a button into the right MacSweep section.
@MainActor
@Observable
final class Advisor {
    struct Message: Identifiable {
        let id = UUID()
        let fromUser: Bool
        let text: String
        var seconds: Int?
    }

    var messages: [Message] = []
    var busy = false
    var startedAt: Date?
    /// Which tool answers; switching starts a new conversation.
    var engine: AdvisorEngine? = AdvisorEngine.selected {
        didSet { AdvisorEngine.selected = engine; if oldValue != engine { reset() } }
    }
    private var sessionID: String?
    private var runner: ProcessRunner?

    private static let workDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MacSweep/advisor")

    /// The amount the AI writes for performance advice instead of a size, in the UI language.
    static let performanceTag = String(localized: "výkon")

    private static func systemPrompt(explores: Bool) -> String {
        let access = explores
            ? "Smíš jen číst. Příkazy spouštěj jen tyto: \(AdvisorEngine.readCommands.joined(separator: ", ")); soubory jen čti."
            : "Na Mac nevidíš a nic nespouštěj. Vycházej z dat, která posbíral MacSweep a jsou pod otázkou."
        return """
        Jsi poradce pro úklid a výkon macOS uvnitř aplikace MacSweep. \(String(localized: "Odpovídej česky a stručně, bez tabulek a nadpisů."))
        \(access)
        Nikdy nic nemaž ani neměň. Najdi největší a nejbezpečnější úspory místa a vysvětli rizika. U výkonu komentuj RAM, swap, CPU, procesy a spouštěné položky.
        Formát: jedna úvodní věta, pak každé doporučení na samostatném řádku ve tvaru
        "- <velikost nebo '\(performanceTag)'> | <co a proč, max 2 krátké věty> [[cil]]"
        kde cil je jedno z: uklid (cache a staré soubory, tlačítko Uvolnit v menu baru), analyza (konkrétní složky),
        aplikace (odinstalace), spousteni (položky po startu a na pozadí). Seřaď podle uvolněného místa.
        Na konec můžeš přidat jednu větu o tom, co jsi nemohl zkontrolovat.
        """
    }

    func runFullAudit(monitor: SystemMonitor) {
        let prompt = engine?.explores == false
            ? "Udělej kompletní audit mého Macu z dat od MacSweep: disk, aplikace, které nepoužívám, a co se spouští po startu."
            : "Udělej kompletní audit mého Macu: disk (mo analyze --json, mo clean --dry-run, mo purge --dry-run), aplikace, které nepoužívám, a co se spouští po startu (ls ~/Library/LaunchAgents /Library/LaunchAgents /Library/LaunchDaemons)."
        send(prompt, display: String(localized: "Projdi celý Mac."), monitor: monitor)
    }

    func send(_ prompt: String, display: String? = nil, monitor: SystemMonitor) {
        guard let engine, let executable = engine.executable else {
            messages.append(Message(fromUser: false, text: String(localized: "Není nainstalovaný žádný AI nástroj. Zeptej se v ChatGPT nebo jiném chatu tlačítkem níže.")))
            return
        }
        guard !busy else { return }
        messages.append(Message(fromUser: true, text: display ?? prompt))
        busy = true
        startedAt = Date()
        Task {
            let reply = await ask(engine, executable: executable, prompt: prompt, monitor: monitor)
            let seconds = startedAt.map { Int(Date().timeIntervalSince($0)) }
            messages.append(Message(fromUser: false, text: reply, seconds: seconds))
            busy = false
            startedAt = nil
        }
    }

    private func ask(_ engine: AdvisorEngine, executable: String, prompt: String, monitor: SystemMonitor) async -> String {
        do {
            try AdvisorEngine.prepare(Self.workDirectory)
        } catch {
            return String(localized: "\(engine.name) nejde spustit: \(error.localizedDescription)")
        }
        if engine == .opencode {
            let major = await AdvisorEngine.installedMajorVersion(executable)
            guard let major, major >= AdvisorEngine.openCodeMinimumMajor else {
                return String(localized: "OpenCode je potřeba ve verzi 2 nebo novější, starší by nedodržel zákaz spouštět příkazy. Aktualizuj ho (brew upgrade opencode) nebo vyber jiný nástroj.")
            }
        }
        // Claude keeps the conversation itself; the others get it back with each question, plus the summary.
        var fullPrompt = prompt
        if engine != .claude {
            let summary = await AdvisorSummary.build(monitor: monitor)
            fullPrompt = transcript() + prompt + "\n\nData z MacSweep:\n" + summary
        }
        let call = engine.invocation(executable: executable, system: Self.systemPrompt(explores: engine.explores),
                                     prompt: fullPrompt, session: sessionID, workDirectory: Self.workDirectory)
        if let file = call.replyFile { try? FileManager.default.removeItem(at: file) }
        let runner = ProcessRunner(call.executable, call.arguments, cwd: call.directory)
        self.runner = runner
        do {
            let (output, status) = try await runner.run(stdin: call.stdin)
            let replyText = call.replyFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            if let reply = engine.reply(output: output, status: status, replyFile: replyText) {
                if let session = reply.session { sessionID = session }
                return reply.text.isEmpty ? String(localized: "(prázdná odpověď)") : reply.text
            }
            return status == 15 ? String(localized: "Zastaveno.") : String(localized: "Neočekávaná odpověď (kód \(status)):\n\(output)")
        } catch {
            return String(localized: "\(engine.name) nejde spustit: \(error.localizedDescription)")
        }
    }

    /// Earlier questions and answers of this conversation, last six messages, for engines without sessions.
    private func transcript() -> String {
        let earlier = messages.dropLast().suffix(6)
        guard !earlier.isEmpty else { return "" }
        return "Předchozí konverzace:\n" + earlier.map { ($0.fromUser ? "Uživatel: " : "Poradce: ") + $0.text }.joined(separator: "\n") + "\n\nNová otázka: "
    }

    func cancel() { runner?.cancel() }

    func reset() {
        messages = []
        sessionID = nil
    }
}

/// Chats in the browser, for people without an AI tool in the terminal.
enum WebChat: String, CaseIterable, Identifiable {
    case chatgpt, gemini, claude
    var id: String { rawValue }
    var name: String {
        switch self {
        case .chatgpt: "ChatGPT"
        case .gemini: "Gemini"
        case .claude: "Claude"
        }
    }
    var url: URL {
        switch self {
        case .chatgpt: URL(string: "https://chatgpt.com/")!
        case .gemini: URL(string: "https://gemini.google.com/app")!
        case .claude: URL(string: "https://claude.ai/new")!
        }
    }
}

struct AdvisorView: View {
    @Environment(Advisor.self) private var advisor
    @Environment(AppState.self) private var state
    @Environment(SystemMonitor.self) private var monitor
    @State private var input = ""
    @State private var webQuestion: WebQuestion?
    @State private var editingCommand = false

    struct WebQuestion: Identifiable {
        let id = UUID()
        let text: String
    }

    private let suggestions = [
        String(localized: "Co zabírá místo v ~/Library?"),
        String(localized: "Proč je Mac pomalý?"),
        String(localized: "Které aplikace skoro nepoužívám?"),
    ]

    private static let auditQuestion = String(localized: "Projdi celý Mac a poraď, co bezpečně uvolnit nebo vypnout.")

    var body: some View {
        VStack(spacing: 0) {
            if advisor.messages.isEmpty { emptyState } else { conversation }
            composer
        }
        .sheet(item: $webQuestion) { question in
            WebAskSheet(question: question.text)
        }
        .sheet(isPresented: $editingCommand) {
            CustomCommandSheet { advisor.engine = .custom }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Zeptej se na svůj Mac").font(.system(size: 22, weight: .semibold))
            if let engine = advisor.engine {
                Text(engine.explores
                     ? String(localized: "\(engine.name) projde disk, aplikace a procesy. Jen čte, nic nemaže. Každé doporučení má tlačítko, které otevře správné místo v MacSweep.")
                     : String(localized: "\(engine.name) dostane souhrn, který posbírá MacSweep, a poradí z něj. Nic na Macu nespouští."))
                    .foregroundStyle(.secondary).frame(maxWidth: 480, alignment: .leading)
                enginePicker
                HStack(spacing: 12) {
                    Button("Projít celý Mac") { advisor.runFullAudit(monitor: monitor) }
                        .buttonStyle(PrimaryButtonStyle()).fixedSize()
                    Text("Trvá 1 až 3 minuty.").font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    ForEach(suggestions, id: \.self) { text in
                        Button(text) { advisor.send(text, monitor: monitor) }.buttonStyle(SecondaryButtonStyle())
                    }
                }
                .padding(.top, 4)
                webButtons(primary: false).padding(.top, 10)
            } else {
                Text("MacSweep posbírá souhrn o disku, aplikacích a spouštěných položkách, zkopíruje ho a otevře chat v prohlížeči. Stačí ho tam vložit.")
                    .foregroundStyle(.secondary).frame(maxWidth: 480, alignment: .leading)
                webButtons(primary: true)
                Button("Používám AI v Terminálu…") { editingCommand = true }
                    .buttonStyle(PressableStyle()).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 56)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    /// Installed tools, plus a command of the user's own.
    private var enginePicker: some View {
        Menu {
            ForEach(AdvisorEngine.installed.filter { $0 != .custom }) { engine in
                Button(engine.name) { advisor.engine = engine }
            }
            Divider()
            Button(AdvisorEngine.customCommand.isEmpty ? String(localized: "Vlastní příkaz…") : String(localized: "Vlastní příkaz: \(AdvisorEngine.customCommand)")) {
                if AdvisorEngine.customCommand.isEmpty { editingCommand = true } else { advisor.engine = .custom }
            }
            if !AdvisorEngine.customCommand.isEmpty {
                Button("Změnit vlastní příkaz…") { editingCommand = true }
            }
        } label: {
            Text("Odpovídá: \(advisor.engine?.name ?? "")")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.callout)
    }

    @ViewBuilder
    private func webButtons(primary: Bool) -> some View {
        HStack(spacing: 8) {
            if primary {
                Button("Zeptat se v ChatGPT") { webQuestion = WebQuestion(text: Self.auditQuestion) }
                    .buttonStyle(PrimaryButtonStyle()).fixedSize()
            } else {
                Button("Zeptat se v ChatGPT…") { webQuestion = WebQuestion(text: Self.auditQuestion) }
                    .buttonStyle(SecondaryButtonStyle())
            }
            Text("Nebo v Gemini a Claude, vybereš v dalším kroku.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(advisor.messages) { message in
                        MessageView(message: message) { state.section = $0 }.id(message.id)
                    }
                    if advisor.busy {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                Text(busyText).foregroundStyle(.secondary)
                                Button("Zastavit") { advisor.cancel() }.buttonStyle(SecondaryButtonStyle())
                            }
                            .font(.callout)
                        }
                        .id("busy")
                    }
                }
                .padding(.horizontal, 40).padding(.vertical, 24)
            }
            .onChange(of: advisor.messages.count) {
                if let last = advisor.messages.last { withAnimation { proxy.scrollTo(last.id, anchor: .top) } }
            }
        }
    }

    private var busyText: String {
        let name = advisor.engine?.name ?? ""
        let elapsed = Format.duration(since: advisor.startedAt)
        return advisor.engine?.explores == true
            ? String(localized: "\(name) čte Mac… \(elapsed)")
            : String(localized: "\(name) přemýšlí… \(elapsed)")
    }

    private var composer: some View {
        HStack(spacing: 8) {
            TextField("Zeptej se na cokoli o svém Macu", text: $input, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .onSubmit(submit)
            IconButton(icon: "safari", help: String(localized: "Zeptat se v prohlížeči")) {
                let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
                webQuestion = WebQuestion(text: text.isEmpty ? Self.auditQuestion : text)
            }
            if !advisor.messages.isEmpty {
                IconButton(icon: "arrow.counterclockwise", help: String(localized: "Nová konverzace")) { advisor.reset() }
                    .disabled(advisor.busy)
            }
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 28, height: 28)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .foregroundStyle(.white)
            }
            .buttonStyle(PressableStyle())
            .disabled(input.isEmpty || advisor.busy)
            .opacity(input.isEmpty || advisor.busy ? 0.4 : 1)
            .accessibilityLabel("Odeslat")
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
        .panel(radius: 12)
        .padding(.horizontal, 40).padding(.bottom, 22)
    }

    private func submit() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !advisor.busy else { return }
        input = ""
        if advisor.engine == nil { webQuestion = WebQuestion(text: text) } else { advisor.send(text, monitor: monitor) }
    }
}

/// Renders a reply: plain lines as text, "- size | text [[target]]" lines as actionable rows.
private struct MessageView: View {
    let message: Advisor.Message
    let navigate: (Section) -> Void
    @Environment(Sweeper.self) private var sweeper
    @State private var confirmSweep = false

    var body: some View {
        content.alert("Uvolnit \(Format.bytes(sweeper.reclaimable))?", isPresented: $confirmSweep) {
            Button("Uvolnit") { sweeper.sweep() }
            Button("Zrušit", role: .cancel) {}
        } message: {
            Text(sweeper.selectedItems.map(\.title).joined(separator: ", ") + ". " + String(localized: "Stejné jako tlačítko v menu baru."))
        }
    }

    @ViewBuilder
    private var content: some View {
        if message.fromUser {
            HStack {
                Spacer(minLength: 120)
                Text(message.text)
                    .padding(.horizontal, 13).padding(.vertical, 9)
                    .background(Theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    if let rec = Recommendation(line) {
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            Text(rec.amount).fontWeight(.semibold).frame(width: 72, alignment: .trailing)
                                .foregroundStyle(rec.amount == Advisor.performanceTag ? .secondary : .primary)
                            Text(markdown(rec.text)).frame(maxWidth: .infinity, alignment: .leading)
                            if let target = rec.target {
                                Button(target.title) { go(target) }.buttonStyle(SecondaryButtonStyle())
                            }
                        }
                        .padding(.vertical, 10)
                        .overlay(alignment: .top) { Divider() }
                    } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text(markdown(line)).padding(.vertical, 4).foregroundStyle(lines.first == line ? .primary : .secondary)
                    }
                }
                if let seconds = message.seconds {
                    Text("Odpověď za \(seconds / 60) min \(seconds % 60) s").font(.caption).foregroundStyle(.tertiary).padding(.top, 8)
                }
            }
            .font(.system(size: 13))
            .lineSpacing(2)
            .textSelection(.enabled)
            .frame(maxWidth: 720, alignment: .leading)
        }
    }

    private var lines: [String] { message.text.components(separatedBy: "\n") }

    /// Bold and code only. Links are stripped: replies are built from files Claude read, and a planted
    /// link could carry data out of the Mac when clicked.
    private func markdown(_ text: String) -> AttributedString {
        var result = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        for run in result.runs where run.link != nil { result[run.range].link = nil }
        return result
    }

    private func go(_ target: Recommendation.Target) {
        switch target {
        case .sweep: confirmSweep = true
        case .analyze: navigate(.analyze)
        case .apps: navigate(.apps)
        case .startup: navigate(.startup)
        }
    }
}

private struct Recommendation {
    enum Target {
        case sweep, analyze, apps, startup
        var title: String {
            switch self {
            case .sweep: String(localized: "Uvolnit")
            case .analyze: String(localized: "Otevřít Analýzu")
            case .apps: String(localized: "Otevřít Aplikace")
            case .startup: String(localized: "Otevřít Spouštění")
            }
        }
    }

    let amount: String
    let text: String
    let target: Target?

    init?(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("- "), let bar = trimmed.firstIndex(of: "|") else { return nil }
        amount = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<bar].trimmingCharacters(in: .whitespaces)
        var body = String(trimmed[trimmed.index(after: bar)...]).trimmingCharacters(in: .whitespaces)
        var target: Target?
        if let open = body.range(of: "[["), let close = body.range(of: "]]"), open.upperBound <= close.lowerBound {
            switch body[open.upperBound..<close.lowerBound] {
            case "uklid": target = .sweep
            case "analyza": target = .analyze
            case "aplikace": target = .apps
            case "spousteni": target = .startup
            default: break
            }
            body.removeSubrange(open.lowerBound..<close.upperBound)
        }
        text = body.trimmingCharacters(in: .whitespaces)
        self.target = target
    }
}

/// Shows what will be pasted into the chat, then copies it and opens the chat in the browser.
private struct WebAskSheet: View {
    let question: String
    @Environment(SystemMonitor.self) private var monitor
    @Environment(\.dismiss) private var dismiss
    @State private var summary: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Zeptat se v prohlížeči").font(.system(size: 17, weight: .semibold))
            Text("Tohle se zkopíruje. V chatu to vlož (⌘V) a odešli. Jsou tam jen velikosti, názvy složek a nastavení, žádný obsah souborů.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(prompt ?? String(localized: "Sbírám data o Macu…"))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: 280)
            .panel(radius: 8)
            HStack(spacing: 8) {
                Button("Zrušit") { dismiss() }.buttonStyle(SecondaryButtonStyle()).keyboardShortcut(.cancelAction)
                Spacer()
                ForEach(WebChat.allCases) { chat in
                    Button(String(localized: "Zkopírovat a otevřít \(chat.name)")) { open(chat) }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(prompt == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 640)
        .task { summary = await AdvisorSummary.build(monitor: monitor) }
    }

    private var prompt: String? { summary.map { AdvisorSummary.webPrompt(question: question, summary: $0) } }

    private func open(_ chat: WebChat) {
        guard let prompt else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        NSWorkspace.shared.open(chat.url)
        dismiss()
    }
}

/// A command that reads the question on stdin and prints the answer.
private struct CustomCommandSheet: View {
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var command = AdvisorEngine.customCommand

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Vlastní příkaz").font(.system(size: 17, weight: .semibold))
            Text("Příkaz, který přečte otázku ze vstupu a vypíše odpověď, třeba ollama run llama3.2 nebo llm. Dostane souhrn od MacSweep a spustí se ve tvém shellu, takže smí to, co mu dovolíš.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("ollama run llama3.2", text: $command)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
            HStack {
                Spacer()
                Button("Zrušit") { dismiss() }.buttonStyle(SecondaryButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Uložit") {
                    AdvisorEngine.customCommand = command
                    if !AdvisorEngine.customCommand.isEmpty { saved() }
                    dismiss()
                }
                .buttonStyle(SecondaryButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
