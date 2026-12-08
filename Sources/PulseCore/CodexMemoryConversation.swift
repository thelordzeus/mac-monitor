import CoreFoundation
import Foundation

/// Drives one stdio app-server connection from account verification through turn completion.
struct CodexMemoryConversation {
  private typealias Object = [String: Any]
  private let loginReference: URL
  private let question: String
  private var nextResponse = 1
  private var approvedPlan: String?
  private var receivedAccountStatus = false
  private var threadID: String?
  private var turnID: String?
  private var reply: String?
  private var turnCompleted = false

  static let initialization = Data("""
    {"id":1,"method":"initialize","params":{"clientInfo":{"name":"mac_pulse","version":"1"},"capabilities":{"experimentalApi":true}}}

    """.utf8)

  init(loginReference: URL, encodedQuestion: Data) {
    self.loginReference = loginReference
    question = String(decoding: encodedQuestion, as: UTF8.self)
  }

  mutating func receive(_ line: Data, diagnostics: Data) throws -> MemoryAssistantProcess.Action? {
    guard let message = (try? JSONSerialization.jsonObject(with: line)) as? Object else {
      throw MemoryAssistantError.unexpectedResponse
    }
    let diagnosticError = CodexMemoryAssistant.errorCategory(String(decoding: diagnostics, as: UTF8.self))
    if let method = message["method"] as? String {
      // Mac Pulse never answers server requests for tools, permission, or credentials.
      guard message["id"] == nil else { throw MemoryAssistantError.toolActivity }
      return try notification(method, params: message["params"] as? Object ?? [:],
        diagnosticError: diagnosticError)
    }
    guard let id = message["id"] as? Int, id == nextResponse else {
      throw MemoryAssistantError.unexpectedResponse
    }
    if let error = message["error"] as? Object {
      let category = CodexMemoryAssistant.errorCategory(error["message"] as? String ?? "")
      throw category ?? diagnosticError ?? (id == 2 ? .loginUnavailable : .unexpectedResponse)
    }
    guard let result = message["result"] as? Object else {
      throw MemoryAssistantError.unexpectedResponse
    }
    nextResponse += 1
    switch id {
    case 1:
      let initialized = try encode(["method": "initialized"])
      let account = try request(2, "account/read", ["refreshToken": false])
      return .send(initialized + account)
    case 2:
      approvedPlan = try Self.checkAccount(result)
      // The CLI has approved the account in its own memory. Close its only path
      // to the saved login before supplying any question or readings.
      do { try FileManager.default.removeItem(at: loginReference) }
      catch { throw MemoryAssistantError.isolationUnavailable }
      return .send(try request(3, "configRequirements/read"))
    case 3:
      guard result["requirements"] is NSNull else { throw MemoryAssistantError.managedCLI }
      return .send(try request(4, "config/read", ["includeLayers": false]))
    case 4:
      guard let config = result["config"] as? Object,
        config["model_provider"] as? String == "openai",
        config["chatgpt_base_url"] as? String == "https://chatgpt.com/backend-api/",
        Self.empty(config["openai_base_url"]),
        Self.empty(config["model_providers"]),
        Self.empty(config["mcp_servers"])
      else { throw MemoryAssistantError.unsupportedAccount }
      return .send(try request(5, "thread/start", [
        "model": CodexMemoryAssistant.model, "modelProvider": "openai", "ephemeral": true,
        "approvalPolicy": "never", "sandbox": "read-only", "environments": [],
      ]))
    case 5:
      guard result["modelProvider"] as? String == "openai",
        result["model"] as? String == CodexMemoryAssistant.model,
        result["approvalPolicy"] as? String == "never",
        (result["sandbox"] as? Object)?["type"] as? String == "readOnly",
        (result["instructionSources"] as? [String])?.isEmpty == true,
        let thread = result["thread"] as? Object, thread["ephemeral"] as? Bool == true,
        let id = thread["id"] as? String, UUID(uuidString: id) != nil
      else { throw MemoryAssistantError.isolationUnavailable }
      threadID = id
      return .send(try request(6, "turn/start", [
        "threadId": id, "environments": [], "approvalPolicy": "never",
        "input": [["type": "text", "text": question, "textElements": []]],
      ]))
    case 6:
      try matchTurn(result["turn"])
      return try finishIfReady()
    default:
      throw MemoryAssistantError.unexpectedResponse
    }
  }

  private mutating func notification(
    _ method: String, params: Object, diagnosticError: MemoryAssistantError?
  ) throws -> MemoryAssistantProcess.Action? {
    switch method {
    case "thread/started", "thread/status/changed", "thread/tokenUsage/updated",
      "account/rateLimits/updated", "item/agentMessage/delta",
      "item/reasoning/summaryPartAdded", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
      break
    case "remoteControl/status/changed":
      guard params["status"] as? String == "disabled" else { throw MemoryAssistantError.isolationUnavailable }
    case "turn/moderationMetadata", "model/verification", "model/safetyBuffering/updated":
      try matchTurnEvent(params)
    case "account/updated":
      // The pinned server sends one initial account status asynchronously on connection.
      guard !receivedAccountStatus, approvedPlan == nil
        || (params["authMode"] as? String == "chatgpt" && params["planType"] as? String == approvedPlan)
      else { throw MemoryAssistantError.loginChanged }
      receivedAccountStatus = true
    case "turn/started", "turn/completed":
      guard nextResponse >= 6, params["threadId"] as? String == threadID else {
        throw MemoryAssistantError.unexpectedResponse
      }
      try matchTurn(params["turn"])
      if method == "turn/completed" {
        guard let turn = params["turn"] as? Object, turn["status"] as? String == "completed" else {
          let error = (params["turn"] as? Object)?["error"] as? Object
          throw CodexMemoryAssistant.errorCategory(error?["message"] as? String ?? "")
            ?? diagnosticError ?? MemoryAssistantError.unexpectedResponse
        }
        turnCompleted = true
        return try finishIfReady()
      }
    case "item/started", "item/completed":
      try matchTurnEvent(params)
      guard let item = params["item"] as? Object else { throw MemoryAssistantError.unexpectedResponse }
      switch item["type"] as? String {
      case "reasoning", "userMessage":
        break
      case "agentMessage":
        if method == "item/completed", item["phase"] as? String != "commentary" {
          reply = item["text"] as? String
        }
      default:
        throw MemoryAssistantError.toolActivity
      }
    case "modelProvider/authRecoveryStarted", "modelProvider/authRecoveryCompleted":
      throw MemoryAssistantError.signInRequired
    case "error":
      let errorMessage = (params["error"] as? Object)?["message"] as? String
      // JSON numbers also bridge to Bool. The parsed boolean true is a CFBoolean singleton.
      if errorMessage != nil, (params["willRetry"] as? NSNumber) === kCFBooleanTrue {
        guard !turnCompleted, let threadID, let turnID,
          params["threadId"] as? String == threadID, params["turnId"] as? String == turnID
        else { throw MemoryAssistantError.unexpectedResponse }
        return nil
      }
      throw CodexMemoryAssistant.errorCategory(errorMessage ?? "")
        ?? diagnosticError ?? MemoryAssistantError.unexpectedResponse
    case "warning":
      // The pinned CLI appends the transport error to this fixed prefix.
      let fallbackPrefix = "Falling back from WebSockets to HTTPS transport. "
      guard !turnCompleted, turnID != nil, let threadID, params["threadId"] as? String == threadID,
        let message = params["message"] as? String, message.hasPrefix(fallbackPrefix),
        message.utf8.count > fallbackPrefix.utf8.count
      else { throw diagnosticError ?? MemoryAssistantError.unexpectedResponse }
    case "configWarning", "deprecationNotice", "model/rerouted":
      throw diagnosticError ?? MemoryAssistantError.unexpectedResponse
    default:
      throw MemoryAssistantError.toolActivity
    }
    return nil
  }

  private mutating func matchTurn(_ value: Any?) throws {
    guard let turn = value as? Object, let id = turn["id"] as? String,
      UUID(uuidString: id) != nil, turnID == nil || turnID == id
    else { throw MemoryAssistantError.unexpectedResponse }
    turnID = id
  }

  private mutating func matchTurnEvent(_ params: Object) throws {
    guard nextResponse >= 6, params["threadId"] as? String == threadID,
      let id = params["turnId"] as? String, UUID(uuidString: id) != nil, turnID == nil || turnID == id
    else { throw MemoryAssistantError.unexpectedResponse }
    turnID = id
  }

  private func finishIfReady() throws -> MemoryAssistantProcess.Action? {
    guard nextResponse == 7, turnCompleted else { return nil }
    guard let text = reply?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
      throw MemoryAssistantError.unexpectedResponse
    }
    guard text.utf8.count <= MemoryQuestion.replyLimit else { throw MemoryAssistantError.responseTooLarge }
    return .complete(text)
  }

  private static func checkAccount(_ result: Object) throws -> String {
    guard result["requiresOpenaiAuth"] as? Bool == true else { throw MemoryAssistantError.unsupportedAccount }
    guard !(result["account"] is NSNull) else { throw MemoryAssistantError.signInRequired }
    guard let account = result["account"] as? Object else { throw MemoryAssistantError.loginUnavailable }
    guard account["type"] as? String == "chatgpt" else { throw MemoryAssistantError.subscriptionRequired }
    let personalPlans: Set<String> = ["free", "go", "plus", "pro", "prolite", "promax"]
    guard let plan = account["planType"] as? String, personalPlans.contains(plan),
      let routing = result["workspaceRouting"] as? Object,
      routing["backendOrigin"] as? String == "https://chatgpt.com",
      routing["accountRoutingOverride"] as? String == "NO_CONSTRAINT"
    else { throw MemoryAssistantError.unsupportedAccount }
    return plan
  }

  private static func empty(_ value: Any?) -> Bool {
    value == nil || value is NSNull || (value as? Object)?.isEmpty == true
  }

  private func request(_ id: Int, _ method: String, _ params: Object = [:]) throws -> Data {
    try encode(["id": id, "method": method, "params": params])
  }

  private func encode(_ message: Object) throws -> Data {
    try JSONSerialization.data(withJSONObject: message) + Data([0x0a])
  }
}
