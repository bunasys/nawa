import AgentCore

/// What a chat UI needs from the agent, passed in as values so `AgentTUI`
/// never imports `AgentLoop` and can be driven by scripted event streams
/// in tests.
public struct ChatSession: Sendable {
    /// Starts one run; ending the stream early cancels it.
    public var send: @Sendable (String) -> AsyncThrowingStream<AgentEvent, any Error>
    /// Starts a fresh conversation (`/clear`).
    public var reset: @Sendable () -> Void
    /// Takes the prompt a model declined in the last run out of the
    /// conversation; false when there is none (`AgentLoop.removeDeclinedRequest`).
    public var removeDeclinedRequest: @Sendable () -> Bool
    /// Facts shown once at startup.
    public var header: SessionHeader
    /// Context-fill denominator (the compaction threshold), if any. Read
    /// each time it is shown, since `/config` can change it.
    public var contextLimit: Int? { currentContextLimit() }
    private var currentContextLimit: @Sendable () -> Int?
    /// Runs `/config` with the words after it and returns the lines to
    /// show; nil when this session has no settings to change.
    public var configure: (@Sendable ([String]) -> [String])?
    /// Names of the tools the agent can call (`/tools`).
    public var tools: [String]
    /// What `/model` has to say: the ids the provider advertises, which one
    /// is in use now, and why there are no ids yet.
    public var models: @Sendable () -> ModelChoices
    /// Switches the session's model and returns the line to show; nil goes
    /// back to the provider's own choice. Nil itself when this session can't
    /// switch models.
    public var selectModel: (@Sendable (String?) -> [String])?
    /// The one line that says what the session is running now, after a
    /// model or effort change; nil when the session can't tell.
    public var effortNote: (@Sendable () -> String?)?
    /// The conversation so far, for a resumed session (`repl --resume`):
    /// its last prompts are shown under the header.
    public var history: [Message]

    public init(
        header: SessionHeader,
        contextLimit: Int? = nil,
        tools: [String] = [],
        history: [Message] = [],
        send: @escaping @Sendable (String) -> AsyncThrowingStream<AgentEvent, any Error>,
        reset: @escaping @Sendable () -> Void = {},
        removeDeclinedRequest: @escaping @Sendable () -> Bool = { false },
        liveContextLimit: (@Sendable () -> Int?)? = nil,
        configure: (@Sendable ([String]) -> [String])? = nil,
        models: (@Sendable () -> ModelChoices)? = nil,
        selectModel: (@Sendable (String?) -> [String])? = nil,
        effortNote: (@Sendable () -> String?)? = nil
    ) {
        self.header = header
        self.currentContextLimit = liveContextLimit ?? { contextLimit }
        self.configure = configure
        self.tools = tools
        self.history = history
        self.send = send
        self.reset = reset
        self.removeDeclinedRequest = removeDeclinedRequest
        self.models = models ?? { ModelChoices(ids: header.model.map { [$0] } ?? [], current: header.model) }
        self.selectModel = selectModel
        self.effortNote = effortNote
    }
}

/// What `/model` lists: the provider's models, the one in use, and why the
/// list may be missing (still asking, or the provider wouldn't say).
public struct ModelChoices: Sendable, Equatable {
    /// Model ids the provider advertises; empty when there are none to show.
    public var ids: [String]
    /// The model in use; nil is the provider's own choice.
    public var current: String?
    /// Why `ids` is empty, if it is (`still asking…`, `could not list…`).
    public var problem: String?

    public init(ids: [String] = [], current: String? = nil, problem: String? = nil) {
        self.ids = ids
        self.current = current
        self.problem = problem
    }
}
