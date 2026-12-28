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

    @Test func flagsBackgroundItemsWithoutTeamID() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let uid = getuid()
        // URL must exist on disk; the home folder stands in for the plists.
        let btm = """
        ========================
         Records for UID \(uid) : x
        ========================
         #1:
                         Name: Signed Agent
              Team Identifier: ABCDE12345
                         Type: legacy agent (0x10008)
                  Disposition: [enabled, allowed, notified] (0xb)
                   Identifier: 8.com.example.signed
                          URL: \(home)
         #2:
                         Name: node
               Developer Name: (null)
                         Type: legacy agent (0x10008)
                  Disposition: [enabled, allowed, notified] (0xb)
                   Identifier: 8.com.example.script
                          URL: \(home)/
        """
        let items = StartupModel.btmItems(from: btm, disabled: [])
        #expect(items.map(\.label) == ["com.example.signed", "com.example.script"])
        #expect(items.map(\.unknownDeveloper) == [false, true])
        #expect(items.first?.teamID == "ABCDE12345")
    }

    @Test func readsUserPathsWhenAnotherUserIsListedLast() {
        // BTM writes home paths as /Users/<uid>/…; the uid is the record's own, not the last group's.
        let uid = getuid()
        let btm = """
         Records for UID \(uid) : x
         #1:
                         Name: TouchBarLayers
                         Type: legacy agent (0x10008)
                  Disposition: [enabled, allowed, notified] (0xb)
                   Identifier: 8.com.example.user
                          URL: /Users/\(uid)/
         Records for UID \(uid + 1) : y
         #1:
                         Name: Other
                         Type: legacy agent (0x10008)
                   Identifier: 8.com.example.other
                          URL: /Users/\(uid + 1)/
        """
        #expect(StartupModel.btmItems(from: btm, disabled: []).map(\.label) == ["com.example.user"])
    }

    @Test func deletedAgentIsNotStillInstalled() {
        let gone = StartupItem(id: "btm:x", kind: .agent, name: "x", detail: "", appPath: nil,
                               plistPath: "/nonexistent/x.plist", enabled: true)
        let present = StartupItem(id: "btm:y", kind: .agent, name: "y", detail: "", appPath: nil,
                                  plistPath: "/System/Library/LaunchAgents", enabled: true)
        #expect(!gone.stillInstalled)
        #expect(present.stillInstalled)
    }
}
