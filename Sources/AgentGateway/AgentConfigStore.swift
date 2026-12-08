import AgentCore
import Foundation

/// The persisted gateway configuration written by `nawa config`.
///
/// One file holds the configuration for every project directory the user has
/// configured, plus a **global layer** (`nawa config --global`) that every
/// directory without its own uses. Each directory owns its own
/// `GatewayConfig`, i.e. one or more providers plus the name of the active
/// one, so a single directory can carry several provider/model setups and
/// switch between them.
///
/// Default location (first match wins):
/// 1. `$NAWA_CONFIG_FILE`
/// 2. `$XDG_CONFIG_HOME/nawa/config.json`
/// 3. `~/.config/nawa/config.json`
///
/// Example `config.json`:
/// ```json
/// {
///   "version": 1,
///   "global": {
///     "activeProvider": "anthropic",
///     "providers": [
///       { "name": "anthropic", "api": "anthropic", "baseURL": "https://api.anthropic.com", "apiKey": "env:ANTHROPIC_API_KEY", "model": "claude-sonnet-4-5" }
///     ]
///   },
///   "directories": {
///     "/Users/me/projects/app": {
///       "activeProvider": "openai",
///       "providers": [
///         { "name": "openai", "baseURL": "https://api.openai.com/v1", "apiKey": "env:OPENAI_API_KEY", "model": "gpt-4o-mini" },
///         { "name": "localhost", "baseURL": "http://localhost:11434/v1", "model": "llama3.2" }
///       ]
///     }
///   },
///   "globalSettings": { "effort": "high" },
///   "settings": {
///     "/Users/me/projects/app": { "compact_at": 600000, "helper_model": "gpt-4o-mini", "skills": true }
///   }
/// }
/// ```
public struct AgentConfigStore: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    /// Keyed by the standardized absolute path of the directory.
    public var directories: [String: GatewayConfig]
    /// `nawa config set` values, keyed like `directories`.
    ///
    /// Added without a version bump: older builds ignore the field. They
    /// would drop it if they saved the file (`nawa config add/use/remove`),
    /// which is better than a bump that would stop them reading their
    /// providers at all.
    public var settings: [String: DirectorySettings]
    /// Providers every directory without its own uses (`nawa config add
    /// --global`).
    public var global: GatewayConfig?
    /// Settings every directory without its own field uses (`nawa config
    /// set --global`). Added like `settings`, without a version bump.
    public var globalSettings: DirectorySettings?

    public init(
        version: Int = AgentConfigStore.currentVersion,
        directories: [String: GatewayConfig] = [:],
        settings: [String: DirectorySettings] = [:],
        global: GatewayConfig? = nil,
        globalSettings: DirectorySettings? = nil
    ) {
        self.version = version
        self.directories = directories
        self.settings = settings
        self.global = global
        self.globalSettings = globalSettings
    }

    private enum CodingKeys: String, CodingKey { case version, directories, settings, global, globalSettings }

    /// Files written before settings (or the global layer) existed have no
    /// such field.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        directories = try container.decode([String: GatewayConfig].self, forKey: .directories)
        settings = try container.decodeIfPresent([String: DirectorySettings].self, forKey: .settings) ?? [:]
        global = try container.decodeIfPresent(GatewayConfig.self, forKey: .global)
        globalSettings = try container.decodeIfPresent(DirectorySettings.self, forKey: .globalSettings)
    }

    // MARK: Location

    /// Resolve the default config file location from the environment.
    public static func defaultLocation(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let explicit = environment["NAWA_CONFIG_FILE"], !explicit.isEmpty {
            return URL(fileURLWithPath: explicit)
        }
        let configHome: URL
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            configHome = URL(fileURLWithPath: xdg)
        } else {
            configHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        }
        return configHome.appendingPathComponent("nawa").appendingPathComponent("config.json")
    }

    /// The canonical key under which a directory's configuration is stored.
    public static func key(for directory: URL) -> String {
        directory.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: Load / save

    /// Load the store from `url`. A missing file yields an empty store; a
    /// malformed one throws `AgentConfigStoreError.malformed`, and one from a
    /// newer version `.unsupportedVersion`.
    public static func load(from url: URL = defaultLocation()) throws -> AgentConfigStore {
        guard FileManager.default.fileExists(atPath: url.path) else { return AgentConfigStore() }
        let data = try Data(contentsOf: url)
        let store: AgentConfigStore
        do {
            store = try JSONDecoder().decode(AgentConfigStore.self, from: data)
        } catch {
            throw AgentConfigStoreError.malformed(path: url.path, underlying: error)
        }
        // A newer format may mean fields this build would silently drop on
        // the next save, so refuse it rather than lose the user's settings.
        guard store.version <= currentVersion else {
            throw AgentConfigStoreError.unsupportedVersion(path: url.path, version: store.version)
        }
        return store
    }

    /// Write the store to `url`, creating parent directories as needed. The
    /// file may contain API keys, so it is owner-read/write only from the
    /// moment it exists: written to a 0600 file beside it, then renamed
    /// over it (a write-then-chmod leaves it readable for a moment).
    public func save(to url: URL = defaultLocation()) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)

        let temporary = parent.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw AgentConfigStoreError.writeFailed(path: temporary.path, reason: Self.lastError()) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            unlink(temporary.path)
            throw error
        }
        guard rename(temporary.path, url.path) == 0 else {
            let reason = Self.lastError()
            unlink(temporary.path)
            throw AgentConfigStoreError.writeFailed(path: url.path, reason: reason)
        }
    }

    /// Load the store at `url`, apply `change`, and save it, holding an
    /// exclusive lock on a sibling `.lock` file throughout. Two writers
    /// (a repl's `/config` and `nawa config` in another terminal) would
    /// otherwise each save what they loaded and lose the other's change.
    /// Nothing is saved when `change` throws.
    @discardableResult
    public static func modify<Result>(
        at url: URL = defaultLocation(),
        _ change: (inout AgentConfigStore) throws -> Result
    ) throws -> Result {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let lockPath = url.path + ".lock"
        let lock = open(lockPath, O_RDWR | O_CREAT, 0o600)
        guard lock >= 0 else { throw AgentConfigStoreError.writeFailed(path: lockPath, reason: lastError()) }
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 {
            guard errno == EINTR else { throw AgentConfigStoreError.writeFailed(path: lockPath, reason: lastError()) }
        }
        defer { flock(lock, LOCK_UN) }

        var store = try load(from: url)
        let result = try change(&store)
        try store.save(to: url)
        return result
    }

    private static func lastError() -> String {
        String(cString: strerror(errno))
    }

    // MARK: Per-directory access

    /// The settings saved for `directory` alone (none set when nothing was
    /// saved). What `nawa config settings` shows and what `/config unset`
    /// empties; sessions run with `resolvedSettings(for:)`.
    public func settings(for directory: URL) -> DirectorySettings {
        settings[Self.key(for: directory)] ?? DirectorySettings()
    }

    /// The settings `directory` runs with: its own over the global layer, so
    /// a directory sets what it needs and inherits the rest. The environment
    /// still wins over both (`Settings.resolved`).
    public func resolvedSettings(for directory: URL) -> DirectorySettings {
        (globalSettings ?? DirectorySettings()).overlaid(by: settings(for: directory))
    }

    /// Change the settings at `scope` in place; a scope left with nothing set
    /// is removed from the file.
    public mutating func updateSettings(for scope: ConfigScope, directory: URL, _ change: (inout DirectorySettings) throws -> Void) rethrows {
        switch scope.resolve(for: directory) {
        case .global:
            var values = globalSettings ?? DirectorySettings()
            try change(&values)
            globalSettings = values == DirectorySettings() ? nil : values
        case .directory(let key):
            var values = settings[key] ?? DirectorySettings()
            try change(&values)
            settings[key] = values == DirectorySettings() ? nil : values
        }
    }

    /// Change `directory`'s own settings in place.
    public mutating func updateSettings(for directory: URL, _ change: (inout DirectorySettings) throws -> Void) rethrows {
        try updateSettings(for: ConfigScope.directory, directory: directory, change)
    }

    /// The providers `directory` runs with, if any have been saved for it or
    /// globally: the directory's own when it saved any, else the global layer
    /// (see `AgentCLI.gatewayConfig` for where this sits against
    /// `Gateways.json`).
    public func gatewayConfig(for directory: URL) -> GatewayConfig? {
        directoryConfig(for: directory) ?? globalConfig()
    }

    /// `directory`'s own providers, with the credentials inherited from a
    /// global provider of the same name; nil when it saved none.
    public func directoryConfig(for directory: URL) -> GatewayConfig? {
        guard let own = directories[Self.key(for: directory)], !own.providers.isEmpty else { return nil }
        return own.inheriting(credentialsFrom: global)
    }

    /// The global layer's providers; nil when it has none.
    public func globalConfig() -> GatewayConfig? {
        guard let global, !global.providers.isEmpty else { return nil }
        return global
    }

    /// The providers saved at `scope` alone: a directory's own (credentials
    /// inherited) or the global layer's, no fallback between them.
    public func layerConfig(for scope: ConfigScope, directory: URL) -> GatewayConfig? {
        scope == .global ? globalConfig() : directoryConfig(for: directory)
    }

    /// Add (or replace, by name) a provider at `scope`. When `activate` is
    /// true the provider becomes that scope's active provider.
    public mutating func addProvider(_ provider: ProviderConfig, for scope: ConfigScope, directory: URL, activate: Bool = true) {
        var config: GatewayConfig
        let key = Self.key(for: directory)
        if scope == .global {
            config = global ?? GatewayConfig()
        } else {
            config = directories[key] ?? GatewayConfig()
        }
        if let index = config.providers.firstIndex(where: { $0.name == provider.name }) {
            config.providers[index] = provider
        } else {
            config.providers.append(provider)
        }
        if activate || config.activeProvider == nil {
            config.activeProvider = provider.name
        }
        if scope == .global {
            global = config
        } else {
            directories[key] = config
        }
    }

    /// Add (or replace, by name) a provider for `directory` alone.
    public mutating func addProvider(_ provider: ProviderConfig, for directory: URL, activate: Bool = true) {
        addProvider(provider, for: ConfigScope.directory, directory: directory, activate: activate)
    }

    /// Make the named provider the active one at `scope`.
    public mutating func activateProvider(named name: String, at scope: ConfigScope, directory: URL) throws {
        let key = Self.key(for: directory)
        let config = scope == .global ? global : directories[key]
        guard var config, config.providers.contains(where: { $0.name == name }) else {
            throw AgentConfigStoreError.providerNotFound(name: name, directory: scope == .global ? ConfigScope.globalName : key)
        }
        config.activeProvider = name
        if scope == .global {
            global = config
        } else {
            directories[key] = config
        }
    }

    /// Make the named provider the active one for `directory` alone.
    public mutating func activateProvider(named name: String, for directory: URL) throws {
        try activateProvider(named: name, at: .directory, directory: directory)
    }

    /// Remove the named provider at `scope`. If it was active, the first
    /// remaining provider becomes active; a scope left with no providers is
    /// dropped.
    public mutating func removeProvider(named name: String, at scope: ConfigScope, directory: URL) throws {
        let key = Self.key(for: directory)
        let config = scope == .global ? global : directories[key]
        guard var config, let index = config.providers.firstIndex(where: { $0.name == name }) else {
            throw AgentConfigStoreError.providerNotFound(name: name, directory: scope == .global ? ConfigScope.globalName : key)
        }
        config.providers.remove(at: index)
        if config.activeProvider == name {
            config.activeProvider = config.providers.first?.name
        }
        if scope == .global {
            global = config.providers.isEmpty ? nil : config
        } else {
            directories[key] = config.providers.isEmpty ? nil : config
        }
    }

    /// Remove the named provider from `directory` alone.
    public mutating func removeProvider(named name: String, for directory: URL) throws {
        try removeProvider(named: name, at: .directory, directory: directory)
    }
}

/// Which layer of the config file a change goes to: the global one that every
/// directory falls back on, or one directory's own.
///
/// `nawa config --global …` and the repl's `/config --global …` reach the
/// global layer; without `--global` a change goes to the directory, as it
/// always has. A change to the global layer affects every directory that
/// doesn't override it, so callers say so in their confirmations.
public enum ConfigScope: Sendable, Equatable {
    case directory
    case global

    /// How the global layer is named in messages.
    public static let globalName = "the global layer"

    /// The scope `--global` selects, for one word of `nawa config`.
    public init(global: Bool) {
        self = global ? .global : .directory
    }

    /// Itself with `directory` looked up, which is what the store switches on.
    public func resolve(for directory: URL) -> ResolvedScope {
        self == .global ? .global : .directory(AgentConfigStore.key(for: directory))
    }
}

/// A `ConfigScope` with its directory looked up, so the store can switch on it
/// without knowing about URLs.
public enum ResolvedScope: Sendable, Equatable {
    case directory(String)
    case global
}

extension GatewayConfig {
    /// This (a directory's) config with the credentials a global provider of
    /// the same name *and endpoint* supplies where this one has none: the API
    /// key, and the auth that goes with it (workspace, workload identity).
    /// That is how "the same endpoint, this project's key" is written down
    /// without duplicating the key.
    ///
    /// The endpoint has to match as well as the name: a directory that names
    /// its provider as casually as the global layer does (both "anthropic")
    /// must not be handed a key minted for a different host.
    ///
    /// Only fields a directory provider left nil are taken: it never loosens
    /// or replaces what the directory itself set. A global provider it
    /// doesn't name is not added.
    public func inheriting(credentialsFrom global: GatewayConfig?) -> GatewayConfig {
        guard let global, !global.providers.isEmpty else { return self }
        var resolved = self
        resolved.providers = providers.map { provider in
            guard let source = global.providers.first(where: { $0.isSameEndpoint(as: provider) }) else {
                return provider
            }
            var provider = provider
            provider.apiKey = provider.apiKey ?? source.apiKey
            provider.workspaceID = provider.workspaceID ?? source.workspaceID
            provider.workloadIdentity = provider.workloadIdentity ?? source.workloadIdentity
            return provider
        }
        return resolved
    }
}

extension ProviderConfig {
    /// Whether this provider and `other` name the same endpoint: same name,
    /// same wire API, same base URL. `api: nil` means OpenAI, so it matches a
    /// provider that says so explicitly; a trailing slash is not a different
    /// host.
    func isSameEndpoint(as other: ProviderConfig) -> Bool {
        name == other.name
            && (api ?? .openAI) == (other.api ?? .openAI)
            && baseURL.absoluteString.trimmingTrailingSlashes
                == other.baseURL.absoluteString.trimmingTrailingSlashes
    }
}

extension String {
    var trimmingTrailingSlashes: String {
        var trimmed = self
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }
}

/// What `nawa config set` saves for one directory: the agent loop's
/// settings (`LoopSettings`, the contract other programs use too) and the
/// CLI's own. Nil means "not set": the default, or the environment, decides.
///
/// In the file, the loop's fields sit next to the CLI's, not nested:
/// `{ "compact_at": 600000, "skills": false }`.
public struct DirectorySettings: Codable, Sendable, Equatable {
    public var loop: LoopSettings
    /// Offer skills to the model.
    public var skills: Bool?
    /// Include the project's skills, not only the user's.
    public var projectSkills: Bool?
    /// Record sessions as journals.
    public var sessions: Bool?
    /// Where journals go.
    public var sessionsDirectory: String?
    /// `serve`: unload a session idle this long.
    public var sessionIdleMinutes: Double?

    public init(
        loop: LoopSettings = LoopSettings(),
        skills: Bool? = nil,
        projectSkills: Bool? = nil,
        sessions: Bool? = nil,
        sessionsDirectory: String? = nil,
        sessionIdleMinutes: Double? = nil
    ) {
        self.loop = loop
        self.skills = skills
        self.projectSkills = projectSkills
        self.sessions = sessions
        self.sessionsDirectory = sessionsDirectory
        self.sessionIdleMinutes = sessionIdleMinutes
    }

    private enum CodingKeys: String, CodingKey {
        case skills
        case projectSkills = "project_skills"
        case sessions
        case sessionsDirectory = "sessions_dir"
        case sessionIdleMinutes = "session_idle_minutes"
    }

    // The loop's fields are read from and written to the same JSON object.
    public init(from decoder: any Decoder) throws {
        loop = try LoopSettings(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        skills = try container.decodeIfPresent(Bool.self, forKey: .skills)
        projectSkills = try container.decodeIfPresent(Bool.self, forKey: .projectSkills)
        sessions = try container.decodeIfPresent(Bool.self, forKey: .sessions)
        sessionsDirectory = try container.decodeIfPresent(String.self, forKey: .sessionsDirectory)
        sessionIdleMinutes = try container.decodeIfPresent(Double.self, forKey: .sessionIdleMinutes)
    }

    public func encode(to encoder: any Encoder) throws {
        try loop.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(skills, forKey: .skills)
        try container.encodeIfPresent(projectSkills, forKey: .projectSkills)
        try container.encodeIfPresent(sessions, forKey: .sessions)
        try container.encodeIfPresent(sessionsDirectory, forKey: .sessionsDirectory)
        try container.encodeIfPresent(sessionIdleMinutes, forKey: .sessionIdleMinutes)
    }

    /// These settings with every field `other` sets replacing this one's.
    public func overlaid(by other: DirectorySettings) -> DirectorySettings {
        DirectorySettings(
            loop: loop.overlaid(by: other.loop),
            skills: other.skills ?? skills,
            projectSkills: other.projectSkills ?? projectSkills,
            sessions: other.sessions ?? sessions,
            sessionsDirectory: other.sessionsDirectory ?? sessionsDirectory,
            sessionIdleMinutes: other.sessionIdleMinutes ?? sessionIdleMinutes
        )
    }
}

public enum AgentConfigStoreError: Error, LocalizedError, Sendable {
    case malformed(path: String, underlying: any Error)
    case providerNotFound(name: String, directory: String)
    case unsupportedVersion(path: String, version: Int)
    case writeFailed(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .malformed(let path, let underlying):
            return "config file at \(path) is not valid: \(underlying)"
        case .providerNotFound(let name, let directory):
            return "no provider named \"\(name)\" is configured for \(directory)"
        case .unsupportedVersion(let path, let version):
            return "config file at \(path) is version \(version); this nawa reads up to \(AgentConfigStore.currentVersion). Upgrade nawa."
        case .writeFailed(let path, let reason):
            return "could not write \(path): \(reason)"
        }
    }
}
