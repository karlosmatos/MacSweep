import Foundation
import Testing
@testable import MacSweep

struct AdvisorEngineTests {
    private let work = URL(fileURLWithPath: "/tmp/macsweep-advisor")

    @Test func codexRunsInReadOnlySandboxWithoutUserConfig() {
        let call = AdvisorEngine.codex.invocation(executable: "/bin/codex", system: "S", prompt: "P", session: nil, workDirectory: work)
        #expect(call.arguments.starts(with: ["exec", "--sandbox", "read-only"]))
        // config.toml can add MCP servers, which run outside the sandbox.
        #expect(call.arguments.contains("--ignore-user-config"))
        #expect(call.arguments.last == "-")
        #expect(call.stdin == "S\n\nP")
        #expect(call.replyFile == work.appendingPathComponent("codex-reply.txt"))
    }

    @Test func geminiRunsHeadlessUnderThePolicyWithoutExtensions() {
        let call = AdvisorEngine.gemini.invocation(executable: "/bin/gemini", system: "S", prompt: "P", session: nil, workDirectory: work)
        let args = call.arguments
        #expect(args[args.firstIndex(of: "--approval-mode")! + 1] == "default")
        #expect(args[args.firstIndex(of: "--policy")! + 1] == work.appendingPathComponent("gemini-policy.toml").path)
        #expect(args[args.firstIndex(of: "-e")! + 1] == "none")
        #expect(!args.contains("--yolo") && !args.contains("yolo"))
        #expect(call.directory == work.appendingPathComponent("gemini"))
        #expect(call.stdin == "S\n\nP")
        #expect(!args.contains { $0.contains("P") && $0.count > 40 })
    }

    @Test func geminiPolicyAllowsOnlyReadCommands() {
        let policy = AdvisorEngine.geminiPolicy
        #expect(policy.contains(#"toolName = "run_shell_command""#))
        #expect(policy.contains(#""mo clean --dry-run""#))
        #expect(!policy.contains(#""mo clean""#))
        // Gemini doesn't match prefixes with a trailing space.
        #expect(!policy.contains(#"du ""#))
    }

    @Test func claudeKeepsSessionAndReadOnlyTools() {
        let call = AdvisorEngine.claude.invocation(executable: "/bin/claude", system: "S", prompt: "P", session: "abc", workDirectory: work)
        #expect(call.stdin == "P")
        #expect(call.arguments.contains("--resume") && call.arguments.contains("abc"))
        #expect(call.arguments.contains("Bash(mo purge --dry-run:*)"))
        #expect(!call.arguments.contains { $0.hasPrefix("Bash(rm") || $0 == "Write" || $0 == "Edit" })
    }

    @Test func customCommandGetsEverythingOnStdin() {
        let call = AdvisorEngine.custom.invocation(executable: "/bin/zsh", system: "S", prompt: "P", session: nil, workDirectory: work)
        #expect(call.stdin == "S\n\nP")
        #expect(call.arguments.first == "-lc")
    }

    @Test func readsEachEnginesReply() {
        let claude = AdvisorEngine.claude.reply(output: #"{"type":"result","result":"Ahoj","session_id":"s1"}"#, status: 0, replyFile: nil)
        #expect(claude == .init(text: "Ahoj", session: "s1"))
        #expect(AdvisorEngine.codex.reply(output: "log", status: 0, replyFile: " Odpověď\n") == .init(text: "Odpověď"))
        #expect(AdvisorEngine.codex.reply(output: "error", status: 1, replyFile: nil) == nil)
        // Gemini's tool errors go to stderr, which ProcessRunner mixes into the output.
        let gemini = "Error executing tool run_shell_command: Tool execution denied by policy.\n{\n  \"session_id\": \"x\",\n  \"response\": \"Hotovo\"\n}\n"
        #expect(AdvisorEngine.gemini.reply(output: gemini, status: 0, replyFile: nil) == .init(text: "Hotovo"))
        let geminiError = "{\n  \"error\": {\n    \"type\": \"Error\",\n    \"message\": \"No auth\",\n    \"code\": 41\n  }\n}"
        #expect(AdvisorEngine.gemini.reply(output: geminiError, status: 41, replyFile: nil) == .init(text: "No auth"))
        #expect(AdvisorEngine.opencode.reply(output: "Rada\n", status: 0, replyFile: nil) == .init(text: "Rada"))
        #expect(AdvisorEngine.custom.reply(output: "zsh: command not found: ollama", status: 127, replyFile: nil) == nil)
    }

    @Test func readsMajorVersion() {
        #expect(AdvisorEngine.majorVersion("2.5.1\n") == 2)
        #expect(AdvisorEngine.majorVersion("opencode 1.0.207") == 1)
        #expect(AdvisorEngine.majorVersion("") == nil)
    }

    @MainActor
    @Test func topFoldersSkipHomeAndSmallOnes() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let lines = AdvisorSummary.topFolders([home: 90_000_000_000, home + "/Library": 40_000_000_000,
                                              home + "/Movies": 12_000_000_000, home + "/tiny": 500_000_000])
        #expect(lines == ["~/Library: 40 GB", "~/Movies: 12 GB"])
    }
}
