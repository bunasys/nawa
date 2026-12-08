import AgentCore
import AgentLoop
@testable import AgentGateway
import Foundation
import Testing
@testable import nawa

@Suite struct ReplTests {
    @Test func settingsApplyOverTheDefaults() {
        #expect(AgentCLI.defaultLoopOptions().compaction?.atContextTokens == 120_000)
        let options = AgentCLI.defaultLoopOptions(settings: LoopSettings(compactAt: 600_000, stream: false))
        #expect(options.compaction?.atContextTokens == 600_000)
        #expect(options.compaction?.keepRecentMessages == 20)
        #expect(!options.streamReplies)
        #expect(options.keepToolResults == 20)  // untouched
    }

    @Test func headerPathsUnderHomeUseATilde() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(AgentCLI.displayPath(home) == "~")
        #expect(AgentCLI.displayPath(home.appendingPathComponent("src/nawa")) == "~/src/nawa")
        #expect(AgentCLI.displayPath(URL(fileURLWithPath: "/tmp/x")) == "/tmp/x")
        // A sibling that merely starts with the same characters is not under home.
        #expect(AgentCLI.displayPath(URL(fileURLWithPath: home.path + "x/y")) == home.path + "x/y")
    }

    /// `/config` only moves the running loop's model when it changed the
    /// `model` setting. `/model` sets the model directly, so an unrelated
    /// `/effort` re-reading the setting would undo it — and with `NAWA_MODEL`
    /// set it would silently revert to the environment's value.
    @Test func onlyChangingTheModelSettingReReadsTheRunningModel() {
        #expect(AgentCLI.targetsModel(["set", "model", "gpt-4o"]))
        #expect(AgentCLI.targetsModel(["unset", "model"]))
        #expect(!AgentCLI.targetsModel(["set", "effort", "high"]))
        #expect(!AgentCLI.targetsModel(["unset", "effort"]))
        #expect(!AgentCLI.targetsModel(["get", "model"]))
        #expect(!AgentCLI.targetsModel(["settings"]))
        #expect(!AgentCLI.targetsModel([]))
        #expect(!AgentCLI.targetsModel(["set"]))
    }

    /// `/model <id>` saves the setting for that directory, moves the running
    /// loop at once, and notes what now runs; `/model default` (nil) clears
    /// both.
    @Test func selectingAModelSavesItAndMovesTheRunningLoop() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = directory.appendingPathComponent("config.json")
        let gateway = Gateway(providers: [
            ProviderConfig(
                name: "test",
                baseURL: URL(string: "http://127.0.0.1:1/v1")!,
                model: "provider-choice"
            )
        ])
        let loop = AgentLoop(gateway: RecordingModel(), tools: ToolRegistry())

        func saved() throws -> String? {
            try AgentConfigStore.load(from: location).settings(for: directory).loop.model
        }

        let lines = AgentCLI.selectModel(
            "chosen", directory: directory, loop: loop, gateway: gateway, location: location
        )

        #expect(lines == ["· model: chosen · effort: the provider's"])
        #expect(loop.model == "chosen")
        #expect(try saved() == "chosen")

        _ = AgentCLI.selectModel(
            nil, directory: directory, loop: loop, gateway: gateway, location: location
        )

        #expect(loop.model == nil)
        #expect(try saved() == nil)
    }
}
