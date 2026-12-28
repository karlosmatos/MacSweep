import Foundation
import Testing
@testable import MacSweep

@MainActor
struct SecurityTests {
    @Test func readsSystemToolOutput() {
        #expect(SecurityModel.gatekeeperOn("assessments enabled\n"))
        #expect(!SecurityModel.gatekeeperOn("assessments disabled\n"))
        #expect(SecurityModel.sipOn("System Integrity Protection status: enabled.\n"))
        #expect(!SecurityModel.sipOn("System Integrity Protection status: disabled.\n"))
        #expect(SecurityModel.fileVaultOn("FileVault is On.\n"))
        #expect(!SecurityModel.fileVaultOn("FileVault is Off.\n"))
    }

    @Test func firewallOffIsNotMistakenForOn() {
        // "disabled" contains "enabled".
        #expect(!SecurityModel.firewallOn("Firewall is disabled. (State = 0)\n"))
        #expect(SecurityModel.firewallOn("Firewall is enabled. (State = 1)\n"))
        #expect(SecurityModel.firewallOn("Firewall is blocking all non-essential incoming connections. (State = 2)\n"))
    }

    @Test func missingUpdateKeysMeanTheDefaultWhichIsOn() {
        let missing = "The domain/default pair of (/Library/Preferences/com.apple.SoftwareUpdate, ConfigDataInstall) does not exist\n"
        #expect(SecurityModel.securityUpdatesOn([missing, missing]) == true)
        #expect(SecurityModel.securityUpdatesOn(["1\n", "1\n"]) == true)
        #expect(SecurityModel.securityUpdatesOn(["1\n", "0\n"]) == false)
    }

    @Test func failedUpdateCheckIsUnknownNotOn() {
        #expect(SecurityModel.securityUpdatesOn(["", "1\n"]) == nil)
        #expect(SecurityModel.securityUpdatesOn(["Operation not permitted\n", "1\n"]) == nil)
    }

    @Test func xprotectOlderThan60DaysIsStale() {
        let now = Date()
        #expect(SecurityModel.xprotectFresh(updated: now.addingTimeInterval(-14 * 86_400), now: now))
        #expect(!SecurityModel.xprotectFresh(updated: now.addingTimeInterval(-61 * 86_400), now: now))
    }

    @Test func flagsBackgroundItemsWithoutTeamID() {
        let team: (String) -> String? = { $0 == "/Applications/Signed.app/Contents/MacOS/Signed" ? "ABCDE12345" : nil }
        let signed = StartupModel.launchdItem(
            plist: ["Label": "com.example.signed", "Program": "/Applications/Signed.app/Contents/MacOS/Signed"],
            path: "/x.plist", kind: .agent, disabled: [], teamID: team)
        let unsigned = StartupModel.launchdItem(
            plist: ["Label": "com.example.tool", "ProgramArguments": ["/usr/local/bin/tool", "--daemon"]],
            path: "/y.plist", kind: .agent, disabled: ["com.example.tool"], teamID: team)
        #expect(signed?.teamID == "ABCDE12345")
        #expect(signed?.name == "Signed")
        #expect(signed?.unknownDeveloper == false)
        #expect(unsigned?.unknownDeveloper == true)
        #expect(unsigned?.enabled == false)
    }

    @Test func scriptRunByAppleInterpreterIsUnknown() {
        // /usr/bin/python3 is Apple's, but the script it runs could be anything.
        let item = StartupModel.launchdItem(
            plist: ["Label": "local.script", "ProgramArguments": ["/usr/bin/python3", "/Users/x/script.py"]],
            path: "/z.plist", kind: .agent, disabled: [], teamID: { _ in "Apple" })
        #expect(item?.unknownDeveloper == true)
        // Any Apple tool outside an app, not just interpreters: curl can fetch and run a script too.
        let tool = StartupModel.launchdItem(
            plist: ["Label": "local.fetch", "ProgramArguments": ["/usr/bin/curl", "-o", "/tmp/x", "https://example.com"]],
            path: "/v.plist", kind: .agent, disabled: [], teamID: { _ in "Apple" })
        #expect(tool?.unknownDeveloper == true)
        let versioned = StartupModel.launchdItem(
            plist: ["Label": "local.py", "ProgramArguments": ["/opt/homebrew/bin/python3.12", "a.py"]],
            path: "/u.plist", kind: .agent, disabled: [], teamID: { _ in "ABCDE12345" })
        #expect(versioned?.unknownDeveloper == true)
        let injected = StartupModel.launchdItem(
            plist: ["Label": "local.inject", "Program": "/Applications/Signed.app/Contents/MacOS/Signed",
                    "EnvironmentVariables": ["DYLD_INSERT_LIBRARIES": "/tmp/x.dylib"]],
            path: "/t.plist", kind: .agent, disabled: [], teamID: { _ in "ABCDE12345" })
        #expect(injected?.unknownDeveloper == true)
        let electron = StartupModel.launchdItem(
            plist: ["Label": "local.electron", "ProgramArguments": ["/Applications/Signed.app/Contents/MacOS/Signed", "-e", "x"],
                    "EnvironmentVariables": ["ELECTRON_RUN_AS_NODE": "1"]],
            path: "/s.plist", kind: .agent, disabled: [], teamID: { _ in "ABCDE12345" })
        #expect(electron?.unknownDeveloper == true)
        let harmless = StartupModel.launchdItem(
            plist: ["Label": "local.ok", "Program": "/Applications/Signed.app/Contents/MacOS/Signed",
                    "EnvironmentVariables": ["LANG": "C", "LC_ALL": "C", "MallocErrorAbort": "1"]],
            path: "/r.plist", kind: .agent, disabled: [], teamID: { _ in "ABCDE12345" })
        #expect(harmless?.unknownDeveloper == false)
        let home = StartupModel.launchdItem(
            plist: ["Label": "local.home", "Program": "/Applications/Signed.app/Contents/MacOS/Signed",
                    "EnvironmentVariables": ["HOME": "/tmp/evil"]],
            path: "/q.plist", kind: .agent, disabled: [], teamID: { _ in "ABCDE12345" })
        #expect(home?.unknownDeveloper == true)
        #expect(StartupModel.launchdItem(plist: ["Program": "/bin/x"], path: "/w.plist", kind: .agent,
                                         disabled: [], teamID: { _ in nil }) == nil)
    }

    @Test func unreadablePlistCountsAsUnknown() {
        let item = StartupModel.unreadableItem(path: "/Library/LaunchDaemons/com.example.hidden.plist", kind: .daemon)
        // Keyed by path, so a file named after a trusted label isn't trusted, and it can't be switched.
        #expect(item.label == "/Library/LaunchDaemons/com.example.hidden.plist")
        #expect(item.name == "com.example.hidden")
        #expect(item.unknownDeveloper)
        #expect(!item.switchable)
    }

    @Test func readsSigningOfRealPrograms() {
        #expect(StartupModel.signingTeam("/bin/ls") == "Apple")
        #expect(StartupModel.signingTeam("/nonexistent") == nil)
    }
}
