import IslandCore
import Foundation
import os

/// A session whose last turn did not stop when cancelled. Its late output must not reach a new turn, so the caller
/// starts a new session.
struct SessionRetired: LocalizedError {
    var errorDescription: String? { "The agent didn't stop its last answer, so a new session is needed." }
}

struct AgentError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One agent process speaking the Agent Client Protocol over its stdin and stdout. Started through the user's login
/// shell, so an app launched by launchd sees the same PATH, npx and ssh config as a terminal. Messages are read in
/// order on one loop; each request waits for its own answer.
actor ACPClient {
    typealias UpdateHandler = @Sendable (SessionUpdate) -> Void
    typealias PermissionHandler = @Sendable (PermissionRequest) async -> String?

    nonisolated let name: String
    private let process = Process()
    private let input = Pipe()
    private var pending: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    private var nextID = 1
    private var updates: [String: UpdateHandler] = [:]
    private var permissions: [String: PermissionHandler] = [:]
    /// The request id of the prompt running in each session. A newer prompt cancels it and waits for it to end.
    private var prompting: [String: Int] = [:]
    /// Sessions whose turn ignored a cancel.
    private var retired: Set<String> = []
    private var lastActivity = Instant.now
    private var stderrTail: [String] = []
    private(set) var exited = false
    /// What the agent said it can do at `initialize`.
    private(set) var abilities = AgentAbilities()
    /// Told once when the agent stops, whoever stopped it.
    private let onExit: (@Sendable () -> Void)?
    private var exitTold = false
    private static let log = Logger(subsystem: "dev.hermes-island.app", category: "agent")

    /// Starts the process. Nothing is sent until `initialize`.
    init(name: String, shellCommand: String, cwd: URL, onExit: (@Sendable () -> Void)? = nil) throws {
        self.name = name
        self.onExit = onExit
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-lc", shellCommand]
        process.currentDirectoryURL = cwd
        let output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let (messages, sink) = AsyncStream.makeStream(of: RPCMessage?.self)
        let framer = OSAllocatedUnfairLock(initialState: LineFramer())
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                sink.yield(nil)
                sink.finish()
                return
            }
            for line in framer.withLock({ $0.push(data) }) {
                if let message = RPCMessage.parse(line) { sink.yield(message) }
            }
        }
        let tail = OSAllocatedUnfairLock(initialState: [String]())
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return handle.readabilityHandler = nil }
            let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
            tail.withLock { $0 = Array(($0 + lines).suffix(8)) }
        }
        process.terminationHandler = { [weak self] _ in
            Task { await self?.closed(stderr: tail.withLock { $0 }) }
        }
        try process.run()
        Task { [weak self] in
            for await message in messages {
                guard let self else { return }
                if let message { await self.receive(message) } else { await self.closed(stderr: tail.withLock { $0 }) }
            }
        }
    }

    var isAlive: Bool { !exited && process.isRunning }

    /// When the agent last had nothing to do: nil while a request waits on it.
    var idleSince: Instant? { pending.isEmpty ? lastActivity : nil }

    /// What the agent last wrote to stderr, to say why it stopped.
    var lastError: String? { stderrTail.last { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }

    func request(_ method: String, _ params: JSONValue, timeout: Double = 60) async throws -> JSONValue {
        try await request(method, params, timeout: timeout, id: claimID())
    }

    private func claimID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    private func request(_ method: String, _ params: JSONValue, timeout: Double, id: Int) async throws -> JSONValue {
        guard isAlive else { throw AgentError("\(name) isn't running.") }
        lastActivity = .now
        let name = self.name
        let timer = Task { [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            await self?.fail(id, AgentError("\(name) took more than \(Int(timeout)) seconds to answer."))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            write(RPCMessage.request(id: id, method: method, params: params))
        }
    }

    func notify(_ method: String, _ params: JSONValue) { write(RPCMessage.notification(method: method, params: params)) }

    /// Whether the agent still answers within `seconds`. It is asked for a method no agent offers, which a live one turns
    /// down at once; a link that died while the Mac slept answers nothing.
    func answers(within seconds: Double) async -> Bool {
        do { _ = try await request(Standby.checkMethod, .object([:]), timeout: seconds) } catch is RPCError {} catch { return false }
        return true
    }

    func initialize() async throws {
        abilities = AgentAbilities.parse(try await request("initialize", ACP.initialize(version: Self.version), timeout: 45))
    }

    func newSession(cwd: String, meta: JSONValue? = nil, mcpServers: [JSONValue] = []) async throws -> SessionInfo {
        let result = try await request("session/new", ACP.newSession(cwd: cwd, meta: meta, mcpServers: mcpServers), timeout: 45)
        guard let info = SessionInfo.parse(result) else { throw AgentError("\(name) didn't open a session.") }
        return info
    }

    /// Opens a stored session again with the method the agent offers. The agent may send the session's history back as
    /// updates first, which nothing here listens for, so none of it reaches a turn. Throws when the agent can't or won't.
    func reopenSession(_ id: String, cwd: String, mcpServers: [JSONValue] = []) async throws -> ReopenAnswer {
        guard let method = abilities.reopenMethod else { throw AgentError("\(name) can't open an earlier session.") }
        let result = try await request(method, ACP.reopenSession(id, cwd: cwd, mcpServers: mcpServers), timeout: 60)
        return ReopenAnswer.read(result, method: method, asked: id)
    }

    /// A session that ignored a cancel, and so takes no more turns.
    func isRetired(_ session: String) -> Bool { retired.contains(session) }

    func set(_ choice: ConfigChoice, session: String) async throws {
        let call = ACP.set(choice, session: session)
        _ = try await request(call.method, call.params, timeout: 30)
    }

    /// Streams the reply into `onUpdate` and returns the stop reason. `onPermission` answers the agent's questions. A
    /// prompt still running in the session is cancelled first, and its last updates still go to its own handlers.
    func prompt(_ text: String, session: String, timeout: Double, onUpdate: @escaping UpdateHandler,
                onPermission: @escaping PermissionHandler) async throws -> String {
        await supersede(session)
        if retired.contains(session) { throw SessionRetired() }
        let id = claimID()
        prompting[session] = id
        updates[session] = onUpdate
        permissions[session] = onPermission
        defer {
            if prompting[session] == id {
                prompting[session] = nil
                updates[session] = nil
                permissions[session] = nil
            }
        }
        let result = try await request("session/prompt", ACP.prompt(text, session: session), timeout: timeout, id: id)
        return result["stopReason"]?.string ?? "end_turn"
    }

    /// Asks the agent to stop the prompt running in the session, if one is, and gives it 3 s to answer that prompt.
    /// `retiring` also keeps the session from taking another prompt, for one that must not be trusted again.
    func cancel(session: String, retiring: Bool = false) async {
        if retiring { retired.insert(session) }
        guard let running = prompting[session] else { return }
        notify("session/cancel", ACP.cancel(session: session))
        for _ in 0..<150 where prompting[session] == running { try? await Task.sleep(for: .milliseconds(20)) }
        guard prompting[session] == running else { return }
        retired.insert(session)
        prompting[session] = nil
        updates[session] = nil
        permissions[session] = nil
        fail(running, CancellationError())
    }

    private func supersede(_ session: String) async {
        while prompting[session] != nil { await cancel(session: session) }
    }

    func terminate() { process.stop() }

    private func write(_ message: JSONValue) {
        guard isAlive else { return }
        do { try input.fileHandleForWriting.write(contentsOf: LineFramer.frame(message)) } catch { exited = true }
    }

    private func fail(_ id: Int, _ error: any Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func receive(_ message: RPCMessage) async {
        lastActivity = .now
        switch message {
        case .response(let id, let result):
            guard let number = id.number, let continuation = pending.removeValue(forKey: Int(number)) else { return }
            switch result {
            case .success(let value): continuation.resume(returning: value)
            case .failure(let error): continuation.resume(throwing: error)
            }
        case .notification("session/update", let params):
            guard let (session, update) = SessionUpdate.parse(params) else { return }
            updates[session]?(update)
        case .notification:
            break
        case .request(let id, "session/request_permission", let params):
            guard let request = PermissionRequest.parse(id: id, params: params) else {
                return write(RPCMessage.error(id: id, code: -32602, message: "unreadable permission request"))
            }
            guard let ask = permissions[request.session] else {
                return write(RPCMessage.result(id: id, ACP.permissionAnswer(optionID: request.rejection?.id)))
            }
            Task {
                let choice = await ask(request)
                self.write(RPCMessage.result(id: id, ACP.permissionAnswer(optionID: choice)))
            }
        case .request(let id, let method, _):
            write(RPCMessage.error(id: id, code: RPCError.methodNotFound, message: "Hermes Island doesn't offer \(method)"))
        }
    }

    /// Called when stdout closes and when the process exits, whichever comes first; the second call finds nothing to do.
    private func closed(stderr: [String]) {
        // Told after `exited` is set, so whoever hears it finds the agent stopped.
        defer {
            if exited, !exitTold {
                exitTold = true
                onExit?()
            }
        }
        guard !exited || !pending.isEmpty else { return }
        exited = true
        stderrTail = stderr
        let reason = stderr.last.map { ": \($0)" } ?? ""
        Self.log.info("\(self.name, privacy: .public) stopped\(reason, privacy: .public)")
        for continuation in pending.values { continuation.resume(throwing: AgentError("\(name) stopped\(reason)")) }
        pending = [:]
    }

    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
}

/// Keeps each agent the user has talked with running, so the next talk skips its start-up.
/// An agent with no request for 30 minutes is stopped, never one still answering; a dead one is started again on the
/// next request. The talk's own agent is kept ready instead, with its session open: see `keepReady`.
@MainActor final class AgentPool {
    let idleLimit: Double

    struct Warm {
        var client: ACPClient
        var command: String
    }

    /// The agent's own settings and models as its last session reported them, for the settings page's menus.
    private(set) var catalogs: [String: SessionInfo] = [:]
    var onCatalog: ((String) -> Void)?
    private var warm: [String: Warm] = [:]
    private var starting: [String: Task<ACPClient, any Error>] = [:]
    /// Which start is current for each agent. A start that finishes after it was stopped or replaced is not.
    private var startTokens: [String: UUID] = [:]
    private var reaper: Task<Void, Never>?
    let workingDirectory: URL
    private let log = Logger(subsystem: "dev.hermes-island.app", category: "agent")

    /// `threadsAt` is the file that remembers each agent's last talk; with none, only for as long as the process runs.
    init(idleLimit: Double = 30 * 60, threadsAt: URL? = nil) {
        self.idleLimit = idleLimit
        threads = TalkThreadStore(url: threadsAt)
        workingDirectory = FileManager.default.temporaryDirectory.appending(path: "HermesIsland-agent", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
    }

    /// Set by the app: what a talk adds to an agent's session besides its own settings, such as T3 Code's tools.
    var talkExtras: (@Sendable (AgentConnection) async -> TalkExtras?)?

    /// What a talk's session was set up with, so a later talk can use it as it stands while that is still what it wants.
    private struct TalkSetup: Equatable {
        var options: [ConfigChoice]
        var servers: [JSONValue]
        var extraOptions: [ConfigChoice]
    }

    /// The session the last talk used, still open in the running agent: a talk that starts while it is takes it at once.
    private struct LiveTalk {
        var client: ACPClient
        var id: String
        var setup: TalkSetup
        var extras: TalkExtras?
    }
    private var liveTalks: [String: LiveTalk] = [:]
    /// The session each agent's last talk ended in, which the next talk picks up.
    let threads: TalkThreadStore

    /// The next talk with this agent starts a new conversation, not the last one's.
    func startOver(_ agentID: String) {
        threads.forget(agentID)
        liveTalks[agentID] = nil
    }

    // MARK: Standby

    /// The agent kept ready for the next talk.
    private var standby: AgentConnection?
    /// Getting the standby ready: its start and its session's opening. A talk that starts meanwhile waits for it.
    private var readying: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    /// Times in a row the standby stopped or failed to start, for the wait before the next try.
    private var standbyFailures = 0

    /// Keeps `agent` running with its talk session open, so a double tap doesn't wait for the agent to start and the
    /// session to open. It is kept past `idleLimit`, and started again when it stops, after a wait that grows while it
    /// keeps failing, as when the other Mac is asleep. Nil keeps none; the agent then goes after `idleLimit` like any other.
    func keepReady(_ agent: AgentConnection?) {
        if agent != standby {
            standby = agent
            standbyFailures = 0
            retry?.cancel()
            retry = nil
        }
        ready()
    }

    /// Gets the standby ready now, unless it is already being got ready. Cheap when it is ready: a session still open is
    /// used as it is, after a check that an agent idle for a while still answers, so after the Mac wakes a link that died
    /// while it slept is replaced now, not when the next talk finds it.
    func ready() {
        guard let agent = standby, readying == nil else { return }
        retry?.cancel()
        retry = nil
        readying = Task { [weak self] in
            guard let self else { return }
            let started = Instant.now
            do {
                let client = try await self.client(for: agent)
                // An agent that opens each talk in a new session gets only its start done ahead: a session made now
                // would be one the talk doesn't use.
                if agent.continuesTalks, await client.abilities.continues {
                    _ = try await self.openTalkSession(agent, fresh: false, started: nil)
                }
                self.standbyFailures = 0
                self.log.info("\(agent.name, privacy: .public) ready for the next talk in \(Instant.now - started, format: .fixed(precision: 2)) s")
            } catch {
                self.standbyFailures += 1
                self.log.error("\(agent.name, privacy: .public) isn't ready for the next talk: \(error.localizedDescription, privacy: .public)")
                self.retryStandby()
            }
            self.readying = nil
        }
    }

    /// Waits for the standby to be ready, or to fail to be.
    func whenReady() async { await readying?.value }

    private func retryStandby() {
        guard let agent = standby, retry == nil else { return }
        let wait = Standby.retryDelay(afterFailures: standbyFailures)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self, self.standby?.id == agent.id else { return }
            self.retry = nil
            self.ready()
        }
    }

    /// An agent's process ended. The standby's is started again, unless it was stopped on purpose, which removed it.
    private func exited(_ agentID: String) async {
        guard let entry = warm[agentID] else { return }
        guard !(await entry.client.isAlive), warm[agentID]?.client === entry.client else { return }
        warm[agentID] = nil
        liveTalks[agentID] = nil
        guard standby?.id == agentID, readying == nil else { return }
        standbyFailures += 1
        log.info("\(entry.client.name, privacy: .public) stopped; starting it again in \(Standby.retryDelay(afterFailures: self.standbyFailures), format: .fixed(precision: 0)) s")
        retryStandby()
    }

    /// Whether a talk with this agent would pick up a conversation now.
    func hasConversation(_ agent: AgentConnection) -> Bool { agent.continuesTalks && threads.session(for: agent) != nil }

    /// A session for a live talk, with the agent's live-talk options, such as a quicker model. For an agent set to carry
    /// on, that is the session the last talk ended in, opened again, so the talk is one long conversation; with none to
    /// open again, or an agent that can't, a new one, as every talk used to be. `fresh` skips the old one, for a session
    /// that can't be trusted any more. An option the agent turns down leaves its own default, so the talk still starts. The
    /// session starts in the pool's scratch folder, in no project. When the app has extras for the agent, such as T3
    /// Code's tools, they go on the session first; if the agent turns any of them down, the talk starts without them, since
    /// the tools are only safe with the options that come with. `continued` says the session is an earlier one.
    /// `started` is called once the agent is running, for the talk's clock.
    func talkSession(_ agent: AgentConnection, fresh: Bool = false, started: (@MainActor () -> Void)? = nil)
        async throws -> (client: ACPClient, id: String, extras: TalkExtras?, continued: Bool) {
        // The standby is being got ready: the talk takes what that opens, instead of opening a second session beside it.
        if !fresh, standby?.id == agent.id, let readying { await readying.value }
        return try await openTalkSession(agent, fresh: fresh, started: started)
    }

    private func openTalkSession(_ agent: AgentConnection, fresh: Bool, started: (@MainActor () -> Void)?)
        async throws -> (client: ACPClient, id: String, extras: TalkExtras?, continued: Bool) {
        async let wanted = talkExtras?(agent)
        let client = try await client(for: agent)
        started?()
        let cwd = agent.sessionDirectory(local: workingDirectory.path)
        let extras = await wanted
        if fresh { startOver(agent.id) }
        let wantedSetup = TalkSetup(options: agent.talkOptions, servers: extras?.servers ?? [], extraOptions: extras?.options ?? [])
        let abilities = await client.abilities
        let plan = TalkOpen.plan(continues: agent.continuesTalks, abilities: abilities, remembered: threads.session(for: agent))
        if case .resume(let remembered) = plan {
            // Still open in this agent, with what the talk wants on it: nothing to ask.
            if let live = liveTalks[agent.id], live.client === client, live.id == remembered, live.setup == wantedSetup,
               !(await client.isRetired(live.id)) {
                log.info("\(agent.name, privacy: .public) talk goes on in session \(live.id, privacy: .public), still open")
                return (client, live.id, live.extras, true)
            }
            if let opened = await reopen(remembered, agent: agent, client: client, cwd: cwd, extras: extras) {
                threads.remember(opened.id, for: agent)
                liveTalks[agent.id] = LiveTalk(client: client, id: opened.id, setup: wantedSetup, extras: opened.extras)
                return (client, opened.id, opened.extras, opened.continued)
            }
        }
        var info: SessionInfo?
        if let extras {
            do {
                let session = try await client.newSession(cwd: cwd, mcpServers: extras.servers)
                for choice in extras.options { try await client.set(choice, session: session.id) }
                info = session
            } catch {
                log.error("\(agent.name, privacy: .public) wouldn't take the talk's extras: \(error.localizedDescription, privacy: .public)")
            }
        }
        let session: SessionInfo
        if let info { session = info } else { session = try await client.newSession(cwd: cwd) }
        remember(session, for: agent.id)
        await applyTalkOptions(agent, client: client, session: session.id, spared: info == nil ? [] : extras?.options ?? [])
        let applied = info == nil ? nil : extras
        if agent.continuesTalks, abilities.continues {
            threads.remember(session.id, for: agent)
            liveTalks[agent.id] = LiveTalk(client: client, id: session.id, setup: wantedSetup, extras: applied)
        }
        return (client, session.id, applied, false)
    }

    /// The agent's live-talk options, which the extras' own options must not be undone by: a saved mode=auto would let a
    /// T3 Code thread start with no question.
    private func applyTalkOptions(_ agent: AgentConnection, client: ACPClient, session: String, spared: [ConfigChoice]) async {
        for choice in ConfigChoice.sparing(spared, from: agent.talkOptions) {
            do { try await client.set(choice, session: session) } catch {
                log.error("\(agent.name, privacy: .public) turned down a live-talk option: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The remembered session opened again with the talk's extras and options. Nil when the agent can't, or won't take the
    /// extras with it, so the caller opens a new session and the conversation starts over there.
    private func reopen(_ id: String, agent: AgentConnection, client: ACPClient, cwd: String, extras: TalkExtras?)
        async -> (id: String, extras: TalkExtras?, continued: Bool)? {
        do {
            let answer = try await client.reopenSession(id, cwd: cwd, mcpServers: extras?.servers ?? [])
            let session: SessionInfo, continued: Bool
            switch answer {
            case .same(let info): (session, continued) = (info, true)
            case .replaced(let info):
                log.info("\(agent.name, privacy: .public) no longer has session \(id, privacy: .public); the talk starts a new conversation in \(info.id, privacy: .public)")
                (session, continued) = (info, false)
            case .missing:
                log.info("\(agent.name, privacy: .public) no longer has session \(id, privacy: .public); the talk starts a new conversation")
                return nil
            }
            if let extras { for choice in extras.options { try await client.set(choice, session: session.id) } }
            remember(session, for: agent.id)
            await applyTalkOptions(agent, client: client, session: session.id, spared: extras?.options ?? [])
            log.info("\(agent.name, privacy: .public) talk \(continued ? "goes on" : "starts", privacy: .public) in session \(session.id, privacy: .public)")
            return (session.id, extras, continued)
        } catch {
            log.error("\(agent.name, privacy: .public) wouldn't open session \(id, privacy: .public) again: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Stops an agent, for a changed command or a Test that should start it fresh.
    func stop(_ agentID: String) {
        starting[agentID]?.cancel()
        starting[agentID] = nil
        startTokens[agentID] = nil
        liveTalks[agentID] = nil
        guard let entry = warm.removeValue(forKey: agentID) else { return }
        Task { await entry.client.terminate() }
    }

    func stopAll() {
        keepReady(nil)
        for id in Array(warm.keys) { stop(id) }
    }

    private func remember(_ info: SessionInfo, for id: String) {
        guard catalogs[id] != info else { return }
        catalogs[id] = info
        onCatalog?(id)
    }

    /// Starts the agent, if it isn't running, so a talk about to begin, such as a call back that is ringing, opens its
    /// session sooner. A failure is left for the talk to report.
    func warmUp(_ agent: AgentConnection) {
        Task { _ = try? await client(for: agent) }
    }

    /// The running client, or a new one when there is none, it died, it no longer answers, or its command changed.
    private func client(for agent: AgentConnection) async throws -> ACPClient {
        let command = agent.shellCommand
        if let entry = warm[agent.id] {
            if entry.command == command, await entry.client.isAlive, await answers(entry.client) { return entry.client }
            stop(agent.id)
        }
        if let task = starting[agent.id] { return try await task.value }
        let cwd = workingDirectory, started = Instant.now, token = UUID()
        // Every caller waiting on this start finds the agent in `warm` once it resolves, so the entry is made here.
        let task = Task { () throws -> ACPClient in
            defer {
                if startTokens[agent.id] == token {
                    starting[agent.id] = nil
                    startTokens[agent.id] = nil
                }
            }
            let id = agent.id
            let client = try ACPClient(name: agent.name, shellCommand: agent.launchCommand, cwd: cwd, onExit: { [weak self] in
                Task { @MainActor in await self?.exited(id) }
            })
            do {
                try await client.initialize()
            } catch {
                let detail = await client.lastError
                await client.terminate()
                throw AgentError(Self.explain(agent: agent.name, error: error, stderr: detail))
            }
            guard startTokens[agent.id] == token else {
                await client.terminate()
                throw AgentError("\(agent.name) was stopped while it started.")
            }
            log.info("\(agent.name, privacy: .public) started in \(Instant.now - started, format: .fixed(precision: 2)) s")
            warm[agent.id] = Warm(client: client, command: command)
            scheduleReaper()
            return client
        }
        starting[agent.id] = task
        startTokens[agent.id] = token
        return try await task.value
    }

    /// Whether a client idle for a while still answers. One in use, or used just now, is taken as it is.
    private func answers(_ client: ACPClient) async -> Bool {
        guard let idle = await client.idleSince, Instant.now - idle > Standby.checkAfterIdle else { return true }
        let alive = await client.answers(within: Standby.checkTimeout)
        if !alive { log.info("\(client.name, privacy: .public) didn't answer after \(Int(Instant.now - idle)) s idle; starting it again") }
        return alive
    }

    private static func explain(agent: String, error: any Error, stderr: String?) -> String {
        if let stderr, stderr.contains("command not found") || stderr.contains("not found") {
            return "\(agent) isn't installed, or isn't on your shell's PATH."
        }
        return "\(agent) didn't start: \(stderr ?? error.localizedDescription)"
    }

    /// A check every minute, or every half limit when that is shorter, only while some agent is running, so an idle
    /// app with no agents does no work.
    private func scheduleReaper() {
        guard reaper == nil else { return }
        reaper = Task { [weak self] in
            while true {
                guard let limit = self?.idleLimit else { return }
                try? await Task.sleep(for: .seconds(min(60, limit / 2)))
                guard let self, await self.reap() else { return }
            }
        }
    }

    /// Stops each agent with no request for `idleLimit`, except the one kept ready. False once none is left running.
    private func reap() async -> Bool {
        for (id, entry) in warm where id != standby?.id {
            guard let idle = await entry.client.idleSince, Instant.now - idle > idleLimit, warm[id]?.client === entry.client else { continue }
            log.info("\(entry.client.name, privacy: .public) stopped after \(Int(self.idleLimit)) s with no request")
            stop(id)
        }
        guard warm.isEmpty else { return true }
        reaper = nil
        return false
    }
}
