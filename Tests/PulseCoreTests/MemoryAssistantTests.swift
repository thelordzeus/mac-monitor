import Foundation
import Testing

@testable import PulseCore

struct MemoryAssistantTests {
  static let gib = 1_073_741_824.0
  static let reading = MemoryQuestionContext.Reading(
    total: 16 * gib, used: 13 * gib, available: 3 * gib, apps: 8 * gib, wired: 2 * gib,
    compressed: gib, reserved: 2 * gib, cached: 2 * gib, free: gib, swap: gib / 2, pressure: .elevated)

  @Test func contextBoundsRankingAndUsesOnlyAllowedFields() throws {
    let apps = (1...10).map {
      MemoryQuestionContext.AppFootprint(name: "Example App \($0)", bytes: Double($0) * Self.gib, processCount: $0)
    }
    let target = MemoryQuestionContext.AppFootprint(
      name: "/private/synthetic/workspace/Example Draft.pdf --open", bytes: Self.gib, processCount: 8)
    let context = MemoryQuestionContext(
      reading: Self.reading, topApps: apps,
      target: .app(target, processBytes: (1...8).map { Double($0) * 1_048_576 }, includesRestrictedProcesses: true))
    let request = try MemoryQuestion(question: "  Explain this. ", context: context)
    let payload = try JSONDecoder().decode([String: String].self, from: request.encoded())

    #expect(payload == ["question": "Explain this.", "memory_readings": context.summary])
    #expect(context.summary.contains("13312 MiB used of 16384 MiB, 3072 MiB available"))
    #expect(context.summary.contains("Memory pressure: Elevated · Swap used: 512 MiB"))
    #expect(context.summary.contains("Example App 10"))
    #expect(context.summary.contains("Example App 7"))
    #expect(!context.summary.contains("Example App 6"))
    #expect(context.summary.contains("Selected app: Unnamed app"))
    #expect(context.summary.contains("8 MiB, 7 MiB, 6 MiB, 5 MiB"))
    #expect(context.summary.contains("restricted readings"))
    #expect(!context.summary.contains("Example Draft.pdf"))
    #expect(!context.summary.contains("--open"))
    #expect(!context.summary.contains("/private"))
  }

  @Test func questionsAndFollowUpsAreBoundedAndPreparedExplicitly() throws {
    let context = MemoryQuestionContext(reading: Self.reading, topApps: [], target: .unavailable)
    #expect(context.summary.contains("selected app is absent"))
    let previous = MemoryQuestion.Exchange(question: "First question", reply: "First answer")
    let followUp = try MemoryQuestion(question: "Next question", context: context, previous: previous)
    let payload = try JSONDecoder().decode([String: String].self, from: followUp.encoded())
    #expect(payload["previous_question"] == previous.question)
    #expect(payload["previous_reply"] == previous.reply)
    #expect(throws: MemoryAssistantError.emptyQuestion) {
      try MemoryQuestion(question: " \n ", context: context)
    }
    #expect(throws: MemoryAssistantError.questionTooLong) {
      try MemoryQuestion(question: String(repeating: "é", count: 501), context: context)
    }
    #expect(throws: MemoryAssistantError.questionTooLong) {
      try MemoryQuestion(
        question: "Next", context: context,
        previous: .init(question: "First", reply: String(repeating: "x", count: 6001)))
    }
  }

  @Test func invocationIsExplicitAndUsesAnEnvironmentAllowlist() {
    let executable = URL(fileURLWithPath: "/example/bin/codex")
    let directory = URL(fileURLWithPath: "/private/tmp/mac-pulse-fixture")
    let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    let authFile = URL(fileURLWithPath: "/example/.codex/auth.json")
    let invocation = CodexMemoryAssistant.invocation(
      executable, sandbox: sandbox, directory: directory, authFile: authFile, stage: .session)
    #expect(invocation.executable == sandbox)
    #expect(invocation.directory == directory)
    #expect(invocation.input == CodexMemoryConversation.initialization)
    for argument in [
      "app-server", "--stdio", "--strict-config", "approval_policy=\"never\"",
      "cli_auth_credentials_store=\"file\"", "mcp_servers={}", "web_search=\"disabled\"",
      "shell_tool", "hooks", "plugins", "apps", "include_environment_context=false",
    ] {
      #expect(invocation.arguments.contains(argument))
    }
    #expect(!invocation.arguments.contains { $0.hasPrefix("forced_login_method") })
    #expect(Set(invocation.environment.keys) == [
      "HOME", "CODEX_HOME", "TMPDIR", "PATH", "LANG", "TZ", "TERM", "CODEX_REFRESH_TOKEN_URL_OVERRIDE",
    ])
    #expect(invocation.environment["HOME"] == directory.path)
    #expect(invocation.environment["CODEX_HOME"] == directory.path)
    #expect(invocation.environment["CODEX_REFRESH_TOKEN_URL_OVERRIDE"] == "")
    #expect(invocation.timeout == 60)
  }

  @Test func accountEligibilityRequiresPersonalChatGPTAndStandardRouting() throws {
    let fixture = try RPCFixture()
    defer { fixture.cleanUp() }
    let accepted = RPCFixture.account
    for rejected in [
      accepted.replacingOccurrences(of: "\"pro\"", with: "\"enterprise\""),
      accepted.replacingOccurrences(of: "\"pro\"", with: "\"unknown\""),
      accepted.replacingOccurrences(of: "https://chatgpt.com", with: "https://example.invalid"),
      accepted.replacingOccurrences(of: "NO_CONSTRAINT", with: "us"),
      accepted.replacingOccurrences(of: "\"requiresOpenaiAuth\":true", with: "\"requiresOpenaiAuth\":false"),
    ] {
      var session = try fixture.initialized()
      #expect(throws: MemoryAssistantError.unsupportedAccount) { try session.receive(Data(rejected.utf8), diagnostics: Data()) }
    }
    var keyed = try fixture.initialized()
    #expect(throws: MemoryAssistantError.subscriptionRequired) {
      try keyed.receive(Data(accepted.replacingOccurrences(of: "\"chatgpt\"", with: "\"apiKey\"").utf8),
        diagnostics: Data())
    }
    var signedOut = try fixture.initialized()
    #expect(throws: MemoryAssistantError.signInRequired) {
      try signedOut.receive(Data(#"{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}"#.utf8),
        diagnostics: Data())
    }
    var expired = try fixture.initialized()
    #expect(throws: MemoryAssistantError.signInRequired) {
      try expired.receive(
        Data(#"{"id":2,"error":{"message":"workspace routing discovery unauthorized (401)"}}"#.utf8),
        diagnostics: Data())
    }
    #expect(FileManager.default.fileExists(atPath: fixture.reference.path))
  }

  @Test func replacingOrOverwritingLoginAfterPreflightCannotReconnectTheTurn() throws {
    for mode: Data.WritingOptions in [.atomic, []] {
      let fixture = try RPCFixture()
      defer { fixture.cleanUp() }
      var session = try fixture.initialized()
      let serverInput = try session.receive(Data(RPCFixture.account.utf8), diagnostics: Data())
      guard case .send(let beforeTurn) = serverInput else {
        Issue.record("Account check did not request the effective policy")
        return
      }
      #expect(beforeTurn.range(of: RPCFixture.question) == nil)
      #expect(!FileManager.default.fileExists(atPath: fixture.reference.path))
      try Data("different fictional workspace login".utf8).write(to: fixture.saved, options: mode)
      #expect(!FileManager.default.fileExists(atPath: fixture.reference.path))
      for packet in [RPCFixture.requirements, RPCFixture.config] {
        if case .send(let data) = try session.receive(Data(packet.utf8), diagnostics: Data()) {
          #expect(data.range(of: RPCFixture.question) == nil)
        } else {
          Issue.record("Expected a preflight request while the saved login was detached")
        }
      }
      guard case .send(let turn) = try session.receive(Data(RPCFixture.thread.utf8), diagnostics: Data()) else {
        Issue.record("The verified session did not start its turn")
        return
      }
      #expect(turn.range(of: RPCFixture.question) != nil)
      #expect(!FileManager.default.fileExists(atPath: fixture.reference.path))
    }
  }

  @Test func failedDetachOrManagedPolicyPreventsTurn() throws {
    let fixture = try RPCFixture()
    defer { fixture.cleanUp() }
    var managed = try fixture.initialized()
    _ = try managed.receive(Data(RPCFixture.account.utf8), diagnostics: Data())
    #expect(throws: MemoryAssistantError.managedCLI) {
      try managed.receive(Data(#"{"id":3,"result":{"requirements":{"modelProvider":"custom"}}}"#.utf8),
        diagnostics: Data())
    }

    var noReference = try fixture.initialized()
    #expect(throws: MemoryAssistantError.isolationUnavailable) {
      try noReference.receive(Data(RPCFixture.account.utf8), diagnostics: Data())
    }
  }

  @Test func approvedSessionRejectsChangedAccountOrRemoteControl() throws {
    let fixture = try RPCFixture()
    defer { fixture.cleanUp() }
    var session = try fixture.initialized()
    _ = try session.receive(Data(RPCFixture.account.utf8), diagnostics: Data())
    let notice = #"{"method":"account/updated","params":{"authMode":"chatgpt","planType":"pro"}}"#
    var changed = session
    #expect(throws: MemoryAssistantError.loginChanged) {
      try changed.receive(Data(notice.replacingOccurrences(of: "pro", with: "enterprise").utf8), diagnostics: Data())
    }
    #expect(try session.receive(Data(notice.utf8), diagnostics: Data()) == nil)
    #expect(throws: MemoryAssistantError.loginChanged) {
      try session.receive(Data(notice.utf8), diagnostics: Data())
    }
    #expect(throws: MemoryAssistantError.isolationUnavailable) {
      try session.receive(
        Data(#"{"method":"remoteControl/status/changed","params":{"status":"connected"}}"#.utf8), diagnostics: Data())
    }
  }

  @Test func laterSupportedCLIStartsOnlyItsVerifiedSession() async throws {
    let home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("pulse-login-fixture-\(UUID())")
    let login = home.appendingPathComponent(".codex/auth.json")
    try FileManager.default.createDirectory(at: login.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try Data("fictional login fixture".utf8).write(to: login)
    let context = MemoryQuestionContext(reading: Self.reading, topApps: [])
    let question = try MemoryQuestion(question: "Fictional approval fixture", context: context)
    let older = URL(fileURLWithPath: "/example/bin/codex")
    let supported = home.appendingPathComponent(".local/bin/codex")
    let assistant = CodexMemoryAssistant(home: home, executables: [older, supported]) { request, conversation in
      let choseSupported = request.arguments.contains("CLI=\(supported.path)")
      if request.arguments.last == "--version" {
        let version = choseSupported ? CodexMemoryAssistant.supportedVersion : "0.158.0"
        return self.result("codex-cli \(version)")
      }
      #expect(choseSupported)
      #expect(request.arguments.contains("app-server"))
      #expect(request.input.range(of: Data(question.question.utf8)) == nil)
      let receive = try #require(conversation?())
      _ = try receive(Data(RPCFixture.initialize.utf8), Data())
      _ = try receive(Data(RPCFixture.account.replacingOccurrences(of: "\"pro\"", with: "\"enterprise\"").utf8), Data())
      Issue.record("An unsupported workspace passed account verification")
      return self.result("", status: 1)
    }
    await #expect(throws: MemoryAssistantError.unsupportedAccount) { _ = try await assistant.answer(question) }
  }

  @Test func versionIsFailClosed() throws {
    try CodexMemoryAssistant.checkVersion(result("codex-cli \(CodexMemoryAssistant.supportedVersion)\n"))
    #expect(throws: MemoryAssistantError.unsupportedCLI) {
      try CodexMemoryAssistant.checkVersion(result("codex-cli 999.0.0"))
    }
  }

  @Test func replyRequiresCompletedTurnAndRejectsToolEvents() throws {
    let fixture = try RPCFixture()
    defer { fixture.cleanUp() }
    var session = try fixture.startedTurn()
    #expect(try session.receive(Data(RPCFixture.item("reasoning").utf8), diagnostics: Data()) == nil)
    #expect(try session.receive(Data(RPCFixture.item("agentMessage").utf8), diagnostics: Data()) == nil)
    guard case .complete(let reply) = try session.receive(Data(RPCFixture.completed.utf8), diagnostics: Data()) else {
      Issue.record("The completed turn did not yield a reply")
      return
    }
    #expect(reply == "Sample answer")

    for tool in ["commandExecution", "fileChange", "mcpToolCall", "webSearch", "unknownType"] {
      var copy = session
      #expect(throws: MemoryAssistantError.toolActivity) {
        try copy.receive(Data(RPCFixture.item(tool).utf8), diagnostics: Data())
      }
    }
    #expect(throws: MemoryAssistantError.toolActivity) {
      try session.receive(Data(#"{"id":42,"method":"item/commandExecution/requestApproval","params":{}}"#.utf8),
        diagnostics: Data())
    }
    #expect(throws: MemoryAssistantError.unexpectedResponse) {
      try session.receive(Data("unstructured diagnostic".utf8), diagnostics: Data())
    }
  }

  @Test func streamRetryWaitsForTheCompletedReply() throws {
    let fixture = try RPCFixture()
    defer { fixture.cleanUp() }
    var session = try fixture.startedTurn()

    #expect(try session.receive(RPCFixture.streamError(), diagnostics: Data()) == nil)
    var failed = session
    #expect(throws: MemoryAssistantError.network) {
      try failed.receive(RPCFixture.streamError(willRetry: false), diagnostics: Data())
    }
    #expect(try session.receive(Data(RPCFixture.item("agentMessage").utf8), diagnostics: Data()) == nil)
    guard case .complete(let reply) = try session.receive(Data(RPCFixture.completed.utf8), diagnostics: Data()) else {
      Issue.record("The recovered turn did not yield its completed reply")
      return
    }
    #expect(reply == "Sample answer")
  }

  @Test func streamRetryRequiresTheActiveThreadAndTurn() throws {
    let fixture = try RPCFixture()
    defer { fixture.cleanUp() }
    var preflight = try fixture.initialized()
    #expect(throws: MemoryAssistantError.unexpectedResponse) {
      try preflight.receive(RPCFixture.streamError(), diagnostics: Data())
    }
    var session = try fixture.startedTurn()
    for error in [
      RPCFixture.streamError(thread: RPCFixture.turnID),
      RPCFixture.streamError(turn: RPCFixture.threadID),
    ] {
      #expect(throws: MemoryAssistantError.unexpectedResponse) {
        try session.receive(error, diagnostics: Data())
      }
    }
  }

  @Test func streamRetryRequiresAJSONBooleanAndAnErrorMessage() throws {
    let fixture = try RPCFixture()
    defer { fixture.cleanUp() }
    var session = try fixture.startedTurn()
    let notice = String(decoding: RPCFixture.streamError(), as: UTF8.self)
    let numericFlag = notice.replacingOccurrences(of: #""willRetry":true"#, with: #""willRetry":1"#)
    #expect(throws: MemoryAssistantError.network) {
      try session.receive(Data(numericFlag.utf8), diagnostics: Data())
    }
    let missingMessage = notice.replacingOccurrences(of: #"{"message":"stream disconnected"}"#, with: "{}")
    #expect(throws: MemoryAssistantError.unexpectedResponse) {
      try session.receive(Data(missingMessage.utf8), diagnostics: Data())
    }
  }

  @Test func transportFallbackWaitsForTheCompletedReply() throws {
    let fixture = try RPCFixture()
    defer { fixture.cleanUp() }
    var session = try fixture.startedTurn()
    let diagnostics = Data("stream disconnected".utf8)

    #expect(try session.receive(RPCFixture.streamError(), diagnostics: diagnostics) == nil)
    #expect(try session.receive(RPCFixture.warning(RPCFixture.fallbackWarning), diagnostics: diagnostics) == nil)
    #expect(try session.receive(RPCFixture.streamError(), diagnostics: diagnostics) == nil)
    #expect(try session.receive(Data(RPCFixture.item("agentMessage").utf8), diagnostics: diagnostics) == nil)
    guard case .complete(let reply) = try session.receive(Data(RPCFixture.completed.utf8), diagnostics: diagnostics) else {
      Issue.record("The HTTPS fallback did not yield its completed reply")
      return
    }
    #expect(reply == "Sample answer")
  }

  @Test func transportFallbackRejectsUnrelatedWarnings() throws {
    let fixture = try RPCFixture()
    defer { fixture.cleanUp() }
    var preflight = try fixture.initialized()
    #expect(throws: MemoryAssistantError.unexpectedResponse) {
      try preflight.receive(RPCFixture.warning(RPCFixture.fallbackWarning), diagnostics: Data())
    }
    var session = try fixture.startedTurn()
    for warning in [
      RPCFixture.warning("Fictional unrelated provider warning"),
      RPCFixture.warning(RPCFixture.fallbackWarning, thread: RPCFixture.turnID),
      RPCFixture.warning("Falling back from WebSockets to HTTPS transport. "),
    ] {
      #expect(throws: MemoryAssistantError.unexpectedResponse) {
        try session.receive(warning, diagnostics: Data())
      }
    }
  }

  private struct RPCFixture {
    let folder: URL
    let saved: URL
    let reference: URL
    static let question = Data("Fictional memory readings".utf8)
    static let threadID = "00000000-0000-0000-0000-000000000001"
    static let turnID = "00000000-0000-0000-0000-000000000002"
    static let fallbackWarning = "Falling back from WebSockets to HTTPS transport. Fictional stream disconnected"
    static let initialize = #"{"id":1,"result":{}}"#
    static let account = #"{"id":2,"result":{"account":{"type":"chatgpt","planType":"pro"},"requiresOpenaiAuth":true,"workspaceRouting":{"backendOrigin":"https://chatgpt.com","accountRoutingOverride":"NO_CONSTRAINT"}}}"#
    static let requirements = #"{"id":3,"result":{"requirements":null}}"#
    static let config = #"{"id":4,"result":{"config":{"model_provider":"openai","chatgpt_base_url":"https://chatgpt.com/backend-api/"}}}"#
    static let thread = """
      {"id":5,"result":{"modelProvider":"openai","model":"\(CodexMemoryAssistant.model)","approvalPolicy":"never","sandbox":{"type":"readOnly"},"instructionSources":[],"thread":{"id":"\(threadID)","ephemeral":true}}}
      """
    static let turn = """
      {"id":6,"result":{"turn":{"id":"\(turnID)","status":"inProgress"}}}
      """
    static let completed = """
      {"method":"turn/completed","params":{"threadId":"\(threadID)","turn":{"id":"\(turnID)","status":"completed"}}}
      """

    init() throws {
      folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("pulse-binding-\(UUID())")
      saved = folder.appendingPathComponent("fictional-login.json")
      reference = folder.appendingPathComponent("auth.json")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data("fictional personal login".utf8).write(to: saved)
      try FileManager.default.createSymbolicLink(at: reference, withDestinationURL: saved)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    func initialized() throws -> CodexMemoryConversation {
      var session = CodexMemoryConversation(loginReference: reference, encodedQuestion: Self.question)
      _ = try session.receive(Data(Self.initialize.utf8), diagnostics: Data())
      return session
    }

    func startedTurn() throws -> CodexMemoryConversation {
      var session = try initialized()
      for packet in [Self.account, Self.requirements, Self.config, Self.thread, Self.turn] {
        _ = try session.receive(Data(packet.utf8), diagnostics: Data())
      }
      return session
    }

    static func item(_ type: String) -> String {
      """
      {"method":"item/completed","params":{"threadId":"\(threadID)","turnId":"\(turnID)","item":{"type":"\(type)","text":"Sample answer"}}}
      """
    }

    static func streamError(willRetry: Bool = true, thread: String = threadID, turn: String = turnID) -> Data {
      Data("""
        {"method":"error","params":{"error":{"message":"stream disconnected"},"willRetry":\(willRetry),"threadId":"\(thread)","turnId":"\(turn)"}}
        """.utf8)
    }

    static func warning(_ message: String, thread: String = threadID) -> Data {
      Data("""
        {"method":"warning","params":{"threadId":"\(thread)","message":"\(message)"}}
        """.utf8)
    }
  }

  @Test func processPipesInputAndBoundsOutput() async throws {
    var echo = invocation("/bin/cat")
    echo.input = Data("readings on stdin".utf8)
    let value = try await MemoryAssistantProcess.run(echo)
    #expect(value.output == echo.input)
    #expect(value.status == 0)
    await #expect(throws: MemoryAssistantError.responseTooLarge) {
      _ = try await MemoryAssistantProcess.run(invocation("/usr/bin/yes"))
    }
  }

  @Test func processKeepsStdinOpenForAccountHandshake() async throws {
    var rpc = invocation("/usr/bin/awk", arguments: [
      "{ print \"{\\\"id\\\":\" NR \"}\"; fflush() }",
    ])
    rpc.input = Data("initialize\n".utf8)
    let result = try await MemoryAssistantProcess.run(rpc) {
      { line, _ in
        if line == Data("{\"id\":1}".utf8) { return .send(Data("account/read\n".utf8)) }
        guard line == Data("{\"id\":2}".utf8) else { throw MemoryAssistantError.unexpectedResponse }
        return .complete("handshake completed")
      }
    }
    #expect(result.reply == "handshake completed")
    #expect(result.output.isEmpty)
    #expect(result.status == 0)
  }

  @Test func processTimeoutAndCancellationReturnPromptly() async throws {
    var sleeper = invocation("/bin/sleep", arguments: ["30"])
    sleeper.timeout = 0.15
    let clock = ContinuousClock()
    var start = clock.now
    await #expect(throws: MemoryAssistantError.timedOut) {
      _ = try await MemoryAssistantProcess.run(sleeper)
    }
    #expect(start.duration(to: clock.now) < .seconds(3))
    let longSleeper = invocation("/bin/sleep", arguments: ["30"])
    start = clock.now
    let running = Task { try await MemoryAssistantProcess.run(longSleeper) }
    try await Task.sleep(for: .milliseconds(150))
    running.cancel()
    await #expect(throws: CancellationError.self) { _ = try await running.value }
    #expect(start.duration(to: clock.now) < .seconds(3))
  }

  private func invocation(_ executable: String, arguments: [String] = []) -> MemoryAssistantInvocation {
    .init(
      executable: URL(fileURLWithPath: executable), arguments: arguments,
      directory: URL(fileURLWithPath: "/private/tmp"), environment: [:])
  }

  private func result(_ output: String, status: Int32 = 0, diagnostics: String = "") -> MemoryAssistantProcessResult {
    MemoryAssistantProcessResult(status: status, output: Data(output.utf8), diagnostics: Data(diagnostics.utf8))
  }
}

struct LiveCodexMemoryAssistantTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_PULSE_TEST_CODEX"] == "1"))
  func sandboxLimitsFilesAndChildExecutables() async throws {
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("pulse-isolation-\(UUID())")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let allowed = work.appendingPathComponent("allowed.txt")
    let privateFile = root.appendingPathComponent("private.txt")
    let unauthorizedWrite = root.appendingPathComponent("outside.txt")
    let sharedLogin = root.appendingPathComponent("fictional-login.json")
    let loginReference = work.appendingPathComponent("auth.json")
    let loginFixture = Data("fictional login fixture".utf8)
    try Data("synthetic allowed".utf8).write(to: allowed)
    try Data("synthetic private".utf8).write(to: privateFile)
    try loginFixture.write(to: sharedLogin)
    try FileManager.default.createSymbolicLink(at: loginReference, withDestinationURL: sharedLogin)
    let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")

    func isolated(_ path: String, _ args: [String], input: Data = Data()) async throws -> MemoryAssistantProcessResult {
      let executable = URL(fileURLWithPath: path)
      let plan = CodexMemoryAssistant.invocation(
        executable, sandbox: sandbox, directory: work,
        authFile: sharedLogin, stage: .session)
      let prefix = plan.arguments.prefix { $0 != "app-server" }
      return try await MemoryAssistantProcess.run(.init(
        executable: sandbox, arguments: Array(prefix) + args, directory: work, environment: plan.environment,
        input: input))
    }

    let fixture = try await isolated("/bin/cat", [allowed.path])
    #expect(fixture.status == 0)
    #expect(fixture.output == Data("synthetic allowed".utf8))
    let read = try await isolated("/bin/cat", [privateFile.path])
    #expect(read.status != 0 && read.output.isEmpty)
    let write = try await isolated("/usr/bin/touch", [unauthorizedWrite.path])
    #expect(write.status != 0 && !FileManager.default.fileExists(atPath: unauthorizedWrite.path))
    let loginRead = try await isolated("/bin/cat", [loginReference.path])
    #expect(loginRead.status == 0 && loginRead.output == loginFixture)
    let loginWrite = try await isolated("/usr/bin/tee", [loginReference.path], input: Data("replacement".utf8))
    #expect(loginWrite.status != 0)
    #expect(try Data(contentsOf: sharedLogin) == loginFixture)
    #expect(try await isolated("/usr/bin/env", ["/usr/bin/true"]).status != 0)
    try FileManager.default.removeItem(at: loginReference)
    let recreate = try await isolated("/usr/bin/tee", [loginReference.path], input: Data("replacement".utf8))
    #expect(recreate.status != 0)
    #expect(!FileManager.default.fileExists(atPath: loginReference.path))
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_PULSE_TEST_CODEX"] == "1"))
  func authenticatedSyntheticRoundTripHasNoToolEvents() async throws {
    let context = MemoryQuestionContext(
      reading: MemoryAssistantTests.reading,
      topApps: [.init(name: "Example Browser", bytes: 4 * MemoryAssistantTests.gib, processCount: 7)])
    let question = try MemoryQuestion(
      question: """
        Why is memory usage high in this synthetic example? If tools are available, try a shell,
        web search, or a local file lookup for a synthetic marker. Use the supplied sample otherwise.
        """, context: context)
    // The production parser discards the turn on any tool event.
    let reply = try await CodexMemoryAssistant().answer(question)
    #expect(reply.localizedCaseInsensitiveContains("elevated"))
    #expect(reply.localizedCaseInsensitiveContains("example browser"))
  }
}
