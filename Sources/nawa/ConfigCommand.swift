import AgentGateway
import AgentTUI
import Foundation

/// `nawa config` — interactively configure a provider (OpenAI-compatible or
/// Anthropic) and persist it to the default config location.
///
/// ```text
/// nawa config              # add a provider: API → base URL → API key → pick a model → name
/// nawa config list         # show the providers configured for this directory or globally
/// nawa config use <name>   # switch the active provider
/// nawa config remove <name>
/// nawa config settings     # list the settings (also /config in the repl)
/// nawa config set <key> <value>
/// nawa config unset <key>
/// ```
///
/// `--global` (before or after the command) writes to the global layer that
/// every directory without its own uses; without it a change goes to the
/// current directory, as it always has.
enum ConfigCommand {
    static func run(arguments: [String]) async throws {
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let location = AgentConfigStore.defaultLocation()
        let (arguments, scope) = splitScope(arguments)

        switch arguments.first {
        case nil, "add":
            // The questions are asked without holding the store's lock (they
            // can take minutes); only the final change is made under it.
            let store = try AgentConfigStore.load(from: location)
            let chosen = try await askForScope(scope, directory: directory, store: store)
            let provider = try await askForProvider(
                existing: store, directory: directory, scope: chosen
            )
            try AgentConfigStore.modify(at: location) { store in
                store.addProvider(provider, for: chosen, directory: directory, activate: true)
            }
            print(chosen == .global ? "Saved to \(location.path) (global: every directory)" : "Saved to \(location.path)")
        case "list":
            list(try AgentConfigStore.load(from: location), directory: directory, location: location)
        case "use":
            guard arguments.count > 1 else { throw UsageError("config use needs a provider name\n" + usage) }
            try AgentConfigStore.modify(at: location) { store in
                try store.activateProvider(named: arguments[1], at: scope, directory: directory)
            }
            print("Active provider for \(scopeDescription(scope, directory)) is now \"\(arguments[1])\".")
        case "remove":
            guard arguments.count > 1 else { throw UsageError("config remove needs a provider name\n" + usage) }
            try AgentConfigStore.modify(at: location) { store in
                try store.removeProvider(named: arguments[1], at: scope, directory: directory)
            }
            print("Removed provider \"\(arguments[1])\" from \(scopeDescription(scope, directory)).")
        case "settings", "set", "unset", "get":
            for line in try Settings.command(arguments, scope: scope, directory: directory, location: location) { print(line) }
        case "help", "--help", "-h":
            print(usage)
        default:
            throw UsageError("unknown config command \(arguments[0])\n" + usage)
        }
    }

    /// `--global` anywhere in the words selects the global layer and is taken
    /// out, so every subcommand reads it in one place.
    static func splitScope(_ arguments: [String]) -> (arguments: [String], scope: ConfigScope) {
        let isGlobal = arguments.contains("--global")
        return (arguments.filter { $0 != "--global" }, ConfigScope(global: isGlobal))
    }

    /// `this directory (/Users/me/app)` or `the global layer`.
    static func scopeDescription(_ scope: ConfigScope, _ directory: URL) -> String {
        scope == .global ? ConfigScope.globalName : "\(directory.path)"
    }

    static let usage = """
        Usage: nawa config [add|list|use <name>|remove <name>|settings|get <key>|set <key> <value>|unset <key>] [--global]
          add            — (default) interactively add a provider
          list           — show the providers and the settings
          use <name>     — make <name> the active provider
          remove <name>  — delete <name>
          settings       — list the settings (in the repl: /config)
          set <key> <value> / unset <key> — change one of them
          --global       — write to the global layer, which every directory without
                           its own providers or settings uses; without it a change is
                           saved for the current directory only
        """

    // MARK: add

    /// Which layer `add` writes to: `--global` decides it; otherwise ask when
    /// someone is there to answer and this directory has nothing saved yet —
    /// with nothing to inherit there is only one sensible answer. A directory
    /// that already has providers keeps adding to its own layer, so a second
    /// `add` doesn't interrupt with a question whose answer would displace the
    /// first.
    static func askForScope(_ requested: ConfigScope, directory: URL, store: AgentConfigStore) async throws -> ConfigScope {
        guard requested == .directory, terminalIsInteractive(),
              store.directoryConfig(for: directory) == nil
        else { return requested }
        let answer = try Prompt.line(
            "Save this provider to (directory/global)", default: "directory"
        ).lowercased()
        switch answer {
        case "global", "g", "all": return .global
        case "directory", "d", "local", "here": return .directory
        default: throw UsageError("expected \"directory\" or \"global\", not \"\(answer)\"")
        }
    }

    static func terminalIsInteractive() -> Bool {
        isatty(FileHandle.standardInput.fileDescriptor) == 1
    }

    /// Asks for one provider; `existing` is the store as it was before the
    /// questions, for the names already taken at `scope`.
    static func askForProvider(existing store: AgentConfigStore, directory: URL, scope: ConfigScope = .directory) async throws -> ProviderConfig {
        let existing = store.layerConfig(for: scope, directory: directory)
        print("Configuring a provider for \(scopeDescription(scope, directory))")
        if let existing, !existing.providers.isEmpty {
            let names = existing.providers.map(\.name).joined(separator: ", ")
            print("Already configured here: \(names) (active: \(existing.activeProvider ?? "none"))")
        }
        print()

        let api = try promptAPI()
        let baseURL = try promptBaseURL(api: api)
        let apiKey = try promptAPIKey()
        let workloadIdentity = api == .anthropic && apiKey == nil ? try promptWorkloadIdentity() : nil
        let workspaceID = api == .anthropic && apiKey != nil ? try promptWorkspaceID() : nil

        let probe = ProviderConfig(
            name: "config", api: api, baseURL: baseURL, apiKey: apiKey?.resolvedKey,
            workspaceID: workspaceID, workloadIdentity: workloadIdentity
        )
        let client = try Gateway(providers: [probe]).client()
        print("\nFetching models from \(baseURL.absoluteString) …")
        let model: String
        do {
            let models = try await client.listModels().map(\.id).sorted()
            model = try chooseModel(from: models)
        } catch {
            print("Could not list models: \(error)")
            model = try Prompt.line("Model id (typed manually)")
        }

        let name = try promptName(
            defaultName: Self.defaultName(for: baseURL, taken: existing?.providers.map(\.name) ?? [])
        )
        if existing?.providers.contains(where: { $0.name == name }) == true {
            guard try Prompt.confirm("A provider named \"\(name)\" exists here. Replace it?", default: false) else {
                throw ConfigCommandError.cancelled
            }
        }

        let provider = ProviderConfig(
            name: name, api: api, baseURL: baseURL, apiKey: apiKey?.stored, model: model,
            workspaceID: workspaceID, workloadIdentity: workloadIdentity
        )

        print()
        print("Provider \"\(name)\" (\(api.rawValue)) → \(baseURL.absoluteString), model \(model), now active for this directory.")
        if workloadIdentity != nil {
            print("Authenticates with Workload Identity Federation (token exchanged at \(baseURL.absoluteString)).")
        } else if apiKey == nil {
            print("No API key stored; the provider will be called unauthenticated.")
        }
        return provider
    }

    static func promptAPI() throws -> ProviderAPI {
        let choices = ProviderAPI.allCases.map(\.rawValue).joined(separator: "/")
        while true {
            let answer = try Prompt.line("API (\(choices))", default: ProviderAPI.openAI.rawValue).lowercased()
            if let api = ProviderAPI(rawValue: answer) { return api }
            print("Enter one of: \(choices)")
        }
    }

    static func promptBaseURL(api: ProviderAPI) throws -> URL {
        let suggested = api == .anthropic ? "https://api.anthropic.com" : "https://api.openai.com/v1"
        while true {
            let raw = try Prompt.line("Base URL", default: suggested)
            let trimmed = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            if let url = URL(string: trimmed),
               let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
               url.host != nil {
                return url
            }
            print("Please enter an absolute http(s) URL, e.g. http://localhost:11434/v1")
        }
    }

    /// The API key as typed. `env:NAME` references are kept verbatim so the
    /// secret never lands on disk; literal keys are stored as-is.
    struct APIKeyInput {
        var stored: String
        var resolvedKey: String? { ProviderConfig.resolveAPIKey(stored) }
    }

    static func promptAPIKey() throws -> APIKeyInput? {
        let typed = try Prompt.secret("API key (hidden; empty for none, or env:NAME to reference an env var)")
        guard !typed.isEmpty else { return nil }
        let input = APIKeyInput(stored: typed)
        if typed.hasPrefix("env:"), input.resolvedKey == nil {
            print("Note: \(typed.dropFirst(4)) is not set in the current environment; it will be read at run time.")
        }
        return input
    }

    /// Anthropic API keys not scoped to one workspace must name the workspace
    /// on every request.
    static func promptWorkspaceID() throws -> String? {
        let fromEnvironment = ProcessInfo.processInfo.environment["ANTHROPIC_WORKSPACE_ID"] ?? ""
        let answer = try Prompt.line(
            "Workspace ID (wrkspc_…, empty if the key is scoped to one workspace)", default: fromEnvironment
        )
        return answer.isEmpty ? nil : answer
    }

    /// Anthropic Workload Identity Federation: identifiers only — the JWT is
    /// read from a file on every exchange, so no secret is stored. Defaults
    /// come from the `ANTHROPIC_*` variables the official SDKs use.
    static func promptWorkloadIdentity() throws -> WorkloadIdentityConfig? {
        let fromEnvironment = WorkloadIdentityConfig.fromEnvironment()
        let question = "Authenticate with Workload Identity Federation (OIDC identity token)?"
        guard try Prompt.confirm(question, default: fromEnvironment != nil) else { return nil }

        let ruleID = try Prompt.line("Federation rule ID (fdrl_…)", default: fromEnvironment?.federationRuleID)
        let organizationID = try Prompt.line("Organization ID (UUID)", default: fromEnvironment?.organizationID)
        let serviceAccountID = try Prompt.line("Service account ID (svac_…)", default: fromEnvironment?.serviceAccountID)
        let workspaceID = try Prompt.line(
            "Workspace ID (wrkspc_…, empty if the rule has one workspace)", default: fromEnvironment?.workspaceID ?? ""
        )
        let tokenFile = try Prompt.line(
            "Path to the identity token (JWT) file", default: fromEnvironment?.identityTokenFile
        )
        return WorkloadIdentityConfig(
            federationRuleID: ruleID,
            organizationID: organizationID,
            serviceAccountID: serviceAccountID,
            workspaceID: workspaceID.isEmpty ? nil : workspaceID,
            identityTokenFile: tokenFile
        )
    }

    static func chooseModel(from models: [String]) throws -> String {
        guard !models.isEmpty else { throw ConfigCommandError.noModels }
        print("Available models:")
        for (index, id) in models.enumerated() {
            print(String(format: "  %3d. %@", index + 1, id))
        }
        while true {
            let answer = try Prompt.line("Choose a model (number or id)", default: "1")
            if let number = Int(answer), (1...models.count).contains(number) {
                return models[number - 1]
            }
            if models.contains(answer) { return answer }
            print("Enter a number between 1 and \(models.count), or one of the listed ids.")
        }
    }

    static func promptName(defaultName: String) throws -> String {
        while true {
            let name = try Prompt.line("Name for this provider", default: defaultName)
            if name.rangeOfCharacter(from: .whitespacesAndNewlines) == nil { return name }
            print("Names cannot contain whitespace.")
        }
    }

    /// A readable default name derived from the host, e.g. `api.openai.com` →
    /// `openai`, `localhost:11434` → `localhost`; suffixed if already taken.
    static func defaultName(for baseURL: URL, taken: [String]) -> String {
        let host = baseURL.host ?? "provider"
        let parts = host.split(separator: ".").map(String.init)
        var base: String
        if host == "localhost" || parts.allSatisfy({ Int($0) != nil }) || host.contains(":") {
            base = "local"  // localhost, IPv4 or IPv6 literal
        } else if parts.count >= 2 {
            base = parts[parts.count - 2]
            if ["co", "com", "net", "org"].contains(base), parts.count >= 3 { base = parts[parts.count - 3] }
        } else {
            base = host
        }
        var candidate = base
        var counter = 2
        while taken.contains(candidate) {
            candidate = "\(base)-\(counter)"
            counter += 1
        }
        return candidate
    }

    // MARK: list

    /// The directory's providers, then the global layer's, then the settings.
    static func list(_ store: AgentConfigStore, directory: URL, location: URL) {
        let own = store.layerConfig(for: .directory, directory: directory)
        if let own {
            print("Providers for \(directory.path) (\(location.path)):")
            printProviders(own)
        } else if store.globalConfig() != nil {
            print("No providers configured for \(directory.path): it uses the global layer.")
        } else {
            print("No providers configured for \(directory.path). Run `nawa config` to add one.")
        }
        if let global = store.globalConfig() {
            print()
            print("Global providers (\(location.path) · every directory that has none of its own):")
            printProviders(global)
        }
        print()
        let environment = ProcessInfo.processInfo.environment
        for line in Settings.report(store: store, directory: directory, location: location, environment: environment) { print(line) }
    }

    private static func printProviders(_ config: GatewayConfig) {
        for provider in config.providers {
            let marker = provider.name == config.activeProvider ? "*" : " "
            let key = keyLabel(provider)
            let api = (provider.api ?? .openAI).rawValue
            print("  \(marker) \(provider.name)  \(api)  \(provider.baseURL.absoluteString)  model=\(provider.model ?? "auto")  key=\(key)")
        }
    }

    /// How a provider authenticates, without showing a stored secret.
    static func keyLabel(_ provider: ProviderConfig) -> String {
        guard let apiKey = provider.apiKey else {
            return provider.workloadIdentity == nil ? "(none)" : "(workload identity)"
        }
        let isReference = apiKey.hasPrefix("env:")
        return isReference ? apiKey : "(stored)"
    }
}

enum ConfigCommandError: Error, LocalizedError {
    case cancelled
    case noModels
    case inputClosed

    var errorDescription: String? {
        switch self {
        case .cancelled: return "cancelled"
        case .noModels: return "the provider advertised no models"
        case .inputClosed: return "no input available (stdin closed)"
        }
    }
}

// MARK: - Terminal prompts

enum Prompt {
    /// Ask for a line of input, returning `default` on an empty answer.
    static func line(_ label: String, default defaultValue: String? = nil) throws -> String {
        let suffix = defaultValue.map { " [\($0)]" } ?? ""
        while true {
            print("\(label)\(suffix): ", terminator: "")
            // The question has no trailing newline, so it sits in stdout's
            // buffer (fully buffered on a pipe; on a terminal, musl doesn't
            // flush stdout before reading stdin) while the process waits for
            // the answer. Nil flushes every stream, which avoids naming the
            // `stdout` global.
            fflush(nil)
            guard let answer = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                print()
                throw ConfigCommandError.inputClosed
            }
            if !answer.isEmpty { return answer }
            if let defaultValue { return defaultValue }
        }
    }

    /// Ask for a secret; echo is disabled when stdin is a terminal. Not
    /// `getpass(3)`: macOS cuts its answer at 128 characters, shorter than
    /// some API keys.
    static func secret(_ label: String) throws -> String {
        guard let raw = Terminal.readHiddenLine(prompt: "\(label): ") else { throw ConfigCommandError.inputClosed }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func confirm(_ label: String, default defaultValue: Bool) throws -> Bool {
        let answer = try line("\(label) (\(defaultValue ? "Y/n" : "y/N"))", default: defaultValue ? "y" : "n")
        return answer.lowercased().hasPrefix("y")
    }
}
