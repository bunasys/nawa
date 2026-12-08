import AgentCore
@testable import AgentGateway
import Foundation
import Testing

struct AgentConfigStoreTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-config-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func provider(_ name: String, model: String? = nil) -> ProviderConfig {
        ProviderConfig(name: name, baseURL: URL(string: "https://\(name).example.com/v1")!, apiKey: "k", model: model)
    }

    @Test
    func defaultLocationHonoursExplicitFileThenXDGThenHome() {
        let explicit = AgentConfigStore.defaultLocation(environment: ["NAWA_CONFIG_FILE": "/tmp/x.json", "XDG_CONFIG_HOME": "/xdg"])
        #expect(explicit.path == "/tmp/x.json")

        let xdg = AgentConfigStore.defaultLocation(environment: ["XDG_CONFIG_HOME": "/xdg"])
        #expect(xdg.path == "/xdg/nawa/config.json")

        let home = AgentConfigStore.defaultLocation(environment: [:])
        #expect(home.path.hasSuffix("/.config/nawa/config.json"))
    }

    @Test
    func loadOfMissingFileIsEmpty() throws {
        let file = try temporaryDirectory().appendingPathComponent("config.json")
        let store = try AgentConfigStore.load(from: file)
        #expect(store.directories.isEmpty)
        #expect(store.version == AgentConfigStore.currentVersion)
    }

    @Test
    func loadOfMalformedFileThrows() throws {
        let file = try temporaryDirectory().appendingPathComponent("config.json")
        try Data("{not json".utf8).write(to: file)
        #expect(throws: AgentConfigStoreError.self) { try AgentConfigStore.load(from: file) }
    }

    @Test
    func loadOfNewerVersionThrows() throws {
        let file = try temporaryDirectory().appendingPathComponent("config.json")
        try Data(#"{"version": 99, "directories": {}}"#.utf8).write(to: file)
        #expect(throws: AgentConfigStoreError.self) { try AgentConfigStore.load(from: file) }
    }

    @Test
    func addProviderScopesByDirectoryAndActivates() throws {
        let dirA = try temporaryDirectory()
        let dirB = try temporaryDirectory()
        var store = AgentConfigStore()

        store.addProvider(provider("openai", model: "gpt-4o-mini"), for: dirA)
        store.addProvider(provider("ollama", model: "llama3.2"), for: dirA)
        store.addProvider(provider("vllm"), for: dirB)

        let a = try #require(store.gatewayConfig(for: dirA))
        #expect(a.providers.map(\.name) == ["openai", "ollama"])
        #expect(a.activeProvider == "ollama")

        let b = try #require(store.gatewayConfig(for: dirB))
        #expect(b.providers.map(\.name) == ["vllm"])
        #expect(b.activeProvider == "vllm")
    }

    @Test
    func addProviderWithSameNameReplaces() throws {
        let dir = try temporaryDirectory()
        var store = AgentConfigStore()
        store.addProvider(provider("openai", model: "gpt-4o-mini"), for: dir)
        store.addProvider(provider("openai", model: "gpt-4.1"), for: dir)

        let config = try #require(store.gatewayConfig(for: dir))
        #expect(config.providers.count == 1)
        #expect(config.providers[0].model == "gpt-4.1")
    }

    @Test
    func addWithoutActivateKeepsExistingActive() throws {
        let dir = try temporaryDirectory()
        var store = AgentConfigStore()
        store.addProvider(provider("first"), for: dir)
        store.addProvider(provider("second"), for: dir, activate: false)
        #expect(store.gatewayConfig(for: dir)?.activeProvider == "first")
    }

    @Test
    func activateAndRemoveProvider() throws {
        let dir = try temporaryDirectory()
        var store = AgentConfigStore()
        store.addProvider(provider("a"), for: dir)
        store.addProvider(provider("b"), for: dir)

        try store.activateProvider(named: "a", for: dir)
        #expect(store.gatewayConfig(for: dir)?.activeProvider == "a")
        #expect(throws: AgentConfigStoreError.self) { try store.activateProvider(named: "zzz", for: dir) }

        try store.removeProvider(named: "a", for: dir)
        #expect(store.gatewayConfig(for: dir)?.activeProvider == "b")

        try store.removeProvider(named: "b", for: dir)
        #expect(store.gatewayConfig(for: dir) == nil)
    }

    @Test
    func directoryKeyIsStandardized() throws {
        let dir = try temporaryDirectory()
        let messy = dir.appendingPathComponent("sub").appendingPathComponent("..")
        #expect(AgentConfigStore.key(for: messy) == AgentConfigStore.key(for: dir))
    }

    @Test
    func saveThenLoadRoundTripsWithPrivatePermissions() throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("nested").appendingPathComponent("config.json")
        let dir = try temporaryDirectory()

        var store = AgentConfigStore()
        store.addProvider(provider("openai", model: "gpt-4o-mini"), for: dir)
        try store.save(to: file)

        let loaded = try AgentConfigStore.load(from: file)
        #expect(loaded == store)

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let permissions = try #require(attributes[.posixPermissions] as? Int)
        #expect(permissions & 0o777 == 0o600)

        // The saved gateway config is directly usable.
        let gateway = try #require(loaded.gatewayConfig(for: dir)).makeGateway()
        #expect(gateway.activeProvider?.model == "gpt-4o-mini")
    }
}

@Suite struct GlobalLayerTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("global-layer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func provider(_ name: String, key: String? = "k", model: String? = nil) -> ProviderConfig {
        ProviderConfig(name: name, baseURL: URL(string: "https://\(name).example.com/v1")!, apiKey: key, model: model)
    }

    @Test func aDirectoryWithoutProvidersUsesTheGlobalOnes() throws {
        let dir = try directory()
        var store = AgentConfigStore()
        store.addProvider(provider("anthropic", model: "claude-sonnet-4-5"), for: ConfigScope.global, directory: dir)

        let config = try #require(store.gatewayConfig(for: dir))
        #expect(config.providers.map(\.name) == ["anthropic"])
        #expect(config.activeProvider == "anthropic")
        #expect(config.providers[0].model == "claude-sonnet-4-5")

        // Its own providers replace the global layer whole, not per provider.
        store.addProvider(provider("ollama", key: nil, model: "llama3.2"), for: dir)
        let own = try #require(store.gatewayConfig(for: dir))
        #expect(own.providers.map(\.name) == ["ollama"])
        #expect(own.activeProvider == "ollama")
    }

    @Test func aDirectoryProviderWithoutAKeyTakesTheGlobalProvidersKey() throws {
        let dir = try directory()
        var store = AgentConfigStore()
        store.addProvider(provider("openai", key: "env:WORK_KEY", model: "gpt-4o"), for: ConfigScope.global, directory: dir)
        // Same endpoint in this project, its own model: the key is inherited.
        store.addProvider(provider("openai", key: nil, model: "gpt-4o-mini"), for: dir)

        let config = try #require(store.gatewayConfig(for: dir))
        #expect(config.providers[0].apiKey == "env:WORK_KEY")
        #expect(config.providers[0].model == "gpt-4o-mini")

        // A key of its own wins.
        store.addProvider(provider("openai", key: "env:PROJECT_KEY"), for: dir)
        let overridden = try #require(store.gatewayConfig(for: dir))
        #expect(overridden.providers[0].apiKey == "env:PROJECT_KEY")
        // ... and its nil model does not become the global one's: providers
        // are the directory's, only the key is inherited.
        #expect(overridden.providers[0].model == nil)
    }

    @Test func inheritanceTakesOnlyTheAuthTheDirectoryLeftEmpty() throws {
        var global = GatewayConfig()
        global.providers = [ProviderConfig(
            name: "a", api: .anthropic, baseURL: URL(string: "https://api.anthropic.com")!,
            apiKey: "env:KEY", workspaceID: "wrkspc_1", serverFallbacks: true
        )]
        var own = GatewayConfig()
        own.providers = [ProviderConfig(name: "a", api: .anthropic, baseURL: URL(string: "https://api.anthropic.com")!)]
        own.providers.append(ProviderConfig(name: "b", baseURL: URL(string: "https://b.example.com/v1")!))

        let resolved = own.inheriting(credentialsFrom: global)
        #expect(resolved.providers[0].apiKey == "env:KEY")
        #expect(resolved.providers[0].workspaceID == "wrkspc_1")
        // Settings that aren't auth stay the directory's.
        #expect(resolved.providers[0].serverFallbacks == nil)
        // A provider the global layer doesn't have is untouched, not added to.
        #expect(resolved.providers.count == 2)
        #expect(resolved.providers[1].apiKey == nil)
    }

    @Test func inheritanceRequiresTheSameEndpointNotJustTheName() throws {
        var global = GatewayConfig()
        global.providers = [ProviderConfig(
            name: "anthropic", api: .anthropic,
            baseURL: URL(string: "https://api.anthropic.com")!, apiKey: "env:COMPANY_KEY"
        )]

        // Same name, different host: a key minted for api.anthropic.com must
        // not travel to a proxy that borrowed the name.
        var own = GatewayConfig()
        own.providers = [ProviderConfig(
            name: "anthropic", api: .anthropic,
            baseURL: URL(string: "https://anthropic-proxy.internal")!
        )]
        #expect(own.inheriting(credentialsFrom: global).providers[0].apiKey == nil)

        // Same name, different wire API: also different endpoints.
        var crossAPI = GatewayConfig()
        crossAPI.providers = [ProviderConfig(
            name: "anthropic", api: .openAI, baseURL: URL(string: "https://api.anthropic.com/v1")!
        )]
        #expect(crossAPI.inheriting(credentialsFrom: global).providers[0].apiKey == nil)

        // A trailing slash is not a different host.
        var slashed = GatewayConfig()
        slashed.providers = [ProviderConfig(
            name: "anthropic", api: .anthropic,
            baseURL: URL(string: "https://api.anthropic.com/")!
        )]
        #expect(slashed.inheriting(credentialsFrom: global).providers[0].apiKey == "env:COMPANY_KEY")

        // An OpenAI provider that leaves `api` nil still matches one that says
        // `.openAI`: nil has always meant OpenAI.
        var openGlobal = GatewayConfig()
        openGlobal.providers = [ProviderConfig(
            name: "o", baseURL: URL(string: "https://api.openai.com/v1")!, apiKey: "env:KEY"
        )]
        var openOwn = GatewayConfig()
        openOwn.providers = [ProviderConfig(
            name: "o", api: .openAI, baseURL: URL(string: "https://api.openai.com/v1")!
        )]
        #expect(openOwn.inheriting(credentialsFrom: openGlobal).providers[0].apiKey == "env:KEY")
    }

    @Test func settingsAreTheDirectorysOverTheGlobalLayers() throws {
        let dir = try directory()
        let other = try directory()
        var store = AgentConfigStore()
        store.updateSettings(for: ConfigScope.global, directory: dir) {
            $0.loop.effort = "high"
            $0.loop.compactAt = 200_000
            $0.sessions = false
        }
        store.updateSettings(for: dir) { $0.loop.compactAt = 300_000 }

        let resolved = store.resolvedSettings(for: dir)
        #expect(resolved.loop.effort == "high")
        #expect(resolved.loop.compactAt == 300_000)
        #expect(resolved.sessions == false)

        // What the directory saved itself is what `unset` empties.
        #expect(store.settings(for: dir).loop.effort == nil)
        // Another directory inherits everything.
        #expect(store.resolvedSettings(for: other).loop.compactAt == 200_000)
    }

    @Test func removingEverythingAtAScopeDropsIt() throws {
        let dir = try directory()
        var store = AgentConfigStore()
        store.addProvider(provider("a"), for: ConfigScope.global, directory: dir)
        store.updateSettings(for: ConfigScope.global, directory: dir) { $0.loop.effort = "low" }

        try store.removeProvider(named: "a", at: ConfigScope.global, directory: dir)
        store.updateSettings(for: ConfigScope.global, directory: dir) { $0.loop.effort = nil }

        #expect(store.global == nil)
        #expect(store.globalSettings == nil)
        #expect(store.gatewayConfig(for: dir) == nil)
    }

    @Test func errorsNameTheGlobalLayer() throws {
        let dir = try directory()
        var store = AgentConfigStore()
        #expect(throws: AgentConfigStoreError.self) {
            try store.activateProvider(named: "nope", at: ConfigScope.global, directory: dir)
        }
        #expect(throws: AgentConfigStoreError.self) {
            try store.removeProvider(named: "nope", at: ConfigScope.global, directory: dir)
        }
    }

    @Test func oldFilesLoadWithoutTheGlobalLayer() throws {
        let file = try directory().appendingPathComponent("config.json")
        let old = """
            {"version":1,"directories":{"/p":{"providers":[{"name":"a","baseURL":"https://a.example.com/v1"}]}}}
            """
        try Data(old.utf8).write(to: file)
        let store = try AgentConfigStore.load(from: file)
        #expect(store.global == nil)
        #expect(store.globalSettings == nil)
        #expect(store.gatewayConfig(for: URL(fileURLWithPath: "/p"))?.providers.first?.name == "a")
    }
}

@Suite struct DirectorySettingsTests {
    /// The file keeps the loop's fields beside the CLI's, under the contract's names.
    @Test func savesFlatSnakeCaseFields() throws {
        let settings = DirectorySettings(
            loop: LoopSettings(compactAt: 600_000, price: TokenPrice(inputPerMillion: 3, outputPerMillion: 15), stream: false),
            skills: false,
            sessionsDirectory: "/j"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let json = String(decoding: try encoder.encode(settings), as: UTF8.self)

        #expect(json == #"{"compact_at":600000,"price":{"input_per_million":3,"output_per_million":15},"sessions_dir":"\/j","skills":false,"stream":false}"#)
        #expect(try JSONDecoder().decode(DirectorySettings.self, from: Data(json.utf8)) == settings)
    }

    @Test func laterSettingsWinFieldByField() {
        let saved = DirectorySettings(loop: LoopSettings(compactAt: 1, helperModel: "a"), skills: true)
        let environment = DirectorySettings(loop: LoopSettings(helperModel: "b"), sessions: false)

        let merged = saved.overlaid(by: environment)

        #expect(merged == DirectorySettings(loop: LoopSettings(compactAt: 1, helperModel: "b"), skills: true, sessions: false))
    }

    @Test func aDirectoryWithNothingSetLeavesTheFile() {
        let directory = URL(fileURLWithPath: "/p")
        var store = AgentConfigStore()
        store.updateSettings(for: directory) { $0.skills = false }
        #expect(store.settings.count == 1)

        store.updateSettings(for: directory) { $0.skills = nil }

        #expect(store.settings.isEmpty)
    }
}
