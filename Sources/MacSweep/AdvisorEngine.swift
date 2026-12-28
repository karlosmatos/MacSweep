import Foundation

/// An AI tool the Advisor can ask. Each one runs so that it can only read the Mac:
/// Claude Code through a list of allowed tools, Codex in its read-only sandbox, Gemini CLI under a policy
/// that allows a few read commands (everything else needs approval, which headless mode denies).
/// OpenCode and a custom command get MacSweep's summary instead of running anything themselves.
enum AdvisorEngine: String, CaseIterable, Identifiable {
    case claude, codex, gemini, opencode, custom

    var id: String { rawValue }

    var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .gemini: "Gemini CLI"
        case .opencode: "OpenCode"
        case .custom: String(localized: "Vlastní příkaz")
        }
    }

    /// Runs read-only commands on its own; the others answer from MacSweep's summary.
    var explores: Bool { self == .claude || self == .codex || self == .gemini }

    /// Shell commands the exploring engines may run. Nothing here writes.
    static let readCommands = [
        "du", "ls", "df", "mo status", "mo analyze", "mo clean --dry-run", "mo purge --dry-run",
        "mo installer --dry-run", "mo slim --dry-run", "mo uninstall --list", "mo uninstall --dry-run",
        "docker system df", "brew list", "sfltool dumpbtm",
    ]

    private static let home = FileManager.default.homeDirectoryForCurrentUser.path
    /// Where installers put these CLIs: the official installers, Homebrew, Bun and npm.
    private static let binDirectories = [
        home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", home + "/.bun/bin",
        home + "/.npm-global/bin", home + "/.opencode/bin",
    ]

    var executable: String? {
        switch self {
        case .custom: Self.customCommand.isEmpty ? nil : "/bin/zsh"
        default: Shell.firstExecutable(Self.binDirectories.map { $0 + "/" + rawValue })
        }
    }

    /// A command that reads the question on stdin and prints the answer, e.g. `ollama run llama3.2` or `llm`.
    static var customCommand: String {
        get { UserDefaults.standard.string(forKey: "advisorCustomCommand") ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "advisorCustomCommand") }
    }

    static var installed: [AdvisorEngine] { allCases.filter { $0.executable != nil } }

    /// The user's pick while it is installed, otherwise the first installed one.
    static var selected: AdvisorEngine? {
        get {
            let installed = installed
            let saved = UserDefaults.standard.string(forKey: "advisorEngine").flatMap(AdvisorEngine.init(rawValue:))
            return saved.flatMap { installed.contains($0) ? $0 : nil } ?? installed.first
        }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: "advisorEngine") }
    }

    // MARK: Running

    struct Invocation: Equatable {
        var executable: String
        var arguments: [String]
        var stdin: String?
        var directory: URL?
        /// Codex writes its final message here.
        var replyFile: URL?
    }

    /// The command for one question. `workDirectory` is MacSweep's own folder for the engines' files.
    func invocation(executable: String, system: String, prompt: String, session: String?, workDirectory: URL) -> Invocation {
        let combined = system + "\n\n" + prompt
        switch self {
        case .claude:
            // --strict-mcp-config without --mcp-config skips the user's MCP servers: faster and cheaper.
            var args = ["-p", "--output-format", "json", "--strict-mcp-config", "--append-system-prompt", system]
            if let session { args += ["--resume", session] }
            args += ["--allowedTools"] + Self.claudeTools
            return Invocation(executable: executable, arguments: args, stdin: prompt)
        // The prompt goes on stdin wherever the tool reads it there: arguments are visible in `ps`.
        case .codex:
            // The user's config.toml is skipped: its MCP servers would run outside the sandbox.
            let reply = workDirectory.appendingPathComponent("codex-reply.txt")
            return Invocation(executable: executable, arguments: [
                "exec", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral", "--ignore-user-config",
                "--ignore-rules", "--color", "never", "-o", reply.path, "-",
            ], stdin: combined, directory: URL(fileURLWithPath: Self.home), replyFile: reply)
        case .gemini:
            // Runs in an empty folder of MacSweep's, trusted so Gemini loads its own settings and .env.
            return Invocation(executable: executable, arguments: [
                // -p is appended to stdin, so it only points there.
                "-p", "Odpověz na zadání výše.", "-o", "json", "--skip-trust", "--approval-mode", "default",
                "--policy", workDirectory.appendingPathComponent("gemini-policy.toml").path,
                "--allowed-mcp-server-names", "macsweep-none", "-e", "none",
            ], stdin: combined, directory: workDirectory.appendingPathComponent("gemini"))
        case .opencode:
            // The folder's opencode.json denies every tool: OpenCode answers from the summary in the prompt.
            // Reading the prompt from stdin isn't documented for `opencode run`, so it stays an argument.
            return Invocation(executable: executable, arguments: ["run", combined], directory: workDirectory.appendingPathComponent("opencode"))
        case .custom:
            return Invocation(executable: executable, arguments: ["-lc", Self.customCommand], stdin: combined)
        }
    }

    private static let claudeTools = ["Read", "Glob", "Grep"] + readCommands.map { "Bash(\($0):*)" }

    /// Writes the files the invocations point to. Throws rather than run an engine without its restrictions.
    static func prepare(_ workDirectory: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: workDirectory.appendingPathComponent("gemini"), withIntermediateDirectories: true)
        try files.createDirectory(at: workDirectory.appendingPathComponent("opencode"), withIntermediateDirectories: true)
        try geminiPolicy.write(to: workDirectory.appendingPathComponent("gemini-policy.toml"), atomically: true, encoding: .utf8)
        try openCodeConfig.write(to: workDirectory.appendingPathComponent("opencode/opencode.json"), atomically: true, encoding: .utf8)
    }

    /// OpenCode before 2.0 reads permissions from another key and ignores this one, which would leave
    /// its shell and edit tools allowed; so it only runs from 2.0 on.
    static let openCodeMinimumMajor = 2

    /// Major version from `--version` output such as "2.5.1" or "opencode 2.5.1".
    static func majorVersion(_ output: String) -> Int? {
        guard let match = output.firstMatch(of: #/(\d+)\.\d+/#) else { return nil }
        return Int(match.1)
    }

    /// Runs `--version`, giving up after 10 seconds (OpenCode 1.0 can hang on it).
    static func installedMajorVersion(_ executable: String) async -> Int? {
        let runner = ProcessRunner(executable, ["--version"])
        let timeout = Task { try? await Task.sleep(for: .seconds(10)); runner.cancel() }
        defer { timeout.cancel() }
        guard let result = try? await runner.run(), result.status == 0 else { return nil }
        return majorVersion(result.output)
    }

    /// Gemini matches each part of a chained command, and redirection or substitution needs approval,
    /// so `du -sh ~ > file` and `ls; rm x` are denied.
    static var geminiPolicy: String {
        let prefixes = readCommands.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        [[rule]]
        toolName = "run_shell_command"
        commandPrefix = [\(prefixes)]
        decision = "allow"
        priority = 100
        """
    }

    static let openCodeConfig = """
    {
      "$schema": "https://opencode.ai/config.json",
      "permissions": [{ "action": "*", "resource": "*", "effect": "deny" }]
    }
    """

    // MARK: Replies

    struct Reply: Equatable {
        var text: String
        var session: String?
    }

    /// The answer from the tool's output. nil when it gave none; the caller then shows the raw output.
    func reply(output: String, status: Int32, replyFile: String?) -> Reply? {
        switch self {
        case .claude:
            struct Result: Decodable { let result: String?; let sessionId: String? }
            guard let json = Self.jsonObject(in: output),
                  let result = try? snakeDecoder.decode(Result.self, from: Data(json.utf8)) else { return nil }
            return Reply(text: result.result ?? "", session: result.sessionId)
        case .codex:
            let text = replyFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : Reply(text: text)
        case .gemini:
            struct Result: Decodable {
                struct Failure: Decodable { let message: String }
                let response: String?
                let error: Failure?
            }
            guard let json = Self.jsonObject(in: output),
                  let result = try? JSONDecoder().decode(Result.self, from: Data(json.utf8)) else { return nil }
            if let response = result.response, !response.isEmpty { return Reply(text: response) }
            return result.error.map { Reply(text: $0.message) }
        case .opencode, .custom:
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return status == 0 && !text.isEmpty ? Reply(text: text) : nil
        }
    }

    /// The JSON object in output that may also carry log lines before or after it.
    static func jsonObject(in output: String) -> String? {
        let lines = output.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix("{") }),
              let end = lines.lastIndex(where: { $0.hasPrefix("}") || ($0.hasPrefix("{") && $0.hasSuffix("}")) }),
              start <= end else { return nil }
        return lines[start...end].joined(separator: "\n")
    }
}
