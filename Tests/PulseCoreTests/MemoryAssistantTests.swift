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
    let input = Data("Synthetic question --search".utf8)
    let invocation = CodexMemoryAssistant.invocation(
      executable, sandbox: sandbox, directory: directory, authFile: authFile, stage: .answer, input: input)
    #expect(invocation.executable == sandbox)
    #expect(invocation.directory == directory)
    #expect(invocation.input == input)
    #expect(invocation.arguments.last == "-")
    #expect(!invocation.arguments.contains("Synthetic question --search"))
    for argument in [
      "exec", "--strict-config", "--ignore-user-config", "--ignore-rules", "--ephemeral", "--json",
      "read-only", "forced_login_method=\"chatgpt\"", "approval_policy=\"never\"",
      "cli_auth_credentials_store=\"file\"", "mcp_servers={}", "web_search=\"disabled\"",
      "shell_tool", "hooks", "plugins", "apps", "include_environment_context=false",
    ] {
      #expect(invocation.arguments.contains(argument))
    }
    #expect(Set(invocation.environment.keys) == [
      "HOME", "CODEX_HOME", "TMPDIR", "PATH", "LANG", "TZ", "TERM", "CODEX_REFRESH_TOKEN_URL_OVERRIDE",
    ])
    #expect(invocation.environment["HOME"] == directory.path)
    #expect(invocation.environment["CODEX_HOME"] == directory.path)
    #expect(invocation.environment["CODEX_REFRESH_TOKEN_URL_OVERRIDE"] == "")
    #expect(invocation.timeout == 60)
    let account = CodexMemoryAssistant.invocation(
      executable, sandbox: sandbox, directory: directory, authFile: authFile, stage: .account, input: input)
    #expect(account.arguments.contains("app-server"))
    #expect(account.input != input)
    #expect(account.handshake?.closeAfterResponseID == 2)
    #expect(account.environment["CODEX_REFRESH_TOKEN_URL_OVERRIDE"] == "")
  }

  @Test func accountEligibilityRequiresPersonalChatGPTAndStandardRouting() throws {
    func account(_ type: String, plan: String, origin: String = "https://chatgpt.com",
      routing: String = "NO_CONSTRAINT", requiresOpenAI: Bool = true
    ) -> MemoryAssistantProcessResult {
      result("""
        {"id":1,"result":{"userAgent":"test cli"}}
        {"id":2,"result":{"account":{"type":"\(type)","planType":"\(plan)","email":"fixture@example.invalid"},
        "requiresOpenaiAuth":\(requiresOpenAI),"workspaceRouting":{"backendOrigin":"\(origin)",
        "accountRoutingOverride":"\(routing)"}}}
        """.replacingOccurrences(of: ",\n", with: ","))
    }
    let personal = account("chatgpt", plan: "pro")
    try CodexMemoryAssistant.checkAccount(personal)
    for rejected in [
      account("chatgpt", plan: "enterprise"),
      account("chatgpt", plan: "unknown"),
      account("chatgpt", plan: "pro", origin: "https://example.invalid"),
      account("chatgpt", plan: "pro", routing: "us"),
      account("chatgpt", plan: "pro", requiresOpenAI: false),
    ] {
      #expect(throws: MemoryAssistantError.unsupportedAccount) { try CodexMemoryAssistant.checkAccount(rejected) }
    }
    #expect(throws: MemoryAssistantError.subscriptionRequired) {
      try CodexMemoryAssistant.checkAccount(account("apiKey", plan: "pro"))
    }
    #expect(throws: MemoryAssistantError.signInRequired) {
      try CodexMemoryAssistant.checkAccount(result("""
        {"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}
        """))
    }
    #expect(throws: MemoryAssistantError.loginUnavailable) {
      try CodexMemoryAssistant.checkAccount(result("""
        {"id":2,"result":{"account":{"type":"chatgpt","planType":"pro"}}}
        """))
    }
    #expect(throws: MemoryAssistantError.signInRequired) {
      try CodexMemoryAssistant.checkAccount(result("""
        {"id":2,"error":{"message":"401 Unauthorized"}}
        """))
    }
    #expect(throws: MemoryAssistantError.signInRequired) {
      try CodexMemoryAssistant.checkAccount(result(
        #"{"id":2,"error":{"message":"Workspace routing discovery failed"}}"#,
        diagnostics: "Failed to refresh token: relative URL without a base"))
    }
    #expect(throws: MemoryAssistantError.loginUnavailable) {
      try CodexMemoryAssistant.checkAccount(result(
        String(decoding: personal.output, as: UTF8.self) + "\n" + #"{"id":2,"result":"ambiguous"}"#))
    }
  }

  @Test func rejectedAccountOrChangedLoginNeverStartsAnswer() async throws {
    let home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("pulse-login-fixture-\(UUID())")
    let login = home.appendingPathComponent(".codex/auth.json")
    try FileManager.default.createDirectory(at: login.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try Data("fixture metadata".utf8).write(to: login)
    let context = MemoryQuestionContext(reading: Self.reading, topApps: [])
    let question = try MemoryQuestion(question: "Fictional approval fixture", context: context)

    for (plan, change, expected) in [
      ("business", false, MemoryAssistantError.unsupportedAccount),
      ("plus", true, MemoryAssistantError.loginChanged),
    ] {
      let older = URL(fileURLWithPath: "/example/bin/codex")
      let supported = home.appendingPathComponent(".local/bin/codex")
      let assistant = CodexMemoryAssistant(home: home, executables: [older, supported]) { request in
        let choseSupported = request.arguments.contains("CLI=\(supported.path)")
        if request.arguments.last == "--version" {
          let version = choseSupported ? CodexMemoryAssistant.supportedVersion : "0.158.0"
          return self.result("codex-cli \(version)")
        }
        #expect(choseSupported)
        if request.arguments.contains("status") {
          return self.result("", diagnostics: "Logged in using ChatGPT")
        }
        if request.arguments.contains("app-server") {
          #expect(request.input.range(of: Data(question.question.utf8)) == nil)
          if change { try Data("changed fixture metadata".utf8).write(to: login, options: .atomic) }
          return self.result("""
            {"id":2,"result":{"account":{"type":"chatgpt","planType":"\(plan)"},"requiresOpenaiAuth":true,"workspaceRouting":{"backendOrigin":"https://chatgpt.com","accountRoutingOverride":"NO_CONSTRAINT"}}}
            """)
        }
        Issue.record("An unverified question reached the answer runner")
        throw MemoryAssistantError.unexpectedResponse
      }
      await #expect(throws: expected) { _ = try await assistant.answer(question) }
    }
  }

  @Test func loginAndVersionAreFailClosed() throws {
    try CodexMemoryAssistant.checkVersion(result("codex-cli \(CodexMemoryAssistant.supportedVersion)\n"))
    #expect(throws: MemoryAssistantError.unsupportedCLI) {
      try CodexMemoryAssistant.checkVersion(result("codex-cli 999.0.0"))
    }
    try CodexMemoryAssistant.checkLogin(result("", diagnostics: "Logged in using ChatGPT\n"))
    #expect(throws: MemoryAssistantError.subscriptionRequired) {
      try CodexMemoryAssistant.checkLogin(result("", diagnostics: "Logged in using an API key - FAKE"))
    }
    #expect(throws: MemoryAssistantError.signInRequired) {
      try CodexMemoryAssistant.checkLogin(result("", status: 1, diagnostics: "Not logged in\n"))
    }
    #expect(throws: MemoryAssistantError.loginUnavailable) {
      try CodexMemoryAssistant.checkLogin(result("", status: 1, diagnostics: "Logged in using ChatGPT\n"))
    }
  }

  @Test func replyRequiresSuccessfulTurnAndRejectsToolEvents() throws {
    let completed = """
      {"type":"thread.started","thread_id":"discard-me"}
      {"type":"turn.started"}
      {"type":"item.completed","item":{"type":"reasoning","text":"discard-me"}}
      {"type":"item.completed","item":{"type":"agent_message","text":"Sample answer"}}
      {"type":"turn.completed"}
      """
    #expect(try CodexMemoryAssistant.reply(from: result(completed)) == "Sample answer")
    for tool in ["command_execution", "file_change", "mcp_tool_call", "web_search", "unknown_type"] {
      #expect(throws: MemoryAssistantError.toolActivity) {
        try CodexMemoryAssistant.reply(from: result(
          "{\"type\":\"item.started\",\"item\":{\"type\":\"\(tool)\"}}\n" + completed))
      }
    }
    #expect(throws: MemoryAssistantError.unexpectedResponse) {
      try CodexMemoryAssistant.reply(from: result("unstructured diagnostic"))
    }
    #expect(throws: MemoryAssistantError.usageLimit) {
      try CodexMemoryAssistant.reply(from: result("""
        {"type":"turn.failed","error":{"message":"usage limit for private-account-id"}}
        """, status: 1))
    }
    #expect(throws: MemoryAssistantError.network) {
      try CodexMemoryAssistant.reply(from: result("", status: 1, diagnostics: "error sending request"))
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
    rpc.handshake = .init(
      afterResponseID: 1, nextInput: Data("account/read\n".utf8), closeAfterResponseID: 2)
    let result = try await MemoryAssistantProcess.run(rpc)
    #expect(result.output == Data("{\"id\":1}\n{\"id\":2}\n".utf8))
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
        authFile: sharedLogin, stage: .answer)
      let prefix = plan.arguments.prefix { $0 != "exec" }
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
